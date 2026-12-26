#!/usr/bin/env bash
# ============================================================
# 第一阶段：在“每台从模板复制/克隆出来的 CentOS 8 虚拟机控制台”里运行一次。
#   sudo bash bootstrap-node.sh --node master
#   sudo bash bootstrap-node.sh --node slave1
#   ...
# 作用：重新生成唯一身份、主机名、SSH 主机密钥；按 cluster.conf 设置静态 IP；
#       按实训笔记允许 root 公钥/密码远程登录（密码只在首次 ssh-copy-id 时需要）。
# 注意：本脚本会重置 machine-id 并重新生成 SSH 主机密钥，供配置阶段使用。
# ============================================================
set -Eeuo pipefail
shopt -s inherit_errexit

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=cluster.conf
source "$SCRIPT_DIR/cluster.conf"

usage() {
    cat <<'EOF'
用法:
  sudo bash bootstrap-node.sh --node <主机名>   在目标虚拟机本地控制台初始化该节点
  bash bootstrap-node.sh --check-config        只检查 cluster.conf 并打印拓扑，不改系统
  bash bootstrap-node.sh --help

示例:
  sudo bash bootstrap-node.sh --node master
  sudo bash bootstrap-node.sh --node slave1

当前 cluster.conf 默认是单机多虚拟机方案：
  * 三台虚拟机在同一台 Windows 的 VMware Workstation 中运行，网卡都选 NAT(VMnet8)。
  * VMnet8 网段 192.168.217.0/24，网关 192.168.217.2（不响应 ping 属正常）；
    静态地址是 DHCP 池外的 192.168.217.101 ~ .103（master 是 .101）。
  * 必须在虚拟机自己的控制台（或 VMware 窗口）里运行，不能通过 SSH 运行：
    换 IP 会断开 SSH。每台克隆机只运行一次，会重置 machine-id / SSH 主机密钥。

也支持 NETWORK_MODE=auto 的共享热点方案：读取当前默认网关/前缀，把节点按顺序分到
子网末尾的可用地址（此时才要求能 ping 通热点网关）。本任务当前不需要 auto。
EOF
}

ensure_root_sshd_login() {
    local cfg="/etc/ssh/sshd_config"
    local tmp=""
    local backup_dir="$STATE_DIR/backup"

    [[ -f "$cfg" ]] || die "找不到 $cfg，无法配置 root 远程登录"
    install -d -m 0700 -o root -g root "$backup_dir"
    if [[ ! -e "$backup_dir/sshd_config.original" ]]; then
        cp -a "$cfg" "$backup_dir/sshd_config.original"
    fi

    # 按笔记“远程登录配置”：允许 root 远程登录。密码登录只为首次 ssh-copy-id 提供入口，
    # 装好公钥后的编排/Hadoop 启停都走公钥。托管块放最前，OpenSSH 取首次出现的值。
    tmp="$(mktemp /etc/ssh/sshd_config.hadoop.XXXXXX)"
    {
        printf '%s\n' "$SSHD_BEGIN"
        printf '# 实验环境：允许 root 远程登录（首次密码认证仅用于自动装入公钥）\n'
        printf 'Port %s\n' "$SSH_PORT"
        printf 'PermitRootLogin yes\n'
        printf 'PubkeyAuthentication yes\n'
        printf 'PasswordAuthentication yes\n'
        printf '%s\n' "$SSHD_END"
        awk -v begin="$SSHD_BEGIN" -v end="$SSHD_END" '
            $0 == begin { inside = 1; next }
            $0 == end   { inside = 0; next }
            !inside     { print }
        ' "$cfg"
    } > "$tmp"
    chown root:root "$tmp"
    chmod 0600 "$tmp"
    if ! sshd -t -f "$tmp"; then
        rm -f "$tmp"
        die "生成的 sshd 配置未通过语法检查，原配置保持不变"
    fi
    mv -f "$tmp" "$cfg"
    restore_selinux_context -F "$cfg"
    log "已按实训流程配置 PermitRootLogin yes / PubkeyAuthentication yes / PasswordAuthentication yes"
}

