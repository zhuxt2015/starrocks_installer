#!/bin/bash
###################################################
# 功能: 使用所有FE相同本地路径安装AuditLoader，不提供HTTP文件服务。
# 源ZIP须保留以支持插件恢复；仅清理本地临时文件。
###################################################
# 禁用跟踪，避免配置中的密码进入日志（包括 bash -x 调用）。
set +x
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/log.sh"
source "$SCRIPT_DIR/common.sh"

# 普通安装用户直接使用已有SSH密钥；其他调用者只切换本地身份。
auditloader_as_install_user() {
    if [ "$(id -un)" = "$install_user" ]; then
        "$@"
    else
        sudo -n -u "$install_user" -- "$@"
    fi
}

auditloader_remote_exec() {
    local host=$1 cmd=$2
    auditloader_as_install_user ssh -o BatchMode=yes -o ConnectTimeout=10 \
        -p "${server_configs[${host}_port]}" "$install_user@$host" \
        "bash -lc $(printf '%q' "set -euo pipefail; $cmd")"
}

mysql_exec() {
    local sql=$1 host=${2:-$leader}
    # defaults-extra-file必须是第一个选项；密码不出现在命令行。
    mysql --defaults-extra-file="$work_dir/mysql.cnf" --connect-timeout=5 \
        --protocol=TCP -uroot -h"$host" -P"$query_port" --batch --raw -e "$sql"
}

mysql_exec_file() {
    # mysql的错误可能包含CREATE USER原文，故不回显包含密码的SQL错误。
    if ! mysql --defaults-extra-file="$work_dir/mysql.cnf" --connect-timeout=5 \
        --protocol=TCP -uroot -h"$leader" -P"$query_port" < "$1" 2>/dev/null; then
        log_error "AuditLoader SQL file execution failed; check credentials and privileges securely"
        return 1
    fi
}

