# StarRocks Installer

Automated lifecycle toolkit for deploying, configuring, scaling, upgrading, and safely downgrading [StarRocks](https://github.com/StarRocks/starrocks) clusters on bare-metal/VM hosts (CentOS/RHEL 7+) and Docker Compose.

[![CI](https://github.com/zhuxt2015/starrocks_installer/actions/workflows/ci.yml/badge.svg)](https://github.com/zhuxt2015/starrocks_installer/actions/workflows/ci.yml)
[![License: Apache 2.0](https://img.shields.io/badge/license-Apache%202.0-blue.svg)](LICENSE)
[![Release](https://img.shields.io/github/v/release/zhuxt2015/starrocks_installer)](https://github.com/zhuxt2015/starrocks_installer/releases)

[中文文档](README_ZH.md) | [Contributing](CONTRIBUTING.md) | [Security Policy](SECURITY.md)

![demo.gif](https://github.com/user-attachments/assets/31d79995-a256-44a2-b078-bd2d9e47492f)

## Why This Exists

Operating StarRocks clusters across multiple nodes requires repeatable OS tuning, strict pre-flight safety checks, ordered rolling upgrades/downgrades, and reliable metadata synchronization. `starrocks_installer` automates the full cluster lifecycle with non-destructive safety guards and crash-recoverable state tracking.

## Compatibility

| Component | Supported | Notes |
|---|---|---|
| **StarRocks** | `3.5.x`, `3.x` | JDK 17 (default) and JDK 11 supported |
| **Bare-metal / VM** | CentOS 7.9 (verified) | Ubuntu / Rocky Linux support tracked in Roadmap |
| **Deployment Modes** | Shared-Nothing (single & multi-node) | Bare-metal scripts |
| **Docker Compose** | Shared-Data (`FE` + `CN` + MinIO) | Single-host and 3-node templates in [`docker-starrocks/`](docker-starrocks/README.md) |

## Key Capabilities

- **Non-Destructive Install Guards**: Refuses to overwrite existing FE/BE installations, systemd units, non-empty data directories, or symlinked paths before stopping services or mutating OS settings.
- **OS & Hardware Initialization**: Automated setup for limits, SELinux, THP, swap, sysctl, firewall, umask, NTP, NIC RX/TX ring buffers (`set_ring_buffer`), passwordless SSH (`reuse_existing_ssh=true` option), and explicit-device disk preparation (`scripts/disk_mount.sh`).
- **Integrity-Verified Distribution**: Partial `.part` downloads with rename-after-verify and SHA-256 verification across nodes; supports both online downloads and offline tarballs.
- **Rolling Upgrade & Crash-Safe Downgrade**:
  - Enforces StarRocks downgrade version compatibility rules and waits for FE metadata image sync.
  - `./downgrade/downgrade.sh all|resume` persists FE scheduling freezes and per-node install ledgers so interrupted downgrades can safely resume without premature cluster rebalancing.
- **Cluster Operations**: Unified entrypoints for start/stop (`cluster.sh`), scaling (`scale/scale.sh`), shrinking (`shrink/shrink.sh`), configuration distribution (`scripts/config_distribution.sh`), and AuditLoader plugin setup (`scripts/auditloader_setup.sh`).
- **Docker Compose Templates**: Ready-to-use single-host and 3-node Shared-Data deployment manifests under [`docker-starrocks/`](docker-starrocks/README.md).

## Quick Start

> **Prerequisites**
> - Control host: Bash 4+ and Python 3
> - Target hosts: `root` or passwordless `sudo` access (or preconfigured SSH/sudo with `reuse_existing_ssh=true`)

```bash
git clone https://github.com/zhuxt2015/starrocks_installer.git
cd starrocks_installer
chmod +x install_starrocks.sh

# 1. Edit configuration templates (or point STARROCKS_CONFIG_DIR to an external config directory)
vim config/config.properties
vim config/hosts.properties
vim config/fe.conf
vim config/be.conf

# 2. Run installation
./install_starrocks.sh
```

> **Tip**: Keep production credentials outside the repository by setting `STARROCKS_CONFIG_DIR=/path/to/private/config` before running any command. Never commit real host passwords to Git.

## Cluster Lifecycle Commands

| Operation | Command |
|---|---|
| Install cluster | `./install_starrocks.sh` |
| Start / stop cluster | `./cluster.sh start all` / `./cluster.sh stop all` |
| Start / stop FE or BE | `./cluster.sh start fe` / `./cluster.sh stop be` |
| Rolling upgrade | `./upgrade/upgrade.sh [all\|fe\|be]` |
| Crash-safe downgrade | `./downgrade/downgrade.sh [all\|resume\|fe\|be]` |
| Scale out FE / BE | `./scale/scale.sh [all\|fe\|be]` |
| Shrink FE / BE | `./shrink/shrink.sh [all\|fe\|be]` |
| Distribute configs | `./scripts/config_distribution.sh` |
| Setup AuditLoader | `./scripts/auditloader_setup.sh` |
| Mount blank data disk | `sudo bash scripts/disk_mount.sh /dev/<blank_device> /data1` |
| Uninstall cluster | `./uninstall.sh` |

## Testing

All safety guards, downgrade state machines, scheduling freeze recovery, and TPC-DS validation helpers run offline in isolated mock environments (Bash 4+ and Python 3 required):

```bash
# Shell syntax check
for f in $(find . -name '*.sh' -not -path './.git/*'); do bash -n "$f"; done

# Bash safety & downgrade suites (Linux / Bash 4+)
bash tests/installer_safety_test.sh
bash tests/installer_downgrade_test.sh
bash tests/downgrade_scheduling_test.sh

# Python unit & benchmark self-tests
python3 -m unittest -v tests/tpcds_load_test.py
python3 tests/tpcds_benchmark.py --self-test
```

## Contributing & Security

- Check open [Roadmap & Good First Issues](https://github.com/zhuxt2015/starrocks_installer/issues) and read [CONTRIBUTING.md](CONTRIBUTING.md).
- Report security issues privately according to [SECURITY.md](SECURITY.md).

## License

Licensed under the [Apache License 2.0](LICENSE).
