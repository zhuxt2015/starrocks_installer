#!/bin/bash
# Bash 4+；隔离验证安装保护和失败路径，不连接服务器。
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
source "$ROOT/scripts/log.sh"
source "$ROOT/scripts/common.sh"
passed=0
ok() { passed=$((passed+1)); printf 'PASS %s\n' "$1"; }
reject() { if "$@"; then echo "Expected failure: $*" >&2; exit 1; fi; }

# 将 remote 命令的 unit 检查隔离到临时目录，不依赖宿主已有安装。
mock_remote_exec() {
    local command=$2
    command=${command//\/etc\/systemd\/system/"$work/mock-systemd"}
    bash -c "$command"
}

validate_directory_path "$work/install"
reject validate_directory_path /data1
reject validate_directory_path '/data1/../etc'
reject validate_directory_path '/data1/test;id'
ok 'reject unsafe and broad paths'

mkdir -p "$work/config"
cat > "$work/config/config.properties" <<'EOF'
install_user=starrocks
leader=192.0.2.10
follower=192.0.2.11,192.0.2.12
backend=192.0.2.10,192.0.2.11,192.0.2.12
install_path=/opt/starrocks
package_filename=StarRocks-${starrocks_version}-centos-amd64.tar.gz
package_path=/tmp/starrocks-pkg
starrocks_version=3.3.22
fe_root_password=
online_install=false
reuse_existing_ssh=true
initialize_system=false
EOF
cat > "$work/config/hosts.properties" <<'EOF'
192.0.2.10,22,starrocks,placeholder,placeholder,true
192.0.2.11,22,starrocks,placeholder,placeholder,true
192.0.2.12,22,starrocks,placeholder,placeholder,true
EOF
cat > "$work/config/fe.conf" <<'EOF'
priority_networks = 192.0.2.0/24
http_port = 8030
rpc_port = 9020
query_port = 9030
edit_log_port = 9010
LOG_DIR = /opt/starrocks/log/fe
sys_log_dir = /opt/starrocks/log/fe
audit_log_dir = /opt/starrocks/log/fe
meta_dir = /opt/starrocks/meta
JAVA_OPTS = -Dlog4j2.formatMsgNoLookups=true -Xmx8g -XX:+UseG1GC
JAVA_OPTS_FOR_JDK_11 = -Dlog4j2.formatMsgNoLookups=true -Xmx8g -XX:+UseG1GC
EOF
cat > "$work/config/be.conf" <<'EOF'
priority_networks = 192.0.2.0/24
be_port = 9060
be_http_port = 8040
heartbeat_service_port = 9050
brpc_port = 8060
storage_root_path = /data/storage,medium:HDD
sys_log_dir = /opt/starrocks/log/be
spill_local_storage_dir = /opt/starrocks/spill
mem_limit = 40%
EOF
setup_config_file="$work/config/config.properties"
hosts_config_file="$work/config/hosts.properties"
fe_config_file="$work/config/fe.conf"
be_config_file="$work/config/be.conf"
printf '%s\n' 'literal_value=a b' "quote_value=can't" 'injection_value=$(touch /tmp/installer-must-not-run)' >> "$setup_config_file"
read_config
[[ $quote_value == "can't" && $literal_value == 'a b' && $injection_value == '$(touch /tmp/installer-must-not-run)' ]]
[[ ! -e /tmp/installer-must-not-run ]]
read_fe_config
read_be_config
[[ ${fe_configs[JAVA_OPTS]} == *' -Xmx8g '* ]]
read_hosts_config
read_hosts_config
[[ ${#host_list[@]} == 3 ]]
ok 'literal config values and idempotent host parsing'

install_path="$work/install"
leader=127.0.0.1
follower=''
backend=127.0.0.1
fe_configs=([meta_dir]="$work/meta")
be_configs=([storage_root_path]="$work/storage,medium:HDD")
mkdir -p "$work/mock-systemd"
remote_exec() { mock_remote_exec "$@"; }
check_install_targets
(
    for service in fe be; do
        printf 'sentinel\n' > "$work/mock-systemd/starrocks_$service.service"
        reject check_install_targets
        [[ $(cat "$work/mock-systemd/starrocks_$service.service") == sentinel ]]
        rm -f "$work/mock-systemd/starrocks_$service.service"
    done
    check_install_targets
)
ok 'existing mock FE or BE systemd unit blocks installation and is preserved'
mkdir -p "$work/meta"
echo sentinel > "$work/meta/sentinel"
reject check_install_targets
[[ $(cat "$work/meta/sentinel") == sentinel ]]
ok 'nonempty data directory blocks install and keeps sentinel'
rm -f "$work/meta/sentinel"
ln -s "$work/meta" "$work/alias"
fe_configs=([meta_dir]="$work/alias")
reject check_install_targets
fe_configs=([meta_dir]="$work/meta")
echo sentinel > "$work/meta/sentinel"
ok 'symlink path cannot bypass directory protection'

(
    install_path="$work/find-error-install"
    fe_configs=()
    be_configs=()
    mkdir -p "$install_path/fe" "$install_path/be"
    # macOS readlink 不支持 -m；这里的路径均为已创建、无链接的临时目录。
    readlink() { [[ $1 == -m ]] || return 1; printf '%s\n' "$2"; }
    export -f readlink
    remote_exec() { mock_remote_exec "$@"; }
    check_install_targets
    export find_marker="$work/find-error-called"
    find() {
        printf 'called\n' >> "$find_marker"
        printf 'find: Permission denied\n' >&2
        return 1
    }
    export -f find
    reject check_install_targets
    [[ -s $find_marker ]]
)
ok 'find permission error with no stdout blocks installation'

remote_exec_sudo() { printf '%s\n' "$2" >> "$work/commands"; }
package_filepath="$work/package.tar.gz"
create_directories 127.0.0.1 fe
decompress_package 127.0.0.1 fe
! grep -q 'rm -rf' "$work/commands"
[[ $(cat "$work/meta/sentinel") == sentinel ]]
ok 'directory creation and extraction do not delete data'

# 执行真实 stop_service 生成的命令；所有进程/服务操作均由子 shell mock 隔离。
stop_service_case() (
    local scenario=$1 service
    source "$ROOT/scripts/common.sh"
    install_path="$work/stop-$scenario/"
    export stop_test_root="${install_path%/}"
    export stop_test_scenario="$scenario"
    mkdir -p "$stop_test_root"
    ps() { printf 'called\n' >> "$stop_test_root/ps"; return 1; }
    pkill() { printf 'called\n' >> "$stop_test_root/pkill"; return 1; }
    systemctl() {
        printf '%s\n' "$*" >> "$stop_test_root/systemctl"
        [[ $2 == "starrocks_$stop_test_service" ]] || return 1
        case "$1" in
            show)
                [[ $# == 4 && $3 == -p ]] || return 1
                case "$4" in
                    WorkingDirectory)
                        if [[ $stop_test_scenario == other-directory ]]; then
                            printf 'WorkingDirectory=%s/other/%s\n' "$stop_test_root" "$stop_test_service"
                        else
                            printf 'WorkingDirectory=%s/%s\n' "$stop_test_root" "$stop_test_service"
                        fi;;
                    MainPID)
                        [[ -f $stop_test_root/stopped ]] || return 1
                        if [[ $stop_test_scenario == remaining-pid ]]; then
                            printf 'MainPID=111\n'
                        else
                            printf 'MainPID=0\n'
                        fi;;
                    *) return 1;;
                esac;;
            stop)
                [[ $# == 2 ]] || return 1
                printf '%s\n' "$2" > "$stop_test_root/stopped";;
            *) return 1;;
        esac
    }
    export -f ps pkill systemctl
    check_file_exists() {
        [[ $1 == 127.0.0.1 && $2 == "/etc/systemd/system/starrocks_${stop_test_service}.service" ]] || return 1
        [[ $stop_test_scenario != no-unit ]]
    }
    remote_exec() {
        [[ $1 == 127.0.0.1 ]] || return 1
        printf 'script\n' >> "$stop_test_root/transport"
        bash -euo pipefail -c "$2"
    }
    remote_exec_sudo() {
        [[ $1 == 127.0.0.1 ]] || return 1
        printf 'unit\n' >> "$stop_test_root/transport"
        bash -euo pipefail -c "$2"
    }
    for service in fe be; do
        export stop_test_service="$service"
        rm -f "$stop_test_root/systemctl" "$stop_test_root/stopped" "$stop_test_root/transport"
        mkdir -p "$stop_test_root/$service/bin"
        cat > "$stop_test_root/$service/bin/stop_${service}.sh" <<'STOP_SCRIPT'
#!/bin/bash
[[ $0 == "$stop_test_root/$stop_test_service/bin/stop_${stop_test_service}.sh" ]] || exit 1
printf '%s\n' "$0" >> "$stop_test_root/script"
STOP_SCRIPT
        case "$scenario" in
            other-directory)
                reject stop_service 127.0.0.1 "$service"
                [[ ! -e $stop_test_root/stopped ]]
                [[ $(cat "$stop_test_root/systemctl") == "show starrocks_$service -p WorkingDirectory" ]];;
            remaining-pid)
                reject stop_service 127.0.0.1 "$service"
                [[ $(cat "$stop_test_root/stopped") == "starrocks_$service" ]]
                [[ $(tail -n 1 "$stop_test_root/systemctl") == "show starrocks_$service -p MainPID" ]];;
            unit)
                stop_service 127.0.0.1 "$service"
                [[ $(cat "$stop_test_root/stopped") == "starrocks_$service" ]]
                printf 'show starrocks_%s -p WorkingDirectory\nstop starrocks_%s\nshow starrocks_%s -p MainPID\n' \
                    "$service" "$service" "$service" > "$stop_test_root/expected-systemctl"
                cmp "$stop_test_root/expected-systemctl" "$stop_test_root/systemctl";;
            no-unit)
                stop_service 127.0.0.1 "$service"
                [[ $(tail -n 1 "$stop_test_root/script") == "$stop_test_root/$service/bin/stop_${service}.sh" ]]
                [[ ! -e $stop_test_root/systemctl && ! -e $stop_test_root/stopped ]];;
            *) exit 1;;
        esac
        if [[ $scenario == no-unit ]]; then
            [[ $(cat "$stop_test_root/transport") == script ]]
        else
            [[ $(cat "$stop_test_root/transport") == unit ]]
            [[ ! -e $stop_test_root/script ]]
        fi
        [[ ! -e $stop_test_root/ps && ! -e $stop_test_root/pkill ]]
    done
)

