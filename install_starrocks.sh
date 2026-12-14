#!/bin/bash
###################################################
# 功能:
# 1. ssh免密
# 2. 环境检查
# 3. 环境初始化
# 4. 部署
###################################################
set -euo pipefail
START_TIME=$(date +%s)

INSTALLER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$INSTALLER_DIR/scripts/log.sh"
source "$INSTALLER_DIR/scripts/common.sh"
read_config
read_fe_config
read_be_config
bash "$INSTALLER_DIR/scripts/passwordless.sh"
check_install_targets
bash "$INSTALLER_DIR/scripts/check_environment.sh"
if [[ ${initialize_system:-true} == true ]]; then
    bash "$INSTALLER_DIR/scripts/init_environment.sh"
fi
bash "$INSTALLER_DIR/scripts/deploy.sh"
# 计算安装时长
END_TIME=$(date +%s)
DURATION=$((END_TIME - START_TIME))
MINUTES=$((DURATION / 60))
SECONDS=$((DURATION % 60))
log_info "Total installation time: ${MINUTES}m${SECONDS}s"
log_info "Start FE service: sudo systemctl start starrocks_fe"
log_info "Stop FE service: sudo systemctl stop starrocks_fe"
log_info "Check FE service status: sudo systemctl status starrocks_fe"
log_info "Restart FE service: sudo systemctl restart starrocks_fe"

log_info "Start BE service: sudo systemctl start starrocks_be"
log_info "Start BE service: sudo systemctl stop starrocks_be"
log_info "Check BE service status: sudo systemctl status starrocks_be"
log_info "Restart BE service: sudo systemctl restart starrocks_be"

log_info "Start Cluster: bash ./cluster.sh start all"
log_info "Stop Cluster: bash ./cluster.sh stop all"
log_info "Upgrade Cluster: bash ./upgrade/upgrade.sh all"
log_info "Download Cluster: bash ./downgrade/downgrade.sh all"
log_info "uninstall Cluster: bash ./uninstall.sh"
