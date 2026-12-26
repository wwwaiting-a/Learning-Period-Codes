#!/usr/bin/env bash
# Start HDFS, YARN and the two Hive services on master (run as the hadoop user).
set -Eeuo pipefail

export JAVA_HOME=/usr/lib/jvm/java-1.8.0-openjdk-1.8.0.312.b07-2.el8_5.x86_64/jre
export HADOOP_HOME=/home/hadoop/hadoop-3.4.3
export HIVE_HOME=/opt/apache-hive-4.0.1-bin
export HIVE_CONF_DIR="$HIVE_HOME/conf"
export HIVE_LOG_DIR="$HOME/hive-cluster-logs"
export PATH="$HIVE_HOME/bin:$HADOOP_HOME/bin:$HADOOP_HOME/sbin:$JAVA_HOME/bin:$PATH"

[[ "$(hostname -s)" == "master" ]] || { echo "请在 master 上运行本脚本" >&2; exit 1; }
[[ "$(id -un)" == "hadoop" ]] || { echo "请以 hadoop 用户运行：sudo -iu hadoop" >&2; exit 1; }
mkdir -p "$HIVE_LOG_DIR"

port_listening() {
    local port="$1"
    ss -H -ltn 2>/dev/null | awk '{print $4}' | grep -E "[:.]${port}$" >/dev/null
}

wait_port() {
    local port="$1"
    local tries="${2:-60}"
    local i
    for ((i = 0; i < tries; i++)); do
        if port_listening "$port"; then return 0; fi
        sleep 1
    done
    return 1
}

if ! jps 2>/dev/null | grep -E 'NameNode' >/dev/null; then
    echo "[start] HDFS NameNode 未运行，启动 HDFS..."
    start-dfs.sh
fi
if ! jps 2>/dev/null | grep -E 'ResourceManager' >/dev/null; then
    echo "[start] YARN ResourceManager 未运行，启动 YARN..."
    start-yarn.sh
fi

if ! port_listening 3306; then
    echo "错误：master 的 MySQL 3306 未监听。请先在 master 以 root 运行: systemctl start mysqld" >&2
    exit 1
fi

if ! pgrep -u "$USER" -f 'org.apache.hadoop.hive.metastore.HiveMetaStore' >/dev/null 2>&1 && ! port_listening 9083; then
    echo "[start] 启动 Hive Metastore..."
    nohup setsid "$HIVE_HOME/bin/hive" --service metastore \
        > "$HIVE_LOG_DIR/metastore.console.log" 2>&1 < /dev/null &
fi
if ! wait_port 9083 70; then
    echo "错误：Hive Metastore 9083 未在 70 秒内就绪，查看 $HIVE_LOG_DIR/metastore.console.log" >&2
    exit 1
fi

if ! pgrep -u "$USER" -f 'org.apache.hive.service.server.HiveServer2' >/dev/null 2>&1 && ! port_listening 10000; then
    echo "[start] 启动 HiveServer2..."
    HADOOP_HEAPSIZE=512 nohup setsid "$HIVE_HOME/bin/hiveserver2" \
        --hiveconf hive.server2.thrift.bind.host=master \
        > "$HIVE_LOG_DIR/hiveserver2.console.log" 2>&1 < /dev/null &
fi
if ! wait_port 10000 90; then
    echo "错误：HiveServer2 10000 未在 90 秒内就绪，查看 $HIVE_LOG_DIR/hiveserver2.console.log" >&2
    exit 1
fi

echo
echo "Hive 服务已就绪："
echo "  Hive Metastore : master:9083"
echo "  HiveServer2    : master:10000 (Beeline JDBC)"
echo "  HiveServer2 UI : http://master:10002"
echo "  HDFS NameNode UI: http://master:9870"
echo "  YARN ResourceManager UI: http://master:8088"
echo "连接示例: beeline -u 'jdbc:hive2://master:10000/default' -n hadoop"
