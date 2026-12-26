import os,sys,unittest,zipfile,tempfile,json,uuid,time,subprocess
from unittest.mock import patch
from pathlib import Path
sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'scripts'))
from db import pack,unpack,Cluster,atomic,choose_test_port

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

    def test_roundtrip(self):
        dst=self.root/'new'
        self.assertEqual(unpack(self.arc,dst)['workspace'],self.workspace)
        self.assertEqual(dst.read_bytes(),self.data.read_bytes())

    def test_invalid(self):
        for case in ['sha','size','member','format','schema','pg','product','workspace']:
            with self.subTest(case=case):
                with zipfile.ZipFile(self.arc) as z: m=json.loads(z.read('manifest.json'))
                if case in m: m[case]=99
                with zipfile.ZipFile(self.root/'bad','w') as z:
                    z.writestr('manifest.json',json.dumps(m))
                    z.writestr('database.dump',b'x' if case=='sha' else b'' if case=='size' else self.data.read_bytes())
                    if case=='member': z.writestr('../other','x')
                with self.assertRaises(ValueError): unpack(self.root/'bad',self.root/case)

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
        with zipfile.ZipFile(self.arc) as z:
            manifest = json.loads(z.read('manifest.json'))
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

    def test_truncated(self):
        self.arc.write_bytes(self.arc.read_bytes()[:31])
        with self.assertRaises(zipfile.BadZipFile): unpack(self.arc,self.root/'dst')

if __name__=='__main__': unittest.main(verbosity=2)
