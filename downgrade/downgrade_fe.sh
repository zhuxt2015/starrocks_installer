#!/bin/bash
###################################################
# 功能:降级所有FE服务
###################################################
set -eu

leader_ip=""
fe_ip=()

main() {
    local SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    source "$SCRIPT_DIR/../scripts/log.sh"
    source "$SCRIPT_DIR/../scripts/common.sh"

    read_config
    read_fe_config
    read_be_config
    expected_version=$downgrade_version
    local backup_tag="$(date +%Y%m%d%H%M%S)-$$"
    local service="fe"
    local current_version=""
    if [ -n "$leader" ]; then
        log_info "Downgrade all ${service^^} to new version $downgrade_version"
        package_filename="StarRocks-${downgrade_version}-centos-amd64.tar.gz"
        package_filepath="${package_path%/}/$package_filename"
        downgrade_refresh_fe
        # Reject the entire batch before snapshot or stopping any node.
        for host in "${fe_ip[@]}"; do
            local node_state
            node_state=$(downgrade_node_remote "$host" fe status)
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
        download_package "$downgrade_version"
        downgrade_validate_package fe
        local digest
        digest=$(sha256sum "$package_filepath" | awk '{print $1}')
        # Resume recovery of dead FEs belongs to the frozen full coordinator.
        create_image_file
        local state selected rc rounds=0 limit=$(( ${#fe_ip[@]} * 3 + 1 ))
        while (( rounds < limit )); do
            rounds=$((rounds+1))
            downgrade_refresh_fe
            selected=''
            for host in "${fe_ip[@]}"; do
                state=$(downgrade_node_remote "$host" fe status)
                current_version=$downgrade_version
                if [[ $state != pending ]]; then
                    current_version=$(get_current_version "$host" fe)
                    current_version=${current_version%%-*}
                fi
                if [[ $current_version == "$downgrade_version" && $state != pending ]]; then
                    check_service_status "$host" fe
                    continue
                fi
                if [[ $state == pending && ${STARROCKS_DOWNGRADE_FROZEN:-} != "$downgrade_version" ]]; then
                    log_error "Pending FE ledger requires frozen full-cluster all/resume"
                    return 1
                fi
                [[ $current_version == "$downgrade_version" ]] || check_downgrade_version "$current_version" "$downgrade_version"
                selected=$host
                break
            done
            [[ -n $selected ]] || break
            distribute_install_file "$selected"
            downgrade_node_remote "$selected" fe stage "$backup_tag" "$digest"
            rc=0
            downgrade_node_run "$selected" fe || rc=$?
            if (( rc == 75 )); then continue; fi
            (( rc == 0 )) || return "$rc"
        done
        if [[ -n $selected ]]; then
            log_error "FE role changes prevented completing the downgrade"
            return 1
        fi
    fi
    #打印集群信息
    log_info "StarRocks cluster information:"
    mysql_command_exec "show frontends;"
}
main
