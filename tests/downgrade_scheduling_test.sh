#!/bin/bash
# Bash 4+: isolated real coordinator + real remote conf commands; no live claims.
set -euo pipefail
(( BASH_VERSINFO[0] >= 4 )) || { echo 'Bash 4+ required' >&2; exit 1; }
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
work=$(cd "$work" && pwd -P)
server_pid=''
trap 'if [[ -n $server_pid ]]; then kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; fi; rm -rf "$work"' EXIT
mkdir -p "$work/repo/scripts" "$work/repo/downgrade" "$work/bin"
cp "$ROOT/scripts/common.sh" "$work/repo/scripts/common.sh"
cp "$ROOT/downgrade/downgrade.sh" "$work/repo/downgrade/downgrade.sh"
ln -s "$BASH" "$work/bin/bash"
# Emulate only Linux stat/mv flags on macOS; execute all coordinator shell commands.
cat > "$work/bin/stat" <<'PY'
#!/usr/bin/env python3
import os, sys
assert sys.argv[1] == '-c'
s = os.stat(sys.argv[3])
print(s.st_uid if sys.argv[2] == '%u' else format(s.st_mode & 0o7777, 'o'))
PY
cat > "$work/bin/mv" <<'PY'
#!/usr/bin/env python3
import os, sys
args=sys.argv[1:]
if args[0]=='-T': args=args[1:]
assert len(args)==2
os.rename(*args)
PY
cat > "$work/bin/mktemp" <<'PYFIX'
#!/usr/bin/env python3
import os, sys, tempfile
args=sys.argv[1:]
directory=args[0]=='-d'
if directory: args=args[1:]
parent, name=os.path.split(args[0])
prefix, suffix=name.split('XXXXXX', 1)
if directory: path=tempfile.mkdtemp(prefix=prefix, suffix=suffix, dir=parent)
else:
    fd, path=tempfile.mkstemp(prefix=prefix, suffix=suffix, dir=parent)
    os.close(fd)
