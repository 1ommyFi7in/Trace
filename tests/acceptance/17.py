#!/usr/bin/env python3
"""Exercise Obsidian preview and transactional import on disposable PostgreSQL."""
import contextlib
import io
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
SUPPORT = runpy.run_path(str(ROOT / "tests/acceptance/04.py"))
RELEASE = runpy.run_path(str(ROOT / "tests/acceptance/10.py"))
Cluster, core, require = (SUPPORT[key] for key in ("Cluster", "core", "require"))
TABLES = ("people", "projects", "entries", "participants", "attachments", "preferences")
PREFLIGHT = ("trace_meta", *TABLES)
MARKER = "TRACE-SYNTHETIC-OBSIDIAN-17"
EXCLUDED = "TRACE-SYNTHETIC-EXCLUDED-17"
MEETING = Path("NewWork/Встречи/2025-02-01-Пример.md")
ATTACHMENT = Path("NewWork/Материалы/пример.png")
FOREIGN_WORKSPACE = "17000000-0000-0000-0000-000000000001"


def snapshot(cluster):
    statements = "\n".join(
        f"SELECT coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)), '[]') FROM public.{table} AS t;"
        for table in PREFLIGHT
    )
    return cluster.sql(statements, cluster.state()["database"])


class Import:
    def __init__(self, cluster, root, vault):
        self.cluster = cluster
        self.root = root
        self.vault = vault
        self.backups = root / "Backups"

    def call(self, *options, expected=True):
        from obsidian_import import run_cli

        args = ["--vault", str(self.vault), "--source-id", "trace-test-17",
                "--timezone", "Europe/Moscow", *options]
        if "--apply" in options:
            args.extend(("--backup-dir", str(self.backups)))
        out, errors = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(errors):
            status = run_cli(args, cluster_factory=lambda _: self.cluster)
        diagnostics = out.getvalue() + errors.getvalue()
        forbidden = (MARKER, EXCLUDED, str(self.vault), self.cluster.password.read_text().strip(),
                     MEETING.name, "Кавычки", "Подготовить синтетические материалы")
        require(not any(marker in diagnostics for marker in forbidden),
                "В отчёт или диагностику попало содержимое источника, путь или секрет")
        if not expected:
            require(status != 0 and diagnostics.strip(), "Ожидался отказ импорта с диагностикой")
            return errors.getvalue().strip()
        require(status == 0, f"Импорт не выполнил ожидаемую операцию (код {status}). {errors.getvalue().strip()}")
        return json.loads(out.getvalue())


def seed_vault(root):
    vault = root / "Fixture vault"
    shutil.copytree(ROOT / "examples/obsidian", vault)
    for excluded in (
        vault / "NewWork/.obsidian/plugins/plugin.md",
        vault / "NewWork/.hidden.md",
        vault / "Work/.env.md",
        root / "external.md",
    ):
        excluded.parent.mkdir(parents=True, exist_ok=True)
        excluded.write_text(EXCLUDED, encoding="utf-8")
    (vault / "NewWork/Встречи/symlink.md").symlink_to(root / "external.md")
    (vault / "NewWork/Материалы/symlink.png").symlink_to(root / "external.md")
    (vault / "NewWork/Материалы/oversize.md").write_bytes(b"x" * 16_385)
    (vault / "NewWork/Материалы/oversize.png").write_bytes(b"x" * (10 * 1024 * 1024 + 1))
    with (vault / MEETING).open("a", encoding="utf-8") as meeting:
        meeting.write("\n- [ ] Подготовить синтетические материалы 📅 2025-02-02 ^open-task\n\n"
                      "![[symlink.png]]\n![[../Материалы/oversize.png]]\n![[../external.md]]\n")
    return vault


