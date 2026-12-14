#!/usr/bin/env python3
"""Frozen TPC-DS runner; Python 3.6+, PyMySQL only for live execution."""
import argparse
import base64
import datetime
import decimal
import hashlib
import json
import math
import os
from pathlib import Path
import statistics
import sys
import time

MANIFEST_SHA256 = 'f6746599c6f7c87fae2c9b7a0e517c6343cebf63f37ddf9699eef475f83d7e07'
LOAD_COLUMNS_SHA256 = '08a33fe16516451aee6056ae046c943835e924ba0f4045630fccbaeffc68e448'
SESSION = {'enable_query_cache': False, 'pipeline_dop': 0,
           'enable_group_execution': False,
           'parallel_fragment_exec_instance_num': 1,
           'cbo_enable_low_cardinality_optimize': True}


def encode(value):
    return json.dumps(value, ensure_ascii=False, separators=(',', ':'), sort_keys=True)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def normalize(value):
    """Typed, exact normalization; no locale, decimal context or float rounding."""
    if value is None:
        return ['null']
    if isinstance(value, bool):
        return ['bool', value]
    if isinstance(value, (int, decimal.Decimal, float)):
        if isinstance(value, float) and not math.isfinite(value):
            return ['number', str(value)]
        number = decimal.Decimal(str(value))
        text = format(number, 'f')
        if '.' in text:
            text = text.rstrip('0').rstrip('.')
        return ['number', '0' if number == 0 else text]
    if isinstance(value, datetime.datetime):
        return ['datetime', value.isoformat()]
    if isinstance(value, datetime.date):
        return ['date', value.isoformat()]
    if isinstance(value, datetime.time):
        return ['time', value.isoformat()]
    if isinstance(value, datetime.timedelta):
        return ['timedelta', str(value.days * 86400000000 + value.seconds * 1000000 + value.microseconds)]
    if isinstance(value, bytes):
        return ['bytes', base64.b64encode(value).decode('ascii')]
    if isinstance(value, str):
        return ['text', value]
    raise TypeError('Unsupported result type: ' + type(value).__name__)


def result_data(rows):
    lines = [encode([normalize(v) for v in row]) for row in rows]
    ordered = ('\n'.join(lines) + ('\n' if lines else '')).encode('utf-8')
    unordered = ('\n'.join(sorted(lines)) + ('\n' if lines else '')).encode('utf-8')
    return lines, ordered, sha(ordered), sha(unordered)


def sample_stability(samples):
    """Classify observed results, without inferring corruption from row order."""
    if (len(samples) != 4 or any(s.get('status') != 'ok' for s in samples) or
            [s.get('index') for s in samples] != list(range(4)) or
            [s.get('phase') for s in samples] != ['warmup', 'measured', 'measured', 'measured']):
        return {'stable': False, 'classification': 'incomplete_or_error'}
    schemas = {tuple(s.get('columns', [])) for s in samples}
    bags = {(s['rows'], s['multiset_sha256']) for s in samples}
    orders = {s['ordered_sha256'] for s in samples}
    if len(schemas) != 1:
        classification = 'columns_changed_review_required'
    elif len(bags) != 1:
        classification = 'result_set_changed_review_required'
    elif len(orders) != 1:
        classification = 'order_only'
    else:
        classification = 'identical'
    return {'stable': classification in ('identical', 'order_only'),
            'classification': classification}


def load_columns(root, table, null_escaped=False):
    raw = (root / 'stream_load_columns.json').read_bytes()
    if sha(raw) != LOAD_COLUMNS_SHA256:
        raise ValueError('Frozen Stream Load columns SHA mismatch')
    mapping = json.loads(raw.decode('utf-8'))
    if table not in mapping:
        raise ValueError('Unknown TPC-DS table')
    key = 'columns_header' if null_escaped else 'columns_header_empty_to_null'
    return mapping[table][key]


