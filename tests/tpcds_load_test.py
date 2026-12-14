#!/usr/bin/env python3
"""Offline contract tests; no PyMySQL, network, generator build or credentials."""
import argparse
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

SPEC = importlib.util.spec_from_file_location('tpcds_load', str(Path(__file__).resolve().parents[1] / 'scripts/tpcds_load.py'))
load = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(load)


class Cursor:
    description = [('TransactionId',), ('Label',), ('TransactionStatus',)]

    def __init__(self, db):
        self.db = db

    def __enter__(self):
        return self

    def __exit__(self, *args):
        pass

    def execute(self, sql):
        self.sql = sql
        self.db.sql.append(sql)
        if sql.startswith('SHOW TRANSACTION'):
            self.txn = int(sql.rsplit(' ', 1)[1])
        if sql.startswith('SELECT COUNT'):
            self.table = sql.split('`')[1]

    def fetchone(self):
        if self.sql.startswith('SHOW TRANSACTION'):
            value = self.db.txns.get(self.txn)
            if value and isinstance(value[2], list):
                status = value[2].pop(0) if len(value[2]) > 1 else value[2][0]
                return value[:2] + (status,)
            return value
        return (self.db.counts[self.table],)

    def fetchall(self):
        return [(t,) for t in self.db.counts]


class DB:
    def __init__(self):
        self.counts = {t: 0 for t in load.TABLES}
        self.txns = {}
        self.sql = []

    def cursor(self):
        return Cursor(self)

    def close(self):
        pass


def receipt(label, rows=1, status='Success', txn=7):
    return {'Label': label, 'Status': status, 'TxnId': txn, 'NumberTotalRows': rows, 'NumberLoadedRows': rows, 'NumberFilteredRows': 0, 'NumberUnselectedRows': 0}


