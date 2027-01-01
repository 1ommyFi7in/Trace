#!/usr/bin/env python3
"""One task per fresh model session. Never interpret model text as shell commands."""
import datetime, hashlib, json, os, re, subprocess, sys
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
os.chdir(ROOT)
QUEUE=sorted(Path('tasks').glob('[0-9][0-9]-*.md'))
STATE=Path('.agent')
LAST_TASK=39
def demand(ok,msg):
    if not ok: raise SystemExit(msg)
def num(task): return task.name[:2]
def evidence(t): return STATE/(num(t)+'.json')
def handoff(t): return Path('handoff')/(num(t)+'.md')


def local_evidence(t):
    return STATE / 'checked' / f'{num(t)}.json'


def spec(t):
    return hashlib.sha256(t.read_bytes()).hexdigest()


def handoff_ready(t):
    path = handoff(t)
    if not path.is_file():
        return False
    lines = [line.strip() for line in path.read_text().splitlines()]
    return ([line for line in lines if line.startswith('STATUS:')] == ['STATUS: READY']
            and all(k in lines for k in ('## Изменения', '## Проверки', '## Ограничения', '## Дальше')))


def record(path, t, result, checks, digest):
    path.parent.mkdir(parents=True, exist_ok=True)
    data = dict(result=result, task=num(t), time=datetime.datetime.now(datetime.timezone.utc).isoformat(),
                checks=checks, spec=digest)
    tmp = path.with_suffix(f'.{os.getpid()}.tmp')
    tmp.write_text(json.dumps(data, indent=2))
    tmp.replace(path)


def status(t):
    if not handoff_ready(t):
        return 'OPEN'
    digest = spec(t)
    local = local_evidence(t)
    checked = False
    if local.is_file():
        current = json.loads(local.read_text())
        if current.get('spec') == digest:
            # An interrupted retry must not advance the queue on stale evidence.
            if current.get('result') != 'CHECKED':
                return 'OPEN'
            checked = True
    if evidence(t).is_file():
        release = json.loads(evidence(t).read_text())
        if release.get('result') == 'PASS' and release.get('spec') == digest:
            return 'PASS'
    return 'CHECKED' if checked else 'OPEN'


def select():
    name=os.getenv('TASK','next')
    if name=='next': return next((t for t in QUEUE if status(t) == 'OPEN'),None)
    t=next((x for x in QUEUE if num(x)==name),None)
    demand(t,'Нет такой задачи. Используй TASK=01, 02 …')
    return t
def prompt(t, *, continue_queue=False):
    pos=QUEUE.index(t)
    prev=handoff(QUEUE[pos-1]) if pos else 'docs/ARCHITECTURE.md'
    scope = f'Выполни только задачу {num(t)}.'
    if continue_queue:
        scope = (
            f'Начни с задачи {num(t)}. После CHECKED или PASS продолжай по AGENTS.md '
            'до конца очереди или реального блокера.'
        )
    return f"""Работай в текущем репозитории Trace. Прочитай AGENTS.md, README.md, docs/ARCHITECTURE.md,
docs/CONTRACTS.md, docs/TESTING.md{', '+str(prev) if pos else ''} и {t}. {scope}
Перед каждым шагом, включая подготовку к финальной проверке, сверяй и обновляй раздел
«## Точка продолжения» в текущем билете. Укажи следующий шаг и актуальный номер его строки в билете.
Проверь реальный код и состояние git. Сохрани чужие изменения. Напиши тесты, реализуй,
запусти проверки, разбери ошибки и исправь причины. Подготовь {handoff(t)}, включая
результаты и ограничения. Для отдельного сценария запусти task verify TASK={num(t)}.
Проверь CHECKED или PASS через task status. Для CHECKED нужен handoff со статусом READY.
Выбери регрессионные сценарии по рискам изменений согласно docs/TESTING.md.
Для поднабора используй task verify-regression TASKS=10,19,26 с нужными номерами.
Только перед выпуском и по отдельному запросу используй task verify-release
для полного прогона и общего PASS. Если окружение не позволяет
проверить результат, опиши BLOCKED и точную команду для повтора. Не редактируй .agent,
не запускай рекурсивно task agent. Не трогай prod и личные данные.\n\n"""+t.read_text()


# Tickets with a signed smoke app. CLI invocations build it by default. A release
# reuses only the binaries built earlier in this same, sequential invocation.
SMOKE = {10, 11, 12, 13, 15, 16, 18, 19, *range(20, LAST_TASK + 1)}
DEBUG = {3, 5, 7}
RELEASE = {10, 11, 12, 13, 20}


def acceptance(n, *flags):
    script = Path('tests/acceptance') / f'{n:02d}.py'
    demand(script.is_file(), f'Нет приёмочного теста {script}')
    return [sys.executable, str(script), *flags]


def selected_checks(n):
    if n == 1:
        return [['task', 'test-db']]
    cmds = []
    if n in DEBUG:
        cmds.append(['task', 'debug'])
    if n in RELEASE:
        cmds.append(['task', 'release'])
    return [*cmds, acceptance(n)]


def acceptance_checks(numbers):
    cmds = []
    for n in sorted(numbers - {1}):
        # 05 normally replays 03 with quick entry. Exercise both in one launch.
        flags = []
        if {3, 5} <= numbers and n in (3, 5):
            flags.append('--quick-check' if n == 3 else '--inbox-only')
        if n == 9 or n in SMOKE:
            flags.append('--built')
        cmds.append(acceptance(n, *flags))
    return cmds


