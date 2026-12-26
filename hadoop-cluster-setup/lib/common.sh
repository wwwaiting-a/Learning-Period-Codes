# shellcheck shell=bash
# 公共函数库：由 bootstrap-node.sh / configure-node.sh / setup-cluster.sh 加载。
# 本文件不单独执行。

HOSTS_BEGIN="# >>> hadoop-cluster-setup managed hosts >>>"
HOSTS_END="# <<< hadoop-cluster-setup managed hosts <<<"
SSH_CONFIG_BEGIN="# >>> hadoop-cluster-setup managed ssh config >>>"
SSH_CONFIG_END="# <<< hadoop-cluster-setup managed ssh config <<<"
SSHD_BEGIN="# >>> hadoop-cluster-setup managed sshd >>>"
SSHD_END="# <<< hadoop-cluster-setup managed sshd <<<"
REMOTE_DIR="/opt/hadoop-cluster-setup"
STATE_DIR="${HADOOP_STATE_DIR:-/var/lib/hadoop-cluster-setup}"
NODE_SSH_KEY="/root/.ssh/hadoop_cluster_ed25519"

NODE_NAMES=()
declare -A NODE_IP_MAP=()
RESOLVED_GATEWAY=""
RESOLVED_PREFIX=""

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

warn() {
    printf '警告: %s\n' "$*" >&2
}

die() {
    printf '错误: %s\n' "$*" >&2
    exit 1
}

require_root() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        die "请使用 root 运行：sudo bash $0 ..."
    fi
}

require_cmd() {
    local cmd
    for cmd in "$@"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            die "缺少命令: $cmd"
        fi
    done
}

restore_selinux_context() {
    if command -v restorecon >/dev/null 2>&1; then
        if ! restorecon "$@" >/dev/null 2>&1; then
            warn "restorecon $* 失败；如系统启用了 SELinux，请手工检查该路径的上下文"
        fi
    fi
}

