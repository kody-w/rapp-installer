#!/bin/bash
# Regression for the installer's update decision, with real git and real repos.
# Run: bash tests/test_update_decision.sh [path/to/install.sh]
#
# An unpinned existing install is updated by COMMIT (HEAD against origin/main),
# never by version number. This loads the REAL install.sh functions (everything
# but its final `main "$@"` line) into a throwaway $HOME whose clone URL is
# redirected (git url.insteadOf) to a local bare repo, stubs only the heavy steps
# (prerequisites, venv, pip, CLI wrapper, server launch), and runs the real main().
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
# main (e.g. --version). FAKE_GIT_FAIL=pull,reset makes those git subcommands fail.
run_installer() {
    set +e
    (
        export HOME="$CASE/home"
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

# ── 4. Update step fails (pull and reset both fail) → truthful, restored ─────
echo "--- update step failure: truthful error, install as before ---"
new_case updatefail
f0=$FAIL
A="$(head_of)"
publish_commit D >/dev/null
BEFORE="$(snapshot)"
FAKE_GIT_FAIL=pull,reset run_installer
check "exits 0 and launches the old commit" '[ "$RC" -eq 0 ] && has "STUB launch at $A"'
check "says the update failed, in red, with the reason" \
    'grep -qF $'"'"'\033[0;31m✗ Update failed: fatal: simulated reset failure'"'"' "$CASE/raw.log"'
check "says nothing was changed" 'has "Nothing was changed — keeping your current install (v0.6.20, ${A:0:7})"'
check "banner does not claim an install" 'has "Update failed (see above)" && lacks "installed!" && lacks "Upgrade complete" && lacks "Framework updated"'
check "install exactly as before (tracked edits back from the stash)" '[ "$(snapshot)" = "$BEFORE" ]'
show_log_on_fail "$f0"

# ── 5. Pull "succeeds" but HEAD is not origin/main → never claims success ───
echo "--- pull lands elsewhere (not on main): reported, not claimed ---"
new_case offmain
f0=$FAIL
A="$(head_of)"
git -C "$UP" push --quiet "$BARE" main:dev
git -C "$SRC" fetch --quiet origin
git -C "$SRC" checkout --quiet -b dev --track origin/dev
publish_commit E >/dev/null
BEFORE="$(snapshot)"
run_installer
check "says the update failed, naming both commits" 'has "Update failed: HEAD is ${A:0:7} but origin/main is"'
check "never claims success" 'lacks "Upgrade complete" && lacks "installed!" && lacks "Framework updated"'
check "install exactly as before" '[ "$(snapshot)" = "$BEFORE" ]'
show_log_on_fail "$f0"

# ── 6. Formerly pinned (detached HEAD), now unpinned → reset path updates ────
echo "--- detached (formerly pinned) install: pull fails, reset lands on main ---"
new_case detached
f0=$FAIL
git -C "$SRC" checkout --quiet brainstem-v0.6.19
F="$(publish_commit F)"
run_installer
check "HEAD is now origin/main" '[ "$(head_of)" = "$F" ]'
check "reports the upgrade truthfully" 'has "Upgrade complete: v0.6.20 (${F:0:7})" && lacks "Update failed"'
check "custom agent and .env survived" '[ -f "$SRC/rapp_brainstem/agents/my_custom_agent.py" ] && grep -q USER-ENV "$SRC/rapp_brainstem/.env"'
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
check "reports the repair truthfully" 'has "Upgrade complete: v0.6.20 (${A:0:7})" && lacks "Update failed"'
check "user files survived" 'grep -q USER-SOUL-EDIT "$SRC/rapp_brainstem/soul.md" && grep -q USER-ENV "$SRC/rapp_brainstem/.env" && [ -f "$SRC/rapp_brainstem/agents/my_custom_agent.py" ]'
show_log_on_fail "$f0"

# ── 9. Launch never changes code ─────────────────────────────────────────────
echo "--- launch has no update of its own ---"
check "install.sh launch_brainstem runs no git pull/fetch/reset/checkout" \
    '! (source "$LIB"; declare -f launch_brainstem) | grep -Eq "git[^|;]*(pull|fetch|reset|checkout)"'
check "install.ps1 Launch-Brainstem runs no git pull/fetch/reset/checkout" \
    '! awk "/^function Launch-Brainstem/{f=1} /^function Main/{f=0} f" "$REPO_ROOT/install.ps1" | grep -Eq "git[^|;]*(pull|fetch|reset|checkout)"'
check "installers no longer decide by comparing version numbers" \
    '! grep -Eq "version_gt|Compare-SemVer|REMOTE_VERSION_URL" "$INSTALLER" "$REPO_ROOT/install.ps1"'

echo ""
echo "=== update decision: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ]