stop_service_case unit
ok 'existing FE and BE units stop and verify MainPID without a failing ps probe'
stop_service_case other-directory
ok 'FE and BE units with another WorkingDirectory are rejected before stop'
stop_service_case remaining-pid
ok 'FE and BE unit stops fail when MainPID remains nonzero'
stop_service_case no-unit
ok 'without units only configured FE and BE stop scripts run without ps or pkill'

package_path="$work/missing/packages"
online_install=false
reject download_package 3.3.22
[[ ! -d $package_path ]]
ok 'offline missing package refuses download'
mkdir -p "$package_path"
printf 'partial archive' > "$package_path/StarRocks-3.3.22-centos-amd64.tar.gz"
reject download_package 3.3.22
ok 'partial cached archive rejected'
mkdir -p "$work/StarRocks-3.3.22-centos-amd64/fe/bin"
printf 'example' > "$work/StarRocks-3.3.22-centos-amd64/fe/bin/start_fe.sh"
tar -czf "$package_path/StarRocks-3.3.22-centos-amd64.tar.gz" -C "$work" StarRocks-3.3.22-centos-amd64
download_package 3.3.22
ok 'complete offline archive accepted'

remote_exec() { printf 'attempt\n' >> "$work/attempts"; return 1; }
sleep() { :; }
mysql_command_exec() { :; }
leader_ip=127.0.0.1
fe_configs=()
reject create_image_file
[[ $(wc -l < "$work/attempts") == 36 ]]
ok 'snapshot timeout makes all 36 attempts and fails'

