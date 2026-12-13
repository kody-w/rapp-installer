#!/bin/bash
set -e

# RAPP Brainstem Installer
# Usage: curl -fsSL https://kody-w.github.io/rapp-installer/install.sh | bash
# Pin a version: curl ... install.sh | bash -s -- --version v0.6.0

BRAINSTEM_HOME="$HOME/.brainstem"
BRAINSTEM_BIN="$HOME/.local/bin"
VENV_DIR="$BRAINSTEM_HOME/venv"
REPO_URL="https://github.com/kody-w/rapp-installer.git"
PIN_VERSION=""
# Set by fetch_origin_main: the origin/main commit an unpinned install should run,
# or git's reason when it could not be fetched. UPDATE_FAILED: an update was due
# but did not land — the closing banner must not claim success.
UPDATE_TARGET=""
UPDATE_ERROR=""
UPDATE_FAILED=false
# UPDATE_SKIPPED: the install has commits of its own (or no history in common with
# main), so it was deliberately left as it is.
UPDATE_SKIPPED=false

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

read_input() {
    local prompt="$1" default="$2" result
    if [ -t 0 ]; then
        read -p "$prompt" result
    else
        read -p "$prompt" result < /dev/tty
    fi
    echo "${result:-$default}"
}

print_banner() {
    echo ""
    echo -e "${CYAN}"
    echo "  🧠 RAPP Brainstem"
    echo -e "${NC}"
    echo "  Local-first AI agent server"
    echo "  Powered by GitHub Copilot — no API keys needed"
    echo ""
}

detect_os() {
    if [[ "$OSTYPE" == "darwin"* ]]; then echo "macos"
    elif [[ "$OSTYPE" == "linux-gnu"* ]]; then echo "linux"
    else echo "unknown"
    fi
}

# Ensure Homebrew is on PATH — curl|bash sessions don't source shell profiles
ensure_brew_on_path() {
    if command -v brew &> /dev/null; then return 0; fi
    if [[ -x "/opt/homebrew/bin/brew" ]]; then
        eval "$(/opt/homebrew/bin/brew shellenv)"
    elif [[ -x "/usr/local/bin/brew" ]]; then
        eval "$(/usr/local/bin/brew shellenv)"
    fi
}

find_python() {
    for cmd in python3.11 python3.12 python3.13 python3; do
        if command -v "$cmd" &> /dev/null; then
            version=$("$cmd" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")' 2>/dev/null) || continue
            major=$(echo "$version" | cut -d. -f1)
            minor=$(echo "$version" | cut -d. -f2)
            if [[ -n "$major" && -n "$minor" ]] && [ "$major" -ge 3 ] 2>/dev/null && [ "$minor" -ge 11 ] 2>/dev/null; then
                echo "$cmd"
                return 0
            fi
        fi
    done
    if [[ "$(detect_os)" == "macos" ]]; then
        for p in /opt/homebrew/bin/python3.11 /usr/local/bin/python3.11 /opt/homebrew/bin/python3.12 /usr/local/bin/python3.12; do
            if [[ -x "$p" ]]; then echo "$p"; return 0; fi
        done
    fi
    return 1
}

install_python() {
    local os_type=$(detect_os)
    echo -e "  ${YELLOW}Installing Python 3.11...${NC}"
    if [[ "$os_type" == "macos" ]]; then
        if ! command -v brew &> /dev/null; then
            echo -e "  ${YELLOW}Installing Homebrew first...${NC}"
            /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
            if [[ -f "/opt/homebrew/bin/brew" ]]; then eval "$(/opt/homebrew/bin/brew shellenv)"; fi
        fi
        brew install python@3.11
        export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
    elif [[ "$os_type" == "linux" ]]; then
        if command -v apt-get &> /dev/null; then
            sudo apt-get update && sudo apt-get install -y python3.11 python3.11-venv python3-pip
        elif command -v dnf &> /dev/null; then
            sudo dnf install -y python3.11 python3-pip
        else
            echo -e "  ${RED}✗${NC} Cannot auto-install Python 3.11 on this system"
            echo "    Install manually from https://python.org"
            exit 1
        fi
    fi
}

# The line of git's output that says why it failed (its first fatal:/error: line,
# else its last non-empty line). When that line ends in a colon ("error: The
# following untracked working tree files would be overwritten by merge:"), the
# names git lists after it are added, three at most, so a reason never ends on
# a dangling colon. Empty input → empty output.
git_error_reason() {
    printf '%s\n' "$1" | awk '
        !found && /^(fatal|error):/ { r = $0; found = 1; open = (r ~ /:[ \t]*$/); next }
        found && open {
            if ($0 ~ /^[ \t]*$/) next
            if ($0 ~ /^(Please |Aborting|hint:|error:|fatal:|warning:)/) { open = 0; next }
            s = $0; gsub(/^[ \t]+|[ \t]+$/, "", s); n++
            if (n <= 3) names = names (n > 1 ? ", " : "") s
            next
        }
        !found && $0 !~ /^[ \t]*$/ { last = $0 }
        END {
            if (found) {
                if (n > 0) { sub(/[ \t]+$/, "", r); r = r " " names; if (n > 3) r = r " (and " (n - 3) " more)" }
                printf "%s", r
            } else printf "%s", last
        }'
}

# The port the server will bind, resolved the way brainstem.py does it: PORT from
# the environment when it is set (python-dotenv never overrides the environment),
# else the last PORT= line in rapp_brainstem/.env, else 7071. Anything that is
# not a number gives 7071, as brainstem.py does. Every localhost URL the
# installer shows uses this, so a hint never names a port the server is not on.
brainstem_port() {
    local raw="" env_file="$BRAINSTEM_HOME/src/rapp_brainstem/.env"
    if [ -n "${PORT+set}" ]; then
        raw="$PORT"
    elif [ -f "$env_file" ]; then
        raw=$(awk -v q="'" '
            { sub(/\r$/, ""); sub(/^[ \t]*export[ \t]+/, "") }
            /^[ \t]*PORT[ \t]*=/ {
                v = $0; sub(/^[^=]*=[ \t]*/, "", v)
                if (substr(v, 1, 1) == "\"" || substr(v, 1, 1) == q) {
                    c = substr(v, 1, 1); v = substr(v, 2); i = index(v, c); if (i) v = substr(v, 1, i - 1)
                } else sub(/[ \t]+#.*$/, "", v)
                val = v; found = 1
            }
            END { if (found) printf "%s", val }' "$env_file" 2>/dev/null) || raw=""
    fi
    raw=$(printf '%s' "$raw" | tr -d '[:space:]')
    if [[ "$raw" =~ ^[0-9]{1,5}$ ]]; then
        printf '%d' "$((10#$raw))"
    else
        printf '7071'
    fi
}

# Short form of a commit id for messages ("unknown" when there is none).
short_sha() {
    if [ -n "$1" ]; then printf '%s' "$1" | cut -c1-7; else printf 'unknown'; fi
}

# Fetch origin's main into refs/remotes/origin/main — the one commit an unpinned
# install should run. Never touches HEAD, the working tree or the user's files.
# On success sets UPDATE_TARGET to that commit and returns 0; on failure sets
# UPDATE_ERROR to git's own reason and returns 1.
fetch_origin_main() {
    local src="$BRAINSTEM_HOME/src" out=""
    UPDATE_TARGET=""
    UPDATE_ERROR=""
    if ! out=$(GIT_TERMINAL_PROMPT=0 git -C "$src" fetch --quiet --no-tags origin "+refs/heads/main:refs/remotes/origin/main" 2>&1); then
        UPDATE_ERROR=$(git_error_reason "$out")
        [ -n "$UPDATE_ERROR" ] || UPDATE_ERROR="git fetch failed"
        return 1
    fi
    UPDATE_TARGET=$(git -C "$src" rev-parse --verify --quiet refs/remotes/origin/main 2>/dev/null) || UPDATE_TARGET=""
    if [ -z "$UPDATE_TARGET" ]; then
        UPDATE_ERROR="origin/main could not be resolved after the fetch"
        return 1
    fi
    return 0
}

# A VERSION file's number, trimmed ("?" when the file is missing or empty).
read_version() {
    local v=""
    if [ -f "$1" ]; then v=$(tr -d '[:space:]' < "$1" 2>/dev/null) || v=""; fi
    [ -n "$v" ] || v="?"
    printf '%s' "$v"
}

# How the install's HEAD ($1) stands against the fetched origin/main ($2):
#   same      — the same commit
#   behind    — HEAD is a strict ancestor of origin/main: a pure fast-forward
#   own       — HEAD has commits that are not on main (ahead, or diverged)
#   unrelated — no history in common (or no HEAD at all)
update_relation() {
    local src="$BRAINSTEM_HOME/src" head="$1" target="$2"
    if [ -z "$head" ] || [ -z "$target" ]; then
        echo unrelated
    elif [ "$head" = "$target" ]; then
        echo same
    elif git -C "$src" merge-base --is-ancestor "$head" "$target" >/dev/null 2>&1; then
        echo behind
    elif git -C "$src" merge-base "$head" "$target" >/dev/null 2>&1; then
        echo own
    else
        echo unrelated
    fi
}

# The one line for an install that is not updated because it is not behind main.
say_not_updated() {
    local rel="$1" ver="$2" sha="$3"
    if [ "$rel" = "own" ]; then
        echo -e "  ${CYAN}ℹ${NC} Your install has its own commits that aren't on main, so it wasn't updated (v${ver}, $(short_sha "$sha")). Starting it as it is."
    else
        echo -e "  ${CYAN}ℹ${NC} Your install shares no history with main, so it wasn't updated (v${ver}, $(short_sha "$sha")). Starting it as it is."
    fi
}

# Decide whether an unpinned git install needs updating — by COMMIT, never by
# version number (a number can be reused, and main can move without a bump).
# Only an install strictly behind origin/main is updated; one with its own
# commits is left exactly as it is.
# Returns 0 to run the update step, 1 to launch the current install as it is.
check_for_upgrade() {
    local version_file="$BRAINSTEM_HOME/src/rapp_brainstem/VERSION"
    local local_version local_sha remote_version rel
    local_version=$(read_version "$version_file")
    local_sha=$(git -C "$BRAINSTEM_HOME/src" rev-parse --verify --quiet HEAD 2>/dev/null) || local_sha=""

    if ! fetch_origin_main; then
        echo ""
        echo -e "  ${RED}✗ Could not check for updates: ${UPDATE_ERROR}${NC}"
        echo -e "  ${RED}  Nothing was changed — starting your current install (v${local_version}, $(short_sha "$local_sha")).${NC}"
        echo ""
        return 1
    fi

    remote_version=$(git -C "$BRAINSTEM_HOME/src" show "${UPDATE_TARGET}:rapp_brainstem/VERSION" 2>/dev/null | tr -d '[:space:]') || remote_version=""

    echo -e "  Local:  ${CYAN}v${local_version} ($(short_sha "$local_sha"))${NC}"
    echo -e "  Remote: ${CYAN}v${remote_version:-?} ($(short_sha "$UPDATE_TARGET"), origin/main)${NC}"

    rel=$(update_relation "$local_sha" "$UPDATE_TARGET")
    case "$rel" in
        same)
            if [ -f "$version_file" ]; then
                echo ""
                echo -e "  ${GREEN}✓ Already up to date (v${local_version}, $(short_sha "$local_sha"))${NC}"
                echo ""
                return 1  # no update needed
            fi
            # Same commit but VERSION is gone — the update step restores it.
            echo -e "  ${YELLOW}⚠${NC} rapp_brainstem/VERSION is missing — restoring it from $(short_sha "$local_sha")"
            return 0
            ;;
        behind)
            echo -e "  ${YELLOW}⬆${NC} Update available: v${local_version} ($(short_sha "$local_sha")) → v${remote_version:-?} ($(short_sha "$UPDATE_TARGET"))"
            return 0
            ;;
        *)
            echo ""
            say_not_updated "$rel" "$local_version" "$local_sha"
            echo ""
            return 1
            ;;
    esac
}

