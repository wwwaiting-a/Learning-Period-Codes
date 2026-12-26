# 三节点 Hadoop 完全分布式集群：实际部署结果与使用手册

> 状态：**已于 2026-12-22 通过 SSH 实际配置并验证通过，Hadoop 集群正在运行；Hive 4.0.1 也已安装并验证通过（详见 [HIVE_GUIDE.md](HIVE_GUIDE.md)）。**
> 拓扑：同一台 Windows 宿主机 VMware Workstation 的 3 台 CentOS 8 虚拟机，1 主 + 2 从，VMnet8 NAT。
> 已装好的 Hadoop 3.4.3 直接改造，**没有重装 Hadoop/JDK/MySQL**。
> 密码没有写入任何脚本或文档。

## 1. 当前实际节点

| 主机名 | 静态 IP | 网卡 MAC（ens160） | 角色 / 正在运行的进程 |
|---|---|---|---|
| `master` | `192.168.217.101` | `00:50:56:27:bd:e5` | NameNode、SecondaryNameNode、ResourceManager |
| `slave1` | `192.168.217.102` | `00:50:56:31:8d:6d` | DataNode、NodeManager |
| `slave2` | `192.168.217.103` | `00:50:56:2e:55:95` | DataNode、NodeManager |

- VMnet8 网段 `192.168.217.0/24`，网关 `192.168.217.2`，Windows 虚拟网卡 `.1`；三台静态地址都在 DHCP 池 `.128`～`.254` 之外。
- 三台 machine-id 已各不相同：`37603398…`（master）、`fc8b5ca9…`（slave1）、`700404c9…`（slave2），SSH 主机密钥已重生成。
- 当前 Hadoop：
  - `HADOOP_HOME=/home/hadoop/hadoop-3.4.3`，Hadoop `3.4.3`；
  - Java `1.8.0_312`，`hadoop-env.sh` 原来已有 `JAVA_HOME`，保留不动；
  - HDFS：`hdfs://master:9000`，副本数 `2`，**2 个 DataNode 都 Live**；
  - YARN：ResourceManager `master`，**2 个 NodeManager 都 RUNNING**（每台 2560 MB、2 vCPU 调度容量用于实验）。
- 网页：HDFS `http://192.168.217.101:9870`，YARN `http://192.168.217.101:8088`（在 Windows 浏览器访问）。
- Hive：三台安装 `/opt/hive -> /opt/apache-hive-4.0.1-bin`；master 上 MySQL 8.0.26（已 enable）、Hive Metastore 9083、HiveServer2 10000/WebUI 10002 当前运行。Hive 仓库 `/user/hive/warehouse`；验证表 `hive_lab.employee_demo` 写入 5 行并聚合查询成功。启停：`/home/hadoop/hive-cluster/hive-cluster-{start,stop,status}.sh`。Hive 细节、版本/兼容修复见 HIVE_GUIDE.md。

## 2. 现在直接怎么用

在 **master 虚拟机**打开一个**新终端**，以 `hadoop` 用户即可。系统已写入环境变量（`/etc/profile.d/hadoop-cluster-setup.sh` 及 `/home/hadoop/.bashrc` 托管块）；已有旧终端可先执行 `source ~/.bashrc` 或重新登录。验证：

```bash
whoami                    # hadoop
hostname -s               # master
echo "$HADOOP_HOME"       # /home/hadoop/hadoop-3.4.3
command -v hadoop hdfs yarn
```

查看正在运行的集群：

```bash
jps
# 期望 master: NameNode、SecondaryNameNode、ResourceManager、Jps
hdfs dfsadmin -report | grep -E 'Live datanodes|Name:|Hostname:'
# 期望 Live datanodes (2)，slave1/192.168.217.102 和 slave2/192.168.217.103
yarn node -list
# 期望 Total Nodes:2，slave1、slave2 都是 RUNNING
```

查看已在集群中的验证文件：

```bash
hdfs dfs -ls -h /smoke
hdfs dfs -cat /smoke/hello.txt
# 输出 hadoop fully distributed ok
hdfs dfs -stat '%r' /smoke/hello.txt
# 输出 2（两个副本）

# Hive（经 master 的 HiveServer2）
beeline -u 'jdbc:hive2://master:10000/hive_lab' -n hadoop --silent=true \
  -e 'SELECT dept, COUNT(*) AS people, ROUND(AVG(salary),2) AS avg_salary FROM employee_demo GROUP BY dept ORDER BY dept;'
```

