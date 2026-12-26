#!/usr/bin/env bash
# ============================================================
# 只读收集脚本：不改任何文件、不格式化、不启停 Hadoop。
# 在 master 上以 root 运行，用于确认已安装 Hadoop 的真实路径/版本/配置。
#   sudo bash collect-hadoop-info.sh
# ============================================================
set -Eeuo pipefail
shopt -s inherit_errexit

HADOOP_USER="${1:-hadoop}"

die() {
    printf '错误: %s\n' "$*" >&2
    exit 1
}

[[ "${EUID:-$(id -u)}" -eq 0 ]] || die "请用 root 运行：sudo bash collect-hadoop-info.sh"
command -v runuser >/dev/null 2>&1 || die "缺少 runuser"
command -v getent >/dev/null 2>&1 || die "缺少 getent"
[[ "$HADOOP_USER" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "用户名不合法: $HADOOP_USER"

passwd_line="$(getent passwd "$HADOOP_USER" || true)"
[[ -n "$passwd_line" ]] || die "系统里没有用户 $HADOOP_USER"
user_home="$(cut -d: -f6 <<< "$passwd_line")"
user_shell="$(cut -d: -f7 <<< "$passwd_line")"
[[ -d "$user_home" ]] || die "用户 $HADOOP_USER 的家目录不存在: $user_home"

printf '\n========== Hadoop 安装只读信息（未修改任何文件）==========\n'
printf '时间: %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')"
printf '主机名: %s\n' "$(hostname -s)"
printf '系统: %s\n' "$(grep -E '^PRETTY_NAME=' /etc/os-release 2>/dev/null | cut -d= -f2- | tr -d '"' || true)"
printf 'Hadoop 用户: %s 家目录: %s shell: %s\n' "$HADOOP_USER" "$user_home" "$user_shell"
printf '当前 root 能看到的 HADOOP_HOME 环境变量: %s\n' "${HADOOP_HOME:-未设置（正常，下面读 hadoop 用户）}"

# 用 hadoop 用户的登录 shell 查看它平时用的 HADOOP_HOME 和 PATH 中的 hadoop。
login_info="$(runuser -u "$HADOOP_USER" -- env HOME="$user_home" bash -lc 'printf "%s\n" "${HADOOP_HOME:-}" "$(command -v hadoop 2>/dev/null || true)"' 2>/dev/null || true)"
mapfile -t login_lines <<< "$login_info"
env_home="${login_lines[0]:-}"
hadoop_bin="${login_lines[1]:-}"

candidates=()
[[ -n "$env_home" ]] && candidates+=("$env_home")
[[ -n "$hadoop_bin" ]] && candidates+=("$(dirname "$(dirname "$(readlink -f "$hadoop_bin" 2>/dev/null || printf '%s' "$hadoop_bin")")")")
candidates+=("/opt/module/hadoop-3.3.6" "/opt/module/hadoop-3.3.4" "/opt/module/hadoop-3.1.3" "/opt/hadoop")

hadoop_home=""
for candidate in "${candidates[@]}"; do
    if [[ -n "$candidate" && -x "$candidate/bin/hadoop" ]]; then
        hadoop_home="$(readlink -f "$candidate")"
        break
    fi
done
if [[ -z "$hadoop_home" ]]; then
    printf '\n未能自动定位 HADOOP_HOME。请把下面命令的输出一起发来:\n'
    printf '  sudo -iu %s bash -lc '\''echo "$HADOOP_HOME"; command -v hadoop; hadoop version | head -n 1'\''\n' "$HADOOP_USER"
    exit 2
fi

printf '\n【1】HADOOP_HOME = %s\n' "$hadoop_home"
printf 'hadoop 可执行文件: '; ls -l "$hadoop_home/bin/hadoop"
printf '启动/停止脚本:\n'; ls -1 "$hadoop_home/sbin" || true

printf '\n【2】版本与 Java\n'
runuser -u "$HADOOP_USER" -- env HOME="$user_home" HADOOP_HOME="$hadoop_home" \
    PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    "$hadoop_home/bin/hadoop" version 2>&1 | awk 'NR <= 3 { print }' || true
printf 'hadoop-env.sh 中的 JAVA_HOME 行:\n'
grep -nE '^[[:space:]]*export[[:space:]]+JAVA_HOME=' "$hadoop_home/etc/hadoop/hadoop-env.sh" 2>/dev/null || printf '  （未找到显式 export JAVA_HOME）\n'
printf 'java -version:\n'
runuser -u "$HADOOP_USER" -- env HOME="$user_home" PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" java -version 2>&1 | awk 'NR <= 2 { print }' || true

printf '\n【3】现有 etc/hadoop 文件列表\n'
ls -la "$hadoop_home/etc/hadoop" | awk 'NR == 1 || /\.xml$|\.sh$|workers$|slaves$/ { print }'

printf '\n【4】现有 XML 里的配置项（原始 name/value，仅供判断，没有改动）\n'
for f in core-site.xml hdfs-site.xml mapred-site.xml yarn-site.xml; do
    printf -- '--- %s ---\n' "$f"
    if [[ -f "$hadoop_home/etc/hadoop/$f" ]]; then
        grep -E '<name>|<value>' "$hadoop_home/etc/hadoop/$f" | sed -E 's/^[[:space:]]+//' || true
    else
        printf '  （文件不存在）\n'
    fi
done
printf -- '--- workers / slaves ---\n'
for f in workers slaves; do
    if [[ -f "$hadoop_home/etc/hadoop/$f" ]]; then
        printf '%s:\n' "$f"; grep -vE '^[[:space:]]*(#|$)' "$hadoop_home/etc/hadoop/$f" || true
    fi
done

printf '\n【5】hadoop 用户 SSH 文件概况（只读文件名/权限，不输出私钥内容）\n'
if [[ -d "$user_home/.ssh" ]]; then
    ls -la "$user_home/.ssh"
else
    printf '  尚未创建 %s/.ssh\n' "$user_home"
fi

printf '\n【6】当前 Java/Hadoop 相关进程（可能为空）\n'
ps -u "$HADOOP_USER" -o pid=,args= 2>/dev/null | awk '/[o]rg\.apache\.hadoop/ { print }' | cut -c1-220 || true

printf '\n已确认这是只读收集，没有修改任何配置或数据。请把以上输出发给助手，再生成按本机路径定制的下一阶段配置。\n'
