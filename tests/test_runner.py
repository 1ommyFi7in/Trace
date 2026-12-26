"""Simulate CLI exit statuses, never execute a model or change actual progress."""
import hashlib,json,os,subprocess,tempfile,shutil,unittest,sys
import base64
import runpy
from pathlib import Path
from types import SimpleNamespace
ROOT=Path(__file__).resolve().parents[1]
class Runner(unittest.TestCase):
    def test_prompt_scope(self):
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            (repo / 'scripts').mkdir()
            shutil.copyfile(ROOT / 'scripts/agent.py', repo / 'scripts/agent.py')
            shutil.copytree(ROOT / 'tasks', repo / 'tasks')
            env = os.environ.copy()
            env.pop('TASK', None)
            for task in (None, 'next', '02', '20', '21', '22', '23', '24'):
                with self.subTest(task=task):
                    if task is not None:
                        env['TASK'] = task
                    output = subprocess.check_output(
                        [sys.executable, 'scripts/agent.py', 'prompt'],
                        cwd=repo, env=env, text=True,
                    )
                    self.assertIn('«## Точка продолжения»', output)
                    self.assertIn('номер его строки в билете', output)
                    if task in ('02', '20', '21', '22', '23', '24'):
                        self.assertIn(f'Выполни только задачу {task}.', output)
                        self.assertNotIn('После PASS продолжай', output)
                        if task == '20':
                            self.assertIn('handoff/19.md', output)
                            self.assertIn('tasks/20-macos27-liquid-glass.md', output)
                            self.assertIn('make verify TASK=20', output)
                        if task == '21':
                            self.assertIn('handoff/20.md', output)
                            self.assertIn('tasks/21-workspace-design.md', output)
                            self.assertIn('make verify TASK=21', output)
                        if task == '22':
                            self.assertIn('handoff/21.md', output)
                            self.assertIn('tasks/22-smart-input-security.md', output)
                            self.assertIn('make verify TASK=22', output)
                        if task == '23':
                            self.assertIn('handoff/22.md', output)
                            self.assertIn('tasks/23-project-summary.md', output)
                            self.assertIn('make verify TASK=23', output)
                        if task == '24':
                            self.assertIn('handoff/23.md', output)
                            self.assertIn('tasks/24-planning-tools.md', output)
                            self.assertIn('make verify TASK=24', output)
                    else:
                        self.assertIn('Начни с задачи 01.', output)
                        self.assertIn('После PASS продолжай по AGENTS.md', output)
                        self.assertNotIn('Выполни только задачу 01.', output)

    def test_engines(self):
        with tempfile.TemporaryDirectory() as td:
            repo=Path(td)/'Trace Example'
            (repo/'scripts').mkdir(parents=True)
            shutil.copyfile(ROOT/'scripts/agent.py',repo/'scripts/agent.py')
            shutil.copytree(ROOT/'tasks',repo/'tasks')
            for cli in ['codex','claude','gemini']:
                with self.subTest(cli=cli):
                    app=Path(td)/cli
                    app.write_text('#!/bin/bash\nset -eu\nprintf "%s\\n" "$@" > arguments\n')
                    app.chmod(0o700)
                    env=dict(os.environ,PATH=td+os.pathsep+os.environ['PATH'],ENGINE=cli,MODEL='example-model',TASK='next',COUNT='20')
                    r=subprocess.run([sys.executable,'scripts/agent.py','agent'],cwd=repo,env=env,capture_output=True,text=True)
                    self.assertNotEqual(r.returncode,0)
                    self.assertIn('Нет PASS',r.stderr)
                    args=(repo/'arguments').read_text()
                    self.assertIn('example-model',args)
                    self.assertIn('tasks/01-storage.md',args)
                    self.assertNotIn('tasks/02-core.md',args)
                    self.assertIn('Выполни только задачу 01.',args)
                    self.assertNotIn('После PASS продолжай',args)
                    self.assertFalse((repo/'.agent/01.json').exists())

    def test_release_and_acceptance_order_for_tasks_10_through_24(self):
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            (repo / 'scripts').mkdir()
            shutil.copyfile(ROOT / 'scripts/agent.py', repo / 'scripts/agent.py')
            shutil.copytree(ROOT / 'tasks', repo / 'tasks')
            (repo / '.agent').mkdir()
            (repo / 'handoff').mkdir()
            acceptance = repo / 'tests/acceptance'
            acceptance.mkdir(parents=True)
            for spec in sorted((repo / 'tasks').glob('*.md')):
                task = spec.name[:2]
                (repo / 'handoff' / f'{task}.md').write_text(
                    'STATUS: READY\n## Изменения\n## Проверки\n## Ограничения\n## Дальше\n'
                )
                if task < '10':
                    (repo / '.agent' / f'{task}.json').write_text(json.dumps({
                        'result': 'PASS', 'spec': hashlib.sha256(spec.read_bytes()).hexdigest(),
                    }))
                if task != '01':
                    (acceptance / f'{task}.py').write_text(
                        f"with open('commands', 'a') as log:\n    log.write('acceptance {task}\\n')\n"
                    )
            fake_make = repo / 'make'
            fake_make.write_text('#!/bin/sh\nprintf "make %s\\n" "$1" >> commands\n')
            fake_make.chmod(0o700)
            driver = [sys.executable, 'scripts/agent.py']
            env = dict(os.environ, PATH=td+os.pathsep+os.environ['PATH'], TASK='next')
            status = subprocess.check_output(driver + ['status'], cwd=repo, env=env, text=True)
            self.assertIn('OPEN 11-liquid-glass', status)
            self.assertIn('OPEN 12-usability', status)
            self.assertIn('OPEN 13-macos-layout', status)
            self.assertIn('OPEN 14-meeting-import', status)
            self.assertIn('OPEN 15-reminders', status)
            self.assertIn('OPEN 16-focus-markdown', status)
            self.assertIn('OPEN 17-obsidian-import', status)
            self.assertIn('OPEN 18-adaptive-workspace', status)
            self.assertIn('OPEN 19-shared-search', status)
            self.assertIn('OPEN 20-macos27-liquid-glass', status)
            self.assertIn('OPEN 21-workspace-design', status)
            self.assertIn('OPEN 22-smart-input-security', status)
            self.assertIn('OPEN 23-project-summary', status)
            self.assertIn('OPEN 24-planning-tools', status)
            commands = repo / 'commands'
            expected_make = [f'make {step}' for step in ('check', 'doctor', 'test-db', 'test-go',
                                                        'test-swift', 'debug', 'release')]
            for task in range(10, 25):
                with self.subTest(task=task):
                    result = subprocess.check_output(
                        driver + ['verify'], cwd=repo, env=dict(env, TASK=str(task)), text=True,
                    )
                    self.assertIn(f'PASS {task}', result)
                    self.assertEqual(commands.read_text().splitlines(), expected_make + [
                        f'acceptance {n:02d}' for n in range(2, task + 1)
                    ])
                    commands.unlink()
                    if task < 24:
                        prompt = subprocess.check_output(driver + ['prompt'], cwd=repo, env=env, text=True)
                        self.assertIn(f'make verify TASK={task + 1}', prompt)
            prompt = subprocess.check_output(driver + ['prompt'], cwd=repo, env=env, text=True)
            self.assertIn('Все задачи отмечены PASS', prompt)
            self.assertIn('make verify TASK=24', prompt)
            (repo / 'tasks/24-planning-tools.md').rename(repo / 'tasks/25-planning-tools.md')
            invalid = subprocess.run(driver + ['status'], cwd=repo, env=env, capture_output=True, text=True)
            self.assertNotEqual(invalid.returncode, 0)
            self.assertIn('Ожидались задачи 01–24', invalid.stderr)


