# Regression for install.ps1's update decision, with real git and real repos.
# Run (Windows PowerShell 5.1, as users run the installer):
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\test_update_decision.ps1 [path\to\install.ps1]
#
# The Windows twin of tests/test_update_decision.sh. An unpinned existing install
# is updated only when its HEAD is a strict ancestor of origin/main, by a pure
# fast-forward; an install with commits of its own is left exactly as it is.
#
# Each installer run happens in a fresh child PowerShell (the same host as this
# test) that loads the REAL install.ps1 - everything before its final
# `try { Main } catch { ... }` block, the way the .sh test strips `main "$@"` -
# with USERPROFILE pointed at a throwaway home. git's url.insteadOf redirects the
# installer's clone URL to a local bare repo, so nothing touches the network, a
# port, or your real ~/.brainstem. Only the heavy steps are stubbed: prerequisites,
# venv, dependencies, CLI wrappers, .env creation and the server launch.
#
# install.ps1 drives git with Windows paths ("$BRAINSTEM_HOME\src"), so this test
# runs on Windows only; elsewhere it says so and exits 0.
# ASCII only, Windows PowerShell 5.1 syntax.

$ErrorActionPreference = 'Continue'

if ($env:OS -ne 'Windows_NT') {
    Write-Host "  - skipped: install.ps1 drives git with Windows paths; this test runs on Windows only"
    exit 0
}

$RepoRoot = Split-Path -Parent $PSScriptRoot
$Installer = Join-Path $RepoRoot 'install.ps1'
if ($args.Count -gt 0) { $Installer = [string]$args[0] }
$Installer = (Resolve-Path $Installer).Path
$PsExe = (Get-Process -Id $PID).Path

Write-Host "=== update decision (real git, install.ps1) ==="
Write-Host "  host: $PsExe (PowerShell $($PSVersionTable.PSVersion))"
Write-Host "  git:  $((& git --version 2>&1 | ForEach-Object { "$_" }) -join ' ')"

$InstallerText = [System.IO.File]::ReadAllText($Installer)
$m = [regex]::Match($InstallerText, '\$REPO_URL = "([^"]+)"')
if (-not $m.Success) { Write-Host "  [X] could not find `$REPO_URL in $Installer"; exit 1 }
$RepoUrl = $m.Groups[1].Value

