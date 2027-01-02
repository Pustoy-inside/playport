# SPDX-License-Identifier: GPL-3.0-or-later
"""Run from the repo root on macOS with Xcode. Use the actual report ZIP writer."""
from pathlib import Path
import json
import subprocess
import zipfile

src = Path("app/Sources/S1Probe")
work = Path(".work/perftest")
work.mkdir(parents=True, exist_ok=True)
code = (src / "UI/GameDetailView.swift").read_text()
archive = code[code.index("    static func archive("):code.index("    /// The system share sheet", code.index("    static func archive("))]
# Isolate both the temporary report and the persistent cache from the host.
root = 'URL(fileURLWithPath: ".work/perftest", isDirectory: true)'
(work / "Archive.swift").write_text("""
import Foundation
enum LibraryModel { static func log(_ line: String) { print(line) } }
@MainActor enum ProblemReport {
""" + archive.replace("fm.temporaryDirectory", root) + "}\n")
perf = (src / "GamePerformance.swift").read_text()
(work / "Recorder.swift").write_text(perf.replace(
    "static let shared = GamePerformance()", 'static let shared = GamePerformance(directory: ' +
    root + '.appendingPathComponent("cache"))'))
subprocess.run(["swiftc", "-swift-version", "6", "-module-cache-path", ".work/cache",
                str(work / "Archive.swift"), str(work / "Recorder.swift"),
                "app/HostIOKit/Sources/HostIOKit/PresentRate.swift", "app/tests/game_performance.swift", "-o", str(work / "checks")], check=True)
result = subprocess.run([str(work / "checks")], text=True, stdout=subprocess.PIPE, timeout=60)
print(result.stdout)
result.check_returncode()
result = result.stdout
with zipfile.ZipFile(next(line[4:] for line in result.splitlines() if line.startswith("ZIP "))) as z:
    files = {Path(n).name: z.read(n) for n in z.namelist() if not n.endswith("/")}
    assert files["playport.log"] == b"fixture"
    assert json.loads(files["performance.json"])["overall"]["intervals"] == 602
    archive = json.loads(files["performance-history.json"])
    assert archive["historySchema"] == 1 and 1 <= len(archive["runs"]) <= 6
    assert archive["runs"][-1] == json.loads(files["performance.json"])
print("PASS ProblemReport.archive latest, history and original log")
