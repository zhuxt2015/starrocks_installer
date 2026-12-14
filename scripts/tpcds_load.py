#!/usr/bin/env python3
"""Controlled SF100/P100 generation and Stream Load; Python 3.6+.

Pilot: --children 1; continuation: --children 2-100, same checkpoint.
--generate-only needs no database credentials. --reuse-generated accepts existing
childNNN directories only with generation.json from this tool (exit_code=0,
child, argv, generator_sha256); all fields and hashes are rechecked. Never
re-run a child whose generation or upload outcome is unknown. Keep checkpoint
and receipts through both benchmark versions; never reload after downgrade.
"""
import argparse
import base64
import concurrent.futures
import fcntl
import hashlib
import http.client
import ipaddress
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlsplit

DATABASE = 'tpcds_bench_20261006'
MANIFEST_SHA = 'f6746599c6f7c87fae2c9b7a0e517c6343cebf63f37ddf9699eef475f83d7e07'
COLUMNS_SHA = '08a33fe16516451aee6056ae046c943835e924ba0f4045630fccbaeffc68e448'
CHUNKED = set('customer customer_address customer_demographics inventory catalog_sales catalog_returns store_sales store_returns web_sales web_returns'.split())
SMALL = set('call_center catalog_page date_dim household_demographics income_band item promotion reason ship_mode store time_dim warehouse web_page web_site'.split())
TABLES = CHUNKED | SMALL
MIN_FREE = 15 * 1024 ** 3


class Stop(Exception):
    pass


def require(ok, message):
    if not ok:
        raise Stop(message)


def sha(path):
    h = hashlib.sha256()
    with open(str(path), 'rb') as f:
        for block in iter(lambda: f.read(1024 * 1024), b''):
            h.update(block)
    return h.hexdigest()


def read_json(path):
    with open(str(path), encoding='utf-8') as f:
        return json.load(f)


def atomic_json(path, value):
    path = Path(path)
    fd, tmp = tempfile.mkstemp(prefix='.' + path.name, dir=str(path.parent))
    try:
        with os.fdopen(fd, 'w') as f:
            json.dump(value, f, sort_keys=True, indent=2)
            f.write('\n')
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, str(path))
        fd = os.open(str(path.parent), os.O_RDONLY)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def assets(root):
    require(sha(root / 'manifest.json') == MANIFEST_SHA, 'manifest hash mismatch')
    require(sha(root / 'stream_load_columns.json') == COLUMNS_SHA, 'columns hash mismatch')
    m = read_json(root / 'manifest.json')
    require((m['scale_factor'], m['templates'], m['query_count'], m['table_count']) == (100, 99, 103, 24), 'asset counts mismatch')
    columns = read_json(root / 'stream_load_columns.json')
    require(set(columns) == TABLES, 'expected exactly 24 table mappings')
    for table, spec in columns.items():
        names = spec['load_columns_in_source_order']
        require(len(names) == spec['field_count'], 'field mapping mismatch: ' + table)
        raw = ['raw_%03d' % i for i in range(1, len(names) + 1)]
        header = ','.join(raw + ["%s=nullif(%s,'')" % pair for pair in zip(names, raw)])
        require(header == spec['columns_header_empty_to_null'], 'NULL mapping mismatch')
    return columns


def children(text):
    try:
        parts = text.split('-')
        lo = int(parts[0])
        hi = int(parts[1]) if len(parts) == 2 else lo
        require(len(parts) <= 2 and 1 <= lo <= hi <= 100, 'children must be 1..100')
        return list(range(lo, hi + 1))
    except ValueError:
        raise Stop('invalid children range')


def tables_for(child):
    return sorted(TABLES if child == 1 else CHUNKED)


def filename(table, child):
    return '%s_%d_100.dat' % (table, child)


