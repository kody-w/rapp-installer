#!/bin/bash
# rapp_brainstem/VERSION only goes up, and a number is never used twice.
# Run: bash tests/test_version_monotonic.sh
#
# VERSION must be strictly greater than every number already released:
#   * every version tag (brainstem-vX.Y.Z, vX.Y.Z): its name and the VERSION in its tree
#   * the VERSION on origin/main now, and every VERSION main has ever carried
#   * the BURNED numbers below: shipped to users without a tag, never to be reused
# The one allowed equality is the release itself: HEAD is the tagged commit, or
# HEAD is origin/main (the post-release smoke run on main).
# Needs the full history and tags (CI: actions/checkout with fetch-depth: 0).

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# Released without a tag (0.6.17-0.6.19 reached main, then main was reverted to
# 0.6.16). Burned forever; RELEASING.md lists them too.
BURNED="0.6.17 0.6.18 0.6.19"

# Tags whose name is not the version they mark. Tags are immutable, so these
# are listed rather than fixed: the tree's VERSION counts as released and the
# name's number can never be used (it would collide with the tag).
#   v1.0.0 marks a 0.6.0 tree.
MISNAMED_TAGS="v1.0.0"

echo "=== VERSION only goes up ==="

python3 - "$REPO_ROOT" "$BURNED" "$MISNAMED_TAGS" <<'PY'
import re
import subprocess
import sys

root, burned, misnamed = sys.argv[1], sys.argv[2].split(), set(sys.argv[3].split())
SEMVER = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")
TAG = re.compile(r"^(?:brainstem-)?v?(\d+\.\d+\.\d+)$")
failures = []
passes = []


def git(*args):
    r = subprocess.run(["git", "-C", root, *args], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def key(v):
    return tuple(int(x) for x in SEMVER.match(v).groups())


def version_at(rev):
    v = git("show", f"{rev}:rapp_brainstem/VERSION")
    return v.strip() if v and SEMVER.match(v.strip()) else None


with open(f"{root}/rapp_brainstem/VERSION") as f:
    current = f.read().strip()
if not SEMVER.match(current):
    print(f"  ✗ rapp_brainstem/VERSION is not X.Y.Z: {current!r}")
    sys.exit(1)

head = git("rev-parse", "HEAD")
if not head:
    print("  ✗ not a git checkout — this test needs the repo history and tags")
    sys.exit(1)
main = git("rev-parse", "--verify", "--quiet", "refs/remotes/origin/main")
if not main:
    failures.append("no origin/main — fetch it (CI: actions/checkout with fetch-depth: 0)")

# (number, where it was released, kind, commit): kind is burned, tag or main.
released = [(v, "burned (released without a tag)", "burned", None) for v in burned]
reserved = []  # numbers that may never be used, but need not be exceeded

tags = [t for t in (git("tag", "-l") or "").splitlines() if TAG.match(t)]
if not tags:
    failures.append("no version tags visible — fetch tags (CI: actions/checkout with fetch-depth: 0)")
for t in tags:
    commit = git("rev-parse", f"{t}^{{commit}}")
    name_v = TAG.match(t).group(1)
    tree_v = version_at(commit)
    if tree_v:
        released.append((tree_v, f"VERSION in tag {t}", "tag", commit))
    if t in misnamed:
        reserved.append((name_v, f"tag {t} (marks a {tree_v or 'no-VERSION'} tree)"))
        continue
    released.append((name_v, f"tag {t}", "tag", commit))
    if tree_v and tree_v != name_v:
        failures.append(f"tag {t} marks a tree whose VERSION is {tree_v}: tag each release vX.Y.Z on the commit whose VERSION is X.Y.Z")

if main:
    main_v = version_at(main)
    if main_v:
        released.append((main_v, "VERSION on origin/main", "main", main))
    for c in (git("log", "--full-history", "--format=%H", main, "--", "rapp_brainstem/VERSION") or "").splitlines():
        v = version_at(c)
        if v:
            released.append((v, f"VERSION on main's history ({c[:7]})", "main", c))

main_now = version_at(main) if main else None
for v, where, kind, commit in released:
    if key(v) > key(current):
        failures.append(f"VERSION {current} goes DOWN: {v} was already released ({where})")
    elif v == current:
        # Equal is fine only for the release itself: HEAD is the tagged commit,
        # or HEAD is origin/main and main carries this number.
        same_release = (kind == "tag" and commit == head) or \
                       (kind == "main" and head == main and main_now == v)
        if not same_release:
            failures.append(f"VERSION {current} is REUSED: already released ({where}); bump it")
for v, where in reserved:
    if v == current:
        failures.append(f"VERSION {current} cannot be used: {where} already holds that number")

others = [v for v, _, _, _ in released if v != current]
highest = max(others, key=key) if others else "none"
this_release = " (HEAD is this release itself)" if len(others) != len(released) else ""
passes.append(f"VERSION {current} is above every released number{this_release}; "
              f"highest other: {highest}; {len(tags)} tags; burned {', '.join(burned)}")

with open(f"{root}/RELEASING.md") as f:
    releasing = f.read()
missing = [v for v in burned if v not in releasing]
if missing:
    failures.append(f"RELEASING.md does not list burned version(s): {', '.join(missing)}")
else:
    passes.append("RELEASING.md lists every burned version")

if failures:
    for msg in failures:
        print(f"  ✗ {msg}")
    sys.exit(1)
for msg in passes:
    print(f"  ✓ {msg}")
PY
