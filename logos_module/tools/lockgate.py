#!/usr/bin/env python3
"""The gate of lock-with-sdk.sh [DECISIONS I128; tier5-plans/fable-checks/stepN-4-lock.md §3, §6a].

Usage: lockgate.py <lock before> <lock after> <expected package>

Passes only when every package of the lock before keeps its pin (version, vcsRevision, url,
downloadMethod, checksums), its dependency list and its keys, and exactly the expected package was
added. The count of pins comes from the lock before, never from a constant. The lock before is
the committed one, before lock-with-sdk.sh takes chronos's entry out of Nimble's input, so
chronos is checked like every other pin.

The `nim` entry is reported, not judged: every lock under --useSystemNim drops it, and whether the
lift accepts that is the lift's decision (Fable §3)."""

import json
import sys

FIELDS = ["version", "vcsRevision", "url", "downloadMethod", "checksums"]


def main(before_path, after_path, expected):
    with open(before_path) as f:
        before = json.load(f)["packages"]
    with open(after_path) as f:
        after = json.load(f)["packages"]
    problems = []
    pins = sorted(n for n in before if n != "nim")
    for name in pins:
        if name not in after:
            problems.append(f"{name}: gone")
            continue
        b, a = before[name], after[name]
        for field in FIELDS:
            if b.get(field) != a.get(field):
                problems.append(f"{name}.{field}: {b.get(field)} -> {a.get(field)}")
        if sorted(b.get("dependencies", [])) != sorted(a.get("dependencies", [])):
            changed = sorted(set(b.get("dependencies", [])) ^ set(a.get("dependencies", [])))
            problems.append(f"{name}.dependencies: {changed}")
        keys = sorted(set(a) ^ set(b))
        if keys:
            problems.append(f"{name}: keys differ {keys}")
    added = sorted(set(after) - set(before))
    if added != [expected]:
        problems.append(f"added {added}, expected exactly ['{expected}']")
    elif not isinstance(after[expected].get("checksums", {}).get("sha1"), str):
        problems.append(f"{expected}: no sha1 checksum")
    removed = sorted(set(before) - set(after) - {"nim"})
    if removed:
        problems.append(f"removed {removed}")

    print(f"lock before: {len(pins)} pins{' + nim' if 'nim' in before else ''}; "
          f"lock after: {len(after)} entries")
    if "nim" in before and "nim" not in after:
        print("note: the nim entry was dropped (Nimble under --useSystemNim; a lift decision)")
    elif "nim" in before and before["nim"] != after.get("nim"):
        print(f"note: the nim entry changed: {before['nim']} -> {after.get('nim')}")
    if expected in after:
        print(f"{expected}: {json.dumps(after[expected], sort_keys=True)}")
    if problems:
        print(f"FAIL ({len(problems)}):", *problems, sep="\n  ")
        return 1
    print(f"PASS: all {len(pins)} pins unchanged; exactly {expected} added")
    return 0


if __name__ == "__main__":
    if len(sys.argv) != 4:
        print(__doc__.splitlines()[2], file=sys.stderr)
        sys.exit(2)
    sys.exit(main(*sys.argv[1:]))
