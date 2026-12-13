# RAPP Brainstem Installer for Windows
# Usage: irm https://raw.githubusercontent.com/kody-w/rapp-installer/main/install.ps1 | iex
#
# Works on a factory Windows 11 install — auto-installs Python, Git, and GitHub CLI via winget.

$ErrorActionPreference = "Stop"

# Force TLS 1.2 for every web request in this session. Stock Windows PowerShell 5.1
# on older builds negotiates TLS 1.0 by default, which GitHub and raw.githubusercontent
# now refuse — the download would fail with an opaque "could not create SSL/TLS secure
# channel". Additive and harmless where 1.2 is already the default.
try {
    [Net.ServicePointManager]::SecurityProtocol = `
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}

$BRAINSTEM_HOME = "$env:USERPROFILE\.brainstem"
$BRAINSTEM_BIN = "$env:USERPROFILE\.local\bin"
$REPO_URL = "https://github.com/kody-w/rapp-installer.git"
$VENV_DIR = "$env:USERPROFILE\.brainstem\venv"

# Optional version pin: `--version vX.Y.Z` (also accepts a bare 0.6.14 or the release
# tag form brainstem-v0.6.14). Parsed from the script arguments so a user can pin or
# RC-test a specific release on Windows, e.g.
#   & ([scriptblock]::Create((irm https://.../install.ps1))) --version v0.6.14
$PIN_VERSION = ""
# Set by Get-OriginMain: the origin/main commit an unpinned install should run, or
# git's reason when it could not be fetched. UpdateFailed: an update was due but did
# not land, so the closing banner must not claim success.
$script:UpdateTarget = ""
$script:UpdateError = ""
$script:UpdateFailed = $false
# UpdateSkipped: the install has commits of its own (or no history in common with
# main), so it was deliberately left as it is. NewHead: HEAD after the update step.
$script:UpdateSkipped = $false
$script:NewHead = ""
$argList = @($args)
for ($i = 0; $i -lt $argList.Count; $i++) {
    if ($argList[$i] -eq "--version" -and ($i + 1) -lt $argList.Count) {
        $PIN_VERSION = [string]$argList[$i + 1]
        $i++
    }
}

function Print-Banner {
    Write-Host ""
    Write-Host "  🧠 RAPP Brainstem" -ForegroundColor Cyan
    Write-Host "  Local-first AI agent server" -ForegroundColor Gray
    Write-Host "  Powered by GitHub Copilot — no API keys needed" -ForegroundColor Gray
    Write-Host ""
}

# The line of git's output that says why it failed (its first fatal:/error: line,
# else its last non-empty line). When that line ends in a colon ("error: The
# following untracked working tree files would be overwritten by merge:"), the
# names git lists after it are added, three at most, so a reason never ends on a
# dangling colon. Accepts the lines captured with 2>&1.
function Get-GitErrorReason {
    param($Lines)
    $text = @($Lines | ForEach-Object { "$_" } | Where-Object { $_ -and $_.Trim() })
    $idx = -1
    for ($i = 0; $i -lt $text.Count; $i++) {
        if ($text[$i] -match '^(fatal|error):') { $idx = $i; break }
    }
    if ($idx -lt 0) {
        if ($text.Count -gt 0) { return [string]$text[$text.Count - 1] }
        return ""
    }
    $reason = ([string]$text[$idx]).TrimEnd()
    if ($reason.EndsWith(':')) {
        $names = @()
        for ($j = $idx + 1; $j -lt $text.Count; $j++) {
            if ($text[$j] -match '^(Please |Aborting|hint:|error:|fatal:|warning:)') { break }
            $names += ([string]$text[$j]).Trim()
        }
        if ($names.Count -gt 0) {
            $reason = $reason + " " + (@($names | Select-Object -First 3) -join ", ")
            if ($names.Count -gt 3) { $reason = $reason + " (and $($names.Count - 3) more)" }
        }
    }
    return $reason
}

# Short form of a commit id for messages ("unknown" when there is none).
function Get-ShortSha {
    param([string]$Sha)
    if (-not $Sha) { return "unknown" }
    if ($Sha.Length -gt 7) { return $Sha.Substring(0, 7) }
    return $Sha
}

# Run git in the install's checkout and return its trimmed stdout ("" on failure).
function Get-GitValue {
    param([string[]]$GitArgs)
    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & git -C "$BRAINSTEM_HOME\src" @GitArgs 2>$null
        if ($LASTEXITCODE -ne 0) { return "" }
        return (@($out) -join "`n").Trim()
    } catch {
        return ""
    } finally {
        $ErrorActionPreference = $prevEAP
    }
}

# Run git in the install's checkout. Returns @{ Ok = exit code was 0; Lines = its
# stdout and stderr as text } so a failure can be reported with git's own reason.
function Invoke-Git {
    param([string[]]$GitArgs)
    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $lines = @()
    $code = 1
    try {
        $lines = @(& git -C "$BRAINSTEM_HOME\src" @GitArgs 2>&1 | ForEach-Object { "$_" })
        $code = $LASTEXITCODE
    } catch {
        $lines = @("$($_.Exception.Message)")
        $code = 1
    } finally {
        $ErrorActionPreference = $prevEAP
    }
    return @{ Ok = ($code -eq 0); Lines = $lines }
}

# Run git in the install's checkout and return @{ Ok; Text = its stdout, untrimmed }.
function Invoke-GitOut {
    param([string[]]$GitArgs)
    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = @()
    $code = 1
    try {
        $out = @(& git -C "$BRAINSTEM_HOME\src" @GitArgs 2>$null | ForEach-Object { "$_" })
        $code = $LASTEXITCODE
    } catch {
        $out = @()
        $code = 1
    } finally {
        $ErrorActionPreference = $prevEAP
    }
    return @{ Ok = ($code -eq 0); Text = ($out -join "`n") }
}

# A VERSION file's number, trimmed ("?" when the file is missing or empty).
function Read-VersionFile {
    param([string]$Path)
    $v = ""
    if (Test-Path $Path) {
        try { $v = ([string](Get-Content $Path -Raw -ErrorAction Stop)).Trim() } catch { $v = "" }
    }
    if (-not $v) { $v = "?" }
    return $v
}

# How the install's HEAD stands against the fetched origin/main:
#   same      - the same commit
#   behind    - HEAD is a strict ancestor of origin/main: a pure fast-forward
#   own       - HEAD has commits that are not on main (ahead, or diverged)
#   unrelated - no history in common (or no HEAD at all)
function Get-UpdateRelation {
    param([string]$Head, [string]$Target)
    if ((-not $Head) -or (-not $Target)) { return "unrelated" }
    if ($Head -eq $Target) { return "same" }
    if ((Invoke-Git @("merge-base", "--is-ancestor", $Head, $Target)).Ok) { return "behind" }
    if ((Invoke-Git @("merge-base", $Head, $Target)).Ok) { return "own" }
    return "unrelated"
}

# The one line for an install that is not updated because it is not behind main.
function Write-NotUpdated {
    param([string]$Relation, [string]$Version, [string]$Sha)
    if ($Relation -eq "own") {
        Write-Host "  [i] Your install has its own commits that aren't on main, so it wasn't updated (v$Version, $(Get-ShortSha $Sha)). Starting it as it is." -ForegroundColor Cyan
    } else {
        Write-Host "  [i] Your install shares no history with main, so it wasn't updated (v$Version, $(Get-ShortSha $Sha)). Starting it as it is." -ForegroundColor Cyan
    }
}

# Fetch this installer's main into refs/remotes/origin/main: the one commit an
# unpinned install should run. Points origin at $REPO_URL first (as launch used to
# on every run). Never touches HEAD, the working tree or the user's files.
# Returns $true and sets $script:UpdateTarget, or $false and sets $script:UpdateError.
function Get-OriginMain {
    $script:UpdateTarget = ""
    $script:UpdateError = ""
    $prevEAP = $ErrorActionPreference
    $prevPrompt = $env:GIT_TERMINAL_PROMPT
    $ErrorActionPreference = 'Continue'
    $env:GIT_TERMINAL_PROMPT = "0"
    $code = 1
    $lines = @()
    try {
        git -C "$BRAINSTEM_HOME\src" remote set-url origin $REPO_URL 2>&1 | Out-Null
        $lines = @(git -C "$BRAINSTEM_HOME\src" fetch --quiet --no-tags origin "+refs/heads/main:refs/remotes/origin/main" 2>&1 | ForEach-Object { "$_" })
        $code = $LASTEXITCODE
    } catch {
        $lines = @("$($_.Exception.Message)")
        $code = 1
    } finally {
        $ErrorActionPreference = $prevEAP
        $env:GIT_TERMINAL_PROMPT = $prevPrompt
    }
    if ($code -ne 0) {
        $reason = Get-GitErrorReason $lines
        if (-not $reason) { $reason = "git fetch failed" }
        $script:UpdateError = $reason
        return $false
    }
    $target = Get-GitValue @("rev-parse", "--verify", "--quiet", "refs/remotes/origin/main")
    if (-not $target) {
        $script:UpdateError = "origin/main could not be resolved after the fetch"
        return $false
    }
    $script:UpdateTarget = $target
    return $true
}