自己上传和读取文件：

```bash
hdfs dfs -mkdir -p /user/hadoop/input
echo "hello hadoop" > ~/hello.txt
hdfs dfs -put -f ~/hello.txt /user/hadoop/input/hello.txt
hdfs dfs -cat /user/hadoop/input/hello.txt
hdfs dfs -ls -R /user/hadoop
```

运行 MapReduce 示例（验证通过的命令）：

```bash
hadoop jar "$HADOOP_HOME"/share/hadoop/mapreduce/hadoop-mapreduce-examples-3.4.3.jar pi 2 10
```

实际测试输出最后为 `Job Finished in 24.624 seconds`、`Estimated value of Pi is 3.80000000000000000000`，退出码 0。

### 启停与重启后恢复

Windows/虚拟机重启后 Hadoop **不会自动启动**；在 master 的 hadoop 终端执行：

```bash
start-dfs.sh
start-yarn.sh
```

正常关闭：

```bash
stop-yarn.sh
stop-dfs.sh
```

**不要再次运行 `hdfs namenode -format`。** 新 NameNode 数据已格式化一次并包含 `/smoke` 测试文件；再次 format 会清空 HDFS 命名空间。系统层脚本 `bootstrap-node.sh` 也不要再运行（会再次重置身份/网络）；需要修系统服务可重跑 `setup-cluster.sh`（幂等），但通常不需要。

## 3. 本次到底改了什么

### 3.1 系统前置（由 root 通过 SSH 执行脚本）

- 三台网卡均为 NAT(VMnet8)，原 DHCP `.147/.148/.149` 改为固定 `.101/.102/.103`，网关 `.2`，DNS `.217.2`、`223.5.5.5`、`119.29.29.29`。
- 主机名分别设为 `master`、`slave1`、`slave2`，三台 `/etc/hosts` 写入了托管的三条映射。
- `firewalld` 已停止并禁用；SELinux 配置文件为 `SELINUX=disabled`，运行时 `Disabled`。
- `chronyd` active：
  - master 已同步到公网时间源（tracking 显示 `Stratum 3`、`Leap status Normal`，参考 `106.55.184.199`）；
  - slave1、slave2 的参考源都是 `master / 192.168.217.101`，`Leap status Normal`。
- root 的集群编排公钥 `/root/.ssh/hadoop_cluster_ed25519` 已授权给三台，root 普通主机名 SSH 互连验证通过（3/3）。
- 按课堂笔记：sshd 允许 root 公钥/密码登录（初始配置用，日常 root 互信用密钥）；尝试补装 wget/net-tools/nmap-ncat 已存在；tty1 自动登录 drop-in 已写；**都未重装 Hadoop**。

### 3.2 Hadoop 运行层

- `hadoop` 用户原有 `~/.ssh/id_rsa`，三台可免密 `hadoop@master/slave1/slave2`；清理了第一阶段轮换主机密钥后遗留的旧 `localhost` known_hosts，并写入三台新的主机公钥。
- 新环境变量写入 `/etc/profile.d/hadoop-cluster-setup.sh` 和 `/home/hadoop/.bashrc` 的标记块，新终端可直接使用 `hadoop/hdfs/yarn/start-dfs.sh` 等。
- 原伪分布式配置备份在每台：`/home/hadoop/hadoop-3.4.3/etc/hadoop.before-cluster.20261222-0935`。原 `/home/hadoop/dfs` 数据保留不动；新集群没使用它，所以看不到旧伪分布式里的数据是正常的。
- 新集群独立数据目录：`/opt/hadoop-cluster-data/{namenode,datanode,tmp}`（放在根分区，因 `/home` 只剩约 6.5 GB，根分区约 30 GB 可用）。只有 master 在 2026-12-22 09:36 对新 NameNode 执行了一次 `hdfs namenode -format`（成功），DataNode 在 slave1/slave2。
- 三台 `$HADOOP_HOME/etc/hadoop/` 的配置一致（`master` 上生成后通过 scp 同步）：
  - `core-site.xml`：`fs.defaultFS=hdfs://master:9000`，`hadoop.tmp.dir=/opt/hadoop-cluster-data/tmp`；
  - `hdfs-site.xml`：`dfs.replication=2`、NameNode 目录 `file:///opt/hadoop-cluster-data/namenode`、DataNode 目录 `file:///opt/hadoop-cluster-data/datanode`、HTTP `master:9870`、Secondary `master:9868`；
  - `mapred-site.xml`：`mapreduce.framework.name=yarn`，三个 `HADOOP_MAPRED_HOME=/home/hadoop/hadoop-3.4.3` 环境变量、`mapreduce.application.classpath`，AM 1024 MB、map/reduce 各 768 MB（适配虚拟机内存）；
  - `yarn-site.xml`：ResourceManager `master`、`mapreduce_shuffle`、保留含 `HADOOP_MAPRED_HOME` 的 env-whitelist、关闭 vmem/pmem 检查、每 NodeManager 2560 MB / 2 vCPU、调度最小 256 MB、最大 2048 MB；
  - `workers`：恰好 `slave1`、`slave2` 两行；不再有 `localhost`。

