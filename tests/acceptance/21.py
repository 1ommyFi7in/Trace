#!/usr/bin/env python3
"""Exercise the workspace sidebar and draft in a signed Trace window on disposable PostgreSQL."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
QA = ROOT / 'build/qa/21/after'
PHASE = 'workspace-design'
SUPPORT = runpy.run_path(str(ROOT / 'tests/acceptance/20.py'))
LAYOUT, TRACE = SUPPORT['LAYOUT'], SUPPORT['TRACE']
Cluster, core, require = SUPPORT['Cluster'], SUPPORT['core'], SUPPORT['require']


def validate_window(checks, artifacts):
    require(set(checks) == {'wide-light', 'medium-light', 'compact-dark', 'navigation', 'editor'}
            and checks['navigation'] == 'menu+keyboard' and checks['editor'] == 'draft+selection',
            'Не подтверждены переходы, выделение и сохранность черновика')
    names = ['overview-wide-light', 'settings-wide-light', 'transfer-wide-light',
             'calendar-open-wide-light', 'calendar-open-compact-dark', 'calendar-closed-compact-dark']
    for size, width in [('wide-light', 1120), ('medium-light', 820), ('compact-dark', 680)]:
        opened, closed = map(int, checks[size].split('+'))
        require(190 <= closed - opened <= 285 and abs(closed - width) <= 2,
                f'Панель не освободила рабочую область {size}')
        names.extend([f'inbox-open-{size}', f'inbox-closed-{size}'])
    images = {name: LAYOUT['describe'](artifacts / PHASE / f'{name}.png') for name in names}
    require(len({image['sha256'] for image in images.values()}) == len(names), 'Повторные снимки окна')
    for size in ('wide-light', 'medium-light', 'compact-dark'):
        opened, closed = (images[f'inbox-{state}-{size}'] for state in ('open', 'closed'))
        require((opened['width'], opened['height']) == (closed['width'], closed['height']),
                'При переключении панели изменился размер окна')
    require(images['inbox-open-wide-light']['width'] > images['inbox-open-compact-dark']['width'] * 1.5,
            'Не проверены оба размера окна')
    return images


def run(artifacts, built):
    os.umask(0o077)
    host = TRACE['local_docker']()
    if not built:
        subprocess.run(['bash', 'scripts/build.sh', 'smoke'], cwd=ROOT,
                       env=dict(os.environ, GOTELEMETRY='off'), check=True, timeout=210)
    app = ROOT / 'build/smoke/Trace Smoke.app'
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', app], check=True, timeout=20)
    sdk = LAYOUT['linked_sdk'](app / 'Contents/MacOS/Trace')
    binary = app / 'Contents/Helpers/trace-core'
    with tempfile.TemporaryDirectory(prefix='trace-core-test-') as temporary, contextlib.ExitStack() as stack:
        root = Path(temporary).resolve()
        cluster = Cluster('test', root / 'Workspace design')
        stack.callback(LAYOUT['dispose_and_check'], cluster)
        cluster.start()
        files = root / 'Fixture files'
        files.mkdir()
        with core(binary, cluster) as client:
            SUPPORT['seed'](client, files)
        checks = TRACE['launch_smoke'](app, cluster, files, PHASE, host, artifacts)
        images = validate_window(checks, artifacts)
        with core(binary, cluster) as client:
            original = client.request('entries.get', id=SUPPORT['uid'](33))
            require(original['body'] == 'Идеи для следующей версии' and original['revision'] == 1,
                    'Черновик записан в базу при переключении панели')
    (artifacts / 'report.json').write_text(json.dumps(
        dict(checks=checks, images=images, sdk=sdk), ensure_ascii=False, indent=2) + '\n')
    print('PASS: sidebar button and shortcut, menu navigation, native editor selection, draft and screenshots')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--artifacts', type=Path, default=QA)
    parser.add_argument('--built', action='store_true', help='Use the already built signed smoke app')
    args = parser.parse_args()
    run(args.artifacts.resolve(), args.built)