# Decide whether an unpinned git install needs updating: by COMMIT, never by version
# number (a number can be reused, and main can move without a bump). Only an install
# strictly behind origin/main is updated; one with its own commits is left exactly
# as it is.
# Returns $true to run the update step, $false to launch the current install as it is.
function Check-ForUpgrade {
    $versionFile = "$BRAINSTEM_HOME\src\rapp_brainstem\VERSION"
    $localVersion = Read-VersionFile $versionFile
    $localSha = Get-GitValue @("rev-parse", "--verify", "--quiet", "HEAD")

    if (-not (Get-OriginMain)) {
        Write-Host ""
        Write-Host "  [X] Could not check for updates: $($script:UpdateError)" -ForegroundColor Red
        Write-Host "      Nothing was changed - starting your current install (v$localVersion, $(Get-ShortSha $localSha))." -ForegroundColor Red
        Write-Host ""
        return $false
    }

    $remoteVersion = Get-GitValue @("show", "$($script:UpdateTarget):rapp_brainstem/VERSION")
    if (-not $remoteVersion) { $remoteVersion = "?" }

    Write-Host "  Local:  v$localVersion ($(Get-ShortSha $localSha))" -ForegroundColor Cyan
    Write-Host "  Remote: v$remoteVersion ($(Get-ShortSha $script:UpdateTarget), origin/main)" -ForegroundColor Cyan

    $relation = Get-UpdateRelation $localSha $script:UpdateTarget
    if ($relation -eq "same") {
        if (Test-Path $versionFile) {
            Write-Host ""
            Write-Host "  [OK] Already up to date (v$localVersion, $(Get-ShortSha $localSha))" -ForegroundColor Green
            Write-Host ""
            return $false
        }
        # Same commit but VERSION is gone: the update step restores it.
        Write-Host "  [!] rapp_brainstem/VERSION is missing - restoring it from $(Get-ShortSha $localSha)" -ForegroundColor Yellow
        return $true
    }
    if ($relation -eq "behind") {
        Write-Host "  [..] Update available: v$localVersion ($(Get-ShortSha $localSha)) -> v$remoteVersion ($(Get-ShortSha $script:UpdateTarget))" -ForegroundColor Yellow
        return $true
    }
    Write-Host ""
    Write-NotUpdated $relation $localVersion $localSha
    Write-Host ""
    return $false
}

function Install-WithWinget {
    param([string]$PackageId, [string]$Name)
    Write-Host "  [..] Installing $Name via winget..." -ForegroundColor Yellow
    winget install --id $PackageId --accept-source-agreements --accept-package-agreements --silent 2>&1 | Out-Null
    # Refresh PATH for this session
    $env:Path = [System.Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path", "User")
}

function Resolve-PythonExe {
    # Return a real Python 3 executable. Prefer the one Check-Prerequisites already
    # validated ($script:PythonExe); otherwise probe — this matters on the
    # "already up to date" fast path, which skips Check-Prerequisites and would
    # otherwise fall back to a bare "python" that may be the Windows Store alias
    # stub (it prints "Python was not found" and opens the Store instead of running).
    if ($script:PythonExe) { return $script:PythonExe }
    foreach ($cmd in @("python3", "python")) {
        try {
            $out = & $cmd --version 2>&1
            if ($LASTEXITCODE -eq 0 -and $out -match "Python 3\.(\d+)") {
                $script:PythonExe = $cmd
                return $cmd
            }
        } catch {}
    }
    $direct = "$env:LOCALAPPDATA\Programs\Python\Python311\python.exe"
    if (Test-Path $direct) { $script:PythonExe = $direct; return $direct }
    return "python"
}

function Get-VenvPython {
    # Path to the venv interpreter (Windows layout: venv\Scripts\python.exe).
    return "$VENV_DIR\Scripts\python.exe"
}

function Resolve-RunPython {
    # The interpreter used to install deps, check deps, and launch the server: the
    # venv python when it exists (issue #29 — install and launch must resolve the
    # SAME interpreter), otherwise the system python as a safe fallback.
    $venvPy = Get-VenvPython
    if (Test-Path $venvPy) { return $venvPy }
    return (Resolve-PythonExe)
}

function Test-PipWorks {
    param([string]$Py)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $Py -m pip --version 2>&1 | Out-Null
        return ($LASTEXITCODE -eq 0)
    } catch {
        return $false
    } finally {
        $ErrorActionPreference = $prev
    }
}

