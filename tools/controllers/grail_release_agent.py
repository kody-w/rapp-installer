"""GrailRelease: the Brainstem kernel's release process, as a controller.

Reading this file tells you the rigor; running it enforces it. Every rule below is a refusal in code,
not advice. It was written from the steps that passed by hand for v0.6.20 (rapp-installer PR #57).

The rings, in order, each for ONE exact commit:

    candidate   the tree is committed and clean, not on main, and VERSION is above every released or burned number
    local       the kernel test suite, the long random-sequence stress run, `bash -n` on every shell installer
                and test script, and tests/test_installer.sh (PowerShell is parsed by CI's static job)
    ring0       the real installer in a sandbox: a fresh install and an upgrade of this checkout
    ring2       real upgrades from each released baseline to this candidate
    field       the installer run on a copy-on-write copy of each REAL install on this machine (default
                ~/.brainstem), with the real server and port left alone; its words must match what happened
    cards       real RAR agent cards insert and answer in a fresh Brainstem
    review      an independent review of exactly this commit, reporting no confirmed bug
    ci          every check on the pull request, for exactly this commit, has passed
    ready       all of the above are green for the same commit; then it says so, with the evidence

After the release, one more step that is not a ring (it is evidence for the tagged commit):

    served      refused until the install.sh that GitHub Pages serves is byte-for-byte the tagged release's;
                then ring `field` runs with exactly those served bytes, and each real install must land on
                the release's VERSION

Rules, learned the hard way during v0.6.20:
  * A ring never runs until every ring before it is green for this exact commit.
  * Evidence is for a commit, never a branch: a new commit starts over from `candidate`.
  * Never test or review a tree that is still changing: a dirty tree, or HEAD moving during a ring, voids that ring.
  * Evidence is appended, never edited (one JSON line per result, in the evidence file).
  * The reviewer is never the builder, and reports its own findings: `review` records a report file that names
    this commit and says it found no confirmed bug. The controller reads it; it does not write it.
  * When review rounds keep finding new edge cases in one feature, cut the feature: that is a human decision,
    so the controller only refuses `ready`; it never decides what ships.
  * It never merges, tags, pushes to main, or takes any other step that is the owner's.

Rules, learned the hard way after v0.6.20 (the first run of the public one-liner on a copy of the owner's
real install, after every ring had passed on installs we built ourselves):
  * A real machine is a ring. `field` runs the installer on a copy of each real install, never the install.
  * The installer's words must match what happened: "Nothing was changed" while HEAD or status moved, an
    "Upgrade complete: vX (sha)" the copy is not on, or "may be a mix" when nothing changed, is a refusal.
  * A real install that would not receive the release (its origin is not kody-w/rapp-installer, or it is
    pinned elsewhere) is a refusal, unless the owner says so for that path: ack_not_following=<path>.
    The acknowledgement is written into the evidence.
  * A real install in a broken state of its own (a stale git lock, an unfinished merge) that makes the
    update fail is a refusal that names the state, so the owner sees the machine needs attention.
  * Safety, as refusals: the real install is only read (remote, HEAD, locks); copies are copy-on-write and
    only under the temp dir; the test server never runs on 7071; only the processes it started are stopped.
"""
import hashlib
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request
from datetime import datetime, timezone

try:
    from agents.basic_agent import BasicAgent
except ImportError:  # run outside a Brainstem
    class BasicAgent:
        def __init__(self, name=None, metadata=None):
            self.name, self.metadata = name, metadata

RINGS = ["candidate", "local", "ring0", "ring2", "field", "cards", "review", "ci"]
BURNED = ["0.6.17", "0.6.18", "0.6.19"]          # numbers reused before; never again
REAL_PORT = 7071                                  # the owner's running Brainstem: never touched
SERVED_URL = "https://kody-w.github.io/rapp-installer/install.sh"
FOLLOWS = re.compile(r"github\.com[:/]+kody-w/rapp-installer(?:\.git)?/?$", re.I)
ANSI = re.compile(r"\x1b\[[0-9;]*m")
# Shims for a run on a copy: the real server on 7071 is never found or killed, no browser opens,
# GitHub sign-in is never reached, and the installer's own localhost:7071 checks go to the test port.
SHIMS = {
    "lsof": "#!/bin/bash\nexit 0\n",
    "open": "#!/bin/bash\nexit 0\n",
    "xdg-open": "#!/bin/bash\nexit 0\n",
    "curl": ("#!/bin/bash\nargs=()\nfor a in \"$@\"; do\n"
             "  case \"$a\" in *github.com/login/*) exit 6 ;; esac\n"
             "  args+=(\"${a//localhost:7071/127.0.0.1:__PORT__}\")\ndone\n"
             "exec __CURL__ \"${args[@]}\"\n"),
}