# 子 shell 隔离 FE 列表、日志目录和 mock；固定时间避免跨秒和旧日志误判。
snapshot_log_case() (
    local nodes=$1
    shift
    local i
    leader_ip=127.0.0.1
    fe_ip=()
    for ((i=1; i<=nodes; i++)); do
        fe_ip+=("127.0.0.$i")
    done
    fe_configs=([sys_log_dir]="$work/snapshot-log")
    mkdir -p "${fe_configs[sys_log_dir]}"
    printf '%s\n' "$@" > "${fe_configs[sys_log_dir]}/fe.log"
    date() { printf '%s\n' '2026-10-04 12:00:00'; }
    remote_exec() { mock_remote_exec "$@"; }
    sleep() { :; }
    mysql_command_exec() { :; }
    create_image_file
)

snapshot_log_case 1 \
    '2026-10-04 12:00:00.001 INFO Checkpoint: checkpoint finished save image.101'
ok 'single FE accepts a fresh completed snapshot without push'

reject snapshot_log_case 3 \
    '2026-10-04 12:00:00.001 INFO Checkpoint: checkpoint finished save image.101' \
    '2026-10-04 12:00:00.002 INFO Checkpoint: push image.101 from subdir [] to other nodes, totally 2 nodes, succeeded 1 nodes'
