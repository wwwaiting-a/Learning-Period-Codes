#!/usr/bin/env bash
# ============================================================
# 第二阶段（主节点编排）：在 master 上以 root 运行一次。
#   sudo bash setup-cluster.sh
# 前置条件（单机多虚拟机）：同一台 Windows 上的 VMware 中运行 3 台 CentOS 8 虚拟机，
#           网络都用 NAT(VMnet8)，都已在各自控制台执行过 bootstrap-node.sh，静态 IP 已生效且能互相 ping 通。
# 作用：建立 SSH 信任并配置所有节点的主机名映射、chrony、firewalld、SSH 免密，
#       最后实际验证连通性和时间同步状态。不会修改 Hadoop 的 XML 配置。
# ============================================================
set -Eeuo pipefail
shopt -s inherit_errexit

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=cluster.conf
source "$SCRIPT_DIR/cluster.conf"

MASTER_IP=""
MASTER_SSH_KEY="/root/.ssh/hadoop_cluster_ed25519"
KNOWN_HOSTS=""
SYNC_WAIT=35
WARNINGS=0
FAILURES=0
SSH_OPTS=()
PUB_KEYS=()
declare -A SYNC_STATUS=()
declare -A SSH_STATUS=()

usage() {
    cat <<'EOF'
用法（必须在 master 虚拟机里、以 root 运行）:
  sudo bash setup-cluster.sh               建立信任并配置/验证整个集群
  bash setup-cluster.sh --check-config     只校验 cluster.conf 并打印拓扑
  bash setup-cluster.sh --help

首次执行时，ssh-copy-id 会依次要求输入每个从机的 root 密码（仅用于安装主节点公钥）；
安装成功后，后续连接与 Hadoop 启动都不再需要密码。
EOF
}

ssh_run() {
    local ip="$1"
    local remote_command="$2"
    ssh "${SSH_OPTS[@]}" -o BatchMode=yes -p "$SSH_PORT" "${SSH_USER}@${ip}" "$remote_command"
}

ensure_master_key() {
    install -d -m 0700 -o root -g root /root/.ssh
    if [[ ! -f "$MASTER_SSH_KEY" ]]; then
        log "生成主节点集群编排密钥 $MASTER_SSH_KEY（无口令 ed25519）"
        ssh-keygen -q -t ed25519 -N "" -C "root@${MASTER_HOST}-hadoop-cluster" -f "$MASTER_SSH_KEY"
    fi
    if [[ ! -f "${MASTER_SSH_KEY}.pub" ]]; then
        ssh-keygen -y -f "$MASTER_SSH_KEY" > "${MASTER_SSH_KEY}.pub"
    fi
    chmod 0600 "$MASTER_SSH_KEY"
    chmod 0644 "${MASTER_SSH_KEY}.pub"
    log "主节点公钥指纹: $(ssh-keygen -lf "${MASTER_SSH_KEY}.pub" | awk '{print $2}')"
}

authorize_pubkeys_local() {
    local key=""
    install -d -m 0700 -o root -g root /root/.ssh
    touch /root/.ssh/authorized_keys
    chmod 0600 /root/.ssh/authorized_keys
    for key in "${PUB_KEYS[@]}"; do
        if ! grep -qxF -- "$key" /root/.ssh/authorized_keys; then
            printf '%s\n' "$key" >> /root/.ssh/authorized_keys
        fi
    done
    restore_selinux_context -R /root/.ssh
}

bootstrap_master_to_workers() {
    local entry name ip

    for entry in "${NODES[@]}"; do
        read -r name ip <<< "$entry"
        [[ "$name" == "$MASTER_HOST" ]] && continue
        if ! ping -c 2 -W 2 "$ip" >/dev/null 2>&1; then
            die "master ping 不通 $name 的新静态地址 $ip。请先确认该从机第一阶段已完成、使用 NAT(VMnet8) 且处于同一台宿主机的同一个虚拟网络中，并手工 ping $ip；连通后再重跑 setup-cluster.sh。"
        fi
        if ssh_run "$ip" true >/dev/null 2>&1; then
            log "SSH 主节点 -> $name ($ip) 已可用，跳过密码拷贝"
            continue
        fi
        log "首次建立到 $name ($ip) 的免密登录：ssh-copy-id 会提示输入该从机的 root 密码"
        if ! ssh-copy-id -i "${MASTER_SSH_KEY}.pub" -p "$SSH_PORT" \
            -o IdentitiesOnly=yes \
            -o "UserKnownHostsFile=$KNOWN_HOSTS" \
            -o StrictHostKeyChecking=accept-new \
            -o ConnectTimeout=10 \
            "${SSH_USER}@${ip}"; then
            die "无法把主节点公钥安装到 $name ($ip)。请确认该从机已启动、IP 正确、sshd 正在运行、root 密码正确且当前允许 root 密码登录（仅首次装入公钥时需要）。"
        fi
        if ! ssh_run "$ip" true; then
            die "公钥拷贝命令已返回，但主节点仍无法免密 SSH 到 $name ($ip)。请从 master 手工执行: ssh -v ${SSH_USER}@${ip}"
        fi
        log "SSH 主节点 -> $name 免密登录已验证"
    done
}