check_prereqs() {
    echo "Checking prerequisites..."

    # On macOS, ensure Homebrew is on PATH (curl|bash doesn't source shell profiles)
    if [[ "$(detect_os)" == "macos" ]]; then
        ensure_brew_on_path
    fi

    # Python 3.11+
    PYTHON_CMD=$(find_python) || true
    if [[ -n "$PYTHON_CMD" ]]; then
        version=$("$PYTHON_CMD" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')
        echo -e "  ${GREEN}✓${NC} Python $version ($PYTHON_CMD)"
    else
        echo -e "  ${YELLOW}⚠${NC} Python 3.11+ not found"
        install_python
        PYTHON_CMD=$(find_python) || true
        if [[ -z "$PYTHON_CMD" ]]; then
            echo -e "  ${RED}✗${NC} Failed to install Python 3.11"
            exit 1
        fi
        version=$("$PYTHON_CMD" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')
        echo -e "  ${GREEN}✓${NC} Python $version installed"
    fi
    export PYTHON_CMD

    # Git
    if command -v git &> /dev/null; then
        echo -e "  ${GREEN}✓${NC} Git $(git --version | cut -d' ' -f3)"
    else
        echo -e "  ${YELLOW}⚠${NC} Git not found, installing..."
        if [[ "$(detect_os)" == "macos" ]]; then
            xcode-select --install 2>/dev/null || brew install git
        elif command -v apt-get &> /dev/null; then
            sudo apt-get update && sudo apt-get install -y git
        else
            echo -e "  ${RED}✗${NC} Git required — install from https://git-scm.com"
            exit 1
        fi
    fi

    # GitHub CLI (required for Copilot token auth)
    if command -v gh &> /dev/null; then
        echo -e "  ${GREEN}✓${NC} GitHub CLI $(gh --version | head -1 | awk '{print $3}')"
    else
        echo -e "  ${YELLOW}⚠${NC} GitHub CLI not found, installing..."
        local os_type=$(detect_os)
        if [[ "$os_type" == "macos" ]]; then
            if command -v brew &> /dev/null; then
                brew install gh
            else
                echo -e "  ${YELLOW}⚠${NC} Installing Homebrew first..."
                /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
                ensure_brew_on_path
                brew install gh
            fi
        elif [[ "$os_type" == "linux" ]]; then
            if command -v apt-get &> /dev/null; then
                (type -p wget >/dev/null || sudo apt-get install -y wget) \
                    && sudo mkdir -p -m 755 /etc/apt/keyrings \
                    && out=$(mktemp) && wget -nv -O"$out" https://cli.github.com/packages/githubcli-archive-keyring.gpg \
                    && cat "$out" | sudo tee /etc/apt/keyrings/githubcli-archive-keyring.gpg > /dev/null \
                    && sudo chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
                    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" | sudo tee /etc/apt/sources.list.d/github-cli.list > /dev/null \
                    && sudo apt-get update && sudo apt-get install -y gh
            elif command -v dnf &> /dev/null; then
                sudo dnf install -y 'dnf-command(config-manager)' \
                    && sudo dnf config-manager --add-repo https://cli.github.com/packages/rpm/gh-cli.repo \
                    && sudo dnf install -y gh
            else
                echo -e "  ${YELLOW}⚠${NC} Cannot auto-install GitHub CLI — install from https://cli.github.com"
            fi
        fi
        if command -v gh &> /dev/null; then
            echo -e "  ${GREEN}✓${NC} GitHub CLI installed"
        else
            echo -e "  ${YELLOW}!${NC} GitHub CLI not installed — install later from https://cli.github.com"
        fi
    fi
}

# On upgrade, decide what to do with the user's existing soul.md (issue #40).
# Args: <old_soul> <new_default_soul>. The new checkout's default is already at
# <new_default_soul>; <old_soul> is the pre-upgrade file we backed up.
#   return 0 → refreshed: keep the new default in place, save the old one to
#              soul.md.bak-<date>, and print one line saying so.
#   return 1 → preserve : caller restores <old_soul> byte-for-byte (today's behavior).
# It only returns 0 when the old soul is an UNMODIFIED historical default — its
# normalized hash (rapp_brainstem/tests/soul_hash.py) is listed in the manifest —
# AND the new default differs. Any customization, or any uncertainty (no python, no
# manifest, unreadable/undecodable file), fails safe to preserve. It never clobbers.
maybe_refresh_soul() {
    local old="$1" newdef="$2"
    local src_dir="$BRAINSTEM_HOME/src/rapp_brainstem"
    local hasher="$src_dir/tests/soul_hash.py"
    local manifest="$src_dir/tests/soul_defaults.sha256"

    [ -n "${PYTHON_CMD:-}" ] && [ -f "$hasher" ] && [ -f "$manifest" ] || return 1

    local oldhash newhash
    oldhash=$("$PYTHON_CMD" "$hasher" "$old" 2>/dev/null) || return 1
    [ -n "$oldhash" ] || return 1
    # Not an unmodified default (customized or unrecognizable) → preserve.
    awk -v h="$oldhash" '/^[[:space:]]*#/{next} $1==h{f=1; exit} END{exit !f}' "$manifest" || return 1
    # A known default — only refresh if the new default actually differs.
    newhash=$("$PYTHON_CMD" "$hasher" "$newdef" 2>/dev/null) || return 1
    [ -n "$newhash" ] && [ "$oldhash" != "$newhash" ] || return 1

    local bak="$src_dir/soul.md.bak-$(date +%Y%m%d)"
    # Don't clobber an earlier same-day backup (a second refresh on the same date).
    if [ -e "$bak" ]; then
        local n=1
        while [ -e "${bak}-${n}" ]; do n=$((n+1)); done
        bak="${bak}-${n}"
    fi
    cp "$old" "$bak" 2>/dev/null || return 1
    echo -e "  ${GREEN}✓${NC} Refreshed default soul (yours was an unmodified default); backup at ${bak}"
    return 0
}

# Update the checkout (the current directory) from OLD_HEAD to TARGET_SHA by a
# pure fast-forward. Never `git pull` (it obeys pull.rebase), never a reset to
# the target, so no commit of the user's is ever dropped. Tracked edits are
# stashed only if there are any and given back afterwards.
# On any failure the tree is put back exactly (HEAD, branch, tracked status,
# stash) and checked before "Nothing was changed" is printed; if it cannot be
# put back, that is said instead. The check decides, not the restore commands:
# an update that failed before changing anything (say on a stale .git/index.lock,
# where the restore commands fail too) is reported as "Nothing was changed".
# Uses the caller's OLD_HEAD, TARGET_SHA, LOCAL_VER, VERSION_REPAIRED; sets
# NEW_HEAD and UPDATE_FAILED.
fast_forward_to_target() {
    local old_symref="" old_main="" main_touched=false before_status="" err=""
    local stashed=false stash_before="" stash_after="" failed=false start_main=""

    old_symref=$(git symbolic-ref -q HEAD 2>/dev/null) || old_symref=""
    start_main=$(git rev-parse --verify --quiet refs/heads/main 2>/dev/null) || start_main=""
    stash_before=$(git rev-parse --verify --quiet refs/stash 2>/dev/null) || stash_before=""
    if ! before_status=$(git status --porcelain --untracked-files=no 2>/dev/null); then
        err="git status failed"
        UPDATE_FAILED=true
        NEW_HEAD="$OLD_HEAD"
        echo -e "  ${RED}✗ Update failed: ${err}${NC}"
        echo -e "  ${RED}  Nothing was changed — keeping your current install (v${LOCAL_VER}, $(short_sha "$OLD_HEAD")).${NC}"
        return 1
    fi

    # 1. Set tracked edits aside, only if there are any.
    if [ -n "$before_status" ]; then
        if ! err=$(git stash --quiet 2>&1); then
            failed=true
            err=$(git_error_reason "$err"); [ -n "$err" ] || err="git stash failed"
        fi
        stash_after=$(git rev-parse --verify --quiet refs/stash 2>/dev/null) || stash_after=""
        if [ -n "$stash_after" ] && [ "$stash_after" != "$stash_before" ]; then
            stashed=true
        elif [ "$failed" != true ]; then
            failed=true
            err="git stash did not save your edits"
        fi
    fi

    # 1b. A file of the user's own (untracked or ignored) at a path the target
    #     adds — say an agent of theirs with the name of one this release now
    #     ships — would make git refuse the update on every run. Set each one
    #     aside, outside src; it is put back afterwards, whatever happens.
    #     On a case-insensitive filesystem (core.ignorecase: macOS, Windows) a
    #     path the target adds can be a file git tracks under another case — a
    #     case-only rename. That is git's to handle, never set aside as the
    #     user's, so any path tracked at OLD_HEAD (ignoring case there) is skipped.
    local added="" aside="" p="" merge_ran=false ignorecase=false tracked_lc=""
    local moved=()
    if [ "$failed" != true ]; then
        if ! added=$(git -c core.quotepath=off diff --name-only --no-renames --diff-filter=A "$OLD_HEAD" "$TARGET_SHA" 2>/dev/null); then
            failed=true
            err="git diff failed"
        fi
    fi
    if [ "$failed" != true ] && [ -n "$added" ] && [ "$(git config --bool core.ignorecase 2>/dev/null)" = true ]; then
        ignorecase=true
        if tracked_lc=$(git -c core.quotepath=off ls-tree -r --name-only "$OLD_HEAD" 2>/dev/null); then
            tracked_lc=$(printf '%s\n' "$tracked_lc" | tr '[:upper:]' '[:lower:]')
        else
            failed=true
            err="git ls-tree failed"
        fi
    fi
    if [ "$failed" != true ] && [ -n "$added" ]; then
        while IFS= read -r p; do
            [ -n "$p" ] || continue
            [ -e "$p" ] || [ -L "$p" ] || continue
            if [ "$ignorecase" = true ] && grep -Fxq -- "$(printf '%s' "$p" | tr '[:upper:]' '[:lower:]')" <<< "$tracked_lc"; then
                continue
            fi
            if [ -z "$aside" ] && ! aside=$(mktemp -d "${TMPDIR:-/tmp}/brainstem-aside-XXXXXX" 2>/dev/null); then
                aside=""
                failed=true
                err="could not create a folder to set your own $p aside"
                break
            fi
            if mkdir -p "$aside/$(dirname "$p")" && mv "$p" "$aside/$p"; then
                moved+=("$p")
            else
                failed=true
                err="could not set your own $p aside"
                break
            fi
        done <<< "$added"
    fi

    # 2. Fast-forward. On a branch: merge --ff-only. On a detached HEAD (a
    #    formerly pinned install): land on main — unless a local main has commits
    #    of its own, which stays untouched while HEAD moves to the target.
    if [ "$failed" != true ]; then
        merge_ran=true
        if [ -n "$old_symref" ]; then
            if ! err=$(git merge --ff-only --quiet "$TARGET_SHA" 2>&1); then
                failed=true
                err=$(git_error_reason "$err"); [ -n "$err" ] || err="git merge --ff-only failed"
            fi
        else
            old_main=$(git rev-parse --verify --quiet refs/heads/main 2>/dev/null) || old_main=""
            if [ -z "$old_main" ] || git merge-base --is-ancestor "$old_main" "$TARGET_SHA" >/dev/null 2>&1; then
                main_touched=true
                if ! err=$(git checkout -q -B main "$TARGET_SHA" 2>&1); then
                    failed=true
                    err=$(git_error_reason "$err"); [ -n "$err" ] || err="git checkout failed"
                fi
            elif ! err=$(git checkout -q --detach "$TARGET_SHA" 2>&1); then
                failed=true
                err=$(git_error_reason "$err"); [ -n "$err" ] || err="git checkout failed"
            fi
        fi
    fi

    NEW_HEAD=$(git rev-parse --verify --quiet HEAD 2>/dev/null) || NEW_HEAD=""
    if [ "$failed" != true ] && [ "$NEW_HEAD" != "$TARGET_SHA" ]; then
        failed=true
        err="HEAD is $(short_sha "$NEW_HEAD") but origin/main is $(short_sha "$TARGET_SHA")"
    fi

    if [ "$failed" != true ]; then
        echo -e "  ${GREEN}✓${NC} Framework updated"
        # 3. Give the tracked edits back.
        if [ "$stashed" = true ] && ! git stash pop --quiet >/dev/null 2>&1; then
            # The stash entry is kept when a pop fails. Put the tree back to the
            # updated commit so it runs, and say where the edits are.
            local stash_now=""
            stash_now=$(git rev-parse --verify --quiet refs/stash 2>/dev/null) || stash_now=""
            if [ "$stash_now" = "$stash_after" ] && git reset --quiet --hard HEAD >/dev/null 2>&1; then
                echo -e "  ${YELLOW}⚠${NC} Your edits to tracked files clash with this update, so none of them was re-applied: this release's copies are used."
                echo -e "    All of them are saved in git stash (cd ~/.brainstem/src && git stash list); your soul, .env and custom agents are restored below."
            else
                echo -e "  ${YELLOW}⚠${NC} Re-applying your edits to tracked files failed part-way."
                echo -e "    Check ~/.brainstem/src with git status and git stash list."
            fi
        fi
        # 4. Put the user's own files back over the copies this release ships —
        #    their bytes win, as they did before the update; git keeps the release's.
        if [ "${#moved[@]}" -gt 0 ]; then
            local kept=() lost=()
            for p in "${moved[@]}"; do
                if mkdir -p "$(dirname "$p")" && rm -rf "$p" && mv "$aside/$p" "$p"; then kept+=("$p"); else lost+=("$p"); fi
            done
            if [ "${#kept[@]}" -gt 0 ]; then
                echo -e "  ${GREEN}✓${NC} Kept your own ${kept[*]} in place of the copy this release ships; the release's copy is in git (cd ~/.brainstem/src && git checkout -- ${kept[*]})"
            fi
            if [ "${#lost[@]}" -gt 0 ]; then
                echo -e "  ${YELLOW}⚠${NC} Could not put back your own ${lost[*]}; it is in ${aside}"
            else
                rm -rf "$aside"
            fi
        fi
        return 0
    fi

    # 5. Failure: put everything back exactly as it was.
    #    A restore command that fails is not the verdict: the check below compares
    #    HEAD, branch, main, tracked status and stash with how they were before,
    #    and decides. Only what that check cannot see (the user's own files set
    #    aside, files this update wrote at new paths) counts on its own.
    UPDATE_FAILED=true
    echo -e "  ${RED}✗ Update failed: ${err}${NC}"
    local unseen_ok=true reset_ok=true now_head="" now_symref="" now_status="" now_stash="" now_main=""
    if [ -z "$old_symref" ]; then
        git update-ref --no-deref HEAD "$OLD_HEAD" >/dev/null 2>&1 || true
        if [ "$main_touched" = true ]; then
            if [ -n "$old_main" ]; then
                git update-ref refs/heads/main "$old_main" >/dev/null 2>&1 || true
            elif git rev-parse --verify --quiet refs/heads/main >/dev/null 2>&1; then
                git update-ref -d refs/heads/main >/dev/null 2>&1 || true
            fi
        fi
    fi
    # A hard reset is safe only while the tracked edits are in the stash (or there
    # were none). If the stash itself saved nothing, git never touched the tree.
    if [ "$stashed" = true ] || [ -z "$before_status" ]; then
        git reset --quiet --hard "$OLD_HEAD" >/dev/null 2>&1 || reset_ok=false
    fi
    # The edits go back only onto a tree that was reset.
    if [ "$reset_ok" = true ] && [ "$stashed" = true ]; then
        git stash pop --index --quiet >/dev/null 2>&1 || true
    fi
    # Files the failed update wrote at paths it adds are not in OLD_HEAD, so the
    # reset leaves them; nothing was there before (a file of the user's there was
    # set aside), so remove them. Then put the user's own files back.
    if [ "$merge_ran" = true ] && [ -n "$added" ]; then
        while IFS= read -r p; do
            [ -n "$p" ] || continue
            [ -e "$p" ] || [ -L "$p" ] || continue
            git ls-files --error-unmatch -- "$p" >/dev/null 2>&1 && continue
            if [ "$ignorecase" = true ] && grep -Fxq -- "$(printf '%s' "$p" | tr '[:upper:]' '[:lower:]')" <<< "$tracked_lc"; then
                continue
            fi
            rm -rf "$p" 2>/dev/null || unseen_ok=false
        done <<< "$added"
    fi
    local back_failed=false
    for p in "${moved[@]}"; do
        if ! { mkdir -p "$(dirname "$p")" && mv "$aside/$p" "$p"; }; then
            back_failed=true
            unseen_ok=false
        fi
        [ -e "$p" ] || [ -L "$p" ] || unseen_ok=false
    done
    if [ -n "$aside" ] && [ "$back_failed" != true ]; then rm -rf "$aside"; fi

    # Check it, rather than assume it. This decides the verdict for git's state.
    local restored=true
    now_head=$(git rev-parse --verify --quiet HEAD 2>/dev/null) || now_head=""
    now_symref=$(git symbolic-ref -q HEAD 2>/dev/null) || now_symref=""
    now_status=$(git status --porcelain --untracked-files=no 2>/dev/null) || now_status="(git status failed)"
    now_stash=$(git rev-parse --verify --quiet refs/stash 2>/dev/null) || now_stash=""
    now_main=$(git rev-parse --verify --quiet refs/heads/main 2>/dev/null) || now_main=""
    [ "$now_head" = "$OLD_HEAD" ] || restored=false
    [ "$now_symref" = "$old_symref" ] || restored=false
    [ "$now_main" = "$start_main" ] || restored=false
    [ "$now_status" = "$before_status" ] || restored=false
    [ "$now_stash" = "$stash_before" ] || restored=false
    [ "$unseen_ok" = true ] || restored=false
    NEW_HEAD="$now_head"

    if [ "$restored" = true ]; then
        if [ "$VERSION_REPAIRED" = true ]; then
            echo -e "  ${RED}  Nothing else was changed — keeping your current install (v${LOCAL_VER}, $(short_sha "$OLD_HEAD")).${NC}"
        else
            echo -e "  ${RED}  Nothing was changed — keeping your current install (v${LOCAL_VER}, $(short_sha "$OLD_HEAD")).${NC}"
        fi
    else
        local where="${now_symref#refs/heads/}"
        [ -n "$where" ] || where="detached"
        echo -e "  ${RED}  It could not be put back exactly as it was: ~/.brainstem/src is at $(short_sha "$now_head") (${where}), and its files may be a mix of the two versions.${NC}"
        if [ "$stashed" = true ] && [ "$now_stash" = "$stash_after" ]; then
            echo -e "  ${RED}  Your edits to tracked files are saved in git stash (cd ~/.brainstem/src && git stash list).${NC}"
        fi
        if [ "$back_failed" = true ]; then
            echo -e "  ${RED}  Your own files that were set aside are in ${aside}.${NC}"
        fi
        echo -e "  ${RED}  See it with: cd ~/.brainstem/src && git status${NC}"
    fi
    say_git_lock
    return 1
}

# When git's index lock is there, say why the update failed in plain words:
# another git program is running, or one stopped and left its lock behind.
# The lock is never removed here; whether a git program is running is the
# user's to check.
say_git_lock() {
    local lock=""
    lock=$(git rev-parse --git-path index.lock 2>/dev/null) || lock=""
    [ -n "$lock" ] || lock=".git/index.lock"
    case "$lock" in /*) ;; *) lock="$(pwd)/$lock" ;; esac
    [ -e "$lock" ] || return 0
    echo -e "  ${YELLOW}⚠${NC} Why: git's lock file is there: ${lock}"
    echo -e "    It is left behind when a git program stops part-way. If no git program is running, it can be removed (rm \"${lock}\") and the installer run again."
    return 0
}

install_brainstem() {
    echo ""
    echo "Installing RAPP Brainstem..."
    mkdir -p "$BRAINSTEM_HOME"

    local AGENTS_DIR="$BRAINSTEM_HOME/src/rapp_brainstem/agents"
    local SOUL_FILE="$BRAINSTEM_HOME/src/rapp_brainstem/soul.md"
    local ENV_FILE="$BRAINSTEM_HOME/src/rapp_brainstem/.env"
    local DATA_DIR="$BRAINSTEM_HOME/src/rapp_brainstem/.brainstem_data"
    local LOCAL_VERSION_FILE="$BRAINSTEM_HOME/src/rapp_brainstem/VERSION"

    if [ -d "$BRAINSTEM_HOME/src/.git" ]; then
        # ── SMART UPDATE: preserve local files, upgrade framework ──
        local LOCAL_VER="0.0.0"
        [ -f "$LOCAL_VERSION_FILE" ] && LOCAL_VER=$(cat "$LOCAL_VERSION_FILE" 2>/dev/null || echo "0.0.0")

        local TARGET_VER
        local NEEDS_UPDATE=false
        # Unpinned installs are decided by COMMIT: HEAD against origin/main.
        local OLD_HEAD="" TARGET_SHA=""
        if [ -n "$PIN_VERSION" ]; then
            # Strip leading 'v' for comparison (v0.6.0 → 0.6.0)
            TARGET_VER="${PIN_VERSION#v}"

            echo "  Local:  v${LOCAL_VER}"
            echo "  Target: v${TARGET_VER} (pinned)"

            if [ "$LOCAL_VER" = "$TARGET_VER" ]; then
                echo -e "  ${GREEN}✓${NC} Already on v${LOCAL_VER}"
            else
                NEEDS_UPDATE=true
                echo "  Switching v${LOCAL_VER} → v${TARGET_VER}..."
            fi
        else
            LOCAL_VER=$(read_version "$LOCAL_VERSION_FILE")
            OLD_HEAD=$(git -C "$BRAINSTEM_HOME/src" rev-parse --verify --quiet HEAD 2>/dev/null) || OLD_HEAD=""
            # check_for_upgrade normally fetched already; fetch here if it did not.
            if [ -z "$UPDATE_TARGET" ] && ! fetch_origin_main; then
                echo -e "  ${RED}✗ Could not check for updates: ${UPDATE_ERROR}${NC}"
                echo -e "  ${RED}  Nothing was changed — keeping your current install (v${LOCAL_VER}, $(short_sha "$OLD_HEAD")).${NC}"
                UPDATE_FAILED=true
            else
                TARGET_SHA="$UPDATE_TARGET"
                TARGET_VER=$(git -C "$BRAINSTEM_HOME/src" show "${TARGET_SHA}:rapp_brainstem/VERSION" 2>/dev/null | tr -d '[:space:]') || TARGET_VER=""
                echo "  Local:  v${LOCAL_VER} ($(short_sha "$OLD_HEAD"))"
                echo "  Target: v${TARGET_VER:-?} ($(short_sha "$TARGET_SHA"), origin/main)"
                # Only an install strictly behind origin/main is updated (or, on the
                # same commit, repaired when its VERSION file is missing).
                local REL
                REL=$(update_relation "$OLD_HEAD" "$TARGET_SHA")
                if [ "$REL" = same ] && [ -f "$LOCAL_VERSION_FILE" ]; then
                    echo -e "  ${GREEN}✓${NC} Already up to date (v${LOCAL_VER}, $(short_sha "$OLD_HEAD"))"
                elif [ "$REL" = same ] || [ "$REL" = behind ]; then
                    NEEDS_UPDATE=true
                    echo "  Updating v${LOCAL_VER} ($(short_sha "$OLD_HEAD")) → v${TARGET_VER:-?} ($(short_sha "$TARGET_SHA"))..."
                else
                    say_not_updated "$REL" "$LOCAL_VER" "$OLD_HEAD"
                    UPDATE_SKIPPED=true
                fi
            fi
        fi

        if [ "$NEEDS_UPDATE" = true ]; then
            # 1. Backup user's local files (soul, custom agents, .env)
            local BACKUP="/tmp/brainstem-upgrade-$$"
            mkdir -p "$BACKUP"
            [ -f "$SOUL_FILE" ] && cp "$SOUL_FILE" "$BACKUP/soul.md"
            [ -f "$ENV_FILE" ] && cp "$ENV_FILE" "$BACKUP/.env"
            if [ -d "$AGENTS_DIR" ]; then
                mkdir -p "$BACKUP/agents"
                # Backup ALL agents — user-created ones will be restored
                cp "$AGENTS_DIR"/*.py "$BACKUP/agents/" 2>/dev/null || true
            fi
            echo -e "  ${GREEN}✓${NC} Backed up soul, agents, config"

            # 2. Move to the target: the pinned tag, or (unpinned) origin/main by a
            # pure fast-forward. Guard every git call: a failure must not abort the
            # whole script under `set -e`.
            cd "$BRAINSTEM_HOME/src"
            local NEW_HEAD="" VERSION_REPAIRED=false
            if [ -n "$PIN_VERSION" ]; then
                git stash --quiet 2>/dev/null || true
                git fetch origin --tags --quiet 2>/dev/null || true
                # Resolve the pin against every tag form we ship: the documented
                # v0.6.0 UX, a bare 0.6.0, and the actual release tag brainstem-v0.6.0.
                TAG_REF=""
                for cand in "$PIN_VERSION" "v${PIN_VERSION#v}" "brainstem-${PIN_VERSION#v}" "brainstem-v${PIN_VERSION#v}"; do
                    if git rev-parse "$cand" >/dev/null 2>&1; then TAG_REF="$cand"; break; fi
                done
                if [ -n "$TAG_REF" ]; then
                    git checkout "$TAG_REF" --quiet 2>/dev/null
                    echo -e "  ${GREEN}✓${NC} Checked out ${TAG_REF}"
                else
                    echo -e "  ${RED}✗${NC} Version ${PIN_VERSION} not found. Available versions:"
                    git tag -l 'brainstem-v*' 'v*' | sort -V | sed 's/^/    /'
                    exit 1
                fi
            else
                # A missing VERSION file is restored from the current commit first,
                # so the stash below never carries its deletion.
                if [ ! -f "$LOCAL_VERSION_FILE" ]; then
                    if git cat-file -e "HEAD:rapp_brainstem/VERSION" 2>/dev/null \
                        && git checkout --quiet HEAD -- rapp_brainstem/VERSION 2>/dev/null \
                        && [ -f "$LOCAL_VERSION_FILE" ]; then
                        VERSION_REPAIRED=true
                        LOCAL_VER=$(read_version "$LOCAL_VERSION_FILE")
                        echo -e "  ${GREEN}✓${NC} Restored the missing rapp_brainstem/VERSION from $(short_sha "$OLD_HEAD") (v${LOCAL_VER})"
                    elif [ "$OLD_HEAD" = "$TARGET_SHA" ]; then
                        UPDATE_FAILED=true
                        echo -e "  ${RED}✗ Update failed: could not restore the missing rapp_brainstem/VERSION from $(short_sha "$OLD_HEAD")${NC}"
                    else
                        echo -e "  ${YELLOW}⚠${NC} Could not restore the missing rapp_brainstem/VERSION from $(short_sha "$OLD_HEAD"); updating anyway"
                    fi
                fi
                if [ "$OLD_HEAD" = "$TARGET_SHA" ]; then
                    NEW_HEAD="$OLD_HEAD"
                elif ! fast_forward_to_target; then
                    UPDATE_FAILED=true
                fi
            fi

            # 3. Restore user's local files (merge, don't overwrite)
            # soul.md: refresh it only when the pre-upgrade file was an unmodified
            # historical default (issue #40); any customization is preserved as-is.
            if [ -f "$BACKUP/soul.md" ]; then
                # Only after a real update; a failed one keeps the user's soul as is.
                if [ "$UPDATE_FAILED" = true ] || ! maybe_refresh_soul "$BACKUP/soul.md" "$SOUL_FILE"; then
                    cp "$BACKUP/soul.md" "$SOUL_FILE"
                fi
            fi
            [ -f "$BACKUP/.env" ] && cp "$BACKUP/.env" "$ENV_FILE"
            if [ -d "$BACKUP/agents" ]; then
                # Only restore genuinely user-added agents. Compute the set the repo
                # now ships from the fresh checkout and skip-restore anything in it —
                # otherwise bundled agents (context_memory, manage_memory, hacker_news)
                # get reverted to the backed-up copies on every upgrade (issue #2), so
                # bundled-agent fixes never reach existing users.
                # On a case-insensitive filesystem (core.ignorecase) names are
                # compared ignoring case, as the filesystem does: a backed-up
                # Hacker_News_agent.py IS a shipped hacker_news_agent.py there (a
                # case-only rename), and copying it would overwrite the release's.
                local SHIPPED="" FOLD_CASE=false
                [ "$(git -C "$BRAINSTEM_HOME/src" config --bool core.ignorecase 2>/dev/null)" = true ] && FOLD_CASE=true
                for shipped_file in "$AGENTS_DIR"/*.py; do
                    [ -f "$shipped_file" ] || continue
                    SHIPPED="$SHIPPED $(basename "$shipped_file")"
                done
                [ "$FOLD_CASE" = true ] && SHIPPED=$(printf '%s' "$SHIPPED" | tr '[:upper:]' '[:lower:]')
                for agent_file in "$BACKUP/agents"/*.py; do
                    [ -f "$agent_file" ] || continue
                    local fname=$(basename "$agent_file") fkey=""
                    # Skip core agents that the repo manages
                    case "$fname" in
                        basic_agent.py|__init__.py) continue ;;
                    esac
                    # Skip anything shipped in the fresh checkout (bundled agents)
                    fkey="$fname"
                    [ "$FOLD_CASE" = true ] && fkey=$(printf '%s' "$fname" | tr '[:upper:]' '[:lower:]')
                    case " $SHIPPED " in *" $fkey "*) continue ;; esac
                    # Genuinely user-added agent — keep it
                    cp "$agent_file" "$AGENTS_DIR/$fname"
                done
                echo -e "  ${GREEN}✓${NC} Restored custom agents + soul + config"
            fi

            # 4. Clean up backup
            rm -rf "$BACKUP"
            if [ -n "$PIN_VERSION" ]; then
                echo -e "  ${GREEN}✓${NC} Pinned to v${TARGET_VER}"
            elif [ "$UPDATE_FAILED" != true ] && [ -n "$NEW_HEAD" ] && [ "$NEW_HEAD" = "$TARGET_SHA" ]; then
                local NEW_VER
                NEW_VER=$(read_version "$LOCAL_VERSION_FILE")
                if [ "$NEW_HEAD" = "$OLD_HEAD" ]; then
                    echo -e "  ${GREEN}✓${NC} Install repaired: v${NEW_VER} ($(short_sha "$NEW_HEAD"))"
                else
                    echo -e "  ${GREEN}✓${NC} Upgrade complete: v${NEW_VER} ($(short_sha "$NEW_HEAD"))"
                fi
            fi
        fi
    else
        echo "  Fresh install — cloning repository..."
        # A broken prior install (src present but .git gone) may still hold the user's
        # soul, .env, and custom agents — none of which are in git. Preserve them
        # before wiping so a re-run can't silently destroy the user's work. The common
        # case (no existing src) leaves FRESH_BACKUP empty and skips all of this.
        local FRESH_BACKUP=""
        if [ -d "$BRAINSTEM_HOME/src/rapp_brainstem" ]; then
            FRESH_BACKUP=$(mktemp -d "${TMPDIR:-/tmp}/brainstem-fresh-XXXXXX")
            mkdir -p "$FRESH_BACKUP/agents"
            [ -f "$SOUL_FILE" ] && cp "$SOUL_FILE" "$FRESH_BACKUP/soul.md" 2>/dev/null || true
            [ -f "$ENV_FILE" ] && cp "$ENV_FILE" "$FRESH_BACKUP/.env" 2>/dev/null || true
            [ -d "$AGENTS_DIR" ] && cp "$AGENTS_DIR"/*.py "$FRESH_BACKUP/agents/" 2>/dev/null || true
            [ -d "$DATA_DIR" ] && cp -R "$DATA_DIR" "$FRESH_BACKUP/.brainstem_data" 2>/dev/null || true
        fi
        rm -rf "$BRAINSTEM_HOME/src" 2>/dev/null || true
        git clone --quiet "$REPO_URL" "$BRAINSTEM_HOME/src"
        # If pinning, checkout the specific tag after clone (accepts every tag form).
        if [ -n "$PIN_VERSION" ]; then
            cd "$BRAINSTEM_HOME/src"
            git fetch origin --tags --quiet 2>/dev/null || true
            TAG_REF=""
            for cand in "$PIN_VERSION" "v${PIN_VERSION#v}" "brainstem-${PIN_VERSION#v}" "brainstem-v${PIN_VERSION#v}"; do
                if git rev-parse "$cand" >/dev/null 2>&1; then TAG_REF="$cand"; break; fi
            done
            if [ -n "$TAG_REF" ]; then
                git checkout "$TAG_REF" --quiet 2>/dev/null
                echo -e "  ${GREEN}✓${NC} Checked out ${TAG_REF}"
            else
                echo -e "  ${RED}✗${NC} Version ${PIN_VERSION} not found. Available versions:"
                git tag -l 'brainstem-v*' 'v*' | sort -V | sed 's/^/    /'
                exit 1
            fi
        fi
        # Restore any preserved user files over the fresh checkout.
        if [ -n "$FRESH_BACKUP" ]; then
            [ -f "$FRESH_BACKUP/soul.md" ] && cp "$FRESH_BACKUP/soul.md" "$SOUL_FILE" 2>/dev/null || true
            [ -f "$FRESH_BACKUP/.env" ] && cp "$FRESH_BACKUP/.env" "$ENV_FILE" 2>/dev/null || true
            for af in "$FRESH_BACKUP/agents"/*.py; do
                [ -f "$af" ] || continue
                fn=$(basename "$af")
                case "$fn" in basic_agent.py|__init__.py) continue ;; esac
                cp "$af" "$AGENTS_DIR/$fn" 2>/dev/null || true
            done
            [ -d "$FRESH_BACKUP/.brainstem_data" ] && cp -R "$FRESH_BACKUP/.brainstem_data" "$DATA_DIR" 2>/dev/null || true
            rm -rf "$FRESH_BACKUP"
            echo -e "  ${GREEN}✓${NC} Preserved your soul, agents, memories, and config"
        fi
    fi
    echo -e "  ${GREEN}✓${NC} Source code ready"
}

setup_venv() {
    local venv_python="$VENV_DIR/bin/python"

    # Check if venv exists and is healthy
    if [ -x "$venv_python" ]; then
        if "$venv_python" -c "import sys; sys.exit(0)" 2>/dev/null; then
            echo -e "  ${GREEN}✓${NC} Virtual environment OK"
            return 0
        fi
        echo -e "  ${YELLOW}⚠${NC} Virtual environment broken — recreating..."
        rm -rf "$VENV_DIR"
    fi

    echo "  Creating virtual environment..."
    "$PYTHON_CMD" -m venv "$VENV_DIR" 2>/dev/null || {
        # Some systems need ensurepip first
        "$PYTHON_CMD" -m ensurepip 2>/dev/null || true
        "$PYTHON_CMD" -m venv "$VENV_DIR" || {
            echo -e "  ${RED}✗${NC} Failed to create virtual environment"
            echo "    Try: $PYTHON_CMD -m pip install virtualenv"
            exit 1
        }
    }
    # Ensure pip is up to date inside the venv
    "$VENV_DIR/bin/python" -m pip install --upgrade pip --quiet 2>/dev/null || true
    echo -e "  ${GREEN}✓${NC} Virtual environment ready"
}

setup_deps() {
    echo ""
    echo "Installing dependencies..."
    local req_file="$BRAINSTEM_HOME/src/rapp_brainstem/requirements.txt"
    "$VENV_DIR/bin/pip" install -r "$req_file" --quiet 2>/dev/null || \
        "$VENV_DIR/bin/pip" install -r "$req_file"

    # Verify the critical imports actually work
    if ! "$VENV_DIR/bin/python" -c "import flask, flask_cors, requests, dotenv" 2>/dev/null; then
        echo -e "  ${RED}✗${NC} Dependencies failed to install"
        echo "    Try: $VENV_DIR/bin/pip install -r $req_file"
        exit 1
    fi
    echo -e "  ${GREEN}✓${NC} Dependencies installed"
}

ensure_deps() {
    # Quick import check — only install if something is missing
    if "$VENV_DIR/bin/python" -c "import flask, flask_cors, requests, dotenv" 2>/dev/null; then
        echo -e "  ${GREEN}✓${NC} Dependencies verified"
        return 0
    fi

    echo -e "  ${YELLOW}⚠${NC} Missing dependencies — installing..."
    local req_file="$BRAINSTEM_HOME/src/rapp_brainstem/requirements.txt"
    "$VENV_DIR/bin/pip" install -r "$req_file" --quiet 2>/dev/null || \
        "$VENV_DIR/bin/pip" install -r "$req_file"

    if ! "$VENV_DIR/bin/python" -c "import flask, flask_cors, requests, dotenv" 2>/dev/null; then
        echo -e "  ${RED}✗${NC} Dependencies failed — try: $VENV_DIR/bin/pip install -r $req_file"
        exit 1
    fi
    echo -e "  ${GREEN}✓${NC} Dependencies installed"
}

install_cli() {
    echo ""
    echo "Installing CLI..."
    mkdir -p "$BRAINSTEM_BIN"

    cat > "$BRAINSTEM_BIN/brainstem" << 'WRAPPER'
#!/bin/bash
BRAINSTEM_HOME="$HOME/.brainstem"
VENV_PYTHON="$BRAINSTEM_HOME/venv/bin/python"
cd "$BRAINSTEM_HOME/src/rapp_brainstem"

# Use venv Python; fall back to creating venv if missing
if [ ! -x "$VENV_PYTHON" ]; then
    echo "  Setting up environment..."
    PYTHON_CMD=$(command -v python3.11 || command -v python3.12 || command -v python3.13 || command -v python3)
    "$PYTHON_CMD" -m venv "$BRAINSTEM_HOME/venv" 2>/dev/null
    "$BRAINSTEM_HOME/venv/bin/pip" install -r requirements.txt --quiet 2>/dev/null || \
        "$BRAINSTEM_HOME/venv/bin/pip" install -r requirements.txt
    VENV_PYTHON="$BRAINSTEM_HOME/venv/bin/python"
fi

# Verify deps on every launch (fast no-op if already installed)
if ! "$VENV_PYTHON" -c "import flask, flask_cors, requests, dotenv" 2>/dev/null; then
    "$BRAINSTEM_HOME/venv/bin/pip" install -r requirements.txt --quiet 2>/dev/null || true
fi

exec "$VENV_PYTHON" brainstem.py "$@"
WRAPPER

    chmod +x "$BRAINSTEM_BIN/brainstem"

    add_to_path() {
        local file="$1"
        # Create shell config if it doesn't exist (common on fresh macOS)
        touch "$file"
        if ! grep -q '\.local/bin' "$file" 2>/dev/null; then
            echo '' >> "$file"
            echo '# RAPP Brainstem' >> "$file"
            echo 'export PATH="$HOME/.local/bin:$PATH"' >> "$file"
        fi
    }
    add_to_path "$HOME/.bashrc"
    add_to_path "$HOME/.zshrc"
    add_to_path "$HOME/.bash_profile"

    echo -e "  ${GREEN}✓${NC} CLI installed to $BRAINSTEM_BIN/brainstem"
}

create_env() {
    local env_file="$BRAINSTEM_HOME/src/rapp_brainstem/.env"
    if [ ! -f "$env_file" ]; then
        cp "$BRAINSTEM_HOME/src/rapp_brainstem/.env.example" "$env_file" 2>/dev/null || true
    fi
}

launch_brainstem() {
    export PATH="$BRAINSTEM_BIN:/opt/homebrew/bin:/usr/local/bin:$PATH"

    # Launch never changes code: updates happen only in the update step
    # (check_for_upgrade + install_brainstem), which verifies what it installed.

    local venv_python="$VENV_DIR/bin/python"
    # The address the server will really be on (PORT, else .env, else 7071).
    local base_url
    base_url="http://localhost:$(brainstem_port)"

    # Ensure venv exists (handles edge case where only launch is called)
    if [ ! -x "$venv_python" ]; then
        if [[ -z "$PYTHON_CMD" ]]; then
            PYTHON_CMD=$(find_python) || true
        fi
        if [[ "$(detect_os)" == "macos" ]]; then
            ensure_brew_on_path
        fi
        setup_venv
        ensure_deps
    fi

    local token_file="$BRAINSTEM_HOME/src/rapp_brainstem/.copilot_token"
    local client_id="Iv1.b507a08c87ecfe98"

    # Step 1: Copilot authentication (device code flow)
    local needs_auth=true
    if [ -f "$token_file" ]; then
        # Validate existing token against Copilot API
        local saved_token
        saved_token=$("$venv_python" -c "
import json, sys
try:
    with open('$token_file') as f:
        raw = f.read().strip()
    if raw.startswith('{'):
        print(json.loads(raw).get('access_token',''))
    else:
        print(raw)
except: pass
" 2>/dev/null)
        if [[ -n "$saved_token" ]]; then
            local auth_prefix="token"
            if [[ "$saved_token" != ghu_* ]]; then auth_prefix="Bearer"; fi
            local check_status
            check_status=$(curl -s --max-time 15 -o /dev/null -w "%{http_code}" \
                -H "Authorization: $auth_prefix $saved_token" \
                -H "Accept: application/json" \
                -H "Editor-Version: vscode/1.95.0" \
                -H "Editor-Plugin-Version: copilot/1.0.0" \
                "https://api.github.com/copilot_internal/v2/token" 2>/dev/null) || true
            if [[ "$check_status" == "200" ]]; then
                echo -e "  ${GREEN}✓${NC} Already authenticated with GitHub Copilot"
                needs_auth=false
            elif [[ -z "$check_status" || "$check_status" == "000" ]]; then
                # curl never reached GitHub (offline, captive portal, timeout) — that
                # says nothing about the token. Keep it; the server retries live.
                echo -e "  ${YELLOW}⚠${NC} Couldn't verify the saved token (no network) — keeping it"
                needs_auth=false
            else
                echo -e "  ${YELLOW}⚠${NC} Saved token expired — re-authenticating..."
                rm -f "$token_file"
            fi
        else
            rm -f "$token_file"
        fi
    fi

    if [[ "$needs_auth" == true ]]; then
        echo ""
        echo -e "  ${CYAN}Authenticating with GitHub Copilot...${NC}"
        echo ""

        # Best-effort auth: disable `set -e` for the whole block. Every curl and JSON
        # parse below tolerates failure (empty response when offline), and the code
        # already handles those cases gracefully — but under `set -e` the very first
        # failed command substitution would abort the installer before the server can
        # start. The user can always finish signing in later at /login.
        set +e

        # Request device code
        local device_resp
        device_resp=$(curl -fsSL --max-time 15 -X POST "https://github.com/login/device/code" \
            -H "Accept: application/json" \
            -H "Content-Type: application/x-www-form-urlencoded" \
            -d "client_id=${client_id}" 2>/dev/null)

        local user_code device_code interval verify_uri
        user_code=$(echo "$device_resp" | "$venv_python" -c "import sys,json; print(json.load(sys.stdin)['user_code'])" 2>/dev/null)
        device_code=$(echo "$device_resp" | "$venv_python" -c "import sys,json; print(json.load(sys.stdin)['device_code'])" 2>/dev/null)
        interval=$(echo "$device_resp" | "$venv_python" -c "import sys,json; print(json.load(sys.stdin).get('interval',5))" 2>/dev/null)
        verify_uri=$(echo "$device_resp" | "$venv_python" -c "import sys,json; print(json.load(sys.stdin)['verification_uri'])" 2>/dev/null)

        if [[ -z "$user_code" || -z "$device_code" ]]; then
            echo -e "  ${YELLOW}!${NC} Could not start auth — you can sign in at ${base_url}/login"
        else
            echo "  ┌─────────────────────────────────────────┐"
            echo -e "  │  Your code: ${CYAN}${user_code}${NC}                  │"
            echo "  └─────────────────────────────────────────┘"
            echo ""
            echo "  Opening browser to authorize..."

            # Open browser
            open "$verify_uri" 2>/dev/null || xdg-open "$verify_uri" 2>/dev/null || true

            echo "  Waiting for authorization..."
            echo ""

            local token_json=""
            for i in $(seq 1 60); do
                sleep "${interval:-5}"
                local poll_resp
                poll_resp=$(curl -fsSL --max-time 15 -X POST "https://github.com/login/oauth/access_token" \
                    -H "Accept: application/json" \
                    -H "Content-Type: application/x-www-form-urlencoded" \
                    -d "client_id=${client_id}&device_code=${device_code}&grant_type=urn:ietf:params:oauth:grant-type:device_code" 2>/dev/null) || true

                local access_token error
                access_token=$(echo "$poll_resp" | "$venv_python" -c "import sys,json; d=json.load(sys.stdin); print(d.get('access_token',''))" 2>/dev/null)
                error=$(echo "$poll_resp" | "$venv_python" -c "import sys,json; d=json.load(sys.stdin); print(d.get('error',''))" 2>/dev/null)

                if [[ -n "$access_token" ]]; then
                    # Save token file (same format brainstem.py expects)
                    "$venv_python" -c "
import sys, json
d = json.loads(sys.argv[1])
out = {'access_token': d['access_token']}
if d.get('refresh_token'): out['refresh_token'] = d['refresh_token']
with open(sys.argv[2], 'w') as f: json.dump(out, f)
" "$poll_resp" "$token_file"

                    # Validate Copilot access immediately
                    local copilot_check copilot_status
                    copilot_check=$(curl -s --max-time 15 -w "\n%{http_code}" \
                        -H "Authorization: token $access_token" \
                        -H "Accept: application/json" \
                        -H "Editor-Version: vscode/1.95.0" \
                        -H "Editor-Plugin-Version: copilot/1.0.0" \
                        "https://api.github.com/copilot_internal/v2/token" 2>/dev/null) || true
                    copilot_status=$(echo "$copilot_check" | tail -1)

                    if [[ "$copilot_status" == "200" ]]; then
                        echo -e "  ${GREEN}✓${NC} Authenticated — Copilot access confirmed"
                    elif [[ "$copilot_status" == "403" ]]; then
                        echo ""
                        echo -e "  ${RED}✗${NC} This GitHub account does NOT have Copilot access."
                        echo ""
                        echo -e "  Either:"
                        echo -e "    1. Sign up for Copilot: ${CYAN}https://github.com/github-copilot/signup${NC}"
                        echo -e "    2. Re-run this installer and sign in with a different GitHub account"
                        echo ""
                        rm -f "$token_file"
                    else
                        echo -e "  ${GREEN}✓${NC} Authenticated with GitHub"
                    fi
                    break
                fi

                if [[ "$error" == "expired_token" ]]; then
                    echo -e "  ${YELLOW}!${NC} Auth timed out — sign in at ${base_url}/login"
                    break
                fi

                if [[ "$error" != "authorization_pending" && "$error" != "slow_down" && -n "$error" ]]; then
                    echo -e "  ${YELLOW}!${NC} Auth error: $error — sign in at ${base_url}/login"
                    break
                fi
            done
        fi
        set -e   # end best-effort auth block
    fi

    # Step 2: Launch brainstem
    echo ""
    echo -e "  ${CYAN}Starting RAPP Brainstem...${NC}"
    echo ""

    cd "$BRAINSTEM_HOME/src/rapp_brainstem"

    # Kill any existing brainstem on port 7071 before starting
    local existing_pid
    existing_pid=$(lsof -ti:7071 2>/dev/null | head -1)
    if [ -n "$existing_pid" ]; then
        echo -e "  ${YELLOW}⚠${NC} Stopping existing server (PID $existing_pid)..."
        kill "$existing_pid" 2>/dev/null
        sleep 1
    fi

    # Open the browser once the server actually answers (#14) — a fixed delay
    # races cold startups (token exchange, dep installs) and lands the user on
    # a dead-port error page. Poll /health, then open; after 60s open anyway so
    # the user still gets the tab (with the URL bar filled in) on a slow start.
    (
        for _ in $(seq 1 60); do
            if curl -sf -o /dev/null --max-time 1 "${base_url}/health" 2>/dev/null; then
                break
            fi
            sleep 1
        done
        open "$base_url" 2>/dev/null || xdg-open "$base_url" 2>/dev/null || true
    ) &

    # Final dep safety net — if somehow we got here without deps, fix it
    if ! "$venv_python" -c "import flask, flask_cors, requests, dotenv" 2>/dev/null; then
        echo -e "  ${YELLOW}⚠${NC} Fixing missing dependencies..."
        "$VENV_DIR/bin/pip" install -r "$BRAINSTEM_HOME/src/rapp_brainstem/requirements.txt" --quiet 2>/dev/null || \
            "$VENV_DIR/bin/pip" install -r "$BRAINSTEM_HOME/src/rapp_brainstem/requirements.txt"
    fi

    # Use exec to replace shell — but only if stdin is a terminal.
    # When piped (curl | bash), exec can lose the TTY and hang.
    if [ -t 0 ]; then
        exec "$venv_python" brainstem.py
    elif ( : </dev/tty ) 2>/dev/null; then
        # Piped installer with a USABLE controlling terminal — reattach stdin.
        # Test by opening it: the /dev/tty node exists even without a controlling
        # terminal (ssh without -t, CI), where only the open fails — a bare `-e`
        # check would take this branch and die on the redirect.
        "$venv_python" brainstem.py </dev/tty
    else
        # No controlling terminal at all (ssh without -t, CI, a container). Reattaching
        # /dev/tty would error out; just run the server on the inherited stdin.
        "$venv_python" brainstem.py
    fi
}

main() {
    # Parse arguments (e.g. --version v0.6.0)
    while [ $# -gt 0 ]; do
        case "$1" in
            --version)
                PIN_VERSION="$2"
                shift 2
                ;;
            *)
                shift
                ;;
        esac
    done

    print_banner

    if [ -n "$PIN_VERSION" ]; then
        echo -e "  ${CYAN}Pinning to version: ${PIN_VERSION}${NC}"
        echo ""
    fi

    # Check if this is an upgrade of an existing install
    # Skip the shortcut when --version is specified (always go through install_brainstem)
    if [ -z "$PIN_VERSION" ] && [ -d "$BRAINSTEM_HOME/src/.git" ]; then
        echo "Checking for updates..."
        if ! check_for_upgrade; then
            # Already up to date — still verify everything works before launching
            check_prereqs
            setup_venv
            ensure_deps
            install_cli
            create_env
            export PATH="$BRAINSTEM_BIN:/opt/homebrew/bin:/usr/local/bin:$PATH"
            launch_brainstem
            exit $?  # launch uses exec, but guard against fall-through
        fi
        # Upgrade available — fall through to full install path
    fi

    check_prereqs
    install_brainstem
    setup_venv
    setup_deps
    install_cli
    create_env

    # Make sure brainstem and gh are on PATH for this session
    export PATH="$BRAINSTEM_BIN:/opt/homebrew/bin:/usr/local/bin:$PATH"

    local installed_version
    installed_version=$(read_version "$BRAINSTEM_HOME/src/rapp_brainstem/VERSION")

    echo ""
    echo "═══════════════════════════════════════════════════"
    if [ "$UPDATE_FAILED" = true ]; then
        echo -e "  ${RED}✗ Update failed (see above) — starting RAPP Brainstem v${installed_version} as it is on disk${NC}"
    elif [ "$UPDATE_SKIPPED" = true ]; then
        echo -e "  ${CYAN}ℹ Not updated (see above) — starting RAPP Brainstem v${installed_version} as it is${NC}"
    else
        echo -e "  ${GREEN}✓ RAPP Brainstem v${installed_version} installed!${NC}"
    fi
    echo "═══════════════════════════════════════════════════"
    echo ""

    launch_brainstem
}

main "$@"
