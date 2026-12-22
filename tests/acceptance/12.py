#!/usr/bin/env python3
"""Exercise the daily overview, search and edit flow in an isolated native window."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
QA = ROOT / 'build/qa/12'
SUPPORT = runpy.run_path(str(ROOT / 'tests/acceptance/11.py'))
TRACE, require = SUPPORT['TRACE'], SUPPORT['require']
Cluster, dispose_and_check = SUPPORT['Cluster'], SUPPORT['dispose_and_check']


def run(artifacts, before):
    os.umask(0o077)
    host = TRACE['local_docker']()
    subprocess.run(['bash', 'scripts/build.sh', 'smoke'], cwd=ROOT, env=dict(os.environ, GOTELEMETRY='off'),
                   check=True, timeout=180)
    app = ROOT / 'build/smoke/Trace Smoke.app'
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', app], check=True, timeout=20)
    sdk = SUPPORT['linked_sdk'](app / 'Contents/MacOS/Trace')
    with tempfile.TemporaryDirectory(prefix='trace-core-test-') as temporary, contextlib.ExitStack() as stack:
        root = Path(temporary).resolve()
        release = SUPPORT['check_release_sdk'](root, sdk)
        cluster = Cluster('test', root / 'Usability')
        stack.callback(dispose_and_check, cluster)
        cluster.start()
        (cluster.home / '.trace-test').write_text(f'Trace test profile\n{cluster.port}\n')
        files = root / 'Fixture files'
        files.mkdir()
        (files / 'Synthetic attachment.txt').write_text('Trace 12 synthetic fixture\n')
        state = TRACE['launch_smoke'](app, cluster, files, 'usability', host, artifacts)
        require(state == dict(overview='empty+filled+public', capture='keyboard', navigation='record+return',
                              filter='local', draft='retained+saved', theme='light+dark+contrast', size='wide+narrow'),
                'Не пройдены шаги обзора и редактора')
        database = cluster.state()['database']
        require(cluster.sql("SELECT count(*) FROM entries WHERE body='Подготовить план релиза к пятнице';", database) == '1',
                'Правка не сохранена в PostgreSQL')
        require(cluster.sql("SELECT count(*) FROM entries WHERE private AND body='Личная заметка о встрече';", database) == '1',
                'Не было личной записи для проверки разделения')
    names = ('overview-empty-light', 'overview-filled-light', 'overview-narrow-dark', 'overview-contrast',
             'inbox-filtered', 'inbox-saved')
    images = {name: SUPPORT['describe'](artifacts / 'usability' / (name + '.png')) for name in names}
    require(images['overview-filled-light']['width'] > images['overview-narrow-dark']['width'] * 1.4,
            'Не проверены широкая и узкая компоновка')
    require(images['overview-contrast']['sha256'] != images['overview-narrow-dark']['sha256'],
            'Контрастное окно не изменилось')
    baseline = {}
    for old_name, new in (('wide-light.png', 'overview-filled-light'), ('narrow-dark.png', 'overview-narrow-dark'),
                          ('inbox-edited.png', 'inbox-saved')):
        old = before / old_name
        if old.is_file():
            baseline[old_name] = SUPPORT['describe'](old)
            require(baseline[old_name]['sha256'] != images[new]['sha256'], 'Снимок прежнего интерфейса не изменился')
    (artifacts / 'report.json').write_text(json.dumps(dict(
        checks=state, images=images, baseline=baseline, sdk=sdk, release=release,
    ), ensure_ascii=False, indent=2) + '\n')
    print('PASS: public daily overview, native capture and edit, local search, navigation and preserved draft')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--artifacts', type=Path, default=QA / 'after')
    parser.add_argument('--before', type=Path, default=QA / 'before')
    args = parser.parse_args()
    run(args.artifacts.resolve(), args.before.resolve())