collect_and_validate_identity() {
    local entry name ip info=""
    local -a fields=()
    local machine_id="" mac="" state_nic=""
    local -A machine_owner=()
    local -A mac_owner=()
    local host_name=""

    log "收集各节点 machine-id 与集群网卡 MAC，确认克隆机身份不重复"
    for entry in "${NODES[@]}"; do
        read -r name ip <<< "$entry"
        if [[ "$name" == "$MASTER_HOST" ]]; then
            if [[ ! -r "$STATE_DIR/nic" ]]; then
                die "本机缺少 $STATE_DIR/nic；请先在 master 控制台重新运行 bootstrap-node.sh --node master"
            fi
            host_name="$(hostname -s)"
            machine_id="$(cat /etc/machine-id 2>/dev/null || true)"
            state_nic="$(cat "$STATE_DIR/nic")"
            mac="$(cat "/sys/class/net/${state_nic}/address" 2>/dev/null || true)"
            info="$(printf '%s\n%s\n%s\n%s' "$host_name" "$machine_id" "$state_nic" "$mac")"
        else
            if ! info="$(ssh_run "$ip" 'printf "%s\n" "$(hostname -s)"; cat /etc/machine-id; n=$(cat /var/lib/hadoop-cluster-setup/nic); printf "%s\n" "$n"; cat "/sys/class/net/$n/address"')"; then
                die "无法从 $name ($ip) 读取身份信息；请确认该从机已运行 bootstrap-node.sh --node $name"
            fi
        fi
        fields=()
        mapfile -t fields <<< "$info"
        if (( ${#fields[@]} != 4 )); then
            die "从 $name 读到的身份信息不是预期 4 行（主机名/machine-id/网卡/MAC）；请重新在 $name 运行第一阶段"
        fi
        host_name="${fields[0]}"
        machine_id="${fields[1]}"
        state_nic="${fields[2]}"
        mac="${fields[3],,}"
        if [[ "$host_name" != "$name" ]]; then
            die "$ip 上报的主机名是 '$host_name'，不是预期的 '$name'；请检查是否把节点或 IP 对应错了"
        fi
        if [[ ! "$machine_id" =~ ^[0-9a-f]{32}$ ]]; then
            die "$name 的 machine-id 格式异常: '${machine_id:-空}'；请在 $name 控制台重跑 bootstrap-node.sh --node $name"
        fi
        if [[ ! "$mac" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]]; then
            die "$name 的网卡 MAC 格式异常: '${mac:-空}'（网卡 '${state_nic:-空}'）；请重跑第一阶段"
        fi
        if [[ -n "${machine_owner[$machine_id]:-}" ]]; then
            die "machine-id 重复：$name 与 ${machine_owner[$machine_id]} 相同（克隆后未重新初始化）。请在 $name 控制台重新运行 bootstrap-node.sh --node $name 后再运行本脚本。"
        fi
        if [[ -n "${mac_owner[$mac]:-}" ]]; then
            die "MAC 地址重复：$name 与 ${mac_owner[$mac]} 都是 $mac，同一虚拟网络会出现通信异常。请关闭这两台虚拟机，在 VMware 虚拟硬件设置中为其中一台重新生成 MAC 地址后再开机，并在该机控制台重跑 bootstrap-node.sh --node $name。"
        fi
        machine_owner["$machine_id"]="$name"
        mac_owner["$mac"]="$name"
        SYNC_STATUS["$name"]="未检测"
        SSH_STATUS["$name"]="未检测"
        log "  $name: machine-id=${machine_id:0:8}… MAC=$mac（唯一性检查通过）"
    done
}

sync_payload_to_workers() {
    local entry name ip

    log "把配置文件和节点配置脚本同步到全部从机的 $REMOTE_DIR"
    for entry in "${NODES[@]}"; do
        read -r name ip <<< "$entry"
        [[ "$name" == "$MASTER_HOST" ]] && continue
        if ! tar -C "$SCRIPT_DIR" -cf - cluster.conf configure-node.sh lib/common.sh lib/filter_hosts.awk \
            | ssh_run "$ip" "install -d -m 0755 '$REMOTE_DIR' && tar --no-same-owner --no-same-permissions -C '$REMOTE_DIR' -xf -"; then
            die "同步脚本到 $name ($ip) 失败"
        fi
        log "  已同步 -> $name"
    done
}

apply_configuration_everywhere() {
    local entry name ip

    log "在 master 本机应用配置"
    bash "$SCRIPT_DIR/configure-node.sh" "$MASTER_HOST"
    for entry in "${NODES[@]}"; do
        read -r name ip <<< "$entry"
        [[ "$name" == "$MASTER_HOST" ]] && continue
        log "通过 SSH 配置 $name ($ip)"
        if ! ssh_run "$ip" "bash '$REMOTE_DIR/configure-node.sh' '$name'"; then
            die "节点 $name 配置失败，详见上方输出；修复后可在 master 重新运行 sudo bash setup-cluster.sh"
        fi
    done
}

collect_node_public_keys() {
    local entry name ip pub=""
    local master_pub=""

    log "收集全部 ${#NODES[@]} 个节点各自的 SSH 公钥（只收集公钥，不复制任何私钥）"
    master_pub="$(cat "${MASTER_SSH_KEY}.pub")"
    [[ "$master_pub" == ssh-ed25519\ * ]] || die "主节点公钥格式不正确"
    PUB_KEYS=("$master_pub")
    for entry in "${NODES[@]}"; do
        read -r name ip <<< "$entry"
        [[ "$name" == "$MASTER_HOST" ]] && continue
        if ! pub="$(ssh_run "$ip" "cat '$NODE_SSH_KEY.pub'")"; then
            die "无法读取 $name 的节点 SSH 公钥"
        fi
        [[ "$pub" == ssh-ed25519\ * ]] || die "$name 返回的节点 SSH 公钥格式不正确"
        PUB_KEYS+=("$pub")
    done
    (( ${#PUB_KEYS[@]} == ${#NODES[@]} )) || die "收集到的公钥数量与节点数不一致"
}

install_authorized_keys_everywhere() {
    local entry name ip
    local remote_cmd=''

    # 本机：authorized_keys 可能已有 ssh-copy-id/以前运行留下的内容，只去重追加托管公钥。
    authorize_pubkeys_local

    remote_cmd='umask 077
install -d -m 0700 /root/.ssh
touch /root/.ssh/authorized_keys
chmod 0600 /root/.ssh/authorized_keys
while IFS= read -r key; do
    [ -n "$key" ] || continue
    grep -qxF -- "$key" /root/.ssh/authorized_keys || printf "%s\n" "$key" >> /root/.ssh/authorized_keys
done
if command -v restorecon >/dev/null 2>&1; then restorecon -R /root/.ssh >/dev/null 2>&1 || true; fi
exit 0'

    for entry in "${NODES[@]}"; do
        read -r name ip <<< "$entry"
        [[ "$name" == "$MASTER_HOST" ]] && continue
        if ! printf '%s\n' "${PUB_KEYS[@]}" | ssh_run "$ip" "$remote_cmd"; then
            die "向 $name 分发公钥失败"
        fi
        log "  已向 $name 授权全部节点的公钥"
    done
}

verify_ssh_mesh() {
    local src="" dst="" src_ip=""
    local ok=0 total=0
    local names="${NODE_NAMES[*]}"
    local result=""
    local fail=false

    log "验证免密 SSH：每个节点都用普通 ssh 主机名方式连接全部节点（不只是编排密钥）"
    for src in "${NODE_NAMES[@]}"; do
        if [[ "$src" == "$MASTER_HOST" ]]; then
            ok=0
            total=0
            for dst in "${NODE_NAMES[@]}"; do
                total=$((total + 1))
                if ssh -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR "$dst" true; then
                    ok=$((ok + 1))
                else
                    printf '  SSH 失败: %s -> %s\n' "$src" "$dst" >&2
                fi
            done
            if (( ok == total )); then
                SSH_STATUS["$src"]="通过 ($ok/$total)"
                log "  $src: 免密 SSH 通过 ($ok/$total)"
            else
                SSH_STATUS["$src"]="失败 ($ok/$total)"
                printf '  从 %s 连接其他节点失败，请手工运行 ssh -vvv <主机名> 排查\n' "$src" >&2
                FAILURES=$((FAILURES + 1))
            fi
        else
            src_ip="$(node_ip "$src")"
            # shellcheck disable=SC2016
            result="$(ssh_run "$src_ip" '
                ok=0
                total=0
                for dst in '"$names"'; do
                    total=$((total + 1))
                    if ssh -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR "$dst" true 2>/dev/null; then
                        ok=$((ok + 1))
                    else
                        printf "FAIL:%s " "$dst" >&2
                    fi
                done
                printf "%s/%s" "$ok" "$total"
                [ "$ok" -eq "$total" ]
            ')" && fail=false || fail=true
            if [[ "$fail" == "false" ]]; then
                SSH_STATUS["$src"]="通过 ($result)"
                log "  $src: 免密 SSH 通过 ($result)"
            else
                SSH_STATUS["$src"]="失败 (${result:-无输出})"
                printf '  从 %s 连接其他节点失败；当前成功 %s\n' "$src" "${result:-无输出}" >&2
                FAILURES=$((FAILURES + 1))
            fi
        fi
    done
}

chrony_ok_local() {
    chronyc tracking 2>/dev/null | grep -E '^Leap status[[:space:]]*:[[:space:]]*Normal' >/dev/null
}

chrony_summary_local() {
    chronyc -n tracking 2>/dev/null | grep -E '^(Reference ID|Stratum|Leap status)' | tr '\n' '; ' || true
}

wait_chrony_local() {
    local i
    for (( i = 1; i <= SYNC_WAIT; i++ )); do
        if chrony_ok_local; then
            return 0
        fi
        sleep 1
    done
    return 1
}

wait_chrony_remote() {
    local ip="$1"
    local remote_cmd=""
    printf -v remote_cmd 'for i in $(seq 1 %d); do if chronyc tracking 2>/dev/null | grep -Eq "Leap status[[:space:]]*:[[:space:]]*Normal"; then exit 0; fi; sleep 1; done; exit 1' "$SYNC_WAIT"
    ssh_run "$ip" "$remote_cmd"
}

verify_time_sync() {
    local name="" ip="" summary=""

    log "验证时间同步（每个节点最多等待 ${SYNC_WAIT}s；刚启动时 chrony 需要几秒到几十秒）"
    for name in "${NODE_NAMES[@]}"; do
        ip="$(node_ip "$name")"
        if [[ "$name" == "$MASTER_HOST" ]]; then
            if wait_chrony_local; then
                SYNC_STATUS["$name"]="Normal"
                summary="$(chrony_summary_local)"
                log "  $name: $(printf '%s' "$summary")"
            else
                SYNC_STATUS["$name"]="超时(见日志)"
                summary="$(chrony_summary_local)"
                printf '警告: master 在 %ss 内 Leap status 未到 Normal。若上游 NTP 不通，主节点可能仍在本地兜底授时；请运行 chronyc tracking、chronyc sources -v 检查。%s\n' "$SYNC_WAIT" "$summary" >&2
                WARNINGS=$((WARNINGS + 1))
            fi
        else
            if wait_chrony_remote "$ip"; then
                SYNC_STATUS["$name"]="Normal"
                summary="$(ssh_run "$ip" "chronyc -n tracking 2>/dev/null | grep -E '^(Reference ID|Stratum|Leap status)' | tr '\\n' '; '" || true)"
                log "  $name: $summary"
            else
                SYNC_STATUS["$name"]="超时"
                summary="$(ssh_run "$ip" "chronyc -n tracking 2>/dev/null | grep -E '^(Reference ID|Stratum|Leap status)' | tr '\\n' '; '" || true)"
                printf '  错误: %s 在 %ss 内未同步到主节点。当前: %s\n' "$name" "$SYNC_WAIT" "${summary:-无 tracking 输出}" >&2
                FAILURES=$((FAILURES + 1))
            fi
        fi
    done
}

print_summary() {
    local entry name ip

    printf '\n==================== 部署验证摘要 ====================\n'
    printf '%-8s %-15s %-18s %s\n' "节点" "IP" "chrony" "免密 SSH"
    for entry in "${NODES[@]}"; do
        read -r name ip <<< "$entry"
        printf '%-8s %-15s %-18s %s\n' "$name" "$ip" "${SYNC_STATUS[$name]:-未检测}" "${SSH_STATUS[$name]:-未检测}"
    done
    printf '警告: %d  失败: %d\n' "$WARNINGS" "$FAILURES"
    printf '已关闭 firewalld 的节点: 全部 %d 台（configure-node.sh 已逐机校验）\n' "${#NODES[@]}"
    printf '已关闭 SELinux 的节点: 全部 %d 台（配置文件 disabled，运行时 Permissive）\n' "${#NODES[@]}"
    printf '======================================================\n'
}

main() {
    local arg=""
    local os_id="" os_version=""

    for arg in "$@"; do
        case "$arg" in
            --check-config) ;; # 延后处理，先完成配置校验
            -h|--help) usage; exit 0 ;;
            *) usage >&2; die "未知参数: $arg" ;;
        esac
    done

    validate_config
    if (( $# > 0 )); then
        print_topology
        printf '配置检查通过。\n'
        exit 0
    fi

    require_root
    require_cmd ssh scp ssh-keygen ssh-copy-id tar ping awk grep sed ip cut hostname systemctl chronyc seq
    # fixed 模式直接采用 cluster.conf 的完整地址表；auto 模式才从当前共享网络推导。
    resolve_network
    MASTER_IP="$(node_ip "$MASTER_HOST")"

    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        source /etc/os-release
        os_id="${ID:-}"
        os_version="${VERSION_ID:-}"
    fi
    if [[ "$os_id" != "centos" || ! "$os_version" =~ ^(7|8)(\.|$) ]]; then
        die "本脚本支持 CentOS 7/8 主节点；检测到 ID=${os_id:-未知} VERSION_ID=${os_version:-未知}"
    fi
    if [[ "$(hostname -s)" != "$MASTER_HOST" ]]; then
        die "请在 master 主节点上运行本脚本：当前主机名是 '$(hostname -s)'，期望 '$MASTER_HOST'。如果这台机器还没初始化，请先在它的控制台运行 bootstrap-node.sh --node $MASTER_HOST"
    fi
    if ! ip -o -4 addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fx "$MASTER_IP" >/dev/null; then
        die "本机没有配置的 master 地址 $MASTER_IP；请先在 master 控制台运行 bootstrap-node.sh --node $MASTER_HOST 并确认静态地址已生效"
    fi

    install -d -m 0700 -o root -g root "$STATE_DIR"
    KNOWN_HOSTS="$STATE_DIR/known_hosts"
    : > "$KNOWN_HOSTS"
    chmod 0600 "$KNOWN_HOSTS"
    SSH_OPTS=(
        -i "$MASTER_SSH_KEY"
        -o IdentitiesOnly=yes
        -o "UserKnownHostsFile=$KNOWN_HOSTS"
        -o StrictHostKeyChecking=accept-new
        -o ConnectTimeout=8
        -o ServerAliveInterval=15
        -o ServerAliveCountMax=3
        -o LogLevel=ERROR
    )

    log "开始两阶段部署的第二阶段：主节点 $MASTER_HOST ($MASTER_IP)，共 ${#NODES[@]} 个节点"
    ensure_master_key
    PUB_KEYS=("$(cat "${MASTER_SSH_KEY}.pub")")
    authorize_pubkeys_local
    bootstrap_master_to_workers
    collect_and_validate_identity
    sync_payload_to_workers
    apply_configuration_everywhere
    collect_node_public_keys
    install_authorized_keys_everywhere
    verify_ssh_mesh
    verify_time_sync
    print_summary

    if (( FAILURES > 0 )); then
        die "配置已应用，但验证有 $FAILURES 项失败；请按上面的日志修复后再次运行本脚本。"
    fi
    if (( WARNINGS > 0 )); then
        log "配置完成，免密 SSH 全部通过；主节点时钟有警告，请按上面提示检查。"
    else
        log "配置完成：全部节点的免密 SSH 与 chrony 状态均验证通过。"
    fi
    log "现在可在 master 上测试: ssh slave1 hostname -s；从机也可免密 ssh master。"
    log "脚本不修改 Hadoop 的 XML 配置；tty1 自动登录与 SELinux Disabled 在下次重启后完全生效。"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