def verify_helper(binary, cluster, vault):
    with core(binary, cluster, forbidden_stderr=(MARKER.encode(), EXCLUDED.encode())) as client:
        SUPPORT["verify_health"](client, cluster)
        shared = client.request("entries.list")["items"]
        require(not shared, "Личные заметки видны в общем списке")
        items = client.request("entries.list", filters={"private": True})["items"]
        require(items and all(entry["private"] for entry in items), "Не все заметки личные")
        require(all(EXCLUDED not in entry["body"] and len(entry["body"].encode()) <= 16_384
                    for entry in items), "Прочитан исключённый источник или импортирована слишком большая заметка")
        meetings = [entry for entry in items if entry["kind"] == "meeting"]
        require(len(meetings) == 2, "Не импортированы встречи из двух структур")
        meeting = next(entry for entry in meetings if MARKER in entry["body"])
        legacy = next(entry for entry in meetings if entry["id"] != meeting["id"])
        require("SELECT 'это текст страницы';" in meeting["body"] and "\\q" in meeting["body"]
                and "\\." in meeting["body"] and 'Кавычки \' и "' in meeting["body"],
                "Содержимое Markdown было повреждено при загрузке SQL")
        require(len(meeting["participants"]) == 1 and meeting["projectId"] and not meeting["ownerId"],
                "Состав, проект или ответственный встречи неверны")
        legacy_tasks = [entry for entry in items if entry["parentId"] == legacy["id"] and entry["kind"] == "action"]
        require(len(legacy["participants"]) == 1 and legacy["participants"] != meeting["participants"]
                and len(legacy_tasks) == 1
                and legacy_tasks[0]["dueAt"] == "2025-02-02T21:00:00Z",
                "Состав или задача из второго формата не перенесены")
        require(any("Синтетический дневник" in entry["body"] for entry in items)
                and any("Синтетический материал" in entry["body"] for entry in items),
                "Дневник или материал с одноимённым проектом потерян")
        tasks = [entry for entry in items if entry["parentId"] == meeting["id"] and entry["kind"] == "action"]
        require(len(tasks) == 2, "Задача без даты завершения превратилась в открытое действие")
        opened = next(entry for entry in tasks if "Подготовить" in entry["body"])
        closed = next(entry for entry in tasks if "Согласовать" in entry["body"])
        require(opened["dueAt"] == "2025-02-01T21:00:00Z" and not opened["doneAt"]
                and closed["doneAt"] == "2025-01-31T21:00:00Z",
                "Срок или явная дата завершения потеряны на границе суток")
        client.request("entries.get", id=meeting["id"], error="NOT_FOUND")
        client.request("attachments.list", entryId=meeting["id"], error="NOT_FOUND")
        attachments = client.request("attachments.list", entryId=meeting["id"], private=True)["items"]
        require(len(attachments) == 1 and attachments[0]["filename"] == ATTACHMENT.name,
                "Не выполнены ограничения для вложений")
        stored = cluster.sql("SELECT encode(content, 'hex') FROM public.attachments;",
                             cluster.state()["database"])
        require(bytes.fromhex(stored) == (vault / ATTACHMENT).read_bytes(), "Байты вложения изменились")
        return meeting


def backup_before_apply(importer, plan, options):
    from db import unpack

    result = importer.call(*options, "--apply", plan["fingerprint"])
    require(result["applied"], "Подтверждённый импорт не был применён")
    copies = list(importer.backups.glob("*.tracebackup"))
    require(len(copies) == 1 and not (copies[0].stat().st_mode & 0o077),
            "Не создана закрытая резервная копия перед записью")
    dump = importer.root / "before.dump"
    manifest = unpack(copies[0], dump)
    database = importer.cluster.state()["database"]
    require(manifest["workspace"] == importer.cluster.verify(database) and manifest["schema"] == 3,
            "Копия относится к другой схеме или рабочему пространству")
    newdb = importer.cluster.newdb()
    try:
        with dump.open("rb") as stream:
            importer.cluster.compose("exec", "-T", "db", "pg_restore", "-U", "trace_app",
                                     "-d", newdb, "--no-owner", "--no-acl", "--exit-on-error", stdin=stream)
        require(importer.cluster.sql("SELECT count(*) FROM public.entries;", newdb) == "0",
                "Резервная копия сделана после записи импорта")
    finally:
        importer.cluster.sql("DROP DATABASE " + newdb + ";", admin=True)


def check_rejections(importer, binary, original, options, approved):
    cluster = importer.cluster
    database = cluster.state()["database"]
    old_workspace = cluster.verify(database)
    cluster.sql(f"UPDATE public.trace_meta SET workspace_id = '{FOREIGN_WORKSPACE}';", database)
    try:
        changed = snapshot(cluster)
        importer.call(*options, "--apply", approved, expected=False)
        require(snapshot(cluster) == changed, "Отказ в другом workspace оставил изменения")
    finally:
        cluster.sql(f"UPDATE public.trace_meta SET workspace_id = '{old_workspace}';", database)
    source = importer.vault / MEETING
    contents = source.read_bytes()
    try:
        source.write_bytes(contents + b"\nChanged source.\n")
        importer.call(*options, "--apply", approved, expected=False)
    finally:
        source.write_bytes(contents)
    with core(binary, cluster) as client:
        SUPPORT["verify_health"](client, cluster)
        importer.call(*options, "--apply", approved, expected=False)
    with RELEASE["hold_dump_lock"](sys.modules["db"], cluster):
        importer.call(*options, "--apply", approved, expected=False)
    require(snapshot(cluster) == original and not importer.backups.exists(),
            "Отказ до записи изменил данные или создал резервную копию")