def validate_csv(path, fields):
    require(path.is_file() and not path.is_symlink(), 'CSV missing or symbolic link')
    h, rows, size = hashlib.sha256(), 0, 0
    with open(str(path), 'rb') as f:
        while True:
            line = f.readline(1024 * 1024 + 1)
            if not line:
                break
            require(len(line) <= 1024 * 1024 and line.endswith(b'\n'), 'oversized or unterminated CSV row')
            # Remove ONLY newline: TERMINATE N still retains a final empty field.
            require(len(line[:-1].split(b'|')) == fields, 'CSV field count mismatch: ' + path.name)
            require(b'\r' not in line and b'\x00' not in line, 'invalid CSV control byte')
            h.update(line)
            rows += 1
            size += len(line)
    require(rows > 0, 'empty CSV: ' + path.name)
    return {'rows': rows, 'bytes': size, 'sha256': h.hexdigest()}


def verify_unchanged_csv(path, expected):
    require(path.is_file() and not path.is_symlink(), 'CSV missing or symbolic link')
    h, rows, size = hashlib.sha256(), 0, 0
    with open(str(path), 'rb') as f:
        for block in iter(lambda: f.read(1024 * 1024), b''):
            h.update(block)
            rows += block.count(b'\n')
            size += len(block)
    actual = {'rows': rows, 'bytes': size, 'sha256': h.hexdigest()}
    # Exact bytes retain the field/control-byte checks from generation validation.
    require(actual == expected, 'CSV changed since generation validation: ' + path.name)
    return actual


def generation_argv(binary, directory, child):
    return [str(binary), '-SCALE', '100', '-PARALLEL', '100', '-CHILD', str(child), '-TERMINATE', 'N', '-DIR', str(directory)]


def generate(binary, root, child, columns, reuse):
    directory = root / ('child%03d' % child)
    receipt = directory / 'generation.json'
    argv = generation_argv(binary, directory, child)
    if directory.exists():
        require(reuse and not directory.is_symlink(), 'existing child directory requires --reuse-generated')
        r = read_json(receipt)
        require(r.get('exit_code') == 0 and r.get('child') == child and r.get('argv') == argv and r.get('generator_sha256') == sha(binary), 'unverified generation receipt')
    else:
        require(shutil.disk_usage(str(root)).free >= MIN_FREE, 'less than 15 GiB free before generation')
        directory.mkdir(mode=0o700)
        r = {'child': child, 'argv': argv, 'generator_sha256': sha(binary), 'exit_code': None}
        atomic_json(receipt, r)
        # DEVNULL prevents generator logs from consuming memory/disk or exposing data.
        try:
            with open(os.devnull, 'wb') as sink:
                result = subprocess.run(argv, cwd=str(binary.parent), stdout=sink, stderr=sink, timeout=300)
            r['exit_code'] = result.returncode
        except subprocess.TimeoutExpired:
            r['timed_out'] = True
            atomic_json(receipt, r)
            raise Stop('generation exceeded 300s: child %d' % child)
        atomic_json(receipt, r)
        require(r['exit_code'] == 0, 'generator failed: child %d' % child)
    expected = set(filename(t, child) for t in tables_for(child))
    if child == 1:
        expected.add('dbgen_version_1_100.dat')
    require(set(p.name for p in directory.iterdir()) == expected | {'generation.json'}, 'generation file set mismatch: child %d' % child)
    result = {t: validate_csv(directory / filename(t, child), columns[t]['field_count']) for t in tables_for(child)}
    if child == 1:
        meta = directory / 'dbgen_version_1_100.dat'
        require(meta.is_file() and not meta.is_symlink(), 'invalid generation metadata')
        r['metadata_sha256'] = sha(meta)
    r['validated_files'] = result
    atomic_json(receipt, r)
    print('generated child=%d tables=%d rows=%d' % (child, len(result), sum(v['rows'] for v in result.values())), flush=True)
    return result


