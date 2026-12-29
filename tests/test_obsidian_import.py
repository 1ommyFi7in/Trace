#!/usr/bin/env python3
"""Regression for an unresponsive Docker process during an import."""

import sys
import tempfile
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import obsidian_import


class ImportTransportTest(unittest.TestCase):
    def test_cluster_sql_keeps_import_timeouts(self):
        with tempfile.TemporaryDirectory() as root:
            cluster = obsidian_import.bounded_cluster(obsidian_import.Cluster("test", root))
            with patch.object(obsidian_import, "run_docker", return_value=b"t\n") as docker:
                self.assertEqual(cluster.sql("SELECT true;"), "t")
                cluster.sql("SELECT true;", timeout=900)
                cluster.sql("SELECT true;", timeout=5)
                cluster.compose("exec", "-T", "db", "pg_dump")
                cluster.compose("exec", "-T", "db", "psql", "-v", "trace_cli=1")
                self.assertEqual([call.kwargs["timeout"] for call in docker.call_args_list],
                                 [15, 15, 5, 600, 900])

    def test_total_timeout_closes_inherited_pipes(self):
        cluster = obsidian_import.bounded_cluster(SimpleNamespace(
            project="trace_test_deadbeef",
            port=5432,
            admin=Path("/unused"),
        ))
        run_docker = obsidian_import.run_docker
        for size in (0, 1024 * 1024):
            with self.subTest(size=size):
                def stall(command, *, timeout, **kwargs):
                    fake = [
                        sys.executable, "-c",
                        "import subprocess,sys,time;"
                        "subprocess.Popen([sys.executable,'-c','import time;time.sleep(6)']);"
                        "print('{',end='',flush=True);time.sleep(6)",
                    ]
                    return run_docker(fake, timeout=0.5, **kwargs)

                started = time.monotonic()
                with patch.object(obsidian_import, "run_docker", stall), self.assertRaisesRegex(
                    obsidian_import.ImportFailure, "Истекло время ожидания",
                ):
                    obsidian_import.transact(
                        cluster, "trace_123456789abcdef0", "00000000-0000-0000-0000-000000000000",
                        obsidian_import.SQL.read_bytes(), [b"x" * size],
                        lambda _: self.fail("unexpected approval"),
                    )
                self.assertLess(time.monotonic() - started, 4)


if __name__ == "__main__":
    unittest.main()