def regression_checks():
    demand(os.getenv('TASK', 'next') == 'next', 'Для регрессии укажи только TASKS')
    names = os.getenv('TASKS', '').split(',')
    known = {num(t) for t in QUEUE}
    demand(len(names) == len(set(names)) and all(name in known for name in names),
           f'Укажи уникальные номера 01–{LAST_TASK} через запятую, например TASKS=10,19,26')
    numbers = {int(name) for name in names}
    cmds = []
    if 1 in numbers:
        cmds.append(['task', 'test-db'])
    if numbers & (DEBUG | {9}):
        cmds.append(['task', 'debug'])
    if numbers & (RELEASE | {9}):
        cmds.append(['task', 'release'])
    if numbers & SMOKE:
        cmds.append(['bash', 'scripts/build.sh', 'smoke'])
    return cmds + acceptance_checks(numbers)


def release_checks():
    cmds = [['task', step] for step in
            ('check', 'doctor', 'test-db', 'test-go', 'test-swift', 'debug', 'release')]
    cmds.append(['bash', 'scripts/build.sh', 'smoke'])
    return cmds + acceptance_checks(set(range(2, LAST_TASK + 1)))


def release_specs():
    for t in QUEUE:
        demand(handoff_ready(t), f'Нужен {handoff(t)} по шаблону со статусом READY')
    return {num(t): spec(t) for t in QUEUE}


def execute(cmds):
    for cmd in cmds:
        print('+', ' '.join(cmd), flush=True)
        subprocess.run(cmd, check=True)


def verify(t=None, *, release=False):
    if release:
        specs = release_specs()
        cmds = release_checks()
    else:
        digest = spec(t)
        record(local_evidence(t), t, 'OPEN', [], digest)
        cmds = selected_checks(int(num(t)))
    execute(cmds)
    if not release:
        demand(spec(t) == digest, 'Билет изменён во время проверки')
        record(local_evidence(t), t, 'CHECKED', cmds, digest)
        if handoff_ready(t):
            print(f'CHECKED {num(t)} — проверен один сценарий')
        else:
            print(f'OK {num(t)} — сценарий пройден. Билет OPEN до готовности {handoff(t)}')
        return
    demand(specs == release_specs(), 'Во время прогона изменились билеты')
    # A fresh checkout needs one pass over the suite, without cumulative runs.
    for task in QUEUE:
        record(evidence(task), task, 'PASS', cmds, specs[num(task)])
        local_evidence(task).unlink(missing_ok=True)
        print('PASS', num(task))


def run():
    demand([num(t) for t in QUEUE]==[f'{i:02d}' for i in range(1,LAST_TASK+1)],
           f'Ожидались задачи 01–{LAST_TASK}')
    action=sys.argv[1]
    if action=='status':
        for t in QUEUE: print(status(t), t.stem)
        return
    if action == 'verify':
        demand(not os.getenv('TASKS'), 'Для списка TASKS используй task verify-regression TASKS=19,26')
    if action == 'verify' and sys.argv[2:] == ['--release']:
        demand(os.getenv('TASK', 'next') == 'next', 'Для проверки выпуска убери TASK=NN')
        verify(release=True)
        return
    demand(len(sys.argv) == 2, 'Проверь аргументы команды')
    if action == 'verify-regression':
        execute(regression_checks())
        return
    t=select()
    if not t:
        if all(status(t) == 'PASS' for t in QUEUE):
            print('Все задачи отмечены PASS.')
        else:
            print('В очереди нет OPEN. Выбери проверки по рискам изменений согласно docs/TESTING.md.')
        return
    if action=='prompt':
        print(prompt(t, continue_queue=os.getenv('TASK','next')=='next'))
        return
    if action=='verify': verify(t); return
    demand(action=='agent','Недопустимая команда')
    demand(not os.getenv('TRACE_AGENT_ACTIVE'),'Рекурсивный запуск task agent запрещён')
    engine=os.getenv('ENGINE','codex')
    model=os.getenv('MODEL','')
    adapters={'codex':['codex','exec','--sandbox','workspace-write'],
              'claude':['claude','-p'],'gemini':['gemini','-p']}
    demand(engine in adapters,'Для другого клиента используй task prompt')
    count=int(os.getenv('COUNT','1'))
    demand(1<=count<=LAST_TASK and (count==1 or os.getenv('TASK','next')=='next'),
           f'COUNT=1..{LAST_TASK} только c TASK=next')
    for _ in range(count):
        t=select()
        if not t: break
        demand(all(status(p) != 'OPEN' for p in QUEUE[:QUEUE.index(t)]),'Не пройдены предыдущие задачи')
        flags=['--model',model] if model else []
        cmd=adapters[engine]+flags+[prompt(t)] if engine=='codex' else [engine]+flags+['-p',prompt(t)]
        print('START',num(t),engine,model or 'default',flush=True)
        record(local_evidence(t), t, 'OPEN', [], spec(t))
        try:
            subprocess.run(cmd, check=True, env=dict(os.environ, TRACE_AGENT_ACTIVE='1'))
            demand(status(t) != 'OPEN', f'Нет PASS или CHECKED для {num(t)}. Нужны проверка и handoff READY.')
        except (OSError, subprocess.CalledProcessError):
            record(local_evidence(t), t, 'OPEN', [], spec(t))
            raise


if __name__=='__main__':
    try: run()
    except (OSError,subprocess.CalledProcessError) as e:
        print('BLOCKED:',e,file=sys.stderr)
        sys.exit(1)
