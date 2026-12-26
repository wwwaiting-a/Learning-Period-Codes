#!/usr/bin/env bash
# ============================================================
# 配置前的只读检查（不要求 root，不修改任何网络设置）。
# 当前 cluster.conf：一台 Windows 上运行 3 台 CentOS 8 虚拟机，全部用 VMware NAT(VMnet8)。
# 在每台虚拟机的终端里运行（各自填自己的 --node 角色）：
#   bash preflight-network.sh --node master
#   bash preflight-network.sh --node slave1 192.168.217.128 192.168.217.129
# 可选的位置参数是其他虚拟机“当前 DHCP 地址”，脚本依次 ping 它们，验证 VM 之间互通。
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
用法（只读，不改配置）:
  bash preflight-network.sh [--node 本机主机名] [对端当前IP ...]

示例（单机多虚拟机、VMnet8 NAT）:
  bash preflight-network.sh --node master
  bash preflight-network.sh --node slave1 192.168.217.128 192.168.217.129

默认前提：
  1. 同一个 Windows 宿主机的 VMware Workstation 里已有 3 台 CentOS 8 虚拟机（1 主 + 2 从）。
  2. 每台虚拟机网络适配器选 NAT（VMnet8），且已经拿到 192.168.217.x 的 DHCP 地址。
  3. 三台虚拟网卡 MAC 各不相同；不是同一个 VM 的快照或不同物理电脑。

输出：
  当前网卡/MAC、当前 DHCP 地址、cluster.conf 中的固定网关和最终静态地址；
  ping 配置的网关（VMnet8 NAT 网关 192.168.217.2 不响应 ping 属正常，不作为失败）；
  以及给出的对端当前 IP。建议至少从 master 虚拟机 ping 其他虚拟机当前地址，全部互通后再配置。

若把 cluster.conf 改成 NETWORK_MODE=auto（多物理机热点场景），则要求能 ping 通热点网关。
EOF
}

main() {
    local node_name=""
    local nic=""
    local current_cidr=""
    local current_mac=""
    local ip=""
    local name=""
    local role=""
    local marker=""
    local failures=0
    local -a peer_ips=()

    while (( $# > 0 )); do
        case "$1" in
            --node)
                (( $# >= 2 )) || die "--node 需要跟一个主机名"
                node_name="$2"
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            -*)
                usage >&2
                die "未知参数: $1"
                ;;
            *)
                ipv4_is_valid "$1" || die "对端地址不是合法 IPv4: $1（这里填对端当前 DHCP 地址，不是规划地址）"
                peer_ips+=("$1")
                shift
                ;;
        esac
    done

    validate_config
    require_cmd ip ping awk
    if [[ -n "$node_name" ]]; then
        node_exists "$node_name" || die "主机名 '$node_name' 不在 cluster.conf 的 NODES 中"
    fi

    resolve_network
    nic="$(ip -o -4 route show default 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i=="dev" && !done) { print $(i+1); done=1 }}')"
    if [[ -z "$nic" && "${NIC:-auto}" != "auto" ]]; then
        nic="$NIC"
    fi
    [[ -n "$nic" ]] || die "没有默认路由/正在使用的网卡。请确认虚拟机网络适配器已选 NAT(VMnet8) 并通过 DHCP 拿到了 192.168.217.x 地址后重试"

    current_cidr="$(ip -o -4 addr show dev "$nic" scope global 2>/dev/null | awk 'NR==1 {print $4}')"
    if [[ -r "/sys/class/net/$nic/address" ]]; then
        current_mac="$(cat "/sys/class/net/$nic/address")"
    fi
    printf '\n========== 网络连通性只读预检（尚未修改网络）==========\n'
    printf '网络模式: %s\n' "$NETWORK_MODE"
    printf '网卡: %s（当前 MAC: %s）\n' "$nic" "${current_mac:-未知}"
    printf '当前 DHCP 地址: %s\n' "${current_cidr:-未取得}"
    printf '配置的网关: %s（前缀 /%s）\n' "$RESOLVED_GATEWAY" "$RESOLVED_PREFIX"
    if [[ "$NETWORK_MODE" == "fixed" && "$current_cidr" != 192.168.217.* ]]; then
        printf '提示：当前地址不在预期的 192.168.217.x/24。若这不是本机 VMnet8 网段，请核对虚拟网络编辑器和 cluster.conf。\n'
    fi
    if [[ -n "$node_name" ]]; then
        printf '本机节点名: %s\n' "$node_name"
    fi
    printf '\n按 cluster.conf 得到的最终静态地址（现在还没有应用）:\n'
    for name in "${NODE_NAMES[@]}"; do
        ip="$(node_ip "$name")"
        if [[ "$name" == "$MASTER_HOST" ]]; then role="master"; else role="slave"; fi
        marker=""
        if [[ -n "$node_name" && "$name" == "$node_name" ]]; then marker="  <== 本机"; fi
        printf '  %-8s %-15s %s%s\n' "$name" "$ip" "$role" "$marker"
    done

    printf '\n[1] 测试配置的网关 %s ...\n' "$RESOLVED_GATEWAY"
    if ping -c 2 -W 2 "$RESOLVED_GATEWAY" >/dev/null 2>&1; then
        printf '    OK：网关响应 ping\n'
    elif [[ "$NETWORK_MODE" == "auto" ]]; then
        printf '    失败：热点模式下网关必须可达。请检查热点连接、桥接模式、热点 DHCP 和 AP 隔离。\n' >&2
        failures=$((failures + 1))
    else
        printf '    网关不响应 ping：VMware VMnet8 NAT 网关通常不回复 ICMP，属正常，不作为失败条件。\n'
        printf '    固定地址是否可用以默认路由和虚拟机之间能否互通为准。\n'
    fi

    if (( ${#peer_ips[@]} == 0 )); then
        printf '\n[2] 未提供对端当前地址。建议在 master 虚拟机里手工 ping 其他虚拟机当前的 192.168.217.x 地址；\n'
        printf '    或者在各虚拟机运行本脚本，把其他虚拟机当前地址追加到命令行末尾再跑一次。\n'
    else
        printf '\n[2] ping 对端当前的地址（验证虚拟机之间通过虚拟交换机直接通信）...\n'
        for ip in "${peer_ips[@]}"; do
            if ping -c 2 -W 2 "$ip" >/dev/null 2>&1; then
                printf '    OK   %s\n' "$ip"
            else
                printf '    失败 %s\n' "$ip" >&2
                failures=$((failures + 1))
            fi
        done
    fi

    printf '\n======================================================\n'
    if (( failures > 0 )); then
        printf '预检未通过（%d 项失败）：先解决网络，不要运行 bootstrap-node.sh。\n' "$failures" >&2
        exit 1
    fi
    printf '预检检查完成。确认本机 DHCP 地址和 MAC、以及和其他虚拟机的 ping；均无误后，在各虚拟机自己的 VMware 控制台运行：\n'
    printf '  sudo bash bootstrap-node.sh --node %s\n' "${node_name:-<本机主机名>}"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
