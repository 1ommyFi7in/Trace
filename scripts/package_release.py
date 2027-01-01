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
IMPORT_KIT = (
    'infra/compose.yaml',
    'backend/migrations/registry.json',
    'backend/migrations/001_init.sql',
    'backend/migrations/002_search.sql',
    'backend/migrations/003_work_details.sql',
    'backend/migrations/verify_search.sql',
    'backend/migrations/verify_work_details.sql',
    'scripts/trace_backup.py',
    'scripts/db.py',
    'scripts/automatic_backup.py',
    'scripts/storage_migrations.py',
    'scripts/meeting_deadlines.py', 'scripts/meeting_speech.py',
    'scripts/meeting_import.py',
    'scripts/obsidian_import.py',
    'scripts/obsidian_vault.py',
    'scripts/import.sql',
    'scripts/app_import.py',
)
# Keep the relocatable PostgreSQL tree explicit. Never copy a developer's
# database, configuration, client credentials or other installed extensions.
PG_PROGRAMS = ('initdb', 'postgres', 'pg_ctl', 'pg_dump', 'pg_restore', 'psql',
               'pg_isready', 'createdb', 'dropdb')
PG_BINARIES = tuple(f'bin/{name}' for name in PG_PROGRAMS) + (
    'lib/libpq.5.dylib', 'lib/postgresql/plpgsql.dylib',
    'lib/postgresql/dict_snowball.dylib', 'lib/postgresql/pg_trgm.dylib',
)
PG_DATA = (
    'postgres.bki', 'pg_hba.conf.sample', 'pg_ident.conf.sample', 'postgresql.conf.sample',
    'snowball_create.sql', 'information_schema.sql', 'sql_features.txt', 'system_constraints.sql',
    'system_functions.sql', 'system_views.sql', 'timezonesets/Default',
    'extension/plpgsql.control', 'extension/plpgsql--1.0.sql', 'extension/pg_trgm.control',
    'extension/pg_trgm--1.3.sql', 'extension/pg_trgm--1.3--1.4.sql',
    'extension/pg_trgm--1.4--1.5.sql', 'extension/pg_trgm--1.5--1.6.sql',
) + tuple(f'tsearch_data/{word}.stop' for word in (
    'danish', 'dutch', 'english', 'finnish', 'french', 'german', 'hungarian', 'italian',
    'nepali', 'norwegian', 'portuguese', 'russian', 'spanish', 'swedish', 'turkish',
))
PG_FILES = PG_BINARIES + ('COPYRIGHT',) + tuple(f'share/postgresql/{name}' for name in PG_DATA)
APP_FILES = (
    'Contents/Info.plist',
    'Contents/MacOS/Trace',
    'Contents/Helpers/trace-core',
    'Contents/Resources/Trace.icns',
    'Contents/_CodeSignature/CodeResources',
) + tuple(f'Contents/Resources/ImportKit/{name}' for name in IMPORT_KIT) + tuple(
    f'Contents/Resources/Postgres/{name}' for name in PG_FILES
)
README = """# Установка Orbit

Нужны macOS 14 или новее и Mac той же архитектуры, что указана в имени ZIP.
Если вы уже пользовались Trace или Orbit, сначала экспортируйте базу в прежней версии
через ⌘3 и закройте её через ⌘Q. Распакуйте ZIP, перенесите Trace.app в «Программы»
и откройте его. В меню приложение называется Orbit.
Приложение подписано ad hoc. Если macOS блокирует запуск, проверьте источник
и следуйте правилам вашей организации.

## Можно работать без Docker

PostgreSQL 17 запускается из Trace.app. Обычные экраны, поиск, вложения, экспорт
и восстановление доступны сразу. Основное хранилище находится в папке
~/Library/Application Support/Trace/Native. Не удаляйте её при обновлении.
Мастера импорта из Obsidian и саммари используют Python 3.9+.

Если прежняя база находится в Docker, запустите Docker Desktop для первого переноса.
Orbit автоматически обменивается данными с локальной базой Docker, пока открыт.
Для создания контейнера нужны Docker Compose v2 и Python 3.9+. Если образа ещё нет,
Docker загрузит postgres:17-bookworm. Статус обмена виден внизу меню и по ⌘3.
В обмен входят личные записи и вложения. При несовместимых правках сохранены обе
версии. После восстановления другой базы обмен остановится до возврата к исходной.

Для проверки нажмите ⌘N, введите заметку и сохраните её через ⌘Return.
Чтобы переносить встречи, в «Календаре» нажмите «Apple Calendar» → «Подключить Apple Calendar».
Выберите календарь, проверьте встречу и подтвердите перенос. Без разрешения macOS
остальные возможности Orbit останутся доступны.

Для переноса на другой Mac выберите «Экспорт базы…» на первом Mac и «Импорт базы…»
на втором. Храните копию с личными записями и вложениями на зашифрованном носителе.
Копии .tracebackup не зашифрованы. Сохраните исходную копию до проверки данных.
Восстановление переключает базу без слияния. Для отката выберите нужную базу
в разделе «Вернуть предыдущие данные».

Для переноса всех локальных данных используйте экспорт из приложения. Команды db.py обслуживают только Docker.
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
    with tempfile.NamedTemporaryFile(prefix='.trace-package-', dir=output.parent, delete=False) as staged:
        temp = Path(staged.name)
    try:
        with zipfile.ZipFile(temp, 'w') as archive:
            write_entry(archive, 'README.md', README.encode(), 0o644)
            for name in sorted(APP_FILES):
                source = bundle / name
                if source.is_symlink() or not source.is_file():
                    raise ValueError(f'Invalid release input {name}')
                mode = 0o755 if source.stat().st_mode & stat.S_IXUSR else 0o644
                write_entry(archive, f'Trace.app/{name}', source.read_bytes(), mode)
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
        print(f'Orbit {version} (сборка {build})' if args.version else f'{version} {build}')
    elif args.install_kit:
        install_kit(args.install_kit)
    elif args.dist:
        dist()
    elif args.bundle and args.output:
        package(args.bundle, args.output)
    else:
        parser.error('Укажите приложение и путь к ZIP')