print(path)
PYFIX
chmod +x "$work/bin/stat" "$work/bin/mv" "$work/bin/mktemp"
export PATH="$work/bin:$PATH"
cat > "$work/repo/scripts/log.sh" <<'SH'
log_info() { :; }
log_error() { echo "$*" >&2; }
SH
cat >> "$work/repo/scripts/common.sh" <<'SH'
event() { printf '%s\n' "$*" >> "$CASE_DIR/events"; }
read_config() {
    install_path=$CASE_DIR/instance
    install_user=fixture
    package_path=$CASE_DIR
    leader=127.0.0.1
    backend=127.0.0.3
    query_port=9030
    downgrade_version=${TARGET:-3.4.10}
    fe_root_password='fixture-password-secret'
    http_port=$FIXTURE_HTTP_PORT
    server_configs=([127.0.0.1_port]=22 [127.000.000.001_port]=22 [127.0.0.3_port]=22)
}
read_fe_config() { :; }
read_be_config() { :; }
downgrade_node_remote() {
    [[ $3 == status ]] || return 1
    if [[ ${RECOVERABLE_FE:-} == "$1" ]]; then echo pending; else echo absent; fi
}
downgrade_recover_pending_fe() {
    event recovery-after-freeze
    if [[ -n ${RECOVERABLE_FE:-} ]]; then
        local host key
        for host in "${downgrade_fe_hosts[@]}"; do downgrade_scheduling_remote "$host" frozen || return 1; done
        [[ $(awk -F '\t' '$1=="tablet_sched_max_scheduling_tablets" {print $2}' "$CASE_DIR/runtime-127.0.0.1") == 0 ]] || return 1
        rm -f "$CASE_DIR/dead-$RECOVERABLE_FE"
    fi
}
get_fe_ip() { leader_ip=127.0.0.1; fe_ip=(127.000.000.001 127.0.0.1); }
remote_exec() {
    local host=$1 command=$2
    command=${command//"$install_path"/"$CASE_DIR/hosts/$host"}
    event "remote $host"
    if [[ $command == *'staging=$(mktemp'* ]]; then event "capture $host"; fi
    if [[ $command == *'cp -p "$state/expected.conf"'* ]]; then event "freeze $host"; fi
    if [[ $command == *'cp -p "$state/original.conf"'* ]]; then event "restore $host"; fi
    if [[ ${FAIL_CONF_RESTORE:-0} == 1 && $host == 127.000.000.001 && $command == *'cp -p "$state/original.conf"'* ]]; then return 1; fi
    if [[ ${FAIL_PERSIST:-} == 1 && $host == 127.000.000.001 && $command == *'cp -p "$state/expected.conf"'* && ! -f $CASE_DIR/persist-failed ]]; then
        touch "$CASE_DIR/persist-failed"; return 1
    fi
    bash -euo pipefail -c "$command"
}
mysql() {
    local sql='' host service
    while (( $# )); do
        if [[ $1 == -e ]]; then sql=$2; break; fi
        shift
    done
    if [[ $sql == 'SHOW FRONTENDS' ]]; then service=fe;
    elif [[ $sql == 'SHOW BACKENDS' ]]; then service=be;
    else return 1; fi
    event "version-query $service"
    printf 'IP\tVersion\tAlive\n'
    if [[ $service == fe ]]; then
        for host in 127.000.000.001 127.0.0.1; do
            local alive=true
            [[ ! -f $CASE_DIR/dead-$host ]] || alive=false
            printf '%s\t%s\t%s\n' "$host" "$(cat "$CASE_DIR/version-$host")" "$alive"
        done
    else printf '127.0.0.3\t%s\ttrue\n' "$(cat "$CASE_DIR/version-127.0.0.3")"; fi
}
get_fe_config_value() {
    local key=$1
    event "read $leader $key"
    [[ ! -f $CASE_DIR/dead-$leader ]] || return 1
    [[ ${FAIL_CAPTURE:-} != "$leader:$key" ]] || return 1
    awk -F '\t' -v k="$key" '$1==k {print $2}' "$CASE_DIR/runtime-$leader"
}
mysql_command_exec() {
    local statement key value
    if [[ $1 == 'SHOW FRONTENDS' ]]; then mysql -e 'SHOW FRONTENDS'; return; fi
    if [[ $1 == 'SHOW BACKENDS' ]]; then
        printf 'IP\tAlive\tVersion\n127.0.0.3\ttrue\t%s\n' "$downgrade_version"
        [[ ${EXTRA_BE:-0} == 0 ]] || printf '127.0.0.4\ttrue\t%s\n' "$downgrade_version"
        return 0
    fi
    while IFS= read -r statement; do
        [[ -n $statement ]] || continue
        key=$(printf '%s' "$statement" | cut -d '"' -f 2)
        value=$(printf '%s' "$statement" | cut -d '"' -f 4)
        event "set $leader $key $value"
        if [[ ${FAIL_RESTORE:-} == 1 && $value == 17 && ! -f $CASE_DIR/restore-failed ]]; then
            touch "$CASE_DIR/restore-failed"; return 1
        fi
        # Primary ConfigBase.setConfig broadcasts SQL SET to every Alive FE.
        local node
        for node in 127.0.0.1 127.000.000.001; do
            awk -F '\t' -v k="$key" -v v="$value" 'BEGIN {OFS="\t"} $1==k {$2=v} {print}' "$CASE_DIR/runtime-$node" > "$CASE_DIR/runtime.tmp"
            mv "$CASE_DIR/runtime.tmp" "$CASE_DIR/runtime-$node"
        done
    done <<< "${1//;/$'\n'}"
}
check_service_status() {
    event "health $2 $1"
    [[ $(cat "$CASE_DIR/version-$1") == "$expected_version" && ${FAIL_HEALTH:-} != "$1" ]]
}
SH
cat > "$work/repo/downgrade/downgrade_fe.sh" <<'SH'
#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/../scripts/log.sh"
source "$(dirname "$0")/../scripts/common.sh"
read_config
for host in 127.000.000.001 127.0.0.1; do
    event "restart $host"
    awk -F '=' '/^tablet_sched_/ {gsub(/[ \t]/,"",$1);gsub(/[ \t]/,"",$2);print $1 "\t" $2}' "$CASE_DIR/hosts/$host/fe/conf/fe.conf" > "$CASE_DIR/runtime-$host"
    [[ $(awk -F '\t' '$1=="tablet_sched_max_scheduling_tablets" {print $2}' "$CASE_DIR/runtime-$host") == 0 ]]
    [[ $(awk -F '\t' '$1=="tablet_sched_disable_balance" {print $2}' "$CASE_DIR/runtime-$host") == true ]]
    echo "$downgrade_version" > "$CASE_DIR/version-$host"
    if [[ ${SIGNAL_FE:-0} == 1 ]]; then kill -TERM "$PPID"; exit 1; fi
    if [[ ${FAIL_FE:-} == 1 ]]; then exit 1; fi
 done
SH
cat > "$work/repo/downgrade/downgrade_be.sh" <<'SH'
#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/../scripts/log.sh"
source "$(dirname "$0")/../scripts/common.sh"
read_config
pause_be_scheduling
if [[ ${FAIL_BE:-} == 1 ]]; then exit 1; fi
echo "$downgrade_version" > "$CASE_DIR/version-127.0.0.3"
if [[ ${EDIT_DURING_BE:-0} == 1 ]]; then
    printf '\nJAVA_OPTS = private-user-edit\n' >> "$CASE_DIR/hosts/127.000.000.001/fe/conf/fe.conf"
    cp "$CASE_DIR/hosts/127.000.000.001/fe/conf/fe.conf" "$CASE_DIR/user-edit.conf"
fi
restore_be_scheduling
trap - EXIT INT TERM
SH
# Real loopback HTTP requests exercise the production client unchanged.
# One listener models two FE instances by Host header; both IPv4 spellings resolve
# to 127.0.0.1 on macOS, which cannot bind arbitrary 127/8 aliases by default.
python3 - "$work" <<'PYHTTP' &
import base64, http.server, json, pathlib, sys, urllib.parse
root = pathlib.Path(sys.argv[1])
auth = "Basic " + base64.b64encode(b"root:fixture-password-secret").decode("ascii")
class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def do_GET(self):
        case = pathlib.Path((root / "current-case").read_text().strip())
        host = self.headers["Host"].split(":", 1)[0]
        assert host in ("127.0.0.1", "127.000.000.001")
        flags = (case / "http-control").read_text().splitlines()
        mode = flags[1]
        if (case / ("dead-" + host)).exists():
            self.send_response(503); self.end_headers(); return
        parsed = urllib.parse.urlsplit(self.path)
        pairs = urllib.parse.parse_qs(parsed.query)
        assert parsed.path == "/api/_set_config" and len(pairs) == 1
        key, values = next(iter(pairs.items()))
        assert len(values) == 1
        value = values[0]
        with (case / "events").open("a") as log:
            log.write("http %s %s\n" % (host, key))
        if self.headers.get("Authorization") != auth or mode == "unauthorized":
            self.send_response(401); self.end_headers()
            self.wfile.write(b"fixture-password-secret private fixture"); return
        if mode == "redirect":
            self.send_response(302)
            self.send_header("Location", "http://127.000.000.001:%s%s" % (self.server.server_port, self.path))
            self.end_headers(); return
        if mode == "malformed":
            self.send_response(200); self.end_headers()
            self.wfile.write(b"{fixture-password-secret"); return
        if mode == "err" or (flags[0] == "1" and value == "17" and not (case / "restore-failed").exists()):
            (case / "restore-failed").touch()
            payload = {"set": {}, "err": {key: "denied"}}
        elif mode == "wrong-value":
            payload = {"set": {key: "wrong"}, "err": {}}
        else:
            if mode != "false-success":
                runtime = case / ("runtime-" + host)
                entries = [line.split("\t") for line in runtime.read_text().splitlines()]
                runtime.write_text("".join("%s\t%s\n" % (k, value if k == key else v) for k, v in entries))
                with (case / "events").open("a") as log:
                    log.write("set %s %s %s\n" % (host, key, value))
            payload = {"set": {key: value}, "err": {}}
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
        self.wfile.write(json.dumps(payload).encode("utf-8"))
first = http.server.HTTPServer(("127.0.0.1", 0), Handler)
(root / "http-port").write_text(str(first.server_port))
first.serve_forever()
PYHTTP
server_pid=$!
for ((i=0; i<50; i++)); do
    [[ ! -f $work/http-port ]] || break
    kill -0 "$server_pid"
    sleep 0.1
done
export FIXTURE_HTTP_PORT=$(cat "$work/http-port")
passed=0
ok() { passed=$((passed+1)); echo "PASS $*"; }
setup() {
    export CASE_DIR="$work/$1" FAIL_FE=0 FAIL_BE=0 FAIL_RESTORE=0 FAIL_CAPTURE='' FAIL_HEALTH='' TARGET=3.4.10 FAIL_PERSIST=0 SIGNAL_FE=0 EXTRA_BE=0 FAIL_CONF_RESTORE=0 EDIT_DURING_BE=0 HTTP_CASE=normal RECOVERABLE_FE=''
    mkdir -p "$CASE_DIR"
    : > "$CASE_DIR/events"
    printf '%s\n' "$CASE_DIR" > "$work/current-case"
    local host
    for host in 127.0.0.1 127.000.000.001; do
        mkdir -p "$CASE_DIR/hosts/$host/fe/conf"
        printf '# private fixture\ncustom = retained\nlabel_keep_max_num = 20000\nenable_statistic_collect = false\nstatistic_collect_interval_sec = 86400\n tablet_sched_max_scheduling_tablets = 999\ntablet_sched_disable_balance = false\n' > "$CASE_DIR/hosts/$host/fe/conf/fe.conf"
        chmod 640 "$CASE_DIR/hosts/$host/fe/conf/fe.conf"
        cp "$CASE_DIR/hosts/$host/fe/conf/fe.conf" "$CASE_DIR/original-$host"
        printf 'tablet_sched_max_scheduling_tablets\t17\ntablet_sched_max_balancing_tablets\t23\ntablet_sched_disable_balance\tfalse\ntablet_sched_disable_colocate_balance\ttrue\n' > "$CASE_DIR/runtime-$host"
        if [[ $host == 127.000.000.001 ]]; then
            printf 'tablet_sched_max_scheduling_tablets\t31\ntablet_sched_max_balancing_tablets\t47\ntablet_sched_disable_balance\ttrue\ntablet_sched_disable_colocate_balance\tfalse\n' > "$CASE_DIR/runtime-$host"
        fi
        cp "$CASE_DIR/runtime-$host" "$CASE_DIR/original-runtime-$host"
    done
    for host in 127.0.0.1 127.000.000.001 127.0.0.3; do echo 3.5.21 > "$CASE_DIR/version-$host"; done
}
configure_http() { printf '%s\n%s\n' "$FAIL_RESTORE" "$HTTP_CASE" > "$CASE_DIR/http-control"; }
run() { configure_http; STARROCKS_CONFIG_DIR="$CASE_DIR/${PROFILE:-profile-a}" bash "$work/repo/downgrade/downgrade.sh" "${1:-all}" > "$CASE_DIR/output" 2>&1 || { local rc=$?; cat "$CASE_DIR/output" >&2; return "$rc"; }; }
reject() { if run "$@"; then echo 'Expected failure' >&2; exit 1; fi; }
restored() {
    local host
    for host in 127.0.0.1 127.000.000.001; do
        cmp "$CASE_DIR/original-$host" "$CASE_DIR/hosts/$host/fe/conf/fe.conf"
        cmp "$CASE_DIR/original-runtime-$host" "$CASE_DIR/runtime-$host"
        [[ $(stat -c %a "$CASE_DIR/hosts/$host/fe/conf/fe.conf") == 640 ]]
        [[ -f $CASE_DIR/hosts/$host/fe/conf/.downgrade-scheduling/complete ]]
    done
}
frozen() {
    local host state key value
    for host in 127.0.0.1 127.000.000.001; do
        state="$CASE_DIR/hosts/$host/fe/conf/.downgrade-scheduling"
        [[ $(stat -c %a "$state") == 700 && ! -e $state/complete ]]
        for key in identity original.conf expected.conf runtime mode; do [[ $(stat -c %a "$state/$key") == 600 ]]; done
        cmp "$CASE_DIR/original-$host" "$state/original.conf"
        for key in tablet_sched_max_scheduling_tablets tablet_sched_max_balancing_tablets tablet_sched_disable_balance tablet_sched_disable_colocate_balance; do
            value=true; [[ $key != *_tablets ]] || value=0
            [[ $(awk -F '\t' -v k="$key" '$1==k {print $2}' "$CASE_DIR/runtime-$host") == "$value" ]]
            grep -Fxq "$key = $value" "$CASE_DIR/hosts/$host/fe/conf/fe.conf"
        done
    done
}
setup success
run
restored
first_set=$(awk '/^set / {print NR;exit}' "$CASE_DIR/events")
first_capture=$(awk '/^capture / {print NR;exit}' "$CASE_DIR/events")
last_version=$(awk '/^version-query / {last=NR} END {print last}' "$CASE_DIR/events")
[[ $last_version -lt $first_capture ]]
[[ $(grep -c '^version-query fe$' "$CASE_DIR/events") == 4 ]]
[[ $(grep -c '^version-query be$' "$CASE_DIR/events") == 1 ]]
for host in 127.0.0.1 127.000.000.001; do
    for key in tablet_sched_max_scheduling_tablets tablet_sched_max_balancing_tablets tablet_sched_disable_balance tablet_sched_disable_colocate_balance; do
        read_line=$(awk -v e="read $host $key" '$0==e {print NR;exit}' "$CASE_DIR/events")
        [[ $read_line -lt $first_set ]]
    done
done
[[ $(awk '/^restart / {n++} END {print n}' "$CASE_DIR/events") == 2 ]]
! grep -q 'private fixture' "$CASE_DIR/output"
# Keep the snapshot global after prepare returns, and clear stale keys on reentry.
# Run in the same selected Bash as the coordinator (including Bash 4.2).
bash -euo pipefail -s -- "$work/repo" <<'SHGLOBAL'
    source "$1/scripts/log.sh"
    source "$1/scripts/common.sh"
    read_config
    for attempt in 1 2; do
        downgrade_scheduling_original[stale]=obsolete
        downgrade_scheduling_prepare
        [[ ${downgrade_scheduling_original[stale]+present} != present ]]
        [[ ${#downgrade_scheduling_original[@]} == 8 ]]
        for host in "${downgrade_fe_hosts[@]}"; do
            while IFS=$'\t' read -r key value; do
                [[ ${downgrade_scheduling_original[$host:$key]} == "$value" ]]
            done < "$CASE_DIR/original-runtime-$host"
        done
    done
SHGLOBAL
ok 'all-FE capture precedes SET; restart remains frozen; exact custom conf, modes and per-FE runtime restored'
for phase in FE BE; do
    setup "failure-$phase"
    export "FAIL_$phase=1"
    reject
    frozen
    export "FAIL_$phase=0" PROFILE=profile-b
    run resume
    restored
    unset PROFILE
    ok "$phase partial failure retains private state; cross-profile resume restores original values"
done
setup capture
export FAIL_CAPTURE=127.0.0.1:tablet_sched_disable_balance
reject
! grep -q '^set\|^restart' "$CASE_DIR/events"
for host in 127.0.0.1 127.000.000.001; do cmp "$CASE_DIR/original-$host" "$CASE_DIR/hosts/$host/fe/conf/fe.conf"; done
export FAIL_CAPTURE=''
run resume
restored
ok 'incomplete capture performs no SET/conf edit/restart; retry preserves earlier snapshot'
setup restore
export FAIL_RESTORE=1
reject
frozen
export FAIL_RESTORE=0
run resume
restored
ok 'restore failure is nonzero and re-freezes; subsequent resume restores precisely'
setup health
export FAIL_HEALTH=127.0.0.3
reject
frozen
ok 'target Alive health failure prevents restoration'
setup mismatch
export FAIL_BE=1
reject
frozen
export TARGET=3.3.22 FAIL_BE=0
before=$(wc -l < "$CASE_DIR/events")
reject
! tail -n +$((before+1)) "$CASE_DIR/events" | grep -q '^set\|^restart'
frozen
ok 'different target cannot overwrite active state'
setup symlink
ln -s "$CASE_DIR" "$CASE_DIR/hosts/127.000.000.001/fe/conf/.downgrade-scheduling"
reject
! grep -q '^set\|^restart' "$CASE_DIR/events"
ok 'symlink state rejected before edits or SET'
setup sequential
run
export TARGET=3.3.22
run
restored
for host in 127.0.0.1 127.000.000.001; do
    archives=("$CASE_DIR/hosts/$host/fe/conf/.downgrade-scheduling.completed."*)
    [[ -d ${archives[0]} ]]
done
ok 'adjacent next target archives completed private state and captures fresh originals'
setup persist
export FAIL_PERSIST=1
reject
frozen
! grep -q '^restart' "$CASE_DIR/events"
ok 'persistent freeze failure prevents downgrade; EXIT retries freeze and retains originals'
setup signal
export SIGNAL_FE=1
reject
frozen
ok 'TERM exits nonzero with scheduling frozen and recovery state retained'
setup unsafe-mode
export FAIL_BE=1
reject
chmod 755 "$CASE_DIR/hosts/127.000.000.001/fe/conf/.downgrade-scheduling"
before=$(wc -l < "$CASE_DIR/events")
reject resume
! tail -n +$((before+1)) "$CASE_DIR/events" | grep -q '^set\|^restart'
ok 'unsafe state mode rejected before SET or restart'
setup foreign-identity
export FAIL_BE=1
reject
printf 'wrong-instance\n' > "$CASE_DIR/hosts/127.000.000.001/fe/conf/.downgrade-scheduling/identity"
before=$(wc -l < "$CASE_DIR/events")
reject resume
! tail -n +$((before+1)) "$CASE_DIR/events" | grep -q '^set\|^restart'
ok 'wrong instance identity cannot supply a restoration snapshot'
setup conf-restore
export FAIL_CONF_RESTORE=1
reject
frozen
export FAIL_CONF_RESTORE=0
run resume
restored
ok 'conf restoration failure exits nonzero, re-freezes and keeps recoverable originals'
setup uncovered-backend
export EXTRA_BE=1
reject
! grep -q '^set\|^restart' "$CASE_DIR/events"
ok 'configured BE set must cover live cluster before any scheduling edits'
assert_no_state_or_edit() {
    local host
    ! grep -q '^capture\|^freeze\|^restore\|^set\|^restart' "$CASE_DIR/events"
    for host in 127.0.0.1 127.000.000.001; do
        [[ ! -e $CASE_DIR/hosts/$host/fe/conf/.downgrade-scheduling ]]
        cmp -s "$CASE_DIR/original-$host" "$CASE_DIR/hosts/$host/fe/conf/fe.conf"
    done
}
for target in 3.4.5 3.3.22 3.5.1; do
    setup "invalid-$target"
    export TARGET=$target
    reject
    assert_no_state_or_edit
    ok "real common policy rejects 3.5.21 -> $target before capture/freeze"
done
for host in 127.0.0.1 127.0.0.3; do
    setup "invalid-node-$host"
    echo 3.3.22 > "$CASE_DIR/version-$host"
    reject
    assert_no_state_or_edit
    ok "later node $host version rejection precedes all capture/freeze"
done
setup already-target-health
export FAIL_HEALTH=127.0.0.3
echo 3.4.10 > "$CASE_DIR/version-127.0.0.3"
reject
assert_no_state_or_edit
ok 'already-target node must pass health before capture/freeze'
setup build-version
for host in 127.0.0.1 127.000.000.001 127.0.0.3; do echo 3.5.21-build-id > "$CASE_DIR/version-$host"; done
run
restored
ok 'real version parser accepts build suffix and checks normalized downgrade policy'
setup modified-resume
export FAIL_BE=1
reject
frozen
printf '\nJAVA_OPTS = private-user-edit\n' >> "$CASE_DIR/hosts/127.000.000.001/fe/conf/fe.conf"
cp "$CASE_DIR/hosts/127.000.000.001/fe/conf/fe.conf" "$CASE_DIR/user-edit.conf"
export FAIL_BE=0
before=$(wc -l < "$CASE_DIR/events")
reject resume
cmp -s "$CASE_DIR/user-edit.conf" "$CASE_DIR/hosts/127.000.000.001/fe/conf/fe.conf"
! tail -n +$((before+1)) "$CASE_DIR/events" | grep -q '^restart'
! grep -q 'private-user-edit\|private fixture' "$CASE_DIR/output"
for host in 127.0.0.1 127.000.000.001; do
    cmp -s "$CASE_DIR/original-$host" "$CASE_DIR/hosts/$host/fe/conf/.downgrade-scheduling/original.conf"
    [[ ! -e $CASE_DIR/hosts/$host/fe/conf/.downgrade-scheduling/complete ]]
done
ok 'resume refuses unrelated JAVA_OPTS edit, keeps user bytes and private originals; no conf disclosure'
setup modified-restore
export EDIT_DURING_BE=1
reject
cmp -s "$CASE_DIR/user-edit.conf" "$CASE_DIR/hosts/127.000.000.001/fe/conf/fe.conf"
! grep -q '^restore' "$CASE_DIR/events"
! grep -q 'private-user-edit\|private fixture' "$CASE_DIR/output"
for host in 127.0.0.1 127.000.000.001; do
    cmp -s "$CASE_DIR/original-$host" "$CASE_DIR/hosts/$host/fe/conf/.downgrade-scheduling/original.conf"
    [[ ! -e $CASE_DIR/hosts/$host/fe/conf/.downgrade-scheduling/complete ]]
done
ok 'restore batch precheck rejects user edit before restoring any node; EXIT also preserves edit'
run_client() {
    configure_http
    bash -c 'source "$1/scripts/log.sh"; source "$1/scripts/common.sh"; read_config; downgrade_scheduling_set_local "$2" "$3" "$4"' _ "$work/repo" "$1" "$2" "$3" > "$CASE_DIR/output" 2>&1
}
setup http-local
# The production setter changes one node; untouched follower still has its original.
run_client 127.0.0.1 tablet_sched_max_scheduling_tablets 999
[[ $(awk -F '\t' '$1=="tablet_sched_max_scheduling_tablets" {print $2}' "$CASE_DIR/runtime-127.0.0.1") == 999 ]]
cmp -s "$CASE_DIR/original-runtime-127.000.000.001" "$CASE_DIR/runtime-127.000.000.001"
! grep -q 'fixture-password-secret' "$CASE_DIR/output"
ok 'real HTTP client changes only addressed FE with environment authentication and local readback'
for mode in unauthorized redirect malformed err wrong-value false-success; do
    setup "http-$mode"
    export HTTP_CASE=$mode
    if run_client 127.0.0.1 tablet_sched_max_scheduling_tablets 999; then echo "Expected $mode rejection" >&2; exit 1; fi
    [[ $(grep -c '^http ' "$CASE_DIR/events") == 1 ]]
    for host in 127.0.0.1 127.000.000.001; do cmp -s "$CASE_DIR/original-runtime-$host" "$CASE_DIR/runtime-$host"; done
    ! grep -q 'fixture-password-secret\|private fixture' "$CASE_DIR/output"
    ok "HTTP $mode rejected; no redirect follow or credential/body disclosure"
done
setup http-failure-wrapper
export HTTP_CASE=unauthorized
reject
! grep -q '^restart' "$CASE_DIR/events"
for host in 127.0.0.1 127.000.000.001; do
    [[ -d $CASE_DIR/hosts/$host/fe/conf/.downgrade-scheduling ]]
    cmp -s "$CASE_DIR/original-$host" "$CASE_DIR/hosts/$host/fe/conf/.downgrade-scheduling/original.conf"
done
ok 'local API failure aborts downgrade and preserves private recovery state'
# Persist first, freeze every online FE, then recover the ledger-owned dead FE.
setup offline-ledger
export FAIL_BE=1
reject
frozen
export FAIL_BE=0 RECOVERABLE_FE=127.000.000.001
echo 3.4.10 > "$CASE_DIR/version-127.000.000.001"
touch "$CASE_DIR/dead-127.000.000.001"
run resume
restored
ok 'target-version dead FE with ledger is recovered only after disk and online runtime freeze'
setup offline-no-ledger
export FAIL_BE=1
reject
export FAIL_BE=0
touch "$CASE_DIR/dead-127.000.000.001"
: > "$CASE_DIR/events"
reject resume
! grep -q '^recovery-after-freeze' "$CASE_DIR/events"
ok 'dead FE without ledger cannot bypass HTTP failure or reach recovery'
setup offline-source-no-ledger
touch "$CASE_DIR/dead-127.000.000.001"
reject
! grep -q '^recovery-after-freeze\|^restart\|^set ' "$CASE_DIR/events"
ok 'source-version offline node without ledger is rejected before capture or recovery'
setup alive-api-failure-ledger
export FAIL_BE=1
reject
export FAIL_BE=0 RECOVERABLE_FE=127.000.000.001 HTTP_CASE=err
: > "$CASE_DIR/events"
reject resume
! grep -q '^recovery-after-freeze' "$CASE_DIR/events"
ok 'Alive FE with ledger and failed API remains blocking'
setup config-stack
export FAIL_BE=1
reject
frozen
for host in 127.0.0.1 127.000.000.001; do
    grep -Fxq 'label_keep_max_num = 20000' "$CASE_DIR/hosts/$host/fe/conf/fe.conf"
    grep -Fxq 'enable_statistic_collect = false' "$CASE_DIR/hosts/$host/fe/conf/fe.conf"
    grep -Fxq 'statistic_collect_interval_sec = 86400' "$CASE_DIR/hosts/$host/fe/conf/fe.conf"
done
export FAIL_BE=0
run resume
restored
ok 'persistent label retention and temporary statistics parameters survive freeze, restart and restoration'
echo "$passed scheduling checks passed (isolated fixtures only)"
