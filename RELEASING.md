# Releasing — how changes reach production without breaking it

> `main` **is** production. The install one-liners pull from it the moment you push.
> There is no staging environment between you and every user's machine — so we built
> one: the **preflight gate**. Nothing merges to `main` without passing it.
>
> Treat this repo like a kernel: userspace never breaks. "Userspace" here means
> the `/chat` request/response contract, the installer one-liners, the on-disk
> layouts (`~/.brainstem`, `.env`, `.copilot_token`, `.brainstem_data/`), and the
> agent contract (`*_agent.py` + `BasicAgent` + `perform()`). A release may fix,
> harden, or polish — it may never change what users and agents already rely on.

## The pipeline at a glance

```
branch  →  local checks  →  local preflight  →  push branch  →  CI preflight  →  release  →  served
 (never    (pytest, syntax)  (real install      (never main)    (7 fresh VMs:     (tag + merge  (Pages bytes
  main)                       in a sandbox,                      win/mac/linux      to main)      = the tag's,
                              then a COPY of                     × fresh/upgrade)                 then field
                              each real install:                                                  again)
                              ring `field`)
```

The release controller, `tools/controllers/grail_release_agent.py`, runs these
steps as rings for one exact commit and refuses each ring until the ones before it
are green: candidate, local, ring0, ring2, **field**, cards, review, ci; then
`action=ready`. Its docstring lists every rule it enforces.

Every stage runs the **real, unmodified installers** — the same bytes users run —
against the candidate branch masquerading as `main` (a local bare repo + a
`git url.insteadOf` rewrite). The sacred one-liners are never edited for testing.

## 0. Version and update rules

These four rules exist because version numbers were reused and releases went
untagged (0.6.17–0.6.19), and installers that compared numbers could not tell.

1. **Numbers only go up.** `rapp_brainstem/VERSION` must be strictly greater than
   every number ever released: every version tag (its name and the VERSION in its
   tree), every VERSION `main` has ever carried, and the burned numbers below. A
   number is used once, for one set of bytes. Burned numbers (released without a
   tag, or otherwise taken) — never use them again:

   | Number | Why it is burned |
   |--------|------------------|
   | 0.6.17 | reached `main` untagged, then `main` was reverted to 0.6.16 |
   | 0.6.18 | reached `main` untagged, then `main` was reverted to 0.6.16 |
   | 0.6.19 | reached `main` untagged, then `main` was reverted to 0.6.16 |
   | 1.0.0  | the tag `v1.0.0` already exists and marks a 0.6.0 tree |

   `tests/test_version_monotonic.sh` enforces this (it runs inside
   `tests/test_installer.sh`, locally and in CI). The only allowed equality is the
   release itself: HEAD is the tagged commit, or HEAD is `origin/main`. So a branch
   must carry its new number **before it is pushed** — bump VERSION in the
   branch's first commit (step 1); CI refuses a branch whose VERSION is not above
   `main`'s. When you burn a number, add it to `BURNED` in that test and to the
   table above (1.0.0 is held there by `MISNAMED_TAGS` instead: it can never be
   used, but it need not be exceeded).
2. **Every release is tagged `vX.Y.Z` on the release merge commit** — the commit on
   `main` whose VERSION is X.Y.Z (step 6). The same commit also gets
   `brainstem-vX.Y.Z`, the form the aibast channel (step 9) and existing `--version`
   pins resolve. Tags are never moved or deleted.
