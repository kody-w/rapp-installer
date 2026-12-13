#!/bin/bash
# Regression for the installer's update decision, with real git and real repos.
# Run: bash tests/test_update_decision.sh [path/to/install.sh]
#
# An unpinned existing install is updated by COMMIT (HEAD against origin/main),
# never by version number. This loads the REAL install.sh functions (everything
# but its final `main "$@"` line) into a throwaway $HOME whose clone URL is
# redirected (git url.insteadOf) to a local bare repo, stubs only the heavy steps
# (prerequisites, venv, pip, CLI wrapper, server launch), and runs the real main().
# The installer itself runs the way users run it: `set -e` from its own first
# lines, without -u or pipefail (this test's own strict mode is switched off
# inside the installer's subshell).
# Nothing here touches your ~/.brainstem, the network, or a port.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INSTALLER="${1:-$REPO_ROOT/install.sh}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/brainstem-update-test-XXXXXX")"
PASS=0
FAIL=0

cleanup_tests() {
    case "$WORK" in
        */brainstem-update-test-??????) rm -rf "$WORK" ;;
        *) echo "Refusing to remove unexpected test directory: $WORK" >&2 ;;
    esac
}
trap cleanup_tests EXIT

pass() { PASS=$((PASS + 1)); echo "  ✓ $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  ✗ $1"; }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

# The harness loads install.sh without running it, so its last line must be the
# single entry call.
if [ "$(tail -n 1 "$INSTALLER")" != 'main "$@"' ]; then
    echo "  ✗ $INSTALLER must end with 'main \"\$@\"'"
    exit 1
fi
LIB="$WORK/install_functions.sh"
sed '$d' "$INSTALLER" > "$LIB"

REPO_URL="https://github.com/kody-w/rapp-installer.git"
export GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@localhost
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@localhost
unset GIT_DIR GIT_WORK_TREE

# A fresh case: an upstream work repo, its bare "origin", and an install cloned
# through the installer's real URL, carrying a user's custom agent, .env and an
# edited (tracked) soul.md.
new_case() {
    CASE="$WORK/$1"
    UP="$CASE/upstream"
    BARE="$CASE/origin.git"
    SRC="$CASE/home/.brainstem/src"
    mkdir -p "$CASE/home" "$UP"
    export GIT_CONFIG_GLOBAL="$CASE/gitconfig"
    : > "$GIT_CONFIG_GLOBAL"
    git config --global init.defaultBranch main
    git config --global "url.file://$BARE.insteadOf" "$REPO_URL"

    git -C "$UP" init --quiet -b main
    mkdir -p "$UP/rapp_brainstem/agents"
    printf '0.6.19\n' > "$UP/rapp_brainstem/VERSION"
    printf 'You are a helpful brainstem.\n' > "$UP/rapp_brainstem/soul.md"
    printf 'class BasicAgent: pass\n' > "$UP/rapp_brainstem/agents/basic_agent.py"
    printf '# bundled\n' > "$UP/rapp_brainstem/agents/context_memory_agent.py"
    printf 'print("brainstem P")\n' > "$UP/rapp_brainstem/brainstem.py"
    mkdir -p "$UP/rapp_brainstem/web"
    printf '<html>P</html>\n' > "$UP/rapp_brainstem/web/index.html"
    git -C "$UP" add -A
    git -C "$UP" commit --quiet -m "release 0.6.19"
    git -C "$UP" tag brainstem-v0.6.19
    printf '0.6.20\n' > "$UP/rapp_brainstem/VERSION"
    printf 'print("brainstem A")\n' > "$UP/rapp_brainstem/brainstem.py"
    git -C "$UP" commit --quiet -am "release 0.6.20"
    git clone --quiet --bare "$UP" "$BARE"

    git clone --quiet "$REPO_URL" "$SRC"
    printf 'class MyAgent: pass\n' > "$SRC/rapp_brainstem/agents/my_custom_agent.py"
    printf 'GITHUB_MODEL=auto\n# USER-ENV\n' > "$SRC/rapp_brainstem/.env"
    printf '\nUSER-SOUL-EDIT\n' >> "$SRC/rapp_brainstem/soul.md"
}

# Commit on upstream and publish it as origin's main. VERSION is NOT bumped.
publish_commit() {
    printf 'print("brainstem %s")\n' "$1" > "$UP/rapp_brainstem/brainstem.py"
    git -C "$UP" commit --quiet -am "change $1, same VERSION"
    git -C "$UP" push --quiet "$BARE" main
    git -C "$UP" rev-parse HEAD
}

head_of() { git -C "$SRC" rev-parse HEAD; }

# Everything a user would notice: commit, working tree, stash, and their files.
snapshot() {
    {
        git -C "$SRC" rev-parse HEAD
        git -C "$SRC" status --porcelain
        git -C "$SRC" stash list
        cat "$SRC/rapp_brainstem/soul.md" "$SRC/rapp_brainstem/.env" \
            "$SRC/rapp_brainstem/agents/my_custom_agent.py" "$SRC/rapp_brainstem/brainstem.py"
    } 2>&1
}

