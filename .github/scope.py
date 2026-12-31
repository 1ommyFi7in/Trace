"""Choose unit suites without interpreting filenames as commands or workflow output."""
import json
import os
import subprocess
from pathlib import Path


SUITES = {
    'archive': ('scripts/db.py', 'scripts/automatic_backup.py', 'scripts/storage_migrations.py',
                'backend/internal/backup/', 'backend/migrations/', 'scripts/trace_backup.py'),
    'meeting_analysis': ('scripts/meeting_', 'scripts/app_import.py'),
    'meeting_deadlines': ('scripts/meeting_deadlines.py',),
    'meeting_import': ('scripts/meeting_import.py', 'scripts/app_import.py'),
    'obsidian_import': ('scripts/obsidian_import.py', 'scripts/app_import.py', 'scripts/import.sql'),
    'obsidian_vault': ('scripts/obsidian_', 'scripts/app_import.py', 'scripts/import.sql'),
    'runner': ('Taskfile.yml', 'scripts/agent.py'),
    'release': ('Taskfile.yml', 'scripts/build.sh', 'scripts/build_postgres.py', 'scripts/package_release.py', 'VERSION'),
    'acceptance_core': ('tests/acceptance/04.py', 'backend/cmd/', 'backend/internal/config/'),
}


def scope(files):
    for_ci = '.github/workflows/checks.yml' in files or '.github/scope.py' in files

    def affected(*prefixes):
        return for_ci or any(path.startswith(prefixes) for path in files)

    suites = [name for name, sources in SUITES.items() if affected(f'tests/test_{name}.py', *sources)]
    return dict(go=affected('backend/'), swift=affected('macos/'), python=suites)


if __name__ == '__main__':
    base = os.environ['BASE']
    # A branch creation or rewritten base has no usable comparison tree.
    if not base.strip('0') or subprocess.call(['git', 'cat-file', '-e', base], stderr=subprocess.DEVNULL):
        args = ['ls-files', '-z']
    else:
        args = ['diff', '--name-only', '--no-renames', '-z', base, 'HEAD', '--']
    changed = os.fsdecode(subprocess.check_output(['git', *args])).split('\0')
    with Path(os.environ['GITHUB_OUTPUT']).open('a') as output:
        for key, value in scope(changed).items():
            print(f'{key}={json.dumps(value)}', file=output)
