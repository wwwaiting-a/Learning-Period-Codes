#!/usr/bin/env bash
# ============================================================
# 第二阶段（节点侧执行器）：由 setup-cluster.sh 在主节点本地或通过 SSH 调用。
# 一般不需要手工运行。它按本机在 cluster.conf 中的角色配置：
#   1) /etc/hosts 的集群名称映射
#   2) 本节点的 SSH 客户端密钥与集群 ssh config 块
#   3) chrony：主节点为 NTP 服务器，从节点只向主节点同步
#   4) 关闭并禁用 firewalld
# 可重复运行，不会更换已有的节点 SSH 密钥。
# ============================================================
set -Eeuo pipefail
shopt -s inherit_errexit

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=cluster.conf
source "$SCRIPT_DIR/cluster.conf"

TMP_FILE=""
AUX_FILE=""
TARGET_NAME=""
NODE_IP=""
IS_MASTER="no"

cleanup() {
    rm -f "${TMP_FILE:-}" "${AUX_FILE:-}"
}
trap cleanup EXIT

usage() {
    cat <<'EOF'
用法（由 setup-cluster.sh 自动调用）:
  sudo bash configure-node.sh <本机在 cluster.conf 中的主机名>

示例:
  sudo bash configure-node.sh master
  sudo bash configure-node.sh slave1

运行前必须已经在该机控制台执行过 bootstrap-node.sh --node <同名>。
EOF
}

backup_once() {
    local source_file="$1"
    local backup_name="$2"

    [[ -e "$source_file" ]] || return 0
    install -d -m 0700 -o root -g root "$STATE_DIR/backup"
    if [[ ! -e "$STATE_DIR/backup/$backup_name" ]]; then
        cp -a "$source_file" "$STATE_DIR/backup/$backup_name"
    fi
}

update_hosts() {
    local names="${NODE_NAMES[*]}"
    local entry name ip resolved

    log "写入 /etc/hosts 集群名称映射（先移除这些主机名的旧映射）"
    backup_once /etc/hosts hosts.original
    TMP_FILE="$(mktemp /etc/hosts.hadoop.XXXXXX)"
    AUX_FILE="$(mktemp /etc/hosts.block.hadoop.XXXXXX)"

    {
        printf '%s\n' "$HOSTS_BEGIN"
        for entry in "${NODES[@]}"; do
            read -r name ip <<< "$entry"
            printf '%s %s\n' "$ip" "$name"
        done
        printf '%s\n' "$HOSTS_END"
    } > "$AUX_FILE"

    if [[ -f /etc/hosts ]]; then
        awk -v names="$names" -v begin="$HOSTS_BEGIN" -v end="$HOSTS_END" \
            -f "$SCRIPT_DIR/lib/filter_hosts.awk" /etc/hosts > "$TMP_FILE"
    else
        : > "$TMP_FILE"
    fi

    cat "$AUX_FILE" >> "$TMP_FILE"
    chown root:root "$TMP_FILE"
    chmod 0644 "$TMP_FILE"
    mv -f "$TMP_FILE" /etc/hosts
    TMP_FILE=""
    rm -f "$AUX_FILE"
    AUX_FILE=""
    restore_selinux_context -F /etc/hosts

    resolved="$(getent ahostsv4 "$TARGET_NAME" | awk 'NR == 1 {print $1}')"
    if [[ "$resolved" != "$NODE_IP" ]]; then
        die "/etc/hosts 写入后解析校验失败：$TARGET_NAME -> '${resolved:-空}'，期望 $NODE_IP"
    fi
    log "名称解析已就绪：$TARGET_NAME -> $NODE_IP，并已写入全部 ${#NODES[@]} 个节点"
}