# Run the real main() with only the heavy steps stubbed. Extra arguments go to
# main (e.g. --version). FAKE_GIT_FAIL=merge,reset makes those git subcommands fail
# (only when called as `git <subcommand>`, which is how the update step calls them).
run_installer() {
    set +e
    (
        # Users run `curl ... | bash`: the installer's own `set -e`, no -u, no pipefail.
        set +u +o pipefail
        export HOME="$CASE/home"
        mkdir -p "$CASE/tmp"
        export TMPDIR="$CASE/tmp"
        cd "$CASE"
        # shellcheck disable=SC1090
        source "$LIB"
        check_prereqs() { PYTHON_CMD=""; echo "STUB check_prereqs"; }
        setup_venv() { :; }
        setup_deps() { :; }
        ensure_deps() { :; }
        install_cli() { :; }
        create_env() { :; }
        launch_brainstem() { echo "STUB launch at $(git -C "$BRAINSTEM_HOME/src" rev-parse HEAD)"; }
        if [ -n "${FAKE_GIT_FAIL:-}" ]; then
            git() {
                case ",$FAKE_GIT_FAIL," in
                    *",$1,"*) echo "fatal: simulated $1 failure" >&2; return 1 ;;
                esac
                command git "$@"
            }
        fi
        main "$@"
    ) > "$CASE/raw.log" 2>&1
    RC=$?
    set -e
    sed $'s/\033\\[[0-9;]*m//g' "$CASE/raw.log" > "$CASE/out.log"
}

has() { grep -qF -- "$1" "$CASE/out.log"; }
lacks() { ! grep -qF -- "$1" "$CASE/out.log"; }
show_log_on_fail() { [ "$FAIL" -eq "$1" ] || { echo "    --- installer output ---"; sed 's/^/    | /' "$CASE/out.log"; }; }

echo "=== update decision (real git, install.sh) ==="

# ── 1. Same commit → no update ───────────────────────────────────────────────
echo "--- same commit: nothing to do ---"
new_case same
f0=$FAIL
BEFORE="$(snapshot)"
A="$(head_of)"
run_installer
check "exits 0" '[ "$RC" -eq 0 ]'
check "says already up to date, with version and commit" 'has "Already up to date (v0.6.20, ${A:0:7})"'
check "does not run the update step" 'lacks "Update available" && lacks "Upgrade complete" && lacks "Backed up soul"'
check "launches the install as it is" 'has "STUB launch at $A"'
check "install untouched (commit, tree, stash, user files)" '[ "$(snapshot)" = "$BEFORE" ]'
show_log_on_fail "$f0"

# ── 2. Different commit, SAME VERSION → update (the reused-number bug) ───────
echo "--- different commit, same VERSION: updates ---"
new_case samever
f0=$FAIL
A="$(head_of)"
B="$(publish_commit B)"
check "precondition: both commits carry VERSION 0.6.20" \
    '[ "$(git -C "$UP" show "$A:rapp_brainstem/VERSION")" = "$(git -C "$UP" show "$B:rapp_brainstem/VERSION")" ]'
run_installer
check "exits 0" '[ "$RC" -eq 0 ]'
check "sees the update although the number is the same" 'has "Update available: v0.6.20 (${A:0:7}) → v0.6.20 (${B:0:7})"'
check "HEAD is now origin/main" '[ "$(head_of)" = "$B" ]'
check "new code is on disk" 'grep -q "brainstem B" "$SRC/rapp_brainstem/brainstem.py"'
check "reports the upgrade truthfully" 'has "Upgrade complete: v0.6.20 (${B:0:7})" && has "RAPP Brainstem v0.6.20 installed!"'
check "no failure reported" 'lacks "Update failed" && lacks "Could not check"'
check "custom agent survived" '[ -f "$SRC/rapp_brainstem/agents/my_custom_agent.py" ]'
check "edited soul.md survived" 'grep -q USER-SOUL-EDIT "$SRC/rapp_brainstem/soul.md"'
check ".env survived" 'grep -q USER-ENV "$SRC/rapp_brainstem/.env"'
check "launches the updated commit" 'has "STUB launch at $B"'
show_log_on_fail "$f0"

# ── 3. Fetch fails → truthful red error, old install untouched ───────────────
echo "--- fetch failure: truthful error, nothing changed ---"
new_case fetchfail
f0=$FAIL
A="$(head_of)"
publish_commit C >/dev/null
mv "$BARE" "$BARE.unreachable"
BEFORE="$(snapshot)"
run_installer
check "exits 0 and still launches (as before for update errors)" '[ "$RC" -eq 0 ] && has "STUB launch at $A"'
check "says the check failed, in red, with git's reason" \
    'grep -qF $'"'"'\033[0;31m✗ Could not check for updates: fatal:'"'"' "$CASE/raw.log"'
check "says nothing was changed" 'has "Nothing was changed — starting your current install (v0.6.20, ${A:0:7})"'
check "never claims success" 'lacks "Upgrade complete" && lacks "Already up to date" && lacks "installed!" && lacks "Framework updated"'
check "install untouched (commit, tree, stash, user files)" '[ "$(snapshot)" = "$BEFORE" ]'
show_log_on_fail "$f0"