generate_machine_id() {
    local old_id="" new_id=""
    log "重新生成该虚拟机独有的 machine-id（克隆机原先可能有重复）"
    old_id="$(cat /etc/machine-id 2>/dev/null || true)"
    rm -f /etc/machine-id /var/lib/dbus/machine-id
    systemd-machine-id-setup
    new_id="$(cat /etc/machine-id 2>/dev/null || true)"
    [[ "$new_id" =~ ^[0-9a-f]{32}$ ]] || die "machine-id 生成失败（当前值: '$new_id'）"
    if [[ -n "$old_id" && "$new_id" == "$old_id" ]]; then
        die "machine-id 没有变化；请确认克隆机不是只读文件系统，或重试 systemd-machine-id-setup"
    fi
    if [[ -d /var/lib/dbus ]]; then
        ln -sf /etc/machine-id /var/lib/dbus/machine-id
    fi
    log "machine-id 已更新为 ${new_id:0:8}…（完整值已写入 /etc/machine-id）"
}

regenerate_host_keys() {
    log "重新生成该虚拟机独有的 SSH 主机密钥"
    rm -f /etc/ssh/ssh_host_*_key /etc/ssh/ssh_host_*_key.pub
    ssh-keygen -A
    ensure_root_sshd_login
    systemctl enable sshd >/dev/null 2>&1 || true
    systemctl restart sshd
    if ! systemctl is-active --quiet sshd; then
        die "sshd 未能启动；请运行 systemctl status sshd 查看原因"
    fi
    if ! sshd -T | grep -E '^permitrootlogin yes$' >/dev/null; then
        die "sshd 已重启，但有效配置不是 PermitRootLogin yes；请检查 sshd -T"
    fi
    log "sshd 已使用新的主机密钥运行，并允许 root 远程登录"
}

