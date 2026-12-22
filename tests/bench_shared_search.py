#!/usr/bin/env python3
"""Measure shared-search JSONL round trips on a disposable PostgreSQL 17 cluster."""
import argparse
import contextlib
import math
import os
from pathlib import Path
import runpy
import statistics
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
SUPPORT = runpy.run_path(str(ROOT / "tests/acceptance/04.py"))
Cluster, core, require = (SUPPORT[key] for key in ("Cluster", "core", "require"))

NOTES = 10_000
LONG_NOTES = 200
LIMIT = 50
RARE = "кристаллическая-засечка"
HIDDEN = "запрещённая-метка-видимости"
LITERAL = "%_\\"


def uid(index):
    return f"19000000-0000-0000-0000-{index:012d}"


def seed(cluster):
    database = cluster.state()["database"]
    cluster.sql(rf"""
        INSERT INTO entries (id, body)
        SELECT ('19000000-0000-0000-0000-' || lpad(n::text, 12, '0'))::uuid,
               'Запись ' || n || ': синтетическая заметка общего рабочего пространства'
               || CASE n
                    WHEN 1 THEN $literal$ {LITERAL} $literal$
                    WHEN 2 THEN ' % раздельный знак'
                    WHEN 3 THEN ' _ раздельный знак'
                    WHEN 4 THEN $literal$ \ раздельный знак$literal$
                    ELSE ''
                  END
        FROM generate_series(1, {NOTES}) n;

        INSERT INTO entries (id, body)
        SELECT ('19000000-0000-0000-0000-' || lpad(({NOTES} + n)::text, 12, '0'))::uuid,
               'Запись длинного формата: ' || lines.body ||
               CASE WHEN n = {LONG_NOTES} THEN ' {RARE} в конце синтетической записи.' ELSE '' END
        FROM generate_series(1, {LONG_NOTES}) n
        CROSS JOIN LATERAL (
            SELECT string_agg(format(
                'Фрагмент %s в записи %s: синтетическая документация для проекта, обсуждение решения и маршрут проверки.',
                line, n), E'\n' ORDER BY line) AS body
            FROM generate_series(1, 240) line
        ) lines;

        INSERT INTO entries (body, private)
        SELECT 'Запись {HIDDEN} {RARE} ' || n, true FROM generate_series(1, 100) n;
        INSERT INTO people (name, role, archived_at)
        SELECT 'Запись ' || n, '{HIDDEN}', now() FROM generate_series(1, 12) n;
        INSERT INTO projects (title, jira_key, archived_at)
        SELECT 'Запись {HIDDEN}', 'BENCH-' || n, now() FROM generate_series(1, 12) n;
        """, database, transaction=True)
    rows = cluster.sql(
        "SELECT count(*), min(octet_length(body)), max(octet_length(body)) FROM entries "
        "WHERE NOT private AND body LIKE 'Запись длинного формата:%';", database,
    ).split("|")
    require(int(rows[0]) == LONG_NOTES, "Нет ожидаемого количества длинных записей")
    print(f"Данные: {NOTES} обычных заметок, {LONG_NOTES} длинных "
          f"({int(rows[1]) / 1024:.1f}–{int(rows[2]) / 1024:.1f} КиБ), "
          "100 личных записей, 24 архивные карточки", flush=True)


def timed(client, query, **params):
    before = len(client.transcript)
    started = time.perf_counter()
    page = client.request("search.shared", query=query, limit=LIMIT, **params)
    latency = (time.perf_counter() - started) * 1000
    frame = len(client.transcript) - before
    require(0 < frame <= 1 << 20, "Кадр поиска вышел за пределы JSONL v1")
    return page, latency, frame


def entry_ids(page):
    require(all(item["type"] == "entry" and HIDDEN not in item["title"] for item in page["items"]),
            "Поиск выдал личную запись или архивную карточку")
    return [item["id"] for item in page["items"]]


def check_and_measure(client, samples):
    def check_page(page, start):
        require(page.get("nextCursor") and entry_ids(page) == [uid(n) for n in range(start, start + LIMIT)],
                "Порядок или граница страницы изменились")

    def check_match(page, identity, fragment):
        require(entry_ids(page) == [identity] and not page.get("nextCursor")
                and fragment in page["items"][0]["title"] and len(page["items"][0]["title"]) <= 242,
                "Неверный результат или размер фрагмента")

    def check_empty(page):
        require(page == {"items": []}, "Пустая выдача содержит результаты")

    scenarios = (
        ("Частый короткий запрос", "ЗАП", False, lambda page: check_page(page, 1)),
        ("Вторая страница", "зап", True, lambda page: check_page(page, LIMIT + 1)),
        ("Страница длинных фрагментов", "синтетическая документация", False,
         lambda page: check_page(page, NOTES + 1)),
        ("Редкое совпадение у конца", RARE.upper(), False,
         lambda page: check_match(page, uid(NOTES + LONG_NOTES), RARE)),
        ("Без совпадений", "несуществующий-бенчмарк-термин", False, check_empty),
        ("Литеральные %_\\", LITERAL, False, lambda page: check_match(page, uid(1), LITERAL)),
        ("Личный и архивный маркеры", HIDDEN, False, check_empty),
    )
    check_empty(timed(client, " \u2003 ")[0])
    for name, query, second_page, check_page_result in scenarios:
        params = {}
        if second_page:
            first = timed(client, query)[0]
            check_page(first, 1)
            params["cursor"] = first["nextCursor"]
        check_page_result(timed(client, query, **params)[0])
        timings, frames = [], []
        for _ in range(samples):
            page, latency, frame = timed(client, query, **params)
            check_page_result(page)
            timings.append(latency)
            frames.append(frame)
        p95 = sorted(timings)[math.ceil(.95 * samples) - 1]
        print(f"{name}: p50 {statistics.median(timings):.1f} мс, p95 {p95:.1f} мс, "
              f"max {max(timings):.1f} мс, кадр до {max(frames)} Б", flush=True)


def run(samples):
    os.umask(0o077)
    SUPPORT["local_docker"]()
    with tempfile.TemporaryDirectory(prefix="trace-core-test-") as temp, contextlib.ExitStack() as stack:
        root = Path(temp)
        binary = root / "trace-core"
        subprocess.run(["go", "build", "-mod=readonly", "-tags", "tracetest",
                        "-ldflags", "-X main.profile=test", "-o", binary, "./cmd/trace-core"],
                       cwd=ROOT / "backend", env=dict(os.environ, GOTELEMETRY="off"), timeout=90, check=True)
        cluster = Cluster("test", root / "Shared Search Benchmark")
        stack.callback(SUPPORT["dispose_and_check"], cluster)
        cluster.start()
        SUPPORT["inspect_storage"](cluster)
        seed(cluster)
        with core(binary, cluster) as client:
            check_and_measure(client, samples)
    print(f"PASS: {samples} измерений на сценарий, временный кластер удалён")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--samples", type=int, default=15, help="число измерений на запрос")
    args = parser.parse_args()
    if not 1 <= args.samples <= 100:
        parser.error("--samples: от 1 до 100")
    run(args.samples)
