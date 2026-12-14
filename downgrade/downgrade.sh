#!/bin/bash
###################################################
# 功能:
# 1. 统一管理 FE/BE/集群降级
###################################################
set -eu

DOWNGRADE_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$DOWNGRADE_SCRIPT_DIR/../scripts/log.sh"
source "$DOWNGRADE_SCRIPT_DIR/../scripts/common.sh"

usage() {
    cat <<'EOF'
Usage:
  bash ./downgrade/downgrade.sh [all|resume|fe|be]
  all/resume: persistent full-FE scheduling freeze; rerun with the same target/topology
  after failure. State/backups: install_path/fe/conf/.downgrade-scheduling (private).
  resume continues sealed per-node target installs after verified scheduling freeze.
  Node ledger: install_path/{fe,be}/.downgrade-node; old programs: *_backup_tag.
  Offline nodes require a same-target valid ledger; no blind restart or rollback.
  Restoration requires target Alive; never delete private stages/backups to retry.
  fe/be: standalone legacy flow, no full-cluster scheduling protection.
  Unrelated fe.conf edits are preserved and block freeze/restore; resolve before resume.
  Requires python3 and direct per-FE http_port /api/_set_config access (admin role).
  Optional STARROCKS_DOWNGRADE_PACKAGE_SHA256 pins a trusted target package SHA.
  Run one coordinator at a time; completed private backups are retained/archived.
EOF
}

main() {
    local target=${1:-all}
    local start_time
    local end_time
    local duration

    start_time=$(date +%s)

    case "$target" in
        all|resume)
            read_config
            read_fe_config
            read_be_config
            [[ $downgrade_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
            downgrade_scheduling_prepare || return 1
            trap 'downgrade_scheduling_failed $?' EXIT
            trap 'exit 130' INT
            trap 'exit 143' TERM
            downgrade_scheduling_freeze || return 1
            export STARROCKS_DOWNGRADE_FROZEN=$downgrade_version
            export STARROCKS_DOWNGRADE_FE_SET=$(printf '%s\n' "${fe_ip[@]}" | LC_ALL=C sort | tr '\n' ',')
            downgrade_recover_pending_fe || return 1
            bash "$DOWNGRADE_SCRIPT_DIR/downgrade_fe.sh" || return 1
            bash "$DOWNGRADE_SCRIPT_DIR/downgrade_be.sh" || return 1
            downgrade_scheduling_restore || return 1
            trap - EXIT INT TERM
            ;;
        fe)
            bash "$DOWNGRADE_SCRIPT_DIR/downgrade_fe.sh"
            ;;
        be)
            bash "$DOWNGRADE_SCRIPT_DIR/downgrade_be.sh"
            ;;
        *)
            usage
            exit 1
            ;;
    esac

    end_time=$(date +%s)
    duration=$((end_time - start_time))
    log_info "Total downgrade time: $((duration / 60))m$((duration % 60))s"
}

main "$@"
