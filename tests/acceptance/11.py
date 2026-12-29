#!/usr/bin/env python3
"""Check Trace's native and accessible layout in a live window with disposable storage."""
import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import runpy
import struct
import subprocess
import sys
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[2]
QA = ROOT / 'build/qa/11'
TRACE = runpy.run_path(str(ROOT / 'tests/acceptance/10.py'))
require = TRACE['require']
sys.path[:0] = [str(ROOT / 'tests'), str(ROOT / 'scripts')]
from db import Cluster
from roundtrip import dispose_and_check


def describe(path):
    data = path.read_bytes()
    require(data[:8] == b'\x89PNG\r\n\x1a\n' and data[12:16] == b'IHDR', f'Неверный PNG: {path.name}')
    width, height = struct.unpack('>II', data[16:24])
    return dict(width=width, height=height, sha256=hashlib.sha256(data).hexdigest())


def linked_sdk(binary):
    metadata = subprocess.check_output(['xcrun', 'vtool', '-show-build', binary], text=True, timeout=15)
    expected = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-version'],
                                       text=True, timeout=10).strip()
    require(re.search(r'^\s*minos 14(?:\.0)+\s*$', metadata, re.MULTILINE),
            'Минимальная версия должна оставаться macOS 14')
    linked = re.search(r'^\s*sdk ([0-9.]+)\s*$', metadata, re.MULTILINE)
    require(linked and tuple(map(int, linked.group(1).split('.'))) == tuple(map(int, expected.split('.'))),
            'Бинарник не связан с текущим SDK macOS')
    if int(expected.split('.')[0]) >= 26:
        symbols = subprocess.check_output(['xcrun', 'nm', '-u', binary], timeout=15)
        require(b'GlassButtonStyle' in symbols and b'GlassProminentButtonStyle' in symbols,
                'Бинарник не использует нативные стили Liquid Glass')
    return expected


def check_release_sdk(root, sdk):
    release = ROOT / 'build/release'
    info = release / 'Trace.app/Contents/Info.plist'
    require(info.is_file(), 'Сначала выполните task release')
    version = plistlib.loads(info.read_bytes())['CFBundleShortVersionString']
    archive = release / f'Trace-{version}-{platform.machine()}.zip'
    with zipfile.ZipFile(archive) as package:
        binary = root / 'packaged-trace'
        binary.write_bytes(package.read('Trace.app/Contents/MacOS/Trace'))
    require(linked_sdk(binary) == sdk, 'Smoke и Swift-бинарник в ZIP используют разные SDK')
    return archive.name


def check_layout(artifacts, before, summary, sdk, release):
    actual = artifacts / 'layout'
    names = ('wide-light', 'narrow-dark', 'contrast-opaque', 'quick-entry-light', 'inbox-edited',
             'inbox-narrow', 'settings-light', 'person', 'project', 'meeting', 'attachment',
             'private', 'focus-filled', 'long-person', 'narrow-long-person')
    captures = {name: describe(actual / (name + '.png')) for name in names}
    require(captures['wide-light']['width'] > captures['narrow-dark']['width'] * 1.4,
            'Узкое и широкое окна отличаются недостаточно')
    require(captures['narrow-dark']['sha256'] != captures['contrast-opaque']['sha256'],
            'Повышенный контраст не изменил визуальное состояние')
    major = int(platform.mac_ver()[0].split('.')[0])
    available = ('glass',) if major >= 26 and int(sdk.split('.')[0]) >= 26 else ('standard',)
    require(summary['native'] in available and summary['injected'] == 'standard:true:true'
            and summary['focus'] == 'quick+inbox' and summary['size'] == 'wide+narrow'
            and summary['keyboard'] == 'capture+edit+settings+return' and summary['save'] == 'native-button'
            and summary['sidebar'] == 'nonoverlapping' and summary['privacy'] == 'closed-and-cleared' and summary['theme'] == 'light+dark',
            'UI не подтвердил стиль, клавиатурные действия и закрытие личного режима')
    baseline = {}
    for relative, current in (('overview/light.png', 'wide-light'), ('overview/dark.png', 'narrow-dark'),
                              ('overview/quick-entry.png', 'quick-entry-light'), ('10/source/person.png', 'person')):
        path = before / relative
        if path.is_file():
            old = describe(path)
            baseline[relative] = dict(before=old, after=captures[current])
            require(old['sha256'] != captures[current]['sha256'], f'Снимок {current} не изменился')
    (artifacts / 'report.json').write_text(json.dumps(dict(
        macOS=platform.mac_ver()[0], architecture=platform.machine(), sdk=sdk, minOS="14.0", release=release,
        accessibility='injected via environment and a high-contrast appearance on the test window',
        checks=summary, captures=captures, baseline=baseline,
    ), ensure_ascii=False, indent=2) + '\n')


def run(artifacts, before):
    os.umask(0o077)
    host = TRACE['local_docker']()
    environment = dict(os.environ, GOTELEMETRY='off')
    subprocess.run(['bash', 'scripts/build.sh', 'smoke'], cwd=ROOT, env=environment, check=True, timeout=180)
    app = ROOT / 'build/smoke/Trace Smoke.app'
    subprocess.run(['/usr/bin/codesign', '--verify', '--deep', '--strict', app], check=True, timeout=20)
    sdk = linked_sdk(app / 'Contents/MacOS/Trace')
    with tempfile.TemporaryDirectory(prefix='trace-core-test-') as temporary, contextlib.ExitStack() as stack:
        root = Path(temporary).resolve()
        release = check_release_sdk(root, sdk)
        cluster = Cluster('test', root / 'Layout')
        stack.callback(dispose_and_check, cluster)
        cluster.start()
        (cluster.home / '.trace-test').write_text(f'Trace test profile\n{cluster.port}\n')
        files = root / 'Fixture files'
        files.mkdir()
        (files / 'Synthetic attachment.txt').write_text('Trace 11 synthetic fixture\n')
        summary = TRACE['launch_smoke'](app, cluster, files, 'layout', host, artifacts)
        entries = cluster.sql("SELECT count(*) FROM entries WHERE body='Synthetic keyboard edit persisted';",
                              cluster.state()['database'])
        require(entries == '1', 'Текст, введённый клавиатурой, не сохранился в PostgreSQL')
        check_layout(artifacts, before, summary, sdk, release)
    print('PASS: native window, keyboard editing, appearance fallback, screenshots and private disclosure reset')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--artifacts', type=Path, default=QA / 'after')
    parser.add_argument('--before', type=Path, default=QA / 'before')
    args = parser.parse_args()
    run(args.artifacts.resolve(), args.before.resolve())