ok 'multiple FEs reject partially successful snapshot push'

reject snapshot_log_case 3 \
    '2026-10-04 12:00:00.001 INFO Checkpoint: checkpoint finished save image.101' \
    '2026-10-04 12:00:00.002 INFO Checkpoint: push image.101 from subdir [] to other nodes, totally 1 nodes, succeeded 1 nodes'
ok 'three FEs reject a single successful push to only one peer'

# 成功节点从待 push 集合移除：同一 image 重试时累计两个成功节点。
snapshot_log_case 3 \
    '2026-10-04 12:00:00.001 INFO Checkpoint: checkpoint finished save image.101' \
    '2026-10-04 12:00:00.002 INFO Checkpoint: push image.101 from subdir [] to other nodes, totally 2 nodes, succeeded 1 nodes' \
    '2026-10-04 12:00:00.003 INFO Checkpoint: push image.101 from subdir [] to other nodes, totally 1 nodes, succeeded 1 nodes'
ok 'three FEs accept cumulative success across retries of the same image'

reject snapshot_log_case 3 \
    '2026-10-04 12:00:00.001 INFO Checkpoint: checkpoint finished save image.101'
ok 'multiple FEs require snapshot push completion'

snapshot_log_case 3 \
    '2026-10-04 12:00:00.001 INFO Checkpoint: checkpoint finished save image.101' \
    '2026-10-04 12:00:00.002 INFO Checkpoint: push image.101 from subdir [] to other nodes, totally 2 nodes, succeeded 2 nodes'
ok 'multiple FEs accept a fully synchronized matching snapshot'

reject snapshot_log_case 3 \
    '2026-10-04 12:00:00.001 INFO Checkpoint: checkpoint finished save image.101' \
    '2026-10-04 12:00:00.002 INFO Checkpoint: push image.100 from subdir [] to other nodes, totally 2 nodes, succeeded 2 nodes'
ok 'push of an older image cannot confirm the new snapshot'

reject snapshot_log_case 1 \
    '2026-10-04 11:59:59.999 INFO Checkpoint: checkpoint finished save image.101'
ok 'single FE rejects a snapshot completed before the request'

reject snapshot_log_case 3 \
    '2026-10-04 11:59:59.998 INFO Checkpoint: checkpoint finished save image.101' \
    '2026-10-04 11:59:59.999 INFO Checkpoint: push image.101 from subdir [] to other nodes, totally 2 nodes, succeeded 2 nodes' \
    '2026-10-04 12:00:00.001 INFO Checkpoint: push image.101 from subdir [] to other nodes, totally 2 nodes, succeeded 2 nodes'
ok 'old snapshot and fresh push cannot satisfy a new request'

# 故意将旧 push 放在新 save 后，单独验证 timestamp 过滤而非读取顺序。
reject snapshot_log_case 3 \
    '2026-10-04 12:00:00.001 INFO Checkpoint: checkpoint finished save image.101' \
    '2026-10-04 11:59:59.999 INFO Checkpoint: push image.101 from subdir [] to other nodes, totally 2 nodes, succeeded 2 nodes'
ok 'old push cannot confirm a fresh snapshot even with the same image ID'

# 3.4/3.5 Controller 在 Leader 下载 Follower worker 的 image 后只需推送剩余 FE。
# 空 prefix 的 journal 清理才证明本轮全同步；不能沿用 3.3 的 save/push 计数。
snapshot_controller_start='2026-10-04 12:00:00.001+08:00 INFO (global_state_checkpoint_controller|237) [CheckpointController.runCheckpointControllerWithIds():155] checkpoint imageJournalId 100, logJournalId 101'
snapshot_controller_done='2026-10-04 12:00:00.004+08:00 INFO (global_state_checkpoint_controller|237) [CheckpointController.deleteOldJournals():350] journals <= 101 with prefix [] are deleted. image version 101, other nodes min version 102'
snapshot_controller_next='2026-10-04 12:00:00.005+08:00 INFO (global_state_checkpoint_controller|237) [CheckpointController.runCheckpointControllerWithIds():155] checkpoint imageJournalId 101, logJournalId 102'
snapshot_controller_next_done='2026-10-04 12:00:00.006+08:00 INFO (global_state_checkpoint_controller|237) [CheckpointController.deleteOldJournals():350] journals <= 102 with prefix [] are deleted. image version 102, other nodes min version 102'

