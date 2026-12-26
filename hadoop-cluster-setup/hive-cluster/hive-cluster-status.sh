#!/usr/bin/env bash
# Read-only status summary for HDFS/YARN/Hive services on master.
set -Eeuo pipefail

export JAVA_HOME=/usr/lib/jvm/java-1.8.0-openjdk-1.8.0.312.b07-2.el8_5.x86_64/jre
export HADOOP_HOME=/home/hadoop/hadoop-3.4.3
export HIVE_HOME=/opt/apache-hive-4.0.1-bin
export PATH="$HIVE_HOME/bin:$HADOOP_HOME/bin:$HADOOP_HOME/sbin:$JAVA_HOME/bin:$PATH"

echo "host: $(hostname -s)  user: $(id -un)"
echo "=== Java processes ==="
jps -ml 2>/dev/null | grep -Ev ' sun.tools.jps.Jps$| org.apache.hadoop.util.RunJar$' || true
echo "=== ports on master ==="
ss -lnt 2>/dev/null | grep -E ':3306 |:9083 |:10000 |:10002 |:9870 |:8088 ' || true
echo "=== HDFS live DataNodes / YARN nodes ==="
hdfs dfsadmin -report 2>/dev/null | grep -E 'Live datanodes|^Name:|^Hostname:' | head -n 8 || true
yarn node -list 2>/dev/null | grep -E 'Total Nodes|RUNNING' || true
echo "=== Hive databases (via HiveServer2) ==="
beeline -u 'jdbc:hive2://master:10000/default' -n hadoop --silent=true -e 'SHOW DATABASES;' 2>/dev/null | grep -E '^\||^\+' || true