def check_rollback(importer, options, before, approved):
    cluster = importer.cluster
    name = cluster.state()["database"]
    cluster.sql("""
        CREATE SEQUENCE public.test17_insert_reached;
        CREATE FUNCTION public.reject_test17_attachment() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            IF EXISTS (SELECT 1 FROM public.people)
                AND EXISTS (SELECT 1 FROM public.projects)
                AND EXISTS (SELECT 1 FROM public.entries)
                AND EXISTS (SELECT 1 FROM public.participants)
            THEN
                PERFORM nextval('public.test17_insert_reached');
            END IF;
            RAISE EXCEPTION 'TRACE-SYNTHETIC-EXCLUDED-17';
        END $$;
        CREATE TRIGGER reject_test17_attachment AFTER INSERT ON public.attachments
        FOR EACH ROW EXECUTE FUNCTION public.reject_test17_attachment();
    """, name)
    try:
        error = importer.call(*options, "--apply", approved, expected=False)
        require(cluster.sql("SELECT is_called FROM public.test17_insert_reached;", name) == "t",
                f"Ошибка возникла до вставки вложения и не проверила откат пакета. {error}")
        require(snapshot(cluster) == before, "Ошибка после вставок оставила частично импортированные данные")
    finally:
        cluster.sql("""DROP TRIGGER reject_test17_attachment ON public.attachments;
                    DROP FUNCTION public.reject_test17_attachment();
                    DROP SEQUENCE public.test17_insert_reached;""", name)
    # Isolate the backups from the failed transaction before checking the next one.
    importer.backups = importer.root / "Successful backups"


def check_repeats(importer, binary, options, meeting):
    after = snapshot(importer.cluster)
    repeat = importer.call(*options)
    require(all(change["new"] == change["conflict"] == 0 for change in repeat["changes"].values())
            and repeat["changes"]["entries"]["repeated"] > 0, "Точный повтор не распознан")
    importer.call(*options, "--apply", repeat["fingerprint"])
    require(snapshot(importer.cluster) == after and len(list(importer.backups.glob("*.tracebackup"))) == 1,
            "Точный повтор изменил базу или создал ещё одну копию")
    cluster = importer.cluster
    database = cluster.state()["database"]
    require(cluster.sql("SELECT bool_and(team = '') FROM public.people;", database) == "t",
            "Импорт не применил пустую команду для старых карточек")
    cluster.sql(f"UPDATE public.entries SET duration_minutes=25 WHERE id='{meeting['id']}';", database)
    try:
        changed = importer.call(*options)
        require(changed["changes"]["entries"]["conflict"] > 0 and changed["fingerprint"] is None,
                "Изменение длительности встречи не распознано как конфликт")
    finally:
        cluster.sql(f"UPDATE public.entries SET duration_minutes=NULL WHERE id='{meeting['id']}';", database)
    require(snapshot(cluster) == after, "Проверка изменения длительности затронула другие значения")
    source = importer.vault / MEETING
    contents = source.read_bytes()
    new_page = source.parent / "2025-02-02-Синтетический повтор.md"
    try:
        source.write_bytes(contents + b"\nChanged source.\n")
        new_page.write_text("# Синтетическая новая встреча\n", encoding="utf-8")
        plan = importer.call(*options)
        entries = plan["changes"]["entries"]
        require(entries["conflict"] > 0 and entries["new"] == 1,
                "План неверно классифицировал изменённый и новый источники")
        require(plan["fingerprint"] is None, "План с конфликтом выдал подтверждение применения")
        importer.call(*options, "--apply", json.dumps(plan["fingerprint"]), expected=False)
        require(snapshot(importer.cluster) == after, "Конфликт не отменил импорт всего пакета")
    finally:
        source.write_bytes(contents)
        new_page.unlink(missing_ok=True)

    with core(binary, importer.cluster) as client:
        entries = client.request("entries.list", filters={"private": True})["items"]
        action = next(entry for entry in entries if entry["parentId"] == meeting["id"] and entry["kind"] == "action")
        client.request("entries.update", id=action["id"], private=True, expectedRevision=action["revision"],
                       patch={"body": "Синтетическая правка в Trace"})
    edited = snapshot(importer.cluster)
    plan = importer.call(*options)
    require(plan["changes"]["entries"]["conflict"] > 0, "Ручная правка не обнаружена")
    require(plan["fingerprint"] is None, "План с ручной правкой выдал подтверждение применения")
    denied = json.dumps(plan["fingerprint"])
    importer.call(*options, "--apply", repeat["fingerprint"], expected=False)
    require(snapshot(importer.cluster) == edited, "Импорт перезаписал ручную правку в Trace")

    # The action is a leaf and can disappear after preview, removing the only conflict.
    action_id = action["id"]
    cluster.sql(f"DELETE FROM public.entries WHERE id = '{action_id}'::uuid;", database)
    without_action = snapshot(cluster)
    fresh = importer.call(*options)
    require(fresh["changes"]["entries"]["new"] == 1 and fresh["changes"]["entries"]["conflict"] == 0
            and fresh["fingerprint"], "Новый план не распознал исчезновение конфликта")
    importer.call(*options, "--apply", denied, expected=False)
    require(snapshot(cluster) == without_action, "Подтверждение конфликтного плана разрешило запись")


