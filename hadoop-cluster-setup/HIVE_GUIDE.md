# Hive 4.0.1 安装与实际验证记录（已运行在 Hadoop 3.4.3 三节点集群上）

> 状态：2026-12-22 已通过 SSH 在三台虚拟机安装 Hive，MySQL Metastore 模式已初始化，Metastore 和 HiveServer2 当前正在 master 运行并验证通过。
> Hive 的 SQL 作业实际在 YARN 上执行、数据实际存放在 HDFS。没有重装或改动现有 Hadoop 版本。

## 1. 版本选择与下载校验

现有环境：CentOS 8、Hadoop 3.4.3、OpenJDK 1.8.0_312、MySQL 8.0.26。

- 清华镜像 <https://mirrors.tuna.tsinghua.edu.cn/apache/hive/> 当前只有 Hive 4.2.0/4.2.1；Hive 4.2.x **要求最低 Java 21**，不能配当前 Java 8。
- 选 **Apache Hive 4.0.1**：官方说明其要求 Java 8、面向 Hadoop 3.x；实际在现有 Hadoop 3.4.3 上验证通过。Hive 4.1.x 要 Java 17，也不选。
- Hive 4.0.1 已归档，清华当前目录不再提供；从 Apache 官方归档下载：
  - `https://archive.apache.org/dist/hive/hive-4.0.1/apache-hive-4.0.1-bin.tar.gz`
  - 大小 408225272 字节，SHA-256 `2bf988a1ed17437b1103e367939c25a13f64d36cf6d1c3bef8c3f319f0067619`，校验一致。
- Hive 包不自带 MySQL JDBC。用 **MySQL Connector/J 8.0.33**（兼容 Java 8、MySQL 8.0.26）：
  - `https://repo1.maven.org/maven2/com/mysql/mysql-connector-j/8.0.33/mysql-connector-j-8.0.33.jar`
  - 2481560 字节，Maven SHA-1 `9e64d997873abc4318620264703d3fdb6b02dd5a`，校验一致。

## 2. 实际安装布局与文件

三台（master/slave1/slave2）都安装了相同的 Hive，供本机客户端/工具使用：

| 项目 | 路径/值 |
|---|---|
| Hive 解压目录 | `/opt/apache-hive-4.0.1-bin`（属主 hadoop:hadoop） |
| 符号链接 | `/opt/hive -> /opt/apache-hive-4.0.1-bin` |
| JDBC 驱动 | `/opt/hive/lib/mysql-connector-j-8.0.33.jar` |
| 配置 | `/opt/hive/conf/hive-site.xml`（600 hadoop，含元数据库口令）、`hive-env.sh` |
| 环境变量 | `/etc/profile.d/hadoop-cluster-setup.sh` 已加入 `HIVE_HOME/HIVE_CONF_DIR/PATH`；`~hadoop/.bashrc` 也追加托管块 |
| 进程日志/控制台输出 | `/home/hadoop/hive-cluster-logs/{metastore,hiveserver2}.console.log` |
| 启停脚本 | `/home/hadoop/hive-cluster/hive-cluster-{start,stop,status}.sh`；测试 SQL `/home/hadoop/hive-cluster/hive-smoke.sql` |

新开 hadoop 用户的终端后应有：

```bash
echo "$HIVE_HOME"            # /opt/apache-hive-4.0.1-bin
command -v hive beeline schematool
hive --version              # 启动时会先出现 SLF4J multiple bindings 警告，属已知非致命提示
```

### 2.1 Metastore 数据库（只存在 master 上的 MySQL）

- master 的 `mysqld`（MySQL 8.0.26）原为 disabled/inactive，已启动并 `enable` 开机自启：`systemctl is-active mysqld` → active，监听 3306/33060。
- 专用数据库 `hive`（latin1，Hive 元数据表）；专用账号 `'hive'@'localhost'`、`'hive'@'127.0.0.1'`，使用随机生成的强密码，**不共用 root**。密码只写在 master 的 `/opt/hive/conf/hive-site.xml`（权限 600，hadoop 属主），未写入本文/脚本。
- 使用 Hive 自带 `schematool -dbType mysql -initSchema` 初始化成功，schema 版本 4.0.0；`schematool -dbType mysql -info` 正常。MySQL 系统库中的 `hive` 是**元数据库**，其中的 `hive_lab` 业务库是 Hive 的库，不是本地文件系统目录。
- 注意：本实验 HiveServer2 未配置认证，仅可在本地 NAT 实验网使用，不要暴露到公网。MySQL root 管理凭据没有写进交付包。

### 2.2 Hive 配置要点（三台一致）

`hive-site.xml` 关键项：

