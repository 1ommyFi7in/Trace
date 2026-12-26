"""Simulate CLI exit statuses, never execute a model or change actual progress."""
import hashlib,json,os,subprocess,tempfile,shutil,unittest,sys
from pathlib import Path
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
            for task in (None, 'next', '02', '20', '21', '22'):
                with self.subTest(task=task):
                    if task is not None:
                        env['TASK'] = task
                    output = subprocess.check_output(
                        [sys.executable, 'scripts/agent.py', 'prompt'],
                        cwd=repo, env=env, text=True,
                    )
                    self.assertIn('«## Точка продолжения»', output)
                    self.assertIn('номер его строки в билете', output)
                    if task in ('02', '20', '21', '22'):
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

    def test_release_and_acceptance_order_for_tasks_10_through_22(self):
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
            commands = repo / 'commands'
            expected_make = [f'make {step}' for step in ('check', 'doctor', 'test-db', 'test-go',
                                                        'test-swift', 'debug', 'release')]
            for task in range(10, 23):
                with self.subTest(task=task):
                    result = subprocess.check_output(
                        driver + ['verify'], cwd=repo, env=dict(env, TASK=str(task)), text=True,
                    )
                    self.assertIn(f'PASS {task}', result)
                    self.assertEqual(commands.read_text().splitlines(), expected_make + [
                        f'acceptance {n:02d}' for n in range(2, task + 1)
                    ])
                    commands.unlink()
                    if task < 22:
                        prompt = subprocess.check_output(driver + ['prompt'], cwd=repo, env=env, text=True)
                        self.assertIn(f'make verify TASK={task + 1}', prompt)
            prompt = subprocess.check_output(driver + ['prompt'], cwd=repo, env=env, text=True)
            self.assertIn('Все задачи отмечены PASS', prompt)
            self.assertIn('make verify TASK=22', prompt)
            (repo / 'tasks/22-smart-input-security.md').rename(repo / 'tasks/23-smart-input-security.md')
            invalid = subprocess.run(driver + ['status'], cwd=repo, env=env, capture_output=True, text=True)
            self.assertNotEqual(invalid.returncode, 0)
            self.assertIn('Ожидались задачи 01–22', invalid.stderr)
if __name__=='__main__': unittest.main(verbosity=2)