# ── 4. Update step fails (the fast-forward fails) → truthful, restored ───────
echo "--- update step failure: truthful error, install as before ---"
new_case updatefail
f0=$FAIL
A="$(head_of)"
publish_commit D >/dev/null
BEFORE="$(snapshot)"
FAKE_GIT_FAIL=merge run_installer
check "exits 0 and launches the old commit" '[ "$RC" -eq 0 ] && has "STUB launch at $A"'
check "says the update failed, in red, with the reason" \
    'grep -qF $'"'"'\033[0;31m✗ Update failed: fatal: simulated merge failure'"'"' "$CASE/raw.log"'
check "says nothing was changed" 'has "Nothing was changed — keeping your current install (v0.6.20, ${A:0:7})"'
check "banner does not claim an install" 'has "Update failed (see above)" && lacks "installed!" && lacks "Upgrade complete" && lacks "Framework updated"'
check "install exactly as before (tracked edits back from the stash)" '[ "$(snapshot)" = "$BEFORE" ]'
show_log_on_fail "$f0"

# ── 5. On another branch, behind main → that branch is fast-forwarded ──────
echo "--- on a branch other than main, behind main: fast-forwarded, branch kept ---"
new_case offmain
f0=$FAIL
A="$(head_of)"
git -C "$UP" push --quiet "$BARE" main:dev
git -C "$SRC" fetch --quiet origin
git -C "$SRC" checkout --quiet -b dev --track origin/dev
E="$(publish_commit E)"
run_installer
check "HEAD is now origin/main, still on branch dev" '[ "$(head_of)" = "$E" ] && [ "$(git -C "$SRC" symbolic-ref --short HEAD)" = dev ]'
check "reports the upgrade truthfully" 'has "Upgrade complete: v0.6.20 (${E:0:7})" && lacks "Update failed"'
check "edited soul.md survived" 'grep -q USER-SOUL-EDIT "$SRC/rapp_brainstem/soul.md"'
show_log_on_fail "$f0"

# ── 6. Formerly pinned (detached HEAD), now unpinned → lands on main ─────────
echo "--- detached (formerly pinned) install: fast-forwards onto main ---"
new_case detached
f0=$FAIL
git -C "$SRC" checkout --quiet brainstem-v0.6.19
F="$(publish_commit F)"
run_installer
check "HEAD is now origin/main, on branch main" '[ "$(head_of)" = "$F" ] && [ "$(git -C "$SRC" symbolic-ref --short HEAD)" = main ]'
check "reports the upgrade truthfully" 'has "Upgrade complete: v0.6.20 (${F:0:7})" && lacks "Update failed"'
check "custom agent and .env survived" '[ -f "$SRC/rapp_brainstem/agents/my_custom_agent.py" ] && grep -q USER-ENV "$SRC/rapp_brainstem/.env"'
check "edited soul.md survived" 'grep -q USER-SOUL-EDIT "$SRC/rapp_brainstem/soul.md"'
show_log_on_fail "$f0"

# ── 6b. Detached, but the local main has a commit of its own → main kept ─────
echo "--- detached install whose local main has its own commit: main untouched ---"
new_case detachedmain
f0=$FAIL
printf '# mine\n' >> "$SRC/rapp_brainstem/agents/basic_agent.py"
git -C "$SRC" commit --quiet -am "user commit on main"
M="$(head_of)"
git -C "$SRC" checkout --quiet brainstem-v0.6.19
G="$(publish_commit G)"
run_installer
check "HEAD is now origin/main (detached)" '[ "$(head_of)" = "$G" ] && ! git -C "$SRC" symbolic-ref -q HEAD >/dev/null'
check "the local main still holds the user's commit" '[ "$(git -C "$SRC" rev-parse refs/heads/main)" = "$M" ]'
check "reports the upgrade truthfully" 'has "Upgrade complete: v0.6.20 (${G:0:7})" && lacks "Update failed"'
show_log_on_fail "$f0"

# ── 7. Pinned install keeps working exactly as before ────────────────────────
echo "--- pinned install: unchanged behaviour ---"
new_case pinned
f0=$FAIL
P="$(git -C "$UP" rev-parse brainstem-v0.6.19)"
run_installer --version v0.6.19
check "exits 0" '[ "$RC" -eq 0 ]'
check "skips the commit check" 'lacks "Checking for updates"'
check "checks out the pinned tag" '[ "$(head_of)" = "$P" ] && has "Checked out brainstem-v0.6.19" && has "Pinned to v0.6.19"'
check "custom agent and .env survived" '[ -f "$SRC/rapp_brainstem/agents/my_custom_agent.py" ] && grep -q USER-ENV "$SRC/rapp_brainstem/.env"'
show_log_on_fail "$f0"

