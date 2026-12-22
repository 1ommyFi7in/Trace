"""Check the acceptance launcher against real test and developer helpers."""
import json
import os
from pathlib import Path
import runpy
import socket
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]


class AcceptanceCoreTest(unittest.TestCase):
    def test_enforces_test_profile_and_isolates_helper_environment(self):
        acceptance = runpy.run_path(str(ROOT / 'tests/acceptance/04.py'))
        core, Cluster = acceptance['core'], acceptance['Cluster']
        with (tempfile.TemporaryDirectory(prefix='trace-core-test-') as tmp,
              tempfile.TemporaryDirectory(prefix='trace-docker-', dir='/tmp') as socket_home,
              socket.socket(socket.AF_UNIX) as endpoint):
            root = Path(tmp)
            socket_path = str(Path(socket_home) / 'docker.sock')
            endpoint.bind(socket_path)
            cluster = Cluster('test', root / 'cluster')
            cluster.password.write_text('synthetic-password-for-launcher-regression\n')
            inherited_home = root / 'inherited synthetic home'
            inherited_home.mkdir()
            inherited_config = inherited_home / '.docker'
            inherited_config.mkdir()
            for profile, flags in (
                ('dev', []),
                ('test', ['-tags', 'tracetest,tracedev', '-ldflags', '-X main.profile=test']),
            ):
                with self.subTest(profile=profile):
                    binary = root / profile
                    subprocess.run(['go', 'build', '-mod=readonly', *flags, '-o', binary, './cmd/trace-core'],
                                   cwd=ROOT / 'backend', env=dict(os.environ, GOTELEMETRY='off', GOENV='off'),
                                   timeout=90, check=True)
                    capture = root / f'{profile}.json'
                    wrapper = root / f'launch-{profile}'
                    wrapper.write_text(
                        f'#!{sys.executable}\n'
                        'import json, os, stat\n'
                        'from pathlib import Path\n'
                        'keys = ("HOME", "CFFIXED_USER_HOME", "DOCKER_HOST", "DOCKER_CONFIG", '
                        '"DOCKER_TLS_VERIFY", "TRACE_TEST_HOME", "SYNTHETIC_ENV_SECRET")\n'
                        'data = {key: os.environ.get(key) for key in keys}\n'
                        'data["mode"] = stat.S_IMODE(os.stat(data["HOME"]).st_mode)\n'
                        f'Path({str(capture)!r}).write_text(json.dumps(data))\n'
                        f'os.execv({str(binary)!r}, [{str(binary)!r}])\n'
                    )
                    wrapper.chmod(0o700)
                    env = dict(PATH=os.defpath, HOME=str(inherited_home), CFFIXED_USER_HOME=str(inherited_home),
                               DOCKER_HOST=f'unix://{socket_path}', DOCKER_CONFIG=str(inherited_config),
                               DOCKER_TLS_VERIFY='1', SYNTHETIC_ENV_SECRET='synthetic-value')
                    if os.getenv('TMPDIR'):
                        env['TMPDIR'] = os.environ['TMPDIR']
                    with patch.dict(os.environ, env, clear=True):
                        if profile == 'dev':
                            with self.assertRaisesRegex(ValueError, 'профиль test'):
                                with core(wrapper, cluster):
                                    self.fail('helper dev был передан вызывающему тесту')
                        else:
                            with core(wrapper, cluster) as client:
                                self.assertEqual(client.request('hello')['profile'], 'test')
                    effective = json.loads(capture.read_text())
                    self.assertEqual(effective['HOME'], effective['CFFIXED_USER_HOME'])
                    self.assertNotEqual(effective['HOME'], str(inherited_home))
                    self.assertNotEqual(effective['HOME'], str(cluster.home))
                    self.assertEqual(effective['mode'], 0o700)
                    self.assertFalse(Path(effective['HOME']).exists())
                    self.assertEqual(effective['DOCKER_HOST'], env['DOCKER_HOST'])
                    self.assertEqual(effective['TRACE_TEST_HOME'], str(cluster.home))
                    for key in ('DOCKER_CONFIG', 'DOCKER_TLS_VERIFY', 'SYNTHETIC_ENV_SECRET'):
                        self.assertIsNone(effective[key])
        self.assertFalse(Path(socket_path).exists())

    def test_remote_docker_host_is_rejected_even_with_a_context(self):
        local_docker = runpy.run_path(str(ROOT / 'tests/acceptance/04.py'))['local_docker']
        with patch.dict(os.environ, {'DOCKER_HOST': 'tcp://127.0.0.1:2375', 'DOCKER_CONTEXT': 'synthetic'},
                        clear=True):
            with self.assertRaisesRegex(ValueError, 'локальный Unix-сокет'):
                local_docker()


if __name__ == '__main__':
    unittest.main()
