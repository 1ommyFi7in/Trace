#!/usr/bin/env python3
"""Build the standalone macOS distribution from an already signed bundle."""
import argparse
import hashlib
import os
import platform
import plistlib
import re
import shutil
import stat
import tempfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FILES = (
    'infra/compose.yaml',
    'scripts/db.py',
    'scripts/meeting_import.py',
    'docs/MEETING_IMPORT.md',
    'docs/meeting-import.schema.json',
    'examples/meeting.md',
    'scripts/obsidian_import.py',
    'scripts/obsidian_vault.py',
    'scripts/import.sql',
    'docs/OBSIDIAN_IMPORT.md',
    'examples/obsidian/NewWork/Встречи/2025-02-01-Пример.md',
    'examples/obsidian/NewWork/Люди/Участник.md',
    'examples/obsidian/NewWork/Материалы/Пример.md',
    'examples/obsidian/NewWork/Материалы/пример.png',
    'examples/obsidian/NewWork/Проекты/Пример.md',
    'examples/obsidian/Work/01 Люди/Участник/2025-02-01 1-1 — Участник.md',
    'examples/obsidian/Work/01 Люди/Участник/Участник.md',
    'examples/obsidian/Work/Дневник/2025-02-01.md',
    'scripts/automatic_backup.py',
    'scripts/storage_migrations.py',
    'backend/migrations/registry.json',
    'backend/migrations/001_init.sql',
)
IMPORT_KIT = (
    'infra/compose.yaml',
    'backend/migrations/registry.json',
    'backend/migrations/001_init.sql',
    'scripts/db.py',
    'scripts/automatic_backup.py',
    'scripts/storage_migrations.py',
    'scripts/meeting_import.py',
    'scripts/obsidian_import.py',
    'scripts/obsidian_vault.py',
    'scripts/import.sql',
    'scripts/app_import.py',
)
APP_FILES = (
    'Contents/Info.plist',
    'Contents/MacOS/Trace',
    'Contents/Helpers/trace-core',
    'Contents/Resources/Trace.icns',
    'Contents/_CodeSignature/CodeResources',
) + tuple(f'Contents/Resources/ImportKit/{name}' for name in IMPORT_KIT)
README = """# Установка Trace

Нужны macOS 14 или новее и Mac той же архитектуры, что указана в имени ZIP.
Приложение подписано ad-hoc. Оно открывается через Finder. Если macOS блокирует
запуск, следуйте правилам вашей организации для запуска доверенных приложений.

Для локальной базы и импорта нужны Python 3.9+ и запущенный Docker с Compose v2
с поддержкой up --wait. При первом запуске потребуется образ postgres:17-bookworm.
Откройте Trace.app, выберите «Импорт и экспорт» (⌘3) и нажмите «Запустить локальную
базу». Дождитесь подключения. Здесь же можно выбрать саммари встречи или папку
Obsidian, проверить план и подтвердить импорт. Go, Swift и исходники не нужны.

Для запуска базы из командной строки перейдите в распакованную папку и выполните

    python3 scripts/db.py up --profile prod

Для переноса базы через интерфейс экспортируйте копию в «Импорте и экспорте»
на исходном Mac и восстановите её в том же разделе на принимающем Mac.
Для переноса через Terminal закройте Trace перед восстановлением. Команды

    python3 scripts/db.py backup --profile prod --out "/путь/к/папке"
    python3 scripts/db.py restore --profile prod --file "/путь/к/копии.tracebackup"
    python3 scripts/db.py rollback --profile prod

Создайте архив на исходном Mac, скопируйте его доверенным способом и
восстановите на принимающем Mac. В архиве есть личные записи и вложения.
Храните его на защищённом носителе. Базы двух Mac автоматически не объединяются.

Для импорта Markdown или текста встречи откройте docs/MEETING_IMPORT.md.
В examples/meeting.md есть пример входного файла.
Для переноса хранилища Obsidian см. docs/OBSIDIAN_IMPORT.md.
"""


def read_version():
    metadata = (ROOT / 'VERSION').read_text(encoding='ascii')
    if not re.fullmatch(r'(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2} [1-9][0-9]*\n?', metadata):
        raise ValueError('VERSION должен содержать версию X.Y.Z и номер сборки через пробел')
    return metadata.split()