snapshot_log_case 3 "$snapshot_controller_start" \
    '2026-10-04 12:00:00.002+08:00 INFO (global_state_checkpoint_controller|237) [CheckpointController.runCheckpointController():220] download image.101 from checkpoint worker' \
    '2026-10-04 12:00:00.003+08:00 INFO (global_state_checkpoint_controller|237) [CheckpointController.pushImage():300] push image.101 from subdir [] to other nodes, totally 1 nodes, succeeded 1 nodes' \
    "$snapshot_controller_done"
ok '3.4/3.5 three FEs accept Follower worker completion with one remaining push and journal cleanup'

snapshot_log_case 1 "$snapshot_controller_start" "$snapshot_controller_done"
ok '3.4/3.5 single FE accepts Controller completion without legacy save or push'
snapshot_log_case 2 "$snapshot_controller_start" "$snapshot_controller_done"
ok '3.4/3.5 two FEs accept Controller completion without a remaining push'

reject snapshot_log_case 3 "$snapshot_controller_start" \
    '2026-10-04 12:00:00.002+08:00 INFO (global_state_checkpoint_controller|237) [CheckpointController.runCheckpointController():200] checkpoint finished save image.101' \
    '2026-10-04 12:00:00.003+08:00 INFO (global_state_checkpoint_controller|237) [CheckpointController.pushImage():300] push image.101 from subdir [] to other nodes, totally 1 nodes, succeeded 1 nodes'
ok '3.4/3.5 start finish and one successful push require the full synchronization marker'

reject snapshot_log_case 1 "$snapshot_controller_start" \
    '2026-10-04 12:00:00.002+08:00 INFO (global_state_checkpoint_controller|237) [CheckpointController.runCheckpointController():200] checkpoint finished save image.101'
ok 'single FE Controller finish cannot bypass the synchronization marker through the legacy rule'
reject snapshot_log_case 3 "$snapshot_controller_start" \
    '2026-10-04 12:00:00.002+08:00 INFO (global_state_checkpoint_controller|237) [CheckpointController.runCheckpointController():200] checkpoint finished save image.101' \
    '2026-10-04 12:00:00.003+08:00 INFO (global_state_checkpoint_controller|237) [CheckpointController.pushImage():300] push image.101 from subdir [] to other nodes, totally 2 nodes, succeeded 2 nodes'
ok 'Controller finish and full push cannot bypass the synchronization marker through the legacy rule'

reject snapshot_log_case 3 "$snapshot_controller_start" \
    "${snapshot_controller_done//101/100}"
ok 'Controller cleanup for an older target cannot confirm the requested image'
reject snapshot_log_case 3 "$snapshot_controller_done" "$snapshot_controller_start"
ok 'Controller cleanup before target discovery cannot confirm a later start'
reject snapshot_log_case 3 "$snapshot_controller_done"
ok 'Controller cleanup without a request target is rejected'

reject snapshot_log_case 3 "${snapshot_controller_start/12:00:00.001/11:59:59.999}" \
    "$snapshot_controller_done"
ok 'Controller start before the request cannot pair with fresh cleanup'
reject snapshot_log_case 3 "$snapshot_controller_start" \
    "${snapshot_controller_done/12:00:00.004/11:59:59.999}"
ok 'Controller cleanup before the request cannot confirm a fresh target'

reject snapshot_log_case 3 "${snapshot_controller_start/imageJournalId 100/imageJournalId 101}" \
    "$snapshot_controller_done"
ok 'Controller equal journal IDs do not establish a new image target'
reject snapshot_log_case 3 "${snapshot_controller_start/imageJournalId 100/imageJournalId 102}" \
    "$snapshot_controller_done"
ok 'Controller lower log journal ID does not establish a new image target'

reject snapshot_log_case 3 "$snapshot_controller_start" "$snapshot_controller_done" \
    "$snapshot_controller_next" "$snapshot_controller_done"
ok 'a newer Controller target invalidates completion even if old cleanup repeats'
snapshot_log_case 3 "$snapshot_controller_start" "$snapshot_controller_done" \
    "$snapshot_controller_next" "$snapshot_controller_next_done"
ok 'a newer Controller target succeeds after its own matching cleanup'

reject snapshot_log_case 3 \
    "${snapshot_controller_start/global_state_checkpoint_controller/star_mgr_checkpoint_controller}" \
    "$snapshot_controller_done"