ipv4_is_valid() {
    local ip="${1:-}"
    local octet
    local -a octets=()

    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    IFS=. read -r -a octets <<< "$ip"
    for octet in "${octets[@]}"; do
        if (( 10#$octet > 255 )); then
            return 1
        fi
    done
    return 0
}

ipv4_to_int() {
    local ip="$1"
    local a b c d

    IFS=. read -r a b c d <<< "$ip"
    printf '%s\n' "$(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))"
}

int_to_ipv4() {
    local value=$(($1 & 0xFFFFFFFF))
    printf '%d.%d.%d.%d\n' \
        "$(( (value >> 24) & 255 ))" "$(( (value >> 16) & 255 ))" \
        "$(( (value >> 8) & 255 ))" "$(( value & 255 ))"
}

hostname_is_valid() {
    local name="${1:-}"
    local label
    local -a labels=()

    (( ${#name} >= 1 && ${#name} <= 63 )) || return 1
    [[ "$name" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] || return 1
    IFS=- read -r -a labels <<< "$name"
    for label in "${labels[@]}"; do
        (( ${#label} <= 63 )) || return 1
    done
    return 0
}

# 校验 cluster.conf。成功后设置 NODE_NAMES，供后续使用。
# auto 模式下 NODES 每项只有一个主机名；fixed 模式下每项为 "主机名 完整IPv4"。
validate_config() {
    local entry name ip extra
    local -A seen_names=()
    local -A seen_ips=()
    local count=0
    local ip_int gw_int mask

    NODE_NAMES=()
    NODE_IP_MAP=()
    RESOLVED_GATEWAY=""
    RESOLVED_PREFIX=""

    [[ "${NETWORK_MODE:-}" == "auto" || "${NETWORK_MODE:-}" == "fixed" ]] || die "NETWORK_MODE 必须是 auto 或 fixed，当前: '${NETWORK_MODE:-空}'"
    [[ -n "${MASTER_HOST:-}" ]] || die "cluster.conf 缺少 MASTER_HOST"
    hostname_is_valid "$MASTER_HOST" || die "MASTER_HOST 不是合法短主机名: ${MASTER_HOST:-}"

    if ! declare -p NODES >/dev/null 2>&1 || [[ "$(declare -p NODES 2>/dev/null)" != "declare -a"* ]]; then
        die "cluster.conf 必须用数组定义 NODES"
    fi
    (( ${#NODES[@]} >= 2 )) || die "NODES 至少需要 1 个主节点和 1 个从节点"

    if [[ "$NETWORK_MODE" == "fixed" ]]; then
        ipv4_is_valid "${NET_GATEWAY:-}" || die "fixed 模式的 NET_GATEWAY 不是合法 IPv4 地址: ${NET_GATEWAY:-}"
        if [[ -z "${NET_PREFIX:-}" || ! "${NET_PREFIX:-}" =~ ^[0-9]+$ ]] || (( 10#$NET_PREFIX < 1 || 10#$NET_PREFIX > 32 )); then
            die "fixed 模式的 NET_PREFIX 必须是 1-32 的整数（/24 就是 24）"
        fi
        NET_PREFIX=$((10#$NET_PREFIX))
        gw_int="$(ipv4_to_int "$NET_GATEWAY")"
        mask=$(( (0xFFFFFFFF << (32 - NET_PREFIX)) & 0xFFFFFFFF ))
        RESOLVED_GATEWAY="$NET_GATEWAY"
        RESOLVED_PREFIX="$NET_PREFIX"
    fi

    for entry in "${NODES[@]}"; do
        read -r name ip extra <<< "$entry"
        if [[ "$NETWORK_MODE" == "auto" ]]; then
            if [[ -z "${name:-}" || -n "${ip:-}" || -n "${extra:-}" ]]; then
                die "auto 模式的 NODES 每项只能是一个主机名，当前项: '$entry'（不要预先写 IP）"
            fi
        else
            if [[ -z "${name:-}" || -z "${ip:-}" || -n "${extra:-}" ]]; then
                die "fixed 模式的 NODES 每项必须是 \"主机名 IPv4\" 两个字段，当前项: '$entry'"
            fi
            ipv4_is_valid "$ip" || die "节点 $name 的 IPv4 地址不合法: $ip"
            if [[ -n "${seen_names[$name]:-}" ]]; then
                die "节点主机名重复: $name"
            fi
            if [[ -n "${seen_ips[$ip]:-}" ]]; then
                die "节点 IP 重复: $ip（$name 与 ${seen_ips[$ip]}）"
            fi
            ip_int="$(ipv4_to_int "$ip")"
            if (( (ip_int & mask) != (gw_int & mask) )); then
                die "$name($ip) 与网关 $NET_GATEWAY/$NET_PREFIX 不在同一网段，请检查 NET_GATEWAY / NET_PREFIX / NODES"
            fi
            if [[ "$ip" == "$NET_GATEWAY" ]]; then
                die "$name 的静态 IP 不能与网关 $NET_GATEWAY 相同"
            fi
            seen_ips["$ip"]="$name"
            NODE_IP_MAP["$name"]="$ip"
        fi
        hostname_is_valid "$name" || die "节点主机名不合法: $name"
        if [[ -n "${seen_names[$name]:-}" ]]; then
            die "节点主机名重复: $name"
        fi
        seen_names["$name"]=1
        NODE_NAMES+=("$name")
        count=$((count + 1))
    done

    if [[ -z "${seen_names[$MASTER_HOST]:-}" ]]; then
        die "MASTER_HOST=$MASTER_HOST 不在 NODES 中"
    fi
    log "已校验 NODES：共 $count 个节点（master 为 $MASTER_HOST）"

    [[ "${NIC:-auto}" =~ ^(auto|[A-Za-z0-9_.:-]{1,15})$ ]] || die "NIC 必须是 auto 或合法的网卡名（如 ens33）"
    [[ "${SSH_USER:-}" == "root" ]] || die "当前版本仅支持 SSH_USER=root（脚本要在各节点以 root 写入系统配置）"
    [[ "${SSH_PORT:-}" =~ ^[0-9]+$ ]] && (( 10#$SSH_PORT >= 1 && 10#$SSH_PORT <= 65535 )) || die "SSH_PORT 必须是 1-65535 的整数"
    SSH_PORT=$((10#$SSH_PORT))

    if ! declare -p DNS_SERVERS >/dev/null 2>&1 || [[ "$(declare -p DNS_SERVERS 2>/dev/null)" != "declare -a"* ]] || (( ${#DNS_SERVERS[@]} == 0 )); then
        die "cluster.conf 必须用非空数组定义 DNS_SERVERS"
    fi
    for ip in "${DNS_SERVERS[@]}"; do
        ipv4_is_valid "$ip" || die "DNS_SERVERS 中的地址不合法: $ip"
    done

    if ! declare -p NTP_UPSTREAM >/dev/null 2>&1 || [[ "$(declare -p NTP_UPSTREAM 2>/dev/null)" != "declare -a"* ]]; then
        die "cluster.conf 必须用数组定义 NTP_UPSTREAM（可留空数组，只用主节点本地时钟兜底）"
    fi
    for name in "${NTP_UPSTREAM[@]}"; do
        [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]*$ ]] || die "NTP_UPSTREAM 中的服务器不合法: $name"
    done

    [[ "${TIMEZONE:-}" =~ ^[A-Za-z0-9_+./-]+$ && "$TIMEZONE" != *..* && "$TIMEZONE" != /* ]] || die "TIMEZONE 不合法: ${TIMEZONE:-}"
    [[ "${ENABLE_CONSOLE_AUTOLOGIN:-no}" == "yes" || "${ENABLE_CONSOLE_AUTOLOGIN:-no}" == "no" ]] || die "ENABLE_CONSOLE_AUTOLOGIN 必须是 yes 或 no"
    [[ "${INSTALL_EXTRA_TOOLS:-no}" == "yes" || "${INSTALL_EXTRA_TOOLS:-no}" == "no" ]] || die "INSTALL_EXTRA_TOOLS 必须是 yes 或 no"
    if [[ "${INSTALL_EXTRA_TOOLS:-no}" == "yes" ]]; then
        if ! declare -p EXTRA_PACKAGES >/dev/null 2>&1 || [[ "$(declare -p EXTRA_PACKAGES 2>/dev/null)" != "declare -a"* ]]; then
            die "INSTALL_EXTRA_TOOLS=yes 时必须在 cluster.conf 中定义 EXTRA_PACKAGES 数组"
        fi
        for name in "${EXTRA_PACKAGES[@]}"; do
            [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9.+_-]*$ ]] || die "EXTRA_PACKAGES 中的软件包名不合法: $name"
        done
    fi
}

# 必须在执行实际配置的主机上、validate_config 之后调用（需要 ip 命令）。
# fixed：填充分配映射；auto：读取当前默认网关/前缀，把节点顺序映射到子网末尾的可用地址。
# 映射只取决于当前共享网段和 NODES 顺序，因此各节点独立执行会得到同一张表。
resolve_network() {
    local entry name ip
    local gw="" dev="" route_info=""
    local cidr="" prefix="" mask="" base_int="" gw_int=""
    local block_size="" host_count="" needed="" offset="" ip_int="" idx=0
    local -a route_cmd=()

    NODE_IP_MAP=()
    RESOLVED_GATEWAY=""
    RESOLVED_PREFIX=""

    if [[ "${NETWORK_MODE:-}" != "auto" && "${NETWORK_MODE:-}" != "fixed" ]]; then
        die "内部错误：请先调用 validate_config"
    fi

    if [[ "$NETWORK_MODE" == "fixed" ]]; then
        RESOLVED_GATEWAY="$NET_GATEWAY"
        RESOLVED_PREFIX="$NET_PREFIX"
        for entry in "${NODES[@]}"; do
            read -r name ip extra <<< "$entry"
            NODE_IP_MAP["$name"]="$ip"
        done
        return 0
    fi

    # auto 模式：从当前已经连上热点的 DHCP 连接读取默认网关和前缀。
    route_cmd=(ip -o -4 route show default)
    if [[ "${NIC:-auto}" != "auto" ]]; then
        route_cmd+=(dev "$NIC")
    fi
    route_info="$("${route_cmd[@]}" 2>/dev/null | awk '
        { gw=""; dev=""; for (i=1; i<=NF; i++) { if ($i=="via") gws=$(i+1); if ($i=="dev") devs=$(i+1) } if (gws!="" && devs!="" && !done) { print gws, devs; done=1 } }
    ')"
    if [[ -z "$route_info" ]]; then
        die "无法自动识别热点网络：没有找到 IPv4 默认路由。请确认虚拟机网卡已“桥接”到连接热点的无线网卡并已通过 DHCP 连上热点，然后重试；也可在 cluster.conf 使用 NETWORK_MODE=fixed 手工指定。"
    fi
    read -r gw dev <<< "$route_info"
    ipv4_is_valid "$gw" || die "自动识别的默认网关不合法: '$gw'"
    [[ -n "$dev" ]] || die "自动识别的默认路由缺少网卡名"
    if [[ "${NIC:-auto}" != "auto" && "$dev" != "$NIC" ]]; then
        die "NIC=$NIC 与默认路由网卡 $dev 不一致；请设 NIC=$dev 或修正 cluster.conf"
    fi

    # 取该网卡第一个全局 IPv4 地址的 CIDR 前缀（热点 DHCP 分配）。
    cidr="$(ip -o -4 addr show dev "$dev" scope global 2>/dev/null | awk 'NR==1 {print $4}')"
    [[ "$cidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] || die "无法读取网卡 $dev 的 IPv4 前缀（当前: '${cidr:-空}'）。请确认该虚拟机通过桥接 DHCP 拿到了热点地址。"
    prefix="${cidr#*/}"
    (( prefix >= 1 && prefix <= 32 )) || die "网卡 $dev 的 IPv4 前缀不合法: /$prefix"

    block_size=$(( 1 << (32 - prefix) ))
    host_count=$(( block_size - 2 ))
    needed=$(( ${#NODE_NAMES[@]} * 2 + 1 ))
    if (( host_count < needed )); then
        die "热点网段 $cidr 只有 $host_count 个可用地址；需要 ${#NODE_NAMES[@]} 台虚拟机 + ${#NODE_NAMES[@]} 台宿主机 + 网关共 $needed 个。请让热点/路由器使用更大的子网（例如 /24），不要在这种小网段上强行运行 auto 分配。"
    fi
    mask=$(( (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF ))
    gw_int="$(ipv4_to_int "$gw")"
    base_int=$(( gw_int & mask ))

    # 从子网最大可用主机号向前分配，避开网关（若网关恰好也在高位）和广播地址。
    # /24 且网关为 .1 时，7 个节点依次是 x.x.x.254、.253、…、.248。
    offset=$host_count
    while (( offset >= 1 && idx < ${#NODE_NAMES[@]} )); do
        ip_int=$(( base_int + offset ))
        ip="$(int_to_ipv4 "$ip_int")"
        if [[ "$ip" != "$gw" ]]; then
            NODE_IP_MAP["${NODE_NAMES[$idx]}"]="$ip"
            idx=$((idx + 1))
        fi
        offset=$((offset - 1))
    done
    (( idx == ${#NODE_NAMES[@]} )) || die "自动分配静态地址失败（可用主机数不足）"

    RESOLVED_GATEWAY="$gw"
    RESOLVED_PREFIX="$prefix"
}

node_exists() {
    local wanted="$1" entry name
    for entry in "${NODES[@]}"; do
        read -r name _ <<< "$entry"
        if [[ "$name" == "$wanted" ]]; then
            return 0
        fi
    done
    return 1
}

node_ip() {
    local wanted="$1"
    if [[ -n "${NODE_IP_MAP[$wanted]:-}" ]]; then
        printf '%s\n' "${NODE_IP_MAP[$wanted]}"
        return 0
    fi
    return 1
}

print_topology() {
    local name ip role
    printf '主节点: %s\n' "$MASTER_HOST"
    printf '网络模式: %s\n' "$NETWORK_MODE"
    printf '节点清单（%d 台）:\n' "${#NODE_NAMES[@]}"
    for name in "${NODE_NAMES[@]}"; do
        if [[ "$name" == "$MASTER_HOST" ]]; then role="master"; else role="slave"; fi
        ip="${NODE_IP_MAP[$name]:-(运行时自动分配)}"
        printf '  %-8s %-18s %s\n' "$name" "$ip" "$role"
    done
    if [[ -n "$RESOLVED_GATEWAY" ]]; then
        printf '网关: %s  前缀: /%s  网卡: %s\n' "$RESOLVED_GATEWAY" "$RESOLVED_PREFIX" "${NIC:-auto}"
    else
        printf '网关/前缀: 运行时从当前桥接 DHCP 连接自动识别；指定网卡: %s\n' "${NIC:-auto}"
    fi
}
