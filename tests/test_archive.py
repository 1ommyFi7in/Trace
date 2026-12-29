import hashlib
import struct
import os,sys,unittest,zipfile,tempfile,json,uuid,time,subprocess
from unittest.mock import patch
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'scripts'))
from db import pack,unpack,Cluster,atomic,choose_test_port,main,SCHEMA,storage_migrations

class Archive(unittest.TestCase):
    def setUp(self):
        tmp=tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root=Path(tmp.name)
        self.data=self.root/'dump'
        self.data.write_bytes(b'PGDMP'+os.urandom(65536))
        self.arc=self.root/'Снимок с пробелами.tracebackup'
        self.workspace=str(uuid.uuid4())
        pack(self.data,self.arc,self.workspace)

    def legacy_manifest(self):
        return dict(product='Trace', format=1, pg=17, schema=SCHEMA, workspace=self.workspace,
                    created='2026-01-02T03:04:05Z', sha256=hashlib.sha256(self.data.read_bytes()).hexdigest())

    def test_roundtrip(self):
        dst=self.root/'new'
        raw = self.arc.read_bytes()
        magic, version, flags, length, size = struct.unpack('>8sHHIQ', raw[:24])
        self.assertEqual((magic, version, flags, size), (b'TRCEBKP\0', 2, 0, self.data.stat().st_size))
        self.assertEqual(raw[24 + length:-32], self.data.read_bytes())
        self.assertEqual(hashlib.sha256(raw[:-32]).digest(), raw[-32:])
        meta = unpack(self.arc, dst)
        self.assertEqual((meta['workspace'], meta['format']), (self.workspace, 2))
        self.assertEqual(dst.read_bytes(),self.data.read_bytes())

    def test_exclusive_private_files_independent_of_umask(self):
        previous = os.umask(0o022)
        try:
            for mask in (0o022, 0o777):
                os.umask(mask)
                archive, dump = self.root / f'archive-{mask}', self.root / f'restored-{mask}'
                pack(self.data, archive, self.workspace)
                unpack(archive, dump)
                for path in (archive, dump):
                    self.assertEqual(path.stat().st_mode & 0o777, 0o600)
                with self.assertRaises(FileExistsError):
                    pack(self.data, archive, self.workspace)
                with self.assertRaises(FileExistsError):
                    unpack(archive, dump)
                self.assertEqual(dump.read_bytes(), self.data.read_bytes())
        finally:
            os.umask(previous)

    def test_export_private_temporary_dump(self):
        cluster = Cluster('test', self.root)
        atomic(cluster.active, json.dumps({'database': 'trace_1234567890abcdef', 'history': []}))

        def dump(*args, stdout):
            self.assertEqual(args[3], 'pg_dump')
            self.assertEqual(os.fstat(stdout.fileno()).st_mode & 0o777, 0o600)
            stdout.write(self.data.read_bytes())

        previous = os.umask(0o022)
        try:
            with patch.object(cluster, 'verify_metadata', return_value=(1, self.workspace)), \
                    patch.object(cluster, 'compose', side_effect=dump):
                archive = cluster.export(self.root)
            self.assertEqual(archive.stat().st_mode & 0o777, 0o600)
            self.assertEqual(unpack(archive, self.root / 'verified')['workspace'], self.workspace)
        finally:
            os.umask(previous)

    def test_reject_linked_inputs_and_lock(self):
        cluster = Cluster('test', self.root)
        link = self.root / 'linked'
        link.symlink_to(self.arc)
        with self.assertRaises((OSError, ValueError)):
            unpack(link, self.root / 'out')
        self.assertFalse((self.root / 'out').exists())
        with self.assertRaises((OSError, ValueError)):
            pack(link, self.root / 'new', self.workspace)
        (self.root / 'maintenance.lock').symlink_to(self.data)
        with self.assertRaises((OSError, ValueError)):
            with cluster.lock():
                pass
        active = self.root / 'state'
        active.write_text(json.dumps({'database': 'trace_1234567890abcdef', 'history': []}))
        cluster.active.symlink_to(active)
        with self.assertRaises((OSError, ValueError)):
            cluster.state()
        cluster.active.unlink()
        cluster.active.write_bytes(active.read_bytes().ljust((1 << 20) + 1))
        with self.assertRaises(ValueError):
            cluster.state()

    def test_secrets_checked_before_compose(self):
        cluster = Cluster('test', self.root)
        secret = self.root / 'synthetic'
        secret.write_text('a' * 64)
        for path in (cluster.admin, cluster.password):
            for linked in (True, False):
                with self.subTest(path=path.name, linked=linked):
                    for item in (cluster.admin, cluster.password):
                        item.unlink(missing_ok=True)
                        item.write_bytes(secret.read_bytes())
                    path.unlink()
                    if linked:
                        path.symlink_to(secret)
                    else:
                        path.write_text('a' * 64 + ' ' * 193)
                    with patch.object(cluster, 'compose') as compose:
                        with self.assertRaises((OSError, ValueError)):
                            cluster.start()
                        compose.assert_not_called()

    def test_invalid(self):
        for case in ['sha','size','member','format','schema','pg','product','workspace']:
            with self.subTest(case=case):
                m = self.legacy_manifest()
                if case in m: m[case]=99
                with zipfile.ZipFile(self.root/'bad','w') as z:
                    z.writestr('manifest.json',json.dumps(m))
                    z.writestr('database.dump',b'x' if case=='sha' else b'' if case=='size' else self.data.read_bytes())
                    if case=='member': z.writestr('../other','x')
                with self.assertRaises(ValueError): unpack(self.root/'bad',self.root/case)

    def test_cli_refuses_remote_docker_before_compose(self):
        cluster = Cluster('test', self.root)
        for host, endpoint in (('tcp://127.0.0.1:2375', 'unix:///local.sock'),
                               ('', 'ssh://synthetic'), ('', 'unix://relative.sock')):
            with self.subTest(host=host, endpoint=endpoint), \
                    patch.dict(os.environ, {'DOCKER_HOST': host, 'DOCKER_CONTEXT': 'synthetic'}), \
                    patch('db.subprocess.check_output', return_value=endpoint), \
                    patch.object(cluster, 'compose') as compose:
                with self.assertRaises(ValueError):
                    main(['stop'], cluster_factory=lambda _: cluster)
                compose.assert_not_called()

    def test_cli_pins_socket_across_compose_calls(self):
        cluster = Cluster('test', self.root)
        endpoint = 'unix:///synthetic.sock'
        fake = self.root / 'docker'
        fake.write_text(
            f'#!{sys.executable}\n'
            'import json, os, sys\n'
            'assert sys.argv[1] == "compose"\n'
            'with open(os.environ["SYNTHETIC_LOG"], "a") as out:\n'
            '    keys = ("DOCKER_HOST", "DOCKER_CONTEXT", "COMPOSE_DISABLE_ENV_FILE", "COMPOSE_ENV_FILES")\n'
            '    print(json.dumps([os.environ.get(key) for key in keys]), file=out)\n'
        )
        fake.chmod(0o700)
        log = self.root / 'calls'
        (self.root / '.env').write_text('DOCKER_CONTEXT=other\nDOCKER_HOST=tcp://127.0.0.1:2375\n')
        for path in (cluster.admin, cluster.password):
            path.write_text('a' * 64)
        atomic(cluster.active, json.dumps({'database': 'trace_1234567890abcdef', 'history': []}))

        def verify(_):
            os.environ.update(DOCKER_CONTEXT='changed', DOCKER_HOST='tcp://127.0.0.1:2375')
            cluster.compose('ps')
            return SCHEMA, self.workspace

        with patch.dict(os.environ, dict(PATH=str(self.root), SYNTHETIC_LOG=str(log),
                                         DOCKER_CONTEXT='synthetic', DOCKER_HOST='unix:///other.sock',
                                         COMPOSE_ENV_FILES=str(self.root / '.env'))), \
                patch('db.subprocess.check_output', return_value=endpoint + '\n') as inspect, \
                patch.object(cluster, 'verify_metadata', side_effect=verify):
            main(['up'], cluster_factory=lambda _: cluster)
            inspect.assert_called_once()
        self.assertEqual([json.loads(line) for line in log.read_text().splitlines()],
                         [[endpoint, None, '1', None]] * 2)

    def test_compose_failure_preserves_captured_streams(self):
        cluster = Cluster('test', self.root)
        fake = self.root / 'docker'
        fake.write_text(
            f'#!{sys.executable}\n'
            'import sys\n'
            'sys.stdout.buffer.write(b"synthetic output")\n'
            'sys.stderr.buffer.write(b"synthetic error")\n'
            'sys.exit(7)\n'
        )
        fake.chmod(0o700)
        with patch.dict(os.environ, PATH=str(self.root)), self.assertRaises(subprocess.CalledProcessError) as error:
            cluster.compose('ps', stderr=subprocess.PIPE)
        self.assertEqual(error.exception.returncode, 7)
        self.assertEqual(error.exception.stdout, b'synthetic output')
        self.assertEqual(error.exception.stderr, b'synthetic error')

    def test_migration_timeout_only_applies_to_candidate_transaction(self):
        cluster = Cluster('test', self.root)
        with patch('db.subprocess.Popen') as popen:
            process = popen.return_value.__enter__.return_value
            process.returncode = 0
            process.communicate.side_effect = [(b'f', None), (b'', None), (b't', None)]
            storage_migrations.migrate_candidate(cluster, 'candidate', 1)
            cluster.sql('SELECT true;', 'candidate', transaction=True)
            calls = process.communicate.call_args_list
            self.assertEqual([call.kwargs['timeout'] for call in calls], [60, 900, 60])
            self.assertIn(b'CREATE INDEX entries_search_literal', calls[1].kwargs['input'])
            self.assertIn('-1', popen.call_args_list[1].args[0])

    def test_compose_timeout_terminates_child_tree(self):
        cluster = Cluster('test', self.root)
        fake = self.root / 'docker'
        marker = self.root / 'child'
        fake.write_text(
            f'#!{sys.executable}\n'
            'import subprocess,sys,time\n'
            'subprocess.Popen([sys.executable, "-c", "import time;time.sleep(5)"])\n'
            f'open({str(marker)!r}, "w").close()\n'
            'time.sleep(5)\n'
        )
        fake.chmod(0o700)
        with patch.dict(os.environ, PATH=str(self.root)), patch('db.COMPOSE_TIMEOUT', 0.5):
            start = time.monotonic()
            with self.assertRaisesRegex(ValueError, 'Проверьте состояние'):
                cluster.compose('ps')
            self.assertTrue(marker.exists())
            self.assertLess(time.monotonic() - start, 3)

    def test_profile_safety(self):
        with self.assertRaises(ValueError): Cluster('prod',self.root)
        c=Cluster('test',self.root)
        c.project='trace_prod'
        with self.assertRaises(ValueError): c.dispose_test()
        with c.lock(True):
            with self.assertRaises(BlockingIOError):
                with c.lock(): pass
        atomic(c.active,json.dumps({'database':'trace_1234567890abcdef','history':[]}))
        self.assertEqual(c.state()['history'],[])
        atomic(c.active,json.dumps({'database':'postgres','history':[]}))
        with self.assertRaises(ValueError): c.state()

    def test_test_port_skips_reserved_ports(self):
        allocated = iter((55432, 55433, 55434))
        reserved = set()
        test_case = self

        class Candidate:
            def __enter__(self):
                self.port = next(allocated)
                return self

            def bind(self, address):
                test_case.assertEqual(address, ('127.0.0.1', 0))
                test_case.assertEqual(reserved, set(range(55432, self.port)))
                reserved.add(self.port)

            def getsockname(self):
                return ('127.0.0.1', self.port)

            def __exit__(self, *_):
                reserved.remove(self.port)

        self.assertEqual(choose_test_port({55432, 55433}, socket_factory=Candidate), 55434)
        self.assertFalse(reserved)

    def test_manifest_types_and_keys(self):
        manifest = self.legacy_manifest()
        for actual, valid in (
            ({**manifest, 'created': '2026-01-02T03:04:05.123456789Z'}, True),
            ({**manifest, 'created': '2026-01-02T03:04:05.1+00:00'}, True),
            ({**manifest, 'created': 'not-a-time'}, False),
            ({**manifest, 'created': '2026-01-02T03:04:05+03:00'}, False),
            ({**manifest, 'created': '2026-02-30T03:04:05Z'}, False),
            ({**manifest, 'format': True}, False),
            ({**manifest, 'schema': 1.0}, False),
            ({**manifest, 'Schema': 1}, False),
            ({('FORMAT' if key == 'format' else key): value for key, value in manifest.items()}, False),
            (json.dumps(manifest)[:-1] + ', "schema": 1}', False),
        ):
            with self.subTest(valid=valid, manifest=actual):
                bad = self.root/'manifest-test'
                dst = self.root/'verified'
                with zipfile.ZipFile(bad, 'w') as z:
                    z.writestr('manifest.json', actual if isinstance(actual, str) else json.dumps(actual))
                    z.write(self.data, 'database.dump')
                if valid:
                    unpack(bad, dst)
                    dst.unlink()
                else:
                    with self.assertRaises(ValueError):
                        unpack(bad, dst)
                    self.assertFalse(dst.exists())

    def test_binary_corruption_and_bounds(self):
        raw = self.arc.read_bytes()
        length = int.from_bytes(raw[12:16], 'big')
        dump = raw[24 + length:-32]
        manifest = raw[24:24 + length]

        def binary(meta, data):
            body = struct.pack('>8sHHIQ', b'TRCEBKP\0', 2, 0, len(meta), len(data)) + meta + data
            return body + hashlib.sha256(body).digest()

        cases = {
            'short header': raw[:18], 'short dump': raw[:35], 'short footer': raw[:-1],
            'unknown marker': b'X' + raw[1:], 'trailing data': raw + b'X',
            'flags': raw[:11] + b'1' + raw[12:], 'future': raw[:9] + b'3' + raw[10:],
            'manifest limit': raw[:12] + bytes.fromhex('ffffffff') + raw[16:],
            'dump limit': raw[:16] + bytes.fromhex('ffffffffffffffff') + raw[24:],
            'footer': raw[:-1] + bytes([raw[-1] ^ 1]),
            'format mismatch': binary(manifest.replace(b'"format":2', b'"format":1'), dump),
            'duplicate key': binary(manifest[:-1] + b',"pg":17}', dump),
            'dump checksum': binary(manifest, dump[:-1] + bytes([dump[-1] ^ 1])),
            'metadata checksum': raw[:24] + manifest.replace(b'"schema":3', b'"schema":2') + raw[24 + length:],
        }
        dst = self.root / 'dst'
        for name, data in cases.items():
            with self.subTest(case=name):
                self.arc.write_bytes(data)
                with self.assertRaises(ValueError):
                    unpack(self.arc, dst)
                self.assertFalse(dst.exists())
        self.data.write_bytes(b'wrong format')
        with self.assertRaises(ValueError):
            pack(self.data, dst, self.workspace)
        self.assertFalse(dst.exists())

if __name__=='__main__': unittest.main(verbosity=2)