resolve_auditloader_package() {
    local package=${auditloader_package:-./auditloader.zip}
    if [[ "$package" != /* ]]; then
        package="$PROJECT_DIR/$package"
    fi
    check_file "$package"
    printf '%s' "$package"
}

build_auditloader_package() {
    local source_package=$1 output_package=$2
    # Java Properties和SQL分别转义；不通过sed/命令参数传递密码。
    export auditloader_user auditloader_password http_port
    python3 - "$source_package" "$output_package" <<'PYTHON'
import os, re, sys, zipfile

def properties_value(value):
    result = []
    for char in value:
        code = ord(char)
        if char in "\\ :=#!":
            result.append("\\" + char)
        elif 32 <= code < 127:
            result.append(char)
        else:
            for i in range(0, len(char.encode("utf-16-be")), 2):
                unit = char.encode("utf-16-be")[i:i + 2]
                result.append("\\u%04x" % int.from_bytes(unit, "big"))
    return "".join(result)

with zipfile.ZipFile(sys.argv[1]) as source:
    names = ["auditloader.jar", "plugin.conf", "plugin.properties"]
    if any(source.namelist().count(name) != 1 for name in names):
        raise SystemExit("Invalid AuditLoader package layout")
    config = source.read("plugin.conf").decode("utf-8")
    values = {
        "frontend_host_port": "127.0.0.1:" + os.environ["http_port"],
        "database": "starrocks_audit_db__", "table": "starrocks_audit_tbl__",
        "user": os.environ["auditloader_user"],
        "password": os.environ["auditloader_password"],
        # 本次生成明文密码配置，不能沿用源包中的加密密钥。
        "secret_key": "",
    }
    for key, value in values.items():
        pattern = r"(?m)^\s*" + re.escape(key) + r"\s*[=:].*$"
        config = re.sub(pattern, lambda _: key + "=" + properties_value(value), config)
        if not re.search(pattern, config):
            config += "\n" + key + "=" + properties_value(value) + "\n"
    with zipfile.ZipFile(sys.argv[2], "w", zipfile.ZIP_DEFLATED) as target:
        for name in names:
            target.writestr(name, config.encode("utf-8") if name == "plugin.conf" else source.read(name))
PYTHON
    unset auditloader_password
}

# 按列名判断，Status后还有Properties，不能按最后一列判断。
# 返回0=已安装，1=不存在，2=表头/状态/版本异常。
auditloader_plugin_state() {
    awk -F '\t' -v expected="$plugin_version" '
        NR == 1 {
            for (i = 1; i <= NF; i++) {
                if ($i == "Name") name = i
                if ($i == "Status") status = i
                if ($i == "Version") version = i
            }
            if (!name || !status || !version) bad = 1
            next
        }
        !bad && $name == "AuditLoader" {
            found++
            if ($status != "INSTALLED" || $version != expected) bad = 1
        }
        END {
            if (bad || NR == 0 || found > 1) exit 2
            if (!found) exit 1
        }'
}

verify_auditloader_plugins() {
    local host result
    for host in "${auditloader_fe_hosts[@]}"; do
        result=$(mysql_exec "SHOW PLUGINS;" "$host") || return 1
        if ! printf '%s\n' "$result" | auditloader_plugin_state; then
            log_error "AuditLoader not installed at expected version on FE $host"
            return 1
        fi
    done
}

protect_auditloader_runtime() {
    local phase=$1 host cmd fe_home="${install_path%/}/fe"
    local plugin_dir=${fe_configs[plugin_dir]-"$fe_home/plugins"}
    # 仅展开FE启动脚本定义的HOME，不使用eval或猜测相对路径的工作目录。
    plugin_dir=${plugin_dir//'${STARROCKS_HOME}'/$fe_home}
    plugin_dir=${plugin_dir//'${DORIS_HOME}'/$fe_home}
    plugin_dir=${plugin_dir%/}
    validate_directory_path "$plugin_dir" || return 1
    for host in "${auditloader_fe_hosts[@]}"; do
        # readlink同时拒绝祖先目录中的软链接；属主校验通过后才chmod。
        cmd="test -d '$plugin_dir' && test ! -L '$plugin_dir' && test \"\$(readlink -m '$plugin_dir')\" = '$plugin_dir' && test \"\$(stat -c %U '$plugin_dir')\" = '$install_user'"
        if [[ $phase == installed ]]; then
            cmd="$cmd && test -d '$plugin_dir/AuditLoader' && test ! -L '$plugin_dir/AuditLoader' && test \"\$(stat -c %U '$plugin_dir/AuditLoader')\" = '$install_user' && test -f '$plugin_dir/AuditLoader/plugin.conf' && test ! -L '$plugin_dir/AuditLoader/plugin.conf' && test \"\$(stat -c %U '$plugin_dir/AuditLoader/plugin.conf')\" = '$install_user'"
        fi
        cmd="$cmd && chmod 700 '$plugin_dir' && test \"\$(stat -c %a '$plugin_dir')\" = 700"
        if [[ $phase == installed ]]; then
            cmd="$cmd && chmod 700 '$plugin_dir/AuditLoader' && chmod 600 '$plugin_dir/AuditLoader/plugin.conf' && test \"\$(stat -c %a '$plugin_dir/AuditLoader')\" = 700 && test \"\$(stat -c %a '$plugin_dir/AuditLoader/plugin.conf')\" = 600"
        fi
        if ! auditloader_remote_exec "$host" "$cmd"; then
            log_error "AuditLoader runtime path/ownership/permission check failed on FE $host"
            return 1
        fi
    done
}

stage_auditloader_package() {
    local package=$1 host digest remote_dir
    digest=$(python3 - "$package" <<'PYTHON'
import hashlib, sys
with open(sys.argv[1], "rb") as stream:
    print(hashlib.sha256(stream.read()).hexdigest())
PYTHON
    )
    remote_dir="${install_path%/}/auditloader"
    remote_package="$remote_dir/auditloader-$digest.zip"
    # 官方要求所有FE相同路径、源包安装后保留；700目录/600包不对外服务。
    # https://docs.starrocks.io/docs/administration/management/audit_loader/
    for host in "${auditloader_fe_hosts[@]}"; do
        log_info "Staging protected AuditLoader package on FE $host"
        auditloader_remote_exec "$host" "umask 077; test ! -L '$remote_dir'; mkdir -p '$remote_dir'; test -O '$remote_dir'; chmod 700 '$remote_dir'; part=\$(mktemp '$remote_dir/.upload.XXXXXX'); trap 'rm -f \"\$part\"' EXIT; cat > \"\$part\"; echo '$digest  '\"\$part\" | sha256sum -c - >/dev/null; chmod 600 \"\$part\"; mv -T \"\$part\" '$remote_package'; test -r '$remote_package'" < "$package"
    done
}

create_audit_table() {
    local sql_file
    sql_file="$work_dir/table.sql"
    cat > "$sql_file" <<EOF
CREATE DATABASE IF NOT EXISTS starrocks_audit_db__;

CREATE TABLE IF NOT EXISTS starrocks_audit_db__.starrocks_audit_tbl__ (
  \`queryId\` VARCHAR(64) COMMENT "查询的唯一ID",
  \`timestamp\` DATETIME NOT NULL COMMENT "查询开始时间",
  \`queryType\` VARCHAR(12) COMMENT "查询类型（query, slow_query, connection）",
  \`clientIp\` VARCHAR(32) COMMENT "客户端IP",
  \`user\` VARCHAR(64) COMMENT "查询用户名",
  \`authorizedUser\` VARCHAR(64) COMMENT "用户唯一标识，既user_identity",
  \`resourceGroup\` VARCHAR(64) COMMENT "资源组名",
  \`catalog\` VARCHAR(32) COMMENT "数据目录名",
  \`db\` VARCHAR(96) COMMENT "查询所在数据库",
  \`state\` VARCHAR(8) COMMENT "查询状态（EOF，ERR，OK）",
  \`errorCode\` VARCHAR(512) COMMENT "错误码",
  \`queryTime\` BIGINT COMMENT "查询执行时间（毫秒）",
  \`scanBytes\` BIGINT COMMENT "查询扫描的字节数",
  \`scanRows\` BIGINT COMMENT "查询扫描的记录行数",
  \`returnRows\` BIGINT COMMENT "查询返回的结果行数",
  \`cpuCostNs\` BIGINT COMMENT "查询CPU耗时（纳秒）",
  \`memCostBytes\` BIGINT COMMENT "查询消耗内存（字节）",
  \`stmtId\` INT COMMENT "SQL语句增量ID",
  \`isQuery\` TINYINT COMMENT "SQL是否为查询（1或0）",
  \`feIp\` VARCHAR(128) COMMENT "执行该语句的FE IP",
  \`stmt\` VARCHAR(1048576) COMMENT "SQL原始语句",
  \`digest\` VARCHAR(32) COMMENT "慢SQL指纹",
  \`planCpuCosts\` DOUBLE COMMENT "查询规划阶段CPU占用（纳秒）",
  \`planMemCosts\` DOUBLE COMMENT "查询规划阶段内存占用（字节）",
  \`pendingTimeMs\` BIGINT COMMENT "查询在队列中等待的时间（毫秒）",
  \`queryFeMemory\` BIGINT COMMENT "查询申请FE内存（字节）",
  \`candidateMVs\` VARCHAR(65533) NULL COMMENT "候选MV列表",
  \`hitMvs\` VARCHAR(65533) NULL COMMENT "命中MV列表",
  \`warehouse\` VARCHAR(32) NULL COMMENT "warehouse name"
) ENGINE = OLAP
DUPLICATE KEY (\`queryId\`, \`timestamp\`, \`queryType\`)
COMMENT "审计日志表"
PARTITION BY RANGE (\`timestamp\`) ()
DISTRIBUTED BY HASH (\`queryId\`) BUCKETS 3
PROPERTIES (
  "dynamic_partition.time_unit" = "DAY",
  "dynamic_partition.start" = "-30",
  "dynamic_partition.end" = "3",
  "dynamic_partition.prefix" = "p",
  "dynamic_partition.buckets" = "3",
  "dynamic_partition.enable" = "true",
  "replication_num" = "${auditloader_replication_num:-3}"
);
EOF

    log_info "Creating AuditLoader database and table"
    mysql_exec_file "$sql_file"
    rm -f "$sql_file"
}

create_audit_user() {
    local sql_file="$work_dir/user.sql"
    # 用stdin中的SQL文件传递密码，避免SQL成为mysql参数；显式固定转义模式。
    cat > "$sql_file" <<EOF
SET sql_mode = '';
CREATE USER IF NOT EXISTS '${auditloader_user}'@'%' IDENTIFIED BY '${auditloader_sql_password}';
GRANT SELECT, INSERT ON TABLE starrocks_audit_db__.starrocks_audit_tbl__ TO USER '${auditloader_user}'@'%';
EOF
    log_info "Creating AuditLoader StarRocks user"
    mysql_exec_file "$sql_file"
    rm -f "$sql_file"
}

main() {
    read_config
    read_fe_config
    if [ "${install_auditloader:-true}" != "true" ]; then
        log_info "AuditLoader installation disabled"
        return 0
    fi
    command -v mysql >/dev/null
    command -v python3 >/dev/null
    [[ ${auditloader_user:-} =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || {
        log_error "Invalid or missing auditloader_user"; return 1;
    }
    [[ -n ${auditloader_password:-} && $auditloader_password != *$'\n'* && $auditloader_password != *$'\r'* ]] || {
        log_error "AuditLoader password must be nonempty and single-line"; return 1;
    }
    [[ ${auditloader_replication_num:-3} =~ ^[1-9][0-9]*$ ]] || {
        log_error "Invalid auditloader_replication_num"; return 1;
    }
    local source_package prepared_package result state
    source_package=$(resolve_auditloader_package)
    work_dir=$(mktemp -d "${TMPDIR:-/tmp}/auditloader.XXXXXX")
    trap 'rm -rf "$work_dir"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    export fe_root_password=${fe_root_password:-} auditloader_password
    python3 - "$work_dir/mysql.cnf" "$work_dir/audit.cnf" <<'PYTHON'
import os, sys
for filename, key in zip(sys.argv[1:], ["fe_root_password", "auditloader_password"]):
    password = os.environ[key]
    password = password.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\r", "\\r").replace("\t", "\\t")
    with open(filename, "w") as out:
        out.write('[client]\npassword="' + password + '"\n')
PYTHON
    unset fe_root_password
    # 只读插件元数据，不输出plugin.conf。
    plugin_version=$(python3 - "$source_package" <<'PYTHON'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as package:
    values = dict(line.split("=", 1) for line in package.read("plugin.properties").decode().splitlines() if "=" in line and not line.startswith("#"))
    if values.get("name", "").strip() != "AuditLoader" or values.get("version", "").strip() != "5.0.1":
        raise SystemExit("Expected verified AuditLoader 5.0.1 package")
    print(values["version"].strip())
PYTHON
    )
    auditloader_fe_hosts=()
    local host
    for host in ${leader//,/ } ${follower//,/ }; do
        auditloader_fe_hosts+=("$host")
    done
    result=$(mysql_exec "SHOW PLUGINS;")
    state=0
    printf '%s\n' "$result" | auditloader_plugin_state || state=$?
    case "$state" in
        0)
            verify_auditloader_plugins
            protect_auditloader_runtime installed || return 1
            log_info "AuditLoader already installed on all configured FEs; skipped"
            return 0 ;;
        1) ;;
        *) log_error "AuditLoader status/version invalid; installation aborted"; return 1 ;;
    esac
    # 每个FE必须确认无同名插件，避免将部分安装视作成功。
    for host in "${auditloader_fe_hosts[@]}"; do
        result=$(mysql_exec "SHOW PLUGINS;" "$host")
        state=0
        printf '%s\n' "$result" | auditloader_plugin_state || state=$?
        [[ $state == 1 ]] || { log_error "Inconsistent AuditLoader state across FEs"; return 1; }
    done
    auditloader_sql_password=${auditloader_password//\\/\\\\}
    auditloader_sql_password=${auditloader_sql_password//\'/\\\'}
    prepared_package="$work_dir/auditloader.zip"
    build_auditloader_package "$source_package" "$prepared_package"
    create_audit_table
    create_audit_user
    unset auditloader_sql_password
    # IF NOT EXISTS不能证明已有用户密码匹配，安装前实际验证审计账号。
    if ! mysql --defaults-extra-file="$work_dir/audit.cnf" --connect-timeout=5 \
        --protocol=TCP -u"$auditloader_user" -h"$leader" -P"$query_port" \
        -e "SELECT queryId FROM starrocks_audit_db__.starrocks_audit_tbl__ LIMIT 0;" >/dev/null 2>&1; then
        log_error "AuditLoader account authentication/table access failed; installation aborted"
        return 1
    fi
    protect_auditloader_runtime stage || return 1
    stage_auditloader_package "$prepared_package"
    log_info "Installing AuditLoader from protected local package on all FEs"
    mysql_exec "INSTALL PLUGIN FROM '$remote_package';" >/dev/null
    # INSTALL返回后，各FE仍可能正在异步重放插件安装。
    local attempt
    for attempt in {1..30}; do
        if verify_auditloader_plugins; then
            protect_auditloader_runtime installed || return 1
            log_info "AuditLoader installation verified on all configured FEs; audit ingestion still requires validation"
            return 0
        fi
        sleep 2
    done
    log_error "AuditLoader installation not verified on all FEs; protected source packages retained for recovery"
    return 1
}

main "$@"