function Ensure-Pip {
    # A found Python is NOT guaranteed to have pip. Corp-managed images and
    # stripped/partial installs ship a working python.exe with no pip module —
    # seen in the wild on a fresh Windows 11 machine: every pip call printed
    # "No module named pip", then the server died at `import requests` behind a
    # dead localhost:7071 browser tab. Bootstrap order: ensurepip (stdlib,
    # works offline, restores the pip bundled with Python) -> get-pip.py (network).
    # Returns $true only when `python -m pip` actually works.
    $py = Resolve-PythonExe
    if (Test-PipWorks $py) { return $true }

    Write-Host "  [..] Python has no pip — bootstrapping via ensurepip..." -ForegroundColor Yellow
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        # Write-Host, not bare pipeline output: Ensure-Pip's return value is its
        # pipeline — stray tool output here would corrupt the caller's boolean.
        & $py -m ensurepip --upgrade --default-pip 2>&1 | ForEach-Object { Write-Host "$_" }
    } catch {
    } finally {
        $ErrorActionPreference = $prev
    }
    if (Test-PipWorks $py) {
        Write-Host "  [OK] pip bootstrapped via ensurepip" -ForegroundColor Green
        return $true
    }

    Write-Host "  [..] ensurepip unavailable — fetching get-pip.py..." -ForegroundColor Yellow
    $getPip = Join-Path $env:TEMP "rapp-get-pip.py"
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        Invoke-WebRequest -Uri "https://bootstrap.pypa.io/get-pip.py" -OutFile $getPip -UseBasicParsing -TimeoutSec 120
        & $py $getPip 2>&1 | ForEach-Object { Write-Host "$_" }
    } catch {
    } finally {
        $ErrorActionPreference = $prev
        Remove-Item $getPip -Force -ErrorAction SilentlyContinue
    }
    if (Test-PipWorks $py) {
        Write-Host "  [OK] pip bootstrapped via get-pip.py" -ForegroundColor Green
        return $true
    }

    Write-Host "  [X] Python at '$py' has no pip and it could not be bootstrapped." -ForegroundColor Red
    Write-Host "      Fix it manually, then re-run this installer:" -ForegroundColor Yellow
    Write-Host "        `"$py`" -m ensurepip --upgrade --default-pip" -ForegroundColor Cyan
    Write-Host "      Or reinstall Python from https://python.org with 'pip' checked." -ForegroundColor Yellow
    return $false
}

function Setup-Venv {
    # Create ~/.brainstem/venv so dependencies are isolated from system/user Python
    # and the launcher always resolves the SAME interpreter that install used
    # (issue #29). Idempotent: a healthy existing venv is reused; a broken one is
    # recreated. Mirrors install.sh's setup_venv.
    $venvPy = Get-VenvPython
    if (Test-Path $venvPy) {
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        & $venvPy -c "import sys" 2>&1 | Out-Null
        $ok = ($LASTEXITCODE -eq 0)
        $ErrorActionPreference = $prev
        if ($ok) {
            Write-Host "  [OK] Virtual environment OK" -ForegroundColor Green
            return
        }
        Write-Host "  [..] Virtual environment broken — recreating..." -ForegroundColor Yellow
        Remove-Item -Recurse -Force $VENV_DIR -ErrorAction SilentlyContinue
    }

    $sysPy = Resolve-PythonExe
    Write-Host "  Creating virtual environment..."
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & $sysPy -m venv $VENV_DIR 2>&1 | Out-Null
    if (-not (Test-Path (Get-VenvPython))) {
        # Some minimal Python installs need ensurepip primed before venv works.
        & $sysPy -m ensurepip --upgrade 2>&1 | Out-Null
        & $sysPy -m venv $VENV_DIR 2>&1 | Out-Null
    }
    $ErrorActionPreference = $prev

    if (-not (Test-Path (Get-VenvPython))) {
        Write-Host "  [X] Failed to create virtual environment at $VENV_DIR" -ForegroundColor Red
        throw "venv creation failed"
    }

    # Upgrade pip inside the venv (best-effort; venv already ships pip).
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & (Get-VenvPython) -m pip install --upgrade pip 2>&1 | Out-Null
    $ErrorActionPreference = $prev
    Write-Host "  [OK] Virtual environment ready" -ForegroundColor Green
}

function Check-Prerequisites {
    Write-Host "Checking prerequisites..."

    # winget (ships with Windows 11)
    try {
        winget --version 2>&1 | Out-Null
    } catch {
        Write-Host "  [X] winget not found — this installer requires Windows 10 1709+ or Windows 11" -ForegroundColor Red
        throw "winget not found"
    }

    # Git
    $gitOk = $false
    try {
        $gitVersion = git --version 2>&1
        if ($LASTEXITCODE -eq 0) {
            Write-Host "  [OK] $gitVersion" -ForegroundColor Green
            $gitOk = $true
        }
    } catch {}
    if (-not $gitOk) {
        Install-WithWinget "Git.Git" "Git"
        try {
            git --version 2>&1 | Out-Null
            Write-Host "  [OK] Git installed" -ForegroundColor Green
        } catch {
            Write-Host "  [X] Git install failed — install manually from https://git-scm.com" -ForegroundColor Red
            throw "Git install failed"
        }
    }

    # Python 3.11+
    $pythonOk = $false
    $pythonCmd = $null

    # Try multiple python command names (python3 first on some systems, then python)
    foreach ($cmd in @("python3", "python")) {
        try {
            $out = & $cmd --version 2>&1
            if ($LASTEXITCODE -eq 0 -and $out -match "Python 3\.(\d+)") {
                $minor = [int]$Matches[1]
                if ($minor -ge 11) {
                    Write-Host "  [OK] $out" -ForegroundColor Green
                    $pythonOk = $true
                    $pythonCmd = $cmd
                    break
                }
            }
        } catch {}
    }

    if (-not $pythonOk) {
        # Disable Windows App Execution Aliases that shadow real python
        # These stubs print "Python was not found" and prevent detection
        $aliasDir = "$env:LOCALAPPDATA\Microsoft\WindowsApps"
        foreach ($stub in @("python.exe", "python3.exe")) {
            $stubPath = Join-Path $aliasDir $stub
            if (Test-Path $stubPath) {
                try {
                    $target = (Get-Item $stubPath).Target
                    if (-not $target) {
                        # It's an App Execution Alias stub — rename it out of the way
                        Rename-Item $stubPath "$stub.disabled" -ErrorAction SilentlyContinue
                        Write-Host "  [..] Disabled Windows Store python stub" -ForegroundColor Yellow
                    }
                } catch {}
            }
        }

        Install-WithWinget "Python.Python.3.11" "Python 3.11"

        # winget installs to a known path — add it explicitly
        $pyBase = "$env:LOCALAPPDATA\Programs\Python\Python311"
        if (Test-Path $pyBase) {
            $env:Path = "$pyBase;$pyBase\Scripts;$env:Path"
        }
        # Also refresh from registry
        $env:Path = [System.Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path", "User")

        # Verify the REAL python is now reachable
        $pythonOk = $false
        foreach ($cmd in @("python3", "python")) {
            try {
                $out = & $cmd --version 2>&1
                if ($LASTEXITCODE -eq 0 -and $out -match "Python 3\.(\d+)") {
                    Write-Host "  [OK] $out installed" -ForegroundColor Green
                    $pythonOk = $true
                    $pythonCmd = $cmd
                    break
                }
            } catch {}
        }

        # Last resort: try the known install path directly
        if (-not $pythonOk) {
            $directPy = "$env:LOCALAPPDATA\Programs\Python\Python311\python.exe"
            if (Test-Path $directPy) {
                $out = & $directPy --version 2>&1
                if ($LASTEXITCODE -eq 0) {
                    Write-Host "  [OK] $out installed (direct path)" -ForegroundColor Green
                    $pythonOk = $true
                    $pythonCmd = $directPy
                }
            }
        }

        if (-not $pythonOk) {
            Write-Host "  [X] Python install failed — install from https://python.org" -ForegroundColor Red
            Write-Host "      Make sure to check 'Add Python to PATH' during install" -ForegroundColor Yellow
            throw "Python 3.11+ install failed"
        }
    }

    # Store the working python command for later use
    $script:PythonExe = $pythonCmd

    # GitHub CLI (optional but recommended)
    try {
        gh --version 2>&1 | Out-Null
        Write-Host "  [OK] GitHub CLI installed" -ForegroundColor Green
    } catch {
        Write-Host "  [..] Installing GitHub CLI..." -ForegroundColor Yellow
        Install-WithWinget "GitHub.cli" "GitHub CLI"
        try {
            gh --version 2>&1 | Out-Null
            Write-Host "  [OK] GitHub CLI installed" -ForegroundColor Green
        } catch {
            Write-Host "  [!] GitHub CLI not installed (optional — you can authenticate later)" -ForegroundColor Yellow
        }
    }
}

# ── soul refresh on upgrade (issue #40) ──────────────────────────────────────────
# Normalized SHA-256 of a soul.md, computed IDENTICALLY to rapp_brainstem/tests/soul_hash.py
# so the shipped soul_defaults.sha256 manifest works for both installers. Normalize:
# strip a UTF-8 BOM, CRLF->LF, strip trailing space/tab per line, exactly one trailing
# newline; then Get-FileHash a UTF-8 (no BOM) temp copy. Returns lowercase hex, or $null
# if the file cannot be read/decoded (the caller then preserves the soul untouched).
function Get-NormalizedSoulHash {
    param([string]$Path)
    try {
        # ReadAllText(UTF8) auto-detects and strips a UTF-8 BOM, matching soul_hash.py.
        $text = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    } catch { return $null }
    $text = $text.Replace("`r`n", "`n").Replace("`r", "`n")
    $lines = $text.Split([char]10)
    for ($i = 0; $i -lt $lines.Length; $i++) {
        $lines[$i] = $lines[$i].TrimEnd([char]32, [char]9)
    }
    $text = [string]::Join([string][char]10, $lines).TrimEnd([char]10) + [string][char]10
    $tmp = [System.IO.Path]::GetTempFileName()
    try {
        [System.IO.File]::WriteAllText($tmp, $text, (New-Object System.Text.UTF8Encoding($false)))
        return (Get-FileHash -Path $tmp -Algorithm SHA256).Hash.ToLower()
    } catch {
        return $null
    } finally {
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
}

# True if $Hash is the first token of some non-comment line in the manifest.
function Test-SoulHashInManifest {
    param([string]$Hash, [string]$ManifestPath)
    if (-not $Hash) { return $false }
    if (-not (Test-Path $ManifestPath)) { return $false }
    foreach ($line in [System.IO.File]::ReadAllLines($ManifestPath)) {
        $trimmed = $line.Trim()
        if ($trimmed -eq "" -or $trimmed.StartsWith("#")) { continue }
        if (($trimmed -split '\s+')[0].ToLower() -eq $Hash.ToLower()) { return $true }
    }
    return $false
}

function Resolve-PinnedTag {
    # Resolve a --version pin against every tag form we ship: the documented v0.6.14
    # UX, a bare 0.6.14, and the actual release tag brainstem-v0.6.14. Returns the
    # matching git ref, or $null. Assumes the current directory is the repo.
    param([string]$Pin)
    $bare = $Pin -replace '^v', ''
    foreach ($cand in @($Pin, "v$bare", "brainstem-$bare", "brainstem-v$bare")) {
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        git rev-parse $cand 2>&1 | Out-Null
        $ok = ($LASTEXITCODE -eq 0)
        $ErrorActionPreference = $prev
        if ($ok) { return $cand }
    }
    return $null
}

