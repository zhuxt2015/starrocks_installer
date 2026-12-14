#!/bin/bash
###################################################
# 功能:降级所有BE服务
###################################################
set -eu

main() {
    local SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    source "$SCRIPT_DIR/../scripts/log.sh"
    source "$SCRIPT_DIR/../scripts/common.sh"

    read_config
    read_fe_config
    read_be_config
    local backup_tag="$(date +%Y%m%d%H%M%S)-$$"
    local service="be"
    if [ -n "$backend" ]; then
        log_info "Downgrade all ${service^^} to new version $downgrade_version"
        package_filename="StarRocks-${downgrade_version}-centos-amd64.tar.gz"
        package_filepath="${package_path%/}/$package_filename"
        download_package "$downgrade_version"
        downgrade_validate_package be
        local digest
        digest=$(sha256sum "$package_filepath" | awk '{print $1}')
        downgrade_refresh_fe
        expected_version=$downgrade_version
        # Standalone BE downgrade is allowed only after all FEs reached the target.
        for host in "${fe_ip[@]}"; do
            check_service_status "$host" fe
        done
        IFS=',' read -ra BACKENDS <<< "$backend"
        for host in "${BACKENDS[@]}"; do
            local current_version
            local node_state
            node_state=$(downgrade_node_remote "$host" be status)
            if [[ $node_state == pending ]]; then
                [[ ${STARROCKS_DOWNGRADE_FROZEN:-} == "$downgrade_version" ]] || return 1
                continue
            fi
            current_version=$(get_current_version "$host" "$service")
            current_version=${current_version%%-*}
            if [[ $current_version == "$downgrade_version" ]]; then
                check_service_status "$host" "$service"
                continue
            fi
            check_downgrade_version "$current_version" "$downgrade_version"
        done
        pause_be_scheduling
        for host in "${BACKENDS[@]}"; do
            local current_version node_state
            node_state=$(downgrade_node_remote "$host" be status)
            current_version=$downgrade_version
            if [[ $node_state != pending ]]; then
                current_version=$(get_current_version "$host" "$service")
                current_version=${current_version%%-*}
            fi
            if [[ $current_version == "$downgrade_version" && $node_state != pending ]]; then
                check_service_status "$host" "$service"
                continue
            fi
            if [[ $node_state == pending && ${STARROCKS_DOWNGRADE_FROZEN:-} != "$downgrade_version" ]]; then
                log_error "Pending BE ledger requires frozen full-cluster all/resume"
                return 1
            fi
            [[ $current_version == "$downgrade_version" ]] || check_downgrade_version "$current_version" "$downgrade_version"
            distribute_install_file "$host"
            downgrade_node_remote "$host" be stage "$backup_tag" "$digest"
            downgrade_node_run "$host" be
        done
        restore_be_scheduling
        trap - EXIT INT TERM
    fi
    #打印集群信息
    log_info "StarRocks ${service^^} cluster information:"
    mysql_command_exec "show frontends;show backends;"
}
main
