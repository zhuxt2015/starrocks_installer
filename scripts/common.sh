#!/bin/bash
###################################################
# 功能:
# 1. 获取config.properties和hosts.properties配置文件中的所有配置
# 2. 通用方法
###################################################
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="${STARROCKS_CONFIG_DIR:-$SCRIPT_DIR/../config}"
setup_config_file="$CONFIG_DIR/config.properties"
hosts_config_file="$CONFIG_DIR/hosts.properties"
fe_config_file="$CONFIG_DIR/fe.conf"
be_config_file="$CONFIG_DIR/be.conf"
remote_init_config="$SCRIPT_DIR/remote_init.sh"
disk_mount_file="$SCRIPT_DIR/disk_mount.sh"


# 使用普通数组存储主机名列表
declare -a host_list=()
declare -a fe_ip=()
# 使用关联数组存储配置
declare -A server_configs
# 使用关联数组存储配置
declare -A fe_configs
# 使用关联数组存储配置
declare -A be_configs
# Bash 4.2 loses function-local declare -gA compound assignments; declare here.
declare -A downgrade_scheduling_original
#主节点
main_node=""

# 检查文件是否存在
check_file() {
    if [[ ! -f "$1" ]]; then
        log_error "file not found:: $1"
        return 1
    fi
}
# 检查文件是否存在
check_directory() {
    if [[ ! -d "$1" ]]; then
        log_error "Directory not found:: $1"
        exit 1
    fi
}
# 读取主机配置
read_hosts_config() {
    check_file "$hosts_config_file"
    local first_host=true
    host_list=()
    server_configs=()

    # 使用进程替换而不是管道
    while IFS=',' read -r host port normal_user normal_pass root_pass use_sudo; do
        # 去除每个字段前后空格
        host=$(echo "$host" | xargs)
        port=$(echo "$port" | xargs)
        normal_user=$(echo "$normal_user" | xargs)
        normal_pass=${normal_pass%$'\r'}
        root_pass=${root_pass%$'\r'}
        use_sudo=$(echo "${use_sudo:-}" | xargs)
        # 设置默认端口
        if [ -z "$port" ]; then
            port="22"
        fi
        # 默认使用 sudo 模式，兼容旧版 5 列 hosts.properties
        if [ -z "$use_sudo" ]; then
            use_sudo="true"
        fi
        [[ $port =~ ^[0-9]+$ && ${#port} -le 5 ]] && (( 10#$port > 0 && 10#$port < 65536 )) || {
            log_error "Invalid SSH port for $host"; return 1;
        }
        [[ $use_sudo == true || $use_sudo == false ]] || { log_error "Invalid use_sudo for $host"; return 1; }
        if [[ "$host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            host_list+=("$host")
            server_configs["${host}_port"]=$port
            server_configs["${host}_user"]=$normal_user
            server_configs["${host}_password"]=$normal_pass
            server_configs["${host}_root_password"]=$root_pass
            server_configs["${host}_use_sudo"]=$use_sudo
        fi
        if [ "$first_host" = true ]; then
            main_node=$host
            first_host=false
            log_info "Main node is set to $main_node"
        fi
    done < <(grep -v '^#' "$hosts_config_file" | grep -v '^$')
}

# 读取安装配置
read_config() {
    check_file "$setup_config_file"

    # 读取所有配置
    while IFS='=' read -r key value || [ -n "$key" ]; do
        # 跳过注释和空行
        [[ $key =~ ^#.*$ ]] || [ -z "$key" ] && continue
        key=$(echo "$key" | tr -d ' \t\r')
        [[ $key =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || { log_error "Invalid configuration key"; return 1; }
        value=${value%$'\r'}
        value="${value#"${value%%[![:space:]]*}"}"
        value="${value%"${value##*[![:space:]]}"}"
        printf -v "$key" '%s' "$value"
    done < "$setup_config_file"
    #使用sed替换package_filename=StarRocks-${starrocks_version}-centos-amd64.tar.gz中的${starrocks_version}
    package_filename=${package_filename//'${starrocks_version}'/$starrocks_version}
    [[ $install_user =~ ^[a-z_][a-z0-9_-]*$ ]] || { log_error "Invalid install_user"; return 1; }
    [[ $starrocks_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { log_error "Invalid StarRocks version"; return 1; }
    validate_directory_path "$install_path"
    validate_directory_path "$package_path"
    read_hosts_config
    local node
    for node in ${leader//,/ } ${follower//,/ } ${backend//,/ }; do
        [[ -n ${server_configs[${node}_port]:-} ]] || { log_error "Missing host configuration for $node"; return 1; }
    done
}

# 读取安装配置
read_fe_config() {
    check_file "$fe_config_file"

    # 读取所有配置
    while IFS='=' read -r key value || [ -n "$key" ]; do
        # 跳过注释和空行
        [[ $key =~ ^#.*$ ]] || [ -z "$key" ] && continue
        # 去除空格
        key=$(echo "$key" | tr -d ' \t\r')
        [[ $key =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || { log_error "Invalid configuration key"; return 1; }
        value=${value%$'\r'}
        value="${value#"${value%%[![:space:]]*}"}"
        value="${value%"${value##*[![:space:]]}"}"
        fe_configs["$key"]=$value

        if [[ ${key} =~ .*_port$ ]];then
            [[ $value =~ ^[0-9]+$ ]] && (( value > 0 && value < 65536 )) || { log_error "Invalid port: $key"; return 1; }
            printf -v "$key" '%s' "$value"
        fi
    done < "$fe_config_file"

}

# 读取安装配置
read_be_config() {
    check_file "$be_config_file"

    # 读取所有配置
    while IFS='=' read -r key value || [ -n "$key" ]; do
        # 跳过注释和空行
        [[ $key =~ ^#.*$ ]] || [ -z "$key" ] && continue
        # 去除空格
        key=$(echo "$key" | tr -d ' \t\r')
        [[ $key =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || { log_error "Invalid configuration key"; return 1; }
        value=${value%$'\r'}
        value="${value#"${value%%[![:space:]]*}"}"
        value="${value%"${value##*[![:space:]]}"}"
        be_configs["$key"]=$value
        if [[ ${key} =~ .*_port$ ]];then
            [[ $value =~ ^[0-9]+$ ]] && (( value > 0 && value < 65536 )) || { log_error "Invalid port: $key"; return 1; }
            printf -v "$key" '%s' "$value"
        fi
    done < "$be_config_file"

}

# 使用安装用户已有 SSH 密钥；主机端口来自 hosts.properties。
remote_exec() {
    local host=$1 cmd=$2
    local port=${server_configs[${host}_port]:-22}
    sudo -u "$install_user" ssh -o BatchMode=yes -o ConnectTimeout=10 \
        -o ControlMaster=auto -o ControlPersist=300 -o "ControlPath=/home/$install_user/.ssh/installer-%C" -p "$port" \
        "$install_user@$host" "bash -lc $(printf '%q' "set -euo pipefail; $cmd")"
}

remote_exec_sudo() {
    local host=$1 cmd=$2
    remote_exec "$host" "sudo -n bash -c $(printf '%q' "set -euo pipefail; $cmd")"
}

validate_directory_path() {
    local path=${1%/}
    [[ $path =~ ^/[a-zA-Z0-9_./-]+$ && $path != *'/../'* && $path != */.. && $path != *'/./'* ]] || {
        log_error "Unsafe directory path"; return 1;
    }
    case "$path" in
        ''|/|/etc|/usr|/usr/local|/bin|/sbin|/var|/var/lib|/opt|/home|/root|/data|/data[0-9])
            log_error "Refusing broad directory path: $path"; return 1 ;;
    esac
}

# 在停止服务或修改系统之前拒绝覆盖已有部署和数据。
check_install_targets() {
    local host service key value path
    for service in fe be; do
        local nodes="$backend"
        [[ $service == fe ]] && nodes="${leader},${follower}"
        for host in ${nodes//,/ }; do
            validate_directory_path "$install_path"
            remote_exec "$host" "test ! -e '${install_path%/}/$service/bin/start_$service.sh' && test ! -e /etc/systemd/system/starrocks_$service.service" || {
                log_error "Existing $service installation on $host; use upgrade or a new path"; return 1;
            }
            local dirs=("${install_path%/}/$service")
            local -A configs=()
            if [[ $service == fe ]]; then
                for key in "${!fe_configs[@]}"; do configs[$key]=${fe_configs[$key]}; done
            else
                for key in "${!be_configs[@]}"; do configs[$key]=${be_configs[$key]}; done
            fi
            for key in "${!configs[@]}"; do
                value=${configs[$key]}
                if [[ ${key,,} == *_dir && -n $value ]]; then dirs+=("$value"); fi
                if [[ $key == storage_root_path ]]; then
                    local paths=()
                    IFS=';' read -ra paths <<< "$value"
                    for path in "${paths[@]}"; do dirs+=("${path%%,*}"); done
                fi
            done
            for path in "${dirs[@]}"; do
                validate_directory_path "$path"
                remote_exec "$host" "test \"\$(readlink -m '$path')\" = '${path%/}' && { test ! -e '$path' || { test -d '$path' && directory_entries=\$(find '$path' -mindepth 1 -maxdepth 1 -print -quit) && test -z \"\$directory_entries\"; }; }" || {
                    log_error "Nonempty or inaccessible installation directory on $host: $path"; return 1;
                }
            done
        done
    done
}

# 循环执行多条sudo+命令
loop_remote_exec_sudo () {
    local host=$1
    shift
    local commands=("$@")
    for command in "${commands[@]}"; do
        remote_exec_sudo "$host" "$command" || return 1
    done
}
#循环执行多个命令,不带sudo
loop_remote_exec () {
    local host=$1
    shift
    local commands=("$@")
    for command in "${commands[@]}"; do
        remote_exec "$host" "$command" || return 1
    done
}

# 检查文件是否已存在
check_directory_exists() {
    local host=$1
    local dir=$2
    remote_exec_sudo "$host" "[ -d $dir ]" && return 0 || return 1
}

# 检查文件是否已存在
check_file_exists() {
    local host=$1
    local file=$2
    remote_exec_sudo "$host" "[ -f $file ]" && return 0 || return 1
}

# 创建必要目录
create_directories() {
    local host=$1
    local service=$2
    local dirs=("${install_path%/}/${service}")
    log_info "Checking and creating directories on $host"

    if [ "$service" == "fe" ]; then
        for key in "${!fe_configs[@]}"; do
            value="${fe_configs[$key]}"
            if [[ -n "$value" ]] && [[ ${key,,} =~ .*_dir$ ]]; then
                dirs+=("${value}")
            fi
        done
    else
        for key in "${!be_configs[@]}"; do
            value="${be_configs[$key]}"
            if [[ -n "$value" ]];then
                if [[ $key =~ .*_dir$ ]]; then
                    dirs+=("${value}")
                # 处理storage_root_path
                elif [[ "$key" == "storage_root_path" ]];then
                    IFS=';' read -ra storage_path <<< "$value"
                    for path in "${storage_path[@]}"; do
                        if [[ "$path" == *","* ]]; then
                            path=$(echo "$path" | cut -d',' -f1)
                        fi
                        dirs+=("$path")
                    done
                fi
            fi
        done
    fi
    for dir in "${dirs[@]}"; do
        validate_directory_path "$dir"
        log_info "Creating directory $dir on $host"
        local commands=(
            "mkdir -p $dir"
            "chown -R $install_user:$install_user $dir"
            "chmod -R 755 $dir"
        )

        loop_remote_exec_sudo "$host" "${commands[@]}"

    done
}

# 解压 StarRocks 包
decompress_package() {
    local host=$1
    local service=$2

    log_info "Decompressing StarRocks package on $host, please wait for about 1 minute"
    local child_dir="StarRocks-${starrocks_version}-centos-amd64"
    local commands=(
        "mkdir -p $install_path"
        "tar -xzf $package_filepath -C $install_path --strip-components=1 ${child_dir}/${service}"
        "chown -R $install_user:$install_user $install_path"
    )
    loop_remote_exec_sudo "${host}" "${commands[@]}"
}

#创建服务service文件
create_service() {
    local host=$1
    local service=$2
    local service_name="starrocks_${service}"
    local work_dir="${install_path%/}/${service}"
    local start_script="$work_dir/bin/start_${service}.sh"
    local stop_script="$work_dir/bin/stop_${service}.sh"
    local service_file="/etc/systemd/system/${service_name}.service"

    log_info "Creating systemd service file: $service_file"
    cat <<EOF | remote_exec_sudo $host "tee $service_file >/dev/null"
[Unit]
Description=StarRocks ${service_name^^} Service
After=network.target

[Service]
Environment=JAVA_HOME=$java_home
User=$install_user
Group=$install_user
WorkingDirectory=$work_dir
ExecStart=$start_script
ExecStop=$stop_script
KillMode=control-group
LimitNOFILE=655350
LimitNPROC=655350
Restart=on-failure
RestartSec=10
StartLimitInterval=180
StartLimitBurst=5

[Install]
WantedBy=multi-user.target
EOF

    log_info "$host Reloading systemd daemon..."
    remote_exec_sudo "$host" "systemctl daemon-reload"

    log_info "$host Enabling and starting $service_name service..."
    remote_exec_sudo "$host" "systemctl enable $service_name"
    remote_exec_sudo "$host" "systemctl start $service_name"
    log_info "$host $service_name service setup complete."
}

#分发安装包
distribute_install_file() {
    local host=$1
    local local_package_filepath="$package_filepath"
    log_info "Distribute StarRocks package to $host"
    local digest
    digest=$(sha256sum "$package_filepath" | awk '{print $1}') || return 1
    if remote_exec "$host" "test -f '$package_filepath' && echo '$digest  $package_filepath' | sha256sum -c -"; then
        return 0
    fi
    if ! sudo -u "$install_user" test -r "$local_package_filepath"; then
        local temp_package_filepath
        temp_package_filepath=$(mktemp /tmp/starrocks-package.XXXXXX) || return 1
        sudo cp "$local_package_filepath" "$temp_package_filepath" || return 1
        sudo chown "$install_user:$install_user" "$temp_package_filepath" || return 1
        local_package_filepath=$temp_package_filepath
    fi
    if ! remote_exec "$host" "mkdir -p '${package_path%/}' && test -w '${package_path%/}'"; then
        remote_exec_sudo "$host" "install -d -o '$install_user' -g '$install_user' '${package_path%/}'" || return 1
    fi
    sudo -u "$install_user" scp -o ControlMaster=auto -o ControlPersist=300 -o "ControlPath=/home/$install_user/.ssh/installer-%C" -P "${server_configs[${host}_port]:-22}" "$local_package_filepath" "$install_user@$host:$package_filepath.part" || return 1
    remote_exec "$host" "echo '$digest  $package_filepath.part' | sha256sum -c - && mv '$package_filepath.part' '$package_filepath'" || return 1
    if [[ -n ${temp_package_filepath:-} ]]; then sudo rm -f "$temp_package_filepath" || return 1; fi

}
#将FE和BE加入到集群
add_to_cluster() {
    local host=$1
    local node_type=$2
    log_info "Add $node_type $host to cluster "
    if [ "$host" != "$leader" ] && [ "$node_type" = "fe" ]; then
        MYSQL_PWD="${bootstrap_password-$fe_root_password}" mysql --connect_timeout=5 -h "$leader" -uroot -P"$query_port" -e "alter system add FOLLOWER '$host:$edit_log_port'"
    elif [ "$node_type" = "be" ]; then
        MYSQL_PWD="${bootstrap_password-$fe_root_password}" mysql --connect_timeout=5 -h "$leader" -uroot -P"$query_port" -e "alter system add BACKEND '$host:$heartbeat_service_port'"
    fi
}
#follower第一次启动
follower_first_start() {
    local host=$1
    if [ "$host" != "$leader" ]; then
        log_info "First start follower on $host"
        local cmd="JAVA_HOME=$(printf '%q' "$java_home") bash ${install_path%/}/fe/bin/start_fe.sh --helper $leader:$edit_log_port --daemon"
        remote_exec "$host" "$cmd"
        check_service_status "$host" "fe" || return 1
        remote_exec "$host" "JAVA_HOME=$(printf '%q' "$java_home") bash ${install_path%/}/fe/bin/stop_fe.sh"
    fi

}

# 启动服务
start_service() {
    local host=$1
    local service=$2
    log_info "Starting ${service^^} on $host"
    remote_exec_sudo "$host" "systemctl start starrocks_${service}"
    log_info "$service on $host started"
}

# 停止服务
stop_service() {
    local host=$1
    local service=$2
    local service_name="starrocks_$service"
    log_info "Stopping ${service^^} on $host"

    [[ $service == fe || $service == be ]] || return 1
    if check_file_exists "$host" "/etc/systemd/system/${service_name}.service"; then
        remote_exec_sudo "$host" "test \"\$(systemctl show '$service_name' -p WorkingDirectory)\" = 'WorkingDirectory=${install_path%/}/$service'; systemctl stop '$service_name'; test \"\$(systemctl show '$service_name' -p MainPID)\" = 'MainPID=0'"
    else
        # 仅停止配置路径中的实例，避免进程名匹配和pipefail漏停。
        remote_exec "$host" "bash '${install_path%/}/$service/bin/stop_${service}.sh'"
    fi
}

# 检查节点状态
check_service_status() {
    local host=$1
    local node_type=$2
    local count=${health_check_attempts:-30}
    log_info "Checking $node_type status on $host"

    local statement="SHOW BACKENDS" expected_port=$heartbeat_service_port
    [[ $node_type == fe ]] && { statement="SHOW FRONTENDS"; expected_port=$query_port; }
    local rows
    for ((attempt=0; attempt<count; attempt++)); do
        if remote_exec "$host" "ss -lnt | awk '{print \$4}' | grep -Eq ':${expected_port}$'"; then
            if rows=$(MYSQL_PWD="${bootstrap_password-$fe_root_password}" mysql --connect_timeout=5 -h "$leader" -uroot -P"$query_port" --batch -e "$statement"); then
                if awk -F '\t' -v host="$host" -v version="${expected_version:-$starrocks_version}" '
                    NR==1 {for(i=1;i<=NF;i++) c[$i]=i; next}
                    $c["IP"]==host && $c["Alive"]=="true" && ($c["Version"]==version || index($c["Version"],version "-")==1) {found=1}
                    END {exit !found}' <<< "$rows"; then return 0; fi
            fi
        fi
        sleep "${health_check_interval:-5}"
    done
    log_error "$node_type on $host failed membership, alive or version check"
    return 1
}



# 分发FE配置
configure_fe() {
    local host=$1
    log_info "Configuring FE on $host"
    local commands=()

    # 检查配置文件是否存在
    if ! check_file_exists "$host" "${install_path%/}/fe/conf/fe.conf"; then
        log_error "FE configuration file not found on $host"
        return 1
    fi
    remote_exec_sudo "$host" "chown -R $install_user:$install_user ${install_path%/}/fe && chmod u+rw ${install_path%/}/fe/conf/fe.conf"
    local conf_file="${install_path%/}/fe/conf/fe.conf"
    local key value replacement remote_script
    for key in "${!fe_configs[@]}"; do
        value=${fe_configs[$key]}
        [[ -n $value ]] || continue
        log_info "Configuring fe $key on $host"
        replacement="$key = $value"
        replacement=${replacement//\\/\\\\}
        replacement=${replacement//&/\\&}
        replacement=${replacement//#/\\#}
        remote_script="if grep -q '^$key *= *' '$conf_file'; then "
        remote_script+="sed -i $(printf '%q' "s#^$key *= *.*#$replacement#g") '$conf_file'; "
        remote_script+="else printf '%s\n' $(printf '%q' "$key = $value") >> '$conf_file'; fi"
        commands+=("$remote_script")
    done
    loop_remote_exec "$host" "${commands[@]}"
}

# 分发BE配置
configure_be() {
    local host=$1
    log_info "Configuring BE on $host"
    local commands=()
    # 检查配置文件是否存在
    if ! check_file_exists "$host" "$install_path/be/conf/be.conf"; then
        log_error "BE configuration file not found on $host"
        return 1
    fi
    remote_exec_sudo "$host" "chown -R $install_user:$install_user ${install_path%/}/be && chmod u+rw ${install_path%/}/be/conf/be.conf"

    local conf_file="${install_path%/}/be/conf/be.conf"
    local key value replacement remote_script
    for key in "${!be_configs[@]}"; do
        value=${be_configs[$key]}
        [[ -n $value ]] || continue
        log_info "Configuring be $key on $host"
        replacement="$key = $value"
        replacement=${replacement//\\/\\\\}
        replacement=${replacement//&/\\&}
        replacement=${replacement//#/\\#}
        remote_script="if grep -q '^$key *= *' '$conf_file'; then "
        remote_script+="sed -i $(printf '%q' "s#^$key *= *.*#$replacement#g") '$conf_file'; "
        remote_script+="else printf '%s\n' $(printf '%q' "$key = $value") >> '$conf_file'; fi"
        commands+=("$remote_script")
    done
    loop_remote_exec "$host" "${commands[@]}"
}
# 下载StarRocks安装包
download_package() {
    local version=$1
    package_filename="StarRocks-${version}-centos-amd64.tar.gz"
    package_filepath="${package_path%/}/$package_filename"
    if [[ ! -f $package_filepath ]]; then
        if [[ ${online_install:-true} != true ]]; then
            log_error "Offline package missing: $package_filepath"; return 1
        fi
        mkdir -p "$package_path"
        local partial="$package_filepath.part"
        wget -O "$partial" "${starrocks_download_url%/}/$package_filename" || return 1
        tar -tzf "$partial" >/dev/null || { log_error "Invalid downloaded archive"; return 1; }
        mv "$partial" "$package_filepath"
    fi
    tar -tzf "$package_filepath" >/dev/null || { log_error "Invalid package: $package_filepath"; return 1; }
    log_info "Validated installation package: $package_filepath"
}

# Downgrade payload checks are separate from generic installation archives.
# Tar readability and transport SHA equality alone do not prove a usable payload.
downgrade_validate_package() {
    local service=$1 pinned=${STARROCKS_DOWNGRADE_PACKAGE_SHA256:-} digest
    if [[ -n $pinned ]]; then
        [[ $pinned =~ ^[0-9a-f]{64}$ ]] || return 1
        digest=$(sha256sum "$package_filepath" | awk '{print $1}') || return 1
        [[ $digest == "$pinned" ]] || { log_error "Downgrade package does not match pinned SHA-256"; return 1; }
    fi
    python3 - "$package_filepath" "$downgrade_version" "$service" <<'PYARCHIVE'
import posixpath, sys, tarfile
path, version, service = sys.argv[1:]
root = "StarRocks-%s-centos-amd64" % version
try:
    assert service in ("fe", "be")
    with tarfile.open(path, "r:gz") as archive:
        entries = {}
        for member in archive:
            name = member.name.rstrip("/")
            assert name == posixpath.normpath(name)
            assert name == root or name.startswith(root + "/")
            assert member.isdir() or member.isfile() or member.issym() or member.islnk()
            assert name not in entries
            if member.islnk():
                # Hardlinks may read only files contained in this archive.
                assert not member.linkname.startswith("/")
                dest = posixpath.normpath(member.linkname)
                assert dest.startswith(root + "/")
            entries[name] = member
        for name, member in entries.items():
            parent = posixpath.dirname(name)
            while parent:
                # Never let tar traverse a symlink, regardless of archive order.
                assert parent not in entries or entries[parent].isdir()
                parent = posixpath.dirname(parent)
            if member.islnk():
                assert entries[posixpath.normpath(member.linkname)].isfile()
        # The 3.4.10 archive contains an absolute leaf libjemalloc.so symlink.
        # Leaf symlinks are safe to extract; no member may be written beneath one.
        for payload in ("fe", "be"):
            base = root + "/" + payload + "/"
            for part in (["bin", "lib", "spark-dpp"] if payload == "fe" else ["bin", "lib"]):
                assert entries[base + part].isdir()
                assert any(n.startswith(base + part + "/") and m.isfile() and m.size > 0
                           for n, m in entries.items())
            for action in ("start", "stop"):
                member = entries[base + "bin/%s_%s.sh" % (action, payload)]
                assert member.isfile() and member.size > 0 and member.mode & 0o111
            program = entries[base + ("lib/starrocks-fe.jar" if payload == "fe" else "lib/starrocks_be")]
            assert program.isfile() and program.size > 0
            if payload == "be":
                assert program.mode & 0o111
except Exception:
    sys.stderr.write("Invalid or incomplete downgrade payload\n")
    sys.exit(1)
PYARCHIVE
}

# Per-node ledger: private atomic capture, immutable target payload and complete
# pre-stop program backups. No conf/meta/storage files enter this ledger.
# phase prepared -> switching -> installed -> started -> complete. Switching is
# recorded BEFORE stop; an interruption always leaves a repeatable target install.
downgrade_node_remote() {
    local host=$1 service=$2 action=$3 tag=${4:-} digest=${5:-} command identity pinned=${STARROCKS_DOWNGRADE_PACKAGE_SHA256:-}
    [[ $service == fe || $service == be ]] || return 1
    [[ -z $pinned || $pinned =~ ^[0-9a-f]{64}$ ]] || return 1
    identity="$host|$downgrade_version|${install_path%/}|$service"
    printf -v command 'base=%q; identity=%q; target=%q; package=%q; tag=%q; digest=%q; service=%q; pinned=%q; ' \
        "${install_path%/}/$service" "$identity" "$downgrade_version" "${package_filepath:-}" "$tag" "$digest" "$service" "$pinned"
    command+='umask 077; state="$base/.downgrade-node";
    test -d "$base" && test ! -L "$base";
    parts="bin lib"; test "$service" != fe || parts="$parts spark-dpp";
    phase=absent;
    if test -e "$state" || test -L "$state"; then
        test -d "$state" && test ! -L "$state";
        test "$(stat -c %u "$state")" = "$(id -u)"; test "$(stat -c %a "$state")" = 700;
        for f in identity tag digest phase manifest activation; do
            test -f "$state/$f" && test ! -L "$state/$f";
            test "$(stat -c %u "$state/$f")" = "$(id -u)"; test "$(stat -c %a "$state/$f")" = 600;
        done;
        phase=$(cat "$state/phase");
        case "$phase" in prepared|switching|installed|started|complete) ;; *) exit 1;; esac;
        if test "$phase" != complete; then
            test "$(cat "$state/identity")" = "$identity";
            test -z "$pinned" || test "$(cat "$state/digest")" = "$pinned";
        fi;
    fi;
    set_phase() { printf "%s\n" "$1" > "$state/phase.next"; mv -T "$state/phase.next" "$state/phase"; };
    verify_payload() {
        test "$(cat "$state/identity")" = "$identity";
        test -d "$state/payload" && test ! -L "$state/payload";
        (cd "$state/payload" && sha256sum -c "$state/manifest");
        for part in $parts; do test -d "$state/payload/$part" && test ! -L "$state/payload/$part"; done;
    }; '
    case "$action" in
        status)
            command+='if test "$phase" = absent || test "$phase" = complete; then echo "$phase"; else verify_payload >/dev/null; echo pending; fi' ;;
        stage)
            [[ $tag =~ ^[0-9]+-[0-9]+$ && $digest =~ ^[0-9a-f]{64}$ ]] || return 1
            command+='if test "$phase" != absent && test "$phase" != complete; then
                test "$(cat "$state/digest")" = "$digest"; verify_payload; exit 0;
            fi;
            if test "$phase" = complete; then mv -T "$state" "$state.completed.$(date +%s).$$"; fi;
            for part in $parts; do
                test -d "$base/$part" && test ! -L "$base/$part";
                test ! -e "$base/${part}_$tag" && test ! -L "$base/${part}_$tag";
            done;
            staging=$(mktemp -d "$base/.downgrade-node.capture.XXXXXX");
            mkdir "$staging/extract";
            echo "$digest  $package" | sha256sum -c -;
            tar -xzf "$package" -C "$staging/extract" "StarRocks-$target-centos-amd64/$service";
            mv "$staging/extract/StarRocks-$target-centos-amd64/$service" "$staging/payload";
            for part in $parts; do
                test -d "$staging/payload/$part" && test ! -L "$staging/payload/$part";
                cp -RP "$base/$part" "$base/${part}_$tag";
            done;
            test -s "$staging/payload/bin/start_$service.sh"; test -s "$staging/payload/bin/stop_$service.sh";
            printf "%s\n" "$identity" > "$staging/identity";
            printf "%s\n" "$tag" > "$staging/tag";
            printf "%s\n" "$digest" > "$staging/digest";
            printf "prepared\n" > "$staging/phase";
            : > "$staging/activation";
            (cd "$staging/payload" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum) > "$staging/manifest";
            chmod 600 "$staging/identity" "$staging/tag" "$staging/digest" "$staging/phase" "$staging/manifest" "$staging/activation";
            mv -T "$staging" "$state"; verify_payload' ;;
        switching)
            command+='verify_payload;
            replacement=$(mktemp -d "$state/replacement.XXXXXX");
            cp -RP "$state/payload/." "$replacement/";
            (cd "$replacement" && sha256sum -c "$state/manifest");
            printf "%s\n" "$replacement" > "$state/activation.next";
            mv -T "$state/activation.next" "$state/activation";
            set_phase switching' ;;
        install)
            command+='test "$phase" = switching; verify_payload;
            replacement=$(cat "$state/activation");
            [[ $replacement == "$state"/replacement.* ]];
            test -d "$replacement" && test ! -L "$replacement";
            (cd "$replacement" && sha256sum -c "$state/manifest");
            for part in $parts; do
                if test -e "$base/$part" || test -L "$base/$part"; then mv "$base/$part" "$replacement/displaced-$part"; fi;
                mv "$replacement/$part" "$base/$part";
            done;
            set_phase installed' ;;
        started) command+='test "$phase" = installed; set_phase started' ;;
        complete) command+='test "$phase" = started; set_phase complete' ;;
        *) return 1 ;;
    esac
    remote_exec "$host" "$command"
}

downgrade_refresh_fe() {
    get_fe_ip || return 1
    leader=$leader_ip
    if [[ -n ${STARROCKS_DOWNGRADE_FE_SET:-} ]]; then
        [[ $(printf '%s\n' "${fe_ip[@]}" | LC_ALL=C sort | tr '\n' ',') == "$STARROCKS_DOWNGRADE_FE_SET" ]] || return 1
    fi
}

downgrade_node_run() {
    local host=$1 service=$2 expected_version=$downgrade_version
    downgrade_node_remote "$host" "$service" switching || return 1
    # Refresh at the last practical point before stopping. A newly elected leader
    # is deferred while any nonleader still needs this target.
    if [[ $service == fe ]]; then
        downgrade_refresh_fe || return 1
        if [[ $host == "$leader_ip" ]]; then
            local other version state
            for other in "${fe_ip[@]}"; do
                [[ $other != "$host" ]] || continue
                state=$(downgrade_node_remote "$other" fe status) || return 1
                version=$(get_current_version "$other" fe) || return 1
                [[ ${version%%-*} == "$downgrade_version" && $state != pending ]] || return 75
                check_service_status "$other" fe || return 1
            done
        fi
    fi
    stop_service "$host" "$service" || return 1
    downgrade_node_remote "$host" "$service" install || return 1
    start_service "$host" "$service" || return 1
    downgrade_node_remote "$host" "$service" started || return 1
    check_service_status "$host" "$service" || return 1
    downgrade_node_remote "$host" "$service" complete || return 1
}

downgrade_node_membership() {
    local host=$1 service=$2 alive=$3 rows statement='SHOW FRONTENDS'
    [[ $service == fe || $service == be ]] || return 1
    [[ $service != be ]] || statement='SHOW BACKENDS'
    rows=$(mysql_command_exec "$statement") || return 1
    awk -F '\t' -v host="$host" -v alive="$alive" 'NR==1 {for(i=1;i<=NF;i++) c[$i]=i; next}
        c["IP"] && c["Alive"] && $c["IP"]==host {n++; matched=($c["Alive"]==alive)}
        END {exit !(n==1 && matched)}' <<< "$rows"
}

# Membership must explicitly say dead. A failed API on an Alive/unknown FE never
# authorizes recovery. The on-disk freeze must equal the captured expected bytes.
downgrade_node_offline_recoverable() {
    local host=$1
    [[ $(downgrade_node_remote "$host" fe status) == pending ]] || return 1
    downgrade_scheduling_remote "$host" frozen || return 1
    downgrade_node_membership "$host" fe false
}

# Only the full coordinator invokes this, AFTER full persistent/runtime freeze.
# Recover FE records before CREATE IMAGE; otherwise dead followers prevent image
# synchronization. BE records are recovered later by the normal BE entry.
downgrade_recover_pending_fe() {
    local host state progress pending rc
    while :; do
        downgrade_refresh_fe || return 1
        local -a hosts=("${fe_ip[@]}")
        progress=0; pending=0
        for host in "${hosts[@]}"; do
            state=$(downgrade_node_remote "$host" fe status) || return 1
            [[ $state == pending ]] || continue
            pending=1; rc=0
            downgrade_node_run "$host" fe || rc=$?
            if (( rc == 75 )); then continue; fi
            (( rc == 0 )) || return "$rc"
            progress=1
        done
        (( pending != 0 )) || return 0
        # A pending old leader can be deferred until ordinary FE work is done.
        (( progress != 0 )) || return 0
    done
}

# 执行mysql命令
mysql_command_exec(){
    local command=$1
    if [ -n "$fe_root_password" ];then
        MYSQL_PWD="$fe_root_password" mysql --connect_timeout=5 -uroot -h$leader -P$query_port -e "$command"
    else
        mysql --connect_timeout=5 -uroot -h$leader -P$query_port -e "$command"
    fi
}

# 执行mysql命令 静默执行
mysql_command_exec_silent(){
    local command=$1
    if [ -n "$fe_root_password" ];then
        MYSQL_PWD="$fe_root_password" mysql --connect_timeout=5 -uroot -h$leader -P$query_port -sse "$command"
    else
        mysql --connect_timeout=5 -uroot -h$leader -P$query_port -sse "$command"
    fi
}

# 获取服务当前版本
get_current_version() {
    local host=$1
    local service=$2
    local command="SHOW BACKENDS" rows
    [[ $service == fe ]] && command="SHOW FRONTENDS"
    rows=$(MYSQL_PWD="$fe_root_password" mysql --connect_timeout=5 -uroot -h "$leader" -P"$query_port" --batch -e "$command") || return 1
    awk -F '\t' -v host="$host" 'NR==1 {for(i=1;i<=NF;i++) c[$i]=i; next}
        c["IP"] && c["Version"] && $c["IP"]==host {matches++; version=$c["Version"]}
        END {
            if(matches!=1 || version !~ /^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9_][A-Za-z0-9_.-]*)?$/) exit 1
            print version
        }' <<< "$rows" || {
        log_error "Missing, duplicate or invalid $service version for $host" >&2
        return 1
    }
}

# 检查扩容的IP已经在集群中
check_ip_in_cluster() {
    local host=$1
    local service=$2
    local command=""
    if [ "$service" = "fe" ];then
        command="show frontends;"
    elif [ "$service" = "be" ];then
        command="show backends;"
    fi
    local result=$(mysql_command_exec_silent "$command")
    if [ -n "$result" ] && echo "$result" | grep -q "$host"; then
        log_error "节点 $host 已经在集群中"
        return 1
    fi
}


# 从列名识别当前 Leader，避免依赖不同版本的列位置。
get_fe_ip(){
    local rows host master seed found=0 followers=${follower:-}
    for seed in "$leader" ${followers//,/ }; do
        if rows=$(MYSQL_PWD="$fe_root_password" mysql --connect_timeout=5 -uroot -h "$seed" -P"$query_port" --batch -e 'SHOW FRONTENDS'); then found=1; break; fi
    done
    (( found == 1 )) || return 1
    fe_ip=()
    leader_ip=""
    while IFS=$'\t' read -r host master; do
        [[ -n $host ]] || continue
        if [[ $master == true ]]; then leader_ip=$host; else fe_ip+=("$host"); fi
    done < <(awk -F '\t' 'NR==1 {for(i=1;i<=NF;i++) c[$i]=i; next}
        {print $c["IP"] "\t" ((c["IsMaster"] && $c["IsMaster"]=="true") || $c["Role"]=="LEADER" ? "true" : "false")}' <<< "$rows")
    [[ -n $leader_ip ]] || { log_error "Could not discover FE leader"; return 1; }
    fe_ip+=("$leader_ip")
}

# ADMIN SHOW CONFIG 在不同版本可能多出 AliasNames 列，按表头读取。
get_fe_config_value() {
    local key=$1 rows
    [[ $key =~ ^[a-z_][a-z0-9_]*$ ]] || return 1
    rows=$(MYSQL_PWD="$fe_root_password" mysql --connect_timeout=5 -uroot -h "$leader" -P"$query_port" --batch -e "ADMIN SHOW FRONTEND CONFIG LIKE '$key'") || return 1
    awk -F '\t' -v key="$key" '
        NR==1 {for(i=1;i<=NF;i++) c[$i]=i; next}
        c["Key"] && c["Value"] && c["IsMutable"] && $c["Key"]==key {
            matches++; value=$c["Value"]; mutable=tolower($c["IsMutable"])
        }
        END {if(matches!=1 || mutable!="true") exit 1; print value}' <<< "$rows"
}

# BE 滚动操作暂时关闭调度，保存原值供退出清理和手工恢复。
pause_be_scheduling() {
    local key value
    scheduling_snapshot=$(mktemp "${package_path%/}/be-scheduling.XXXXXX.tsv") || return 1
    chmod 600 "$scheduling_snapshot"
    for key in tablet_sched_max_scheduling_tablets tablet_sched_max_balancing_tablets tablet_sched_disable_balance tablet_sched_disable_colocate_balance; do
        value=$(get_fe_config_value "$key") || { log_error "Missing or immutable FE config: $key"; return 1; }
        [[ $value =~ ^([0-9]+|true|false)$ ]] || { log_error "Missing or immutable FE config: $key"; return 1; }
        printf '%s\t%s\n' "$key" "$value" >> "$scheduling_snapshot"
    done
    log_info "FE scheduling configuration snapshot: $scheduling_snapshot"
    trap 'finish_be_scheduling $?' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    mysql_command_exec 'ADMIN SET FRONTEND CONFIG ("tablet_sched_max_scheduling_tablets"="0");
ADMIN SET FRONTEND CONFIG ("tablet_sched_max_balancing_tablets"="0");
ADMIN SET FRONTEND CONFIG ("tablet_sched_disable_balance"="true");
ADMIN SET FRONTEND CONFIG ("tablet_sched_disable_colocate_balance"="true");' || return 1
}

restore_be_scheduling() {
    local key value current failed=0
    while IFS=$'\t' read -r key value; do
        mysql_command_exec "ADMIN SET FRONTEND CONFIG (\"$key\"=\"$value\")" || failed=1
        if current=$(get_fe_config_value "$key"); then
            [[ $current == "$value" ]] || failed=1
        else failed=1; fi
    done < "$scheduling_snapshot"
    if (( failed )); then
        log_error "FE config restoration failed; original values: $scheduling_snapshot"
        return 1
    fi
    log_info "Restored and verified original FE scheduling configuration"
}

finish_be_scheduling() {
    local status=$1
    trap - EXIT INT TERM
    restore_be_scheduling || status=1
    exit "$status"
}

# Full-cluster downgrade only. State is instance-local, independent of config profile.
# Never restore on EXIT: mixed versions must remain frozen until explicit resume.
downgrade_scheduling_keys=(tablet_sched_max_scheduling_tablets tablet_sched_max_balancing_tablets tablet_sched_disable_balance tablet_sched_disable_colocate_balance)

# SQL ADMIN SET forwards to Leader and broadcasts in 3.5.21 ConfigBase.setConfig.
# _set_config directly updates the receiving FE in 3.5.21/3.4.10/3.3.22.
# https://github.com/StarRocks/starrocks/blob/3.5.21/fe/fe-core/src/main/java/com/starrocks/http/rest/SetConfigAction.java
downgrade_scheduling_set_local() {
    local host=$1 key=$2 value=$3 leader=$1 current
    [[ $host =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    case "$key" in
        tablet_sched_max_scheduling_tablets|tablet_sched_max_balancing_tablets) [[ $value =~ ^[0-9]+$ ]] || return 1 ;;
        tablet_sched_disable_balance|tablet_sched_disable_colocate_balance) [[ $value == true || $value == false ]] || return 1 ;;
        *) return 1 ;;
    esac
    [[ ${http_port:-} =~ ^[0-9]+$ && ${#http_port} -le 5 ]] && (( 10#$http_port > 0 && 10#$http_port < 65536 )) || return 1
    # Password is scoped to the child environment, never argv/URL/files/logs.
    # Python 3.6+ stdlib; no proxy and no redirect to any FE.
    STARROCKS_DOWNGRADE_FE_PASSWORD="$fe_root_password" python3 -c '
import base64, json, os, sys, urllib.parse, urllib.request
class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None
host, port, key, value = sys.argv[1:]
password = os.environ.pop("STARROCKS_DOWNGRADE_FE_PASSWORD").encode("utf-8")
auth = base64.b64encode(b"root:" + password).decode("ascii")
url = "http://%s:%s/api/_set_config?%s" % (host, port, urllib.parse.urlencode({key: value}))
request = urllib.request.Request(url, headers={"Authorization": "Basic " + auth})
try:
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    with opener.open(request, timeout=10) as response:
        if response.status != 200:
            raise ValueError()
        data = json.loads(response.read(65537))
        if not isinstance(data, dict) or data.get("set") != {key: value} or data.get("err") != {}:
            raise ValueError()
except Exception:
    # Never echo server bodies, exceptions or credentials.
    sys.stderr.write("FE local configuration API failed\n")
    sys.exit(1)
' "$host" "$http_port" "$key" "$value" || return 1
    # ADMIN SHOW inherits ShowStmt.NO_FORWARD and reads local ConfigBase.getConfigInfo.
    current=$(get_fe_config_value "$key") || return 1
    [[ $current == "$value" ]]
}

# No conf contents leave the host. Reject symlinks, foreign owners and unsafe modes.
downgrade_scheduling_remote() {
    local host=$1 action=$2 values=${3:-} conf state identity command
    conf="${install_path%/}/fe/conf"
    state="$conf/.downgrade-scheduling"
    identity="$host|$downgrade_version|${install_path%/}|$install_user|$query_port|$http_port|$downgrade_cluster_identity"
    printf -v command 'conf=%q; state=%q; identity=%q; values=%q; ' "$conf" "$state" "$identity" "$values"
    command+='umask 077; test "$(cd "$conf" && pwd -P)" = "$conf"; test -f "$conf/fe.conf"; test ! -L "$conf/fe.conf"; test "$(stat -c %u "$conf/fe.conf")" = "$(id -u)";
if test -e "$state" || test -L "$state"; then
    test -d "$state"; test ! -L "$state";
    test "$(stat -c %u "$state")" = "$(id -u)"; test "$(stat -c %a "$state")" = 700;
    for f in identity original.conf expected.conf runtime mode; do
        test -f "$state/$f"; test ! -L "$state/$f";
        test "$(stat -c %u "$state/$f")" = "$(id -u)"; test "$(stat -c %a "$state/$f")" = 600;
    done
    if test -e "$state/complete" || test -L "$state/complete"; then
        test -f "$state/complete"; test ! -L "$state/complete";
        test "$(stat -c %u "$state/complete")" = "$(id -u)"; test "$(stat -c %a "$state/complete")" = 600;
    fi
fi; '
    case "$action" in
        verify|frozen|freeze|restore)
            command+='test "$(cat "$state/identity")" = "$identity";
            guard_conf() {
                test -f "$conf/fe.conf" && test ! -L "$conf/fe.conf" || return 1;
                if ! cmp -s "$conf/fe.conf" "$state/original.conf" && ! cmp -s "$conf/fe.conf" "$state/expected.conf"; then
                    echo "FE configuration changed outside this downgrade; refusing overwrite" >&2; return 1;
                fi;
            }; guard_conf; ' ;;
    esac
    case "$action" in
        verify) command+=':' ;;
        frozen) command+='cmp -s "$conf/fe.conf" "$state/expected.conf"' ;;
        inspect)
            command+='if test -d "$state"; then
                if test -f "$state/complete"; then echo complete;
                else test "$(cat "$state/identity")" = "$identity"; echo active; fi
            else echo absent; fi' ;;
        capture)
            command+='if test -f "$state/complete"; then
                mv "$state" "$state.completed.$(date +%s).$$";
            fi
            if ! test -d "$state"; then
                staging=$(mktemp -d "$conf/.downgrade-scheduling.capture.XXXXXX");
                printf "%s\n" "$identity" > "$staging/identity";
                cp -p "$conf/fe.conf" "$staging/original.conf"; chmod 600 "$staging/original.conf";
                cp -p "$staging/original.conf" "$staging/expected.conf";
                sed -E "/^[[:space:]]*(tablet_sched_max_scheduling_tablets|tablet_sched_max_balancing_tablets|tablet_sched_disable_balance|tablet_sched_disable_colocate_balance)[[:space:]]*=/d" "$staging/original.conf" > "$staging/expected.conf";
                printf "\ntablet_sched_max_scheduling_tablets = 0\ntablet_sched_max_balancing_tablets = 0\ntablet_sched_disable_balance = true\ntablet_sched_disable_colocate_balance = true\n" >> "$staging/expected.conf";
                stat -c %a "$conf/fe.conf" > "$staging/mode";
                printf "%s" "$values" > "$staging/runtime";
                mv -T "$staging" "$state";
            fi
            test "$(cat "$state/identity")" = "$identity"; cat "$state/runtime"' ;;
        freeze)
            command+='test "$(cat "$state/identity")" = "$identity";
            rm -f "$state/complete";
            temporary=$(mktemp "$state/conf.XXXXXX");
            cp -p "$state/expected.conf" "$temporary";
            mode=$(cat "$state/mode"); [[ $mode =~ ^[0-7]{3,4}$ ]];
            chmod "$mode" "$temporary"; guard_conf; mv -T "$temporary" "$conf/fe.conf"' ;;
        restore)
            command+='test "$(cat "$state/identity")" = "$identity";
            mode=$(cat "$state/mode"); [[ $mode =~ ^[0-7]{3,4}$ ]];
            temporary=$(mktemp "$state/conf.XXXXXX");
            cp -p "$state/original.conf" "$temporary"; chmod "$mode" "$temporary";
            guard_conf; mv -T "$temporary" "$conf/fe.conf";
            cmp -s "$state/original.conf" "$conf/fe.conf"' ;;
        complete)
            command+='test "$(cat "$state/identity")" = "$identity"; : > "$state/complete"' ;;
        *) return 1 ;;
    esac
    remote_exec "$host" "$command"
}

# Require the configured BE set to cover the live cluster before freezing/restoring.
downgrade_scheduling_check_backends() {
    local rows actual configured
    rows=$(mysql_command_exec 'SHOW BACKENDS') || return 1
    actual=$(awk -F '\t' 'NR==1 {for(i=1;i<=NF;i++) c[$i]=i; next}
        c["IP"] {print $c["IP"]}' <<< "$rows" | LC_ALL=C sort) || return 1
    configured=$(printf '%s\n' ${backend//,/ } | LC_ALL=C sort)
    [[ -n $actual && $actual == "$configured" ]]
}

downgrade_scheduling_identity() {
    local host
    {
        for host in "${fe_ip[@]}"; do printf 'fe:%s:%s\n' "$host" "${server_configs[${host}_port]:-}"; done
        for host in ${backend//,/ }; do
            [[ $host =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ && -n ${server_configs[${host}_port]:-} ]] || return 1
            printf 'be:%s:%s\n' "$host" "${server_configs[${host}_port]}"
        done
    } | LC_ALL=C sort -u | tr '\n' ','
}

downgrade_scheduling_prepare() {
    local host key value values status service current_version node_status expected_version=$downgrade_version
    downgrade_scheduling_original=()
    command -v python3 >/dev/null || return 1
    [[ ${http_port:-} =~ ^[0-9]+$ && ${#http_port} -le 5 ]] && (( 10#$http_port > 0 && 10#$http_port < 65536 )) || return 1
    # Discovery includes observers. Bind backups to the full sorted topology.
    get_fe_ip || return 1
    leader=$leader_ip
    downgrade_scheduling_check_backends || return 1
    downgrade_fe_hosts=("${fe_ip[@]}")
    for host in "${downgrade_fe_hosts[@]}"; do
        [[ $host =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ && -n ${server_configs[${host}_port]:-} ]] || return 1
    done
    [[ ${#downgrade_fe_hosts[@]} -gt 0 && -n $backend ]] || return 1
    downgrade_cluster_identity=$(downgrade_scheduling_identity) || return 1
    # Reject every incompatible node before capturing state or freezing anything.
    for service in fe be; do
        local -a version_hosts=()
        if [[ $service == fe ]]; then version_hosts=("${downgrade_fe_hosts[@]}");
        else IFS=',' read -ra version_hosts <<< "$backend"; fi
        for host in "${version_hosts[@]}"; do
            node_status=$(downgrade_node_remote "$host" "$service" status) || return 1
            # A sealed same-target record already passed source compatibility
            # before stop. Heartbeat Version may be empty after a leader change.
            [[ $node_status != pending ]] || continue
            current_version=$(get_current_version "$host" "$service") || return 1
            current_version=${current_version%%-*}
            downgrade_node_membership "$host" "$service" true || return 1
            if [[ $current_version == "$downgrade_version" ]]; then
                check_service_status "$host" "$service" || return 1
            else
                check_downgrade_version "$current_version" "$downgrade_version" || return 1
            fi
        done
    done
    # Inspect every host first: a different unfinished target must not be overwritten.
    for host in "${downgrade_fe_hosts[@]}"; do
        downgrade_scheduling_remote "$host" inspect >/dev/null || return 1
    done
    # Capture all original runtime values before any persistent edit or ADMIN SET.
    for host in "${downgrade_fe_hosts[@]}"; do
        status=$(downgrade_scheduling_remote "$host" inspect) || return 1
        values=''
        if [[ $status != active ]]; then
            for key in "${downgrade_scheduling_keys[@]}"; do
                value=$(leader=$host get_fe_config_value "$key") || return 1
                case "$key" in
                    *_tablets) [[ $value =~ ^[0-9]+$ ]] || return 1 ;;
                    *) [[ $value == true || $value == false ]] || return 1 ;;
                esac
                values+="$key"$'\t'"$value"$'\n'
            done
        fi
        values=$(downgrade_scheduling_remote "$host" capture "$values") || return 1
        local index=0 saved_key
        while IFS=$'\t' read -r saved_key value; do
            key=${downgrade_scheduling_keys[$index]:-}
            [[ -n $key && $saved_key == "$key" ]] || return 1
            case "$key" in
                *_tablets) [[ $value =~ ^[0-9]+$ ]] || return 1 ;;
                *) [[ $value == true || $value == false ]] || return 1 ;;
            esac
            downgrade_scheduling_original["$host:$key"]=$value
            index=$((index+1))
        done <<< "$values"
        [[ $index == 4 ]] || return 1
    done
}

downgrade_scheduling_freeze() {
    local host key value failed=0
    # Persist on every FE before setting runtime, so restarts/elections stay frozen.
    for host in "${downgrade_fe_hosts[@]}"; do
        downgrade_scheduling_remote "$host" freeze || failed=1
    done
    for host in "${downgrade_fe_hosts[@]}"; do
        for key in "${downgrade_scheduling_keys[@]}"; do
            value=true; [[ $key != *_tablets ]] || value=0
            if ! downgrade_scheduling_set_local "$host" "$key" "$value"; then
                # A dead FE is permitted only with a same-target sealed payload and
                # a verified persistent freeze. Unknown/Alive/API-only failures block.
                if ! downgrade_node_offline_recoverable "$host"; then failed=1; fi
            fi
        done
    done
    (( failed == 0 ))
}

downgrade_scheduling_health() {
    local host expected_version=$downgrade_version
    get_fe_ip || return 1
    leader=$leader_ip
    downgrade_scheduling_check_backends || return 1
    [[ $(downgrade_scheduling_identity) == "$downgrade_cluster_identity" ]] || return 1
    for host in "${downgrade_fe_hosts[@]}"; do check_service_status "$host" fe || return 1; done
    for host in ${backend//,/ }; do check_service_status "$host" be || return 1; done
}

downgrade_scheduling_failed() {
    local status=$1
    if (( status != 0 )); then
        if ! downgrade_scheduling_freeze; then
            log_error "Could not verify freeze on every FE; private state retained for recovery"
        fi
        log_error "Downgrade failed/interrupted; rerun all/resume with the same target/topology"
    fi
    return "$status"
}

downgrade_scheduling_restore() {
    local host key failed=0
    downgrade_scheduling_health || return 1
    # Check the whole batch before enabling runtime scheduling on any host.
    for host in "${downgrade_fe_hosts[@]}"; do
        downgrade_scheduling_remote "$host" verify || return 1
    done
    for host in "${downgrade_fe_hosts[@]}"; do
        downgrade_scheduling_remote "$host" restore || { failed=1; continue; }
        for key in "${downgrade_scheduling_keys[@]}"; do
            downgrade_scheduling_set_local "$host" "$key" "${downgrade_scheduling_original[$host:$key]}" || failed=1
        done
    done
    if (( failed == 0 )); then
        for host in "${downgrade_fe_hosts[@]}"; do
            downgrade_scheduling_remote "$host" complete || failed=1
        done
    fi
    if (( failed )); then
        downgrade_scheduling_freeze || log_error "Could not verify freeze on every FE; state retained"
        return 1
    fi
}

# 创建新的元数据快照文件并等待元数据快照文件同步至其他 FE 节点
create_image_file(){
    log_info "Creating image file on $leader_ip"
    local command=""
    local key="sys_log_dir"
    local start_time=$(date +"%Y-%m-%d %H:%M:%S")
    mysql_command_exec "ALTER SYSTEM CREATE IMAGE"
    local count=36
    local index=0
    while (( index < count )); do
        log_info "Waiting for image file creation on $leader_ip"
        # 检查leader节点的fe.log
        if [ "${fe_configs[$key]+isset}" ];then
            sys_log_dir="${fe_configs[$key]}"
            fe_log_path="${sys_log_dir%/}/fe.log"
        else
            fe_log_path="${install_path%/}/fe/log/fe.log"
        fi
        command="awk -v start='$start_time' -v nodes='${#fe_ip[@]}' '
            # 3.4+ 可在 Follower 创建快照。Controller 下载、全格式推送完成
            # 后才清理旧 journal；匹配本次新 image，不能把 worker 数当 push 数。
            \$1\" \"\$2 >= start && /global_state_checkpoint_controller/ && /checkpoint imageJournalId [0-9]+, logJournalId [0-9]+/ {
                controller_seen=1
                previous=\$0; sub(/^.*imageJournalId /, \"\", previous); sub(/[^0-9].*/, \"\", previous)
                target=\$0; sub(/^.*logJournalId /, \"\", target); sub(/[^0-9].*/, \"\", target)
                if(target+0>previous+0) {controller_image=target; controller_done=0}
            }
            \$1\" \"\$2 >= start && /global_state_checkpoint_controller/ && /with prefix \\[\\] are deleted\\. image version/ {
                completed=\$0; sub(/^.*image version /, \"\", completed); sub(/[^0-9].*/, \"\", completed)
                if(controller_image!=\"\" && completed==controller_image) controller_done=1
            }
            \$1\" \"\$2 >= start && /checkpoint finished save image/ {
                image=\$0; sub(/^.*save image\\./, \"\", image); sub(/[^0-9].*/, \"\", image); synchronized=0
            }
            \$1\" \"\$2 >= start && /push image.*from subdir \\[\\] to other nodes/ {
                pushed=\$0; sub(/^.*push image\\./, \"\", pushed); sub(/[^0-9].*/, \"\", pushed)
                for(i=1;i<=NF;i++) {if(\$i==\"totally\") total=\$(i+1); if(\$i==\"succeeded\") success=\$(i+1)}
                if(image!=\"\" && pushed==image && total>=success) synchronized+=success
            }
            END {exit !(controller_seen ? controller_done : (image!=\"\" && (nodes<=1 || synchronized>=nodes-1)))}' '$fe_log_path'"
        if remote_exec "$leader_ip" "$command"; then
            log_info "Create image successfully"
            return 0
        else
            sleep 5
            index=$((index+1))
        fi
    done
    log_error "Timed out waiting for FE metadata snapshot"
    return 1
}
# 检查升级版本
check_upgrade_version() {
    local current_version=$1
    local target_version=$2
    # 如果不是升级，直接返回错误
    if [[ "$current_version" == "$upgrade_version" ]];then
        log_info "Skip upgrade $host ${service^^}, current version $current_version is equal to upgrade version $upgrade_version"
        return 1
    fi
    if echo -e "$current_version\n$target_version" | sort -V | head -n1 | grep -q "^${upgrade_version}$"; then
        log_info "Skip upgrade $host ${service^^}, current version $current_version is greater than upgrade version $upgrade_version"
        return 1
    fi

    # 提取版本号的各个部分
    local curr_major=$(echo "$current_version" | cut -d. -f1)
    local curr_minor=$(echo "$current_version" | cut -d. -f2)
    local curr_patch=$(echo "$current_version" | cut -d. -f3)
    local target_major=$(echo "$target_version" | cut -d. -f1)
    local target_minor=$(echo "$target_version" | cut -d. -f2)
    local target_patch=$(echo "$target_version" | cut -d. -f3)

    # 重大版本升级规则检查
    # v1.19 必须升级到 v2.0
    if [ "$curr_major" = "1" ] && [ "$curr_minor" = "19" ] && \
       ([ "$target_major" != "2" ] || [ "$target_minor" != "0" ]); then
        log_error "Version 1.19 must be upgraded to version 2.0"
        return 1
    fi

    # v2.5 必须升级到 v3.0
    if [ "$curr_major" = "2" ] && [ "$curr_minor" = "5" ] && \
       ([ "$target_major" != "3" ] || [ "$target_minor" != "0" ]); then
        log_error "Version 2.5 must be upgraded to version 3.0"
        return 1
    fi

    # 检查是否是跨大版本升级（major或minor版本不同）
    if [ "$curr_major" != "$target_major" ] || [ "$curr_minor" != "$target_minor" ]; then
        # 如果是从 2.0 以上版本升级，允许跨版本但给出警告
        if [ "$curr_major" -ge "2" ]; then
            local version_diff=$((target_major * 100 + target_minor - (curr_major * 100 + curr_minor)))
            if [ "$version_diff" -gt "1" ]; then
                log_info "WARNING: Upgrading across multiple major/minor versions from $current_version to $target_version"
                log_info "Recommended upgrade path: upgrade through intermediate versions"
            fi
        else
            # 2.0 之前的版本不允许跨版本升级
            log_error "Cannot upgrade across major versions before v2.0"
            return 1
        fi
    fi

    log_info "Upgrade version from $current_version to $target_version is valid"
    return 0
}
# 检查降级版本
check_downgrade_version() {
    local current_version=$1
    local target_version=$2
    [[ $current_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && $target_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
        log_error "Invalid downgrade version: $current_version -> $target_version"
        return 1
    }
    # 如果不是降级，直接返回错误
    if [[ "$current_version" == "$target_version" ]];then
        log_info "Skip downgrade $host ${service^^}, current version $current_version is equal to downgrade version $target_version"
        return 1
    fi
    if echo -e "$current_version\n$target_version" | sort -V | head -n1 | grep -q "^$current_version$"; then
        log_info "Skip downgrade $host ${service^^}, current version $current_version is smaller than downgrade version $target_version"
        return 1
    fi

    # 提取版本号的各个部分
    local curr_major=$(echo "$current_version" | cut -d. -f1)
    local curr_minor=$(echo "$current_version" | cut -d. -f2)
    local curr_patch=$(echo "$current_version" | cut -d. -f3)
    local target_major=$(echo "$target_version" | cut -d. -f1)
    local target_minor=$(echo "$target_version" | cut -d. -f2)
    local target_patch=$(echo "$target_version" | cut -d. -f3)

    # 官方降级兼容下限；低于下限可能造成 FE 元数据不兼容或崩溃。
    if [[ $curr_major == 3 && $curr_minor == 5 && $target_major == 3 && $target_minor == 4 && $target_patch -lt 6 ]]; then
        log_error "Version 3.5 can only be downgraded to v3.4.6 or later"
        return 1
    fi
    if [[ $curr_major == 3 && $curr_minor == 5 && $curr_patch -ge 2 && $target_major == 3 && $target_minor == 5 && $target_patch -lt 2 ]]; then
        log_error "Version 3.5.2+ cannot be downgraded to v3.5.0 or v3.5.1"
        return 1
    fi
    if [[ $curr_major == 3 && $curr_minor == 4 && $target_major == 3 && $target_minor == 3 && $target_patch -lt 9 ]]; then
        log_error "Version 3.4 can only be downgraded to v3.3.9 or later"
        return 1
    fi
    if [[ $curr_major == 3 && $curr_minor == 3 && $curr_patch -ge 9 && $target_major == 3 && $target_minor == 2 && $target_patch -lt 11 ]]; then
        log_error "Version 3.3.9+ can only be downgraded to v3.2.11 or later"
        return 1
    fi

    # 特殊规则：v3.3 不能降级到 v3.2.0-2
    if [ "$curr_major" = "3" ] && [ "$curr_minor" = "3" ] && \
       [ "$target_major" = "3" ] && [ "$target_minor" = "2" ] && \
       [ "$target_patch" -lt "3" ]; then
        log_error "Cannot downgrade from v3.3 to v3.2.0-2 directly due to metadata loss risk. Please use v3.2.3 or higher."
        return 1
    fi

    # 特殊规则：v3.0 只能降级到 v2.5.3+
    if [ "$curr_major" = "3" ] && [ "$curr_minor" = "0" ] && \
       [ "$target_major" = "2" ] && \
       ([ "$target_minor" -lt "5" ] || \
       ([ "$target_minor" = "5" ] && [ "$target_patch" -lt "3" ])); then
        log_error "Version 3.0 can only be downgraded to v2.5.3 or higher versions"
        return 1
    fi

    # 特殊规则：不能直接降级到 v1.19
    if [ "$target_major" = "1" ] && [ "$target_minor" = "19" ]; then
        log_error "Cannot downgrade directly to v1.19. Must downgrade to v2.0 first"
        return 1
    fi

    # 检查是否是跨大版本降级（major或minor版本不同）
    if [ "$curr_major" != "$target_major" ] || [ "$curr_minor" != "$target_minor" ]; then
        # 检查是否跨多个大版本
        local version_diff=$((curr_major * 100 + curr_minor - (target_major * 100 + target_minor)))
        if [ "$version_diff" -gt "1" ]; then
            log_error "Cannot downgrade across multiple major/minor versions directly from $current_version to $target_version"
            log_error "Please downgrade step by step through intermediate versions"
            return 1
        fi
    fi

    # 如果只是小版本降级，允许直接降级
    log_info "Downgrade version from $current_version to $target_version is valid"
    return 0
}

# 检查并创建主节点install_user的SSH密钥
check_main_node_ssh_key() {
    local main_node=$1
    local user=$2
    local password=$3
    local root_password=$4
    local install_user=$5
    local port=${6:-22}

    if [ "$(hostname -I | awk '{print $1}')" = "$main_node" ]; then
        # 当前节点就是主节点
        if ! sudo test -d "/home/$install_user/.ssh"; then
            log_warn "Creating .ssh directory for $install_user..."
            sudo mkdir -p "/home/$install_user/.ssh"
            sudo chmod 700 "/home/$install_user/.ssh"
            sudo chown "$install_user:$install_user" "/home/$install_user/.ssh"
        fi

        if ! sudo test -f "/home/$install_user/.ssh/id_rsa"; then
            log_warn "SSH key not found for $install_user, generating..."
            sudo -u "$install_user" ssh-keygen -t rsa -N "" -f "/home/$install_user/.ssh/id_rsa" || {
                log_error "Failed to generate SSH key for $install_user"
                exit 1
            }
            log_info "SSH key generated successfully for $install_user"
        else
            log_info "SSH key already exists for $install_user"
        fi
        #生成指纹添加到known_hosts
        if ! grep "$main_node" /home/$install_user/.ssh/known_hosts;then
            sudo -u "$install_user" ssh-keyscan -H "$main_node" | sudo tee -a "/home/$install_user/.ssh/known_hosts" 2>/dev/null
        fi
        PUB_KEY=$(sudo -u "$install_user" cat "/home/$install_user/.ssh/id_rsa.pub")
    fi
}

# 检查主节点 install_user 是否对从节点 install_user 免密
check_main_node_passwordless() {
    local main_node=$1
    local worker_node=$2
    local install_user=$3

    local port=${server_configs[${worker_node}_port]:-22}
    if sudo -u "$install_user" ssh -o BatchMode=yes -o ConnectTimeout=5 -p "$port" "$install_user@$worker_node" true &>/dev/null; then
        log_info "Passwordless SSH verified for $worker_node"
        return 0
    fi
    log_warn "Passwordless SSH is not set up for $worker_node"
    return 1
}

# 配置单台服务器
setup_server() {
    local host=$1
    local port=$2
    local user=$3
    local password=$4
    local root_password=$5
    local use_sudo=${6:-true}
    local install_user=$7
    local main_node=$8
    PUB_KEY=""

    echo -e "\nConfiguring server: $host"
    if [ "$use_sudo" = "true" ] && [ -n "$password" ]; then
        sudo_check="sudo -n true 2>/dev/null;"
        if ! SSHPASS="$password" sshpass -e ssh -o StrictHostKeyChecking=no -p "$port" "$user@$host" "$sudo_check"; then
            if [ -z "$root_password" ];then
                log_error "no root password, can not set sudo to user $user for $host"
                exit 1
            fi
            # 设置sudo
            set_sudo="echo '$root_password'| su - root -c \"echo '$user ALL=(ALL) NOPASSWD: ALL' |tee -a /etc/sudoers &>/dev/null\""
            SSHPASS="$password" sshpass -e ssh -o StrictHostKeyChecking=no -p "$port" "$user@$host" "$set_sudo"
        fi
        echo "Using sudo mode for $host"
        SSHPASS="$password" sshpass -e ssh -o StrictHostKeyChecking=no -p "$port" "$user@$host" "sudo /usr/sbin/useradd -m $install_user 2>/dev/null || true"
        if check_main_node_passwordless "$main_node" "$host" "$install_user"; then
            return 0
        fi
        # 确保我们有主节点install_user的公钥
        if [ -z "$PUB_KEY" ]; then
            check_main_node_ssh_key "$main_node" "$user" "$password" "$root_password" "$install_user" "$port"
        fi
        local commands="sudo mkdir -p /home/$install_user/.ssh && \
    sudo touch /home/$install_user/.ssh/authorized_keys && \
    { sudo grep -qxF '$PUB_KEY' /home/$install_user/.ssh/authorized_keys || echo '$PUB_KEY' |sudo tee -a /home/$install_user/.ssh/authorized_keys; } && \
    sudo chown -R $install_user:$install_user /home/$install_user/.ssh && \
    sudo chmod 700 /home/$install_user/.ssh && \
    sudo chmod 600 /home/$install_user/.ssh/authorized_keys && \
    echo '$install_user ALL=(ALL) NOPASSWD: ALL' |sudo tee -a /etc/sudoers &>/dev/null"
        SSHPASS="$password" sshpass -e ssh -o StrictHostKeyChecking=no -p "$port" "$user@$host" "$commands"

    elif [ "$use_sudo" = "false" ] && [ -n "$root_password" ]; then
        echo "Using root mode for $host"
        SSHPASS="$root_password" sshpass -e ssh -o StrictHostKeyChecking=no -p "$port" "root@$host" "sudo /usr/sbin/useradd -m $install_user 2>/dev/null || true"
        if check_main_node_passwordless "$main_node" "$host" "$install_user"; then
            return 0
        fi
        # 确保我们有主节点install_user的公钥
        if [ -z "$PUB_KEY" ]; then
            check_main_node_ssh_key "$main_node" "$user" "$password" "$root_password" "$install_user" "$port"
        fi
        local commands="sudo mkdir -p /home/$install_user/.ssh && \
    sudo touch /home/$install_user/.ssh/authorized_keys && \
    { sudo grep -qxF '$PUB_KEY' /home/$install_user/.ssh/authorized_keys || echo '$PUB_KEY' |sudo tee -a /home/$install_user/.ssh/authorized_keys; } && \
    sudo chown -R $install_user:$install_user /home/$install_user/.ssh && \
    sudo chmod 700 /home/$install_user/.ssh && \
    sudo chmod 600 /home/$install_user/.ssh/authorized_keys && \
    echo '$install_user ALL=(ALL) NOPASSWD: ALL' |sudo tee -a /etc/sudoers &>/dev/null"
        SSHPASS="$root_password" sshpass -e ssh -o StrictHostKeyChecking=no -p "$port" "root@$host" "$commands"

    else
        log_error "Invalid SSH configuration for $host, please check user/password/root_password/use_sudo"
        exit 1
    fi
}

# 远程执行环境初始化
remote_init() {
    host=$1
    log_info "Starting initialization on node: $host"

    # 复制初始化脚本到远程主机
    remote_exec_sudo "$host" "cat > /tmp/remote_init.sh" < "$remote_init_config"
    # 磁盘分区和格式化必须由运维明确指定设备后单独执行。
    # 在远程主机上执行初始化脚本
    remote_exec_sudo "$host" "bash /tmp/remote_init.sh"

    # 清理临时文件
    # remote_exec_sudo "$host" "rm -f /tmp/remote_init.sh"

    log_info "System initialization completed on $host"
}
# 检查环境初始化
check_init_status() {
    local host=$1
    log_info "Checking initialization status on $host"

    # 检查项目列表
    local checks=(
        "grep 'en_US.UTF-8' /etc/locale.conf"
        "grep -F '* soft nofile 655350' /etc/security/limits.conf"
        "grep 'SELINUX=disabled' /etc/selinux/config"
        "cat /sys/kernel/mm/transparent_hugepage/enabled | grep '\\[never\\]'"
        "/usr/sbin/sysctl -n vm.swappiness | grep '^0$'"
        "grep 'net.ipv4.tcp_abort_on_overflow=1' /etc/sysctl.conf"
        "systemctl status firewalld | grep 'inactive'"
        "which java"
    )

    if [ "${install_ntp:-true}" = "true" ]; then
        checks+=("systemctl status ntpd | grep 'active'")
    fi

    for check in "${checks[@]}"; do
        if ! remote_exec_sudo "$host" "$check" >/dev/null 2>&1; then
            log_warn "[$host] Check failed: $check"
        fi
    done
}
# 打印集群信息
print_cluster_info(){
    # 打印集群信息
    log_info "StarRocks cluster information:"
    mysql_command_exec "show frontends;show backends;"

}
