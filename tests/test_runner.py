"""Simulate CLI exit statuses, never execute a model or change actual progress."""
import hashlib,json,os,subprocess,tempfile,shutil,unittest
import base64
import runpy
from pathlib import Path
from threading import Thread
from types import SimpleNamespace
from unittest.mock import patch
ROOT=Path(__file__).resolve().parents[1]
class Runner(unittest.TestCase):
    def test_prompt_scope_and_task_selector(self):
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            (repo / 'scripts').mkdir()
            shutil.copyfile(ROOT / 'scripts/agent.py', repo / 'scripts/agent.py')
            shutil.copyfile(ROOT / 'Taskfile.yml', repo / 'Taskfile.yml')
            shutil.copytree(ROOT / 'tasks', repo / 'tasks')
            for default, override in [(None, None), ('next', None), ('02', None),
                                      *(('02', task) for task in ('03', '20', '21', '22', '23', '24', '25', '26', '27', '28', '29', '30', '31', '32', '33', '34', '35', '36', '37', '38', '39'))]:
                with self.subTest(default=default, override=override):
                    env = os.environ.copy()
                    env.pop('TASK', None)
                    if default:
                        env['TASK'] = default
                    task = override or default
                    command = ['task', 'prompt']
                    if override:
                        command.append(f'TASK={override}')
                    output = subprocess.check_output(
                        command, cwd=repo, env=env, text=True, stdin=subprocess.DEVNULL,
                    )
                    self.assertIn('«## Точка продолжения»', output)
                    self.assertIn('номер его строки в билете', output)
                    self.assertIn('Только перед выпуском', output)
                    self.assertIn('task verify-regression TASKS=', output)
                    self.assertIn('docs/TESTING.md', output)
                    if task not in (None, 'next'):
                        spec = next((repo / 'tasks').glob(f'{task}-*.md'))
                        self.assertIn(f'Выполни только задачу {task}.', output)
                        self.assertNotIn('После CHECKED или PASS продолжай', output)
                        self.assertIn(f'handoff/{int(task)-1:02d}.md', output)
                        self.assertIn(f'tasks/{spec.name}', output)
                        self.assertIn(f'task verify TASK={task}', output)
                    else:
                        self.assertIn('Начни с задачи 01.', output)
                        self.assertIn('После CHECKED или PASS продолжай по AGENTS.md', output)
                        self.assertNotIn('Выполни только задачу 01.', output)

    def test_engines(self):
        with tempfile.TemporaryDirectory() as td:
            repo=Path(td)/'Trace Example'
            (repo/'scripts').mkdir(parents=True)
            shutil.copyfile(ROOT/'scripts/agent.py',repo/'scripts/agent.py')
            shutil.copyfile(ROOT/'Taskfile.yml',repo/'Taskfile.yml')
            shutil.copytree(ROOT/'tasks',repo/'tasks')
            for cli in ['codex','claude','gemini']:
                with self.subTest(cli=cli):
                    app=Path(td)/cli
                    app.write_text('''#!/bin/bash
set -eu
printf "%s\\n" "$@" > arguments
if [[ -f nested ]]; then exit 1; fi
touch nested
task agent ENGINE="$(basename "$0")" 2> nested-error || exit 0
exit 1
''')
                    app.chmod(0o700)
                    (repo / 'nested').unlink(missing_ok=True)
                    env = dict(os.environ, PATH=td+os.pathsep+os.environ['PATH'])
                    env.pop('TRACE_AGENT_ACTIVE', None)
                    r = subprocess.run(
                        ['task', 'agent', f'ENGINE={cli}', 'MODEL=example-model', 'TASK=next', 'COUNT=20'],
                        cwd=repo, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL,
                    )
                    self.assertIn('Рекурсивный запуск task agent запрещён', (repo / 'nested-error').read_text())
                    self.assertNotEqual(r.returncode,0)
                    self.assertIn('Нет PASS',r.stderr)
                    args=(repo/'arguments').read_text()
                    self.assertIn('example-model',args)
                    self.assertIn('tasks/01-storage.md',args)
                    self.assertNotIn('tasks/02-core.md',args)
                    self.assertIn('Выполни только задачу 01.',args)
                    self.assertNotIn('После CHECKED или PASS продолжай',args)
                    self.assertFalse((repo/'.agent/01.json').exists())

    def driver_fixture(self, repo):
        # Only disposable CLI fixtures. Never launch Trace, model tools or Docker.
        (repo / 'scripts').mkdir()
        (repo / 'handoff').mkdir()
        shutil.copyfile(ROOT / 'scripts/agent.py', repo / 'scripts/agent.py')
        shutil.copyfile(ROOT / 'Taskfile.yml', repo / 'Taskfile.yml')
        shutil.copytree(ROOT / 'tasks', repo / 'tasks')
        acceptance = repo / 'tests/acceptance'
        acceptance.mkdir(parents=True)
        specs = sorted((repo / 'tasks').glob('*.md'))
        for spec in specs:
            task = spec.name[:2]
            (repo / 'handoff' / f'{task}.md').write_text(
                'STATUS: READY\n## Изменения\n## Проверки\n## Ограничения\n## Дальше\n'
            )
            if task != '01':
                (acceptance / f'{task}.py').write_text(
                    "import sys\nwith open('commands', 'a') as log:\n"
                    f"    print('acceptance {task}', *sys.argv[1:], file=log)\n"
                )
        task_cli = shutil.which('task')
        fake_task = repo / 'task'
        fake_task.write_text('#!/bin/sh\nprintf "task %s\\n" "$1" >> commands\n')
        fake_task.chmod(0o700)
        (repo / 'scripts/build.sh').write_text('echo "build $1" >> commands\n')
        env = dict(os.environ, PATH=str(repo)+os.pathsep+os.environ['PATH'], TASK='next')

        env.pop('TRACE_AGENT_ACTIVE', None)

        def invoke(*args, success=True):
            result = subprocess.run([task_cli, *args], cwd=repo, env=env, text=True, capture_output=True)
            self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
            return result.stdout + result.stderr

        return invoke, specs

    def test_regression_plan(self):
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            invoke, _ = self.driver_fixture(repo)
            commands = repo / 'commands'
            invoke('verify', 'TASK=39')
            commands.unlink()
            before = {p: p.read_bytes() for p in (repo / '.agent').rglob('*.json')}
            for command in ('verify', 'verify-release'):
                with self.subTest(command=command):
                    output = invoke(command, 'TASKS=19,26', success=False)
                    self.assertIn('task verify-regression', output)
                    self.assertFalse(commands.exists())
            for args in [(), ('TASKS=',), ('TASKS=10,',), ('TASKS=00',), ('TASKS=39,40',),
                         ('TASKS=10,10',), ('TASKS=3',), ('TASKS=01, 02',), ('TASKS=10', 'TASK=19')]:
                with self.subTest(args=args):
                    invoke('verify-regression', *args, success=False)
                    self.assertFalse(commands.exists())
            for selection, expected in {
                '01': ['task test-db'],
                '02,14,17': ['acceptance 02', 'acceptance 14', 'acceptance 17'],
                '03': ['task debug', 'acceptance 03'],
                '05': ['task debug', 'acceptance 05'],
                '09': ['task debug', 'task release', 'acceptance 09 --built'],
                '19,26,39': ['build smoke', 'acceptance 19 --built', 'acceptance 26 --built', 'acceptance 39 --built'],
                '01,03,05,07,09,10,20,39': [
                    'task test-db', 'task debug', 'task release', 'build smoke',
                    'acceptance 03 --quick-check', 'acceptance 05 --inbox-only', 'acceptance 07',
                    'acceptance 09 --built', 'acceptance 10 --built', 'acceptance 20 --built',
                    'acceptance 39 --built',
                ],
            }.items():
                with self.subTest(selection=selection):
                    invoke('verify-regression', f'TASKS={selection}')
                    self.assertEqual(commands.read_text().splitlines(), expected)
                    commands.unlink()
            (repo / 'tests/acceptance/19.py').write_text('raise SystemExit(7)\n')
            invoke('verify-regression', 'TASKS=02,19,39', success=False)
            self.assertEqual(commands.read_text().splitlines(), ['build smoke', 'acceptance 02'])
            self.assertEqual(before, {p: p.read_bytes() for p in (repo / '.agent').rglob('*.json')})

    def test_targeted_and_release_plans(self):
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            invoke, specs = self.driver_fixture(repo)
            commands = repo / 'commands'
            status = invoke('status')
            for spec in specs:
                self.assertIn(f'OPEN {spec.stem}', status)
            for task, expected in {
                '01': ['task test-db'], '05': ['task debug', 'acceptance 05'],
                '10': ['task release', 'acceptance 10'], '26': ['acceptance 26'],
                '27': ['acceptance 27'], '28': ['acceptance 28'], '29': ['acceptance 29'],
                '30': ['acceptance 30'], '31': ['acceptance 31'], '32': ['acceptance 32'],
                '33': ['acceptance 33'],
                '34': ['acceptance 34'],
                '35': ['acceptance 35'],
                '36': ['acceptance 36'],
                '37': ['acceptance 37'],
                '38': ['acceptance 38'],
                '39': ['acceptance 39'],
            }.items():
                with self.subTest(task=task):
                    self.assertIn(f'CHECKED {task}', invoke('verify', f'TASK={task}'))
                    self.assertEqual(commands.read_text().splitlines(), expected)
                    commands.unlink()
                    self.assertFalse((repo / f'.agent/{task}.json').exists())
                    self.assertIn(f'CHECKED {task}-', invoke('status'))
            invoke('verify', 'TASK=40', success=False)
            invoke('verify-release', 'TASK=05', success=False)
            self.assertFalse(commands.exists())

            # A local success advances only when the current spec and handoff remain valid.
            self.assertIn('Начни с задачи 02.', invoke('prompt'))
            handoff = repo / 'handoff/01.md'
            ready = handoff.read_text()
            handoff.write_text(ready.replace('READY', 'BLOCKED'))
            self.assertIn('Начни с задачи 01.', invoke('prompt'))
            invoke('verify-release', success=False)
            handoff.write_text(ready)
            first = specs[0].read_text()
            specs[0].write_text(first + '\nchanged')
            self.assertIn('Начни с задачи 01.', invoke('prompt'))
            specs[0].write_text(first)

            # Simulate the CLI in this disposable checkout. A child exiting with failure
            # after its own successful test cannot authorize another model session.
            child = repo / 'codex'
            child.write_text('#!/bin/sh\nset -e\npython3 scripts/agent.py verify\n'
                             'if test -f abort; then exit 8; fi\n')
            child.chmod(0o700)
            batch = invoke('agent', 'ENGINE=codex', 'COUNT=2')
            self.assertIn('START 02', batch)
            self.assertIn('START 03', batch)
            self.assertEqual(commands.read_text().splitlines(),
                             ['acceptance 02', 'task debug', 'acceptance 03'])
            (repo / 'abort').touch()
            aborted = invoke('agent', 'ENGINE=codex', 'COUNT=2', success=False)
            self.assertIn('START 04', aborted)
            self.assertNotIn('START 06', aborted)
            self.assertIn('Начни с задачи 04.', invoke('prompt'))
            commands.unlink()

            release = invoke('verify-release')
            expected = [f'task {step}' for step in ('check', 'doctor', 'test-db', 'test-go',
                                                    'test-swift', 'debug', 'release')]
            expected.append('build smoke')
            for n in range(2, 40):
                option = {3: ' --quick-check', 5: ' --inbox-only'}.get(n, '')
                if n >= 9 and n not in (14, 17):
                    option = ' --built'
                expected.append(f'acceptance {n:02d}{option}')
            self.assertEqual(commands.read_text().splitlines(), expected)
            self.assertIn('Все задачи отмечены PASS', invoke('prompt'))
            for spec in specs:
                task = spec.name[:2]
                self.assertIn(f'PASS {task}', release)
                stamp = json.loads((repo / f'.agent/{task}.json').read_text())
                self.assertEqual(stamp['spec'], hashlib.sha256(spec.read_bytes()).hexdigest())

            # Never stamp a partial run or destroy the previous successful release evidence.
            before = {p: p.read_bytes() for p in (repo / '.agent').glob('*.json')}
            invoke('verify-regression', 'TASKS=10,19,26')
            self.assertEqual(before, {p: p.read_bytes() for p in (repo / '.agent').rglob('*.json')})
            (repo / 'tests/acceptance/02.py').write_text('raise SystemExit(7)\n')
            invoke('verify', 'TASK=02', success=False)
            self.assertIn('Начни с задачи 02.', invoke('prompt'))
            invoke('verify-release', success=False)
            self.assertEqual(before, {p: p.read_bytes() for p in (repo / '.agent').glob('*.json')})
            (repo / 'tasks/25-impeccable-workspace.md').rename(repo / 'tasks/40-impeccable-workspace.md')
            self.assertIn('Ожидались задачи 01–39', invoke('status', success=False))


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

    def test_missing_scene_requests_window_once_and_preserves_original_pid(self):
        run = runpy.run_path(str(ROOT / 'tests/acceptance/10.py'))['run_smoke_process']
        app = self.root / 'Contents/MacOS/Trace'
        app.write_text('''#!/bin/bash
set -eu
echo $$ >> "$2/starts"
for i in {1..100}; do
    if test -f "$2/opened"; then echo $$ > "$2/ui-pid"; exit 0; fi
    sleep 0.02
done
exit 2
''')
        with patch('subprocess.run', side_effect=lambda *a, **kw: (self.root / 'opened').touch()) as reopen:
            run(self.root, self.root, dict(os.environ), launch_wait=0.1).check_returncode()
            reopen.assert_called_once_with(['/usr/bin/open', '-a', self.root], check=True, timeout=5)
        self.assertEqual((self.root / 'starts').read_text(), (self.root / 'ui-pid').read_text())
        app.write_text('#!/bin/sh\necho $$ > "$2/ui-pid"\nsleep 0.4\nexit 3\n')
        with patch('subprocess.run') as reopen:
            self.assertEqual(run(self.root, self.root, dict(os.environ), launch_wait=0.2).returncode, 3)
            reopen.assert_not_called()

    def test_launchservices_exit_requires_process_to_disappear(self):
        exited = runpy.run_path(str(ROOT / 'tests/acceptance/03.py'))['child_exited']
        with subprocess.Popen(['/bin/sleep', '0.25']) as child:
            reaper = Thread(target=child.wait)
            reaper.start()
            self.assertFalse(exited(child.pid, timeout=0.01))
            self.assertTrue(exited(child.pid))
            reaper.join()
        self.assertFalse(exited(os.getpid(), timeout=0.05))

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