$Work = Join-Path ([System.IO.Path]::GetTempPath()) ("brainstem-ps-update-test-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $Work | Out-Null

$env:GIT_CONFIG_NOSYSTEM = '1'
$env:GIT_TERMINAL_PROMPT = '0'
$env:GIT_AUTHOR_NAME = 'test'
$env:GIT_AUTHOR_EMAIL = 'test@localhost'
$env:GIT_COMMITTER_NAME = 'test'
$env:GIT_COMMITTER_EMAIL = 'test@localhost'
Remove-Item Env:GIT_DIR -ErrorAction SilentlyContinue
Remove-Item Env:GIT_WORK_TREE -ErrorAction SilentlyContinue

# The child that runs the real installer. Loads install.ps1 without its final
# `try { Main } catch` block, stubs the heavy steps, tags red lines with [red].
$Runner = Join-Path $Work 'run_installer.ps1'
$RunnerText = @'
param([string]$Installer, [string]$CaseHome, [string]$Pin)
$env:USERPROFILE = $CaseHome
$text = [System.IO.File]::ReadAllText($Installer)
$found = [regex]::Matches($text, '(?m)^try \{\r?\n[ \t]*Main[ \t]*\r?\n\} catch \{')
if ($found.Count -ne 1) {
    [Console]::Out.WriteLine("RUNNER: install.ps1 must end with exactly one 'try { Main } catch {' block (found $($found.Count))")
    exit 4
}
. ([scriptblock]::Create($text.Substring(0, $found[0].Index)))
if ($Pin) { $PIN_VERSION = $Pin }

function Write-Host {
    param([Parameter(Position = 0)][object]$Object = "", [object]$ForegroundColor = $null, [switch]$NoNewline)
    $t = "$Object"
    if ("$ForegroundColor" -eq "Red") { $t = "[red]" + $t }
    if ($NoNewline) { [Console]::Out.Write($t) } else { [Console]::Out.WriteLine($t) }
}
function Check-Prerequisites { [Console]::Out.WriteLine("STUB check-prerequisites") }
function Setup-Venv { }
function Setup-Dependencies { }
function Ensure-Dependencies { }
function Install-CLI { }
function Create-Env { }
function Launch-Brainstem {
    $h = (& git -C "$BRAINSTEM_HOME\src" rev-parse HEAD 2>$null | ForEach-Object { "$_" }) -join ''
    [Console]::Out.WriteLine("STUB launch at $h")
}

try {
    Main
} catch {
    [Console]::Out.WriteLine("RUNNER-THREW: $($_.Exception.Message)")
    exit 3
}
exit 0
'@
[System.IO.File]::WriteAllText($Runner, $RunnerText, (New-Object System.Text.UTF8Encoding($false)))

$script:PASS = 0
$script:FAIL = 0

function Check {
    param([string]$Name, [scriptblock]$Cond)
    $ok = $false
    try { $ok = [bool](& $Cond) } catch { Write-Host "    (check error: $($_.Exception.Message))" }
    if ($ok) { $script:PASS++; Write-Host "  [PASS] $Name" }
    else { $script:FAIL++; Write-Host "  [FAIL] $Name" }
}

# Run git; throw (with git's output) when it fails. Returns trimmed stdout+stderr.
function G {
    param([string[]]$A)
    $out = @(& git @A 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) { throw ("git " + ($A -join ' ') + " failed: " + ($out -join ' | ')) }
    return ($out -join "`n").Trim()
}
# Run git in the install's checkout.
function Gs {
    param([string[]]$A)
    return (G (@('-C', $script:SRC) + $A))
}

function Write-Text {
    param([string]$Path, [string]$Text)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}
function Add-Text {
    param([string]$Path, [string]$Text)
    [System.IO.File]::AppendAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}
function Read-Text {
    param([string]$Path)
    if (Test-Path $Path) { return [System.IO.File]::ReadAllText($Path) }
    return "<missing>"
}

function Get-FileUrl {
    param([string]$Path)
    $p = $Path -replace '\\', '/'
    if (-not $p.StartsWith('/')) { $p = '/' + $p }
    return "file://$p"
}

# A fresh case: an upstream work repo, its bare "origin", and an install cloned
# through the installer's real URL, carrying a user's custom agent, .env and an
# edited (tracked) soul.md.
function New-Case {
    param([string]$Name)
    $script:CASE = Join-Path $Work $Name
    $script:UP = Join-Path $script:CASE 'upstream'
    $script:BARE = Join-Path $script:CASE 'origin.git'
    $script:HOMEDIR = Join-Path $script:CASE 'home'
    $script:SRC = Join-Path $script:HOMEDIR '.brainstem\src'
    New-Item -ItemType Directory -Force -Path $script:UP, $script:HOMEDIR | Out-Null
    $env:GIT_CONFIG_GLOBAL = Join-Path $script:CASE 'gitconfig'
    [System.IO.File]::WriteAllText($env:GIT_CONFIG_GLOBAL, "")
    G @('config', '--global', 'init.defaultBranch', 'main') | Out-Null
    G @('config', '--global', 'core.autocrlf', 'false') | Out-Null
    G @('config', '--global', "url.$(Get-FileUrl $script:BARE).insteadOf", $RepoUrl) | Out-Null

    G @('init', '--quiet', '-b', 'main', $script:UP) | Out-Null
    $rb = Join-Path $script:UP 'rapp_brainstem'
    Write-Text (Join-Path $rb 'VERSION') "0.6.19`n"
    Write-Text (Join-Path $rb 'soul.md') "You are a helpful brainstem.`n"
    Write-Text (Join-Path $rb 'agents\basic_agent.py') "class BasicAgent: pass`n"
    Write-Text (Join-Path $rb 'agents\context_memory_agent.py') "# bundled`n"
    Write-Text (Join-Path $rb 'brainstem.py') "print(`"brainstem P`")`n"
    Write-Text (Join-Path $rb 'web\index.html') "<html>P</html>`n"
    G @('-C', $script:UP, 'add', '-A') | Out-Null
    G @('-C', $script:UP, 'commit', '--quiet', '-m', 'release 0.6.19') | Out-Null
    G @('-C', $script:UP, 'tag', 'brainstem-v0.6.19') | Out-Null
    Write-Text (Join-Path $rb 'VERSION') "0.6.20`n"
    Write-Text (Join-Path $rb 'brainstem.py') "print(`"brainstem A`")`n"
    G @('-C', $script:UP, 'commit', '--quiet', '-am', 'release 0.6.20') | Out-Null
    G @('clone', '--quiet', '--bare', $script:UP, $script:BARE) | Out-Null

    G @('clone', '--quiet', $RepoUrl, $script:SRC) | Out-Null
    $srb = Join-Path $script:SRC 'rapp_brainstem'
    Write-Text (Join-Path $srb 'agents\my_custom_agent.py') "class MyAgent: pass`n"
    Write-Text (Join-Path $srb '.env') "GITHUB_MODEL=auto`n# USER-ENV`n"
    Add-Text (Join-Path $srb 'soul.md') "`nUSER-SOUL-EDIT`n"
}

# Commit on upstream and publish it as origin's main. VERSION is NOT bumped.
function Publish-Commit {
    param([string]$Tag)
    Write-Text (Join-Path $script:UP 'rapp_brainstem\brainstem.py') "print(`"brainstem $Tag`")`n"
    G @('-C', $script:UP, 'commit', '--quiet', '-am', "change $Tag, same VERSION") | Out-Null
    G @('-C', $script:UP, 'push', '--quiet', $script:BARE, 'main') | Out-Null
    return (G @('-C', $script:UP, 'rev-parse', 'HEAD'))
}

function Head-Of { return (Gs @('rev-parse', 'HEAD')) }
function Short { param([string]$Sha) return $Sha.Substring(0, 7) }
function SrcFile { param([string]$Rel) return (Join-Path $script:SRC ("rapp_brainstem\" + $Rel)) }

# Everything a user would notice: commit, working tree, stash, and their files.
function Snapshot {
    $parts = @(
        (Gs @('rev-parse', 'HEAD')),
        (Gs @('status', '--porcelain')),
        (Gs @('stash', 'list')),
        (Read-Text (SrcFile 'soul.md')),
        (Read-Text (SrcFile '.env')),
        (Read-Text (SrcFile 'agents\my_custom_agent.py')),
        (Read-Text (SrcFile 'brainstem.py'))
    )
    return ($parts -join "`n---`n")
}

# Run the real installer in a child host. Sets $script:OUT and $script:RC.
function Run-Installer {
    param([string]$Pin)
    $runArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Runner, '-Installer', $Installer, '-CaseHome', $script:HOMEDIR)
    if ($Pin) { $runArgs += @('-Pin', $Pin) }
    # The installer's TEMP (backups, files set aside) is the case's own, so the
    # test can see that nothing is left behind.
    $caseTemp = Join-Path $script:CASE 'tmp'
    New-Item -ItemType Directory -Force -Path $caseTemp | Out-Null
    $savedTemp = $env:TEMP
    $env:TEMP = $caseTemp
    try {
        $lines = @(& $PsExe @runArgs 2>&1 | ForEach-Object { "$_" })
        $script:RC = $LASTEXITCODE
    } finally {
        $env:TEMP = $savedTemp
    }
    $script:OUT = ($lines -join "`n")
    [System.IO.File]::WriteAllText((Join-Path $script:CASE 'out.log'), $script:OUT)
}

function Has { param([string]$Text) return $script:OUT.Contains($Text) }
function Lacks { param([string]$Text) return (-not $script:OUT.Contains($Text)) }
function Show-LogOnFail {
    param([int]$Before)
    if ($script:FAIL -ne $Before) {
        Write-Host "    --- installer output ---"
        foreach ($l in ($script:OUT -split "`n")) { Write-Host "    | $l" }
    }
}
# "Upgrade complete" may appear only when HEAD really is origin's main.
function Check-UpgradeClaim {
    Check "'Upgrade complete' only when HEAD is origin/main" {
        if (Lacks "Upgrade complete") { return $true }
        (Head-Of) -eq (G @('-C', $script:BARE, 'rev-parse', 'main'))
    }
}

try {

# -- 1. Same commit: nothing to do -------------------------------------------
Write-Host "--- same commit: nothing to do ---"
New-Case 'same'
$f0 = $script:FAIL
$A = Head-Of
$BEFORE = Snapshot
Run-Installer
Check "exits 0" { $script:RC -eq 0 }
Check "says already up to date, with version and commit" { Has "[OK] Already up to date (v0.6.20, $(Short $A))" }
Check "does not run the update step" { (Lacks "Update available") -and (Lacks "Upgrade complete") -and (Lacks "Backed up soul") }
Check "launches the install as it is" { Has "STUB launch at $A" }
Check "install untouched (commit, tree, stash, user files)" { (Snapshot) -eq $BEFORE }
Check-UpgradeClaim
Show-LogOnFail $f0

# -- 2. Behind main (same VERSION): updates, user files survive ---------------
Write-Host "--- behind main, same VERSION: updates ---"
New-Case 'behind'
$f0 = $script:FAIL
$A = Head-Of
$B = Publish-Commit 'B'
Run-Installer
Check "exits 0" { $script:RC -eq 0 }
Check "sees the update although the number is the same" { Has "[..] Update available: v0.6.20 ($(Short $A)) -> v0.6.20 ($(Short $B))" }
Check "HEAD is now origin/main, on branch main" { ((Head-Of) -eq $B) -and ((Gs @('symbolic-ref', '--short', 'HEAD')) -eq 'main') }
Check "new code is on disk" { (Read-Text (SrcFile 'brainstem.py')).Contains('brainstem B') }
Check "reports the upgrade truthfully" { (Has "[OK] Upgrade complete: v0.6.20 ($(Short $A)) -> v0.6.20 ($(Short $B))") -and (Has "RAPP Brainstem v0.6.20 installed!") }
Check "no failure reported" { (Lacks "Update failed") -and (Lacks "Could not check") -and (Lacks "[red]") }
Check "custom agent survived" { Test-Path (SrcFile 'agents\my_custom_agent.py') }
Check "edited soul.md survived" { (Read-Text (SrcFile 'soul.md')).Contains('USER-SOUL-EDIT') }
Check ".env survived" { (Read-Text (SrcFile '.env')).Contains('USER-ENV') }
Check "nothing left in the stash" { (Gs @('stash', 'list')) -eq '' }
Check "launches the updated commit" { Has "STUB launch at $B" }
Check-UpgradeClaim
Show-LogOnFail $f0

# -- 3. Local commit ahead of main: untouched, launched as it is --------------
Write-Host "--- local commit ahead of main: untouched and launched ---"
New-Case 'ahead'
$f0 = $script:FAIL
Add-Text (SrcFile 'brainstem.py') "# my local fix`n"
Gs @('commit', '--quiet', '-am', 'user local commit') | Out-Null
$U = Head-Of
Add-Text (SrcFile 'agents\basic_agent.py') "LOCAL-EDIT`n"
$BEFORE = Snapshot
Run-Installer
Check "exits 0 and launches the user's commit" { ($script:RC -eq 0) -and (Has "STUB launch at $U") }
Check "says, in one plain line, why it was not updated" { Has "[i] Your install has its own commits that aren't on main, so it wasn't updated (v0.6.20, $(Short $U)). Starting it as it is." }
Check "no alarm, no update, no false claim" { (Lacks "[red]") -and (Lacks "Nothing was changed") -and (Lacks "Upgrade complete") -and (Lacks "Backed up soul") }
Check "install untouched (commit, tree, stash, user files)" { ((Snapshot) -eq $BEFORE) -and (Read-Text (SrcFile 'agents\basic_agent.py')).Contains('LOCAL-EDIT') }
Check-UpgradeClaim
Show-LogOnFail $f0

# -- 4. Diverged (own commit + new main): untouched ---------------------------
Write-Host "--- diverged from main: untouched ---"
New-Case 'diverged'
$f0 = $script:FAIL
Add-Text (SrcFile 'agents\basic_agent.py') "# my local fix`n"
Gs @('commit', '--quiet', '-am', 'user local commit') | Out-Null
$U = Head-Of
$H = Publish-Commit 'H'
$BEFORE = Snapshot
Run-Installer
Check "exits 0 and launches the user's commit" { ($script:RC -eq 0) -and (Has "STUB launch at $U") }
Check "says why it was not updated" { Has "[i] Your install has its own commits that aren't on main, so it wasn't updated (v0.6.20, $(Short $U))" }
Check "never claims or attempts an update" { (Lacks "Upgrade complete") -and (Lacks "Update failed") -and (Lacks "Framework updated") -and (Lacks "installed!") }
Check "install untouched; the user's commit is still main" { ((Snapshot) -eq $BEFORE) -and ((Gs @('rev-parse', 'refs/heads/main')) -eq $U) }
Check-UpgradeClaim
Show-LogOnFail $f0

# -- 5. No history in common with main: untouched -----------------------------
Write-Host "--- no history in common with main: untouched ---"
New-Case 'unrelated'
$f0 = $script:FAIL
$U = Head-Of
$Other = Join-Path $script:CASE 'other'
G @('init', '--quiet', '-b', 'main', $Other) | Out-Null
Write-Text (Join-Path $Other 'VERSION') "0.6.21`n"
G @('-C', $Other, 'add', '-A') | Out-Null
G @('-C', $Other, 'commit', '--quiet', '-m', 'unrelated root') | Out-Null
G @('-C', $Other, 'push', '--quiet', '--force', $script:BARE, 'main') | Out-Null
$BEFORE = Snapshot
Run-Installer
Check "exits 0 and launches the install as it is" { ($script:RC -eq 0) -and (Has "STUB launch at $U") }
Check "says why it was not updated" { Has "[i] Your install shares no history with main, so it wasn't updated (v0.6.20, $(Short $U))" }
Check "install untouched" { ((Snapshot) -eq $BEFORE) -and (Lacks "Upgrade complete") }
Check-UpgradeClaim
Show-LogOnFail $f0

# -- 6. Fetch fails: red reason, launched unchanged ---------------------------
Write-Host "--- fetch failure: truthful red error, nothing changed ---"
New-Case 'fetchfail'
$f0 = $script:FAIL
$A = Head-Of
Publish-Commit 'C' | Out-Null
Rename-Item -Path $script:BARE -NewName 'origin.git.unreachable'
$BEFORE = Snapshot
Run-Installer
Check "exits 0 and launches the old commit" { ($script:RC -eq 0) -and (Has "STUB launch at $A") }
Check "says the check failed, in red, with git's reason" { Has "[red]  [X] Could not check for updates: fatal:" }
Check "says nothing was changed, in red" { Has "[red]      Nothing was changed - starting your current install (v0.6.20, $(Short $A))." }
Check "never claims success" { (Lacks "Upgrade complete") -and (Lacks "Already up to date") -and (Lacks "installed!") -and (Lacks "Framework updated") }
Check "install untouched (commit, tree, stash, user files)" { (Snapshot) -eq $BEFORE }
Show-LogOnFail $f0

# -- 7. Update fails part-way: tree restored, stash popped, honest message ----
# A file the update must replace is held open with FileShare.None, so git
# cannot unlink it after it has already written brainstem.py.
Write-Host "--- update fails part-way (locked file): restored, stash popped, honest ---"
New-Case 'partial'
$f0 = $script:FAIL
$A = Head-Of
Write-Text (Join-Path $script:UP 'rapp_brainstem\brainstem.py') "print(`"brainstem L`")`n"
Write-Text (Join-Path $script:UP 'rapp_brainstem\web\index.html') "<html>L</html>`n"
G @('-C', $script:UP, 'commit', '--quiet', '-am', 'change L') | Out-Null
G @('-C', $script:UP, 'push', '--quiet', $script:BARE, 'main') | Out-Null
$BEFORE = Snapshot
$lock = [System.IO.File]::Open((SrcFile 'web\index.html'), [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
try { Run-Installer } finally { $lock.Close() }
$restored = ((Snapshot) -eq $BEFORE)
Write-Host "    (install restored exactly: $restored)"
Check "exits 0 and launches the old commit" { ($script:RC -eq 0) -and (Has "STUB launch at $A") }
Check "says the update failed, in red" { Has "[red]  [X] Update failed: " }
Check "the message is exactly what the state supports" {
    if ($restored) {
        (Has "[red]      Nothing was changed - keeping your current install (v0.6.20, $(Short $A)).") -and (Lacks "could not be put back")
    } else {
        (Has "could not be put back exactly as it was") -and (Lacks "Nothing was changed")
    }
}
Check "the install was put back exactly (commit, tree, stash, user files)" { $restored }
Check "the old code is on disk, not a mix" { ((Read-Text (SrcFile 'brainstem.py')).Contains('brainstem A')) -and ((Read-Text (SrcFile 'web\index.html')).Contains('<html>P</html>')) }
Check "stash was popped (the edit is in the tree, stash empty)" { ((Read-Text (SrcFile 'soul.md')).Contains('USER-SOUL-EDIT')) -and ((Gs @('stash', 'list')) -eq '') }
Check "never claims success" { (Lacks "Upgrade complete") -and (Lacks "installed!") -and (Has "Update failed (see above)") }
Check-UpgradeClaim
Show-LogOnFail $f0

# -- 7b. A stale .git/index.lock, clean tree: fails before changing anything -----
# The owner's real install had an empty index.lock 42 hours old. The merge and
# every restore command fail on it, yet nothing changed: the check decides.
Write-Host "--- stale .git/index.lock, clean tree: fails, says nothing was changed and why ---"
New-Case 'staleLock'
$f0 = $script:FAIL
Gs @('checkout', '--quiet', '--', 'rapp_brainstem/soul.md') | Out-Null
$A = Head-Of
Publish-Commit 'N' | Out-Null
$LockFile = Join-Path $script:SRC '.git\index.lock'
[System.IO.File]::WriteAllText($LockFile, "")
$BEFORE = Snapshot
Run-Installer
Check "the update fails, on git's lock" { (Has "[red]  [X] Update failed: ") -and (Has "index.lock") }
Check "says nothing was changed (and is never called a mix)" {
    (Has "[red]      Nothing was changed - keeping your current install (v0.6.20, $(Short $A)).") -and (Lacks "could not be put back") -and (Lacks "a mix of the two versions")
}
Check "names the lock file as the reason, and says when it can be removed" {
    (Has "Why: git's lock file is there: ") -and (Has "If no git program is running, it can be removed")
}
Check "HEAD unchanged, install exactly as before" { ((Head-Of) -eq $A) -and ((Snapshot) -eq $BEFORE) }
Check "the lock is left for the owner, never removed by the installer" { Test-Path -LiteralPath $LockFile }
Check "launches the old commit, never claims success" { (Has "STUB launch at $A") -and (Lacks "Upgrade complete") -and (Lacks "installed!") }
Show-LogOnFail $f0

# -- 8. Detached (formerly pinned) install: fast-forwards onto main -----------
Write-Host "--- detached (formerly pinned) install: fast-forwards onto main ---"
New-Case 'detached'
$f0 = $script:FAIL
Gs @('checkout', '--quiet', 'brainstem-v0.6.19') | Out-Null
$F = Publish-Commit 'F'
Run-Installer
Check "HEAD is now origin/main, on branch main" { ((Head-Of) -eq $F) -and ((Gs @('symbolic-ref', '--short', 'HEAD')) -eq 'main') }
Check "reports the upgrade truthfully" { (Has "[OK] Upgrade complete: ") -and (Has "-> v0.6.20 ($(Short $F))") -and (Lacks "Update failed") }
Check "custom agent and .env survived" { (Test-Path (SrcFile 'agents\my_custom_agent.py')) -and (Read-Text (SrcFile '.env')).Contains('USER-ENV') }
Check "edited soul.md survived" { (Read-Text (SrcFile 'soul.md')).Contains('USER-SOUL-EDIT') }
Check-UpgradeClaim
Show-LogOnFail $f0

# -- 9. Pinned install keeps working exactly as before -------------------------
Write-Host "--- pinned install: unchanged behaviour ---"
New-Case 'pinned'
$f0 = $script:FAIL
$P = G @('-C', $script:UP, 'rev-parse', 'brainstem-v0.6.19')
Run-Installer -Pin 'v0.6.19'
Check "exits 0" { $script:RC -eq 0 }
Check "skips the commit check" { Lacks "Checking for updates" }
Check "checks out the pinned tag" { ((Head-Of) -eq $P) -and (Has "[OK] Checked out brainstem-v0.6.19") }
Check "custom agent and .env survived" { (Test-Path (SrcFile 'agents\my_custom_agent.py')) -and (Read-Text (SrcFile '.env')).Contains('USER-ENV') }
Show-LogOnFail $f0

# -- 10. VERSION missing, online, same commit: repaired -----------------------
Write-Host "--- VERSION file missing (online): restored, not called an upgrade ---"
New-Case 'noversion'
$f0 = $script:FAIL
$A = Head-Of
Remove-Item (SrcFile 'VERSION')
Run-Installer
Check "exits 0" { $script:RC -eq 0 }
Check "VERSION is back and HEAD is unchanged" { (Test-Path (SrcFile 'VERSION')) -and ((Head-Of) -eq $A) }
Check "reports the repair truthfully" { (Has "[OK] Restored the missing rapp_brainstem/VERSION from $(Short $A) (v0.6.20)") -and (Has "[OK] Install repaired: v0.6.20 ($(Short $A))") -and (Lacks "Update failed") -and (Lacks "Upgrade complete") }
Check "user files survived" { ((Read-Text (SrcFile 'soul.md')).Contains('USER-SOUL-EDIT')) -and ((Read-Text (SrcFile '.env')).Contains('USER-ENV')) -and (Test-Path (SrcFile 'agents\my_custom_agent.py')) }
Check-UpgradeClaim
Show-LogOnFail $f0

# -- 11. VERSION missing and offline: truthful, untouched, launched -----------
Write-Host "--- VERSION file missing (offline): truthful, untouched, launched ---"
New-Case 'offnover'
$f0 = $script:FAIL
$A = Head-Of
Remove-Item (SrcFile 'VERSION')
Rename-Item -Path $script:BARE -NewName 'origin.git.unreachable'
$BEFORE = Snapshot
Run-Installer
Check "exits 0 and launches the install as it is" { ($script:RC -eq 0) -and (Has "STUB launch at $A") }
Check "says the check failed and nothing was changed" { (Has "[red]  [X] Could not check for updates: fatal:") -and (Has "Nothing was changed - starting your current install (v?, $(Short $A)).") }
Check "install untouched" { ((Snapshot) -eq $BEFORE) -and (-not (Test-Path (SrcFile 'VERSION'))) }
Show-LogOnFail $f0

# -- 12. The release ships a file the user already has (untracked): updated ---
Write-Host "--- the release ships an agent the user already has: updated, theirs kept ---"
New-Case 'collide'
$f0 = $script:FAIL
Write-Text (SrcFile 'agents\weather_agent.py') "class Weather: pass  # USER-WEATHER`n"
Write-Text (Join-Path $script:UP 'rapp_brainstem\agents\weather_agent.py') "class Weather: pass  # SHIPPED-WEATHER`n"
Write-Text (Join-Path $script:UP 'rapp_brainstem\brainstem.py') "print(`"brainstem W`")`n"
G @('-C', $script:UP, 'add', '-A') | Out-Null
G @('-C', $script:UP, 'commit', '--quiet', '-m', 'ship weather_agent.py') | Out-Null
G @('-C', $script:UP, 'push', '--quiet', $script:BARE, 'main') | Out-Null
$W = G @('-C', $script:UP, 'rev-parse', 'HEAD')
Run-Installer
Check "HEAD is now origin/main" { ((Head-Of) -eq $W) -and (Read-Text (SrcFile 'brainstem.py')).Contains('brainstem W') }
Check "the user's bytes are kept over the shipped copy" { (Read-Text (SrcFile 'agents\weather_agent.py')).Contains('USER-WEATHER') }
Check "the release's copy is in git" { (Gs @('show', 'HEAD:rapp_brainstem/agents/weather_agent.py')).Contains('SHIPPED-WEATHER') }
Check "says so, naming the file" { Has "[OK] Kept your own rapp_brainstem/agents/weather_agent.py in place of the copy this release ships; the release's copy is in git" }
Check "reports the upgrade truthfully" { (Has "[OK] Upgrade complete: v0.6.20 (") -and (Has "-> v0.6.20 ($(Short $W))") -and (Lacks "Update failed") }
Check "other user files survived; nothing left set aside" {
    ((Read-Text (SrcFile 'soul.md')).Contains('USER-SOUL-EDIT')) -and (Test-Path (SrcFile 'agents\my_custom_agent.py')) -and (@(Get-ChildItem -Path (Join-Path $script:CASE 'tmp') -Filter 'brainstem-aside-*' -ErrorAction SilentlyContinue).Count -eq 0)
}
Check-UpgradeClaim
Run-Installer
Check "the next run is up to date (never stuck), theirs still kept" { (Has "[OK] Already up to date (v0.6.20, $(Short $W))") -and (Read-Text (SrcFile 'agents\weather_agent.py')).Contains('USER-WEATHER') }
Show-LogOnFail $f0

# -- 13. Same, but the update fails part-way: everything put back exactly ------
Write-Host "--- the release ships an agent the user has, update fails part-way: restored exactly ---"
New-Case 'collidefail'
$f0 = $script:FAIL
$A = Head-Of
Write-Text (SrcFile 'agents\weather_agent.py') "class Weather: pass  # USER-WEATHER`n"
Write-Text (Join-Path $script:UP 'rapp_brainstem\agents\weather_agent.py') "class Weather: pass  # SHIPPED-WEATHER`n"
Write-Text (Join-Path $script:UP 'rapp_brainstem\web\index.html') "<html>W</html>`n"
G @('-C', $script:UP, 'add', '-A') | Out-Null
G @('-C', $script:UP, 'commit', '--quiet', '-m', 'ship weather_agent.py, change web') | Out-Null
G @('-C', $script:UP, 'push', '--quiet', $script:BARE, 'main') | Out-Null
$BEFORE = Snapshot
$STATUS_BEFORE = Gs @('status', '--porcelain', '--untracked-files=all')
$lock = [System.IO.File]::Open((SrcFile 'web\index.html'), [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
try { Run-Installer } finally { $lock.Close() }
$restored = (((Snapshot) -eq $BEFORE) -and ((Gs @('status', '--porcelain', '--untracked-files=all')) -eq $STATUS_BEFORE))
Write-Host "    (install restored exactly: $restored)"
Check "says the update failed, in red" { Has "[red]  [X] Update failed: " }
Check "the message is exactly what the state supports" {
    if ($restored) {
        (Has "[red]      Nothing was changed - keeping your current install (v0.6.20, $(Short $A)).") -and (Lacks "could not be put back")
    } else {
        (Has "could not be put back exactly as it was") -and (Lacks "Nothing was changed")
    }
}
Check "install exactly as before, untracked files included" { $restored }
Check "the user's own file is back, byte for byte" {
    $t = Read-Text (SrcFile 'agents\weather_agent.py')
    $t.Contains('USER-WEATHER') -and (-not $t.Contains('SHIPPED'))
}
Check "nothing left set aside; never claims success" {
    (@(Get-ChildItem -Path (Join-Path $script:CASE 'tmp') -Filter 'brainstem-aside-*' -ErrorAction SilentlyContinue).Count -eq 0) -and (Lacks "Upgrade complete") -and (Lacks "Kept your own")
}
Show-LogOnFail $f0

# -- 14. The release renames a shipped agent by case only: git's own rename ---
Write-Host "--- the release renames a shipped agent by case only: updated, never called the user's ---"
New-Case 'caserename'
$f0 = $script:FAIL
Write-Text (Join-Path $script:UP 'rapp_brainstem\agents\Hacker_News_agent.py') "class HN: pass  # v1`n"
G @('-C', $script:UP, 'add', '-A') | Out-Null
G @('-C', $script:UP, 'commit', '--quiet', '-m', 'ship Hacker_News_agent.py') | Out-Null
G @('-C', $script:UP, 'push', '--quiet', $script:BARE, 'main') | Out-Null
Gs @('fetch', '--quiet', 'origin') | Out-Null
Gs @('merge', '--quiet', '--ff-only', 'origin/main') | Out-Null
G @('-C', $script:UP, 'rm', '--quiet', '--cached', 'rapp_brainstem/agents/Hacker_News_agent.py') | Out-Null
Remove-Item (Join-Path $script:UP 'rapp_brainstem\agents\Hacker_News_agent.py')
Write-Text (Join-Path $script:UP 'rapp_brainstem\agents\hacker_news_agent.py') "class HN: pass  # v2 FIXED`n"
G @('-C', $script:UP, 'add', '-A') | Out-Null
G @('-C', $script:UP, 'commit', '--quiet', '-m', 'rename to hacker_news_agent.py, by case only') | Out-Null
G @('-C', $script:UP, 'push', '--quiet', $script:BARE, 'main') | Out-Null
$R = G @('-C', $script:UP, 'rev-parse', 'HEAD')
Run-Installer
Check "precondition: the clone has core.ignorecase=true" { (Gs @('config', '--bool', 'core.ignorecase')) -eq 'true' }
Check "the update lands" { ((Head-Of) -eq $R) -and (Has "[OK] Upgrade complete: ") -and (Lacks "Update failed") }
Check "the release's new copy is on disk" {
    ((Read-Text (SrcFile 'agents\hacker_news_agent.py')).Contains('v2 FIXED')) -and ((Gs @('status', '--porcelain', '--untracked-files=no', '--', 'rapp_brainstem/agents')) -eq '')
}
Check "never calls the shipped file the user's own" { Lacks "Kept your own" }
Check-UpgradeClaim
Show-LogOnFail $f0

} catch {
    $script:FAIL++
    Write-Host "  [FAIL] test harness error: $($_.Exception.Message)"
} finally {
    Remove-Item -Recurse -Force $Work -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host "=== update decision (install.ps1): $($script:PASS) passed, $($script:FAIL) failed ==="
if ($script:FAIL -ne 0) { exit 1 }
exit 0
