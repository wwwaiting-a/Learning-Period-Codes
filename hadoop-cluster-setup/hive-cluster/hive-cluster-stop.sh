#!/usr/bin/env bash
# Stop HiveServer2 and Hive Metastore on master. HDFS/YARN/MySQL are left running.
set -Eeuo pipefail

export JAVA_HOME=/usr/lib/jvm/java-1.8.0-openjdk-1.8.0.312.b07-2.el8_5.x86_64/jre
export PATH="$JAVA_HOME/bin:$PATH"

[[ "$(hostname -s)" == "master" ]] || { echo "请在 master 上运行本脚本" >&2; exit 1; }
[[ "$(id -un)" == "hadoop" ]] || { echo "请以 hadoop 用户运行：sudo -iu hadoop" >&2; exit 1; }

echo "[stop] 停止 HiveServer2..."
pkill -TERM -u "$USER" -f 'org.apache.hive.service.server.HiveServer2' 2>/dev/null || true
sleep 3
echo "[stop] 停止 Hive Metastore..."
pkill -TERM -u "$USER" -f 'org.apache.hadoop.hive.metastore.HiveMetaStore' 2>/dev/null || true
sleep 3

leftover=0
for pattern in 'org.apache.hive.service.server.HiveServer2' 'org.apache.hadoop.hive.metastore.HiveMetaStore'; do
    if pgrep -u "$USER" -f "$pattern" >/dev/null 2>&1; then
        echo "仍在运行: $pattern" >&2
        leftover=1
    fi
done
if (( leftover )); then
    echo "部分 Hive 进程未退出，请用 ps -u hadoop -f 查看后处理。" >&2
    exit 1
fi
echo "HiveServer2 和 Hive Metastore 已停止；HDFS/YARN/MySQL 保持运行。"
echo "关闭 Hadoop 请再执行: stop-yarn.sh; stop-dfs.sh"
