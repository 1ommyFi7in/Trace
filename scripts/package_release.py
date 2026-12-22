#!/usr/bin/env python3
"""Build the standalone macOS distribution from an already signed bundle."""
import argparse
import os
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
APP_FILES = (
    'Contents/Info.plist',
    'Contents/MacOS/Trace',
    'Contents/Helpers/trace-core',
    'Contents/Resources/Trace.icns',
    'Contents/_CodeSignature/CodeResources',
)
README = """# Установка Trace

Нужны macOS 14 или новее и Mac той же архитектуры, что указана в имени ZIP.
Приложение подписано ad-hoc. Оно открывается через Finder. Если macOS блокирует
запуск, следуйте правилам вашей организации для запуска доверенных приложений.

Для подготовки локальной базы и переноса из командной строки нужны Python 3.9+
и запущенный Docker с Compose v2. В Terminal перейдите в распакованную папку
и выполните:

    python3 scripts/db.py up --profile prod

После этого откройте Trace.app. Go, Swift и исходный репозиторий не нужны.
Для переноса закройте Trace перед восстановлением. Запустите:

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


def write_entry(archive, name, data, mode):
    entry = zipfile.ZipInfo(name)
    entry.create_system = 3
    entry.external_attr = (stat.S_IFREG | mode) << 16
    archive.writestr(entry, data, compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)


def package(bundle, output):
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


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('bundle', type=Path)
    parser.add_argument('output', type=Path)
    args = parser.parse_args()
    package(args.bundle, args.output)
