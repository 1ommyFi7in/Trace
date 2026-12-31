from pathlib import Path
import ast,subprocess,sys
root=Path(__file__).resolve().parents[1]
def check(ok,message):
    if not ok: sys.exit(message)
for f in root.glob('scripts/*.sh'): subprocess.run(['bash','-n',str(f)],check=True)
for path in ('scripts','tests','tests/acceptance'):
    for f in (root/path).glob('*.py'): ast.parse(f.read_text(),filename=str(f))
tasks=sorted((root/'tasks').glob('*.md'))
check([t.name[:2] for t in tasks]==[f'{i:02d}' for i in range(1,37)],'Проверь нумерацию задач')
for task in tasks:
    check(all(h in task.read_text() for h in ('## Реализация','## Самопроверка','## Приёмка')),'Неполная задача '+task.name)
for f in ('Taskfile.yml','README.md','AGENTS.md','docs/ARCHITECTURE.md','docs/CONTRACTS.md','docs/TESTING.md','scripts/build.sh','infra/compose.yaml','backend/migrations/001_init.sql'):
    check((root/f).is_file(),f)
print(f'PASS: структура, {len(tasks)} задач, синтаксис Bash и Python')