# ── 8. Broken checkout (VERSION deleted) on the same commit → repaired ───────
echo "--- VERSION file missing: the update step repairs the checkout ---"
new_case noversion
f0=$FAIL
A="$(head_of)"
rm "$SRC/rapp_brainstem/VERSION"
run_installer
check "exits 0" '[ "$RC" -eq 0 ]'
check "VERSION is back and HEAD is origin/main" '[ -f "$SRC/rapp_brainstem/VERSION" ] && [ "$(head_of)" = "$A" ]'
check "reports the repair truthfully" 'has "Restored the missing rapp_brainstem/VERSION from ${A:0:7} (v0.6.20)" && has "Install repaired: v0.6.20 (${A:0:7})" && lacks "Update failed" && lacks "Upgrade complete"'
check "user files survived" 'grep -q USER-SOUL-EDIT "$SRC/rapp_brainstem/soul.md" && grep -q USER-ENV "$SRC/rapp_brainstem/.env" && [ -f "$SRC/rapp_brainstem/agents/my_custom_agent.py" ]'
show_log_on_fail "$f0"

# ── 10. Local commit ahead of main → untouched, launched as it is ────────────
echo "--- local commit ahead of main: untouched and launched ---"
new_case ahead
f0=$FAIL
printf '# my local fix\n' >> "$SRC/rapp_brainstem/brainstem.py"
git -C "$SRC" commit --quiet -am "user local commit"
U="$(head_of)"
printf 'LOCAL-EDIT\n' >> "$SRC/rapp_brainstem/agents/basic_agent.py"
BEFORE="$(snapshot)"
run_installer
check "exits 0 and launches the user's commit" '[ "$RC" -eq 0 ] && has "STUB launch at $U"'
check "says, in one plain line, why it was not updated" \
    'has "Your install has its own commits that aren'"'"'t on main, so it wasn'"'"'t updated (v0.6.20, ${U:0:7})"'
check "no alarm, no update, no false claim" \
    'lacks "Update failed" && lacks "Could not check" && lacks "Nothing was changed" && lacks "Upgrade complete" && lacks "Backed up soul"'
check "install untouched (commit, tree, stash, user files)" '[ "$(snapshot)" = "$BEFORE" ] && grep -q LOCAL-EDIT "$SRC/rapp_brainstem/agents/basic_agent.py"'
show_log_on_fail "$f0"

# ── 11. Diverged (own commit + new main) → untouched ─────────────────────────
echo "--- diverged from main: untouched ---"
new_case diverged
f0=$FAIL
printf '# my local fix\n' >> "$SRC/rapp_brainstem/agents/basic_agent.py"
git -C "$SRC" commit --quiet -am "user local commit"
U="$(head_of)"
publish_commit H >/dev/null
BEFORE="$(snapshot)"
run_installer
check "exits 0 and launches the user's commit" '[ "$RC" -eq 0 ] && has "STUB launch at $U"'
check "says why it was not updated" 'has "Your install has its own commits that aren'"'"'t on main, so it wasn'"'"'t updated (v0.6.20, ${U:0:7})"'
check "never claims or attempts an update" 'lacks "Upgrade complete" && lacks "Update failed" && lacks "Framework updated" && lacks "installed!"'
check "install untouched; the user's commit is still main" '[ "$(snapshot)" = "$BEFORE" ] && [ "$(git -C "$SRC" rev-parse refs/heads/main)" = "$U" ]'
show_log_on_fail "$f0"

# ── 11b. No history in common with main → untouched ─────────────────────────
echo "--- no history in common with main: untouched ---"
new_case unrelated
f0=$FAIL
U="$(head_of)"
OTHER="$CASE/other"
git -C "$CASE" init --quiet -b main other
printf '0.6.21\n' > "$OTHER/VERSION"
git -C "$OTHER" add -A
git -C "$OTHER" commit --quiet -m "unrelated root"
git -C "$OTHER" push --quiet --force "$BARE" main
BEFORE="$(snapshot)"
run_installer
check "exits 0 and launches the install as it is" '[ "$RC" -eq 0 ] && has "STUB launch at $U"'
check "says why it was not updated" 'has "Your install shares no history with main, so it wasn'"'"'t updated (v0.6.20, ${U:0:7})"'
check "install untouched" '[ "$(snapshot)" = "$BEFORE" ] && lacks "Upgrade complete"'
show_log_on_fail "$f0"

# ── 12. pull.rebase=true and merge.ff=false → still a pure fast-forward ──────
echo "--- pull.rebase=true / merge.ff=false: still a pure fast-forward ---"
new_case rebasecfg
f0=$FAIL
git config --global pull.rebase true
git config --global merge.ff false
A="$(head_of)"
printf 'LOCAL-EDIT\n' >> "$SRC/rapp_brainstem/agents/basic_agent.py"
J="$(publish_commit J)"
run_installer
check "HEAD is exactly origin/main (no rebase, no merge commit)" '[ "$(head_of)" = "$J" ] && [ "$(git -C "$SRC" rev-parse refs/heads/main)" = "$J" ]'
check "the old commit is an ancestor (a fast-forward)" 'git -C "$SRC" merge-base --is-ancestor "$A" HEAD'
check "tracked edits are back in the tree, nothing left in the stash" \
    'grep -q LOCAL-EDIT "$SRC/rapp_brainstem/agents/basic_agent.py" && grep -q USER-SOUL-EDIT "$SRC/rapp_brainstem/soul.md" && [ -z "$(git -C "$SRC" stash list)" ]'