ok 'star_mgr start cannot establish a global state image target'
reject snapshot_log_case 3 "$snapshot_controller_start" \
    "${snapshot_controller_done/global_state_checkpoint_controller/star_mgr_checkpoint_controller}"
ok 'star_mgr cleanup cannot confirm a global state image target'
reject snapshot_log_case 3 "$snapshot_controller_start" \
    "${snapshot_controller_done/prefix []/prefix [starmgr]}"
ok 'nonempty prefix cleanup cannot confirm a global state image target'
reject snapshot_log_case 3 \
    "${snapshot_controller_start/global_state_checkpoint_controller/star_mgr_checkpoint_controller}" \
    "${snapshot_controller_done/global_state_checkpoint_controller/star_mgr_checkpoint_controller}"
ok 'a complete star_mgr Controller cycle cannot satisfy a global state snapshot'

unset snapshot_controller_start snapshot_controller_done snapshot_controller_next snapshot_controller_next_done

(
    source "$ROOT/scripts/common.sh"
    install_path="$work/config-install"
    install_user=starrocks
    mkdir -p "$install_path/fe/conf"
    printf 'custom = old\n' > "$install_path/fe/conf/fe.conf"
    fe_configs=([custom]="literal ' # & \\ \$(touch $work/must-not-execute)")
    check_file_exists() { test -f "$2"; }
    remote_exec_sudo() { :; }
    remote_exec() { mock_remote_exec "$@"; }
    configure_fe 127.0.0.1
    [[ $(cat "$install_path/fe/conf/fe.conf") == "custom = ${fe_configs[custom]}" ]]
    [[ ! -e $work/must-not-execute ]]
)
ok 'distributed config preserves special characters without evaluation'

# 使用错序列和旧版本验证端口存在不能冒充节点健康。
remote_exec() { return 0; }
mysql() { printf 'Alive\tVersion\tIP\ntrue\t3.3.21-abc\t127.0.0.1\n'; }
health_check_attempts=1
reject check_service_status 127.0.0.1 fe
mysql() { printf 'Alive\tVersion\tIP\nfalse\t3.3.22-abc\t127.0.0.1\n'; }
reject check_service_status 127.0.0.1 fe
mysql() { printf 'Alive\tVersion\tIP\ntrue\t3.3.22-abc\t127.0.0.1\n'; }
check_service_status 127.0.0.1 fe
ok 'health requires membership, alive and target version'

get_current_version 127.0.0.1 be > "$work/version"
[[ $(cat "$work/version") == 3.3.22-abc ]]
ok 'version lookup uses column names'

(
    mysql() { printf 'Alive\tVersion\tIP\ntrue\t3.3.22-abc\t127.0.0.2\n'; }
    for service in fe be; do
        reject get_current_version 127.0.0.1 "$service" > "$work/version-missing"
        [[ ! -s $work/version-missing ]]
    done
)
ok 'version lookup rejects missing host without printing a version'

(
    mysql() {
        printf 'Alive\tVersion\tIP\ntrue\t3.3.22-abc\t127.0.0.1\ntrue\t3.3.22-abc\t127.0.0.1\n'
    }
    for service in fe be; do
        reject get_current_version 127.0.0.1 "$service" > "$work/version-duplicate"
        [[ ! -s $work/version-duplicate ]]
    done
)
ok 'version lookup rejects duplicate host rows even with identical versions'

(
    mysql() { printf 'Alive\tVersion\tIP\ntrue\t%s\t127.0.0.1\n' "$invalid_version"; }
    for service in fe be; do
        for invalid_version in '' unknown 3.3 '3.3.22;id'; do
            reject get_current_version 127.0.0.1 "$service" > "$work/version-invalid"
            [[ ! -s $work/version-invalid ]]
        done
    done
)
ok 'version lookup rejects empty and malformed versions without stdout'

check_service_status() { return 1; }
reject follower_first_start 127.0.0.2
ok 'failed follower bootstrap stops installation'
(
    source "$ROOT/scripts/common.sh"
    install_user=starrocks
    server_configs=([127.0.0.1_port]=2222)
    sudo() { printf '%s\n' "$@" > "$work/ssh-args"; }
    remote_exec 127.0.0.1 true
)
grep -qx 2222 "$work/ssh-args"
ok 'remote SSH honors configured port'
reject bash "$ROOT/scripts/disk_mount.sh"
reject bash "$ROOT/scripts/disk_mount.sh" /dev/null /data99
ok 'disk preparation requires explicit blank block disk'

