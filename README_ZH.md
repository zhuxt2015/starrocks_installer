# [StarRocks](https://github.com/StarRocks/starrocks) 一键安装与生命周期管理工具

StarRocks 是一款高性能分析型数据仓库，使用向量化、MPP 架构、CBO、智能物化视图、可实时更新的列式存储引擎等技术实现多维、实时、高并发的数据分析。[官方文档](https://docs.starrocks.io/zh/docs/introduction/StarRocks_intro/)

[![CI](https://github.com/zhuxt2015/starrocks_installer/actions/workflows/ci.yml/badge.svg)](https://github.com/zhuxt2015/starrocks_installer/actions/workflows/ci.yml)
[![License: Apache 2.0](https://img.shields.io/badge/license-Apache%202.0-blue.svg)](LICENSE)

[English README](README.md) | [贡献指南](CONTRIBUTING.md) | [安全说明](SECURITY.md)

![demo.gif](https://github.com/user-attachments/assets/31d79995-a256-44a2-b078-bd2d9e47492f)

## 目录
- [支持版本](#支持版本)
- [支持部署模式](#支持部署模式)
- [兼容系统](#兼容系统)
- [功能特性](#-功能特性)
- [快速部署](#快速部署)
- [安装保护与安全机制](#安装保护与安全机制)
- [运维命令汇总](#运维命令汇总)
- [本地测试](#本地测试)
- [贡献与许可](#贡献与许可)

## 支持版本
| 版本 | 状态 | 说明 |
|---|---|---|
| 3.5.x | ✅ 已支持 | 默认搭配 JDK 17 |
| 3.x.x | ✅ 已支持 | 支持 JDK 11 / JDK 17 |
| 2.x.x | 待测试 | - |

## 支持部署模式
| 部署模式 | 状态 | 说明 |
|---|---|---|
| 单节点 / 多节点 存算一体 | ✅ 已支持 | 物理机 / 虚拟机脚本部署 |
| 容器化 存算分离 (FE + CN + MinIO) | ✅ 已提供模板 | 见 [`docker-starrocks/README.md`](docker-starrocks/README.md) |

## 兼容系统
| 操作系统 | 版本 | 状态 |
|---|---|---|
| CentOS | 7.9 | ✅ 已验证 |
| Ubuntu | 22.04 / 24.04 | 规划中（见 Roadmap Issue） |

## ✨ 功能特性

1. **前置与环境检查**：AVX2 指令集、CPU/内存、端口占用、已有服务与非空数据目录保护检查
2. **用户与免密**：安装用户创建、SSH 免密认证（支持 `reuse_existing_ssh=true` 仅校验复用）
3. **系统参数初始化**：字符集、YUM 源、limits、SELinux、关闭 THP 与 swap、sysctl 网络参数、网卡 Ring Buffer 优化（`set_ring_buffer`）、umask、防火墙、NTP 时间同步
4. **JDK 与安装包管理**：支持 JDK 11 / 17，支持在线下载（`.part` 校验后原子落盘）及离线包 SHA-256 跨节点分发校验
5. **全生命周期运维**：
   - systemd 开机自启与宕机自重启
   - 统一启停入口 `./cluster.sh`
   - 配置同步分发 `./scripts/config_distribution.sh`
   - AuditLoader 审计插件安装 `./scripts/auditloader_setup.sh`
   - 扩容 / 缩容（`./scale/scale.sh`、`./shrink/shrink.sh`）
   - 滚动升级与可断点恢复的安全降级（`./upgrade/upgrade.sh`、`./downgrade/downgrade.sh`）
   - 集群卸载（`./uninstall.sh`）

## 快速部署

> ⚠️ 注意：
> - 控制机建议 Bash 4+、Python 3；目标机安装用户需具备 sudo 权限或为 root 用户
> - 强烈建议通过 `STARROCKS_CONFIG_DIR` 指定仓库外的独立配置目录，避免将真实服务器 IP 与密码写入版本库

```bash
git clone https://github.com/zhuxt2015/starrocks_installer.git
cd starrocks_installer
chmod +x install_starrocks.sh

# 修改配置模板（或复制到外部目录后设置 STARROCKS_CONFIG_DIR）
vim config/config.properties
vim config/hosts.properties
vim config/fe.conf
vim config/be.conf

# 执行安装
./install_starrocks.sh
```

## 安装保护与安全机制

- **非破坏性安装检查**：安装前自动检测已有 FE/BE 安装目录、systemd 服务、非空数据目录及符号链接；发现冲突立即退出，不覆盖已有集群数据。安装流程不再自动分区或格式化磁盘，空白数据盘需人工核实后显式执行 `sudo bash scripts/disk_mount.sh /dev/<空白磁盘> /data1`。
- **安全开关**：
  - `reuse_existing_ssh=true`：仅验证已有免密 SSH 与免密 sudo，不创建用户或覆盖授权密钥。
  - `initialize_system=false`：跳过系统参数初始化，适合已完成合规准备的主机。
  - `STARROCKS_CONFIG_DIR`：指定外部配置目录路径。
- **可恢复降级（`downgrade.sh all` / `resume`）**：
  - 内置跨版本降级矩阵校验与元数据 image 同步等待；
  - 在全部 FE 持久冻结调度并记录每节点私有账本（`install_path/{fe,be}/.downgrade-node`），异常中断后保持同一目标与拓扑执行 `./downgrade/downgrade.sh resume` 即可接续，全部节点目标版本 `Alive` 后自动恢复原调度配置。

## 运维命令汇总

| 操作 | 命令 |
|---|---|
| 启动 / 停止集群 | `./cluster.sh start all` / `./cluster.sh stop all` |
| 启停 FE / BE | `./cluster.sh start fe` / `./cluster.sh stop be` |
| 滚动升级 | `./upgrade/upgrade.sh [all\|fe\|be]` |
| 安全降级 / 断点恢复 | `./downgrade/downgrade.sh [all\|resume\|fe\|be]` |
| 扩容节点 | `./scale/scale.sh [all\|fe\|be]` |
| 缩容节点 | `./shrink/shrink.sh [all\|fe\|be]` |
| 配置分发 | `./scripts/config_distribution.sh` |
| 安装 AuditLoader | `./scripts/auditloader_setup.sh` |
| 卸载集群 | `./uninstall.sh` |

## 配置模板示例

### `config/config.properties`
```properties
online_install=false
reuse_existing_ssh=false
initialize_system=true
install_user=starrocks
leader=192.168.1.10
follower=192.168.1.11,192.168.1.12
backend=192.168.1.10,192.168.1.11,192.168.1.12
install_ntp=false
ntp_server_ip=192.168.1.10
starrocks_version=3.5.16
install_path=/opt/starrocks
jdk_package=java-17-openjdk-devel.x86_64
java_major_version=17
java_home=/usr/lib/jvm/java-17-openjdk
```

### `config/hosts.properties`
```properties
# Format: host,port,normal_user,normal_user_password,root_password,use_sudo
192.168.1.10,22,deploy,CHANGE_ME_PASSWORD,CHANGE_ME_ROOT_PASSWORD,true
192.168.1.11,22,deploy,CHANGE_ME_PASSWORD,CHANGE_ME_ROOT_PASSWORD,true
192.168.1.12,22,deploy,CHANGE_ME_PASSWORD,CHANGE_ME_ROOT_PASSWORD,true
```

## 本地测试

```bash
# 语法检查
for f in $(find . -name '*.sh' -not -path './.git/*'); do bash -n "$f"; done

# Bash 4+ 隔离安全测试与降级状态机测试（不连接远端主机）
bash tests/installer_safety_test.sh
bash tests/installer_downgrade_test.sh
bash tests/downgrade_scheduling_test.sh

# Python 单元测试与自检
python3 -m unittest -v tests/tpcds_load_test.py
python3 tests/tpcds_benchmark.py --self-test
```

## 贡献与许可

- 欢迎查看 [Issues](https://github.com/zhuxt2015/starrocks_installer/issues) 与 [CONTRIBUTING.md](CONTRIBUTING.md) 参与贡献。
- 本项目采用 [Apache License 2.0](LICENSE) 开源许可。