check "reports the upgrade truthfully" 'has "Upgrade complete: v0.6.20 (${J:0:7})" && lacks "Update failed"'
show_log_on_fail "$f0"

# ── 13. Edits clash with the update → updated, edits kept in the stash ───────
echo "--- tracked edit clashes with the update: updated, edits said to be in the stash ---"
new_case clash
f0=$FAIL
printf '# MY-CLASHING-EDIT\n' >> "$SRC/rapp_brainstem/brainstem.py"
K="$(publish_commit K)"
run_installer
check "HEAD is origin/main and its code runs (no conflict markers)" \
    '[ "$(head_of)" = "$K" ] && grep -q "brainstem K" "$SRC/rapp_brainstem/brainstem.py" && ! grep -q "<<<<<<<" "$SRC/rapp_brainstem/brainstem.py"'
check "says the edits clash, none was re-applied, all are in git stash" 'has "clash with this update, so none of them was re-applied" && has "All of them are saved in git stash" && has "git stash list"'
check "the edit is in the stash" '[ "$(git -C "$SRC" stash list | wc -l | tr -d " ")" = 1 ] && git -C "$SRC" stash show -p | grep -q MY-CLASHING-EDIT'
check "soul.md edit and .env survived" 'grep -q USER-SOUL-EDIT "$SRC/rapp_brainstem/soul.md" && grep -q USER-ENV "$SRC/rapp_brainstem/.env"'
check "reports the upgrade (HEAD is the target)" 'has "Upgrade complete: v0.6.20 (${K:0:7})" && lacks "Update failed"'
show_log_on_fail "$f0"

# ── 14. git fails part-way through the update → tree restored, honest ────────
echo "--- update fails part-way (unwritable dir): restored, stash popped, honest ---"
new_case partial
f0=$FAIL
A="$(head_of)"
printf 'print("brainstem L")\n' > "$UP/rapp_brainstem/brainstem.py"
printf '<html>L</html>\n' > "$UP/rapp_brainstem/web/index.html"
git -C "$UP" commit --quiet -am "change L"
git -C "$UP" push --quiet "$BARE" main
BEFORE="$(snapshot)"
chmod a-w "$SRC/rapp_brainstem/web"
run_installer
chmod u+w "$SRC/rapp_brainstem/web"
check "exits 0 and launches the old commit" '[ "$RC" -eq 0 ] && has "STUB launch at $A"'
check "says the update failed, with git's reason" 'has "Update failed: error: unable to unlink"'
check "says nothing was changed, and it is true" \
    'has "Nothing was changed — keeping your current install (v0.6.20, ${A:0:7})" && [ "$(snapshot)" = "$BEFORE" ]'
check "the old code is on disk, not a mix" \
    'grep -q "brainstem A" "$SRC/rapp_brainstem/brainstem.py" && grep -q "<html>P</html>" "$SRC/rapp_brainstem/web/index.html"'
check "stash was popped (the edit is in the tree, stash empty)" 'grep -q USER-SOUL-EDIT "$SRC/rapp_brainstem/soul.md" && [ -z "$(git -C "$SRC" stash list)" ]'
check "never claims success" 'lacks "Upgrade complete" && lacks "installed!" && has "Update failed (see above)"'
show_log_on_fail "$f0"

# ── 15. Restoring itself fails → says so, never "Nothing was changed" ────────
echo "--- update and restore both fail: says so, points at the stash ---"
new_case norestore
f0=$FAIL
A="$(head_of)"
publish_commit M >/dev/null
FAKE_GIT_FAIL=merge,reset run_installer
check "says it could not be put back" 'has "could not be put back exactly as it was"'
check "never claims nothing was changed or success" 'lacks "Nothing was changed" && lacks "Upgrade complete" && lacks "installed!"'
check "says the edits are in git stash, and they are" \
    'has "Your edits to tracked files are saved in git stash" && git -C "$SRC" stash show -p | grep -q USER-SOUL-EDIT'
show_log_on_fail "$f0"

# ── 15b. A stale .git/index.lock, clean tree → fails before changing anything ──
# The owner's real install had an empty index.lock 42 hours old. The merge and
# every restore command fail on it, yet nothing changed: the check decides.
echo "--- stale .git/index.lock, clean tree: fails, says nothing was changed and why ---"
new_case staleLock
f0=$FAIL
git -C "$SRC" checkout --quiet -- rapp_brainstem/soul.md
A="$(head_of)"
publish_commit N >/dev/null
LOCK="$(cd "$SRC/.git" && pwd)/index.lock"
: > "$LOCK"
BEFORE="$(snapshot)"
run_installer
check "the update fails, on git's lock" 'has "Update failed: fatal: Unable to create" || has "Update failed: error: Unable to create"'
check "says nothing was changed (and is never called a mix)" \
    'has "Nothing was changed — keeping your current install (v0.6.20, ${A:0:7})" && lacks "could not be put back" && lacks "a mix of the two versions"'