# 只模拟 --batch 查询；覆盖 3.3.22 别名列、旧 schema 和换序列。
scheduling_config_mysql() {
    local sql=${!#} arg batch=false key value mutable=true
    for arg in "$@"; do
        [[ $arg != --batch ]] || batch=true
    done
    [[ $batch == true && $sql == "ADMIN SHOW FRONTEND CONFIG LIKE "* ]] || return 1
    key=${sql#*LIKE \'}; key=${key%\'}
    case "$key" in
        tablet_sched_max_scheduling_tablets) value=17;;
        tablet_sched_max_balancing_tablets) value=19;;
        tablet_sched_disable_balance) value=false;;
        tablet_sched_disable_colocate_balance) value=true;;
        *) return 1;;
    esac
    case "${config_mock_schema:-alias}" in
        legacy)
            printf 'Key\tValue\tType\tIsMutable\tComment\n'
            printf '%s\t%s\tstring\ttrue\tcomment\n' "$key" "$value"
            ;;
        reordered)
            printf 'Comment\tIsMutable\tValue\tAliasNames\tType\tKey\n'
            printf 'comment\ttrue\t%s\tlegacy_alias\tstring\t%s\n' "$value" "$key"
            ;;
        alias)
            printf 'Key\tAliasNames\tValue\tType\tIsMutable\tComment\n'
            # 在最后一个配置注入故障，确保前面三项已读取也不能提前 SET。
            if [[ $key == tablet_sched_disable_colocate_balance ]]; then
                case "${config_mock_fault:-}" in
                    missing)
                        printf 'another_key\t%s\t%s\tstring\ttrue\tcomment\n' "$key" "$value"
                        return 0;;
                    immutable) mutable=false;;
                    duplicate)
                        printf '%s\tlegacy_alias\t%s\tstring\ttrue\tcomment\n' "$key" "$value";;
                esac
            fi
            printf '%s\tlegacy_alias\t%s\tstring\t%s\tcomment\n' "$key" "$value" "$mutable"
            ;;
        *) return 1;;
    esac
}

(
    mysql() { scheduling_config_mysql "$@"; }
    for config_mock_schema in alias legacy reordered; do
        [[ $(get_fe_config_value tablet_sched_max_scheduling_tablets) == 17 ]]
        [[ $(get_fe_config_value tablet_sched_max_balancing_tablets) == 19 ]]
        [[ $(get_fe_config_value tablet_sched_disable_balance) == false ]]
        [[ $(get_fe_config_value tablet_sched_disable_colocate_balance) == true ]]
    done
)
ok 'FE config lookup supports alias and legacy schemas and reordered columns'

for config_mock_fault in missing immutable duplicate; do
    (
        package_path="$work/config-rejected-$config_mock_fault"
        mkdir -p "$package_path"
        config_mock_schema=alias
        mysql() {
            printf '%s\n' "${!#}" >> "$work/config-rejected-queries"
            scheduling_config_mysql "$@"
        }
        mysql_command_exec() { printf '%s\n' "$1" >> "$work/config-rejected-set"; }
        reject get_fe_config_value tablet_sched_disable_colocate_balance > "$work/config-rejected-value"
        [[ ! -s $work/config-rejected-value ]]
        : > "$work/config-rejected-queries"
        reject pause_be_scheduling
        grep -q "LIKE 'tablet_sched_disable_colocate_balance'" "$work/config-rejected-queries"
        [[ ! -e $work/config-rejected-set ]]
    )
    ok "$config_mock_fault FE config blocks all scheduling SET statements"
done
unset config_mock_fault

# 子进程退出时，必须恢复定制值并保留原始失败码。
(
    source "$ROOT/scripts/log.sh"
    source "$ROOT/scripts/common.sh"
    package_path="$work"
    config_mock_schema=alias
    mysql() { scheduling_config_mysql "$@"; }
    mysql_command_exec() { printf '%s\n' "$1" >> "$work/scheduling-sql"; }
    pause_be_scheduling
    exit 42
) && status=0 || status=$?
[[ $status == 42 ]]
grep -q 'tablet_sched_max_scheduling_tablets"="17' "$work/scheduling-sql"
grep -q 'tablet_sched_max_balancing_tablets"="19' "$work/scheduling-sql"
grep -q 'tablet_sched_disable_colocate_balance"="true' "$work/scheduling-sql"
ok 'failed BE operation restores original scheduling values'