### 3.3 已通过的验证（实际输出摘要）

- `ip -4 -br addr show ens160`：三台分别 `.101/.102/.103`；默认路由均 `via 192.168.217.2 proto static`。
- 三台 `jps -l`：master 有 NameNode(8106 那次)、SecondaryNameNode、ResourceManager；slave1/2 均有 DataNode、NodeManager。
- HDFS `dfsadmin -report`：`Live datanodes (2)`；NameNode: slave1、slave2。
- YARN `node -list`：`Total Nodes:2`，slave1、slave2 均 `RUNNING`。
- HDFS 写入 `/smoke/hello.txt` 成功，`-cat` 输出 `hadoop fully distributed ok`；`-stat %r` = 2；
  `fsck -files -blocks -locations` 显示 `Live_repl=2`，副本分别在 `192.168.217.102:9866` 和 `192.168.217.103:9866`，`Status: HEALTHY`。
- MapReduce 自带 `pi 2 10` 在 YARN 上成功完成，退出码 0。

## 4. 部署过程中实际修复的脚本问题

这三个问题都是本次在真机执行时才暴露的，当前本地脚本包已修好：

1. `setup-cluster.sh` 远程读取节点身份时漏打印网卡名，只返回 3 行而校验要求 4 行；已补上 `printf "%s\n" "$n"`。
2. `configure-node.sh` 用 `getent hosts` 校验 IPv4 时先取到了 IPv6 链路本地地址；改为 `getent ahostsv4`，按 IPv4 校验。
3. 单机 VMnet8 的 NAT 网关 `.2` 正常可能不响应 ping；fixed 模式不再要求网关可 ping，`preflight` 给出说明，`bootstrap` 只验证默认路由/地址，auto 热点模式仍保留原网关检查。

脚本包里的 `cluster.conf`、`preflight-network.sh`、`bootstrap-node.sh`、`setup-cluster.sh`、`configure-node.sh`、`lib/common.sh` 已是三节点单机 VMnet8 版；`README.md` 与本文一致。

## 5. 以后要注意

- 在 master 用 **hadoop 用户**管理集群；root 只用于系统运维。`HADOOP_HOME=/home/hadoop/hadoop-3.4.3`。
- 测试文件 `/smoke/hello.txt` 留着方便验收，可删：`hdfs dfs -rm -r /smoke`。新数据都在 `/opt/hadoop-cluster-data`，旧 `/home/hadoop/dfs` 没动。
- 三台时间统一：从机指向 master；若 master 外网 NTP 不通，会退回本地时钟继续给从机授时（状态可从 `chronyc tracking` 看）。
- 要回退到旧伪分布式：`stop-yarn.sh; stop-dfs.sh`，然后用备份目录恢复 `$HADOOP_HOME/etc/hadoop`；不要复用新 NameNode 目录，旧 HDFS 数据 `/home/hadoop/dfs` 仍完整。改配置后需同步三台并重启对应服务。
- 虚拟机重启后需手动在 master 执行 `start-dfs.sh; start-yarn.sh`。不要再格式化 NameNode。
- 以后若改静态 IP，要同步改 `cluster.conf`、`/etc/hosts` 和 Hadoop 的 `fs.defaultFS`/`yarn.resourcemanager.hostname`；当前三者一致。