check "names the lock file as the reason, and says when it can be removed" \
    'has "Why: git'"'"'s lock file is there: $LOCK" && has "If no git program is running, it can be removed"'
check "HEAD unchanged, install exactly as before" '[ "$(head_of)" = "$A" ] && [ "$(snapshot)" = "$BEFORE" ]'
check "the lock is left for the owner, never removed by the installer" '[ -e "$LOCK" ]'
check "launches the old commit, never claims success" 'has "STUB launch at $A" && lacks "Upgrade complete" && lacks "installed!"'
show_log_on_fail "$f0"

# ── 15c. A stale lock with tracked edits → stash fails first; same truth ──────
echo "--- stale .git/index.lock, tracked edits: fails, nothing changed, reason named ---"
new_case staleLockEdits
f0=$FAIL
A="$(head_of)"
publish_commit O >/dev/null
LOCK="$(cd "$SRC/.git" && pwd)/index.lock"
: > "$LOCK"
BEFORE="$(snapshot)"
run_installer
check "says the update failed and nothing was changed" \
    'has "Update failed:" && has "Nothing was changed — keeping your current install (v0.6.20, ${A:0:7})"'
check "names the lock file as the reason" 'has "Why: git'"'"'s lock file is there: $LOCK"'
check "install exactly as before, edits in the tree, lock left" '[ "$(snapshot)" = "$BEFORE" ] && [ -e "$LOCK" ]'
show_log_on_fail "$f0"

# ── 16. Offline and VERSION missing → no crash, truthful, untouched ──────────
echo "--- offline and VERSION missing: truthful, untouched, launched ---"
new_case offnover
f0=$FAIL
A="$(head_of)"
rm "$SRC/rapp_brainstem/VERSION"
mv "$BARE" "$BARE.unreachable"
BEFORE="$(snapshot)"
run_installer
check "exits 0 and launches the install as it is" '[ "$RC" -eq 0 ] && has "STUB launch at $A"'
check "says the check failed and nothing was changed" \
    'has "Could not check for updates: fatal:" && has "Nothing was changed — starting your current install (v?, ${A:0:7})"'
check "install untouched" '[ "$(snapshot)" = "$BEFORE" ] && [ ! -e "$SRC/rapp_brainstem/VERSION" ]'
show_log_on_fail "$f0"

# ── 17. The target ships a file the user already has (untracked) → updated ───
echo "--- the release ships an agent the user already has: updated, theirs kept ---"
new_case collide
f0=$FAIL
printf 'class Weather: pass  # USER-WEATHER\n' > "$SRC/rapp_brainstem/agents/weather_agent.py"
printf 'class Weather: pass  # SHIPPED-WEATHER\n' > "$UP/rapp_brainstem/agents/weather_agent.py"
printf 'print("brainstem W")\n' > "$UP/rapp_brainstem/brainstem.py"
git -C "$UP" add -A
git -C "$UP" commit --quiet -m "ship weather_agent.py"
git -C "$UP" push --quiet "$BARE" main
W="$(git -C "$UP" rev-parse HEAD)"
run_installer
check "HEAD is now origin/main" '[ "$(head_of)" = "$W" ] && grep -q "brainstem W" "$SRC/rapp_brainstem/brainstem.py"'
check "the user's bytes are kept over the shipped copy" 'grep -q USER-WEATHER "$SRC/rapp_brainstem/agents/weather_agent.py"'
check "the release's copy is in git" 'git -C "$SRC" show HEAD:rapp_brainstem/agents/weather_agent.py | grep -q SHIPPED-WEATHER'
check "says so, naming the file" 'has "Kept your own rapp_brainstem/agents/weather_agent.py in place of the copy this release ships; the release'"'"'s copy is in git"'
check "reports the upgrade truthfully" 'has "Upgrade complete: v0.6.20 (${W:0:7})" && lacks "Update failed"'
check "other user files survived; nothing left set aside" \
    'grep -q USER-SOUL-EDIT "$SRC/rapp_brainstem/soul.md" && [ -f "$SRC/rapp_brainstem/agents/my_custom_agent.py" ] && [ -z "$(ls "$CASE/tmp" | grep brainstem-aside)" ]'
run_installer
check "the next run is up to date (never stuck), theirs still kept" \
    'has "Already up to date (v0.6.20, ${W:0:7})" && grep -q USER-WEATHER "$SRC/rapp_brainstem/agents/weather_agent.py"'
show_log_on_fail "$f0"

