#!/usr/bin/env python3
"""Compile les tests puis exécute les bundles XCTest en parallèle (macOS).

Usage : scripts/test-parallel.py [--no-build] [--jobs N] [filtre ...]
Un filtre garde les classes dont « Cible.Classe » contient le texte donné.
"""
import argparse
import concurrent.futures
import pathlib
import re
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
LARGE_TARGET = 60  # au-delà, les classes d'une cible sont réparties en lots


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--no-build", action="store_true")
    parser.add_argument("--jobs", type=int, default=3)
    parser.add_argument("--timeout", type=int, default=400, help="secondes par lot")
    parser.add_argument("filters", nargs="*")
    options = parser.parse_args()

    if not options.no_build:
        subprocess.run(["swift", "build", "--build-tests"], cwd=ROOT, check=True)
    listing = subprocess.run(["swift", "test", "list", "--skip-build"], cwd=ROOT,
                             check=True, capture_output=True, text=True).stdout
    targets = {}
    for line in listing.splitlines():
        match = re.fullmatch(r"(\w+)\.(\w+)/\w+", line.strip())
        if match and (not options.filters or any(f in f"{match[1]}.{match[2]}" for f in options.filters)):
            classes = targets.setdefault(match[1], {})
            classes[match[2]] = classes.get(match[2], 0) + 1
    if not targets:
        sys.exit("Aucun test ne correspond.")

    jobs = []
    for target, classes in targets.items():
        lots = options.jobs if sum(classes.values()) > LARGE_TARGET else 1
        names = sorted(classes)
        for index in range(lots):
            if lot := names[index::lots]:
                jobs.append((f"{target}-{index}", target, lot, sum(classes[name] for name in lot)))
    jobs.sort(key=lambda job: -job[3])
    logs = pathlib.Path(tempfile.mkdtemp(prefix="termiable-tests-"))

    def run(job):
        name, target, classes, expected = job
        selection = ",".join(f"{target}.{item}" for item in classes)
        log = logs / f"{name}.log"
        with log.open("w") as output:
            try:
                code = subprocess.run(
                    ["xcrun", "xctest", "-XCTest", selection, f".build/debug/{target}.xctest"],
                    cwd=ROOT, stdout=output, stderr=subprocess.STDOUT, timeout=options.timeout).returncode
            except subprocess.TimeoutExpired:
                code = "délai dépassé"
        text = log.read_text(errors="replace")
        counts = [len(re.findall(rf"Test Case '.*' {state} \(", text)) for state in ("passed", "failed", "skipped")]
        failed = re.findall(r"Test Case '(.*)' failed \(", text)
        # Un bundle qui s'arrête en route ne doit pas passer pour un succès.
        missing = expected - sum(counts)
        return name, code, counts, failed, missing

    with concurrent.futures.ThreadPoolExecutor(options.jobs) as pool:
        results = list(pool.map(run, jobs))
    passed, failed, skipped = (sum(result[2][i] for result in results) for i in range(3))
    broken = False
    for name, code, _, failures, missing in results:
        if code != 0 or failures or missing:
            broken = True
            print(f"ÉCHEC {name} (code {code}, {missing} test(s) sans résultat)")
            for failure in failures:
                print(f"  {failure}")
    print(f"{passed} réussis, {failed} échoués, {skipped} ignorés. Journaux : {logs}")
    sys.exit(1 if broken else 0)


if __name__ == "__main__":
    main()
