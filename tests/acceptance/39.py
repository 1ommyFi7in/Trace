#!/usr/bin/env python3
"""Verify the five action rows in the signed Orbit import and export screen."""
from pathlib import Path
import runpy
import shutil

from signed_workspace import TRACE, require


GROWTH = runpy.run_path(str(Path(__file__).with_name("37.py")))
PHASE = "transfer-spacing"


def run():
    with GROWTH["growth_workspace"](39, __doc__) as (app, cluster, files, artifacts):
        with GROWTH["native"](app, cluster) as rpc:
            require(rpc.request("entries.list")["items"] == [], "Ожидался пустой тестовый профиль")

        # Check only the images from this launch and retain diagnostics on failure.
        captures = files / "captures"
        try:
            result = TRACE["launch_smoke"](app, cluster, files, PHASE, GROWTH["NO_DOCKER"], captures)
            require(result == {"wide": "5", "narrow": "5"}, "Проверены не все действия раздела")
            for size in ("wide", "narrow"):
                image = captures / PHASE / f"{PHASE}-{size}.png"
                require(image.is_file(), f"Нет снимка {image.name}")
        finally:
            if captures.exists():
                shutil.copytree(captures, artifacts, dirs_exist_ok=True)
    print("PASS: отступы пяти действий импорта и экспорта в широком и узком окнах")


if __name__ == "__main__":
    run()
