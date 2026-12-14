#!/bin/bash
###################################################
# 功能:升级所有BE服务
###################################################
set -eu

main() {
    local SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    source "$SCRIPT_DIR/../scripts/log.sh"
    source "$SCRIPT_DIR/../scripts/common.sh"

    read_config
    read_fe_config
    read_be_config
    local service="be"
    if [ -n "$backend" ]; then
        log_info "Upgrade all ${service^^} to new version $upgrade_version"
        package_filename="StarRocks-${upgrade_version}-centos-amd64.tar.gz"
        package_filepath="${package_path%/}/$package_filename"
        download_package "$upgrade_version"
        get_fe_ip
        leader=$leader_ip
        pause_be_scheduling
        expected_version=$upgrade_version
        IFS=',' read -ra BACKENDS <<< "$backend"
        for host in "${BACKENDS[@]}"; do
            local current_version
            current_version=$(get_current_version "$host" "$service")
            current_version=${current_version%-*}
            if [[ "$current_version" == "$upgrade_version" ]];then
                log_info "Skip upgrade $host ${service^^}, current version $current_version is equal to upgrade version $upgrade_version"
                continue
            fi
            if printf "%s\n%s" "$current_version" "$upgrade_version" | sort -V | head -n1 | grep -q "^$upgrade_version$"; then
                log_info "Skip upgrade $host ${service^^}, current version $current_version is greater than upgrade version $upgrade_version"
                continue
            fi
            log_info "Upgrade $host ${service^^} from version $current_version to version $upgrade_version"
            distribute_install_file "$host"
            stop_service "$host" "$service"
            tar_sub_dir=${package_filename%.tar.gz}
            service_path="${install_path%/}/$service"
            # 备份和替换文件
            log_info "Backup and replace ${service^^} files on $host"
            local commands=(
                "sudo tar xf $package_filepath -C ${install_path} ${tar_sub_dir}/$service"
                "mv $service_path/lib $service_path/lib_$(date +%Y%m%d%H%M%S)"
                "mv $service_path/bin $service_path/bin_$(date +%Y%m%d%H%M%S)"
                "cp -r ${install_path%/}/${tar_sub_dir}/${service}/lib $service_path/"
                "cp -r ${install_path%/}/${tar_sub_dir}/${service}/bin $service_path/"
                "sudo rm -rf ${install_path%/}/${tar_sub_dir}"
            )
            loop_remote_exec "$host" "${commands[@]}"
            start_service "$host" "$service"
            check_service_status "$host" "$service"
        done
        restore_be_scheduling
        trap - EXIT INT TERM
    fi
    #打印集群信息
    log_info "StarRocks ${service^^} cluster information:"
    mysql_command_exec "show backends;"
}
main