detect_nic() {
    local configured="${NIC:-auto}"
    local default_nic=""
    local -a candidates=()

    if [[ "$configured" != "auto" ]]; then
        [[ -d "/sys/class/net/$configured" ]] || die "NIC=$configured 不存在；可用网卡: $(printf '%s ' /sys/class/net/* | sed 's#/sys/class/net/##g')"
        printf '%s\n' "$configured"
        return 0
    fi

    default_nic="$(ip -o -4 route show default 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="dev" && !done) { print $(i+1); done=1 }}')"
    if [[ -n "$default_nic" && -d "/sys/class/net/$default_nic" ]]; then
        printf '%s\n' "$default_nic"
        return 0
    fi

    mapfile -t candidates < <(nmcli -t -f DEVICE,TYPE,STATE device status 2>/dev/null | awk -F: '$2=="ethernet" && $3 ~ /^connected/ {print $1}')
    if (( ${#candidates[@]} == 1 )); then
        printf '%s\n' "${candidates[0]}"
        return 0
    fi
    if (( ${#candidates[@]} == 0 )); then
        die "未找到已连接的以太网卡；请在虚拟机设置中连接网络适配器，并确认 nmcli device status"
    fi
    die "检测到多个候选网卡: ${candidates[*]}；请在 cluster.conf 中明确设置 NIC=<网卡名>"
}

check_fixed_gateway_matches() {
    local nic="$1"
    local current_gw=""

    current_gw="$(ip -o -4 route show default dev "$nic" 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="via") { print $(i+1); exit }}')"
    if [[ -n "$current_gw" && "$current_gw" != "$NET_GATEWAY" ]]; then
        die "拒绝改网：$nic 当前默认网关是 $current_gw，而 cluster.conf 的 fixed 网关是 $NET_GATEWAY。请检查 VMware 虚拟网络编辑器中的 VMnet8 网段，以及虚拟机网络适配器是否选为 NAT。"
    fi
}

# 换成静态地址前，先保存当前 DHCP 下发的 DNS，再追加配置里的备用 DNS（去重）。
collect_dns_list() {
    local nic="$1"
    local gateway="$2"
    local ns
    local -a from_resolv=() configured=() result=()

    mapfile -t from_resolv < <(awk '$1 == "nameserver" { print $2 }' /etc/resolv.conf 2>/dev/null || true)
    configured=("${DNS_SERVERS[@]}" "$gateway")
    for ns in "${from_resolv[@]}" "${configured[@]}"; do
        ipv4_is_valid "$ns" || continue
        [[ "$ns" == 127.* ]] && continue
        if [[ " ${result[*]-} " != *" $ns "* ]]; then
            result+=("$ns")
        fi
    done
    # 最多保留 4 个，避免把很多 DHCP 选项全部写进连接配置。
    (( ${#result[@]} > 4 )) && result=("${result[@]:0:4}")
    printf '%s\n' "${result[*]}"
}

require_pingable_gateway() {
    local gateway="$1"

    if ! ping -c 2 -W 2 "$gateway" >/dev/null 2>&1; then
        die "ping 不通配置的网关 $gateway，尚未修改任何网络或身份配置。auto 热点模式要求网关响应 ping；请检查热点连接、桥接和 DHCP。单机 VMnet8 NAT 的网关不响应 ping 属正常，应使用 NETWORK_MODE=fixed。"
    fi
    log "配置的网关 $gateway ping 可达"
}

apply_static_network() {
    local target_name="$1"
    local target_ip="$2"
    local nic="$3"
    local dns_list="$4"
    local gateway="$RESOLVED_GATEWAY"
    local prefix="$RESOLVED_PREFIX"
    local con=""
    local new_con="hadoop-${nic}"
    local address="${target_ip}/${prefix}"
    local ok=0
    local attempt
    local active_addrs=""

    [[ -n "${SSH_CONNECTION:-}" ]] && die "检测到当前通过 SSH 会话运行。更换 IP 会断开连接；请到 VMware 虚拟机窗口的控制台运行本脚本。"

    log "网卡 $nic：把当前 DHCP 连接改为静态地址 $address，网关 $gateway，DNS: ${dns_list:-无}"
    con="$(nmcli -g GENERAL.CONNECTION device show "$nic")"
    if [[ -z "$con" || "$con" == "--" ]]; then
        con="$new_con"
        if nmcli -g connection.id connection show "$con" >/dev/null 2>&1; then
            log "重新使用已有连接配置 '$con'"
            nmcli connection modify "$con" \
                ipv4.method manual ipv4.addresses "$address" ipv4.gateway "$gateway" \
                ipv4.dns "$dns_list" ipv4.ignore-auto-dns yes connection.autoconnect yes
        else
            log "该网卡当前没有活动的 NetworkManager 连接，创建连接配置 '$con'"
            nmcli connection add type ethernet ifname "$nic" con-name "$con" \
                ipv4.method manual ipv4.addresses "$address" ipv4.gateway "$gateway" \
                ipv4.dns "$dns_list" ipv4.ignore-auto-dns yes connection.autoconnect yes >/dev/null
        fi
    else
        log "更新当前活动连接 '$con'（原 DHCP/其他地址会被替换）"
        nmcli connection modify "$con" \
            ipv4.method manual ipv4.addresses "$address" ipv4.gateway "$gateway" \
            ipv4.dns "$dns_list" ipv4.ignore-auto-dns yes connection.autoconnect yes
    fi

    log "激活 '$con'（网络会短暂中断）"
    nmcli connection up "$con"

    for (( attempt = 0; attempt < 30; attempt++ )); do
        active_addrs="$(ip -o -4 addr show dev "$nic" 2>/dev/null | awk '{print $4}')"
        if grep -Fxq "$address" <<< "$active_addrs"; then
            ok=1
            break
        fi
        sleep 0.5
    done
    if (( ok == 0 )); then
        die "未在 $nic 上看到目标地址 $address（当前: ${active_addrs:-无}）。请在本机控制台检查 nmcli connection show '$con' 与 journalctl -u NetworkManager"
    fi

    if ! ip -o -4 route show default dev "$nic" | awk -v gw="$gateway" '{for (i=1; i<=NF; i++) if ($i=="via" && $(i+1)==gw) found=1} END {exit !found}'; then
        die "静态地址已生效，但没有经由 $gateway 的默认路由；请检查网关与 NetworkManager 配置"
    fi
    log "静态网络已生效：$target_name = $address，默认网关 $gateway"
}

main() {
    local mode="bootstrap"
    local target_name=""
    local target_ip=""
    local target_nic=""
    local target_dns=""
    local mac=""
    local os_id="" os_version=""

    while (( $# > 0 )); do
        case "$1" in
            --node)
                (( $# >= 2 )) || die "--node 需要跟一个主机名"
                target_name="$2"
                shift 2
                ;;
            --check-config)
                mode="check"
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                usage >&2
                die "未知参数: $1"
                ;;
        esac
    done

    validate_config

    if [[ "$mode" == "check" ]]; then
        print_topology
        if [[ "$NETWORK_MODE" == "auto" ]]; then
            printf 'auto 模式：实际静态地址在第一阶段根据当前桥接热点的 DHCP 网关/前缀自动计算；\n'
            printf '需要实际读取网卡，因此本只读检查不探测网络。\n'
        fi
        printf '配置检查通过。\n'
        exit 0
    fi

    require_root
    require_cmd nmcli ip ping awk grep sed hostnamectl systemd-machine-id-setup ssh-keygen systemctl flock sshd

    [[ -n "$target_name" ]] || { usage >&2; die "必须用 --node <主机名> 指定这台虚拟机是谁"; }
    node_exists "$target_name" || die "主机名 '$target_name' 不在 cluster.conf 的 NODES 中"

    # fixed 直接使用 cluster.conf 的地址表；auto 才需要读取当前共享网络。
    resolve_network
    target_ip="$(node_ip "$target_name")"

    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        source /etc/os-release
        os_id="${ID:-}"
        os_version="${VERSION_ID:-}"
    fi
    if [[ "$os_id" != "centos" || ! "$os_version" =~ ^(7|8)(\.|$) ]]; then
        die "本脚本支持 CentOS 7/8；检测到 ID=${os_id:-未知} VERSION_ID=${os_version:-未知}"
    fi

    exec 9>/run/hadoop-cluster-setup-bootstrap.lock
    flock -n 9 || die "另一个初始化进程正在运行；请等待它结束"

    log "开始初始化节点 $target_name（将使用地址 $target_ip/$RESOLVED_PREFIX）"
    target_nic="$(detect_nic)"
    log "本次使用网关 $RESOLVED_GATEWAY/$RESOLVED_PREFIX，网卡 $target_nic，当前 MAC $(cat "/sys/class/net/$target_nic/address")"
    if [[ "$NETWORK_MODE" == "fixed" ]]; then
        check_fixed_gateway_matches "$target_nic"
    else
        log "auto 模式只负责把本机接入同一热点网段；请确认此网关属于热点，而不是某台电脑私有的 VMnet8 NAT"
    fi
    target_dns="$(collect_dns_list "$target_nic" "$RESOLVED_GATEWAY")"
    if [[ "$NETWORK_MODE" == "auto" ]]; then
        require_pingable_gateway "$RESOLVED_GATEWAY"
    else
        log "fixed 模式：VMnet8 NAT 网关 $RESOLVED_GATEWAY 不要求响应 ping，将校验地址与默认路由"
    fi

    generate_machine_id
    regenerate_host_keys

    log "设置主机名为 $target_name"
    hostnamectl set-hostname "$target_name"
    if [[ "$(hostname -s)" != "$target_name" ]]; then
        warn "hostname -s 当前返回 '$(hostname -s)'，与本机期望的 $target_name 不同；配置阶段会再次核验"
    fi

    apply_static_network "$target_name" "$target_ip" "$target_nic" "$target_dns"
    if [[ "$NETWORK_MODE" == "auto" ]]; then
        require_pingable_gateway "$RESOLVED_GATEWAY"
    fi

    install -d -m 0755 -o root -g root "$STATE_DIR"
    printf '%s\n' "$NETWORK_MODE" > "$STATE_DIR/network_mode"
    printf '%s\n' "$target_name" > "$STATE_DIR/node"
    printf '%s\n' "$target_nic" > "$STATE_DIR/nic"
    printf '%s\n' "$target_ip" > "$STATE_DIR/ip"
    printf '%s\n' "$RESOLVED_GATEWAY" > "$STATE_DIR/gateway"
    printf '%s\n' "$RESOLVED_PREFIX" > "$STATE_DIR/prefix"
    mac="$(cat "/sys/class/net/$target_nic/address")"

    printf '\n'
    log "节点本地初始化完成"
    printf '  主机名     : %s\n' "$target_name"
    printf '  IP/前缀    : %s/%s\n' "$target_ip" "$RESOLVED_PREFIX"
    printf '  网关/DNS   : %s / %s\n' "$RESOLVED_GATEWAY" "$target_dns"
    printf '  网卡/MAC   : %s / %s\n' "$target_nic" "$mac"
    printf '  machine-id : %s\n' "$(cat /etc/machine-id)"
    printf '  root SSH   : PermitRootLogin yes（首次装入公钥后日常使用公钥免密）\n'
    printf '\n'
    printf '下一步：在 master 上把整个脚本目录放好，并以 root 运行：\n'
    printf '  sudo bash setup-cluster.sh\n'
    printf '提示：重复运行本脚本会再次更换该机 machine-id 和 SSH 主机密钥，加入集群后不要重复运行。\n'
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