ensure_node_ssh() {
    local entry name

    log "准备本节点的集群 SSH 客户端配置（每个节点使用自己的密钥对）"
    install -d -m 0700 -o root -g root /root/.ssh
    if [[ ! -f "$NODE_SSH_KEY" ]]; then
        ssh-keygen -q -t ed25519 -N "" -C "root@${TARGET_NAME}-hadoop-cluster" -f "$NODE_SSH_KEY"
    fi
    if [[ ! -f "${NODE_SSH_KEY}.pub" ]]; then
        ssh-keygen -y -f "$NODE_SSH_KEY" > "${NODE_SSH_KEY}.pub"
    fi
    chmod 0600 "$NODE_SSH_KEY"
    chmod 0644 "${NODE_SSH_KEY}.pub"

    # 托管块放在文件最前面，避免被原有 Host * 的 User/IdentityFile 抢先。
    TMP_FILE="$(mktemp /root/.ssh/config.hadoop.XXXXXX)"
    {
        printf '%s\n' "$SSH_CONFIG_BEGIN"
        printf 'Host'
        for name in "${NODE_NAMES[@]}"; do
            printf ' %s' "$name"
        done
        printf '\n'
        printf '    User %s\n' "$SSH_USER"
        printf '    Port %s\n' "$SSH_PORT"
        printf '    IdentityFile %s\n' "$NODE_SSH_KEY"
        printf '    IdentitiesOnly yes\n'
        printf '    StrictHostKeyChecking accept-new\n'
        printf '    UserKnownHostsFile /root/.ssh/hadoop_cluster_known_hosts\n'
        printf '%s\n' "$SSH_CONFIG_END"
        if [[ -f /root/.ssh/config ]]; then
            awk -v begin="$SSH_CONFIG_BEGIN" -v end="$SSH_CONFIG_END" '
                $0 == begin { inside = 1; next }
                $0 == end   { inside = 0; next }
                !inside     { print }
            ' /root/.ssh/config
        fi
    } > "$TMP_FILE"
    chown root:root "$TMP_FILE"
    chmod 0600 "$TMP_FILE"
    mv -f "$TMP_FILE" /root/.ssh/config
    TMP_FILE=""
    # 集群主机名使用单独且每次重新采集的 known_hosts，避免第一阶段轮换主机密钥后
    # 被 root 默认 known_hosts 中旧的同名记录挡住。
    : > /root/.ssh/hadoop_cluster_known_hosts
    chmod 0600 /root/.ssh/hadoop_cluster_known_hosts
    restore_selinux_context -RF /root/.ssh
    log "SSH 客户端配置已写入 /root/.ssh/config（仅修改托管标记块）"
}

ensure_chrony_installed() {
    local pkg_mgr=""
    if command -v chronyd >/dev/null 2>&1 && command -v chronyc >/dev/null 2>&1; then
        return 0
    fi
    log "未找到 chrony，尝试联网安装"
    if command -v dnf >/dev/null 2>&1; then
        pkg_mgr="dnf"
    elif command -v yum >/dev/null 2>&1; then
        pkg_mgr="yum"
    else
        die "缺少 chrony 且没有 dnf/yum。请先配置可用的软件源或离线安装 chrony 后重试"
    fi
    if ! "$pkg_mgr" install -y chrony; then
        die "chrony 安装失败。CentOS 7/8 已停止维护，默认源可能失效；请配置 vault.centos.org/归档源或本地源后重试"
    fi
    if ! command -v chronyd >/dev/null 2>&1 || ! command -v chronyc >/dev/null 2>&1; then
        die "$pkg_mgr 返回成功，但仍找不到 chronyd/chronyc"
    fi
}

update_chrony() {
    local entry name ip

    log "配置 chrony（角色: $(if [[ "$IS_MASTER" == "yes" ]]; then printf 'NTP 服务器/主节点'; else printf 'NTP 客户端/从节点'; fi)）"
    backup_once /etc/chrony.conf chrony.conf.original
    TMP_FILE="$(mktemp /etc/chrony.conf.hadoop.XXXXXX)"
    {
        printf '# Managed by hadoop-cluster-setup. Re-run setup-cluster.sh instead of editing.\n'
        printf 'driftfile /var/lib/chrony/drift\n'
        printf 'makestep 1.0 3\n'
        printf 'rtcsync\n'
        if [[ "$IS_MASTER" == "yes" ]]; then
            # 只在这个集群地址上提供 NTP；外部源都不可达时用本地时钟兜底，
            # 使隔离的实验网络里从节点仍能统一到主节点时间。
            printf 'bindaddress %s\n' "$NODE_IP"
            printf 'local stratum 10\n'
            for entry in "${NODES[@]}"; do
                read -r name ip <<< "$entry"
                if [[ "$ip" != "$NODE_IP" ]]; then
                    printf 'allow %s\n' "$ip"
                fi
            done
            for name in "${NTP_UPSTREAM[@]}"; do
                printf 'server %s iburst\n' "$name"
            done
        else
            # 从节点只认主节点；不再保留旧的 pool/server/DHCP 时间源。
            printf 'server %s iburst\n' "$MASTER_HOST"
        fi
    } > "$TMP_FILE"
    chown root:root "$TMP_FILE"
    chmod 0644 "$TMP_FILE"
    mv -f "$TMP_FILE" /etc/chrony.conf
    TMP_FILE=""
    restore_selinux_context -F /etc/chrony.conf

    timedatectl set-timezone "$TIMEZONE"
    timedatectl set-ntp true
    systemctl enable chronyd >/dev/null 2>&1 || true
    systemctl restart chronyd
    sleep 1
    if ! systemctl is-active --quiet chronyd; then
        die "chronyd 启动失败；请检查 journalctl -u chronyd -n 50 --no-pager"
    fi
    log "chrony 已启动，时区 $TIMEZONE"
}