def connection_config(path):
    config = {}
    if path:
        info = os.lstat(path)
        require(stat.S_ISREG(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o600 and info.st_uid == os.getuid(), 'config must be owned regular 0600 file')
        config = read_json(path)
    for key in ('host', 'port', 'user', 'password', 'database', 'http_port'):
        env = 'TPCDS_' + key.upper()
        if env in os.environ:
            config[key] = os.environ[env]
    config.setdefault('port', 9030)
    config.setdefault('http_port', 8030)
    config.setdefault('database', DATABASE)
    config.setdefault('user', 'root')
    config.setdefault('password', '')
    require(config.get('host') and config['database'] == DATABASE, 'host required; database must be ' + DATABASE)
    for key in ('port', 'http_port'):
        config[key] = int(config[key])
        require(1 <= config[key] <= 65535, 'invalid port')
    return config


def allowed_hosts(text):
    hosts = text.split(',')
    require(len(hosts) == 3 and len(set(hosts)) == 3, 'supply three BE IPs')
    for host in hosts:
        require(str(ipaddress.IPv4Address(host)) == host, 'BE must be literal IPv4')
    require(set(h.rsplit('.', 1)[1] for h in hosts) == {'110', '111', '112'} and len(set(h.rsplit('.', 1)[0] for h in hosts)) == 1, 'only same-network 110/111/112 allowed')
    return set(hosts)


def redirect_target(location, hosts, path):
    u = urlsplit(location)
    require(u.scheme == 'http' and u.hostname in hosts and u.port == 8040 and u.path == path and not u.query and not u.fragment and not u.username and not u.password, 'unsafe FE redirect rejected')
    return u.hostname, u.port


def sanitized_receipt(body, label):
    # Preserve response evidence without ErrorURL, arbitrary messages or credentials.
    value = json.loads(body.decode('utf-8'))
    require(isinstance(value, dict), 'non-object Stream Load response')
    result = {'response_sha256': hashlib.sha256(body).hexdigest(), 'response_bytes': len(body)}
    known = ('Success', 'Publish Timeout', 'Fail', 'Label Already Exists')
    result['Status'] = value.get('Status') if value.get('Status') in known else 'unknown'
    result['Label'] = label if value.get('Label') == label else 'unexpected'
    for key in ('TxnId', 'NumberTotalRows', 'NumberLoadedRows', 'NumberFilteredRows', 'NumberUnselectedRows'):
        if type(value.get(key)) is int:
            result[key] = value[key]
    return result


def upload(config, hosts, table, path, label, columns, timeout, save_evidence):
    endpoint = '/api/%s/%s/_stream_load' % (DATABASE, table)
    auth = base64.b64encode(('%s:%s' % (config['user'], config['password'])).encode()).decode('ascii')
    headers = {'Authorization': 'Basic ' + auth, 'Expect': '100-continue', 'Content-Length': str(path.stat().st_size), 'label': label, 'format': 'csv', 'column_separator': '|', 'strict_mode': 'true', 'max_filter_ratio': '0', 'columns': columns, 'timeout': str(timeout)}
    # FE must redirect before receiving the body. No automatic redirect support.
    conn = http.client.HTTPConnection(config['host'], config['http_port'], timeout=timeout)
    try:
        conn.putrequest('PUT', endpoint)
        for key, value in headers.items():
            conn.putheader(key, value)
        conn.endheaders()
        response = conn.getresponse()
        save_evidence({'phase': 'FE', 'http_status': response.status})
        require(response.status == 307, 'FE did not return safe 307; upload not retried')
        host, port = redirect_target(response.getheader('Location', ''), hosts, endpoint)
    finally:
        conn.close()
    conn = http.client.HTTPConnection(host, port, timeout=timeout)
    try:
        conn.putrequest('PUT', endpoint)
        for key, value in headers.items():
            conn.putheader(key, value)
        conn.endheaders()
        with open(str(path), 'rb') as f:
            for block in iter(lambda: f.read(1024 * 1024), b''):
                conn.send(block)
        response = conn.getresponse()
        body = response.read(65537)
        save_evidence({'phase': 'BE', 'http_status': response.status, 'response_sha256': hashlib.sha256(body).hexdigest(), 'response_bytes': len(body), 'bounded': len(body) <= 65536})
        require(len(body) <= 65536, 'oversized Stream Load response')
        require(response.status == 200, 'unexpected BE HTTP status; preserve CSV')
        return sanitized_receipt(body, label)
    finally:
        conn.close()


def verify_receipt(receipt, label, rows):
    require(receipt.get('Label') == label and receipt.get('Status') in ('Success', 'Publish Timeout'), 'unknown/failed/AlreadyExists result; do not retry')
    for key, expected in [('NumberTotalRows', rows), ('NumberLoadedRows', rows), ('NumberFilteredRows', 0), ('NumberUnselectedRows', 0)]:
        require(type(receipt.get(key)) is int and receipt[key] == expected, 'Stream Load count mismatch: ' + key)
    txn = receipt.get('TxnId')
    require(type(txn) is int and txn > 0, 'missing verifiable original transaction')
    return txn


def visible(db, txn, label, timeout):
    deadline = time.monotonic() + timeout
    while True:
        with db.cursor() as cur:
            cur.execute('SHOW TRANSACTION FROM `%s` WHERE ID = %d' % (DATABASE, txn))
            row = cur.fetchone()
            names = [d[0].lower() for d in cur.description]
        require(row is not None, 'original transaction not found; preserve CSV')
        result = dict(zip(names, row))
        require(str(result.get('transactionid')) == str(txn) and result.get('label') == label, 'transaction identity mismatch')
        status = str(result.get('transactionstatus', '')).upper()
        if status == 'VISIBLE':
            return {'transaction_id': txn, 'label': label, 'status': status}
        require(status in ('PREPARE', 'PREPARED', 'COMMITTED') and time.monotonic() < deadline, 'transaction not VISIBLE; preserve CSV')
        time.sleep(min(2, max(0, deadline - time.monotonic())))


def sql_counts(db):
    counts = {}
    with db.cursor() as cur:
        cur.execute('SHOW TABLES')
        require(set(r[0] for r in cur.fetchall()) == TABLES, 'target must contain exactly the 24 existing TPCDS tables')
        for table in sorted(TABLES):
            cur.execute('SELECT COUNT(*) FROM `%s`' % table)
            counts[table] = int(cur.fetchone()[0])
    return counts


def label_for(child, table):
    return 'tpcds_bench_20261006_sf100_p100_c%03d_%s' % (child, table)


def reconcile(db, state, timeout):
    expected = {t: 0 for t in TABLES}
    for key, record in state['loads'].items():
        child, table = key.split(':')
        require(1 <= int(child) <= 100 and key == '%d:%s' % (int(child), table) and table in tables_for(int(child)), 'invalid checkpoint load identity')
        require(record['file'] == state['generated'][child][table], 'load and generation checkpoint mismatch')
        label = label_for(int(child), table)
        require(record.get('status') == 'visible', 'unresolved upload checkpoint; preserve CSV and investigate original transaction')
        txn = verify_receipt(record['receipt'], label, record['file']['rows'])
        visible(db, txn, label, timeout)
        expected[table] += record['file']['rows']
    actual = sql_counts(db)
    require(actual == expected, 'SQL counts differ from owned VISIBLE checkpoints; no writes permitted')
    return actual


def run(args):
    columns = assets(Path(args.assets).resolve())
    require(1 <= args.workers <= 2, 'workers must be 1 or 2')
    binary = Path(args.dsdgen).resolve()
    require(binary.is_file(), 'dsdgen binary missing')
    root = Path(args.data_root).absolute()
    require(not root.is_symlink(), 'data root cannot be symlink')
    root.mkdir(parents=True, exist_ok=True)
    root = root.resolve()
    checkpoint = Path(args.checkpoint).absolute()
    checkpoint.parent.mkdir(parents=True, exist_ok=True)
    require(not checkpoint.is_symlink(), 'checkpoint cannot be symlink')
    lock_fd = os.open(str(checkpoint) + '.lock', os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    with os.fdopen(lock_fd, 'w') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise Stop('checkpoint already in use')
        identity = {'format': 1, 'database': DATABASE, 'data_root': str(root), 'generator_sha256': sha(binary), 'manifest_sha256': MANIFEST_SHA, 'columns_sha256': COLUMNS_SHA}
        state = read_json(checkpoint) if checkpoint.exists() else dict(identity, generated={}, loads={})
        require(all(state.get(k) == v for k, v in identity.items()), 'checkpoint identity mismatch')
        db = None
        try:
            if not args.generate_only:
                config = connection_config(args.config)
                hosts = allowed_hosts(args.be_hosts or '')
                require(config['host'] in hosts, 'FE host must be one of allowed IPs')
                target = {'host': config['host'], 'port': config['port'], 'http_port': config['http_port']}
                require(state.get('target', target) == target, 'checkpoint target mismatch')
                state['target'] = target
                import pymysql
                db = pymysql.connect(host=config['host'], port=config['port'], user=config['user'], password=config['password'], database=DATABASE, autocommit=True, connect_timeout=15, read_timeout=args.load_timeout, write_timeout=args.load_timeout)
                # Pending receipt from a crash can be resolved, never retransmitted.
                for key, record in state['loads'].items():
                    if record.get('status') == 'pending' and 'receipt' in record:
                        child, table = key.split(':')
                        label = label_for(int(child), table)
                        txn = verify_receipt(record['receipt'], label, record['file']['rows'])
                        record['visibility'] = visible(db, txn, label, args.visible_timeout)
                        record['status'] = 'visible'
                        atomic_json(checkpoint, state)
                reconcile(db, state, args.visible_timeout)
                for child in range(1, min(args.children)):
                    require(all(state['loads'].get('%d:%s' % (child, table), {}).get('status') == 'visible' for table in tables_for(child)), 'continuation requires all earlier children VISIBLE in this checkpoint')
            atomic_json(checkpoint, state)
            todo = [c for c in args.children if str(c) not in state['generated']]
            # At most two in-flight children; stop submitting new work on failure.
            with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers) as pool:
                pending = {}
                iterator = iter(todo)
                for _ in range(args.workers):
                    c = next(iterator, None)
                    if c is not None:
                        pending[pool.submit(generate, binary, root, c, columns, args.reuse_generated)] = c
                while pending:
                    done, _ = concurrent.futures.wait(pending, return_when=concurrent.futures.FIRST_COMPLETED)
                    # Do not submit another child when any completed worker failed.
                    failure = next((f.exception() for f in done if f.exception() is not None), None)
                    if failure is not None:
                        for future in done:
                            if future.exception() is None:
                                state['generated'][str(pending[future])] = future.result()
                        atomic_json(checkpoint, state)
                        raise failure
                    for future in done:
                        c = pending.pop(future)
                        state['generated'][str(c)] = future.result()
                        atomic_json(checkpoint, state)
                        if db:
                            load_child(db, config, hosts, root, c, columns, state, checkpoint, args)
                        c = next(iterator, None)
                        if c is not None:
                            pending[pool.submit(generate, binary, root, c, columns, args.reuse_generated)] = c
            if db:
                for c in args.children:
                    load_child(db, config, hosts, root, c, columns, state, checkpoint, args)
                state['sql_counts'] = reconcile(db, state, args.visible_timeout)
                complete = set(state['generated']) == set(str(c) for c in range(1, 101)) and len(state['loads']) == 1014
                state['complete_sf100'] = complete
                atomic_json(checkpoint, state)
                require(max(args.children) != 100 or complete, 'CHILD100 reached but full SF100/1014 loads incomplete')
                print('verified 24 table SQL counts; complete_sf100=%s' % complete, flush=True)
        finally:
            if db:
                db.close()


def load_child(db, config, hosts, root, child, columns, state, checkpoint, args):
    files = state['generated'][str(child)]
    require(set(files) == set(tables_for(child)), 'checkpoint child file set incomplete')
    directory = root / ('child%03d' % child)
    require(directory.is_dir() and not directory.is_symlink(), 'invalid child directory')
    generation = read_json(directory / 'generation.json')
    require(generation.get('exit_code') == 0 and generation.get('child') == child and generation.get('validated_files') == files, 'generation receipt/checkpoint mismatch')
    expected = {'generation.json'}
    if child == 1:
        expected.add('dbgen_version_1_100.dat')
        meta = directory / 'dbgen_version_1_100.dat'
        require(not meta.is_symlink() and sha(meta) == generation.get('metadata_sha256'), 'metadata changed')
    # Validate the complete remaining child BEFORE its first upload or deletion.
    for table in tables_for(child):
        path = directory / filename(table, child)
        record = state['loads'].get('%d:%s' % (child, table))
        if path.exists():
            expected.add(path.name)
            verify_unchanged_csv(path, files[table])
        else:
            require(record and record.get('status') == 'visible' and record['file'] == files[table], 'missing unconfirmed child CSV')
    require(set(p.name for p in directory.iterdir()) == expected, 'child file set changed; no writes/deletions permitted')
    for table in tables_for(child):
        key = '%d:%s' % (child, table)
        path = root / ('child%03d' % child) / filename(table, child)
        record = state['loads'].get(key)
        if record:
            require(record['status'] == 'visible' and record['file'] == files[table], 'unresolved or mismatched load; no retransmit')
        else:
            require(shutil.disk_usage(str(root)).free >= MIN_FREE, 'less than 15 GiB free before load')
            verify_unchanged_csv(path, files[table])
            label = label_for(child, table)
            record = {'status': 'pending', 'label': label, 'file': files[table]}
            state['loads'][key] = record
            atomic_json(checkpoint, state)  # Before any network write.
            def save_evidence(value):
                record['http_evidence'] = value
                atomic_json(checkpoint, state)
            record['receipt'] = upload(config, hosts, table, path, label, columns[table]['columns_header_empty_to_null'], args.load_timeout, save_evidence)
            atomic_json(checkpoint, state)
            txn = verify_receipt(record['receipt'], label, files[table]['rows'])
            record['visibility'] = visible(db, txn, label, args.visible_timeout)
            record['status'] = 'visible'
            atomic_json(checkpoint, state)
            print('VISIBLE child=%d table=%s rows=%d label=%s sha256=%s' % (child, table, files[table]['rows'], label, files[table]['sha256']), flush=True)
        if path.exists():
            # Only exact owned bytes, with success receipt + live VISIBLE evidence.
            verify_unchanged_csv(path, record['file'])
            txn = verify_receipt(record['receipt'], record['label'], record['file']['rows'])
            visible(db, txn, record['label'], args.visible_timeout)
            path.unlink()
            record['csv_deleted'] = True
            atomic_json(checkpoint, state)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--assets', default=str(Path(__file__).resolve().parents[1] / '.cache/tpcds'))
    parser.add_argument('--dsdgen', required=True)
    parser.add_argument('--data-root', required=True)
    parser.add_argument('--checkpoint', required=True)
    parser.add_argument('--children', type=children, default=[1])
    parser.add_argument('--workers', type=int, default=2)
    parser.add_argument('--generate-only', action='store_true')
    parser.add_argument('--reuse-generated', action='store_true')
    parser.add_argument('--config')
    parser.add_argument('--be-hosts', help='explicit comma-separated same-network 110,111,112 IPs')
    parser.add_argument('--load-timeout', type=int, default=600)
    parser.add_argument('--visible-timeout', type=int, default=600)
    args = parser.parse_args()
    try:
        require(args.load_timeout > 0 and args.visible_timeout > 0, 'timeouts must be positive')
        run(args)
        return 0
    except Exception as exc:
        # Never print exception strings from HTTP/SQL/config with possible secrets.
        print('STOP: ' + (str(exc) if isinstance(exc, Stop) else type(exc).__name__) + '; preserve checkpoint/CSV, inspect original evidence', file=sys.stderr, flush=True)
        return 1


if __name__ == '__main__':
    sys.exit(main())
