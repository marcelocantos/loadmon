# Copyright 2026 Marcelo Cantos
# SPDX-License-Identifier: Apache-2.0
"""Run the sampling-correctness analysis against a copy of the product sources.

Usage (queue it through Pueue; it compiles with two jobs):
    uv run docs/analysis/sampling-correctness-2026-11-22/run.py [--filter NAME] [--keep]

The copy differs from the repository in one way only: in LoadmonDaemonKit every
`Date().timeIntervalSince1970` reads `AnalysisClock.wall()`, which returns the
real time unless a test sets `AnalysisClock.override`. The script proves that by
reversing the substitution and comparing the bytes with the repository's file.
Everything runs in a temporary directory under `scratch-root`; no product file,
no live data directory and no service is touched.

Adapted from the 2026-11-21 Codex partial `run_sampling_analysis.py`.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

WALL = 'Date().timeIntervalSince1970'
FAKE = 'AnalysisClock.wall()'

PACKAGE = '''// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "Analysis", platforms: [.macOS(.v14)], targets: [
.target(name: "LoadmonKit", swiftSettings: [.swiftLanguageMode(.v5)]),
.target(name: "LoadmonDaemonKit", dependencies: ["LoadmonKit"], swiftSettings: [.swiftLanguageMode(.v5)],
 linkerSettings: [.linkedLibrary("sqlite3"), .linkedFramework("IOKit"), .linkedFramework("CoreWLAN"),
                  .linkedFramework("SystemConfiguration")]),
.testTarget(name: "AnalysisTests", dependencies: ["LoadmonDaemonKit", "LoadmonKit"],
            swiftSettings: [.swiftLanguageMode(.v5)])])
'''

CLOCK = '''// Added by the analysis runner; not part of the product.
import Foundation
public enum AnalysisClock {
    public static var override: Double?
    public static func wall() -> Double { override ?? Date().timeIntervalSince1970 }
}
'''


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--filter')
    parser.add_argument('--keep', action='store_true', help='keep the scratch package')
    args = parser.parse_args()
    here = Path(__file__).resolve().parent
    repo = here.parents[2]
    root = Path(subprocess.check_output(['scratch-root'], text=True).strip())
    work = Path(tempfile.mkdtemp(prefix='loadmon-sampling-2026-11-22-', dir=root))
    try:
        replaced = {}
        digests = {}
        for target in ['LoadmonKit', 'LoadmonDaemonKit']:
            for source in sorted((repo / 'Sources' / target).rglob('*.swift')):
                text = source.read_text()
                rel = source.relative_to(repo)
                digests[str(rel)] = hashlib.sha256(text.encode()).hexdigest()
                if target == 'LoadmonDaemonKit' and WALL in text:
                    assert FAKE not in text
                    changed = text.replace(WALL, FAKE)
                    assert changed.replace(FAKE, WALL) == text
                    replaced[str(rel)] = text.count(WALL)
                    text = changed
                out = work / rel
                out.parent.mkdir(parents=True, exist_ok=True)
                out.write_text(text)
        (work / 'Sources/LoadmonDaemonKit/AnalysisClock.swift').write_text(CLOCK)
        tests = work / 'Tests' / 'AnalysisTests'
        tests.mkdir(parents=True)
        for file in sorted(here.rglob('*.swift')):
            shutil.copy2(file, tests / file.name)
        (work / 'Package.swift').write_text(PACKAGE)
        head = subprocess.check_output(['git', '-C', str(repo), 'rev-parse', 'HEAD'], text=True).strip()
        print(json.dumps({'head': head, 'clock_substitutions': replaced, 'product_source_sha256': digests},
                         sort_keys=True), flush=True)
        env = dict(os.environ, ANALYSIS_SCRATCH=str(work / 'scratch'))
        (work / 'scratch').mkdir()
        command = ['swift', 'test', '--package-path', str(work), '--jobs', '2', '--disable-sandbox',
                   '--no-parallel']
        if args.filter:
            command += ['--filter', args.filter]
        result = subprocess.run(command, env=env)
        raise SystemExit(result.returncode)
    finally:
        if args.keep:
            print(f'kept {work}', flush=True)
        else:
            shutil.rmtree(work, ignore_errors=True)


if __name__ == '__main__':
    main()