disable_firewall() {
    local state=""

    log "关闭并禁用 firewalld（仅适用于受控实验网络，本机不应直接暴露在不可信网络）"
    if systemctl list-unit-files firewalld.service --no-legend --no-pager 2>/dev/null | awk '$1=="firewalld.service" {found=1} END {exit !found}'; then
        systemctl disable firewalld.service >/dev/null 2>&1 || true
        systemctl stop firewalld.service >/dev/null 2>&1 || true
        if systemctl is-active --quiet firewalld.service; then
            die "firewalld 仍在运行，无法完成关闭防火墙"
        fi
        state="$(systemctl is-enabled firewalld.service 2>/dev/null || true)"
        case "$state" in
            disabled|masked|not-found|static|indirect) ;;
            *) die "firewalld 已停止，但 is-enabled 返回 '${state:-空}'，无法确认重启后不会自启" ;;
        esac
        log "firewalld 当前状态: 未运行，开机启动: ${state:-disabled}"
    else
        warn "系统没有 firewalld.service（可能未安装），无需处理"
    fi
}

install_extra_tools() {
    local pkg=""
    local pkg_mgr=""
    local -a missing=()

    if [[ "${INSTALL_EXTRA_TOOLS:-no}" != "yes" ]]; then
        return 0
    fi
    if ! command -v rpm >/dev/null 2>&1; then
        warn "缺少 rpm，跳过笔记中的常用工具安装"
        return 0
    fi
    if command -v dnf >/dev/null 2>&1; then
        pkg_mgr="dnf"
    elif command -v yum >/dev/null 2>&1; then
        pkg_mgr="yum"
    else
        warn "缺少 dnf/yum，跳过笔记中的常用工具安装"
        return 0
    fi
    for pkg in "${EXTRA_PACKAGES[@]}"; do
        if ! rpm -q "$pkg" >/dev/null 2>&1; then
            missing+=("$pkg")
        fi
    done
    if (( ${#missing[@]} == 0 )); then
        log "笔记中的常用工具已安装（${EXTRA_PACKAGES[*]}）"
        return 0
    fi
    log "按笔记尝试安装常用工具: ${missing[*]}"
    if "$pkg_mgr" install -y "${missing[@]}"; then
        log "常用工具安装完成"
    else
        warn "常用工具安装失败（CentOS 源可能不可用）；不影响网络、chrony、SSH 等核心配置，继续执行"
    fi
    return 0
}

disable_selinux() {
    local cfg="/etc/selinux/config"
    local before=""

    if [[ ! -f "$cfg" ]]; then
        warn "找不到 $cfg（可能未安装 SELinux），跳过永久关闭"
        return 0
    fi
    log "按笔记永久关闭 SELinux：将 $cfg 的 SELINUX 设为 disabled"
    backup_once "$cfg" selinux.config.original
    TMP_FILE="$(mktemp /etc/selinux/config.hadoop.XXXXXX)"
    awk '
        BEGIN { replaced = 0 }
        /^[[:space:]]*SELINUX=/ {
            if (!replaced) {
                print "SELINUX=disabled"
                replaced = 1
            }
            next
        }
        { print }
        END {
            if (!replaced) print "SELINUX=disabled"
        }
    ' "$cfg" > "$TMP_FILE"
    chown root:root "$TMP_FILE"
    chmod 0644 "$TMP_FILE"
    mv -f "$TMP_FILE" "$cfg"
    TMP_FILE=""
    restore_selinux_context -F "$cfg"

    if command -v getenforce >/dev/null 2>&1; then
        before="$(getenforce 2>/dev/null || true)"
        if [[ "$before" == "Enforcing" ]]; then
            if setenforce 0; then
                log "SELinux 运行时状态 Enforcing -> Permissive；重启后为 Disabled"
            else
                warn "SELinux 配置已写入 disabled，但当前会话 setenforce 0 失败；重启后生效"
            fi
        else
            log "SELinux 当前运行时状态: ${before:-未知}；配置文件已设为 disabled（重启后完全生效）"
        fi
    fi
}

configure_console_autologin() {
    local dropin_dir="/etc/systemd/system/getty@tty1.service.d"
    local dropin="$dropin_dir/10-hadoop-cluster-setup.conf"
    local marker="# Managed by hadoop-cluster-setup for console autologin"
    local agetty=""

    if [[ "${ENABLE_CONSOLE_AUTOLOGIN:-no}" != "yes" ]]; then
        if [[ -f "$dropin" ]] && grep -qF "$marker" "$dropin"; then
            rm -f "$dropin"
            rmdir "$dropin_dir" 2>/dev/null || true
            systemctl daemon-reload
            log "已按配置移除本脚本添加的 tty1 root 自动登录"
        fi
        return 0
    fi

    agetty="$(command -v agetty 2>/dev/null || true)"
    if [[ -z "$agetty" || ! -x "$agetty" ]]; then
        warn "找不到 agetty，跳过笔记中的 tty1 root 自动登录配置"
        return 0
    fi
    log "按笔记配置文本控制台 tty1 自动以 root 登录（drop-in，重启后生效）"
    install -d -m 0755 -o root -g root "$dropin_dir"
    if [[ -e "$dropin" ]] && ! grep -qF "$marker" "$dropin"; then
        backup_once "$dropin" getty-tty1-autologin.original
    fi
    TMP_FILE="$(mktemp "$dropin_dir/hadoop-autologin.XXXXXX")"
    {
        printf '%s\n' "$marker"
        printf '[Service]\n'
        printf 'ExecStart=\n'
        printf 'ExecStart=-%s --autologin %s --noclear %%I $TERM\n' "$agetty" "$SSH_USER"
    } > "$TMP_FILE"
    chown root:root "$TMP_FILE"
    chmod 0644 "$TMP_FILE"
    mv -f "$TMP_FILE" "$dropin"
    TMP_FILE=""
    restore_selinux_context -F "$dropin"
    systemctl daemon-reload
    log "tty1 自动登录 drop-in 已写入 $dropin"
}

main() {
    local current_name=""

    if (( $# != 1 )); then
        usage >&2
        exit 1
    fi
    case "$1" in
        -h|--help) usage; exit 0 ;;
    esac

    validate_config
    require_root
    require_cmd ip awk grep sed hostname getent systemctl timedatectl ssh-keygen
    TARGET_NAME="$1"
    node_exists "$TARGET_NAME" || die "节点 '$TARGET_NAME' 不在 cluster.conf 中"
    # fixed 直接采用配置表；auto 模式下每个节点才根据当前共享网络独立推导。
    resolve_network
    NODE_IP="$(node_ip "$TARGET_NAME")"
    if [[ "$TARGET_NAME" == "$MASTER_HOST" ]]; then IS_MASTER="yes"; else IS_MASTER="no"; fi

    current_name="$(hostname -s)"
    if [[ "$current_name" != "$TARGET_NAME" ]]; then
        die "本机当前主机名是 '$current_name'，与要配置的节点 '$TARGET_NAME' 不一致。请先在本机控制台运行 bootstrap-node.sh --node $TARGET_NAME，不要把角色应用错机器。"
    fi

    log "开始配置节点 $TARGET_NAME（$NODE_IP，主节点=$IS_MASTER）"
    update_hosts
    ensure_node_ssh
    ensure_chrony_installed
    install_extra_tools
    update_chrony
    disable_firewall
    disable_selinux
    configure_console_autologin
    log "节点 $TARGET_NAME 配置完成"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
