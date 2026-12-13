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
# else its last non-empty line). Empty input → empty output.
git_error_reason() {
    local r
    r=$(printf '%s\n' "$1" | grep -E -m1 '^(fatal|error):' || true)
    [ -n "$r" ] || r=$(printf '%s\n' "$1" | grep -v '^[[:space:]]*$' | tail -1 || true)
    printf '%s' "$r"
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

# Decide whether an unpinned git install needs updating — by COMMIT, never by
# version number (a number can be reused, and main can move without a bump).
# Returns 0 to run the update step, 1 to launch the current install as it is.
check_for_upgrade() {
    local version_file="$BRAINSTEM_HOME/src/rapp_brainstem/VERSION"

    # No VERSION file — the checkout is broken; let the update step repair it.
    if [ ! -f "$version_file" ]; then
        return 0
    fi

    local local_version local_sha remote_version
    local_version=$(cat "$version_file" 2>/dev/null | tr -d '[:space:]')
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

    if [ -n "$local_sha" ] && [ "$local_sha" = "$UPDATE_TARGET" ]; then
        echo ""
        echo -e "  ${GREEN}✓ Already up to date (v${local_version}, $(short_sha "$local_sha"))${NC}"
        echo ""
        return 1  # no update needed
    fi

    echo -e "  ${YELLOW}⬆${NC} Update available: v${local_version} ($(short_sha "$local_sha")) → v${remote_version:-?} ($(short_sha "$UPDATE_TARGET"))"
    return 0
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
                if [ -n "$OLD_HEAD" ] && [ "$OLD_HEAD" = "$TARGET_SHA" ] && [ -f "$LOCAL_VERSION_FILE" ]; then
                    echo -e "  ${GREEN}✓${NC} Already up to date (v${LOCAL_VER}, $(short_sha "$OLD_HEAD"))"
                else
                    NEEDS_UPDATE=true
                    echo "  Updating v${LOCAL_VER} ($(short_sha "$OLD_HEAD")) → v${TARGET_VER:-?} ($(short_sha "$TARGET_SHA"))..."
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

            # 2. Fetch and checkout target version.
            # Guard the fetch: offline (or a black-holed github) must not abort the
            # whole script under `set -e` — we fall back to whatever is already local.
            cd "$BRAINSTEM_HOME/src"
            # Note whether `git stash` really made a new entry, so a failed update can
            # hand the user's tracked edits back instead of leaving them in the stash.
            local STASH_BEFORE="" STASH_AFTER=""
            STASH_BEFORE=$(git rev-parse --verify --quiet refs/stash 2>/dev/null) || STASH_BEFORE=""
            git stash --quiet 2>/dev/null || true
            STASH_AFTER=$(git rev-parse --verify --quiet refs/stash 2>/dev/null) || STASH_AFTER=""
            git fetch origin --tags --quiet 2>/dev/null || true
            if [ -n "$PIN_VERSION" ]; then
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
                # The same safe sequence as always: pull, else hard-reset to origin/main.
                # Then VERIFY — the update only counts if HEAD is now origin/main.
                local PULL_ERR="" RESET_ERR="" NEW_HEAD="" FINAL_TARGET="" REASON=""
                if PULL_ERR=$(git pull --quiet 2>&1); then
                    PULL_ERR=""
                elif RESET_ERR=$(git reset --hard origin/main --quiet 2>&1); then
                    RESET_ERR=""
                else
                    [ -n "$RESET_ERR" ] || RESET_ERR="git reset --hard origin/main failed"
                fi
                NEW_HEAD=$(git rev-parse --verify --quiet HEAD 2>/dev/null) || NEW_HEAD=""
                FINAL_TARGET=$(git rev-parse --verify --quiet refs/remotes/origin/main 2>/dev/null) || FINAL_TARGET=""
                if [ -n "$NEW_HEAD" ] && [ "$NEW_HEAD" = "$FINAL_TARGET" ]; then
                    echo -e "  ${GREEN}✓${NC} Framework updated"
                else
                    UPDATE_FAILED=true
                    REASON=$(git_error_reason "$RESET_ERR")
                    [ -n "$REASON" ] || REASON=$(git_error_reason "$PULL_ERR")
                    [ -n "$REASON" ] || REASON="HEAD is $(short_sha "$NEW_HEAD") but origin/main is $(short_sha "$FINAL_TARGET") (local commits, or not on the main branch)"
                    echo -e "  ${RED}✗ Update failed: ${REASON}${NC}"
                    if [ -n "$NEW_HEAD" ] && [ "$NEW_HEAD" = "$OLD_HEAD" ]; then
                        # Nothing moved. Give back the edits the stash took, so the
                        # install is exactly as it was (only onto a clean tree).
                        if [ -n "$STASH_AFTER" ] && [ "$STASH_AFTER" != "$STASH_BEFORE" ] && git diff --quiet HEAD -- 2>/dev/null; then
                            git stash pop --quiet >/dev/null 2>&1 || echo -e "  ${YELLOW}⚠${NC} Your local edits are kept in git stash (cd ~/.brainstem/src && git stash list)"
                        fi
                        echo -e "  ${RED}  Nothing was changed — keeping your current install (v${LOCAL_VER}, $(short_sha "$OLD_HEAD")).${NC}"
                    else
                        echo -e "  ${RED}  ~/.brainstem/src is at $(short_sha "$NEW_HEAD"), not origin/main ($(short_sha "$FINAL_TARGET")).${NC}"
                    fi
                fi
            fi

            # 3. Restore user's local files (merge, don't overwrite)
            # soul.md: refresh it only when the pre-upgrade file was an unmodified
            # historical default (issue #40); any customization is preserved as-is.
            if [ -f "$BACKUP/soul.md" ]; then
                if ! maybe_refresh_soul "$BACKUP/soul.md" "$SOUL_FILE"; then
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
                local SHIPPED=""
                for shipped_file in "$AGENTS_DIR"/*.py; do
                    [ -f "$shipped_file" ] || continue
                    SHIPPED="$SHIPPED $(basename "$shipped_file")"
                done
                for agent_file in "$BACKUP/agents"/*.py; do
                    [ -f "$agent_file" ] || continue
                    local fname=$(basename "$agent_file")
                    # Skip core agents that the repo manages
                    case "$fname" in
                        basic_agent.py|__init__.py) continue ;;
                    esac
                    # Skip anything shipped in the fresh checkout (bundled agents)
                    case " $SHIPPED " in *" $fname "*) continue ;; esac
                    # Genuinely user-added agent — keep it
                    cp "$agent_file" "$AGENTS_DIR/$fname"
                done
                echo -e "  ${GREEN}✓${NC} Restored custom agents + soul + config"
            fi

            # 4. Clean up backup
            rm -rf "$BACKUP"
            if [ -n "$PIN_VERSION" ]; then
                echo -e "  ${GREEN}✓${NC} Pinned to v${TARGET_VER}"
            elif [ "$UPDATE_FAILED" != true ]; then
                local NEW_VER
                NEW_VER=$(cat "$LOCAL_VERSION_FILE" 2>/dev/null | tr -d '[:space:]')
                echo -e "  ${GREEN}✓${NC} Upgrade complete: v${NEW_VER} ($(short_sha "$NEW_HEAD"))"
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
            echo -e "  ${YELLOW}!${NC} Could not start auth — you can sign in at http://localhost:7071/login"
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
                    echo -e "  ${YELLOW}!${NC} Auth timed out — sign in at http://localhost:7071/login"
                    break
                fi

                if [[ "$error" != "authorization_pending" && "$error" != "slow_down" && -n "$error" ]]; then
                    echo -e "  ${YELLOW}!${NC} Auth error: $error — sign in at http://localhost:7071/login"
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
            if curl -sf -o /dev/null --max-time 1 "http://localhost:7071/health" 2>/dev/null; then
                break
            fi
            sleep 1
        done
        open "http://localhost:7071" 2>/dev/null || xdg-open "http://localhost:7071" 2>/dev/null || true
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
    installed_version=$(cat "$BRAINSTEM_HOME/src/rapp_brainstem/VERSION" 2>/dev/null | tr -d '[:space:]')

    echo ""
    echo "═══════════════════════════════════════════════════"
    if [ "$UPDATE_FAILED" = true ]; then
        echo -e "  ${RED}✗ Update failed (see above) — starting RAPP Brainstem v${installed_version} as it is on disk${NC}"
    else
        echo -e "  ${GREEN}✓ RAPP Brainstem v${installed_version} installed!${NC}"
    fi
    echo "═══════════════════════════════════════════════════"
    echo ""

    launch_brainstem
}

main "$@"
