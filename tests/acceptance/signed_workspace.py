"""Shared fixture for the signed app, its actual import kit and an isolated PostgreSQL."""
import argparse
import contextlib
import os
from pathlib import Path
import runpy
import tempfile

ROOT = Path(__file__).resolve().parents[2]
TRACE = runpy.run_path(str(ROOT / "tests/acceptance/11.py"))["TRACE"]
SUPPORT = runpy.run_path(str(ROOT / "tests/acceptance/04.py"))
Cluster, core, require = (SUPPORT[key] for key in ("Cluster", "core", "require"))


def run(number, exercise, description):
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument("--artifacts", type=Path, default=ROOT / f"build/qa/{number}/after")
    parser.add_argument("--built", action="store_true", help="Use the already built signed smoke app")
    args = parser.parse_args()
    os.umask(0o077)
    host = TRACE["local_docker"]()
    app = TRACE["signed_smoke"](built=args.built)
    with tempfile.TemporaryDirectory(prefix="trace-core-test-") as temporary, contextlib.ExitStack() as stack:
        root = Path(temporary).resolve()
        cluster = Cluster("test", root / f"Workspace {number}")
        stack.callback(SUPPORT["dispose_and_check"], cluster)
        cluster.start()
        SUPPORT["inspect_storage"](cluster)
        files = root / "Fixture files"
        files.mkdir()

        def launch(phase):
            return TRACE["launch_smoke"](app, cluster, files, phase, host, args.artifacts.resolve())

        def client():
            return core(app / "Contents/Helpers/trace-core", cluster)

        exercise(client, launch, files, app, cluster)