| 属性 | 值/作用 |
|---|---|
| `javax.jdo.option.ConnectionURL` | `jdbc:mysql://127.0.0.1:3306/hive?...useSSL=false&allowPublicKeyRetrieval=true&serverTimezone=Asia/Shanghai...` |
| `javax.jdo.option.ConnectionDriverName` | `com.mysql.cj.jdbc.Driver` |
| `javax.jdo.option.ConnectionUserName` | `hive` |
| `javax.jdo.option.ConnectionPassword` | 随机密码，实际值仅在 VM 的 hive-site.xml |
| `hive.metastore.warehouse.dir` | `/user/hive/warehouse`（HDFS） |
| `hive.metastore.uris` | `thrift://master:9083` |
| `hive.metastore.event.db.notification.api.auth` | `false`（课堂无 Kerberos 环境） |
| `hive.metastore.schema.verification` | `false` |
| `hive.exec.scratchdir` | `/tmp/hive` |
| `hive.execution.engine` | `mr`：Hive 4 文档默认 MR；本实验未装 Tez，直接用 YARN MapReduce，无需额外组件 |
| `hive.server2.enable.doAs` | `false`：HiveServer2 以启动用户 hadoop 执行，实验简化 |
| `hive.server2.thrift.bind.host` / `port` | `master` / `10000` |
| `hive.server2.webui.host` / `port` | `master` / `10002` |

**Hive 与 Hadoop 3.4.3 的实际兼容修复**：Hive 4.0.1 官方基线是 Hadoop 3.3.6，首次 Hive `INSERT` 在 YARN 容器报
`NoClassDefFoundError: org/apache/commons/collections/CollectionUtils`。原因：Hive 自带 `commons-collections-3.2.2.jar`，
但原 `mapred-site.xml` 的 `mapreduce.application.classpath` 只加载 `share/hadoop/mapreduce/*`，Hadoop 3.4.3 的 common 库不再带该旧包。
已把 Hive 自带的 `commons-collections-3.2.2.jar` 复制到**三台**的
`/home/hadoop/hadoop-3.4.3/share/hadoop/mapreduce/commons-collections-3.2.2.jar`（SHA-256 `eeeae917...`），未修改 Hadoop 二进制/版本。
日志中的 SLF4J multiple bindings 和 `which: no hbase` 是无害提示（未使用 HBase）。

HDFS 目录（hadoop 为超级用户）：

```text
/user/hive/warehouse  权限 1777，属主 hadoop:supergroup
/tmp/hive             权限 1777
/tmp                  1777（Hadoop 临时）
/user/hadoop          新建用户目录
```

## 3. 当前正在运行的服务

启动 Hive 后，在 master 上查看：

```bash
# 以 root 或装有 net-tools 的用户
ss -lntp | grep -E ':3306|:9083|:10000|:10002|:9870|:8088'
```

| 服务 | 主机/端口 | 说明 |
|---|---|---|
| MySQL 8.0.26 | master:3306 | 元数据库，`mysqld` active 且 enabled；已启动 |
| Hive Metastore | master:9083 | hadoop 用户 Java 进程 `org.apache.hadoop.hive.metastore.HiveMetaStore` |
| HiveServer2 | master:10000 | Java 进程 `org.apache.hive.service.server.HiveServer2`；Web UI 10002 |
| Hadoop HDFS | master:9870 / slaves 9866 | 2 Live DataNodes，仍在运行 |
| YARN ResourceManager | master:8088 | 2 NodeManagers RUNNING，仍在运行 |

Web 访问：HiveServer2 UI <http://192.168.217.101:10002>；HDFS <http://192.168.217.101:9870>；YARN <http://192.168.217.101:8088>。
Hive JDBC 地址 `jdbc:hive2://master:10000/default`（或 `hive_lab`）。

## 4. 日常怎么用

以下都在 **master 的新终端以 hadoop 用户**。环境变量已自动配置。

### 4.1 启停脚本（已实际测试停止+重新启动）

```bash
# 启动：自动检查/启动 HDFS、YARN，再启动 Metastore 和 HiveServer2
/home/hadoop/hive-cluster/hive-cluster-start.sh

# 查看状态（只读）
/home/hadoop/hive-cluster/hive-cluster-status.sh

# 只停止 Hive 两个服务，HDFS/YARN/MySQL 保持运行
/home/hadoop/hive-cluster/hive-cluster-stop.sh
```

如果三台刚重启：先 `start-dfs.sh; start-yarn.sh`（或直接让 start 脚本代为启动），MySQL 已 enable 会自动起来；如果 MySQL 被手动停了，需 root 在 master 执行 `systemctl start mysqld`。再执行 `hive-cluster-start.sh`。整个系统关机重启后不要重复 `hdfs namenode -format`，也不需要再初始化 Hive schema。