def install_kit(destination):
    for name in IMPORT_KIT:
        source = ROOT / name
        if source.is_symlink() or not source.is_file():
            raise ValueError(f'Invalid import input {name}')
        target = destination / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, target)
        target.chmod(0o644)


def check_bundle(bundle):
    expected = {Path(name) for name in APP_FILES}
    directories = {parent for name in expected for parent in name.parents}
    if bundle.is_symlink() or not bundle.is_dir():
        raise ValueError(f'Invalid release bundle {bundle}')
    for entry in bundle.rglob('*'):
        relative = entry.relative_to(bundle)
        if entry.is_symlink() or not (
            (entry.is_dir() and relative in directories) or (entry.is_file() and relative in expected)
        ):
            raise ValueError(f'Unexpected release entry {relative}')
    if any(not (bundle / name).is_file() for name in expected):
        raise ValueError('Missing release files')


def write_entry(archive, name, data, mode):
    entry = zipfile.ZipInfo(name)
    entry.create_system = 3
    entry.external_attr = (stat.S_IFREG | mode) << 16
    archive.writestr(entry, data, compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)


def package(bundle, output):
    check_bundle(bundle)
    files = {name: ROOT / name for name in FILES}
    files.update({f'Trace.app/{name}': bundle / name for name in APP_FILES})
    with tempfile.NamedTemporaryFile(prefix='.trace-package-', dir=output.parent, delete=False) as staged:
        temp = Path(staged.name)
    try:
        with zipfile.ZipFile(temp, 'w') as archive:
            write_entry(archive, 'README.md', README.encode(), 0o644)
            for name, source in sorted(files.items()):
                if source.is_symlink() or not source.is_file():
                    raise ValueError(f'Invalid release input {name}')
                mode = 0o755 if source.stat().st_mode & stat.S_IXUSR else 0o644
                write_entry(archive, name, source.read_bytes(), mode)
        temp.chmod(0o644)
        os.replace(temp, output)
    finally:
        temp.unlink(missing_ok=True)


def dist():
    version, build = read_version()
    name = f'Trace-{version}-{platform.machine()}.zip'
    source = ROOT / 'build/release' / name
    directory = ROOT / 'build/distributions' / f'v{version}'
    directory.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.trace-dist-', dir=directory.parent) as temp:
        stage = Path(temp)
        archive = stage / name
        shutil.copyfile(source, archive)
        with zipfile.ZipFile(archive) as package:
            info = plistlib.loads(package.read('Trace.app/Contents/Info.plist'))
            if (info['CFBundleShortVersionString'], info['CFBundleVersion']) != (version, build):
                raise ValueError('Версия в архиве расходится с VERSION')
        checksum = hashlib.sha256(archive.read_bytes()).hexdigest()
        (stage / f'{name}.sha256').write_text(f'{checksum}  {name}\n', encoding='ascii')
        if directory.is_symlink():
            raise ValueError(f'Неверный каталог выпуска {directory}')
        if directory.exists():
            for file in stage.iterdir():
                saved = directory / file.name
                if saved.is_symlink() or not saved.is_file() or saved.read_bytes() != file.read_bytes():
                    raise ValueError(f'Комплект {directory} уже существует и отличается от новой сборки')
        else:
            # Publish the pair together. A concurrent non-empty directory cannot be replaced.
            stage.rename(directory)
    print(directory / name)
    print(directory / f'{name}.sha256')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_mutually_exclusive_group()
    actions.add_argument('--version', action='store_true')
    actions.add_argument('--metadata', action='store_true')
    actions.add_argument('--install-kit', type=Path)
    actions.add_argument('--dist', action='store_true')
    parser.add_argument('bundle', type=Path, nargs='?')
    parser.add_argument('output', type=Path, nargs='?')
    args = parser.parse_args()
    if args.version or args.metadata:
        version, build = read_version()
        print(f'Trace {version} (сборка {build})' if args.version else f'{version} {build}')
    elif args.install_kit:
        install_kit(args.install_kit)
    elif args.dist:
        dist()
    elif args.bundle and args.output:
        package(args.bundle, args.output)
    else:
        parser.error('Укажите приложение и путь к ZIP')
