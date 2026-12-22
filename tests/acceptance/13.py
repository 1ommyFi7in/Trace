#!/usr/bin/env python3
"""Verify native menus, keyboard commands and text alignment in an isolated Trace window."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
QA = ROOT / 'build/qa/13'
SUPPORT = runpy.run_path(str(ROOT / 'tests/acceptance/11.py'))
TRACE, require = SUPPORT['TRACE'], SUPPORT['require']
Cluster, dispose_and_check = SUPPORT['Cluster'], SUPPORT['dispose_and_check']


def run(artifacts, before):
    os.umask(0o077)
    host = TRACE['local_docker']()
    subprocess.run(['bash', 'scripts/build.sh', 'smoke'], cwd=ROOT,
                   env=dict(os.environ, GOTELEMETRY='off'), check=True, timeout=180)
    app = ROOT / 'build/smoke/Trace Smoke.app'
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', app], check=True, timeout=20)
    sdk = SUPPORT['linked_sdk'](app / 'Contents/MacOS/Trace')
    with tempfile.TemporaryDirectory(prefix='trace-core-test-') as temporary, contextlib.ExitStack() as stack:
        root = Path(temporary).resolve()
        release = SUPPORT['check_release_sdk'](root, sdk)
        cluster = Cluster('test', root / 'macOS layout')
        stack.callback(dispose_and_check, cluster)
        cluster.start()
        (cluster.home / '.trace-test').write_text(f'Trace test profile\n{cluster.port}\n')
        files = root / 'Fixture files'
        files.mkdir()
        (files / 'Synthetic attachment.txt').write_text('Trace 13 synthetic fixture\n')
        state = TRACE['launch_smoke'](app, cluster, files, 'macos-layout', host, artifacts)
        require(state == dict(menu='public+shortcuts+reopens', privacy='cleared', text='aligned',
                              size='wide+standard+narrow', theme='light+dark', save='command',
                              attachments='loaded+isolated',
                              palette='search+arrows+return+escape'), 'Не прошли проверки окна и меню')
        database = cluster.state()['database']
        require(cluster.sql("SELECT count(*) FROM entries WHERE body="
                            "'Обсудить макеты с командой и записать решения до обеда';", database) == '1',
                'Команда «Сохранить» не сохранила изменение в PostgreSQL')
    names = ('overview-wide-light', 'overview-narrow-dark', 'focus-wide-light', 'focus-narrow-dark', 'inbox-narrow-dark',
             'meeting-wide-light', 'long-person-wide-light', 'private-wide-light', 'overview-standard-light',
             'command-palette-search', 'sidebar-minimum-dark')
    images = {name: SUPPORT['describe'](artifacts / 'macos-layout' / (name + '.png')) for name in names}
    require(images['overview-wide-light']['width'] > images['overview-narrow-dark']['width'] * 1.4,
            'Не проверены две ширины окна')
    require(images['command-palette-search']['width'] == images['overview-standard-light']['width'],
            'Палитра снята вне окна стандартной ширины')
    baseline = {}
    for old, new in (('usability/overview-filled-light.png', 'overview-wide-light'),
                     ('usability/overview-narrow-dark.png', 'overview-narrow-dark'),
                     ('layout/focus-filled.png', 'focus-wide-light')):
        if (before / old).is_file():
            baseline[old] = SUPPORT['describe'](before / old)
            require(baseline[old]['sha256'] != images[new]['sha256'], 'Снимок исходного интерфейса не изменился')
    (artifacts / 'report.json').write_text(json.dumps(dict(
        checks=state, images=images, baseline=baseline, sdk=sdk, release=release,
    ), ensure_ascii=False, indent=2) + '\n')
    print('PASS: native navigation and save commands, privacy, text baselines and responsive window')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--artifacts', type=Path, default=QA / 'after')
    parser.add_argument('--before', type=Path, default=QA / 'before')
    args = parser.parse_args()
    run(args.artifacts.resolve(), args.before.resolve())