# ── 18. Same, but the update fails part-way → everything put back exactly ────
echo "--- the release ships an agent the user has, update fails part-way: restored exactly ---"
new_case collidefail
f0=$FAIL
A="$(head_of)"
printf 'class Weather: pass  # USER-WEATHER\n' > "$SRC/rapp_brainstem/agents/weather_agent.py"
printf 'class Weather: pass  # SHIPPED-WEATHER\n' > "$UP/rapp_brainstem/agents/weather_agent.py"
printf '<html>W</html>\n' > "$UP/rapp_brainstem/web/index.html"
git -C "$UP" add -A
git -C "$UP" commit --quiet -m "ship weather_agent.py, change web"
git -C "$UP" push --quiet "$BARE" main
BEFORE="$(snapshot)"
STATUS_BEFORE="$(git -C "$SRC" status --porcelain --untracked-files=all)"
chmod a-w "$SRC/rapp_brainstem/web"
run_installer
chmod u+w "$SRC/rapp_brainstem/web"
check "says the update failed, and nothing was changed" \
    'has "Update failed: error: unable to unlink" && has "Nothing was changed — keeping your current install (v0.6.20, ${A:0:7})"'
check "install exactly as before, untracked files included" \
    '[ "$(snapshot)" = "$BEFORE" ] && [ "$(git -C "$SRC" status --porcelain --untracked-files=all)" = "$STATUS_BEFORE" ]'
check "the user's own file is back, byte for byte, still untracked" \
    'grep -q USER-WEATHER "$SRC/rapp_brainstem/agents/weather_agent.py" && ! grep -q SHIPPED "$SRC/rapp_brainstem/agents/weather_agent.py"'
check "nothing left set aside; never claims success" \
    '[ -z "$(ls "$CASE/tmp" | grep brainstem-aside)" ] && lacks "Upgrade complete" && lacks "Kept your own"'
show_log_on_fail "$f0"

# ── 19. A failure reason never ends on a dangling colon ──────────────────────
echo "--- git's listed file names are part of the reason ---"
check "names follow an 'error: ... following ...:' line, three at most" \
    '[ "$( (source "$LIB"; git_error_reason "$(printf "error: The following untracked working tree files would be overwritten by merge:\n\ta/x.py\n\ta/y.py\n\ta/z.py\n\ta/w.py\nPlease move or remove them before you merge.\nAborting")") )" = "error: The following untracked working tree files would be overwritten by merge: a/x.py, a/y.py, a/z.py (and 1 more)" ]'
check "a plain fatal: line is unchanged" \
    '[ "$( (source "$LIB"; git_error_reason "$(printf "fatal: repository not found\nmore")") )" = "fatal: repository not found" ]'

# ── 20. A release renames a shipped file by case only → git's own rename ─────
echo "--- the release renames a shipped agent by case only: updated, never called the user's ---"
new_case caserename
f0=$FAIL
printf 'class HN: pass  # v1\n' > "$UP/rapp_brainstem/agents/Hacker_News_agent.py"
git -C "$UP" add -A
git -C "$UP" commit --quiet -m "ship Hacker_News_agent.py"
git -C "$UP" push --quiet "$BARE" main
git -C "$SRC" fetch --quiet origin
git -C "$SRC" merge --quiet --ff-only origin/main
git -C "$UP" rm --quiet --cached rapp_brainstem/agents/Hacker_News_agent.py
rm "$UP/rapp_brainstem/agents/Hacker_News_agent.py"
printf 'class HN: pass  # v2 FIXED\n' > "$UP/rapp_brainstem/agents/hacker_news_agent.py"
git -C "$UP" add -A
git -C "$UP" commit --quiet -m "rename to hacker_news_agent.py, by case only"
git -C "$UP" push --quiet "$BARE" main
R="$(git -C "$UP" rev-parse HEAD)"
if [ "$(git -C "$SRC" config --bool core.ignorecase)" != true ]; then
    echo "  - skipped: this filesystem is case-sensitive (core.ignorecase is not true), so a case-only rename cannot collide here"
else
    run_installer
    check "precondition: the clone has core.ignorecase=true" '[ "$(git -C "$SRC" config --bool core.ignorecase)" = true ]'
    check "the update lands" '[ "$(head_of)" = "$R" ] && has "Upgrade complete: v0.6.20 (${R:0:7})" && lacks "Update failed"'
    check "the release's new copy is on disk" \
        'grep -q "v2 FIXED" "$SRC/rapp_brainstem/agents/hacker_news_agent.py" && [ -z "$(git -C "$SRC" status --porcelain --untracked-files=no -- rapp_brainstem/agents)" ]'
    check "never calls the shipped file the user's own" 'lacks "Kept your own"'
fi
show_log_on_fail "$f0"

