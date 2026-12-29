#!/usr/bin/env python3
"""One task per fresh model session. Never interpret model text as shell commands."""
import datetime, hashlib, json, os, re, subprocess, sys
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
os.chdir(ROOT)
QUEUE=sorted(Path('tasks').glob('[0-9][0-9]-*.md'))
STATE=Path('.agent')
LAST_TASK=26
def demand(ok,msg):
    if not ok: raise SystemExit(msg)
def num(task): return task.name[:2]
def evidence(t): return STATE/(num(t)+'.json')
def handoff(t): return Path('handoff')/(num(t)+'.md')
def passed(t):
    if not evidence(t).exists() or not handoff(t).is_file(): return False
    r=json.loads(evidence(t).read_text())
    return r.get('result')=='PASS' and r.get('spec')==hashlib.sha256(t.read_bytes()).hexdigest()
def select():
    name=os.getenv('TASK','next')
    if name=='next': return next((t for t in QUEUE if not passed(t)),None)
    t=next((x for x in QUEUE if num(x)==name),None)
    demand(t,'Нет такой задачи. Используй TASK=01, 02 …')
    return t
def prompt(t, *, continue_queue=False):
    pos=QUEUE.index(t)
    prev=handoff(QUEUE[pos-1]) if pos else 'docs/ARCHITECTURE.md'
    scope = f'Выполни только задачу {num(t)}.'
    if continue_queue:
        scope = (
            f'Начни с задачи {num(t)}. После PASS продолжай по AGENTS.md '
            'до конца очереди или реального блокера.'
        )
    return f"""Работай в текущем репозитории Trace. Прочитай AGENTS.md, README.md, docs/ARCHITECTURE.md,
docs/CONTRACTS.md, docs/TESTING.md{', '+str(prev) if pos else ''} и {t}. {scope}
Перед каждым шагом, включая подготовку к финальной проверке, сверяй и обновляй раздел
«## Точка продолжения» в текущем билете. Укажи следующий шаг и актуальный номер его строки в билете.
Проверь реальный код и состояние git. Сохрани чужие изменения. Напиши тесты, реализуй,
запусти проверки, разбери ошибки и исправь причины. Подготовь {handoff(t)}, включая
результаты и ограничения. Запусти task verify TASK={num(t)}. Если окружение не позволяет
проверить результат, опиши BLOCKED и точную команду для повтора. Не редактируй .agent,
не запускай рекурсивно task agent. Не трогай prod и личные данные.\n\n"""+t.read_text()
def verify(t):
    n=int(num(t))
    STATE.mkdir(exist_ok=True)
    evidence(t).unlink(missing_ok=True)
    demand(all(passed(p) for p in QUEUE[:n-1]),'Сначала пройди предыдущие задачи')
    cmds=[['task','check'],['task','doctor'],['task','test-db']]
    if n>=2: cmds.append(['task','test-go'])
    if n>=3: cmds.extend([['task','test-swift'],['task','debug']])
    if n>=10: cmds.append(['task','release'])
    for i in range(2,n+1):
        script=Path('tests/acceptance')/f'{i:02d}.py'
        demand(script.is_file(),f'Нет приёмочного теста {script}')
        cmds.append([sys.executable,str(script)])
    for c in cmds:
        print('+',' '.join(c),flush=True)
        subprocess.run(c,check=True)
    h=handoff(t)
    demand(h.is_file() and all(k in h.read_text() for k in ('## Изменения','## Проверки','## Ограничения','## Дальше')),'Нужен handoff по шаблону')
    demand('STATUS: READY' in h.read_text() and 'STATUS: BLOCKED' not in h.read_text(),'Задача заблокирована')
    data=dict(result='PASS',task=num(t),time=datetime.datetime.now(datetime.timezone.utc).isoformat(),
              checks=cmds,spec=hashlib.sha256(t.read_bytes()).hexdigest())
    tmp=STATE/(num(t)+'.tmp')
    tmp.write_text(json.dumps(data,indent=2))
    tmp.replace(evidence(t))
    print('PASS',num(t))
def run():
    demand([num(t) for t in QUEUE]==[f'{i:02d}' for i in range(1,LAST_TASK+1)],
           f'Ожидались задачи 01–{LAST_TASK}')
    action=sys.argv[1]
    if action=='status':
        for t in QUEUE: print('PASS' if passed(t) else 'OPEN',t.stem)
        return
    t=select()
    if not t: print(f'Все задачи отмечены PASS. Для регрессии: task verify TASK={LAST_TASK}'); return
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
        demand(all(passed(p) for p in QUEUE[:QUEUE.index(t)]),'Не пройдены предыдущие задачи')
        flags=['--model',model] if model else []
        cmd=adapters[engine]+flags+[prompt(t)] if engine=='codex' else [engine]+flags+['-p',prompt(t)]
        print('START',num(t),engine,model or 'default',flush=True)
        evidence(t).unlink(missing_ok=True)
        subprocess.run(cmd,check=True,env=dict(os.environ,TRACE_AGENT_ACTIVE='1'))
        demand(passed(t),f'Нет PASS. Проверь handoff, изменения и запусти task verify TASK={num(t)} в разрешённой среде.')
if __name__=='__main__':
    try: run()
    except (OSError,subprocess.CalledProcessError) as e:
        print('BLOCKED:',e,file=sys.stderr)
        sys.exit(1)