### 4.2 用 Beeline 执行 SQL（推荐）

任意一台已安装 Hive 的节点（master/slave1/slave2）都可作为客户端连接 master 的 HiveServer2，例如在 slave1：

```bash
beeline -u 'jdbc:hive2://master:10000/default' -n hadoop
```

进入 `beeline>` 后输入 SQL 以分号结尾：

```sql
SHOW DATABASES;
USE hive_lab;
SHOW TABLES;
SELECT * FROM employee_demo;
SELECT dept, COUNT(*) AS people, ROUND(AVG(salary),2) AS avg_salary
FROM employee_demo
GROUP BY dept
ORDER BY dept;
```

也可以非交互执行：

```bash
beeline -u 'jdbc:hive2://master:10000/hive_lab' -n hadoop --silent=true \
  -e 'SELECT dept, COUNT(*) AS people, ROUND(AVG(salary),2) AS avg_salary FROM employee_demo GROUP BY dept ORDER BY dept;'
```

### 4.3 自己建库建表

```sql
CREATE DATABASE IF NOT EXISTS mydb;
USE mydb;
CREATE TABLE IF NOT EXISTS words (word STRING, cnt INT) STORED AS ORC;
INSERT INTO words VALUES ('hadoop', 3), ('hive', 2), ('hdfs', 3);
SELECT word, cnt FROM words ORDER BY word;
```

Hive DDL 走 Metastore/MySQL，`INSERT`/聚合查询等需要计算时由 Hive 提交 MapReduce 到 YARN，输入输出在 HDFS。
本次实际执行了 `/home/hadoop/hive-cluster/hive-smoke.sql`（ORC 表 `hive_lab.employee_demo`，5 行）。

## 5. 实际验证结果（Hive 4.0.1 + Hadoop 3.4.3）

- Beeline 从 master、slave1 都能连接 `jdbc:hive2://master:10000/hive_lab`。
- `SHOW DATABASES` 初始默认库 + 创建的业务库 `hive_lab`。
- `CREATE DATABASE hive_lab`、`CREATE TABLE employee_demo (...) STORED AS ORC` 成功；MySQL `hive` 元数据库里可见元数据（`DBS` 2 行、`TBLS` 1 行 `employee_demo`）。
- `INSERT INTO employee_demo VALUES (...)` 启动的 Hive MapReduce 作业在 YARN 上完成（修正 commons-collections 后，`BEELINE_RC=0`），5 行数据写入 ORC，`Total MapReduce CPU Time Spent: 7 seconds 840 msec`。
- 聚合查询实际返回：

  | dept | people | avg_salary |
  |---|---|---|
  | AI | 1 | 18000.0 |
  | Data | 2 | 13500.0 |
  | Ops | 2 | 10500.0 |

- HDFS 真实文件：`/user/hive/warehouse/hive_lab.db/employee_demo/000000_0`，590 字节 ORC；`hdfs fsck`：`Live_repl=2`、`Status: HEALTHY`、`Average block replication: 2.0`（副本分布在两个 DataNode）。
- 用启停脚本执行 stop → 9083/10000 监听消失 → start → 两个端口恢复；重启后从 slave1 再用 Beeline 聚合查询，5 行结果仍一致（元数据在 MySQL、数据在 HDFS 持久化正常）。
- 不重装 Hadoop；未修改 HDFS/YARN 配置核心值（只补了容器 classpath 所需的一个 Hive 自带兼容 jar）。

## 6. 测试数据清理/备份

- 验证用 Hive 库/表保留供检查：`hive_lab.employee_demo`、HDFS `/user/hive/warehouse/hive_lab.db`、MySQL 元数据库 `hive`。不需要可 `beeline ... -e 'DROP DATABASE IF EXISTS hive_lab CASCADE;'`（仅删业务库）；不要删除 MySQL 的 `hive` 元数据库文件。
- Hive 关键备份/参考：`applied-hive-config/hive-site.sanitized.xml` 是脱敏配置快照；真实密码只在 VM 的 `/opt/hive/conf/hive-site.xml`。MySQL 元数据可用 `mysqldump --single-transaction hive > hive_metadata.sql` 备份（在 master 以有权限的账号）。
- 原 Hadoop 伪分布式配置备份 `/home/hadoop/hadoop-3.4.3/etc/hadoop.before-cluster.20261222-0935` 仍在；Hive 未动 `/home/hadoop/dfs` 旧数据。
- 测试文件：`hive_lab` 数据、`hive-smoke.out`、在 master `/home/hadoop/hive-cluster-logs` 日志。日志里 SLF4J 多绑定警告/无 hbase 可忽略。