# ── 21. Every localhost URL names the port the server will bind ────────────
# On the owner's real install (PORT=50812 in the environment) the installer said
# "sign in at http://localhost:7071/login" while the server started on 50812.
# This runs the REAL launch_brainstem with only its outside world stubbed: the
# sign-in request fails (so the hint is printed), /health answers at once, and
# `open` records the URL instead of opening a browser.
echo "--- the sign-in hint, health poll and browser use the server's real port ---"
run_launch() {   # <case> <PORT value, or -unset-> <.env contents>
    local d="$WORK/launch-$1"
    mkdir -p "$d/home/.brainstem/src/rapp_brainstem" "$d/home/.brainstem/venv/bin"
    printf '%s' "$3" > "$d/home/.brainstem/src/rapp_brainstem/.env"
    printf '#!/bin/bash\nexit 0\n' > "$d/home/.brainstem/venv/bin/python"
    chmod +x "$d/home/.brainstem/venv/bin/python"
    : > "$d/urls"
    set +e
    (
        set +u +o pipefail
        export HOME="$d/home"
        # shellcheck disable=SC1090
        source "$LIB"
        if [ "$2" = "-unset-" ]; then unset PORT; else export PORT="$2"; fi
        curl() {
            case "$*" in
                *github.com*) return 22 ;;
                *localhost*) printf 'HEALTH %s\n' "${@: -1}" >> "$d/urls"; return 0 ;;
            esac
            return 1
        }
        open() { printf 'OPEN %s\n' "$1" >> "$d/urls"; }
        xdg-open() { open "$@"; }
        lsof() { :; }
        launch_brainstem
        wait
    ) < /dev/null > "$d/out.log" 2>&1
    set -e
    LAUNCH_OUT="$(sed $'s/\033\\[[0-9;]*m//g' "$d/out.log")"
    LAUNCH_URLS="$(cat "$d/urls")"
}
launch_names() {   # every localhost URL the run showed or used names this port, and no other
    local want="localhost:$1" all
    all="$(printf '%s\n%s\n' "$LAUNCH_OUT" "$LAUNCH_URLS" | grep -o 'localhost:[0-9]*' | sort -u)"
    [ "$all" = "$want" ] && grep -qF "sign in at http://$want/login" <<< "$LAUNCH_OUT" \
        && grep -qxF "HEALTH http://$want/health" <<< "$LAUNCH_URLS" && grep -qxF "OPEN http://$want" <<< "$LAUNCH_URLS"
}
f0=$FAIL
run_launch envport 50812 $'PORT=9000\n'
check "PORT in the environment wins (as python-dotenv leaves it): 50812" 'launch_names 50812'
[ "$FAIL" -eq "$f0" ] || printf '    | %s\n' "$LAUNCH_OUT" "$LAUNCH_URLS"
run_launch dotenv -unset- $'GITHUB_MODEL=auto\nPORT=8123\n'
check "no PORT in the environment: .env's PORT=8123" 'launch_names 8123'
run_launch dotenvq -unset- $'PORT=1\nexport PORT="8124"  # mine\n'
check "the last PORT= line in .env, quoted and exported: 8124" 'launch_names 8124'
run_launch default -unset- $'GITHUB_MODEL=auto\n'
check "no PORT anywhere: the default, 7071" 'launch_names 7071'
run_launch blank -unset- $'PORT=\n'
check "a blank PORT= in .env: 7071, as brainstem.py falls back" 'launch_names 7071'
run_launch junk abc $'PORT=8125\n'
check "a PORT that is not a number: 7071, as brainstem.py falls back" 'launch_names 7071'
check "no user-facing localhost URL in install.sh names 7071 by hand" \
    '! grep -v "^[[:space:]]*#" "$INSTALLER" | grep -q "localhost:7071"'
check "nor in install.ps1" '! grep -v "^[[:space:]]*#" "$REPO_ROOT/install.ps1" | grep -q "localhost:7071"'

# ── 9. Launch never changes code ─────────────────────────────────────────────
echo "--- launch has no update of its own ---"
check "install.sh launch_brainstem runs no git pull/fetch/reset/checkout" \
    '! (source "$LIB"; declare -f launch_brainstem) | grep -Eq "git[^|;]*(pull|fetch|reset|checkout)"'
check "install.ps1 Launch-Brainstem runs no git pull/fetch/reset/checkout" \
    '! awk "/^function Launch-Brainstem/{f=1} /^function Main/{f=0} f" "$REPO_ROOT/install.ps1" | grep -Eq "git[^|;]*(pull|fetch|reset|checkout)"'
check "installers no longer decide by comparing version numbers" \
    '! grep -Eq "version_gt|Compare-SemVer|REMOTE_VERSION_URL" "$INSTALLER" "$REPO_ROOT/install.ps1"'

# install.ps1 cannot run here (no PowerShell), so pin its update method statically:
# an ancestor check, a fast-forward, and no reset onto the target or `git pull`.
PS1="$REPO_ROOT/install.ps1"
check "install.ps1 never hard-resets onto FETCH_HEAD or origin/main" \
    '! grep -Eiq "reset[^\"]*--hard[^\"]*(FETCH_HEAD|origin/main)|\"reset\", *\"--hard\", *\"(FETCH_HEAD|origin/main)" "$PS1"'
check "install.ps1 decides with an ancestor check" 'grep -q "\"merge-base\", \"--is-ancestor\"" "$PS1"'
check "install.ps1 updates by fast-forward only" 'grep -q "\"merge\", \"--ff-only\"" "$PS1"'
code_of() { grep -v '^[[:space:]]*#' "$1"; }
check "install.ps1 has no git pull" '! code_of "$PS1" | grep -Eq "git +pull|\"pull\""'
check "install.sh has no git pull and no reset onto origin/main" \
    '! code_of "$INSTALLER" | grep -Eq "git +pull|reset[^\"]*--hard[^\"]*(FETCH_HEAD|origin/main)"'

echo ""
echo "=== update decision: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
