#!/bin/sh
# Storage's nimble.lock with the SDK added, by Fable's procedure (e) [DECISIONS I128;
# tier5-plans/fable-checks/stepN-4-lock.md §3]. For the lift and every later relock that adds a
# package; until the lift, storage's lock stays upstream's and nothing commits what this writes.
#
# Why: plain `nimble lock` cannot add a package to storage's lock. A new requirement makes Nimble
# solve the whole graph, and the solve refuses storage's commit pin of chronos against metrics'
# range (N-4's P4 diagnosis, v12). These four steps give the lock with every pin unchanged:
#   1. storage.nimble: the SDK's requirement added, and chronos's commit pin written as the range
#      of the pinned install's declared version (>= X.Y.Z & < X.(Y+1).0);
#   2. `nimble lock --resolver:minver`, which takes the installed chronos at the pinned commit;
#   3. chronos's line put back as it was;
#   4. `nimble lock`, which keeps the pins, with chronos's commit label back.
# Then lockgate.py: every pin of the lock before unchanged, exactly the SDK's entry added; and
# storage.nimble as it was plus the requirement.
#
# It refuses to start unless the pinned chronos is installed in nimbledeps/pkgs2: without it,
# step 2 moves chronos to a release without closeThreadDispatcher (v8h). On any failure it puts
# storage.nimble, nimble.lock, nimbledeps/nimbledata2.json and nimbledeps' pkgs2 and bin listings
# back as they were. Nimble's caches under HOME are left as caches.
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
pinline=$(grep -E '^requires "chronos#[0-9a-f]{40}"$' storage.nimble)
rev=$(printf '%s' "$pinline" | sed -E 's/^requires "chronos#([0-9a-f]{40})"$/\1/')
sha=$(python3 -c '
import json, sys
c = json.load(open("nimble.lock"))["packages"]["chronos"]
if c.get("vcsRevision") != sys.argv[1]:
    sys.exit("the lock pins chronos at %s, storage.nimble at %s" % (c.get("vcsRevision"), sys.argv[1]))
print(c["checksums"]["sha1"])' "$rev") || die "chronos: the lock and storage.nimble disagree"
installs=$(cd nimbledeps/pkgs2 && ls -d chronos-*-"$sha" 2> /dev/null || true)
[ -n "$installs" ] && [ "$(printf '%s\n' "$installs" | wc -l | tr -d ' ')" = 1 ] ||
  die "the pinned chronos (checksum $sha) is not installed in nimbledeps/pkgs2; without it step 2 moves chronos (v8h)"
version=${installs#chronos-}
version=${version%-"$sha"}
major=${version%%.*}
rest=${version#*.}
minor=${rest%%.*}
range=">= $version & < $major.$((minor + 1)).0"
echo "chronos: $rev, checksum $sha, installed as $installs; step 2's range: $range"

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

replace_line() { # old new: storage.nimble with the one line `old` replaced by `new`
  awk -v old="$1" -v new="$2" '$0 == old { print new; n++; next } { print } END { if (n != 1) exit 1 }' \
    storage.nimble > "$tmp/storage.nimble.next"
  cat "$tmp/storage.nimble.next" > storage.nimble
}
chronos_at_pin() { # the lock still pins chronos at the commit and checksum
  python3 -c '
import json, sys
c = json.load(open("nimble.lock"))["packages"]["chronos"]
sys.exit(0 if c.get("vcsRevision") == sys.argv[1] and c["checksums"]["sha1"] == sys.argv[2] else 1)' "$rev" "$sha"
}

echo "== 1. the requirement, and chronos as $range"
rangeline="requires \"chronos $range\""
replace_line "$pinline" "$rangeline"
printf '\n# storage_module: the SDK (logos_module/tools/lock-with-sdk.sh).\nrequires "%s"\n' "$req" >> storage.nimble

echo "== 2. nimble lock --resolver:minver"
nimble --useSystemNim -y --resolver:minver lock
chronos_at_pin || {
  echo "lock-with-sdk: step 2 moved chronos off $rev" >&2
  exit 1
}

echo "== 3. chronos's commit pin back"
replace_line "$rangeline" "$pinline"

echo "== 4. nimble lock"
nimble --useSystemNim -y lock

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
added=$(ls nimbledeps/pkgs2 | sort | comm -13 "$tmp/pkgs2.before" - | tr '\n' ' ')
echo "installs added to nimbledeps/pkgs2: ${added:-none}"
ok=1
echo "lock-with-sdk: done; storage.nimble and nimble.lock are written, nothing is committed"
