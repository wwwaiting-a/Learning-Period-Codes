# hadoop-cluster-setup

面向 **VMware 单机三节点实验环境** 的 Hadoop 集群准备脚本包。

它面向这样一个场景：宿主机上已经从同一模板克隆出三台 CentOS 7/8 虚拟机，每台原本都装有伪分布式 Hadoop。脚本负责把三台机器的**身份、网络、主机名、SSH 互信、时间同步和基础系统设置**配置好，为后续把它们改成 master + slave1 + slave2 的完全分布式集群做准备。仓库同时保留了本次实验用到的 Hive 4.0.1 启停脚本与完整部署记录。

> **适用范围：** 课程/个人实验环境，默认基于 VMware Workstation、VMnet8 NAT、root SSH 与伪分布式 Hadoop 模板。
> 脚本不是生产级部署工具，也不能替代对 Hadoop 配置和数据目录的修改；详见“脚本范围”。

## 实测环境

- 宿主机：Windows + VMware Workstation
- 虚拟机：3 台 CentOS Linux 8.5.2111 完整克隆，VMnet8 NAT，固定 IP `192.168.217.101–.103`
- Java：OpenJDK 1.8.0_312
- Hadoop：3.4.3（已安装伪分布式，改造时不卸载重装）
- 扩展：MySQL 8.0.26 + Hive 4.0.1（见 [HIVE_GUIDE.md](HIVE_GUIDE.md)）

CentOS 7 的 `yum`、旧版网络命令等兼容分支已写入脚本，但本次完整实测是在 CentOS 8.5 上完成的。不同版本、不同 Hadoop 安装路径需要自行核对脚本假设。

## 功能

| 文件 / 目录 | 作用 |
| --- | --- |
| `cluster.conf` | 三台节点、固定 IP、网关、DNS、NTP、功能开关的统一配置，**使用前必须按自己的 VMnet8 修改** |
| `preflight-network.sh` | 配置前只读检查：参数、网段、地址冲突、当前 IP/MAC、节点间连通性 |
| `bootstrap-node.sh` | 在每台虚拟机本机运行：重建 machine-id 与 SSH 主机密钥、设置主机名、配置静态 IP |
| `setup-cluster.sh` | 在 master 以 root 运行：校验克隆机唯一性、分发 root 公钥和脚本、远程调用节点配置器、检查互信与 chrony |
| `configure-node.sh` | 由 setup 调用：维护 `/etc/hosts`、chrony、sshd、firewalld/SELinux 等系统配置 |
| `lib/common.sh`、`lib/filter_hosts.awk` | 日志、配置解析、受管配置块、hosts 过滤等公共函数 |
| `collect-hadoop-info.sh` | 只读采集 Hadoop 用户、路径、版本、环境变量与配置，排错用 |
| `hive-cluster/` | 已安装 Hive 4.0.1 的实验环境用的启停/状态脚本与冒烟 SQL |
| `HIVE_GUIDE.md` | 本次 Hive 4.0.1 + MySQL Metastore 的安装、校验、兼容问题和 Beeline 验证记录 |
| `START_HERE.md` | 本次三节点实际部署记录：集群拓扑、配置修改、验证结果、备份与日常命令 |
| `applied-hadoop-config/` | 本次实际写入三台的 Hadoop 配置快照，供对照 |
| `applied-hive-config/` | 脱敏 Hive 配置快照（真实数据库密码只在各 VM 的 `hive-site.xml`，不入库） |

## 脚本范围

**本仓库的系统脚本不会自动修改 Hadoop 的 XML 配置，也不会自动格式化 NameNode。** 本次从伪分布式改成完全分布式时，实际还用 root SSH 修改了三台的 `core-site.xml`、`hdfs-site.xml`、`mapred-site.xml`、`yarn-site.xml`、`workers`，新建 `/opt/hadoop-cluster-data` 并执行一次 `hdfs namenode -format`。完整过程和实际值记录在 [START_HERE.md](START_HERE.md) 与 `applied-hadoop-config/` 中，可以照着适配自己的环境。

同样，`hive-cluster/` 假定 Hive 4.0.1 已安装在 `/opt/hive`，路径、HDFS 目录和 MySQL 服务与 [HIVE_GUIDE.md](HIVE_GUIDE.md) 一致；它不是通用的 Hive 安装器。

## 前置条件

1. 一台 Windows 宿主机上的 VMware Workstation，三台从同一模板完整克隆的 CentOS 7/8 虚拟机。
2. 模板里已安装并配置好伪分布式 Hadoop；记下 `HADOOP_HOME` 和 Hadoop 运行用户（本次为 `hadoop`）。
3. 在 VMware 里为三台重新生成不同的 MAC，并把网络适配器统一设为 **NAT（VMnet8）**。
4. 三台都能用 root 登录（首次 `ssh-copy-id` 需要密码或现有公钥）。
5. 建议先给三台虚拟机拍快照。脚本会修改主机名、静态 IP、SSH 主机密钥、`/etc/hosts`、chrony、firewalld 和 SELinux。