3. **Updates are decided by commit, not by number.** An unpinned install fetches
   `origin/main` and compares it with its own HEAD: the same commit means "already up
   to date"; a HEAD that is a strict ancestor of `origin/main` is updated —
   whatever the VERSION files say. VERSION is only shown in messages. So **anything
   merged to `main` reaches every install that is behind `main` on its next run**,
   bumped or not; that is why rule 1 is enforced.
   An install with commits of its own that aren't on `main` (ahead of it, or
   diverged), or with no history in common with `main`, is **not updated**: it is
   left exactly as it is, the installer says so in one line, and it starts as it is.
   An update is a fast-forward only — `git merge --ff-only`, or `git checkout -B main`
   for a detached (formerly pinned) HEAD; if that local `main` has commits of its
   own, only HEAD moves. Never `git pull` (it obeys `pull.rebase`), never a reset
   onto the target, so no commit of the user's is ever dropped. Edits to tracked
   files are stashed only if there are any and popped back; if any of them clashes
   with the update, none is re-applied (the tree is the release's), and the
   installer says so and that all of them are in `git stash`. A file of the
   user's own (untracked or ignored) at a path the target adds — say an agent with
   the name of one the release now ships — is moved aside before the fast-forward
   and put back over the shipped copy afterwards, and the installer names it (the
   release's copy stays in git). So an update keeps the user's changes to shipped
   files, including a shipped agent they replaced or deleted, unless one of them
   clashes; then every one of them is left in `git stash` and the release's copies
   are used. Paths git tracks (ignoring case on a case-insensitive filesystem, so a
   case-only rename stays git's) are never set aside.
   An update only reports success when HEAD then equals `origin/main`. A failed
   fetch or update is printed in red with git's reason and is never reported as
   success. When a step fails, the installer puts the checkout back (HEAD, branch,
   tracked edits, stash) and checks it before printing "Nothing was changed"; if it
   cannot, it says what state the checkout is in and whether the edits are in
   `git stash`. The check decides, not the restore commands: an update that failed
   before changing anything (say on a stale `.git/index.lock`, where the restore
   commands fail too) says "Nothing was changed". When git's `index.lock` is there,
   the installer names it and says it can be removed if no git program is running;
   it never removes it. `--version vX.Y.Z` pins still check out the tag, as before.
4. **Code changes only in the update step.** Launch never pulls or fetches. The
   installers change `~/.brainstem/src` in one place (`check_for_upgrade` +
   `install_brainstem` in `install.sh`; `Check-ForUpgrade` + `Install-Brainstem` in
   `install.ps1`), and that place verifies what it installed.

## 1. Branch

```bash
git checkout -b fix/whatever origin/main
echo X.Y.Z > rapp_brainstem/VERSION   # the next unused number (rule 1), first commit
```

Never commit to `main`. Never push to `main` except the release merge (step 6).

## 2. Local checks (seconds)

```bash
cd rapp_brainstem
~/.brainstem/venv/bin/python -m pytest tests/ -q
bash -n ../install.sh && bash ../tests/test_installer.sh
```

The installer test suite also runs `test_version_monotonic.sh` (rule 1) and
`test_update_decision.sh`, which drives the real `install.sh` update step against
local git repos, run the way users run it (no `-u`, no pipefail): same commit (no
update), a new commit with the same VERSION (updates), local commits ahead,
diverged, or with no common history (untouched), `pull.rebase=true` (still a pure
fast-forward), edits that clash with the update (kept in the stash, said so), an
untracked agent the release now ships (updated, the user's copy kept and named;
put back exactly when the update fails), a failed fetch, a failed or part-way
update (red error, install put back and checked), a restore that itself fails
(said so), offline with VERSION missing, and pins. It also checks statically that
`install.ps1` uses an ancestor check and a fast-forward and never resets onto
`origin/main`. `install.ps1` itself is run by `tests/test_update_decision.ps1`,
the Windows twin of the same update paths, under Windows PowerShell 5.1 in CI
(the `ps-update-decision` job); it cannot run on macOS or Linux.

The installer test suite includes `test_preflight_local.sh`, an offline regression:
installer launch, port binding, HTTP responses, process liveness, and signals are
stubbed. It does not install anything, open a listener, use real auth, or signal
host processes. Run it alone from the repo root with
`bash tests/test_preflight_local.sh`.

If you touched a `.ps1`, parse it (any pwsh, or let CI's PS 5.1 analyzer catch it):

```powershell
[System.Management.Automation.Language.Parser]::ParseFile("install.ps1",[ref]$null,[ref]$e); $e
```

## 3. Local preflight (~3 minutes)

```bash
bash tests/preflight_local.sh fresh            # factory-machine install of this checkout
bash tests/preflight_local.sh upgrade          # production user upgrading to this checkout
bash tests/preflight_local.sh upgrade --auth   # + a REAL authenticated /chat round-trip
```

This installs the current checkout through the real `install.sh` inside a throwaway
`$HOME` in `/tmp`, on a per-run free IPv4 loopback port. Set `PREFLIGHT_PORT=7091`
to request a specific port; an invalid or occupied port fails **before** sandbox
setup or installation. Probes use `127.0.0.1` directly and bypass HTTP proxies.
The installer's `lsof` is shimmed out inside the sandbox, and git's global config
is pinned to a sandbox file rather than your real HOME or XDG config.

An empty installer log or a dead installer wrapper fails preflight, even if a
stale server answers `/health`. The exact launched wrapper must still be a running
child before and after a successful health probe, and before the final result.
The PTY wrapper flushes each log write so buffered output is not mistaken for an
empty installer log.
It asserts: server boots, `/health` reports the candidate version and bundled agents,
the web UI serves, `/chat` fails as JSON (never a crash), and — in `upgrade` — that a
custom agent, an edited `soul.md`, and an edited `.env` all **survive the upgrade**.

`--auth` copies your real Copilot token into the sandbox for one true end-to-end
`/chat` answer. The token never leaves the sandbox; the sandbox is disposable.

Cleanup signals only the still-tracked installer wrapper; it never finds or kills
a process by port. If the wrapper exits or a descendant detaches, preflight cannot
portably prove ownership of the orphan and leaves it alone. Inspect retained logs
and stop only processes you can independently identify. The free-port check
releases its socket before launch, so it is not an atomic port reservation.

### Real machines: ring `field`

Every install the steps above use is one we built. v0.6.20 passed all of them, and
the first run of the public one-liner on a copy of the owner's real install still
found three problems: the install's `origin` was another repository (so no release
of ours would ever reach it), a 42-hour-old `.git/index.lock` made the update fail,
and the failure message was wrong. So a real machine is a ring:

```bash
python3 tools/controllers/grail_release_agent.py action=run repo=. ring=field
# installs="~/.brainstem /other/install"   real install roots (default ~/.brainstem)
# installer=/path/install.sh               default: this checkout's install.sh
# ack_not_following=/path                  an install you know won't get this release
```

For each install it only **reads** the real one (remote, HEAD, locks), makes a
copy-on-write copy under the temp dir (`cp -c`; elsewhere it refuses a full copy
unless `allow_copy=yes`), and runs the installer on the copy with a fake `HOME`
and a free port that is never 7071. Shims make `lsof` find nothing (the real server
on 7071 is never stopped), `open` do nothing, and `curl` refuse GitHub sign-in and
send `localhost:7071` to the test port. When `/health` answers, it stops only the
listener in its own session, then its own process group. It refuses when:

- the installer's words disagree with the copy ("Nothing was changed" while HEAD
  or status moved; "Upgrade complete: vX (sha)" the copy is not on; "may be a mix"
  when nothing changed);
- an install would not receive the release (its origin is not
  kody-w/rapp-installer, or it is pinned elsewhere), unless you pass
  `ack_not_following=<path>`, which goes into the evidence;
- the update fails on the machine's own broken state (a stale git lock, an
  unfinished merge), named so you can fix the machine.

## 4. Push the branch → CI preflight (~10 minutes, 7 real machines)

```bash
git push -u origin fix/whatever
gh run watch   # or watch the "preflight" workflow in the Actions tab
```

`.github/workflows/preflight.yml` runs automatically on every non-main push:

| Job | What it proves |
|-----|----------------|
| `static` | bash + PowerShell syntax, **PS 5.1 compatibility** (what Windows users actually run), py_compile, full pytest suite |
| `e2e` win/mac/linux × fresh | The one-liner takes a **factory VM** all the way to a serving brainstem |
| `e2e` win/mac/linux × upgrade | An **existing production install** upgrades cleanly; user agents/soul/.env survive |

The e2e jobs run `install.ps1` under **Windows PowerShell 5.1** (not pwsh) because
that is what `irm | iex` uses on a stock Windows machine. GitHub auth endpoints are
black-holed in the VM's hosts file, which also proves the installer degrades
gracefully with no network to GitHub auth (it must skip to launch, never hang or die).

**All 7 jobs green = the branch is releasable.** Any red = fix on the branch, push
again. `main` was never at risk.

## 5. Optional: manual wild check

For risky changes, before merging:

- Drive the candidate's web UI by hand. `bash tests/preflight_local.sh fresh` keeps
  the sandbox **files** on disk (its path is printed at the end) and signals its
  tracked installer wrapper on exit. After confirming the requested port is free,
  relaunch the sandbox server, then click around:

  ```bash
  S=/tmp/brainstem-preflight-XXXXXX/home   # printed by the preflight run
  HOME="$S" PORT=7091 "$S/.brainstem/venv/bin/python" "$S/.brainstem/src/rapp_brainstem/brainstem.py"
  ```

  Open `http://localhost:7091` — chat, switch models, open the panels.
- Re-run the Windows leg on demand: `gh workflow run preflight --ref fix/whatever`.

## 6. Release (the only push to main)

```bash
VERSION=X.Y.Z   # already in rapp_brainstem/VERSION since the branch's first commit (rule 1)
test "$(cat rapp_brainstem/VERSION)" = "$VERSION"
cp install.sh docs/install.sh              # GitHub Pages serves docs/ — the advertised
cp install.ps1 docs/install.ps1            # one-liners pull THESE mirrors, so a release
cp install.cmd docs/install.cmd            # touching an installer must sync them
cp install.command docs/install.command
git commit -am "release: v$VERSION"        # skip if the mirrors were already in sync
git push                                   # CI preflight runs once more on the final bytes

git checkout main && git pull origin main
git merge --no-ff fix/whatever -m "release: v$VERSION"
git tag "v$VERSION"                        # on the merge commit (rule 2)
git tag "brainstem-v$VERSION"              # same commit; the aibast channel and pins use it
bash tests/test_version_monotonic.sh       # HEAD is now the tagged release: rule 1 must pass
git push origin main "v$VERSION" "brainstem-v$VERSION"
```

Rules:
- `rapp_brainstem/VERSION` is above every released number (rule 1). Installed
  machines do NOT use it to decide: they update whenever their commit is behind
  `origin/main` (rule 3). The number is what users and `/health` see.
- Every release gets a `vX.Y.Z` tag and a `brainstem-vX.Y.Z` tag, both on the
  release merge commit (rule 2). Tags are never moved or deleted.
- Merge only a branch whose **final commit** passed the full preflight.
- The advertised one-liner (`kody-w.github.io/rapp-installer/install.sh`) is GitHub
  Pages serving `docs/install.sh` — a byte-for-byte mirror of the root installer.
  If the mirrors drift, users install different bytes than the repo tests.

## 7. Post-release smoke (~3 minutes)

Immediately after pushing, verify production the way a user experiences it:

```bash
git checkout main
bash tests/preflight_local.sh fresh    # this checkout == production now
```

then confirm the served one-liner is the release's bytes, and run it on copies of
the real installs:

```bash
python3 tools/controllers/grail_release_agent.py action=served repo=. tag="brainstem-v$VERSION"
```

`served` refuses until the `install.sh` that GitHub Pages serves
(`kody-w.github.io/rapp-installer/install.sh`, read with a cache-busting query)
has the same sha256 as the tagged release's `install.sh`. The Pages copy can lag
`main` by a few minutes, so run it again until it passes. It then runs ring
`field` with exactly those served bytes, and each real install that follows
rapp-installer must land on the tag's VERSION. The result is recorded in the
evidence file against the tagged commit.

## 8. If production breaks anyway — rollback

Two independent levers, use either or both:

**Roll main back (fixes all future installs/upgrades):** a rollback is a new
release. Revert, give it the next unused number (rule 1), tag it (rule 2):

```bash
git checkout -b revert/vX.Y.Z origin/main
git revert -m 1 <merge-commit>
echo X.Y.Z+1 > rapp_brainstem/VERSION   # never the old number: 0.6.17–0.6.19 were burned that way
git commit -am "release: vX.Y.Z+1 — revert vX.Y.Z"
# then steps 2–6 as for any release (preflight, merge, tag vX.Y.Z+1 + brainstem-vX.Y.Z+1)
```

Never rewind `main` (`git reset` + force-push). Installs follow `main` by commit
(rule 3): a revert moves `main` forward, so every install takes it on its next
run. Both installers update by fast-forward only, which never moves an install
backwards: an install that already has the newer commit is ahead of a rewound
`main`, so it is not updated (the installer says it has commits that aren't on
main) and keeps the bad code.

**Pin an affected user to a known-good version (fixes one machine now):**

```bash
curl -fsSL https://kody-w.github.io/rapp-installer/install.sh | bash -s -- --version vX.Y.Z
```

Tags make every past release reinstallable forever. That is the safety net that
makes shipping polish low-fear: the worst bad push costs one `git revert` plus a
few minutes, not the product.

## 9. Downstream: the aibast pre-release channel

This repo is the **pre-release channel** for
[microsoft/aibast-agents-library](https://github.com/microsoft/aibast-agents-library).
That repo is the hardened, Microsoft-branded distribution: it wraps this brainstem
in 100+ one-click industry agents, the `rapp_ai/` Azure Function tier, an
auto-built `registry.json`, and Microsoft's OSS compliance layer. We ship here
first — where the preflight gate and tags live — and the brainstem flows
downstream on our schedule.

**The channel is strictly one-way and tag-driven.** aibast consumes tagged
releases (`brainstem-vX.Y.Z`), never `main`-tip. Nothing from aibast flows back:
its industry stacks, `rapp_ai/`, registry, README/index.html/CLAUDE.md, and
compliance files are downstream-owned and this repo never carries them.

The divergence between the two repos is exactly three layers, so the sync is
mechanical (see `tools/aibast.manifest`):

| Layer | What | Sync behavior |
|-------|------|---------------|
| 1. Shared core | `rapp_brainstem/`, root installers, `deploy.*`, `azuredeploy.json`, `community_rapp/`, `blog.html`, `release-notes.html`, `skill.md`, installer tests | copied verbatim |
| 2. Mechanical rewrite | two URL stems: `kody-w/rapp-installer` → `microsoft/aibast-agents-library` and the `.github.io` Pages host | `sed` rewrite on every synced file |
| 3. Downstream-only | industry stacks, `rapp_ai/`, `registry.json`, compliance files, aibast's README/index.html/CLAUDE.md, AIBAST disclaimers | **never touched** — drift is reported, not overwritten |

Deltas that the rewrite can't express (e.g. aibast's Tier-2 installer cloning
`rapp_ai/` instead of `CommunityRAPP`) live as patches in the **downstream**
checkout at `.sync/patches/*.patch`; the sync re-applies them and fails loudly
if one no longer applies.

To cut a downstream sync after tagging a release here:

```bash
git checkout brainstem-vX.Y.Z                 # the channel ships tags, not tip
tools/sync-to-aibast.sh /path/to/aibast-agents-library
# inspect `git status` in the target, then in that checkout:
cd /path/to/aibast-agents-library
git checkout -b sync/brainstem-vX.Y.Z
bash tests/test_installer.sh && (cd rapp_brainstem && python3 -m pytest -q)
git commit -am "sync: brainstem vX.Y.Z from rapp-installer"
git push -u origin sync/brainstem-vX.Y.Z      # push to a fork; open a PR upstream
```

The script regenerates aibast's `docs/` Pages mirrors from the just-synced
installers and guards that no `kody-w/rapp-installer` reference survives the
rewrite — the two failure modes that have bitten past hand-built syncs.

## Why this works

- **The test artifact is the production artifact.** Preflight never tests a copy of
  the logic — it executes `install.sh` / `install.ps1` byte-for-byte as users will.
- **Both user populations are covered.** `fresh` = the next new user; `upgrade` = every
  existing user. The upgrade leg asserts their files survive, which is the promise
  that matters most.
- **Windows is first-class.** PS 5.1 syntax gating + a real PS 5.1 end-to-end install
  on every push, because most users are on the PowerShell path.
- **Failure modes are rehearsed.** Auth endpoints are deliberately unreachable in CI;
  a candidate that hangs or dies without GitHub auth fails preflight.
