#!/usr/bin/env python3
"""Verify and open the signed debug bundle in an isolated LaunchServices session."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import struct
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]


def require(condition, reason):
    if not condition:
        raise AssertionError(reason)


def check_bundle(app):
    info = app / 'Contents' / 'Info.plist'
    subprocess.run(['plutil', '-lint', info], check=True, timeout=10)
    subprocess.run(['codesign', '--verify', '--deep', '--strict', app], check=True, timeout=20)
    meta = plistlib.loads(info.read_bytes())
    require(
        (meta.get('CFBundleIdentifier'), meta.get('CFBundleExecutable'),
         meta.get('LSMinimumSystemVersion')) == ('local.trace.dev', 'Trace', '14.0'),
        'Неверные метаданные debug-сборки',
    )


def check_helper(app, root):
    home = root / 'Helper Home'
    local_profile = home / 'Library' / 'Application Support' / 'Trace Dev'
    local_profile.mkdir(parents=True, mode=0o700)
    methods = ('hello', 'health', 'shutdown')
    frames = ''.join(json.dumps(dict(v=1, id=method, method=method, params={})) + '\n'
                     for method in methods)
    result = subprocess.run(
        [app / 'Contents' / 'Helpers' / 'trace-core'],
        env=dict(os.environ, HOME=str(home)), input=frames, text=True,
        capture_output=True, timeout=12, check=True,
    )
    require(not result.stderr, 'Упакованный helper пишет диагностику вне протокола')
    responses = [json.loads(line) for line in result.stdout.splitlines()]
    require(len(responses) == len(methods), 'Неожиданное число ответов helper')
    for method, reply in zip(methods, responses):
        require((reply.get('v'), reply.get('id'), reply.get('ok')) == (1, method, True),
                'Неверный ответ упакованного helper')
    hello, health, shutdown = (reply['result'] for reply in responses)
    require(hello.get('profile') == 'dev' and hello.get('protocol') == 1, 'Неверный профиль helper')
    require(health.get('profile') == 'dev' and health.get('connected') is False
            and health.get('schema') is None and health.get('workspace') is None
            and health.get('error', {}).get('code') == 'DB_UNAVAILABLE',
            'Helper не вернул контролируемый отказ для пустого дома')
    require(shutdown.get('acknowledged') is True, 'Helper не подтвердил shutdown')
    require(not (local_profile / 'active.json').exists(), 'Helper создал указатель базы')


def child_exited(pid, *, timeout=2):
    # LaunchServices can report termination just before the OS reaps the PID.
    deadline = time.monotonic() + timeout
    while True:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.025)


def check_png(path, *, min_size=(680, 410)):
    with path.open('rb') as image:
        signature = image.read(24)
    require(signature[:8] == b'\x89PNG\r\n\x1a\n' and signature[12:16] == b'IHDR',
            'Некорректный PNG окна')
    width, height = struct.unpack('>II', signature[16:24])
    require(width >= min_size[0] and height >= min_size[1], 'Снимок не соответствует размеру окна приложения')


def open_window(app, root, *, quick=False):
    (root / '.trace-ui-test').write_text('Trace UI test\n')
    try:
        command = ['/usr/bin/open', '-n', '-W', '-a', app, '--args', '--ui-test', root, '--auto-check']
        if quick:
            command.append('--quick-check')
        subprocess.run(command, check=True, timeout=45)
    except subprocess.TimeoutExpired:
        pid_file = root / 'ui-pid'
        if pid_file.is_file():
            pid = int(pid_file.read_text())
            if not child_exited(pid, timeout=0):
                os.kill(pid, signal.SIGTERM)
        raise
    result = json.loads((root / 'ui-result.json').read_text())
    if result.get('ok') is not True:
        raise AssertionError(f"UI harness не прошёл этап {result.get('check', 'unknown')}")
    require(all(result.get(key) is True for key in ('window', 'light', 'dark', 'resize', 'keyboard', 'retry'))
            and result.get('profile') == 'dev' and result.get('connected') is False,
            'Результат UI harness не подтверждает приёмку')
    require(not quick or result.get('quick') is True, 'Не проверено окно быстрого ввода')
    pid = int((root / 'ui-pid').read_text())
    helper_pid = result.get('helperPID')
    require(isinstance(helper_pid, int) and helper_pid > 0 and child_exited(pid) and child_exited(helper_pid),
            'Приложение или helper продолжает работать после завершения UI-теста')
    check_png(root / 'light.png')
    check_png(root / 'dark.png')
    if quick:
        check_png(root / 'quick-entry.png', min_size=(430, 240))
    require((root / 'light.png').read_bytes() != (root / 'dark.png').read_bytes(),
            'Снимки светлого и тёмного окна совпадают')


def run(artifacts=None, *, quick=False):
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix='trace-ui-test-') as temp:
        root = Path(temp)
        app = root / 'Debug copy with spaces' / 'Trace Dev.app'
        app.parent.mkdir()
        shutil.copytree(ROOT / 'build' / 'debug' / 'Trace Dev.app', app, symlinks=True)
        check_bundle(app)
        check_helper(app, root)
        open_window(app, root, quick=quick)
        if artifacts is not None:
            artifacts.mkdir(parents=True, exist_ok=True)
            names = ('ui-result.json', 'light.png', 'dark.png')
            for name in names + (('quick-entry.png',) if quick else ()):
                shutil.copyfile(root / name, artifacts / name)
    print('PASS: signed .app, bundled helper, LaunchServices, appearance, resize, shortcuts, retry and shutdown')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--artifacts', type=Path, help='save images of the isolated light and dark test window')
    parser.add_argument('--quick-check', action='store_true', help='also exercise the isolated quick-entry window')
    options = parser.parse_args()
    run(options.artifacts, quick=options.quick_check)
