# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise the draft packaging branch with local stand-ins for pp and gh."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]


class DeliveryNotices(unittest.TestCase):
    def test_package_uses_the_builds_pristine_registry(self):
        scratch = REPO / ".work/tmp"
        scratch.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=scratch) as tmp:
            root = Path(tmp)
            build = root / ".work"
            out = build / "out/test-release-unsigned-1"
            out.mkdir(parents=True)
            (out / "example.ipa").write_bytes(b"fixture")
            (out / "provenance.txt").write_text("fixture\n")
            for name in ("ci/deliver.sh", "build/lib.sh", "build/env.sh", "CHANGELOG-Dishnur.md"):
                (root / name).parent.mkdir(exist_ok=True)
                shutil.copyfile(REPO / name, root / name)
            (root / "ci/build-request.json").write_text('{"build":"test"}')
            (root / "pins.lock").write_text("idevice 123abc\n")
            (root / "gh").write_text('#!/bin/sh\necho "$*" >> calls\n')
            (root / "gh").chmod(0o755)
            (root / "pp").write_text("""#!/bin/sh
set -eu
case "$1" in
source) mkdir -p "$2" ;;
notices)
    home=${RUST_NOTICE_CARGO_HOME:-$PLAYPORT_BUILD/inputs/rust/cargo}
    test -d "$home/registry" && test ! -e "$home/registry/plist.h" || exit 1
    mkdir "$2"
    ;;
*) exit 1 ;;
esac
""")
            (root / "pp").chmod(0o755)
            dirty = build / "inputs/rust/cargo/registry"
            dirty.mkdir(parents=True)
            (dirty / "plist.h").write_text("generated")
            pristine = build / "cache/rust-notice-cargo-123abc/registry"
            pristine.mkdir(parents=True)
            env = dict(PATH=f"{root}:{os.defpath}:/sbin", GITHUB_ACTIONS="true", RUNNER_OS="Linux",
                       GITHUB_REPOSITORY="Pustoy-inside/playport", GITHUB_WORKSPACE=tmp,
                       GITHUB_RUN_ID="1", GITHUB_RUN_ATTEMPT="1", GITHUB_STEP_SUMMARY=str(root / "summary"),
                       PLAYPORT_BUILD=str(build))
            for state in ("clean", "contaminated", "missing"):
                with self.subTest(state=state):
                    if state == "contaminated":
                        (pristine / "plist.h").write_text("unexpected")
                    elif state == "missing":
                        shutil.rmtree(pristine)
                    (root / "calls").write_text("")
                    subprocess.run(["bash", "ci/deliver.sh", "package"], cwd=root, env=env, check=True)
                    calls = (root / "calls").read_text()
                    for archive in ("Playport-source.tar", "Playport-notices.tar.gz"):
                        self.assertEqual(archive in calls, state == "clean")
                    self.assertIn("package.log", calls)
                    self.assertEqual((dirty / "plist.h").read_text(), "generated")
                    shutil.rmtree(build / "delivery")