def run():
    os.umask(0o077)
    host = RELEASE["local_docker"]()
    require(host.startswith("unix:///") and os.getenv("DOCKER_HOST", host).startswith("unix:///"),
            "Приёмка работает только с локальным Docker")
    with tempfile.TemporaryDirectory(prefix="trace-core-test-") as temporary, contextlib.ExitStack() as stack:
        root = Path(temporary).resolve()
        binary = root / "trace-core"
        subprocess.run(["go", "build", "-mod=readonly", "-trimpath", "-tags", "tracetest",
                        "-ldflags", "-X main.profile=test", "-o", binary, "./cmd/trace-core"],
                       cwd=ROOT / "backend", env=dict(os.environ, GOTELEMETRY="off"), check=True, timeout=180)
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", binary], check=True, timeout=20)
        subprocess.run(["/usr/bin/codesign", "--verify", "--strict", binary], check=True, timeout=20)
        cluster = Cluster("test", root / "db")
        stack.callback(SUPPORT["dispose_and_check"], cluster)
        cluster.start()
        SUPPORT["inspect_storage"](cluster)
        vault = seed_vault(root)
        importer = Import(cluster, root, vault)
        original = snapshot(cluster)
        pointer = cluster.active.read_bytes()
        default = importer.call()
        require(default["changes"]["people"]["new"] == default["changes"]["projects"]["new"] == 0
                and default["changes"]["attachments"]["new"] == 0, "Импорт включил необязательные данные")
        options = ("--include-tasks", "--include-attachments", "--create-catalogs")
        plan = importer.call(*options)
        require(plan["changes"]["entries"]["new"] >= 7 and plan["changes"]["attachments"]["new"] == 1
                and plan["changes"]["people"]["new"] >= 1 and plan["changes"]["projects"]["new"] == 1
                and snapshot(cluster) == original, "План неполон или просмотр изменил базу")
        report = plan["report"]
        require(report.get("duplicate_tasks") == 1 and report.get("checked_without_completion_date") == 1
                and report.get("invalid_attachment_size") == 1 and report.get("split_pages") == 1
                and report.get("duplicate_page_titles", 0) > 0 and report.get("ignored_files", 0) > 0,
                "В отчёте не видны причины обработки синтетических повторов и исключений")
        approved = plan["fingerprint"]
        check_rejections(importer, binary, original, options, approved)
        check_rollback(importer, options, original, approved)
        backup_before_apply(importer, plan, options)
        meeting = verify_helper(binary, cluster, vault)
        check_repeats(importer, binary, options, meeting)
        require(cluster.active.read_bytes() == pointer, "Импорт переключил указатель активной базы")
        logs = cluster.compose("logs", "--no-color", "db", stderr=subprocess.STDOUT)
        require(all(marker.encode() not in logs for marker in (MARKER, EXCLUDED))
                and cluster.password.read_bytes().strip() not in logs,
                "PostgreSQL записала содержимое заметок или секрет в журнал")
    print("PASS: Obsidian two layouts, private records, links, dates, attachments, backup, "
          "database binding, locks, full rollback, repeats and manual edits")


if __name__ == "__main__":
    run()
