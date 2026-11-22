#!/bin/sh
# Storage's nimble.lock with the SDK added, by Fable's short form [DECISIONS I128;
# tier5-plans/fable-checks/stepN-4-lock.md §6a]. For the lift and every later relock that adds a
# package; until the lift, storage's lock stays upstream's and nothing commits what this writes.
#
# Why: plain `nimble lock` cannot add a package to storage's lock. With a new requirement, Nimble
# solves the whole graph from the lock, and the lock's chronos entry, whose version holds storage's
# commit pin and no declared version, meets no range: the solve refuses it against metrics'
# `chronos >= 4.0.3` (N-4's P4 diagnosis, v12; upstream draft #201). Without that one entry, the
# solve keeps every other pin and takes chronos from storage.nimble's own commit pin (v12f). So:
#   1. storage.nimble: the SDK's requirement added, its only change;
#   2. nimble.lock: chronos's entry removed, as a JSON structure, never as text;
#   3. `nimble lock --offline`, which writes the lock from what is installed.
# Then lockgate.py, against the lock as it was before step 2, so chronos is checked like every
# other pin: every pin unchanged, exactly the SDK's entry added. And storage.nimble must be as it
# was, plus the requirement.
#
# No tool edits a lock (the extraction plan's rule): this one edits an input, the lock Nimble reads
# in step 3. Nimble writes the output, and the lock to commit is the file Nimble wrote, with no edit
# after it.
#
# The lift writes locks offline. So it refuses to start unless the pinned chronos is installed in
# nimbledeps/pkgs2, step 3 runs Nimble with --offline, and a lock that needed any other install
# Nimble lacked, the SDK's included, fails, whether it is refused offline or Nimble installed it
# anyway. Keep both checks: --offline stops the network, not a checkout from Nimble's own cache
# under HOME (scratch case D), so the failure on an added install is the check that holds. On any
# failure it puts
# storage.nimble, nimble.lock, nimbledeps/nimbledata2.json and nimbledeps' pkgs2 and bin listings
# back as they were. Nimble's caches under HOME are left as caches.
#
# The four-step form (the pin written as a range, `--resolver:minver`, the pin put back, `nimble
# lock`) also works. It stays in the diagnosis, not here: it depended on which chronos was installed
# (v8h).
#
# Usage: lock-with-sdk.sh <storage tree> [requirement]
#   requirement: default "logos_sdk >= 0.1.0 & < 0.2.0"; at the lift, the SDK's address and range.
#   SDK_NAME: the lock entry the requirement adds (default logos_sdk).
# The tree must be a git work tree (Nimble needs one) whose storage.nimble and nimble.lock are as
# committed. Every Nimble command passes --useSystemNim.
set -eu

die() {
  echo "lock-with-sdk: $*" >&2
  exit 2
}