# Update the checkout from $OldHead to $Target by a pure fast-forward. Never
# `git pull` (it obeys pull.rebase), never a reset to the target, so no commit of
# the user's is ever dropped. Tracked edits are stashed only if there are any and
# given back afterwards. On any failure the tree is put back exactly (HEAD, branch,
# tracked status, stash) and checked before "Nothing was changed" is printed; if it
# cannot be put back, that is said instead. Sets $script:NewHead and, on failure,
# $script:UpdateFailed. Returns $true only when HEAD is now $Target.
function Update-ToTarget {
    param([string]$OldHead, [string]$Target, [string]$LocalVer, [bool]$Repaired)
    $script:NewHead = $OldHead
    $src = "$BRAINSTEM_HOME\src"
    $failed = $false
    $reason = ""
    $stashed = $false
    $stashBefore = ""
    $stashAfter = ""
    $mainTouched = $false
    $oldMain = ""

    $oldSymref = Get-GitValue @("symbolic-ref", "-q", "HEAD")
    $startMain = Get-GitValue @("rev-parse", "--verify", "--quiet", "refs/heads/main")
    $stashBefore = Get-GitValue @("rev-parse", "--verify", "--quiet", "refs/stash")
    $st = Invoke-GitOut @("status", "--porcelain", "--untracked-files=no")
    if (-not $st.Ok) {
        $script:UpdateFailed = $true
        Write-Host "  [X] Update failed: git status failed" -ForegroundColor Red
        Write-Host "      Nothing was changed - keeping your current install (v$LocalVer, $(Get-ShortSha $OldHead))." -ForegroundColor Red
        return $false
    }
    $beforeStatus = $st.Text

    # 1. Set tracked edits aside, only if there are any.
    if ($beforeStatus) {
        $r = Invoke-Git @("stash", "--quiet")
        if (-not $r.Ok) {
            $failed = $true
            $reason = Get-GitErrorReason $r.Lines
            if (-not $reason) { $reason = "git stash failed" }
        }
        $stashAfter = Get-GitValue @("rev-parse", "--verify", "--quiet", "refs/stash")
        if ($stashAfter -and ($stashAfter -ne $stashBefore)) {
            $stashed = $true
        } elseif (-not $failed) {
            $failed = $true
            $reason = "git stash did not save your edits"
        }
    }

    # 1b. A file of the user's own (untracked or ignored) at a path the target adds
    #     (say an agent of theirs with the name of one this release now ships)
    #     would make git refuse the update on every run. Set each one aside,
    #     outside src; it is put back afterwards, whatever happens.
    #     On a case-insensitive filesystem (core.ignorecase: NTFS, macOS) a path the
    #     target adds can be a file git tracks under another case, a case-only
    #     rename. That is git's to handle, never set aside as the user's, so any
    #     path tracked at OldHead (ignoring case there) is skipped.
    $added = @()
    $moved = @()
    $aside = ""
    $mergeRan = $false
    $ignoreCase = $false
    $trackedOld = @{}
    if (-not $failed) {
        $d = Invoke-GitOut @("-c", "core.quotepath=off", "diff", "--name-only", "--no-renames", "--diff-filter=A", $OldHead, $Target)
        if ($d.Ok) {
            $added = @($d.Text -split "`n" | Where-Object { $_ })
        } else {
            $failed = $true
            $reason = "git diff failed"
        }
    }
    if ((-not $failed) -and ($added.Count -gt 0) -and ((Get-GitValue @("config", "--bool", "core.ignorecase")) -eq "true")) {
        $ignoreCase = $true
        $t = Invoke-GitOut @("-c", "core.quotepath=off", "ls-tree", "-r", "--name-only", $OldHead)
        if ($t.Ok) {
            foreach ($n in ($t.Text -split "`n")) { if ($n) { $trackedOld[$n.ToLowerInvariant()] = $true } }
        } else {
            $failed = $true
            $reason = "git ls-tree failed"
        }
    }
    if (-not $failed) {
        foreach ($p in $added) {
            $full = Join-Path $src $p
            if (-not (Test-Path -LiteralPath $full)) { continue }
            if ($ignoreCase -and $trackedOld.ContainsKey($p.ToLowerInvariant())) { continue }
            try {
                if (-not $aside) {
                    $aside = Join-Path $env:TEMP ("brainstem-aside-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
                    New-Item -ItemType Directory -Force -Path $aside -ErrorAction Stop | Out-Null
                }
                $dest = Join-Path $aside $p
                New-Item -ItemType Directory -Force -Path (Split-Path -Parent $dest) -ErrorAction Stop | Out-Null
                Move-Item -LiteralPath $full -Destination $dest -Force -ErrorAction Stop
                $moved += $p
            } catch {
                $failed = $true
                $reason = "could not set your own $p aside ($($_.Exception.Message))"
                break
            }
        }
    }

    # 2. Fast-forward. On a branch: merge --ff-only. On a detached HEAD (a formerly
    #    pinned install): land on main, unless a local main has commits of its own,
    #    which stays untouched while HEAD moves to the target.
    if (-not $failed) {
        $mergeRan = $true
        if ($oldSymref) {
            $r = Invoke-Git @("merge", "--ff-only", "--quiet", $Target)
        } else {
            $oldMain = Get-GitValue @("rev-parse", "--verify", "--quiet", "refs/heads/main")
            $mainIsBehind = $true
            if ($oldMain) { $mainIsBehind = (Invoke-Git @("merge-base", "--is-ancestor", $oldMain, $Target)).Ok }
            if ($mainIsBehind) {
                $mainTouched = $true
                $r = Invoke-Git @("checkout", "-q", "-B", "main", $Target)
            } else {
                $r = Invoke-Git @("checkout", "-q", "--detach", $Target)
            }
        }
        if (-not $r.Ok) {
            $failed = $true
            $reason = Get-GitErrorReason $r.Lines
            if (-not $reason) { $reason = "git could not fast-forward the checkout" }
        }
    }

    $script:NewHead = Get-GitValue @("rev-parse", "--verify", "--quiet", "HEAD")
    if ((-not $failed) -and ($script:NewHead -ne $Target)) {
        $failed = $true
        $reason = "HEAD is $(Get-ShortSha $script:NewHead) but origin/main is $(Get-ShortSha $Target)"
    }

    if (-not $failed) {
        Write-Host "  [OK] Framework updated" -ForegroundColor Green
        # 3. Give the tracked edits back.
        if ($stashed) {
            $r = Invoke-Git @("stash", "pop", "--quiet")
            if (-not $r.Ok) {
                # The stash entry is kept when a pop fails. Put the tree back to the
                # updated commit so it runs, and say where the edits are.
                $cleaned = $false
                $stashNow = Get-GitValue @("rev-parse", "--verify", "--quiet", "refs/stash")
                if ($stashNow -eq $stashAfter) {
                    $cleaned = (Invoke-Git @("reset", "--quiet", "--hard", "HEAD")).Ok
                }
                if ($cleaned) {
                    Write-Host "  [!] Your edits to tracked files clash with this update, so none of them was re-applied: this release's copies are used." -ForegroundColor Yellow
                    Write-Host "      All of them are saved in git stash (in $src run: git stash list); your soul, .env and custom agents are restored below." -ForegroundColor Yellow
                } else {
                    Write-Host "  [!] Re-applying your edits to tracked files failed part-way." -ForegroundColor Yellow
                    Write-Host "      Check them in $src with: git status, and git stash list" -ForegroundColor Yellow
                }
            }
        }
        # 4. Put the user's own files back over the copies this release ships:
        #    their bytes win, as they did before the update; git keeps the release's.
        if ($moved.Count -gt 0) {
            $kept = @()
            $lost = @()
            foreach ($p in $moved) {
                $full = Join-Path $src $p
                try {
                    if (Test-Path -LiteralPath $full) { Remove-Item -LiteralPath $full -Recurse -Force -ErrorAction Stop }
                    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) -ErrorAction Stop | Out-Null
                    Move-Item -LiteralPath (Join-Path $aside $p) -Destination $full -Force -ErrorAction Stop
                    $kept += $p
                } catch {
                    $lost += $p
                }
            }
            if ($kept.Count -gt 0) {
                Write-Host "  [OK] Kept your own $($kept -join ' ') in place of the copy this release ships; the release's copy is in git (in $src run: git checkout -- $($kept -join ' '))" -ForegroundColor Green
            }
            if ($lost.Count -gt 0) {
                Write-Host "  [!] Could not put back your own $($lost -join ' '); it is in $aside" -ForegroundColor Yellow
            } else {
                Remove-Item -LiteralPath $aside -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        return $true
    }

    # 5. Failure: put everything back exactly as it was.
    #    A restore command that fails is not the verdict: the check below compares
    #    HEAD, branch, main, tracked status and stash with how they were before,
    #    and decides. Only what that check cannot see (the user's own files set
    #    aside, files this update wrote at new paths) counts on its own.
    $script:UpdateFailed = $true
    Write-Host "  [X] Update failed: $reason" -ForegroundColor Red
    $unseenOk = $true
    $resetOk = $true
    if (-not $oldSymref) {
        Invoke-Git @("update-ref", "--no-deref", "HEAD", $OldHead) | Out-Null
        if ($mainTouched) {
            if ($oldMain) {
                Invoke-Git @("update-ref", "refs/heads/main", $oldMain) | Out-Null
            } elseif (Get-GitValue @("rev-parse", "--verify", "--quiet", "refs/heads/main")) {
                Invoke-Git @("update-ref", "-d", "refs/heads/main") | Out-Null
            }
        }
    }
    # A hard reset is safe only while the tracked edits are in the stash (or there
    # were none). If the stash itself saved nothing, git never touched the tree.
    if ($stashed -or (-not $beforeStatus)) {
        if (-not (Invoke-Git @("reset", "--quiet", "--hard", $OldHead)).Ok) { $resetOk = $false }
    }
    # The edits go back only onto a tree that was reset.
    if ($resetOk -and $stashed) {
        Invoke-Git @("stash", "pop", "--index", "--quiet") | Out-Null
    }
    # Files the failed update wrote at paths it adds are not in OldHead, so the
    # reset leaves them; nothing was there before (a file of the user's there was
    # set aside), so remove them. Then put the user's own files back.
    if ($mergeRan) {
        foreach ($p in $added) {
            $full = Join-Path $src $p
            if (-not (Test-Path -LiteralPath $full)) { continue }
            if ((Invoke-Git @("ls-files", "--error-unmatch", $p)).Ok) { continue }
            if ($ignoreCase -and $trackedOld.ContainsKey($p.ToLowerInvariant())) { continue }
            try { Remove-Item -LiteralPath $full -Recurse -Force -ErrorAction Stop } catch { $unseenOk = $false }
        }
    }
    $backFailed = $false
    foreach ($p in $moved) {
        $full = Join-Path $src $p
        try {
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $full) -ErrorAction Stop | Out-Null
            Move-Item -LiteralPath (Join-Path $aside $p) -Destination $full -Force -ErrorAction Stop
        } catch {
            $backFailed = $true
            $unseenOk = $false
        }
        if (-not (Test-Path -LiteralPath $full)) { $unseenOk = $false }
    }
    if ($aside -and (-not $backFailed)) { Remove-Item -LiteralPath $aside -Recurse -Force -ErrorAction SilentlyContinue }

    # Check it, rather than assume it. This decides the verdict for git's state.
    $restored = $true
    $nowHead = Get-GitValue @("rev-parse", "--verify", "--quiet", "HEAD")
    $nowSymref = Get-GitValue @("symbolic-ref", "-q", "HEAD")
    $nowSt = Invoke-GitOut @("status", "--porcelain", "--untracked-files=no")
    $nowStash = Get-GitValue @("rev-parse", "--verify", "--quiet", "refs/stash")
    $nowMain = Get-GitValue @("rev-parse", "--verify", "--quiet", "refs/heads/main")
    if ($nowHead -ne $OldHead) { $restored = $false }
    if ($nowSymref -ne $oldSymref) { $restored = $false }
    if ($nowMain -ne $startMain) { $restored = $false }
    if ((-not $nowSt.Ok) -or ($nowSt.Text -cne $beforeStatus)) { $restored = $false }
    if ($nowStash -ne $stashBefore) { $restored = $false }
    if (-not $unseenOk) { $restored = $false }
    $script:NewHead = $nowHead

    if ($restored) {
        if ($Repaired) {
            Write-Host "      Nothing else was changed - keeping your current install (v$LocalVer, $(Get-ShortSha $OldHead))." -ForegroundColor Red
        } else {
            Write-Host "      Nothing was changed - keeping your current install (v$LocalVer, $(Get-ShortSha $OldHead))." -ForegroundColor Red
        }
    } else {
        $where = $nowSymref -replace '^refs/heads/', ''
        if (-not $where) { $where = "detached" }
        Write-Host "      It could not be put back exactly as it was: $src is at $(Get-ShortSha $nowHead) ($where), and its files may be a mix of the two versions." -ForegroundColor Red
        if ($stashed -and ($nowStash -eq $stashAfter)) {
            Write-Host "      Your edits to tracked files are saved in git stash (in $src run: git stash list)." -ForegroundColor Red
        }
        if ($backFailed) {
            Write-Host "      Your own files that were set aside are in $aside." -ForegroundColor Red
        }
        Write-Host "      See it with: git status (in $src)" -ForegroundColor Red
    }
    Write-GitLockReason
    return $false
}

# When git's index lock is there, say why the update failed in plain words:
# another git program is running, or one stopped and left its lock behind.
# The lock is never removed here; whether a git program is running is the
# user's to check.
function Write-GitLockReason {
    $src = "$BRAINSTEM_HOME\src"
    $lock = Get-GitValue @("rev-parse", "--git-path", "index.lock")
    if (-not $lock) { $lock = ".git/index.lock" }
    if (-not [System.IO.Path]::IsPathRooted($lock)) { $lock = Join-Path $src $lock }
    if (-not (Test-Path -LiteralPath $lock)) { return }
    Write-Host "  [!] Why: git's lock file is there: $lock" -ForegroundColor Yellow
    Write-Host "      It is left behind when a git program stops part-way. If no git program is running, it can be removed (Remove-Item `"$lock`") and the installer run again." -ForegroundColor Yellow
}

function Install-Brainstem {
    Write-Host ""
    Write-Host "Installing RAPP Brainstem..."

    if (-not (Test-Path $BRAINSTEM_HOME)) {
        New-Item -ItemType Directory -Force -Path $BRAINSTEM_HOME | Out-Null
    }

    if (Test-Path "$BRAINSTEM_HOME\src\.git") {
        # Smart update — preserve soul, agents, config
        $VerFile = "$BRAINSTEM_HOME\src\rapp_brainstem\VERSION"
        $LocalVer = Read-VersionFile $VerFile
        if ($LocalVer -eq "?") { $LocalVer = "0.0.0" }
        $needsUpdate = $false
        # Unpinned installs are decided by COMMIT: HEAD against origin/main.
        $OldHead = ""
        if ($PIN_VERSION) {
            $RemoteVer = ($PIN_VERSION -replace '^v', '')
            Write-Host "  Local:  v$LocalVer"
            Write-Host "  Target: v$RemoteVer (pinned)"
            if ($LocalVer -eq $RemoteVer) {
                Write-Host "  [OK] Already up to date (v$LocalVer)" -ForegroundColor Green
            } else {
                $needsUpdate = $true
            }
        } else {
            $LocalVer = Read-VersionFile $VerFile
            $OldHead = Get-GitValue @("rev-parse", "--verify", "--quiet", "HEAD")
            # Check-ForUpgrade normally fetched already; fetch here if it did not.
            $haveTarget = $true
            if (-not $script:UpdateTarget) { $haveTarget = Get-OriginMain }
            if (-not $haveTarget) {
                Write-Host "  [X] Could not check for updates: $($script:UpdateError)" -ForegroundColor Red
                Write-Host "      Nothing was changed - keeping your current install (v$LocalVer, $(Get-ShortSha $OldHead))." -ForegroundColor Red
                $script:UpdateFailed = $true
            } else {
                $RemoteVer = Get-GitValue @("show", "$($script:UpdateTarget):rapp_brainstem/VERSION")
                if (-not $RemoteVer) { $RemoteVer = "?" }
                Write-Host "  Local:  v$LocalVer ($(Get-ShortSha $OldHead))"
                Write-Host "  Remote: v$RemoteVer ($(Get-ShortSha $script:UpdateTarget), origin/main)"
                # Only an install strictly behind origin/main is updated (or, on the
                # same commit, repaired when its VERSION file is missing).
                $relation = Get-UpdateRelation $OldHead $script:UpdateTarget
                if (($relation -eq "same") -and (Test-Path $VerFile)) {
                    Write-Host "  [OK] Already up to date (v$LocalVer, $(Get-ShortSha $OldHead))" -ForegroundColor Green
                } elseif (($relation -eq "same") -or ($relation -eq "behind")) {
                    $needsUpdate = $true
                } else {
                    Write-NotUpdated $relation $LocalVer $OldHead
                    $script:UpdateSkipped = $true
                }
            }
        }

        if ($needsUpdate) {
            Write-Host "  Upgrading v$LocalVer -> v$RemoteVer..."
            $Backup = "$env:TEMP\brainstem-upgrade-$(Get-Random)"
            New-Item -ItemType Directory -Force -Path $Backup | Out-Null

            # Backup user files
            $AgentsDir = "$BRAINSTEM_HOME\src\rapp_brainstem\agents"
            $SoulFile = "$BRAINSTEM_HOME\src\rapp_brainstem\soul.md"
            $EnvFile = "$BRAINSTEM_HOME\src\rapp_brainstem\.env"
            if (Test-Path $SoulFile) { Copy-Item $SoulFile "$Backup\soul.md" }
            if (Test-Path $EnvFile) { Copy-Item $EnvFile "$Backup\.env" }
            if (Test-Path $AgentsDir) { Copy-Item "$AgentsDir\*.py" "$Backup\" -ErrorAction SilentlyContinue }
            Write-Host "  [OK] Backed up soul, agents, config" -ForegroundColor Green

            # Move to the target: the pinned tag, or (unpinned) THIS installer's main by a
            # pure fast-forward (Update-ToTarget). Origin is pointed at $REPO_URL, as
            # Get-OriginMain does. User files (soul, agents, .env) were backed up above
            # and are restored below; tokens and .brainstem_data are gitignored.
            Push-Location "$BRAINSTEM_HOME\src"
            $prevEAP = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            git remote set-url origin $REPO_URL 2>&1 | Out-Null
            $TagRef = $null
            if ($PIN_VERSION) {
                # Pin/RC-test: fetch tags and check out the requested release tag
                # (accepts v0.6.14 / 0.6.14 / brainstem-v0.6.14 forms like install.sh).
                git stash 2>&1 | Out-Null
                git fetch --tags --quiet origin 2>&1 | Out-Null
                $TagRef = Resolve-PinnedTag $PIN_VERSION
                $pullOk = $false
                if ($TagRef) {
                    git checkout --quiet $TagRef 2>&1 | Out-Null
                    $pullOk = ($LASTEXITCODE -eq 0)
                } else {
                    Write-Host "  [X] Version $PIN_VERSION not found. Available versions:" -ForegroundColor Red
                    git tag -l 'brainstem-v*' 'v*' 2>&1 | Sort-Object | ForEach-Object { Write-Host "    $_" }
                }
            } else {
                # A missing VERSION file is restored from the current commit first,
                # so the stash never carries its deletion. (No "--" before the path:
                # git resolves it in HEAD, and PowerShell need not pass a bare "--".)
                $versionRepaired = $false
                if (-not (Test-Path $VerFile)) {
                    $restoredVersion = $false
                    if ((Invoke-Git @("cat-file", "-e", "HEAD:rapp_brainstem/VERSION")).Ok) {
                        if ((Invoke-Git @("checkout", "--quiet", "HEAD", "rapp_brainstem/VERSION")).Ok) {
                            $restoredVersion = (Test-Path $VerFile)
                        }
                    }
                    if ($restoredVersion) {
                        $versionRepaired = $true
                        $LocalVer = Read-VersionFile $VerFile
                        Write-Host "  [OK] Restored the missing rapp_brainstem/VERSION from $(Get-ShortSha $OldHead) (v$LocalVer)" -ForegroundColor Green
                    } elseif ($OldHead -eq $script:UpdateTarget) {
                        $script:UpdateFailed = $true
                        Write-Host "  [X] Update failed: could not restore the missing rapp_brainstem/VERSION from $(Get-ShortSha $OldHead)" -ForegroundColor Red
                    } else {
                        Write-Host "  [!] Could not restore the missing rapp_brainstem/VERSION from $(Get-ShortSha $OldHead); updating anyway" -ForegroundColor Yellow
                    }
                }
                if ($OldHead -eq $script:UpdateTarget) {
                    $script:NewHead = $OldHead
                    $pullOk = $versionRepaired
                } else {
                    $pullOk = Update-ToTarget -OldHead $OldHead -Target $script:UpdateTarget -LocalVer $LocalVer -Repaired $versionRepaired
                }
            }
            $ErrorActionPreference = $prevEAP
            Pop-Location
            if ($PIN_VERSION -and -not $TagRef) {
                throw "pinned version $PIN_VERSION not found"
            }
            # Unpinned: Update-ToTarget has already reported what happened.
            if ($pullOk) {
                if ($PIN_VERSION) {
                    Write-Host "  [OK] Checked out $TagRef" -ForegroundColor Green
                }
            } elseif ($PIN_VERSION) {
                Write-Host "  [!] Update download failed — keeping existing files (v$LocalVer)" -ForegroundColor Yellow
            }

            # Restore user files.
            # soul.md: refresh it only when the pre-upgrade file was an unmodified
            # historical default (issue #40) — its normalized hash is in the manifest
            # AND the new default differs; then back the old one up to soul.md.bak-<date>.
            # Otherwise (any customization, or anything we cannot hash) preserve it
            # byte-for-byte. Fail-safe: preserve, never clobber.
            if (Test-Path "$Backup\soul.md") {
                $soulRefreshed = $false
                if ($pullOk) {
                    $Manifest = "$BRAINSTEM_HOME\src\rapp_brainstem\tests\soul_defaults.sha256"
                    $OldHash = Get-NormalizedSoulHash "$Backup\soul.md"
                    $NewHash = Get-NormalizedSoulHash $SoulFile
                    if ($OldHash -and $NewHash -and ($OldHash -ne $NewHash) -and (Test-SoulHashInManifest $OldHash $Manifest)) {
                        $Bak = "$BRAINSTEM_HOME\src\rapp_brainstem\soul.md.bak-$(Get-Date -Format 'yyyyMMdd')"
                        # Don't clobber an earlier same-day backup (a second refresh on the same date).
                        if (Test-Path $Bak) {
                            $bn = 1
                            while (Test-Path "$Bak-$bn") { $bn++ }
                            $Bak = "$Bak-$bn"
                        }
                        Copy-Item "$Backup\soul.md" $Bak
                        Write-Host "  [OK] Refreshed default soul (yours was an unmodified default); backup at $Bak" -ForegroundColor Green
                        $soulRefreshed = $true
                    }
                }
                if (-not $soulRefreshed) { Copy-Item "$Backup\soul.md" $SoulFile -Force }
            }
            if (Test-Path "$Backup\.env") { Copy-Item "$Backup\.env" $EnvFile -Force }
            # Only restore genuinely user-added agents. Compute the set the repo now
            # ships from the fresh checkout and skip-restore anything in it — otherwise
            # bundled agents (context_memory, manage_memory, hacker_news) get reverted
            # to the backed-up copies on every upgrade (issue #2).
            $Shipped = @()
            if (Test-Path $AgentsDir) {
                $Shipped = @(Get-ChildItem "$AgentsDir\*.py" -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
            }
            Get-ChildItem "$Backup\*.py" -ErrorAction SilentlyContinue | ForEach-Object {
                if (($_.Name -notin @("basic_agent.py", "__init__.py")) -and ($_.Name -notin $Shipped)) {
                    Copy-Item $_.FullName "$AgentsDir\$($_.Name)" -Force
                }
            }
            Remove-Item -Recurse -Force $Backup -ErrorAction SilentlyContinue
            # Report the version actually on disk after the pull, not the remote string —
            # if the pull failed the banner must not claim a successful upgrade.
            $NewVer = Read-VersionFile $VerFile
            if ($pullOk -and -not $PIN_VERSION) {
                if ($script:NewHead -ne $script:UpdateTarget) {
                    # Never claim an update that did not land.
                } elseif ($script:NewHead -eq $OldHead) {
                    Write-Host "  [OK] Install repaired: v$NewVer ($(Get-ShortSha $script:NewHead))" -ForegroundColor Green
                } else {
                    Write-Host "  [OK] Upgrade complete: v$LocalVer ($(Get-ShortSha $OldHead)) -> v$NewVer ($(Get-ShortSha $script:NewHead))" -ForegroundColor Green
                }
            } elseif ($pullOk -and $NewVer -ne $LocalVer) {
                Write-Host "  [OK] Upgrade complete: v$LocalVer -> v$NewVer" -ForegroundColor Green
            } elseif ($pullOk) {
                Write-Host "  [OK] Already at the latest framework (v$NewVer)" -ForegroundColor Green
            }
        }
    } else {
        # A broken prior install (src present but .git gone) may still hold the user's
        # soul, .env, custom agents, and memories — none of which are in git. Preserve
        # them before wiping so a re-run can't silently destroy the user's work
        # (issue #21). The common case (no existing src) skips all of this.
        $FreshBackup = $null
        $srcRapp = "$BRAINSTEM_HOME\src\rapp_brainstem"
        if (Test-Path $srcRapp) {
            $FreshBackup = "$env:TEMP\brainstem-fresh-$(Get-Random)"
            New-Item -ItemType Directory -Force -Path "$FreshBackup\agents" | Out-Null
            if (Test-Path "$srcRapp\soul.md") { Copy-Item "$srcRapp\soul.md" "$FreshBackup\soul.md" -Force -ErrorAction SilentlyContinue }
            if (Test-Path "$srcRapp\.env") { Copy-Item "$srcRapp\.env" "$FreshBackup\.env" -Force -ErrorAction SilentlyContinue }
            if (Test-Path "$srcRapp\agents") { Copy-Item "$srcRapp\agents\*.py" "$FreshBackup\agents\" -Force -ErrorAction SilentlyContinue }
            if (Test-Path "$srcRapp\.brainstem_data") { Copy-Item "$srcRapp\.brainstem_data" "$FreshBackup\.brainstem_data" -Recurse -Force -ErrorAction SilentlyContinue }
        }

        if (Test-Path "$BRAINSTEM_HOME\src") {
            Remove-Item -Recurse -Force "$BRAINSTEM_HOME\src" -ErrorAction SilentlyContinue
        }
        Write-Host "  Cloning repository..."
        git clone --quiet $REPO_URL "$BRAINSTEM_HOME\src" 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Host "  [X] Failed to clone repository" -ForegroundColor Red
            throw "git clone failed"
        }

        if ($PIN_VERSION) {
            # Pin/RC-test: check out the requested release tag after cloning
            # (accepts v0.6.14 / 0.6.14 / brainstem-v0.6.14 forms like install.sh).
            Push-Location "$BRAINSTEM_HOME\src"
            $prevEAP = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            git fetch --tags --quiet origin 2>&1 | Out-Null
            $TagRef = Resolve-PinnedTag $PIN_VERSION
            if ($TagRef) {
                git checkout --quiet $TagRef 2>&1 | Out-Null
            } else {
                Write-Host "  [X] Version $PIN_VERSION not found. Available versions:" -ForegroundColor Red
                git tag -l 'brainstem-v*' 'v*' 2>&1 | Sort-Object | ForEach-Object { Write-Host "    $_" }
            }
            $ErrorActionPreference = $prevEAP
            Pop-Location
            if (-not $TagRef) { throw "pinned version $PIN_VERSION not found" }
            Write-Host "  [OK] Checked out $TagRef" -ForegroundColor Green
        }

        # Restore any preserved user files over the fresh checkout.
        if ($FreshBackup) {
            $AgentsDir = "$BRAINSTEM_HOME\src\rapp_brainstem\agents"
            if (Test-Path "$FreshBackup\soul.md") { Copy-Item "$FreshBackup\soul.md" "$BRAINSTEM_HOME\src\rapp_brainstem\soul.md" -Force -ErrorAction SilentlyContinue }
            if (Test-Path "$FreshBackup\.env") { Copy-Item "$FreshBackup\.env" "$BRAINSTEM_HOME\src\rapp_brainstem\.env" -Force -ErrorAction SilentlyContinue }
            Get-ChildItem "$FreshBackup\agents\*.py" -ErrorAction SilentlyContinue | ForEach-Object {
                if ($_.Name -notin @("basic_agent.py", "__init__.py")) {
                    Copy-Item $_.FullName "$AgentsDir\$($_.Name)" -Force -ErrorAction SilentlyContinue
                }
            }
            if (Test-Path "$FreshBackup\.brainstem_data") { Copy-Item "$FreshBackup\.brainstem_data" "$BRAINSTEM_HOME\src\rapp_brainstem\.brainstem_data" -Recurse -Force -ErrorAction SilentlyContinue }
            Remove-Item -Recurse -Force $FreshBackup -ErrorAction SilentlyContinue
            Write-Host "  [OK] Preserved your soul, agents, memories, and config" -ForegroundColor Green
        }
    }
    Write-Host "  [OK] Source code ready" -ForegroundColor Green
}

function Run-PipInstall {
    $reqFile = "$BRAINSTEM_HOME\src\rapp_brainstem\requirements.txt"
    # Install into the venv (issue #29). The venv created by Setup-Venv already ships
    # pip; only the rare system-python fallback (no venv) needs pip bootstrapping.
    $py = Resolve-RunPython
    if (-not (Test-PipWorks $py)) {
        if (-not (Ensure-Pip)) { return }
        $py = Resolve-RunPython
    }
    # Use the call operator, NOT Start-Process (same reasoning as Check-PythonDeps):
    # the call operator quotes a $reqFile path containing spaces correctly, and it
    # needs no console attachment — Start-Process -NoNewWindow -Wait can block
    # forever in consoleless sessions (CI, some terminal hosts). Drop
    # ErrorActionPreference to Continue locally so pip's stderr progress lines are
    # not promoted to a terminating NativeCommandError under the script's global
    # $ErrorActionPreference = 'Stop'.
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $py -m pip install -r $reqFile 2>&1 | ForEach-Object { "$_" }
        # `--user` is only valid (and only needed) on the system-python fallback; it
        # errors inside a venv, so skip it when installing into the venv.
        if ($LASTEXITCODE -ne 0 -and $py -ne (Get-VenvPython)) {
            & $py -m pip install -r $reqFile --user 2>&1 | ForEach-Object { "$_" }
        }
    } finally {
        $ErrorActionPreference = $prev
    }
}

function Check-PythonDeps {
    $py = Resolve-RunPython
    # Use the call operator, NOT Start-Process -ArgumentList. Start-Process joins array
    # arguments with spaces but does not re-quote an element that itself contains spaces,
    # so "-c", "import flask, flask_cors, ..." reached python as the tokens
    # "-c import flask, flask_cors, ..." — python's -c got only "import" -> SyntaxError.
    # The call operator quotes arguments correctly. Drop ErrorActionPreference to Continue
    # locally so python's stderr (e.g. when a module is missing) is not promoted to a
    # terminating NativeCommandError under the script's global $ErrorActionPreference='Stop'.
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $py -c "import flask, flask_cors, requests, dotenv" 2>&1 | Out-Null
        return ($LASTEXITCODE -eq 0)
    } catch {
        return $false
    } finally {
        $ErrorActionPreference = $prev
    }
}

function Setup-Dependencies {
    Write-Host ""
    Write-Host "Installing dependencies..."
    Push-Location "$BRAINSTEM_HOME\src\rapp_brainstem"
    Run-PipInstall
    $depsOk = Check-PythonDeps
    if (-not $depsOk) {
        # v0.6.2 accidentally self-healed transient pip failures via the second
        # Run-PipInstall in Launch-Brainstem. Keep one deliberate retry here so
        # a PyPI/DNS blip doesn't hard-abort a fresh install.
        Write-Host "  [..] Dependency check failed — retrying pip install once..." -ForegroundColor Yellow
        Run-PipInstall
        $depsOk = Check-PythonDeps
    }
    Pop-Location
    if (-not $depsOk) {
        # Never print [OK] and continue toward a server that will die at
        # `import requests` behind a dead browser tab — stop here, honestly,
        # with the guidance Ensure-Pip/pip printed above.
        throw "Python dependencies failed to install (see messages above)"
    }
    Write-Host "  [OK] Dependencies installed" -ForegroundColor Green
}

function Ensure-Dependencies {
    # Quick import check — only run pip when something is actually missing (mirrors
    # install.sh's ensure_deps; keeps the fast path from hitting PyPI every launch).
    Push-Location "$BRAINSTEM_HOME\src\rapp_brainstem"
    if (Check-PythonDeps) {
        Pop-Location
        Write-Host "  [OK] Dependencies verified" -ForegroundColor Green
        return
    }
    Write-Host "  [..] Missing dependencies — installing..." -ForegroundColor Yellow
    Run-PipInstall
    $ok = Check-PythonDeps
    Pop-Location
    if (-not $ok) {
        throw "Python dependencies are missing and could not be installed (see messages above)"
    }
    Write-Host "  [OK] Dependencies installed" -ForegroundColor Green
}

function Install-CLI {
    Write-Host ""
    Write-Host "Installing CLI..."

    if (-not (Test-Path $BRAINSTEM_BIN)) {
        New-Item -ItemType Directory -Force -Path $BRAINSTEM_BIN | Out-Null
    }

    # Wrappers launch the venv interpreter (issue #29) so `brainstem` always runs the
    # same Python that install set up; if the venv is ever missing they fall back to
    # the system Python captured here. Quote every interpreter path — the direct-path
    # fallback (…\First Last\AppData\…\python.exe) contains spaces.
    $venvPy = Get-VenvPython
    $sysPy = Resolve-PythonExe
    # Batch wrapper (works in cmd.exe and PowerShell). A goto (not an if/else block)
    # avoids cmd.exe mis-parsing a path that happens to contain a parenthesis.
    $cmdContent = @"
@echo off
cd /d "$BRAINSTEM_HOME\src\rapp_brainstem"
if exist "$venvPy" goto RAPP_VENV
"$sysPy" brainstem.py %*
goto :eof
:RAPP_VENV
"$venvPy" brainstem.py %*
"@
    Set-Content -Path "$BRAINSTEM_BIN\brainstem.cmd" -Value $cmdContent

    # PowerShell wrapper
    $psContent = @"
Set-Location "$BRAINSTEM_HOME\src\rapp_brainstem"
if (Test-Path "$venvPy") { & "$venvPy" brainstem.py @args } else { & "$sysPy" brainstem.py @args }
"@
    Set-Content -Path "$BRAINSTEM_BIN\brainstem.ps1" -Value $psContent

    # Add to PATH if not already there
    $userPath = [Environment]::GetEnvironmentVariable("Path", "User")
    if ($userPath -notlike "*$BRAINSTEM_BIN*") {
        [Environment]::SetEnvironmentVariable("Path", "$BRAINSTEM_BIN;$userPath", "User")
        $env:Path = "$BRAINSTEM_BIN;$env:Path"
        Write-Host "  Added to PATH" -ForegroundColor Green
    }

    Write-Host "  [OK] CLI installed" -ForegroundColor Green
}

function Create-Env {
    $envFile = "$BRAINSTEM_HOME\src\rapp_brainstem\.env"
    $exampleFile = "$BRAINSTEM_HOME\src\rapp_brainstem\.env.example"
    if (-not (Test-Path $envFile) -and (Test-Path $exampleFile)) {
        Copy-Item $exampleFile $envFile
    }
}

# The port the server will bind, resolved the way brainstem.py does it: PORT from
# the environment when it is set (python-dotenv never overrides the environment),
# else the last PORT= line in rapp_brainstem\.env, else 7071. Anything that is
# not a number gives 7071, as brainstem.py does. Every localhost URL the
# installer shows uses this, so a hint never names a port the server is not on.
function Get-BrainstemPort {
    $raw = ""
    $envFile = "$BRAINSTEM_HOME\src\rapp_brainstem\.env"
    if (Test-Path env:PORT) {
        $raw = "$env:PORT"
    } elseif (Test-Path -LiteralPath $envFile) {
        foreach ($line in @(Get-Content -LiteralPath $envFile -ErrorAction SilentlyContinue)) {
            $l = ($line -replace '^\s*export\s+', '')
            if ($l -match '^\s*PORT\s*=\s*(.*)$') {
                $v = $Matches[1]
                if ($v -match '^"([^"]*)"' -or $v -match "^'([^']*)'") { $v = $Matches[1] }
                else { $v = ($v -replace '\s+#.*$', '') }
                $raw = $v
            }
        }
    }
    $raw = ("$raw" -replace '\s', '')
    if ($raw -match '^[0-9]{1,5}$') { return [string]([int]$raw) }
    return "7071"
}

function Launch-Brainstem {
    # Launch never changes code: updates happen only in the update step
    # (Check-ForUpgrade + Install-Brainstem), which verifies what it installed.

    # The address the server will really be on (PORT, else .env, else 7071).
    $baseUrl = "http://localhost:$(Get-BrainstemPort)"

    # Dependencies BEFORE auth: if they cannot be installed, fail now — not after
    # walking the user through a GitHub device-code authorization they can't use.
    Push-Location "$BRAINSTEM_HOME\src\rapp_brainstem"
    if (-not (Check-PythonDeps)) {
        Write-Host "  [..] Installing missing dependencies..." -ForegroundColor Yellow
        Run-PipInstall
        if (-not (Check-PythonDeps)) {
            Pop-Location
            # Launching anyway would crash at `import requests` and strand the user
            # on a browser tab pointing at a server that never bound port 7071.
            throw "Python dependencies are missing and could not be installed (see messages above)"
        }
    }
    Pop-Location

    $tokenFile = "$BRAINSTEM_HOME\src\rapp_brainstem\.copilot_token"
    $clientId = "Iv1.b507a08c87ecfe98"

    # Check if already authenticated
    $needsAuth = $true
    if (Test-Path $tokenFile) {
        try {
            $tokenData = Get-Content $tokenFile -Raw | ConvertFrom-Json
            $savedToken = $tokenData.access_token
            if ($savedToken) {
                $authPrefix = if ($savedToken.StartsWith("ghu_")) { "token" } else { "Bearer" }
                $headers = @{
                    "Authorization" = "$authPrefix $savedToken"
                    "Accept" = "application/json"
                    "Editor-Version" = "vscode/1.95.0"
                    "Editor-Plugin-Version" = "copilot/1.0.0"
                }
                try {
                    $checkResp = Invoke-WebRequest -Uri "https://api.github.com/copilot_internal/v2/token" -Headers $headers -UseBasicParsing -TimeoutSec 10 -ErrorAction SilentlyContinue
                    if ($checkResp.StatusCode -eq 200) {
                        Write-Host "  [OK] Already authenticated with GitHub Copilot" -ForegroundColor Green
                        $needsAuth = $false
                    }
                } catch {
                    Write-Host "  [..] Saved token expired — re-authenticating..." -ForegroundColor Yellow
                    Remove-Item $tokenFile -Force -ErrorAction SilentlyContinue
                }
            }
        } catch {
            Remove-Item $tokenFile -Force -ErrorAction SilentlyContinue
        }
    }

    if ($needsAuth) {
        Write-Host ""
        Write-Host "  Authenticating with GitHub Copilot..." -ForegroundColor Cyan
        Write-Host ""

        try {
            $deviceResp = Invoke-RestMethod -Uri "https://github.com/login/device/code" -Method Post -ContentType "application/x-www-form-urlencoded" -Body "client_id=$clientId" -Headers @{"Accept"="application/json"} -TimeoutSec 10

            $userCode = $deviceResp.user_code
            $deviceCode = $deviceResp.device_code
            $interval = if ($deviceResp.interval) { $deviceResp.interval } else { 5 }
            $verifyUri = $deviceResp.verification_uri

            if (-not $userCode -or -not $deviceCode) {
                Write-Host "  [!] Could not start auth — sign in at $baseUrl/login" -ForegroundColor Yellow
            } else {
                Write-Host "  ┌─────────────────────────────────────────┐"
                Write-Host "  │  Your code: " -NoNewline; Write-Host $userCode -ForegroundColor Cyan -NoNewline; Write-Host "                  │"
                Write-Host "  └─────────────────────────────────────────┘"
                Write-Host ""
                Write-Host "  Opening browser to authorize..."

                Start-Process $verifyUri
                Write-Host "  Waiting for authorization..."
                Write-Host ""

                for ($i = 0; $i -lt 60; $i++) {
                    Start-Sleep -Seconds $interval
                    try {
                        $pollResp = Invoke-RestMethod -Uri "https://github.com/login/oauth/access_token" -Method Post -ContentType "application/x-www-form-urlencoded" -Body "client_id=$clientId&device_code=$deviceCode&grant_type=urn:ietf:params:oauth:grant-type:device_code" -Headers @{"Accept"="application/json"} -TimeoutSec 10

                        if ($pollResp.access_token) {
                            $tokenJson = @{ access_token = $pollResp.access_token }
                            if ($pollResp.refresh_token) { $tokenJson.refresh_token = $pollResp.refresh_token }
                            $tokenJson | ConvertTo-Json | Set-Content $tokenFile

                            # Validate Copilot access
                            $authPrefix = if ($pollResp.access_token.StartsWith("ghu_")) { "token" } else { "Bearer" }
                            $headers = @{
                                "Authorization" = "$authPrefix $($pollResp.access_token)"
                                "Accept" = "application/json"
                                "Editor-Version" = "vscode/1.95.0"
                                "Editor-Plugin-Version" = "copilot/1.0.0"
                            }
                            try {
                                $copilotCheck = Invoke-WebRequest -Uri "https://api.github.com/copilot_internal/v2/token" -Headers $headers -UseBasicParsing -TimeoutSec 10 -ErrorAction SilentlyContinue
                                if ($copilotCheck.StatusCode -eq 200) {
                                    Write-Host "  [OK] Authenticated — Copilot access confirmed" -ForegroundColor Green
                                }
                            } catch {
                                $statusCode = $_.Exception.Response.StatusCode.value__
                                if ($statusCode -eq 403) {
                                    Write-Host ""
                                    Write-Host "  [X] This GitHub account does NOT have Copilot access." -ForegroundColor Red
                                    Write-Host ""
                                    Write-Host "  Either:"
                                    Write-Host "    1. Sign up for Copilot: " -NoNewline; Write-Host "https://github.com/github-copilot/signup" -ForegroundColor Cyan
                                    Write-Host "    2. Re-run this installer and sign in with a different account"
                                    Write-Host ""
                                    Remove-Item $tokenFile -Force -ErrorAction SilentlyContinue
                                } else {
                                    Write-Host "  [OK] Authenticated with GitHub" -ForegroundColor Green
                                }
                            }
                            break
                        }

                        $error_code = $pollResp.error
                        if ($error_code -eq "expired_token") {
                            Write-Host "  [!] Auth timed out — sign in at $baseUrl/login" -ForegroundColor Yellow
                            break
                        }
                        if ($error_code -ne "authorization_pending" -and $error_code -ne "slow_down" -and $error_code) {
                            Write-Host "  [!] Auth error: $error_code" -ForegroundColor Yellow
                            break
                        }
                    } catch {}
                }
            }
        } catch {
            Write-Host "  [!] Could not start auth — sign in at $baseUrl/login" -ForegroundColor Yellow
        }
    }

    # Launch the server
    Write-Host ""
    Write-Host "  Starting RAPP Brainstem..." -ForegroundColor Cyan
    Write-Host ""

    Push-Location "$BRAINSTEM_HOME\src\rapp_brainstem"

    # Free port 7071 before launching — an upgrade must not leave the OLD server
    # running, or the health poll below would pass against it and report a false
    # success while the new code never actually binds the port. Guarded for the
    # absence of Get-NetTCPConnection (older/Server SKUs).
    try {
        $listeners = Get-NetTCPConnection -LocalPort 7071 -State Listen -ErrorAction SilentlyContinue
        if ($listeners) {
            $ownerPids = @($listeners | ForEach-Object { $_.OwningProcess } | Sort-Object -Unique)
            foreach ($ownerPid in $ownerPids) {
                if ($ownerPid -and $ownerPid -ne 0) {
                    Write-Host "  [!] Stopping existing server (PID $ownerPid)..." -ForegroundColor Yellow
                    Stop-Process -Id $ownerPid -Force -ErrorAction SilentlyContinue
                }
            }
            Start-Sleep -Seconds 1
        }
    } catch {}

    # Open the browser once the server actually answers (#14) — a fixed delay
    # races cold startups and lands the user on a dead-port error page. Poll
    # /health, then open; after 60s open anyway so the user still gets the tab.
    Start-Job -ArgumentList $baseUrl -ScriptBlock {
        param([string]$Url)
        for ($i = 0; $i -lt 60; $i++) {
            try {
                Invoke-WebRequest -Uri "$Url/health" -UseBasicParsing -TimeoutSec 1 | Out-Null
                break
            } catch {
                Start-Sleep -Seconds 1
            }
        }
        Start-Process $Url
    } | Out-Null

    $py = Resolve-RunPython
    & $py brainstem.py
}

function Main {
    Print-Banner

    if ($PIN_VERSION) {
        Write-Host "  Pinning to version: $PIN_VERSION" -ForegroundColor Cyan
        Write-Host ""
    }

    # Check if this is an upgrade of an existing install. Skip the fast path when a
    # version is pinned — Install-Brainstem must run to check out the requested tag.
    if ((-not $PIN_VERSION) -and (Test-Path "$BRAINSTEM_HOME\src\.git")) {
        Write-Host "Checking for updates..."
        if (-not (Check-ForUpgrade)) {
            # Already up to date — still re-heal the environment before launching,
            # exactly like install.sh's fast path: verify prerequisites, the venv and
            # deps, rewrite the CLI wrappers, and restore a missing .env (issues #9, #3).
            Check-Prerequisites
            Setup-Venv
            Ensure-Dependencies
            Install-CLI
            Create-Env
            Launch-Brainstem
            return
        }
    }

    Check-Prerequisites
    Install-Brainstem
    # Create the venv before the CLI wrappers (which point at it) and before deps
    # (which install into it) so install and launch share one interpreter (issue #29).
    Setup-Venv
    # CLI wrappers and .env before dependencies: they are cheap, offline-safe and
    # idempotent. If Setup-Dependencies throws, VERSION already matches remote, so
    # a re-run takes the fast path and would otherwise never come back for them.
    Install-CLI
    Create-Env
    Setup-Dependencies

    $installedVersion = Read-VersionFile "$BRAINSTEM_HOME\src\rapp_brainstem\VERSION"

    Write-Host ""
    Write-Host "===================================================" -ForegroundColor Cyan
    if ($script:UpdateFailed) {
        Write-Host "  [X] Update failed (see above) - starting RAPP Brainstem v$installedVersion as it is on disk" -ForegroundColor Red
    } elseif ($script:UpdateSkipped) {
        Write-Host "  [i] Not updated (see above) - starting RAPP Brainstem v$installedVersion as it is" -ForegroundColor Cyan
    } else {
        Write-Host "  [OK] RAPP Brainstem v$installedVersion installed!" -ForegroundColor Green
    }
    Write-Host "===================================================" -ForegroundColor Cyan
    Write-Host ""

    Launch-Brainstem
}

# Invoked as `irm … | iex`, a bare `exit`/uncaught throw terminates the USER'S whole
# PowerShell session — the window closes and the error vanishes. Catch here so a
# failure prints an actionable message and control returns to their prompt instead.
try {
    Main
} catch {
    Write-Host ""
    Write-Host "  [X] Install failed: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "      Nothing was launched. Fix the issue above and re-run the installer." -ForegroundColor Yellow
    Write-Host "      Need help? Open an issue at https://github.com/kody-w/rapp-installer/issues" -ForegroundColor Gray
    Write-Host ""
    # `irm | iex` has no $PSCommandPath — return to the prompt quietly. A file-based
    # run (CI, a saved script) must still report failure through the exit code.
    if ($PSCommandPath) { exit 1 }
}