def assets(root):
    raw = (root / 'manifest.json').read_bytes()
    if sha(raw) != MANIFEST_SHA256:
        raise ValueError('Frozen manifest SHA mismatch')
    manifest = json.loads(raw.decode('utf-8'))
    expected = ['query{:02d}{}'.format(n, suffix) for n in range(1, 100)
                for suffix in (('a', 'b') if n in (14, 23, 24, 39) else ('',))]
    if [q['id'] for q in manifest['queries']] != expected:
        raise ValueError('Expected all 99 templates / 103 statements in fixed order')
    actual = sorted(p.name for p in (root / 'queries').iterdir())
    if actual != sorted(q['id'] + '.sql' for q in manifest['queries']):
        raise ValueError('Missing or extra query files; refusing partial suite')
    for name, digest in manifest['assets'].items():
        if sha((root / name).read_bytes()) != digest:
            raise ValueError('Asset SHA mismatch: ' + name)
    for q in manifest['queries']:
        raw_sql = (root / q['path']).read_bytes()
        if sha(raw_sql) != q['sha256']:
            raise ValueError('SQL SHA mismatch: ' + q['id'])
        q['sql'] = raw_sql.decode('utf-8')
    load_columns(root, 'store_sales')
    return manifest


def connection_config(path):
    config = {}
    if path:
        fd = os.open(str(path), os.O_RDONLY | getattr(os, 'O_NOFOLLOW', 0))
        with os.fdopen(fd, 'r') as stream:
            stat = os.fstat(stream.fileno())
            if stat.st_mode & 0o777 != 0o600 or stat.st_uid != os.getuid():
                raise ValueError('Connection config must be owned by current user and mode 0600')
            config = json.load(stream)
    for name in ('host', 'port', 'user', 'password', 'database'):
        env = os.environ.get('TPCDS_' + name.upper())
        if env is not None:
            config[name] = env
    if set(config) - {'host', 'port', 'user', 'password', 'database'}:
        raise ValueError('Unexpected connection config keys')
    config.setdefault('database', 'bench')
    if not all(config.get(k) for k in ('host', 'user', 'database')):
        raise ValueError('Set TPCDS_HOST, TPCDS_USER, TPCDS_DATABASE or provide 0600 JSON')
    config['port'] = int(config.get('port', 9030))
    config.setdefault('password', '')
    return config