[ $# -ge 1 ] && [ $# -le 2 ] || die "usage: lock-with-sdk.sh <storage tree> [requirement]"
here=$(cd "$(dirname "$0")" && pwd -P)
tree=$(cd "$1" && pwd -P) || die "no such tree: $1"
req=${2:-"logos_sdk >= 0.1.0 & < 0.2.0"}
sdk=${SDK_NAME:-logos_sdk}

cd "$tree"
[ "$(pwd -P)" = "$tree" ] || die "not in $tree"
[ -f storage.nimble ] && [ -f nimble.lock ] || die "$tree has no storage.nimble and nimble.lock"
[ -d nimbledeps/pkgs2 ] || die "$tree has no nimbledeps/pkgs2"
git rev-parse --is-inside-work-tree > /dev/null 2>&1 || die "$tree is not a git work tree"
git diff --quiet HEAD -- storage.nimble nimble.lock ||
  die "storage.nimble or nimble.lock differ from HEAD: start from the committed files"
if grep -q "^requires \"$sdk" storage.nimble; then die "storage.nimble already requires $sdk"; fi

# The pinned chronos: storage.nimble's commit pin, the lock's checksum for it, and its install.
pins=$(grep -cE '^requires "chronos#[0-9a-f]{40}"$' storage.nimble || true)
[ "$pins" = 1 ] || die "storage.nimble has $pins chronos commit pins, not one"
rev=$(grep -E '^requires "chronos#[0-9a-f]{40}"$' storage.nimble |
  sed -E 's/^requires "chronos#([0-9a-f]{40})"$/\1/')
sha=$(python3 -c '
import json, sys
c = json.load(open("nimble.lock"))["packages"]["chronos"]
if c.get("vcsRevision") != sys.argv[1]:
    sys.exit("the lock pins chronos at %s, storage.nimble at %s" % (c.get("vcsRevision"), sys.argv[1]))
print(c["checksums"]["sha1"])' "$rev") || die "chronos: the lock and storage.nimble disagree"
installs=$(cd nimbledeps/pkgs2 && ls -d chronos-*-"$sha" 2> /dev/null || true)
[ -n "$installs" ] && [ "$(printf '%s\n' "$installs" | wc -l | tr -d ' ')" = 1 ] ||
  die "the pinned chronos (checksum $sha) is not installed in nimbledeps/pkgs2; the lock is written offline, from what is installed"
echo "chronos: $rev, checksum $sha, installed as $installs"

tmp=$(mktemp -d)
cp storage.nimble nimble.lock "$tmp/"
[ -f nimbledeps/nimbledata2.json ] && cp nimbledeps/nimbledata2.json "$tmp/"
ls nimbledeps/pkgs2 | sort > "$tmp/pkgs2.before"
(ls nimbledeps/bin 2> /dev/null || true) | sort > "$tmp/bin.before"
ok=0

# Files are written back with `cat >`, never moved in: the file keeps its inode and its mode
# (TMPDIR can be a file system without POSIX modes, whose files read back as rwx).
restore() {
  cat "$tmp/storage.nimble" > storage.nimble
  cat "$tmp/nimble.lock" > nimble.lock
  if [ -f "$tmp/nimbledata2.json" ]; then cat "$tmp/nimbledata2.json" > nimbledeps/nimbledata2.json; fi
  ls nimbledeps/pkgs2 | sort | comm -13 "$tmp/pkgs2.before" - | while read -r d; do
    [ -n "$d" ] && rm -rf "nimbledeps/pkgs2/$d"
  done
  (ls nimbledeps/bin 2> /dev/null || true) | sort | comm -13 "$tmp/bin.before" - | while read -r b; do
    [ -n "$b" ] && rm -f "nimbledeps/bin/$b"
  done
  echo "lock-with-sdk: failed; storage.nimble, nimble.lock and nimbledeps are as they were" >&2
}
finish() {
  if [ "$ok" != 1 ]; then restore; fi
  rm -rf "$tmp"
}
trap finish EXIT
trap 'exit 1' INT TERM HUP

echo "== 1. the requirement"
printf '\n# storage_module: the SDK (logos_module/tools/lock-with-sdk.sh).\nrequires "%s"\n' "$req" >> storage.nimble

echo "== 2. chronos's entry out of the lock Nimble reads"
# As a structure: the JSON parsed, one key deleted, written back into the same file (its inode and
# mode kept). Nimble rewrites the whole file in step 3.
python3 -c '
import json, sys
with open("nimble.lock") as f:
    lock = json.load(f)
del lock["packages"]["chronos"]
with open("nimble.lock", "w") as f:
    json.dump(lock, f, indent=2)
    f.write("\n")'

echo "== 3. nimble lock, offline"
# The lift writes locks offline, from what is installed: --offline keeps Nimble off the network,
# and a lock that needs an install nimbledeps/pkgs2 lacks fails instead of fetching it.
nimble --useSystemNim -y --offline lock
added=$(ls nimbledeps/pkgs2 | sort | comm -13 "$tmp/pkgs2.before" - | tr '\n' ' ')
[ -z "$added" ] || {
  echo "lock-with-sdk: Nimble installed what nimbledeps/pkgs2 lacked: $added" >&2
  exit 1
}

echo "== the gate"
python3 "$here/lockgate.py" "$tmp/nimble.lock" nimble.lock "$sdk"
# storage.nimble: as it was, plus the requirement.
n=$(wc -l < "$tmp/storage.nimble" | tr -d ' ')
head -n "$n" storage.nimble | cmp -s - "$tmp/storage.nimble" || {
  echo "lock-with-sdk: storage.nimble's own lines changed" >&2
  exit 1
}
[ "$(tail -n +"$((n + 1))" storage.nimble | grep -c '^requires ')" = 1 ] || {
  echo "lock-with-sdk: storage.nimble gained other requirements" >&2
  exit 1
}
if git diff --summary -- storage.nimble nimble.lock | grep -q 'mode change'; then
  echo "lock-with-sdk: a file mode changed" >&2
  exit 1
fi
ok=1
echo "lock-with-sdk: done; storage.nimble and nimble.lock are written, nothing is committed"