# 复制真实入口，只替换其依赖；common 故意覆盖 SCRIPT_DIR，复现入口目录污染。
mkdir -p "$work/upgrade-entry/upgrade" "$work/upgrade-entry/scripts"
cp "$ROOT/upgrade/upgrade.sh" "$work/upgrade-entry/upgrade/upgrade.sh"
cat > "$work/upgrade-entry/scripts/log.sh" <<'UPGRADE_LOG'
log_info() { :; }
UPGRADE_LOG
cat > "$work/upgrade-entry/scripts/common.sh" <<'UPGRADE_COMMON'
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
read_config() { printf 'read_config\n' >> "$upgrade_trace"; }
read_fe_config() { printf 'read_fe_config\n' >> "$upgrade_trace"; }
get_fe_ip() { printf 'get_fe_ip\n' >> "$upgrade_trace"; }
create_image_file() {
    printf 'snapshot\n' >> "$upgrade_trace"
    return "$upgrade_snapshot_status"
}
UPGRADE_COMMON
cat > "$work/upgrade-entry/upgrade/upgrade_be.sh" <<'UPGRADE_BE'
printf 'BE\n' >> "$upgrade_trace"
exit "$upgrade_be_status"
UPGRADE_BE
cat > "$work/upgrade-entry/upgrade/upgrade_fe.sh" <<'UPGRADE_FE'
printf 'FE\n' >> "$upgrade_trace"
exit "$upgrade_fe_status"
UPGRADE_FE

upgrade_entry_case() (
    local target=$1 expected_status=$2 expected_trace=$3 status=0
    export upgrade_snapshot_status=$4 upgrade_be_status=$5 upgrade_fe_status=$6
    export upgrade_trace="$work/upgrade-entry/trace"
    : > "$upgrade_trace"
    # 从无关工作目录启动，不允许依赖调用者的 cwd。
    cd "$work"
    if [[ $target == default ]]; then
        bash "$work/upgrade-entry/upgrade/upgrade.sh" > "$work/upgrade-entry/output" 2>&1 || status=$?
    else
        bash "$work/upgrade-entry/upgrade/upgrade.sh" "$target" > "$work/upgrade-entry/output" 2>&1 || status=$?
    fi
    if [[ $status != "$expected_status" || $(cat "$upgrade_trace") != "$expected_trace" ]]; then
        printf 'Upgrade entry %s: expected status %s, got %s\n' "$target" "$expected_status" "$status" >&2
        cat "$work/upgrade-entry/output" "$upgrade_trace" >&2
        exit 1
    fi
)

snapshot_trace=$'read_config\nread_fe_config\nget_fe_ip\nsnapshot'
upgrade_entry_case default 0 "$snapshot_trace"$'\nBE\nFE' 0 0 0
ok 'real upgrade entry defaults to snapshot then BE then FE despite SCRIPT_DIR overwrite'
upgrade_entry_case all 0 "$snapshot_trace"$'\nBE\nFE' 0 0 0
ok 'real upgrade all runs snapshot then BE then FE despite SCRIPT_DIR overwrite'
upgrade_entry_case fe 0 "$snapshot_trace"$'\nFE' 0 0 0
ok 'real upgrade fe snapshots before FE and never calls BE'
upgrade_entry_case be 0 'BE' 0 0 0
ok 'real upgrade be calls only BE without a snapshot'
for target in all fe; do
    upgrade_entry_case "$target" 41 "$snapshot_trace" 41 0 0
done
ok 'real upgrade snapshot failure preserves status and prevents all node upgrades'
upgrade_entry_case all 42 "$snapshot_trace"$'\nBE' 0 42 0
upgrade_entry_case be 42 'BE' 0 42 0
ok 'real upgrade BE failure preserves status and prevents FE upgrade'
for target in all fe; do
    if [[ $target == all ]]; then
        upgrade_entry_case "$target" 43 "$snapshot_trace"$'\nBE\nFE' 0 0 43
    else
        upgrade_entry_case "$target" 43 "$snapshot_trace"$'\nFE' 0 0 43
    fi
done
ok 'real upgrade FE failure preserves status for all and fe targets'

! sed -n '/^remote_init()/,/^}/p' "$ROOT/scripts/common.sh" | grep -q 'bash /tmp/disk_mount.sh'
ok 'system initialization never formats disks'
printf 'ALL %s CHECKS PASSED\n' "$passed"