## 快速开始

以下命令都以 root 在虚拟机内运行。**先修改 `cluster.conf`，并保证三台使用同一份配置。**

```bash
# 1) 在每台查看当前地址并做只读检查（可选的位置参数是其他节点的当前 DHCP 地址）
bash preflight-network.sh --node master
bash preflight-network.sh --node slave1 <其他节点当前IP...>
bash preflight-network.sh --node slave2 <其他节点当前IP...>

# 2) 在每台虚拟机本机各运行一次（脚本会更换该机身份和 IP，SSH 会断开）
bash bootstrap-node.sh --node master
bash bootstrap-node.sh --node slave1
bash bootstrap-node.sh --node slave2

# 3) 三台都能从新静态 IP 登录后，只在 master 上运行
bash setup-cluster.sh

# 4) 可选：只读核对模板中 Hadoop 的真实安装与配置
bash collect-hadoop-info.sh
```

第 3 步会通过 SSH 到从机，按需输入 root 密码以安装公钥；完成后三台 root 互信。Hadoop 的 XML 修改、新的数据目录与只格式化一次的步骤请看 [START_HERE.md](START_HERE.md)，不要直接对已用过的旧 NameNode 目录再次 `hdfs namenode -format`。

部署完 Hadoop 后，如使用相同的 Hive 4.0.1 实验环境，可把 `hive-cluster/` 复制到三台的 `/home/hadoop/hive-cluster/`：

```bash
/home/hadoop/hive-cluster/hive-cluster-start.sh
/home/hadoop/hive-cluster/hive-cluster-status.sh
/home/hadoop/hive-cluster/hive-cluster-stop.sh
```

## 本次验证结果

- 三台 machine-id、SSH 主机密钥和网卡 MAC 各不相同；静态 IP 为 `.101/.102/.103`。
- master 上运行 NameNode、SecondaryNameNode、ResourceManager；slave1/slave2 上运行 DataNode、NodeManager。
- `hdfs dfsadmin -report`：Live datanodes = 2；`yarn node -list`：Total Nodes = 2，均 RUNNING。
- `/smoke/hello.txt` 写入并读回成功；`hdfs fsck` 显示两个副本位于两个 DataNode，`Live_repl=2`、`HEALTHY`。
- HDFS NameNode UI（9870）显示 Live Nodes = 2；ResourceManager UI（8088）显示两个节点 RUNNING。
- 在 Hadoop 3.4.3 + Java 8 上扩展安装 Hive 4.0.1，并通过 ORC 表写入、聚合查询验证。

详细截图与验证过程见 [START_HERE.md](START_HERE.md) 与 [HIVE_GUIDE.md](HIVE_GUIDE.md)。本仓库不包含实验报告、个人姓名/学号或截图。

## 安全说明

本脚本为**隔离实验网**准备，会：

- 允许 root SSH 登录（安装公钥前后需要）；
- 停止并禁用 firewalld；
- 将 SELinux 置为 disabled；
- 允许 tty1 root 自动登录（`ENABLE_CONSOLE_AUTOLOGIN`，可设为 `no`）。

不要把这些设置原样用于生产服务器、校园公共网或公网。若只需部分功能，请先改 `cluster.conf` 中的开关并自行审查脚本。仓库中没有真实密码；`cluster.conf` 不含口令，Hive 元数据库密码是部署时随机生成、仅保存在对应虚拟机的 `hive-site.xml` 中。

## 回退

- 每台执行 bootstrap 前应有快照；`bootstrap-node.sh` 会重置身份、主机密钥和网络，**已加入集群后不要重复运行**。
- 旧 Hadoop 配置在本次部署备份为 `$HADOOP_HOME/etc/hadoop.before-cluster.20261222-0935`；脚本不删除原 `/home/hadoop/dfs`。
- 不要对已初始化并写入数据的集群重复 `hdfs namenode -format`。

## 已知限制

- 面向一台宿主机、三台 VMnet8 NAT 克隆机；其他拓扑需要修改配置与脚本。
- 不自动安装 JDK、Hadoop、MySQL 或 Hive，也不自动修改 Hadoop XML；它们是本次实验的准备工作，记录见文档。
- CentOS 7/8 的兼容处理只做了条件分支，未在 CentOS 7 真机完整回归。

## 说明

脚本与文档由项目作者在真实三台虚拟机上执行、验证和排错；初稿编写和文字整理使用了 AI 编程助手辅助。AI 生成内容未经真机验证前不应视为可用。

## License

[MIT](LICENSE)