class SmokeRunner(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.artifacts = self.root / 'artifacts'
        self.launch = runpy.run_path(str(ROOT / 'tests/acceptance/10.py'))['launch_smoke']
        executable = self.root / 'Contents/MacOS/Trace'
        executable.parent.mkdir(parents=True)
        executable.write_text("""#!/bin/sh
set -eu
cp "$0.json" "$2/ui-result.json"
cp "$0.png" "$2/failed.png"
exit 1
""")
        executable.chmod(0o700)
        self.report = executable.with_suffix('.json')
        self.image = executable.with_suffix('.png')
        self.image.write_bytes(base64.b64decode(
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII='
        ))

    def launch_failed_app(self, report):
        self.report.write_text(json.dumps(report))
        cluster = SimpleNamespace(home=self.root, port=12345, project='trace_test_000000000001')
        self.launch(self.root, cluster, self.root, 'work-tools', 'unix:///dev/null', self.artifacts)

    def test_failed_smoke_preserves_report_and_image(self):
        with self.assertRaisesRegex(AssertionError, 'work-tools: synthetic_failure, код 1'):
            self.launch_failed_app({'ok': False, 'check': 'synthetic_failure'})
        target = self.artifacts / 'work-tools'
        self.assertEqual((target / 'ui-result.json').read_bytes(), self.report.read_bytes())
        self.assertEqual((target / 'failed.png').read_bytes(), self.image.read_bytes())

    def test_successful_report_cannot_mask_nonzero_exit(self):
        with self.assertRaises(subprocess.CalledProcessError) as failure:
            self.launch_failed_app({'ok': True, 'profile': 'test', 'snapshot': {}})
        self.assertEqual(failure.exception.returncode, 1)


if __name__=='__main__': unittest.main(verbosity=2)