class Tests(unittest.TestCase):
    def setUp(self):
        self.output = io.StringIO()
        quiet = mock.patch.object(sys, 'stdout', self.output)
        quiet.start()
        self.addCleanup(quiet.stop)
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.columns = {t: {'field_count': 3, 'columns_header_empty_to_null': "raw_001,raw_002,raw_003"} for t in load.TABLES}
        self.binary = self.root / 'dsdgen'
        self.binary.write_bytes(b'fake generator')
        self.data = self.root / 'data'
        self.data.mkdir()
        self.checkpoint = self.root / 'checkpoint.json'
        self.db = DB()
        self.args = argparse.Namespace(load_timeout=10, visible_timeout=10)
        self.config = {'host': '10.0.0.110', 'http_port': 8030, 'user': 'root', 'password': ''}
        self.hosts = {'10.0.0.110', '10.0.0.111', '10.0.0.112'}

    def tearDown(self):
        self.tmp.cleanup()

    def fake_generator(self, argv, **kwargs):
        self.assertEqual(kwargs['timeout'], 300)
        child = int(argv[argv.index('-CHILD') + 1])
        directory = Path(argv[-1])
        for t in load.tables_for(child):
            (directory / load.filename(t, child)).write_bytes(b'1|NULL|\n')
        if child == 1:
            (directory / 'dbgen_version_1_100.dat').write_bytes(b'metadata\n')
        return subprocess.CompletedProcess(argv, 0)

    def generate(self, child=1):
        with mock.patch.object(load.subprocess, 'run', side_effect=self.fake_generator), mock.patch.object(load.shutil, 'disk_usage', return_value=argparse.Namespace(free=load.MIN_FREE)):
            return load.generate(self.binary, self.data, child, self.columns, False)

    def state(self, child=1):
        return {'generated': {str(child): self.generate(child)}, 'loads': {}}

    def fake_upload(self, config, hosts, table, path, label, columns, timeout, save):
        saved = load.read_json(self.checkpoint)
        key = next(k for k in saved['loads'] if saved['loads'][k]['label'] == label)
        self.assertEqual(saved['loads'][key]['status'], 'pending')
        self.assertTrue(path.exists())
        txn = len(self.db.txns) + 1
        self.db.txns[txn] = (txn, label, 'VISIBLE')
        self.db.counts[table] += 1
        save({'phase': 'BE', 'http_status': 200})
        return receipt(label, txn=txn)

    def test_frozen_assets_and_shape(self):
        assets_dir = Path(__file__).resolve().parents[1] / '.cache/tpcds'
        if not (assets_dir / 'manifest.json').exists():
            assets_dir = Path(__file__).resolve().parent / 'fixtures/tpcds'
        columns = load.assets(assets_dir)
        self.assertEqual(len(columns), 24)
        self.assertEqual(sum(len(load.tables_for(c)) for c in range(1, 101)), 1014)
        self.assertEqual(load.children('2-100'), list(range(2, 101)))
        for text in ('0', '101', '2-1', '1-2-3'):
            with self.assertRaises(load.Stop):
                load.children(text)

    def test_field_count_preserves_final_null_and_literal_NULL(self):
        path = self.root / 'row.dat'
        path.write_bytes(b'1|NULL|\n2||\n')
        value = load.validate_csv(path, 3)
        self.assertEqual(value['rows'], 2)
        self.assertEqual(value['sha256'], load.sha(path))
        with self.assertRaises(load.Stop):
            load.validate_csv(path, 2)
        path.write_bytes(b'1||')
        with self.assertRaises(load.Stop):
            load.validate_csv(path, 3)
        for data in (b'1|\r|\n', b'1|\x00|\n'):
            path.write_bytes(data)
            with self.assertRaises(load.Stop):
                load.validate_csv(path, 3)

    def test_unchanged_csv_multiple_blocks_preserves_metadata(self):
        path = self.root / 'row.dat'
        path.write_bytes(b'1|NULL|\n' * (1024 * 1024 // 8 + 1))
        expected = load.validate_csv(path, 3)
        original = dict(expected)
        self.assertEqual(load.verify_unchanged_csv(path, expected), original)
        self.assertEqual(expected, original)

    def test_unchanged_csv_rejects_same_length_single_byte_change(self):
        path = self.root / 'row.dat'
        path.write_bytes(b'1|NULL|\n')
        expected = load.validate_csv(path, 3)
        path.write_bytes(b'2|NULL|\n')
        with self.assertRaises(load.Stop):
            load.verify_unchanged_csv(path, expected)

    def test_unchanged_csv_rejects_shortened_and_appended_bytes(self):
        path = self.root / 'row.dat'
        original = b'1|NULL|\n'
        path.write_bytes(original)
        expected = load.validate_csv(path, 3)
        for data in (original[:-1], original + b'x', original + original):
            with self.subTest(data=data):
                path.write_bytes(data)
                with self.assertRaises(load.Stop):
                    load.verify_unchanged_csv(path, expected)

    def test_unchanged_csv_rejects_symlink_and_nonfile(self):
        path = self.root / 'row.dat'
        path.write_bytes(b'1|NULL|\n')
        expected = load.validate_csv(path, 3)
        link = self.root / 'link.dat'
        link.symlink_to(path)
        for invalid in (link, self.root, self.root / 'missing.dat'):
            with self.subTest(path=str(invalid)):
                with self.assertRaises(load.Stop):
                    load.verify_unchanged_csv(invalid, expected)

    def test_unchanged_csv_rejects_mismatched_expected_rows(self):
        path = self.root / 'row.dat'
        path.write_bytes(b'1|NULL|\n')
        expected = load.validate_csv(path, 3)
        expected['rows'] += 1
        with self.assertRaises(load.Stop):
            load.verify_unchanged_csv(path, expected)

    def test_exact_generation_and_reuse(self):
        expected = self.generate()
        with mock.patch.object(load.subprocess, 'run') as process:
            self.assertEqual(load.generate(self.binary, self.data, 1, self.columns, True), expected)
            process.assert_not_called()
        directory = self.data / 'child001'
        (directory / 'other.dat').write_bytes(b'1||\n')
        with self.assertRaises(load.Stop):
            load.generate(self.binary, self.data, 1, self.columns, True)
        (directory / 'other.dat').unlink()
        (directory / load.filename('item', 1)).unlink()
        with self.assertRaises(load.Stop):
            load.generate(self.binary, self.data, 1, self.columns, True)

    def test_failed_timeout_and_low_space_generation(self):
        with mock.patch.object(load.shutil, 'disk_usage', return_value=argparse.Namespace(free=load.MIN_FREE - 1)), mock.patch.object(load.subprocess, 'run') as process:
            with self.assertRaises(load.Stop):
                load.generate(self.binary, self.data, 1, self.columns, False)
            process.assert_not_called()
        for child, effect in [(2, subprocess.CompletedProcess([], 1)), (3, subprocess.TimeoutExpired([], 300))]:
            with mock.patch.object(load.shutil, 'disk_usage', return_value=argparse.Namespace(free=load.MIN_FREE)), mock.patch.object(load.subprocess, 'run', side_effect=effect if isinstance(effect, Exception) else None, return_value=effect):
                with self.assertRaises(load.Stop):
                    load.generate(self.binary, self.data, child, self.columns, False)
            evidence = load.read_json(self.data / ('child%03d' % child) / 'generation.json')
            self.assertNotEqual(evidence['exit_code'], 0)
            with self.assertRaises(load.Stop):
                load.generate(self.binary, self.data, child, self.columns, True)

    def test_private_config_and_empty_root_password(self):
        path = self.root / 'private.json'
        path.write_text(json.dumps({'host': '10.0.0.110', 'password': ''}))
        path.chmod(0o600)
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertEqual(load.connection_config(str(path))['password'], '')
            path.chmod(0o644)
            with self.assertRaises(load.Stop):
                load.connection_config(str(path))
            link = self.root / 'link'
            link.symlink_to(path)
            with self.assertRaises(load.Stop):
                load.connection_config(str(link))

    def test_redirect_allowlist(self):
        path = '/api/%s/item/_stream_load' % load.DATABASE
        self.assertEqual(load.redirect_target('http://10.0.0.111:8040' + path, self.hosts, path), ('10.0.0.111', 8040))
        for url in ['http://10.0.0.113:8040' + path, 'https://10.0.0.111:8040' + path, 'http://10.0.0.111:8030' + path, 'http://user:pass@10.0.0.111:8040' + path, 'http://10.0.0.111:8040' + path + '?x=1', 'http://10.0.0.111:8040/other']:
            with self.assertRaises(load.Stop):
                load.redirect_target(url, self.hosts, path)

    def test_receipt_failures_and_publish_timeout(self):
        label = load.label_for(1, 'item')
        self.assertEqual(load.verify_receipt(receipt(label, status='Publish Timeout'), label, 1), 7)
        for changes in [{'Status': 'Label Already Exists'}, {'Status': 'mystery'}, {'NumberLoadedRows': 0}, {'NumberFilteredRows': 1}, {'NumberUnselectedRows': 1}, {'NumberTotalRows': '1'}, {'TxnId': None}, {'Label': 'other'}]:
            value = receipt(label)
            value.update(changes)
            with self.assertRaises(load.Stop):
                load.verify_receipt(value, label, 1)
        self.db.txns[7] = (7, label, ['COMMITTED', 'VISIBLE'])
        with mock.patch.object(load.time, 'sleep'):
            self.assertEqual(load.visible(self.db, 7, label, 10)['status'], 'VISIBLE')
        self.db.txns[7] = (7, 'wrong', 'VISIBLE')
        with self.assertRaises(load.Stop):
            load.visible(self.db, 7, label, 10)

    def test_nonempty_guard_and_missing_transaction(self):
        state = {'generated': {}, 'loads': {}}
        self.assertEqual(load.reconcile(self.db, state, 1), self.db.counts)
        self.db.counts['item'] = 1
        with self.assertRaises(load.Stop):
            load.reconcile(self.db, state, 1)
        with self.assertRaises(load.Stop):
            load.visible(self.db, 7, load.label_for(1, 'item'), 1)
        self.assertTrue(all(s.startswith(('SHOW ', 'SELECT ')) for s in self.db.sql))

    def test_success_deletion_counts_and_no_reload(self):
        state = self.state()
        with mock.patch.object(load, 'upload', side_effect=self.fake_upload) as upload, mock.patch.object(load.shutil, 'disk_usage', return_value=argparse.Namespace(free=load.MIN_FREE)):
            load.load_child(self.db, self.config, self.hosts, self.data, 1, self.columns, state, self.checkpoint, self.args)
            self.assertEqual(upload.call_count, 24)
            self.assertEqual(load.reconcile(self.db, state, 1), {t: 1 for t in load.TABLES})
            load.load_child(self.db, self.config, self.hosts, self.data, 1, self.columns, state, self.checkpoint, self.args)
            self.assertEqual(upload.call_count, 24)
        remaining = set(p.name for p in (self.data / 'child001').iterdir())
        self.assertEqual(remaining, {'generation.json', 'dbgen_version_1_100.dat'})
        self.assertEqual(self.output.getvalue().count('VISIBLE child=1 table='), 24)

    def test_unknown_upload_preserves_all_files_and_stops_resume(self):
        state = self.state(2)
        with mock.patch.object(load.shutil, 'disk_usage', return_value=argparse.Namespace(free=load.MIN_FREE)), mock.patch.object(load, 'upload', side_effect=OSError('secret-message')) as upload:
            with self.assertRaises(OSError):
                load.load_child(self.db, self.config, self.hosts, self.data, 2, self.columns, state, self.checkpoint, self.args)
            self.assertEqual(upload.call_count, 1)
            with self.assertRaises(load.Stop):
                load.load_child(self.db, self.config, self.hosts, self.data, 2, self.columns, state, self.checkpoint, self.args)
            self.assertEqual(upload.call_count, 1)
        self.assertEqual(len(list((self.data / 'child002').glob('*.dat'))), 10)
        with self.assertRaises(load.Stop):
            load.reconcile(self.db, state, 1)

    def test_modified_file_not_uploaded_or_deleted(self):
        state = self.state(2)
        table = load.tables_for(2)[0]
        path = self.data / 'child002' / load.filename(table, 2)
        path.write_bytes(b'2|NULL|\n')
        with mock.patch.object(load.shutil, 'disk_usage', return_value=argparse.Namespace(free=load.MIN_FREE)), mock.patch.object(load, 'upload') as upload:
            with self.assertRaises(load.Stop):
                load.load_child(self.db, self.config, self.hosts, self.data, 2, self.columns, state, self.checkpoint, self.args)
            upload.assert_not_called()
        self.assertTrue(path.exists())

    def test_late_missing_file_fails_before_any_upload(self):
        state = self.state(2)
        path = self.data / 'child002' / load.filename(load.tables_for(2)[-1], 2)
        path.unlink()
        with mock.patch.object(load, 'upload') as upload:
            with self.assertRaises(load.Stop):
                load.load_child(self.db, self.config, self.hosts, self.data, 2, self.columns, state, self.checkpoint, self.args)
            upload.assert_not_called()
        self.assertEqual(len(list((self.data / 'child002').glob('*.dat'))), 9)

    def test_changed_csv_after_upload_not_deleted_or_retried(self):
        state = self.state(2)
        table = load.tables_for(2)[0]
        path = self.data / 'child002' / load.filename(table, 2)
        def changed_upload(*args):
            result = self.fake_upload(*args)
            path.write_bytes(b'2|NULL|\n')
            return result
        with mock.patch.object(load.shutil, 'disk_usage', return_value=argparse.Namespace(free=load.MIN_FREE)), mock.patch.object(load, 'upload', side_effect=changed_upload) as upload:
            with self.assertRaises(load.Stop):
                load.load_child(self.db, self.config, self.hosts, self.data, 2, self.columns, state, self.checkpoint, self.args)
            self.assertTrue(path.exists())
            self.assertEqual(state['loads']['2:' + table]['status'], 'visible')
            self.assertNotIn('csv_deleted', state['loads']['2:' + table])
            with self.assertRaises(load.Stop):
                load.load_child(self.db, self.config, self.hosts, self.data, 2, self.columns, state, self.checkpoint, self.args)
            self.assertEqual(upload.call_count, 1)

    def test_actual_http_flow_streams_only_to_allowed_BE(self):
        label = load.label_for(1, 'item')
        path = self.root / 'input.dat'
        path.write_bytes(b'1||\n')
        endpoint = '/api/%s/item/_stream_load' % load.DATABASE
        fe_response = mock.Mock(status=307)
        fe_response.getheader.return_value = 'http://10.0.0.111:8040' + endpoint
        be_response = mock.Mock(status=200)
        be_response.read.return_value = json.dumps(receipt(label)).encode()
        fe, be = mock.Mock(), mock.Mock()
        fe.getresponse.return_value = fe_response
        be.getresponse.return_value = be_response
        evidence = []
        with mock.patch.object(load.http.client, 'HTTPConnection', side_effect=[fe, be]) as connect:
            value = load.upload(self.config, self.hosts, 'item', path, label, 'columns', 10, evidence.append)
            self.assertEqual(load.verify_receipt(value, label, 1), 7)
            self.assertEqual(connect.call_args_list[1][0], ('10.0.0.111', 8040))
            fe.send.assert_not_called()
            be.send.assert_called_once_with(b'1||\n')
            be_response.read.assert_called_once_with(65537)
        self.assertEqual(evidence[-1]['phase'], 'BE')
        fe_response.getheader.return_value = 'http://evil.example:8040' + endpoint
        with mock.patch.object(load.http.client, 'HTTPConnection', return_value=fe) as connect:
            with self.assertRaises(load.Stop):
                load.upload(self.config, self.hosts, 'item', path, label, 'columns', 10, evidence.append)
            self.assertEqual(connect.call_count, 1)

    def test_pending_receipt_restart_resolves_without_retransmission(self):
        args = argparse.Namespace(assets=str(self.root), dsdgen=str(self.binary), data_root=str(self.data), checkpoint=str(self.checkpoint), children=[1], workers=1, generate_only=True, reuse_generated=False, config=None, be_hosts=','.join(sorted(self.hosts)), load_timeout=10, visible_timeout=10)
        with mock.patch.object(load, 'assets', return_value=self.columns), mock.patch.object(load.subprocess, 'run', side_effect=self.fake_generator), mock.patch.object(load.shutil, 'disk_usage', return_value=argparse.Namespace(free=load.MIN_FREE)):
            load.run(args)
        state = load.read_json(self.checkpoint)
        table = load.tables_for(1)[0]
        label = load.label_for(1, table)
        state['loads']['1:' + table] = {'status': 'pending', 'label': label, 'file': state['generated']['1'][table], 'receipt': receipt(label, status='Publish Timeout', txn=1)}
        load.atomic_json(self.checkpoint, state)
        self.db.txns[1] = (1, label, 'VISIBLE')
        self.db.counts[table] = 1
        args.generate_only = False
        config = dict(self.config, port=9030, database=load.DATABASE)
        pymysql = mock.Mock()
        pymysql.connect.return_value = self.db
        with mock.patch.dict(sys.modules, {'pymysql': pymysql}), mock.patch.object(load, 'connection_config', return_value=config), mock.patch.object(load, 'assets', return_value=self.columns), mock.patch.object(load, 'upload', side_effect=self.fake_upload) as upload, mock.patch.object(load.subprocess, 'run') as gen, mock.patch.object(load.shutil, 'disk_usage', return_value=argparse.Namespace(free=load.MIN_FREE)):
            load.run(args)
            self.assertEqual(upload.call_count, 23)
            gen.assert_not_called()
        saved = load.read_json(self.checkpoint)
        self.assertFalse(saved['complete_sf100'])
        self.assertEqual(len(saved['loads']), 24)
        self.assertTrue(all(v == 1 for v in saved['sql_counts'].values()))

    def test_atomic_checkpoint(self):
        load.atomic_json(self.checkpoint, {'loads': {}})
        load.atomic_json(self.checkpoint, {'loads': {'one': 'pending'}})
        self.assertEqual(load.read_json(self.checkpoint), {'loads': {'one': 'pending'}})
        self.assertEqual(self.checkpoint.stat().st_mode & 0o777, 0o600)
        self.assertFalse(list(self.root.glob('.checkpoint.json*')))

    def test_workers_failfast_never_start_child3(self):
        args = argparse.Namespace(assets=str(self.root), dsdgen=str(self.binary), data_root=str(self.data), checkpoint=str(self.checkpoint), children=[1, 2, 3], workers=2, generate_only=True, reuse_generated=False)
        started = []
        def generator(argv, **kwargs):
            child = int(argv[argv.index('-CHILD') + 1])
            started.append(child)
            if child == 1:
                return subprocess.CompletedProcess(argv, 1)
            return self.fake_generator(argv, **kwargs)
        with mock.patch.object(load, 'assets', return_value=self.columns), mock.patch.object(load.subprocess, 'run', side_effect=generator), mock.patch.object(load.shutil, 'disk_usage', return_value=argparse.Namespace(free=load.MIN_FREE)):
            with self.assertRaises(load.Stop):
                load.run(args)
        self.assertIn(1, started)
        self.assertNotIn(3, started)

    def test_response_does_not_persist_arbitrary_server_secrets(self):
        body = json.dumps(dict(receipt('expected'), Message='super-secret', ErrorURL='http://user:super-secret@host')).encode()
        value = load.sanitized_receipt(body, 'expected')
        self.assertNotIn('super-secret', json.dumps(value))
        self.assertEqual(value['Status'], 'Success')
        bad = load.sanitized_receipt(b'{"Status":"super-secret","Label":"super-secret"}', 'expected')
        self.assertNotIn('super-secret', json.dumps(bad))


if __name__ == '__main__':
    unittest.main(verbosity=2)
