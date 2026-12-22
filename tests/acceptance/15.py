#!/usr/bin/env python3
"""Exercise signed Trace, native request construction and an isolated reminder screen."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
QA = ROOT / "build/qa/15"
TRACE = runpy.run_path(str(ROOT / "tests/acceptance/10.py"))
SUPPORT = runpy.run_path(str(ROOT / "tests/acceptance/04.py"))
LAYOUT = runpy.run_path(str(ROOT / "tests/acceptance/11.py"))
Cluster, core, require = (SUPPORT[key] for key in ("Cluster", "core", "require"))
PUBLIC = "15000000-0000-0000-0000-000000000001"
PRIVATE = "15000000-0000-0000-0000-000000000002"
OTHER = "15000000-0000-0000-0000-000000000003"
PRIVATE_BODY = "TRACE-15-PRIVATE-SYNTHETIC"


def check_resource(app):
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], check=True, timeout=20)
    TRACE["check_app_icon"](app)
    return "Trace.icns"


def seed(binary, cluster, root):
    files = root / "Fixture files"
    files.mkdir()
    exports = files / "Exports"
    exports.mkdir()
    with core(binary, cluster, forbidden_stderr=(PRIVATE_BODY.encode(),)) as client:
        client.request("entries.create", id=OTHER, kind="action", body="Trace 15 restored action")
        archive = client.request("backup.export", directory=str(exports))["path"]
        (files / "reminders-archive.txt").write_text(archive, encoding="utf-8")
        client.request("entries.create", id=PUBLIC, kind="action", body="Trace 15 synthetic deadline",
                       dueAt="2035-01-16T13:15:00-05:00", followUpAt="2035-01-17T20:00:00+03:00")
        client.request("entries.create", id=PRIVATE, kind="action", private=True, body=PRIVATE_BODY,
                       dueAt="2035-01-16T09:15:00-05:00", followUpAt="2035-01-17T20:00:00+03:00")
    return files


def run(artifacts):
    os.umask(0o077)
    host = TRACE["local_docker"]()
    artifacts.mkdir(parents=True, exist_ok=True)
    subprocess.run(["bash", "scripts/build.sh", "smoke"], cwd=ROOT,
                   env=dict(os.environ, GOTELEMETRY="off"), check=True, timeout=210)
    app = ROOT / "build/smoke/Trace Smoke.app"
    icon = check_resource(app)
    binary = app / "Contents/Helpers/trace-core"
    with tempfile.TemporaryDirectory(prefix="trace-core-test-") as temporary, contextlib.ExitStack() as stack:
        root = Path(temporary).resolve()
        cluster = Cluster("test", root / "Reminders QA")
        stack.callback(SUPPORT["dispose_and_check"], cluster)
        cluster.start()
        SUPPORT["inspect_storage"](cluster)
        files = seed(binary, cluster, root)
        snapshot = TRACE["launch_smoke"](app, cluster, files, "reminders", host, artifacts)
        require(snapshot == dict(authorization="recorded-only", schedule="deadline+follow-up+repeat+time-zone",
                                 actions="open+snooze+conflict+complete", scope="private-excluded+restore+rollback",
                                 removal="repeat+disable", preview="redacted+explicit", future="visible"),
                "Не совпали выполненные проверки напоминаний")
        with core(binary, cluster, forbidden_stderr=(PRIVATE_BODY.encode(),)) as client:
            entry = client.request("entries.get", id=PUBLIC)
            require(entry["doneAt"] and entry["dueAt"] == "2035-01-18T16:30:00Z",
                    "Действие и изменение срока не записаны в PostgreSQL")
            client.request("entries.get", id=PRIVATE, error="NOT_FOUND")
            require(client.request("entries.get", id=PRIVATE, private=True)["doneAt"] is None,
                    "Уведомление изменило личную запись")
            require(client.request("entries.get", id=OTHER)["doneAt"] is None,
                    "Устаревшее уведомление изменило запись в исходной базе")
    images = {name: LAYOUT["describe"](artifacts / "reminders" / (name + ".png"))
              for name in ("focus-reminders", "reminders-settings", "reminders-planned")}
    (artifacts / "report.json").write_text(
        json.dumps(dict(checks=snapshot, images=images, icon=icon, signature="codesign --verify --deep --strict"),
                   indent=2, ensure_ascii=False) + "\n", encoding="utf-8",
    )
    print("PASS: signed reminder UI, local notification requests, dates, actions, privacy and database switching")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--artifacts", type=Path, default=QA)
    run(parser.parse_args().artifacts.resolve())
