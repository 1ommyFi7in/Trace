"""Exercise the actual shared search statement on a disposable test cluster."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def search_sql(preview=False):
    result = subprocess.check_output(
        ['go', 'test', '-mod=readonly', '-tags', 'tracetest', '-count=1',
         '-run', '^TestSearchPlanSQL$', '-v', './internal/store'],
        cwd=ROOT / 'backend', env=dict(os.environ, GOTELEMETRY='off',
                                     TRACE_TEST_SEARCH_PLAN='preview' if preview else '1'),
        timeout=60, text=True,
    )
    return result.split('BEGIN_SEARCH_SQL\n', 1)[1].split('\nEND_SEARCH_SQL', 1)[0]


def index_scans(node):
    if node['Node Type'] == 'Bitmap Index Scan' and node['Actual Loops'] > 0:
        yield node['Index Name']
    for child in node.get('Plans', []):
        yield from index_scans(child)


def verify_plan(cluster, database, preview=False):
    home = cluster.home.resolve()
    if (home.parent.parent != Path(tempfile.gettempdir()).resolve()
            or not home.parent.name.startswith('trace-core-test-')
            or not cluster.project.startswith('trace_test_')
            or cluster.port in {55432, 55433} or database != cluster.state()['database']):
        raise AssertionError('Для EXPLAIN нужен временный тестовый кластер')

    # Drain pending lists so the planner sees a settled index. Leave its
    # cost settings untouched. psql rolls back on any error or disconnect.
    fixture = """
        BEGIN;
        INSERT INTO people(name, role)
            SELECT 'Специалист ' || n, 'Координатор' FROM generate_series(1, 4000) n;
        INSERT INTO projects(title)
            SELECT 'Проект ' || n FROM generate_series(1, 4000) n;
        INSERT INTO entries(body)
            SELECT 'Синтетическая запись ' || n FROM generate_series(1, 4000) n;
        INSERT INTO people(name, role) VALUES ('Согласованием встречи', 'running products');
        INSERT INTO projects(title) VALUES ('Согласованием встречи running products');
        INSERT INTO entries(body) VALUES ('Согласованием встречи running products');
        SELECT gin_clean_pending_list(indexrelid) FROM pg_index
            WHERE indexrelid::regclass::text LIKE '%_search_%';
        ANALYZE public.people;
        ANALYZE public.projects;
        ANALYZE public.entries;
        PREPARE shared_search AS
    """
    cases = {
        'russian': "'встреча согласование',null,null,'встреча согласование',''",
        'english': "'product run',null,null,'','product run'",
        'literal': "'running products',null,null,'',''",
    }
    # The literal case uses the same arguments as a quoted phrase.
    plans = []
    for args in cases.values():
        plans.append(f"""
            SELECT 'trace_plan';
            EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)
            EXECUTE shared_search({args},0,'',0,0,0,null,5);
        """)
    report = cluster.sql(fixture + search_sql(preview) + ';' + ''.join(plans) + 'ROLLBACK;', database)
    results = {}
    outputs = report.split('trace_plan\n')[1:]
    if len(outputs) != len(cases):
        raise AssertionError('Не все планы поиска получены')
    for language, raw in zip(cases, outputs):
        node = json.loads(raw)[0]['Plan']
        scans = set(index_scans(node))
        expected = {f'{table}_search_{language}' for table in ('people', 'projects', 'entries')}
        if not expected <= scans or node['Actual Rows'] != 3 or 'Shared Hit Blocks' not in node:
            raise AssertionError(f'План поиска {language}: {sorted(scans)}, строк {node["Actual Rows"]}')
        results[language] = sorted(scans)
    return results