def save(path, report):
    temporary = path.with_suffix('.tmp')
    temporary.write_text(json.dumps(report, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    os.replace(str(temporary), str(path))


def compare(report, baseline):
    differences = []
    report['comparison_details'] = []
    if baseline.get('status') != 'ok':
        differences.append('Baseline run was not successful')
    for key in ('manifest_sha256', 'session_requested', 'scale_factor', 'normalization'):
        if report.get(key) != baseline.get(key):
            differences.append('Baseline metadata mismatch: ' + key)
    old = baseline.get('queries', [])
    if [q['id'] for q in old] != [q['id'] for q in report['queries']]:
        return differences + ['Baseline query coverage/order mismatch']
    for current, previous in zip(report['queries'], old):
        name = current['id']
        old_stability = sample_stability(previous.get('samples', []))
        new_stability = sample_stability(current.get('samples', []))
        if current['sql_sha256'] != previous.get('sql_sha256'):
            differences.append(name + ': SQL SHA mismatch')
        samples = previous.get('samples', [])
        signatures = {(s.get('rows'), s.get('multiset_sha256'), tuple(s.get('columns', []))) for s in samples if s.get('status') == 'ok'}
        if not old_stability['stable']:
            differences.append(name + ': baseline incomplete/failed/unstable')
        if not new_stability['stable']:
            differences.append(name + ': current run incomplete/failed/unstable')
        for sample in current['samples']:
            if sample.get('status') != 'ok' or (sample.get('rows'), sample.get('multiset_sha256'), tuple(sample.get('columns', []))) not in signatures:
                differences.append(name + ': sample {} result mismatch/error'.format(sample['index']))
        old_orders = sorted({s.get('ordered_sha256') for s in samples if s.get('status') == 'ok'})
        new_orders = {s.get('ordered_sha256') for s in current['samples'] if s.get('status') == 'ok'}
        if not old_stability['stable']:
            classification = 'baseline_' + old_stability['classification']
        elif not new_stability['stable']:
            classification = new_stability['classification']
        elif any((s['rows'], s['multiset_sha256'], tuple(s.get('columns', []))) not in signatures
                 for s in current['samples']):
            classification = 'result_set_or_columns_changed_review_required'
        elif len(set(old_orders) | new_orders) != 1:
            classification = 'order_only'
        else:
            classification = 'identical'
        report['comparison_details'].append({'id': name, 'classification': classification,
                                             'baseline_stability': old_stability,
                                             'current_stability': new_stability,
                                             'baseline_ordered_sha256': old_orders})
    return differences


def self_test(root):
    """Offline, repeatable normalization/order cases for the target interpreter."""
    cases = []

    def check(condition, name):
        if not condition:
            raise AssertionError(name)
        cases.append(name)

    check(normalize(decimal.Decimal('123456789012345678901234567890.00')) ==
          ['number', '123456789012345678901234567890'], 'decimal_not_context_rounded')
    check(normalize(1) == normalize(1.0) == normalize(decimal.Decimal('1.00')),
          'equivalent_numeric_representations')
    check(normalize(0) == normalize(-0.0) == normalize(decimal.Decimal('-0.00')),
          'negative_zero')
    check(normalize(0.1) != normalize(0.10000000000000002), 'float_difference_preserved')
    check(normalize(None) == ['null'] and normalize('None') == ['text', 'None'] and
          normalize('NULL') == ['text', 'NULL'] and normalize('') == ['text', ''],
          'null_and_literal_strings_distinct')
    check(normalize(datetime.date(2020, 1, 1)) == ['date', '2020-01-01'] and
          normalize(datetime.datetime(2020, 1, 1)) == ['datetime', '2020-01-01T00:00:00'],
          'date_and_datetime')
    check(normalize(b'\x00') == ['bytes', 'AA=='], 'bytes_base64')
    check(normalize(datetime.timedelta(days=-1, seconds=86399, microseconds=1)) ==
          ['timedelta', '-999999'], 'negative_timedelta_exact_microseconds')

    def sample(index, rows):
        _, _, ordered, bag = result_data(rows)
        return {'index': index, 'status': 'ok', 'rows': len(rows),
                'phase': 'warmup' if index == 0 else 'measured',
                'columns': ['sort_key', 'value'],
                'ordered_sha256': ordered, 'multiset_sha256': bag}

    # All three candidates share the ORDER BY key. LIMIT 2 may reorder the
    # same selected rows, or choose a different tied row at the boundary.
    a = [(1, 'alpha'), (1, 'beta')]
    b = list(reversed(a))
    c = [(1, 'alpha'), (1, 'gamma')]
    ordered_samples = [sample(i, a if i % 2 == 0 else b) for i in range(4)]
    boundary_samples = [sample(i, a if i % 2 == 0 else c) for i in range(4)]
    check(sample_stability(ordered_samples) == {'stable': True, 'classification': 'order_only'},
          'nonunique_order_by_limit_same_rows_reordered')
    check(sample_stability(boundary_samples) ==
          {'stable': False, 'classification': 'result_set_changed_review_required'},
          'nonunique_order_by_limit_boundary_rows_changed')
    check(result_data(a + a)[3] != result_data(a)[3], 'multiset_preserves_duplicates')
    baseline = {'status': 'ok', 'manifest_sha256': MANIFEST_SHA256,
                'session_requested': dict(SESSION, query_timeout=600), 'scale_factor': 100,
                'normalization': 'typed-exact-v1',
                'queries': [{'id': 'case', 'sql_sha256': 'same-sql',
                             'samples': [sample(i, a) for i in range(4)]}]}
    reordered = dict(baseline, queries=[{'id': 'case', 'sql_sha256': 'same-sql',
                                        'samples': [sample(i, b) for i in range(4)]}])
    check(not compare(reordered, baseline) and
          reordered['comparison_details'][0]['classification'] == 'order_only',
          'cross_baseline_order_only_passes')
    changed = dict(baseline, queries=[{'id': 'case', 'sql_sha256': 'same-sql',
                                      'samples': boundary_samples}])
    check(bool(compare(changed, baseline)) and
          changed['comparison_details'][0]['classification'] == 'result_set_changed_review_required',
          'cross_baseline_boundary_change_requires_review')
    repeated = dict(baseline, queries=[{'id': 'case', 'sql_sha256': 'same-sql',
                                       'samples': [sample(0, a) for _ in range(4)]}])
    check(bool(compare(repeated, baseline)), 'duplicate_rounds_not_complete_measurement')
    check(load_columns(root, 'store_sales').endswith("ss_net_profit=nullif(raw_023,'')"),
          'raw_trailing_empty_field_has_nullif_mapping')
    check(load_columns(root, 'customer', True).endswith('c_last_review_date'),
          'customer_official_last_column_rename')
    return {'status': 'ok', 'python_runtime': sys.version, 'cases': cases,
            'network_used': False, 'pymysql_required': False}


def run(args, manifest):
    import pymysql
    config = connection_config(args.config)
    baseline = json.loads(args.baseline.read_text()) if args.baseline else None
    # A fresh directory preserves previous runs, result samples, and comparison evidence.
    args.output.mkdir(parents=True, exist_ok=False)
    path = args.output / 'results.json'
    report = {'format': 1, 'normalization': 'typed-exact-v1', 'manifest_sha256': MANIFEST_SHA256,
              'scale_factor': 100, 'label': args.label, 'started_utc': datetime.datetime.utcnow().isoformat() + 'Z',
              'session_requested': dict(SESSION, query_timeout=args.timeout),
              'queries': [{'id': q['id'], 'sql_sha256': q['sha256'], 'samples': []} for q in manifest['queries']],
              'status': 'running', 'errors': []}
    save(path, report)
    conn = None
    failed = False
    def error(exc):
        # Server errors may contain connection text; redact the supplied secret.
        message = str(exc)
        if config['password']:
            message = message.replace(config['password'], '<redacted>')
        return {'type': type(exc).__name__, 'message': message}
    try:
        conn = pymysql.connect(charset='utf8mb4', autocommit=True, connect_timeout=15,
                               read_timeout=args.timeout + 60, write_timeout=60, **config)
        with conn.cursor() as cursor:
            cursor.execute('SELECT VERSION(), CURRENT_VERSION()')
            report['server_version'] = [normalize(v) for v in cursor.fetchone()]
            for key, value in report['session_requested'].items():
                cursor.execute('SET {} = {}'.format(key, str(value).lower()))
            cursor.execute('SHOW VARIABLES WHERE Variable_name IN ({})'.format(
                ','.join("'{}'".format(k) for k in report['session_requested'])))
            actual = {k.lower(): str(v).lower() for k, v in cursor.fetchall()}
            report['session_actual'] = actual
            for key, value in report['session_requested'].items():
                permitted = ('true', '1', 'on') if value is True else (('false', '0', 'off') if value is False else (str(value),))
                if actual.get(key) not in permitted:
                    raise ValueError('Session setting not confirmed: ' + key)
            save(path, report)
            for query, record in zip(manifest['queries'], report['queries']):
                for index in range(4):
                    sample = {'index': index, 'phase': 'warmup' if index == 0 else 'measured'}
                    start = time.perf_counter()
                    try:
                        cursor.execute(query['sql'])
                        rows = cursor.fetchall()
                        sample['elapsed_seconds'] = time.perf_counter() - start
                        lines, data, ordered, unordered = result_data(rows)
                        filename = '{}-{}.rows.jsonl'.format(query['id'], index)
                        (args.output / filename).write_bytes(data)
                        sample.update(status='ok', rows=len(rows), ordered_sha256=ordered,
                                      multiset_sha256=unordered, rows_file=filename,
                                      columns=[col[0] for col in cursor.description],
                                      preview=[json.loads(line) for line in lines[:args.preview_rows]])
                    except Exception as exc:
                        failed = True
                        sample.update(status='error', elapsed_seconds=time.perf_counter() - start, error=error(exc))
                    record['samples'].append(sample)
                    save(path, report)
                    print('{} {} {}'.format(query['id'], sample['phase'], sample['status']), flush=True)
                record.update(sample_stability(record['samples']))
                if not record['stable']:
                    failed = True
                times = [s['elapsed_seconds'] for s in record['samples'] if s['phase'] == 'measured' and s['status'] == 'ok']
                if len(times) == 3:
                    record['mean_seconds'] = statistics.mean(times)
                    record['median_seconds'] = statistics.median(times)
    except (Exception, KeyboardInterrupt) as exc:
        failed = True
        report['errors'].append(error(exc))
    finally:
        if conn is not None:
            try:
                conn.close()
            except Exception as exc:
                failed = True
                report['errors'].append(error(exc))
        if baseline is not None:
            try:
                report['comparison_errors'] = compare(report, baseline)
            except Exception as exc:
                report['comparison_errors'] = ['Malformed baseline: ' + type(exc).__name__]
            failed = failed or bool(report['comparison_errors'])
        report['status'] = 'failed' if failed else 'ok'
        report['completed_utc'] = datetime.datetime.utcnow().isoformat() + 'Z'
        save(path, report)
    return 1 if failed else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    default_assets = Path(__file__).resolve().parents[1] / '.cache/tpcds'
    if not (default_assets / 'stream_load_columns.json').exists():
        default_assets = Path(__file__).resolve().parent / 'fixtures/tpcds'
    parser.add_argument('--assets', type=Path, default=default_assets)
    parser.add_argument('--verify-assets', action='store_true', help='offline SHA/coverage check; no PyMySQL needed')
    parser.add_argument('--self-test', action='store_true', help='offline: run normalization and nonunique ORDER BY/LIMIT cases on this interpreter')
    parser.add_argument('--load-columns', metavar='TABLE', help='offline: print executable Stream Load columns header; empty fields become NULL')
    parser.add_argument('--null-escaped', action='store_true', help='with --load-columns: input empty fields have already been replaced with backslash-N')
    parser.add_argument('--config', type=Path, help='owner-only 0600 connection JSON; no password CLI')
    parser.add_argument('--output', type=Path, help='new directory for all samples and results.json')
    parser.add_argument('--baseline', type=Path, help='complete results.json to compare each SQL result')
    parser.add_argument('--timeout', type=int, default=600)
    parser.add_argument('--preview-rows', type=int, default=5)
    parser.add_argument('--label', default='')
    args = parser.parse_args()
    try:
        if args.self_test:
            if args.load_columns or args.verify_assets or args.null_escaped or args.output or args.baseline:
                parser.error('--self-test is a separate offline operation')
            print(json.dumps(self_test(args.assets), indent=2))
            return 0
        if args.load_columns:
            if args.verify_assets or args.output or args.baseline:
                parser.error('--load-columns is an offline operation; do not combine with a benchmark run')
            print(load_columns(args.assets, args.load_columns, args.null_escaped))
            return 0
        if args.null_escaped:
            parser.error('--null-escaped requires --load-columns')
        manifest = assets(args.assets)
        if args.verify_assets:
            print('Verified 24 tables, 99 templates, 103 statements; manifest ' + MANIFEST_SHA256)
            return 0
        if args.output is None or args.timeout <= 0 or args.preview_rows < 0:
            parser.error('--output required; timeout > 0; preview-rows >= 0')
        return run(args, manifest)
    except Exception as exc:
        # Never print raw connection exceptions/config in the top-level path.
        print('TPC-DS preflight failed: ' + type(exc).__name__, file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