def _now():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def _run(cmd, cwd, timeout=3600, env=None):
    r = subprocess.run(cmd, cwd=cwd, shell=isinstance(cmd, str), capture_output=True, text=True,
                       timeout=timeout, env=env)
    return r.returncode, (r.stdout + r.stderr)[-4000:]


def _git(repo, *args):
    code, out = _run(["git", "-C", repo, *args], repo, timeout=120)
    if code:
        raise RuntimeError(f"git {' '.join(args)}: {out.strip()}")
    return out.strip()


def _ver(s):
    return tuple(int(x) for x in re.findall(r"\d+", s)[:3])


class GrailReleaseAgent(BasicAgent):
    def __init__(self):
        self.name = "GrailRelease"
        self.metadata = {
            "name": self.name,
            "description": ("Run the Brainstem kernel release rings for one exact commit, in order, refusing any ring "
                            "until the ones before it are green for that commit, and report readiness with evidence. "
                            "Never merges or tags."),
            "parameters": {
                "type": "object",
                "properties": {
                    "action": {"type": "string", "enum": ["status", "run", "ready", "served"],
                               "description": ("status: evidence so far; run: run one ring; ready: the final verdict; "
                                               "served: after the release, check what Pages serves and run field with it")},
                    "repo": {"type": "string", "description": "path to the rapp-installer checkout of the candidate"},
                    "ring": {"type": "string", "enum": RINGS, "description": "the ring to run (action=run)"},
                    "evidence": {"type": "string", "description": "evidence file (default: <repo>/../release-evidence.jsonl)"},
                    "review_report": {"type": "string", "description": "path to the reviewer's report (ring=review)"},
                    "pr": {"type": "string", "description": "pull request number on kody-w/rapp-installer (ring=ci)"},
                    "baselines": {"type": "string", "description": "space-separated released commits to upgrade from (ring=ring2)"},
                    "ring2_script": {"type": "string", "description": "path to the real-version upgrade preflight (ring=ring2)"},
                    "cards_cmd": {"type": "string", "description": "command that inserts real cards and prints 'N tool(s) answer' (ring=cards)"},
                    "cards_expected": {"type": "integer", "description": "how many agent cards must answer (ring=cards)"},
                    "installs": {"type": "string", "description": "real install roots, space- or comma-separated (ring=field; default ~/.brainstem)"},
                    "installer": {"type": "string", "description": "the install.sh to run on the copies (ring=field; default the candidate's own)"},
                    "ack_not_following": {"type": "string", "description": "install roots the owner knows will not receive this release (ring=field)"},
                    "allow_copy": {"type": "string", "description": "yes: allow a full copy where copy-on-write is not available (ring=field)"},
                    "scratch": {"type": "string", "description": "where copies go; must be under the temp dir (ring=field)"},
                    "tag": {"type": "string", "description": "the release tag, e.g. brainstem-v0.6.21 (action=served)"},
                },
                "required": ["action", "repo"],
            },
        }
        super().__init__(name=self.name, metadata=self.metadata)

    # ── evidence ──────────────────────────────────────────────────────────────

    def _evidence_path(self, repo, evidence=None):
        return evidence or os.path.join(os.path.dirname(os.path.abspath(repo)), "release-evidence.jsonl")

    def _read(self, path):
        out = []
        try:
            with open(path, encoding="utf-8", errors="replace") as f:
                for line in f:
                    try:
                        out.append(json.loads(line))
                    except ValueError:
                        continue                      # a torn line is skipped, never trusted
        except OSError:
            pass
        return out

    def _append(self, path, entry):
        torn = False
        try:
            with open(path, "rb") as f:
                f.seek(0, 2)
                if f.tell():
                    f.seek(-1, 2)
                    torn = f.read(1) != b"\n"      # a crash left half a line: start on a fresh one
        except OSError:
            pass
        with open(path, "a", encoding="utf-8") as f:
            f.write(("\n" if torn else "") + json.dumps(entry, sort_keys=True) + "\n")
            f.flush()
            os.fsync(f.fileno())

    def _green(self, path, sha):
        """The latest result per ring for this exact commit."""
        last = {}
        for e in self._read(path):
            if e.get("sha") == sha and e.get("ring") in RINGS:
                last[e["ring"]] = e
        return {r: e for r, e in last.items() if e.get("green") is True}

    # ── the tree must hold still ──────────────────────────────────────────────

    def _head(self, repo):
        sha = _git(repo, "rev-parse", "HEAD")
        dirty = _git(repo, "status", "--porcelain")      # untracked files count: a new conftest.py changes what runs
        return sha, dirty

    # ── rings ─────────────────────────────────────────────────────────────────

    def _candidate(self, repo, **_):
        branch = _git(repo, "rev-parse", "--abbrev-ref", "HEAD")
        if branch in ("main", "master", "HEAD"):
            return False, f"on {branch}: a release candidate is a branch, never main"
        version = open(os.path.join(repo, "rapp_brainstem", "VERSION")).read().strip()
        rule = os.path.join(repo, "tests", "test_version_monotonic.sh")
        if os.path.exists(rule):           # the repo's own rule is the authority (it knows the burned list)
            code, out = _run(["bash", rule], repo, timeout=300)
            last = out.strip().splitlines()[-1] if out.strip() else ""
            if code:
                return False, f"tests/test_version_monotonic.sh refused VERSION {version}: {last}"
            return True, f"branch {branch}, VERSION {version}: {last}"
        tags = [t for t in _git(repo, "tag", "--list").split() if re.search(r"\d+\.\d+\.\d+", t)]
        try:
            main_ver = _git(repo, "show", "origin/main:rapp_brainstem/VERSION").strip()
        except RuntimeError:
            main_ver = "0.0.0"
        released = [main_ver] + BURNED + [re.search(r"\d+\.\d+\.\d+", t).group(0) for t in tags]
        top = max(released, key=_ver)
        if _ver(version) <= _ver(top):
            return False, f"VERSION {version} is not above {top} (released, tagged or burned); numbers only go up"
        return True, f"branch {branch}, VERSION {version} > {top}"

    def _local(self, repo, **_):
        rb = os.path.join(repo, "rapp_brainstem")
        py = os.path.expanduser("~/.brainstem/venv/bin/python")
        steps = [
            ("suite", [py, "-m", "pytest", "tests/", "-q", "-p", "no:cacheprovider"], rb),
            ("installers", "for f in *.sh *.command docs/*.sh docs/*.command tests/*.sh; do [ -f \"$f\" ] || continue; "
                           "bash -n \"$f\" || exit 1; done", repo),
            ("installer tests", f"PATH=\"{os.path.dirname(py)}:$PATH\" bash tests/test_installer.sh", repo),
        ]
        stress = os.path.join(rb, "tests", "test_card_drive_stress.py")
        long_path = os.path.join(rb, "tests", "_tmp_long_stress_test.py")
        if os.path.exists(stress):
            steps.append(("long stress", [py, "-m", "pytest", long_path, "-q", "-p", "no:cacheprovider"], rb))
        log = []
        try:
            for label, cmd, cwd in steps:
                if label == "long stress":       # written only now, so the suite above never collects it
                    with open(stress) as f:
                        src = f.read().replace("range(6))", "range(6, 306))")
                    with open(long_path, "w") as f:
                        f.write(src)
                code, out = _run(cmd, cwd)
                tail = out.strip().splitlines()[-1] if out.strip() else ""
                log.append(f"{label}: exit {code}: {tail}")
                if code:
                    return False, "\n".join(log)
        finally:
            if os.path.exists(os.path.join(rb, "tests", "_tmp_long_stress_test.py")):
                os.remove(os.path.join(rb, "tests", "_tmp_long_stress_test.py"))
        return True, "\n".join(log)

    def _sandboxes(self, text):
        return sorted(set(re.findall(r"/tmp/brainstem-preflight-[A-Za-z0-9]+", text)))

    def _cleanup(self, text):
        for d in self._sandboxes(text):        # only the sandboxes this run printed, never a glob
            subprocess.run(["rm", "-rf", d], check=False)

    def _ring0(self, repo, **_):
        log = []
        for scenario in ("fresh", "upgrade"):
            code, out = _run(["bash", "tests/preflight_local.sh", scenario], repo)
            self._cleanup(out)
            result = [l for l in out.splitlines() if "preflight result" in l]
            log.append(f"{scenario}: exit {code}: {result[-1].strip() if result else 'no result line'}")
            if code or not result or " 0 failed" not in result[-1]:
                return False, "\n".join(log)
        return True, "\n".join(log)

    def _ring2(self, repo, baselines="", ring2_script="", **_):
        if not baselines.split() or not ring2_script:
            return False, "ring2 needs the released baselines to upgrade from and the real-version preflight script"
        version = open(os.path.join(repo, "rapp_brainstem", "VERSION")).read().strip()
        log = []
        for base in baselines.split():
            env = dict(os.environ, PREFLIGHT_BASELINE=base)
            code, out = _run(["bash", ring2_script, "upgrade"], repo, env=env)
            self._cleanup(out)
            result = [l for l in out.splitlines() if "preflight result" in l]
            landed = f"upgraded to candidate v{version}" in out
            log.append(f"from {base}: exit {code}: {result[-1].strip() if result else 'no result line'}; "
                       f"{'landed on v' + version if landed else 'did NOT land on v' + version}")
            if code or not result or " 0 failed" not in result[-1] or not landed:
                return False, "\n".join(log)
        return True, "\n".join(log)

    def _cards(self, repo, cards_cmd="", cards_expected=0, **_):
        if not cards_cmd or not cards_expected:
            return False, "cards needs the real-card command and how many agent cards must answer"
        code, out = _run(cards_cmd, repo)
        m = re.search(r"(\d+) tool\(s\) answer", out)
        n = int(m.group(1)) if m else 0
        return n >= int(cards_expected), f"{n} of {cards_expected} agent cards answer"

    def _review(self, repo, review_report="", sha="", **_):
        if not review_report or not os.path.exists(review_report):
            return False, "review needs the reviewer's report file; the controller never writes it"
        text = open(review_report, encoding="utf-8", errors="replace").read()
        if sha[:7] not in text:
            return False, f"the report doesn't name commit {sha[:7]}: it reviewed something else"
        verdict = re.search(r"(?im)^[\s#*>_-]*verdict\s*:?\s*\**\s*:?\s*(.+)$", text)
        if not verdict:
            return False, "the report has no 'Verdict:' line"
        v = verdict.group(1).strip().strip("*_ ").lower()
        # Ready means the word "ready" and nothing else, apart from naming the commit: any other word
        # ("when", "unless", "pending", "(3 bugs below)") qualifies it, and a qualified verdict is not ready.
        bare = re.sub(r"\b[0-9a-f]{7,40}\b|\b(for|at|on|of|commit|to|ship|release)\b|[\s.,!:;()\[\]`*_—–-]+", " ", v).split()
        if bare == ["ready"]:
            return True, f"report {os.path.basename(review_report)}: {verdict.group(1).strip()}"
        if "ready" in bare and "not" not in bare:
            return False, f"report says: {verdict.group(1).strip()} (a qualified verdict is not a ready one)"
        return False, f"report says: {verdict.group(1).strip()}"

    def _ci(self, repo, pr="", sha="", **_):
        if not pr:
            return False, "ci needs the pull request number"
        code, out = _run(["gh", "pr", "view", pr, "--repo", "kody-w/rapp-installer", "--json", "headRefOid,statusCheckRollup"],
                         repo, timeout=120)
        if code:
            return False, f"couldn't read PR {pr}: {out.strip()[-300:]}"
        try:                                   # the JSON object only: gh may print hints after it
            data = json.JSONDecoder().raw_decode(out[out.index("{"):])[0]
        except ValueError as e:
            return False, f"couldn't read gh's answer for PR {pr}: {e}"
        if data.get("headRefOid") != sha:
            return False, f"PR {pr} is at {str(data.get('headRefOid'))[:7]}, not {sha[:7]}: push this commit first"
        checks = data.get("statusCheckRollup") or []
        bad = [c.get("name") or c.get("context") for c in checks
               if (c.get("conclusion") or c.get("state") or "").upper() not in ("SUCCESS", "NEUTRAL", "SKIPPED")]
        if not checks:
            return False, "no checks have run on this commit yet"
        if bad:
            return False, f"not passed yet: {', '.join(str(b) for b in bad)}"
        return True, f"all {len(checks)} checks passed on {sha[:7]}"

    # ── field: real machines ──────────────────────────────────────────────────

    @staticmethod
    def _real(path):
        return os.path.realpath(os.path.expanduser(path))

    @staticmethod
    def _under(path, root):
        path, root = os.path.realpath(path), os.path.realpath(root)
        return path == root or path.startswith(root.rstrip(os.sep) + os.sep)

    def _temp_roots(self):
        roots = {tempfile.gettempdir(), "/tmp"}
        if os.environ.get("TMPDIR"):
            roots.add(os.environ["TMPDIR"])
        return sorted({os.path.realpath(r) for r in roots if os.path.isdir(r)})

    @staticmethod
    def _rgit(src, *args):
        """Read a real install's git: no optional locks, no prompts, never a write."""
        env = dict(os.environ, GIT_OPTIONAL_LOCKS="0", GIT_TERMINAL_PROMPT="0")
        r = subprocess.run(["git", "-C", src, *args], capture_output=True, text=True, timeout=60, env=env)
        return r.stdout.strip() if r.returncode == 0 else ""

    @staticmethod
    def _origin_name(url):
        url = re.sub(r"//[^@/]+@", "//", url or "")            # never repeat credentials in a URL
        m = re.search(r"github\.com[:/]+([^/]+/[^/]+?)(?:\.git)?/?$", url)
        return m.group(1) if m else (url or "none")

    def _broken_state(self, src):
        """A real install's own broken git state, by name (read-only)."""
        gitdir = os.path.join(src, ".git")
        found = []
        for name in ("index.lock", "HEAD.lock", "config.lock", "packed-refs.lock", "shallow.lock",
                     os.path.join("refs", "heads", "main.lock")):
            p = os.path.join(gitdir, name)
            if os.path.lexists(p):
                age = max(0.0, time.time() - os.lstat(p).st_mtime) / 3600
                size = os.lstat(p).st_size
                what = f"{'stale' if age >= 0.25 else 'fresh'} .git/{name} ({int(age)}h+ old{', empty' if not size else ''})"
                found.append(what if age >= 0.25 else what + ": a git program may be running")
        for name, what in (("MERGE_HEAD", "an unfinished merge"), ("rebase-merge", "an unfinished rebase"),
                           ("rebase-apply", "an unfinished rebase or am"), ("CHERRY_PICK_HEAD", "an unfinished cherry-pick"),
                           ("REVERT_HEAD", "an unfinished revert")):
            if os.path.lexists(os.path.join(gitdir, name)):
                found.append(f"{what} (.git/{name})")
        return found

    @staticmethod
    def _git_state(src):
        def q(*a):
            r = subprocess.run(["git", "-C", src, *a], capture_output=True, text=True, timeout=120,
                               env=dict(os.environ, GIT_OPTIONAL_LOCKS="0"))
            return r.stdout.strip() if r.returncode == 0 else ("(failed)" if a[0] == "status" else "")
        try:
            version = open(os.path.join(src, "rapp_brainstem", "VERSION")).read().strip()
        except OSError:
            version = ""
        return {"head": q("rev-parse", "--verify", "--quiet", "HEAD"), "symref": q("symbolic-ref", "-q", "HEAD"),
                "main": q("rev-parse", "--verify", "--quiet", "refs/heads/main"),
                "status": q("status", "--porcelain", "--untracked-files=no"),
                "stash": q("rev-parse", "--verify", "--quiet", "refs/stash"), "version": version}

    @staticmethod
    def _free_port():
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            s.bind(("127.0.0.1", 0))
            return s.getsockname()[1]

    @staticmethod
    def _health(port):
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=2) as r:
                return r.status == 200
        except Exception:
            return False

    def _stop_test_server(self, proc, port):
        """Stop only what this run started: the listener on the test port, if it is in our session, then our group."""
        stopped = []
        lsof = shutil.which("lsof", path="/usr/sbin:/usr/bin:/sbin:/bin")
        if lsof:
            r = subprocess.run([lsof, "-nP", f"-iTCP:{port}", "-sTCP:LISTEN", "-t"], capture_output=True, text=True)
            for pid in {int(x) for x in r.stdout.split() if x.isdigit()}:
                try:
                    if os.getsid(pid) == proc.pid:          # started by this run, never anyone else's
                        os.kill(pid, signal.SIGTERM)
                        stopped.append(pid)
                except (ProcessLookupError, PermissionError):
                    pass
        try:
            proc.wait(timeout=30)
        except subprocess.TimeoutExpired:
            pass
        try:
            os.killpg(proc.pid, signal.SIGTERM)          # our own session's group: the installer and its children
        except (ProcessLookupError, PermissionError):
            pass
        try:
            proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
        return stopped

    def _words_vs_state(self, out, before, after):
        """Each claim the installer printed, checked against the copy. Returns the contradictions."""
        bad = []
        moved = [k for k in ("head", "symref", "main", "status", "stash") if before[k] != after[k]]
        if re.search(r"Nothing (else )?was changed", out) and moved:
            bad.append(f"says \"Nothing was changed\" but {', '.join(moved)} moved "
                       f"({before['head'][:7]} -> {after['head'][:7]})")
        if "may be a mix of the two versions" in out and not moved:
            bad.append("says the install \"may be a mix of the two versions\" but nothing changed "
                       f"(HEAD {after['head'][:7]}, branch, main, status and stash as before)")
        for ver, sha in re.findall(r"Upgrade complete: v(\S+) \(([0-9a-f]{7,40})\)", out):
            if after["version"] != ver or not after["head"].startswith(sha):
                bad.append(f"says \"Upgrade complete: v{ver} ({sha})\" but the copy is on "
                           f"v{after['version'] or '?'} ({after['head'][:7]})")
        for ver, sha in re.findall(r"Already up to date \(v(\S+), ([0-9a-f]{7,40})\)", out):
            if "head" in moved or not after["head"].startswith(sha):
                bad.append(f"says \"Already up to date ({sha})\" but HEAD is {after['head'][:7]}")
        if re.search(r"installed!", out) and re.search(r"Update failed", out):
            bad.append("says both \"Update failed\" and \"installed!\"")
        return bad

    def _field_one(self, root, installer, scratch, ack, allow_copy, expect_version, timeout):
        """One real install: read it, copy it, run the installer on the copy, compare words with state."""
        rec = {"install": root, "refusals": [], "notes": []}
        real = self._real(root)
        src = os.path.join(real, "src")
        if not os.path.isdir(os.path.join(src, ".git")):
            rec["refusals"].append(f"{root}: no git install at {src}")
            return rec
        # 1. Read the real install. Only read: remote, HEAD, locks.
        # As configured: never through url.<x>.insteadOf, which a machine (or preflight's sandbox) may use to
        # send the same origin elsewhere. Which repo the install follows is what its config says.
        origin = self._rgit(src, "config", "--get", "remote.origin.url")
        rec["origin"] = self._origin_name(origin)
        rec["real_head"] = self._rgit(src, "rev-parse", "--verify", "--quiet", "HEAD")
        rec["real_branch"] = self._rgit(src, "symbolic-ref", "-q", "--short", "HEAD") or "detached"
        broken = self._broken_state(src)
        rec["broken_state"] = broken
        not_following = []
        if not FOLLOWS.search(origin or ""):
            not_following.append(f"does not follow rapp-installer (origin {rec['origin']})")

        # 2. Copy it, copy-on-write, under the temp dir only.
        if not any(self._under(scratch, t) for t in self._temp_roots()):
            rec["refusals"].append(f"safety: scratch {scratch} is not under the temp dir ({', '.join(self._temp_roots())})")
            return rec
        os.makedirs(scratch, exist_ok=True)
        work = tempfile.mkdtemp(prefix="grail-field-", dir=scratch)
        if not any(self._under(work, t) for t in self._temp_roots()) or self._under(work, real) or self._under(real, work):
            rec["refusals"].append(f"safety: the copy {work} is not a temp dir apart from {real}")
            return rec
        rec["copy"] = work
        home = os.path.join(work, "home")
        csrc = os.path.join(home, ".brainstem", "src")
        os.makedirs(os.path.dirname(csrc))
        if sys.platform == "darwin":
            cp = ["cp", "-Rc"]
        elif allow_copy == "yes":
            cp = ["cp", "-R"]
        else:
            rec["refusals"].append(f"{root}: no copy-on-write copy on {sys.platform}; refusing a full copy "
                                   "(pass allow_copy=yes to copy it anyway)")
            shutil.rmtree(work, ignore_errors=True)
            return rec
        r = subprocess.run(cp + [src, csrc], capture_output=True, text=True)
        if r.returncode:
            rec["refusals"].append(f"{root}: the copy failed: {(r.stdout + r.stderr).strip()[-300:]}")
            shutil.rmtree(work, ignore_errors=True)
            return rec
        env = dict(os.environ)
        for k in ("PORT", "AGENTS_PATH", "SOUL_PATH", "BRAINSTEM_HOME"):
            env.pop(k, None)
        agents = os.path.join(real, "cerebellum", "agents")
        if os.path.isdir(agents):          # .env may hold an absolute AGENTS_PATH into the real cerebellum
            cagents = os.path.join(home, ".brainstem", "cerebellum", "agents")
            os.makedirs(os.path.dirname(cagents))
            subprocess.run(cp + [agents, cagents], capture_output=True)
            env["AGENTS_PATH"] = cagents
        # Any other .env value that points into the real install is pointed at the copy. Values are never printed.
        try:
            for line in open(os.path.join(csrc, "rapp_brainstem", ".env"), encoding="utf-8", errors="replace"):
                k, sep, v = line.strip().partition("=")
                v = v.strip().strip("\"'")
                if sep and k and not k.startswith("#") and k != "AGENTS_PATH" and os.path.isabs(v) and self._under(v, real):
                    env[k] = os.path.join(home, ".brainstem", os.path.relpath(os.path.realpath(v), real))
                    rec["notes"].append(f".env {k} pointed at the copy")
        except OSError:
            pass

        # 3. Run the installer on the copy: shims, a free port that is never 7071, a fake HOME.
        port = self._free_port()
        if port == REAL_PORT:
            rec["refusals"].append(f"safety: the test port would be {REAL_PORT}")
            return rec
        shims = os.path.join(work, "shims")
        os.makedirs(shims)
        curl = shutil.which("curl", path="/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin") or "/usr/bin/curl"
        for name, body in SHIMS.items():
            with open(os.path.join(shims, name), "w") as f:
                f.write(body.replace("__PORT__", str(port)).replace("__CURL__", curl))
            os.chmod(os.path.join(shims, name), 0o755)
        os.makedirs(os.path.join(work, "tmp"))
        env.update(HOME=home, PATH=shims + os.pathsep + env.get("PATH", ""), PORT=str(port),
                   TMPDIR=os.path.join(work, "tmp"), GIT_TERMINAL_PROMPT="0", BRAINSTEM_LAN_MODE="false")
        before = self._git_state(csrc)
        log_path = os.path.join(work, "install.log")
        with open(log_path, "w") as log:
            proc = subprocess.Popen(["bash", installer], cwd=work, env=env, stdin=subprocess.DEVNULL,
                                    stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        healthy = False
        deadline = time.time() + timeout
        while time.time() < deadline:
            if self._health(port):
                healthy = True
                break
            if proc.poll() is not None:
                break
            time.sleep(1)
        rec["stopped"] = self._stop_test_server(proc, port)
        out = ANSI.sub("", open(log_path, encoding="utf-8", errors="replace").read())
        after = self._git_state(csrc)
        rec.update(port=port, healthy=healthy, before_head=before["head"], after_head=after["head"],
                   after_version=after["version"],
                   said=[l.strip() for l in out.splitlines()
                         if re.search(r"Update failed|Nothing (else )?was changed|could not be put back|Upgrade complete|"
                                      r"Already up to date|Why:|wasn't updated|Could not check", l)][:12])

        # 4. Refusals: words against state, following, broken state.
        rec["refusals"] += [f"the installer's words disagree with what happened: {b}" for b in self._words_vs_state(out, before, after)]
        if FOLLOWS.search(origin or "") and re.search(r"wasn't updated", out):
            not_following.append(f"is pinned elsewhere ({rec['real_branch']} at {rec['real_head'][:7]} has commits "
                                 "that are not on rapp-installer main)")
        if expect_version and not not_following and after["version"] != expect_version:
            not_following.append(f"did not receive v{expect_version} (the copy is on v{after['version'] or '?'})")
        for nf in not_following:
            if ack:
                rec["notes"].append(f"acknowledged by the owner (ack_not_following={root}): {nf}")
            else:
                rec["refusals"].append(f"{nf}; the release would never reach it (pass ack_not_following={root} "
                                       "if that is intended)")
        rec["acknowledged"] = bool(ack and not_following)
        failed = bool(re.search(r"Update failed|Could not check for updates", out))
        if broken and failed:
            rec["refusals"].append(f"the update fails on this machine's own broken state: {'; '.join(broken)} "
                                   "(the owner's machine needs attention)")
        elif broken:
            rec["notes"].append(f"broken state on this machine: {'; '.join(broken)}")
        if failed and not broken:
            rec["refusals"].append("the update failed: " + next((s for s in rec["said"] if "failed" in s), "see the log"))
        if not healthy:
            rec["refusals"].append(f"the test server never answered /health on port {port}"
                                   + (f" (the installer exited with code {proc.returncode})" if proc.returncode is not None else ""))
        rec["log"] = log_path
        return rec

    def _field(self, repo, installs="", installer="", ack_not_following="", allow_copy="", scratch="",
               expect_version="", field_timeout=1500, port="", **_):
        if str(port).strip() and str(port).strip() == str(REAL_PORT):
            return False, f"Refused: the test server never runs on {REAL_PORT}, the owner's Brainstem"
        installer = os.path.abspath(installer or os.path.join(repo, "install.sh"))   # it runs from the copy's dir
        if not os.path.isfile(installer):
            return False, f"field needs the installer to run: {installer} is not a file"
        scratch = scratch or os.path.join(tempfile.gettempdir(), "grail-field")
        if not any(self._under(scratch, t) for t in self._temp_roots()):
            return False, f"Refused: scratch {scratch} is not under the temp dir ({', '.join(self._temp_roots())}); copies go only there"
        roots = [r for r in re.split(r"[\s,]+", installs or "~/.brainstem") if r]
        acks = {self._real(a) for a in re.split(r"[\s,]+", ack_not_following or "") if a}
        sha = hashlib.sha256(open(installer, "rb").read()).hexdigest()
        lines, records, ok = [f"installer {installer} (sha256 {sha[:12]})"], [], True
        for root in roots:
            rec = self._field_one(root, installer, scratch, self._real(root) in acks, allow_copy,
                                  expect_version, int(field_timeout))
            if rec.get("log") and os.path.isfile(rec["log"]):      # the installer's own words outlive the copy
                kept = rec["copy"].rstrip(os.sep) + ".install.log"
                shutil.copyfile(rec["log"], kept)
                rec["notes"].append(f"installer log: {kept}")
            if rec.get("copy") and os.path.isdir(rec["copy"]) and any(self._under(rec["copy"], t) for t in self._temp_roots()):
                shutil.rmtree(rec["copy"], ignore_errors=True)   # only the copy this run made
            records.append({k: v for k, v in rec.items() if k != "log"})
            head = f"{root}: {'REFUSED' if rec['refusals'] else 'ok'}"
            if rec.get("origin"):
                head += (f" (origin {rec['origin']}, {rec.get('real_branch')} at {str(rec.get('real_head'))[:7]}"
                         f"; copy {str(rec.get('before_head'))[:7]} -> {str(rec.get('after_head'))[:7]}"
                         f" v{rec.get('after_version') or '?'})")
            lines.append(head)
            lines += [f"  refused: {r}" for r in rec["refusals"]]
            lines += [f"  note: {n}" for n in rec["notes"]]
            lines += [f"  said: {s}" for s in rec.get("said", [])]
            ok = ok and not rec["refusals"]
        lines.append(f"field: {'every real install took this installer truthfully' if ok else 'REFUSED'}")
        return ok, "\n".join(lines), {"installer": installer, "installer_sha256": sha, "installs": records}

    # ── served: after the release ────────────────────────────────────────────

    def _fetch_url(self, url):
        req = urllib.request.Request(url, headers={"Cache-Control": "no-cache", "User-Agent": "grail-release"})
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.read()

    def _served(self, repo, tag="", evidence=None, **kw):
        path = self._evidence_path(repo, evidence)
        if not tag:
            return "Error: served needs the release tag (tag=brainstem-vX.Y.Z)."
        try:
            tag_sha = _git(repo, "rev-parse", "--verify", f"{tag}^{{commit}}")
            tagged = subprocess.run(["git", "-C", repo, "show", f"{tag}:install.sh"], capture_output=True, timeout=60).stdout
            version = _git(repo, "show", f"{tag}:rapp_brainstem/VERSION").strip()
        except RuntimeError as e:
            return f"Refused: the tag {tag} is not in this checkout ({e}); fetch the tags first."
        url = f"{SERVED_URL}?nocache={int(time.time())}"
        try:
            served = self._fetch_url(url)
        except Exception as e:
            return f"Refused: could not read {url}: {e}"
        want, got = hashlib.sha256(tagged).hexdigest(), hashlib.sha256(served).hexdigest()
        if not tagged or want != got:
            detail = f"Pages serves install.sh sha256 {got[:12]}, the tag {tag} has {want[:12]}: not deployed yet"
            self._append(path, {"sha": tag_sha, "ring": "served", "green": False, "detail": detail, "at": _now()})
            return f"Refused: {detail}."
        scratch = kw.get("scratch") or os.path.join(tempfile.gettempdir(), "grail-field")
        if not any(self._under(scratch, t) for t in self._temp_roots()):
            return f"Refused: scratch {scratch} is not under the temp dir"
        os.makedirs(scratch, exist_ok=True)
        fd, served_path = tempfile.mkstemp(prefix="served-install-", suffix=".sh", dir=scratch)
        with os.fdopen(fd, "wb") as f:
            f.write(served)
        kw = {k: v for k, v in kw.items() if k not in ("installer", "expect_version")}
        try:
            ok, detail, extra = self._field(repo, installer=served_path, expect_version=version, **kw)
        finally:
            os.remove(served_path)
        detail = f"served install.sh = {tag}'s (sha256 {got[:12]}, from {url})\n" + detail
        self._append(path, dict(extra, sha=tag_sha, ring="served", green=bool(ok), detail=detail, at=_now(),
                                served_sha256=got, tag=tag))
        return f"served for {tag} ({tag_sha[:7]}): {'GREEN' if ok else 'RED'}\n{detail}"

    # ── the controller ────────────────────────────────────────────────────────

    def perform(self, action="status", repo="", ring="", evidence=None, **kw):
        if not repo or not os.path.isdir(os.path.join(repo, ".git")):
            return "Error: repo must be a git checkout of rapp-installer."
        path = self._evidence_path(repo, evidence)
        if action == "served":                 # evidence for the tagged commit, whatever this checkout is on
            return self._served(repo, evidence=evidence, **kw)
        sha, dirty = self._head(repo)
        green = self._green(path, sha)
        if action == "status":
            rows = [f"{r}: {'green' if r in green else 'not yet'}" for r in RINGS]
            return f"Commit {sha[:7]}{' (tree has uncommitted changes)' if dirty else ''}\n" + "\n".join(rows)
        if action == "ready":
            missing = [r for r in RINGS if r not in green]
            if dirty:
                return f"Not ready: the tree has uncommitted changes; evidence is for commits only."
            if missing:
                return f"Not ready: {sha[:7]} still needs {', '.join(missing)}."
            lines = [f"{r}: {green[r]['detail'].splitlines()[-1] if green[r]['detail'] else 'green'}" for r in RINGS]
            return (f"Ready: every ring is green for {sha[:7]}. Merging and tagging are the owner's.\n" + "\n".join(lines))
        if action != "run" or ring not in RINGS:
            return f"Error: action must be status, run, ready or served; ring one of {', '.join(RINGS)}."
        if dirty:
            return "Refused: the tree has uncommitted changes. Commit first: a ring is evidence for one exact commit."
        before = [r for r in RINGS[:RINGS.index(ring)] if r not in green]
        if before:
            return f"Refused: {ring} runs only after {', '.join(before)} {'is' if len(before) == 1 else 'are'} green for {sha[:7]}."
        extra = {}
        try:
            result = getattr(self, "_" + ring)(repo, sha=sha, **kw)
            ok, detail = result[0], result[1]
            if len(result) > 2:
                extra = result[2]
        except Exception as e:
            ok, detail = False, f"{type(e).__name__}: {e}"
        after, dirty_after = self._head(repo)
        if after != sha or dirty_after:
            ok, detail = False, f"the tree changed while {ring} ran ({sha[:7]} -> {after[:7]}); nothing it found counts"
        self._append(path, dict(extra, sha=sha, ring=ring, green=bool(ok), detail=detail, at=_now()))
        return f"{ring} for {sha[:7]}: {'GREEN' if ok else 'RED'}\n{detail}"


if __name__ == "__main__":
    args = dict(a.split("=", 1) for a in sys.argv[1:])
    print(GrailReleaseAgent().perform(**args))
