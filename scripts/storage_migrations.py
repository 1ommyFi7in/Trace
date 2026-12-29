"""Checks the same migration registry embedded by the Go helper."""
import hashlib
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1] / 'backend/migrations'
MIGRATION_TIMEOUT = 900
CREATE_LEDGER = """CREATE TABLE public.trace_migrations (
    version integer PRIMARY KEY CHECK (version > 0),
    sha256 text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    applied_at timestamptz NOT NULL DEFAULT clock_timestamp()
);"""


def load(test_v4=False):
    sources = ['registry.json']
    if test_v4:
        sources.append('testdata/registry.json')
    migrations = []
    for source in sources:
        for item in json.loads((ROOT / source).read_text()):
            path = ROOT / item['file']
            sql = path.read_bytes()
            if (item['version'] != len(migrations) + 1 or
                    hashlib.sha256(sql).hexdigest() != item['sha256']):
                raise ValueError('Контрольная сумма или порядок миграции не совпадает')
            migrations.append((item['version'], item['sha256'], sql.decode()))
    if not migrations:
        raise ValueError('Реестр миграций пуст')
    return migrations


def record(version, checksum):
    return f"INSERT INTO public.trace_migrations(version,sha256) VALUES ({version},'{checksum}');"


def check_ledger(cluster, name, current, stderr):
    present = cluster.sql("SELECT to_regclass('public.trace_migrations') IS NOT NULL;", name, stderr=stderr) == 't'
    if not present:
        if current != 1:
            raise ValueError('Отсутствует журнал миграций')
        return False
    expected = [f'{version}|{checksum}' for version, checksum, _ in cluster.registry[:current]]
    applied = cluster.sql('SELECT version,sha256 FROM public.trace_migrations ORDER BY version;', name, stderr=stderr)
    if applied.splitlines() != expected:
        raise ValueError('Контрольная сумма или порядок применённой миграции не совпадает')
    return True


def migrate_candidate(cluster, name, current):
    # Caller holds the exclusive maintenance lock. Each candidate is private to this operation.
    commands = []
    if not check_ledger(cluster, name, current, None):
        commands.extend((CREATE_LEDGER, record(*cluster.registry[0][:2])))
    for version, checksum, sql in cluster.registry[current:]:
        commands.append(sql)
        if cluster.migration_fail and version == len(cluster.registry):
            commands.append('SELECT 1/0;')
        commands.extend((
            f'UPDATE public.trace_meta SET schema_version={version} WHERE singleton AND schema_version={version-1};',
            record(version, checksum),
        ))
    if commands:
        cluster.sql('\n'.join(commands), name, transaction=True, stderr=cluster.silent_errors,
                    timeout=MIGRATION_TIMEOUT)
