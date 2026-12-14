#!/bin/bash
# Bash 4+; real entry points, local fixture packages, no network or credentials.
set -euo pipefail
export COPYFILE_DISABLE=1
if (( BASH_VERSINFO[0] < 4 )); then
    echo 'Run this test with Bash 4 or later.' >&2
    exit 1
fi
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/repo/downgrade" "$work/repo/scripts" "$work/bin"
cp "$ROOT"/downgrade/{downgrade.sh,downgrade_fe.sh,downgrade_be.sh} "$work/repo/downgrade/"
ln -s "$BASH" "$work/bin/bash"
export PATH="$work/bin:$PATH"
if [[ $(uname -s) == Darwin ]]; then
    cat > "$work/bin/stat" <<'STAT'
#!/usr/bin/env python3
import os,sys
s=os.stat(sys.argv[3])
print(s.st_uid if sys.argv[2]=='%u' else format(s.st_mode & 0o7777,'o'))
STAT
    cat > "$work/bin/mv" <<'MV'
#!/usr/bin/env python3
import os,sys
args=sys.argv[1:]
if args[0]=='-T': args=args[1:]
assert len(args)==2
os.rename(*args)
MV
    chmod +x "$work/bin/stat" "$work/bin/mv"
fi
cat > "$work/repo/scripts/log.sh" <<'MOCK'
log_info() { :; }
log_error() { printf '%s\n' "$*" >&2; }
MOCK
cp "$ROOT/scripts/common.sh" "$work/repo/scripts/common.sh"
cat >> "$work/repo/scripts/common.sh" <<'MOCK'
# Reproduce common's SCRIPT_DIR clobber; do not source real config or credentials.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
event() {
    printf '%s\n' "$*" >> "$CASE_DIR/events"
    [[ $* != "${FAIL_EVENT:-}" ]]
}
read_config() {
    leader=configured-seed
    backend=b1,b2
    downgrade_version=$TARGET_VERSION
    upgrade_version=9.9.9
    package_path=$CASE_DIR/packages
    install_path=$CASE_DIR/install
}
read_fe_config() { :; }
read_be_config() { :; }
get_fe_ip() {
    event discover || return 1
    leader_ip=actual-leader
    fe_ip=(f1 f2 actual-leader)
    if [[ ${CHANGE_LEADER:-0} == 1 && -f $CASE_DIR/fe-f1.alive && $(cat "$CASE_DIR/fe-f1.version") == "$TARGET_VERSION" ]]; then
        leader_ip=f2
        fe_ip=(f1 actual-leader f2)
    fi
    if [[ ${CHANGE_TOPOLOGY:-0} == 1 && $(cat "$CASE_DIR/fe-f1.version") == "$TARGET_VERSION" ]]; then fe_ip+=(unknown-fe); fi
}
create_image_file() {
    [[ $leader == "$leader_ip" ]] || return 1
    event image
}
download_package() {
    [[ $1 == "$TARGET_VERSION" && $package_filename == "StarRocks-${TARGET_VERSION}-centos-amd64.tar.gz" ]] || return 1
    [[ $package_filepath == "$CASE_DIR/packages/$package_filename" && -f $package_filepath ]] || return 1
    event "download $1"
}
get_current_version() {
    event "version $2 $1" || return 1
    cat "$CASE_DIR/$2-$1.version"
}
check_downgrade_version() {
    event "validate $1 $2" || return 1
    # Model the common gate contract; official patch-floor policy belongs to common.
    [[ ! ( $1 == 3.5.* && $2 =~ ^3\.4\.[0-5]$ ) ]] || return 1
    [[ $1 == "$SOURCE_VERSION" && $2 == "$TARGET_VERSION" ]]
}
distribute_install_file() { event "distribute $service $1"; }
stop_service() { event "stop $2 $1" || return 1; echo dead > "$CASE_DIR/$2-$1.alive"; }
remote_exec() {
    local host=$1 command=$2
    if [[ $command == *'test "$phase" = switching; verify_payload;'* ]]; then
        event "replace $service $host" || return 1
    fi
    printf '%s\n' "$command" >> "$CASE_DIR/commands"
    command=${command//"$install_path"/"$CASE_DIR/hosts/$host"}
    if [[ ${FAIL_MID_INSTALL:-0} == 1 && $host == f1 && $command == *'test "$phase" = switching; verify_payload;'* ]]; then
        command=${command//'mv "$replacement/$part" "$base/$part";'/'if test "$part" = lib; then exit 1; fi; mv "$replacement/$part" "$base/$part";'}
    fi
    if [[ ${FAIL_ACTIVATION:-0} == 1 && $host == f1 && $command == *'set_phase switching'* ]]; then
        command=${command//'cp -RP "$state/payload/." "$replacement/";'/'false;'}
    fi
    bash -euo pipefail -c "$command"
}

start_service() {
    event "start $2 $1" || return 1
    printf '%s\n' "$TARGET_VERSION" > "$CASE_DIR/$2-$1.version"
    echo alive > "$CASE_DIR/$2-$1.alive"
}
check_service_status() {
    event "health $2 $1" || return 1
    [[ $(cat "$CASE_DIR/$2-$1.version") == "$expected_version" && $(cat "$CASE_DIR/$2-$1.alive") == alive ]]
}
pause_be_scheduling() {
    [[ $leader == "$leader_ip" ]] || return 1
    event pause || return 1
    trap 'restore_be_scheduling' EXIT
}
restore_be_scheduling() { event restore; }
mysql_command_exec() { event sql; }
downgrade_scheduling_prepare() {
    get_fe_ip || return 1
    leader=$leader_ip
    local host service version expected_version=$downgrade_version
    for service in fe be; do
        if [[ $service == fe ]]; then hosts=("${fe_ip[@]}"); else IFS=',' read -ra hosts <<< "$backend"; fi
        for host in "${hosts[@]}"; do
            version=$(get_current_version "$host" "$service") || return 1
            if [[ $version == "$downgrade_version" ]]; then
                if [[ $(downgrade_node_remote "$host" "$service" status) != pending ]]; then check_service_status "$host" "$service" || return 1; fi
            else check_downgrade_version "$version" "$downgrade_version" || return 1; fi
        done
    done
    event full-cluster-capture
}
downgrade_scheduling_freeze() { event full-cluster-freeze; }
downgrade_scheduling_restore() { event full-cluster-restore; }
downgrade_scheduling_failed() { event full-cluster-retained; return "$1"; }
MOCK
passed=0
ok() { passed=$((passed+1)); printf 'PASS %s\n' "$1"; }
setup_case() {
    export CASE_DIR="$work/case-$1" SOURCE_VERSION=$2 TARGET_VERSION=$3 FAIL_EVENT=''
    mkdir -p "$CASE_DIR/packages" "$CASE_DIR/source/StarRocks-$TARGET_VERSION-centos-amd64"
    : > "$CASE_DIR/events"
    local service host component
    for service in fe be; do
        for component in bin lib; do
            mkdir -p "$CASE_DIR/source/StarRocks-$TARGET_VERSION-centos-amd64/$service/$component"
            printf '%s\n' "$TARGET_VERSION" > "$CASE_DIR/source/StarRocks-$TARGET_VERSION-centos-amd64/$service/$component/new"
        done
        for action in start stop; do
            printf '#!/bin/bash\ntrue\n' > "$CASE_DIR/source/StarRocks-$TARGET_VERSION-centos-amd64/$service/bin/${action}_${service}.sh"
            chmod +x "$CASE_DIR/source/StarRocks-$TARGET_VERSION-centos-amd64/$service/bin/${action}_${service}.sh"
        done
    done
    mkdir -p "$CASE_DIR/source/StarRocks-$TARGET_VERSION-centos-amd64/fe/spark-dpp"
    echo new > "$CASE_DIR/source/StarRocks-$TARGET_VERSION-centos-amd64/fe/spark-dpp/new"
    echo jar-fixture > "$CASE_DIR/source/StarRocks-$TARGET_VERSION-centos-amd64/fe/lib/starrocks-fe.jar"
    printf '#!/bin/bash\ntrue\n' > "$CASE_DIR/source/StarRocks-$TARGET_VERSION-centos-amd64/be/lib/starrocks_be"
    chmod +x "$CASE_DIR/source/StarRocks-$TARGET_VERSION-centos-amd64/be/lib/starrocks_be"
    tar czf "$CASE_DIR/packages/StarRocks-$TARGET_VERSION-centos-amd64.tar.gz" -C "$CASE_DIR/source" "StarRocks-$TARGET_VERSION-centos-amd64"
    for host in f1 f2 actual-leader b1 b2; do
        if [[ $host == b* ]]; then service=be; else service=fe; fi
        printf '%s\n' "$SOURCE_VERSION" > "$CASE_DIR/$service-$host.version"
        echo alive > "$CASE_DIR/$service-$host.alive"
        for component in bin lib spark-dpp; do
            [[ $service == fe || $component != spark-dpp ]] || continue
            mkdir -p "$CASE_DIR/hosts/$host/$service/$component" "$CASE_DIR/hosts/$host/$service/${component}_old"
            echo active > "$CASE_DIR/hosts/$host/$service/$component/sentinel"
            echo historical > "$CASE_DIR/hosts/$host/$service/${component}_old/sentinel"
        done
    done
}
run_entry() { local rc=0; bash "$work/repo/downgrade/$1" "${2:-all}" > "$CASE_DIR/output" 2>&1 || rc=$?; if (( rc )); then cat "$CASE_DIR/output" >&2; fi; return "$rc"; }
reject_entry() {
    if run_entry "$@"; then cat "$CASE_DIR/output" >&2; echo 'Expected failure' >&2; exit 1; fi
}
assert_before() {
    local first second
    first=$(awk -v event="$1" '$0==event {print NR; exit}' "$CASE_DIR/events")
    second=$(awk -v event="$2" '$0==event {print NR; exit}' "$CASE_DIR/events")
    [[ -n $first && -n $second && $first -lt $second ]]
}
assert_absent() { ! grep -Fxq "$1" "$CASE_DIR/events"; }
assert_backups() {
    local host service component file active
    for host in f1 f2 actual-leader b1 b2; do
        if [[ $host == b* ]]; then service=be; else service=fe; fi
        for component in bin lib spark-dpp; do
            [[ $service == fe || $component != spark-dpp ]] || continue
            [[ $(cat "$CASE_DIR/hosts/$host/$service/${component}_old/sentinel") == historical ]]
            [[ $(cat "$CASE_DIR/hosts/$host/$service/$component/new") == "$TARGET_VERSION" || $component == spark-dpp ]]
            active=0
            for file in "$CASE_DIR/hosts/$host/$service/${component}_"*/sentinel; do
                [[ $(cat "$file") != active ]] || active=$((active+1))
            done
            [[ $active == 1 ]]
        done
    done
    ! grep -Eq 'rm .*\b(bin|lib|spark-dpp)_\*' "$CASE_DIR/commands"
}
for route in first second; do
    if [[ $route == first ]]; then source_version=3.5.21; target_version=3.4.10; else source_version=3.4.10; target_version=3.3.22; fi
    setup_case "$route" "$source_version" "$target_version"
    run_entry downgrade.sh
    assert_before image 'stop fe f1'
    assert_before 'health fe f1' 'stop fe f2'
    assert_before 'health fe f2' 'stop fe actual-leader'
    assert_before 'health fe actual-leader' 'stop be b1'
    assert_before 'health be b1' 'stop be b2'
    assert_before discover pause
    assert_before 'health be b2' restore
    assert_backups
    ok "$source_version -> $target_version: real wrapper, target tar, FE/Leader/BE order and all old backups"
done
setup_case fe-only 3.5.21 3.4.10
run_entry downgrade.sh fe
assert_before image 'stop fe f1'
assert_absent 'stop be b1'
ok 'FE-only wrapper waits for image and never downgrades BE'
setup_case direct-fe 3.5.21 3.4.10
run_entry downgrade_fe.sh
assert_before image 'stop fe f1'
ok 'direct FE entry also creates the image'
setup_case be-only 3.5.21 3.4.10
for host in f1 f2 actual-leader; do echo 3.4.10 > "$CASE_DIR/fe-$host.version"; done
run_entry downgrade.sh be
assert_before discover pause
assert_before 'health fe actual-leader' pause
assert_absent image
assert_absent 'stop fe f1'
ok 'BE-only wrapper discovers real Leader and verifies FEs before pause'
setup_case be-too-early 3.5.21 3.4.10
reject_entry downgrade_be.sh
assert_absent pause
assert_absent 'stop be b1'
ok 'standalone BE entry refuses to run before FEs reach target'
for failure in discover image 'download 3.4.10' 'version fe f1' 'validate 3.5.21 3.4.10' 'distribute fe f1' 'stop fe f1' 'replace fe f1' 'start fe f1' 'health fe f1'; do
    setup_case "fe-failure-$passed" 3.5.21 3.4.10
    export FAIL_EVENT=$failure
    reject_entry downgrade.sh
    assert_absent 'stop fe f2'
    assert_absent 'stop be b1'
    ok "$failure failure stops later FE and all BE work"
done
for failure in pause 'distribute be b1' 'stop be b1' 'replace be b1' 'start be b1' 'health be b1'; do
    setup_case "be-failure-$passed" 3.5.21 3.4.10
    for host in f1 f2 actual-leader; do echo 3.4.10 > "$CASE_DIR/fe-$host.version"; done
    export FAIL_EVENT=$failure
    reject_entry downgrade_be.sh
    assert_absent 'stop be b2'
    ok "$failure failure stops subsequent BE work"
done
for patch in 0 1 2 3 4 5; do
    setup_case "blocked-$patch" 3.5.21 "3.4.$patch"
    reject_entry downgrade.sh
    assert_absent image
    assert_absent 'stop fe f1'
    assert_absent 'stop be b1'
    ok "common gate rejection for 3.5.21 -> 3.4.$patch stops the real wrapper before mutations"
done
setup_case later-fe-rejected 3.5.21 3.4.10
echo 3.3.22 > "$CASE_DIR/fe-f2.version"
reject_entry downgrade.sh
assert_absent image
assert_absent 'stop fe f1'
ok 'all FE versions are validated before any node is touched'
setup_case later-be-rejected 3.5.21 3.4.10
for host in f1 f2 actual-leader; do echo 3.4.10 > "$CASE_DIR/fe-$host.version"; done
echo 3.3.22 > "$CASE_DIR/be-b2.version"
reject_entry downgrade_be.sh
assert_absent pause
assert_absent 'stop be b1'
ok 'all BE versions are validated before scheduling changes'
setup_case missing-fe-payload 3.5.21 3.4.10
rm -rf "$CASE_DIR/source/StarRocks-$TARGET_VERSION-centos-amd64/fe/spark-dpp"
tar czf "$CASE_DIR/packages/StarRocks-$TARGET_VERSION-centos-amd64.tar.gz" -C "$CASE_DIR/source" "StarRocks-$TARGET_VERSION-centos-amd64"
reject_entry downgrade.sh
assert_absent 'start fe f1'
assert_absent 'stop fe f2'
assert_absent 'stop be b1'
[[ $(cat "$CASE_DIR/hosts/f1/fe/bin_old/sentinel") == historical ]]
assert_absent 'stop fe f1'
[[ $(cat "$CASE_DIR/hosts/f1/fe/bin/sentinel") == active ]]
ok 'missing FE payload is rejected before stopping or moving active programs'

setup_case invalid-mode 3.5.21 3.4.10
reject_entry downgrade.sh invalid
[[ ! -s $CASE_DIR/events ]]
ok 'invalid wrapper mode has no common operations'

setup_case resume-fe 3.5.21 3.4.10
echo 3.4.10 > "$CASE_DIR/fe-f1.version"
run_entry downgrade.sh
assert_absent 'stop fe f1'
assert_before 'health fe f1' 'stop fe f2'
assert_before 'health fe actual-leader' 'stop be b1'
ok 'resume verifies an already-downgraded FE and continues without replacing it'

setup_case resume-be 3.5.21 3.4.10
for host in f1 f2 actual-leader; do echo 3.4.10 > "$CASE_DIR/fe-$host.version"; done
echo 3.4.10 > "$CASE_DIR/be-b1.version"
run_entry downgrade_be.sh
assert_absent 'stop be b1'
assert_before 'health be b1' 'stop be b2'
ok 'resume verifies an already-downgraded BE and continues without replacing it'

for program in fe/lib/starrocks-fe.jar be/lib/starrocks_be; do
    setup_case "missing-program-$passed" 3.5.21 3.4.10
    rm "$CASE_DIR/source/StarRocks-$TARGET_VERSION-centos-amd64/$program"
    tar czf "$CASE_DIR/packages/StarRocks-$TARGET_VERSION-centos-amd64.tar.gz" -C "$CASE_DIR/source" "StarRocks-$TARGET_VERSION-centos-amd64"
    reject_entry downgrade.sh
    assert_absent 'stop fe f1'
    assert_absent 'stop be b1'
    ok "missing $program blocks the entire package before first FE stop"
done

setup_case sealed-extra-assets 3.5.21 3.4.10
mkdir -p "$CASE_DIR/source/StarRocks-$TARGET_VERSION-centos-amd64/fe/webroot/static" "$CASE_DIR/source/StarRocks-$TARGET_VERSION-centos-amd64/fe/conf"
echo static-asset > "$CASE_DIR/source/StarRocks-$TARGET_VERSION-centos-amd64/fe/webroot/static/extra.js"
echo packaged-default > "$CASE_DIR/source/StarRocks-$TARGET_VERSION-centos-amd64/fe/conf/fe.conf"
for h in f1 f2 actual-leader; do
    mkdir -p "$CASE_DIR/hosts/$h/fe/conf"
    echo preserved-config > "$CASE_DIR/hosts/$h/fe/conf/fe.conf"
done
tar czf "$CASE_DIR/packages/StarRocks-$TARGET_VERSION-centos-amd64.tar.gz" -C "$CASE_DIR/source" "StarRocks-$TARGET_VERSION-centos-amd64"
run_entry downgrade.sh
for h in f1 f2 actual-leader; do
    [[ $(cat "$CASE_DIR/hosts/$h/fe/conf/fe.conf") == preserved-config ]]
    [[ $(cat "$CASE_DIR/hosts/$h/fe/.downgrade-node/payload/webroot/static/extra.js") == static-asset ]]
done
assert_backups
ok 'complete sealed payload verifies extra webroot/config assets without activating packaged configuration'

# The official 3.4.10 BE archive contains an absolute leaf library link.
setup_case leaf-link 3.5.21 3.4.10
ln -s /nonexistent/build/path/libjemalloc.so.2 "$CASE_DIR/source/StarRocks-$TARGET_VERSION-centos-amd64/be/lib/libjemalloc.so"
tar czf "$CASE_DIR/packages/StarRocks-$TARGET_VERSION-centos-amd64.tar.gz" -C "$CASE_DIR/source" "StarRocks-$TARGET_VERSION-centos-amd64"
run_entry downgrade.sh
[[ -L $CASE_DIR/hosts/b1/be/lib/libjemalloc.so ]]
ok 'valid absolute leaf library symlink is retained without writing through it'
setup_case symlink-traversal 3.5.21 3.4.10
python3 - "$CASE_DIR/packages/StarRocks-$TARGET_VERSION-centos-amd64.tar.gz" <<'PYBAD'
import io,sys,tarfile
root='StarRocks-3.4.10-centos-amd64'
with tarfile.open(sys.argv[1],'w:gz') as a:
    m=tarfile.TarInfo(root+'/fe/bin'); m.type=tarfile.SYMTYPE; m.linkname='/tmp'; a.addfile(m)
    m=tarfile.TarInfo(root+'/fe/bin/start_fe.sh'); m.size=5; m.mode=0o755; a.addfile(m,io.BytesIO(b'false'))
PYBAD
reject_entry downgrade.sh
assert_absent 'stop fe f1'
ok 'archive member beneath a symlink is rejected before extraction or stop'
setup_case pinned-package 3.5.21 3.4.10
export STARROCKS_DOWNGRADE_PACKAGE_SHA256=$(printf '%064d' 0)
reject_entry downgrade.sh
assert_absent 'stop fe f1'
export STARROCKS_DOWNGRADE_PACKAGE_SHA256=$(sha256sum "$CASE_DIR/packages/StarRocks-$TARGET_VERSION-centos-amd64.tar.gz" | awk '{print $1}')
run_entry downgrade.sh
unset STARROCKS_DOWNGRADE_PACKAGE_SHA256
ok 'trusted package SHA mismatch blocks stop; exact pinned target package passes'
# Real ledger recovery, not only already-Alive target-version skipping.
for fault in 'replace fe f1' 'start fe f1' 'health fe f1'; do
    setup_case "ledger-$passed" 3.5.21 3.4.10
    export FAIL_EVENT=$fault
    reject_entry downgrade.sh
    [[ $(cat "$CASE_DIR/hosts/f1/fe/.downgrade-node/phase") != complete ]]
    export FAIL_EVENT=''
    run_entry downgrade.sh resume
    [[ $(cat "$CASE_DIR/hosts/f1/fe/.downgrade-node/phase") == complete ]]
    assert_backups
    ok "$fault retains sealed payload and old programs; same-target resume completes"
done
setup_case mid-install 3.5.21 3.4.10
export FAIL_MID_INSTALL=1
reject_entry downgrade.sh
[[ ! -d $CASE_DIR/hosts/f1/fe/lib ]]
[[ $(cat "$CASE_DIR/hosts/f1/fe/.downgrade-node/phase") == switching ]]
export FAIL_MID_INSTALL=0
run_entry downgrade.sh resume
assert_backups
ok 'interruption between directory renames resumes complete target without losing original backup'
setup_case activation-copy-failure 3.5.21 3.4.10
export FAIL_ACTIVATION=1
reject_entry downgrade.sh
assert_absent 'stop fe f1'
[[ $(cat "$CASE_DIR/fe-f1.alive") == alive ]]
export FAIL_ACTIVATION=0
run_entry downgrade.sh resume
assert_backups
ok 'activation copy failure precedes stop; ledger can resume once preflight succeeds'
setup_case be-dead-ledger 3.5.21 3.4.10
export FAIL_EVENT='start be b1'
reject_entry downgrade.sh
[[ $(cat "$CASE_DIR/be-b1.alive") == dead ]]
export FAIL_EVENT=''
run_entry downgrade.sh resume
assert_backups
ok 'dead BE with installed target ledger is restarted and verified by same-target full resume'
setup_case corrupted-stage 3.5.21 3.4.10
export FAIL_EVENT='start fe f1'
reject_entry downgrade.sh
echo altered >> "$CASE_DIR/hosts/f1/fe/.downgrade-node/payload/bin/new"
export FAIL_EVENT=''
: > "$CASE_DIR/events"
reject_entry downgrade.sh resume
assert_absent 'start fe f1'
assert_absent 'stop fe f2'
ok 'corrupt sealed stage blocks automatic recovery and later nodes'
setup_case changed-leader 3.5.21 3.4.10
export CHANGE_LEADER=1
run_entry downgrade.sh
assert_before 'health fe actual-leader' 'stop fe f2'
unset CHANGE_LEADER
ok 'leader elected during the batch is deferred until the remaining follower is verified'
setup_case changed-topology 3.5.21 3.4.10
export CHANGE_TOPOLOGY=1
reject_entry downgrade.sh
assert_absent 'stop fe f2'
assert_absent 'distribute fe unknown-fe'
unset CHANGE_TOPOLOGY
ok 'FE membership change after freeze blocks before touching additional nodes'
setup_case changed-target-ledger 3.5.21 3.4.10
export FAIL_EVENT='start fe f1'
reject_entry downgrade.sh
export FAIL_EVENT='' TARGET_VERSION=3.3.22
reject_entry downgrade.sh resume
[[ $(cat "$CASE_DIR/hosts/f1/fe/.downgrade-node/identity") == *'|3.4.10|'* ]]
ok 'unfinished node ledger refuses a different target'

# Exercise the owning common function, not just the fixture's gate contract.
source "$ROOT/scripts/log.sh"
source "$ROOT/scripts/common.sh"
host=fixture
service=fe
for patch in 0 1 2 3 4 5; do
    if check_downgrade_version 3.5.21 "3.4.$patch"; then exit 1; fi
    ok "real common rejects 3.5.21 -> 3.4.$patch"
done
for patch in 0 1; do
    if check_downgrade_version 3.5.21 "3.5.$patch"; then exit 1; fi
    ok "real common rejects 3.5.21 -> 3.5.$patch"
done
for patch in 0 1 2 3 4 5 6 7 8; do
    if check_downgrade_version 3.4.10 "3.3.$patch"; then exit 1; fi
    ok "real common rejects 3.4.10 -> 3.3.$patch"
done
check_downgrade_version 3.5.21 3.4.10
check_downgrade_version 3.4.10 3.3.22
ok 'real common accepts both adjacent target versions'
if check_downgrade_version 3.5.21 3.3.22; then exit 1; fi
ok 'real common rejects skipping 3.4 during downgrade'
if check_downgrade_version 3.3.22 3.2.10; then exit 1; fi
check_downgrade_version 3.3.22 3.2.11
ok 'real common enforces the 3.3.9+ rollback floor'
if check_downgrade_version 3.5.21 '3.4.10;false'; then exit 1; fi
ok 'real common rejects malformed target versions before archive operations'
# Exercise actual cache distribution with local-only sudo/scp/SSH adapters.
(
    install_user=fixture
    package_path=$work/cache-local
    mkdir -p "$package_path" "$work/cache-remote"
    package_filepath=$package_path/target.tar.gz
    echo trusted-payload > "$package_filepath"
    remote_package=$work/cache-remote/target.tar.gz
    echo stale-cache > "$remote_package"
    remote_exec() {
        local command=$2
        command=${command//"$package_filepath"/"$remote_package"}
        command=${command//"$package_path"/"$work/cache-remote"}
        bash -euo pipefail -c "$command"
    }
    sudo() {
        [[ $1 != -u ]] || shift 2
        "$@"
    }
    scp() {
        local source=${@: -2:1} dest=${@: -1}
        dest=${dest#*:}
        dest=${dest//"$package_filepath"/"$remote_package"}
        if [[ ${FAIL_TRANSFER:-0} == 1 ]]; then echo corrupt > "$dest"; else cp "$source" "$dest"; fi
    }
    distribute_install_file fixture
    cmp "$package_filepath" "$remote_package"
    [[ ! -e $remote_package.part ]]
    echo stale-cache > "$remote_package"
    export FAIL_TRANSFER=1
    if distribute_install_file fixture; then exit 1; fi
    [[ $(cat "$remote_package") == stale-cache ]]
    export FAIL_TRANSFER=0
    distribute_install_file fixture
    cmp "$package_filepath" "$remote_package"
)
ok 'bad existing cache is repaired atomically; corrupt .part never replaces cache; retry succeeds'
printf '%s downgrade checks passed\n' "$passed"
