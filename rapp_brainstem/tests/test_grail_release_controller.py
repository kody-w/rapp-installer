"""tools/controllers/grail_release_agent.py, the release process as code: its rules, each tested as a refusal on a throwaway repo (no installs, no network)."""
import json
import os
import subprocess
import sys
import time

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "tools", "controllers"))
import grail_release_agent as g  # noqa: E402


def sh(cwd, *cmd):
    subprocess.run(cmd, cwd=cwd, check=True, capture_output=True)


@pytest.fixture(autouse=True)
def _no_machine_git_config(tmp_path, monkeypatch):
    """Every test sees an empty git config, whatever the machine (or preflight's sandbox) has: a test that needs
    one sets GIT_CONFIG_GLOBAL itself."""
    empty = tmp_path / "empty.gitconfig"
    empty.write_text("[user]\n\tname = test\n\temail = test@localhost\n")
    monkeypatch.setenv("GIT_CONFIG_GLOBAL", str(empty))
    monkeypatch.setenv("GIT_CONFIG_NOSYSTEM", "1")


@pytest.fixture
def repo(tmp_path):
    origin = tmp_path / "origin"
    r = tmp_path / "repo"
    (r / "rapp_brainstem").mkdir(parents=True)
    sh(tmp_path, "git", "init", "-q", "-b", "main", str(r))
    sh(r, "git", "config", "user.email", "t@example.invalid")
    sh(r, "git", "config", "user.name", "t")
    (r / "rapp_brainstem" / "VERSION").write_text("0.6.16\n")
    sh(r, "git", "add", "rapp_brainstem/VERSION")
    sh(r, "git", "commit", "-q", "-m", "main")
    sh(tmp_path, "git", "clone", "-q", "--bare", str(r), str(origin))
    sh(r, "git", "remote", "add", "origin", str(origin))
    sh(r, "git", "fetch", "-q", "origin")
    sh(r, "git", "checkout", "-q", "-b", "feat/x")
    (r / "rapp_brainstem" / "VERSION").write_text("0.6.20\n")
    sh(r, "git", "commit", "-q", "-am", "candidate")
    return r


def agent():
    return g.GrailReleaseAgent()


def ev(repo):
    return os.path.join(os.path.dirname(str(repo)), "release-evidence.jsonl")


def test_a_ring_never_runs_before_the_rings_before_it_are_green(repo):
    out = agent().perform(action="run", repo=str(repo), ring="ring0")
    assert out.startswith("Refused: ring0 runs only after candidate, local are green")
    assert not os.path.exists(ev(repo))


def test_a_dirty_tree_is_refused_and_never_ready(repo):
    (repo / "rapp_brainstem" / "VERSION").write_text("0.6.21\n")
    assert agent().perform(action="run", repo=str(repo), ring="candidate").startswith("Refused: the tree has uncommitted")
    assert agent().perform(action="ready", repo=str(repo)).startswith("Not ready: the tree has uncommitted")


def test_an_untracked_file_makes_the_tree_dirty_too(repo):
    (repo / "conftest.py").write_text("# changes what pytest runs\n")
    assert agent().perform(action="run", repo=str(repo), ring="candidate").startswith("Refused: the tree has uncommitted")


def test_candidate_refuses_main_and_burned_or_lower_numbers(repo):
    (repo / "rapp_brainstem" / "VERSION").write_text("0.6.19\n")
    sh(repo, "git", "commit", "-q", "-am", "burned")
    out = agent().perform(action="run", repo=str(repo), ring="candidate")
    assert "RED" in out and "numbers only go up" in out
    sh(repo, "git", "checkout", "-q", "main")
    assert "never main" in agent().perform(action="run", repo=str(repo), ring="candidate")


def test_candidate_is_green_for_a_new_number_on_a_branch(repo):
    out = agent().perform(action="run", repo=str(repo), ring="candidate")
    assert "GREEN" in out and "0.6.20 > 0.6.19" in out


def test_evidence_is_for_one_commit_a_new_commit_starts_over(repo):
    a = agent()
    assert "GREEN" in a.perform(action="run", repo=str(repo), ring="candidate")
    (repo / "x.txt").write_text("x")
    sh(repo, "git", "add", "x.txt")
    sh(repo, "git", "commit", "-q", "-m", "new commit")
    assert "candidate: not yet" in a.perform(action="status", repo=str(repo))


def test_evidence_is_appended_never_edited_and_a_torn_line_is_skipped(repo):
    a = agent()
    a.perform(action="run", repo=str(repo), ring="candidate")
    with open(ev(repo), "a") as f:
        f.write('{"sha": "torn')
    a.perform(action="run", repo=str(repo), ring="candidate")
    lines = open(ev(repo)).read().splitlines()
    assert len(lines) == 3 and json.loads(lines[0])["ring"] == "candidate"
    assert "candidate: green" in a.perform(action="status", repo=str(repo))


def test_a_tree_that_changes_while_a_ring_runs_voids_the_ring(repo, monkeypatch):
    a = agent()
    def moving(repo_, **kw):
        (repo / "y.txt").write_text("y")
        sh(repo, "git", "add", "y.txt")
        sh(repo, "git", "commit", "-q", "-m", "moved underneath")
        return True, "looked fine"
    monkeypatch.setattr(a, "_candidate", moving)
    out = a.perform(action="run", repo=str(repo), ring="candidate")
    assert "RED" in out and "the tree changed while candidate ran" in out


def test_review_needs_a_report_naming_this_commit_with_a_ready_verdict(repo, tmp_path):
    a = agent()
    sha = subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    for r in g.RINGS[:g.RINGS.index("review")]:                           # pretend the earlier rings passed
        a._append(ev(repo), {"sha": sha, "ring": r, "green": True, "detail": "ok", "at": "t"})
    rep = tmp_path / "report.md"
    rep.write_text("Review of 0000000\nVerdict: ready\n")
    assert "doesn't name commit" in a.perform(action="run", repo=str(repo), ring="review", review_report=str(rep))
    rep.write_text(f"Review of {sha[:7]}\nVerdict: not ready\n")
    assert "RED" in a.perform(action="run", repo=str(repo), ring="review", review_report=str(rep))
    rep.write_text(f"Review of {sha[:7]}\n**Verdict: ready, as far as the eject rule goes.**\n")
    assert "qualified verdict" in a.perform(action="run", repo=str(repo), ring="review", review_report=str(rep))
    for qualified in ("ready when the eject bug is fixed", "ready unless CI fails", "ready pending one fix",
                      "ready (3 confirmed bugs below)", "mostly ready", "ready-ish"):
        rep.write_text(f"Review of {sha[:7]}\nVerdict: {qualified}\n")
        assert "qualified verdict" in a.perform(action="run", repo=str(repo), ring="review", review_report=str(rep)), qualified
    rep.write_text(f"Review of {sha[:7]}\nVerdict: ready ({sha[:7]})\n")
    assert "GREEN" in a.perform(action="run", repo=str(repo), ring="review", review_report=str(rep))
    rep.write_text(f"Review of {sha[:7]}\n## Verdict: ready to ship\n")
    assert "GREEN" in a.perform(action="run", repo=str(repo), ring="review", review_report=str(rep))


def test_ready_only_when_every_ring_is_green_for_the_same_commit_and_never_merges(repo):
    a = agent()
    sha = subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    for r in g.RINGS[:-1]:
        a._append(ev(repo), {"sha": sha, "ring": r, "green": True, "detail": "ok", "at": "t"})
    assert a.perform(action="ready", repo=str(repo)) == f"Not ready: {sha[:7]} still needs ci."
    a._append(ev(repo), {"sha": sha, "ring": "ci", "green": True, "detail": "all 9 checks passed", "at": "t"})
    out = a.perform(action="ready", repo=str(repo))
    assert out.startswith(f"Ready: every ring is green for {sha[:7]}. Merging and tagging are the owner's.")
    src = open(g.__file__).read()
    assert '"merge"' not in src and "git tag " not in src and "push origin main" not in src


def test_ci_reads_the_checks_even_when_gh_prints_hints_after_them(repo, monkeypatch):
    a = agent()
    sha = subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    answer = json.dumps({"headRefOid": sha, "statusCheckRollup": [{"name": "static", "conclusion": "SUCCESS"},
                                                                  {"name": "e2e", "conclusion": "SUCCESS"}]})
    hint = "\nhint: if you need to wait for this pull request ...\n  - It prints the first event as a JSON line {x}\n"
    monkeypatch.setattr(g, "_run", lambda cmd, cwd, **k: (0, answer + hint))
    ok, detail = a._ci(str(repo), pr="57", sha=sha)
    assert ok, detail
    monkeypatch.setattr(g, "_run", lambda cmd, cwd, **k: (0, answer.replace("SUCCESS", "FAILURE", 1) + hint))
    ok, detail = a._ci(str(repo), pr="57", sha=sha)
    assert not ok and "static" in detail


# ── field: real machines, on synthetic installs in a fake HOME (never the real ~/.brainstem) ─────────────

RAPP = "https://github.com/kody-w/rapp-installer.git"

STUB = r"""#!/bin/bash
# A stand-in for install.sh: updates the copy (or lies about it), then serves /health on $PORT.
cd "$HOME/.brainstem/src" || exit 9
case "$STUB_MODE" in
  honest)
    if err=$(git merge --ff-only -q origin/main 2>&1); then
      echo "  ✓ Upgrade complete: v$(cat rapp_brainstem/VERSION) ($(git rev-parse --short=7 HEAD))"
    else
      echo "  ✗ Update failed: $err"
      echo "    Nothing was changed — keeping your current install (v$(cat rapp_brainstem/VERSION), $(git rev-parse --short=7 HEAD))."
    fi ;;
  lie-nothing)
    git merge --ff-only -q origin/main
    echo "    Nothing was changed — keeping your current install." ;;
  lie-version)
    echo "  ✓ Upgrade complete: v9.9.9 ($(git rev-parse --short=7 origin/main))" ;;
  lie-mix)
    echo "  ✗ Update failed: error: simulated"
    echo "    It could not be put back exactly as it was: ~/.brainstem/src is at x (main), and its files may be a mix of the two versions." ;;
esac
exec "__PY__" - "$PORT" <<'PY'
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.end_headers(); self.wfile.write(b"ok")
    def log_message(self, *a):
        pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
"""


@pytest.fixture
def stub(tmp_path):
    p = tmp_path / "stub_install.sh"
    p.write_text(STUB.replace("__PY__", sys.executable))
    return str(p)


def make_install(base, name, origin=RAPP):
    """A real-looking install at <base>/<name>: on 0.6.20, with origin/main one commit ahead on 0.6.21."""
    root = base / name
    src = root / "src"
    (src / "rapp_brainstem").mkdir(parents=True)
    sh(base, "git", "init", "-q", "-b", "main", str(src))
    sh(src, "git", "config", "user.email", "t@example.invalid")
    sh(src, "git", "config", "user.name", "t")
    (src / "rapp_brainstem" / "VERSION").write_text("0.6.20\n")
    sh(src, "git", "add", "-A")
    sh(src, "git", "commit", "-q", "-m", "0.6.20")
    (src / "rapp_brainstem" / "VERSION").write_text("0.6.21\n")
    sh(src, "git", "commit", "-q", "-am", "0.6.21")
    sh(src, "git", "update-ref", "refs/remotes/origin/main", "HEAD")
    sh(src, "git", "reset", "-q", "--hard", "HEAD~1")
    sh(src, "git", "remote", "add", "origin", origin)
    return root


def head(root):
    return subprocess.run(["git", "-C", str(root / "src"), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()


def field(a, repo, tmp_path, stub_path, roots, **kw):
    kw.setdefault("allow_copy", "" if sys.platform == "darwin" else "yes")
    return a._field(str(repo), installs=" ".join(str(r) for r in roots), installer=stub_path,
                    scratch=str(tmp_path / "scratch"), field_timeout=60, **kw)


def test_field_ring_sits_after_ring2_and_ready_needs_it(repo):
    assert g.RINGS == ["candidate", "local", "ring0", "ring2", "field", "cards", "review", "ci"]
    a = agent()
    sha = subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    for r in g.RINGS:
        if r != "field":
            a._append(ev(repo), {"sha": sha, "ring": r, "green": True, "detail": "ok", "at": "t"})
    assert a.perform(action="ready", repo=str(repo)) == f"Not ready: {sha[:7]} still needs field."


def test_field_an_install_following_rapp_installer_behind_takes_the_update_truthfully(repo, tmp_path, stub, monkeypatch):
    monkeypatch.setenv("STUB_MODE", "honest")
    inst = make_install(tmp_path, "home1")
    real_before = head(inst)
    ok, detail, extra = field(agent(), repo, tmp_path, stub, [inst])
    assert ok, detail
    rec = extra["installs"][0]
    assert rec["origin"] == "kody-w/rapp-installer" and rec["after_version"] == "0.6.21" and rec["refusals"] == []
    assert rec["after_head"] != rec["before_head"] == real_before
    assert head(inst) == real_before, "the real install is only ever read"
    left = os.listdir(tmp_path / "scratch")
    assert len(left) == 1 and left[0].endswith(".install.log"), "the copy is removed; only the installer's log is kept"
    assert "Upgrade complete: v0.6.21" in (tmp_path / "scratch" / left[0]).read_text()


def test_field_reads_the_origin_as_configured_not_as_a_url_rewrite_sends_it(repo, tmp_path, stub, monkeypatch):
    """Preflight's sandbox (and any machine) may rewrite the rapp-installer URL with url.<x>.insteadOf. The install
    still follows rapp-installer: field reads remote.origin.url as written, never the rewritten fetch URL."""
    monkeypatch.setenv("STUB_MODE", "honest")
    cfg = tmp_path / "global.gitconfig"
    cfg.write_text('[url "file:///nowhere/fake-origin.git"]\n\tinsteadOf = https://github.com/kody-w/rapp-installer.git\n')
    monkeypatch.setenv("GIT_CONFIG_GLOBAL", str(cfg))
    inst = make_install(tmp_path, "home_rewritten")
    ok, detail, extra = field(agent(), repo, tmp_path, stub, [inst])
    assert ok, detail
    assert extra["installs"][0]["origin"] == "kody-w/rapp-installer"


def test_field_runs_an_installer_given_by_a_relative_path(repo, tmp_path, stub, monkeypatch):
    monkeypatch.setenv("STUB_MODE", "honest")
    monkeypatch.chdir(os.path.dirname(stub))
    inst = make_install(tmp_path, "home6")
    ok, detail, _ = field(agent(), repo, tmp_path, os.path.basename(stub), [inst])
    assert ok, detail


def test_field_an_install_following_another_origin_is_refused_unless_acknowledged(repo, tmp_path, stub, monkeypatch):
    monkeypatch.setenv("STUB_MODE", "honest")
    inst = make_install(tmp_path, "home2", origin="https://github.com/microsoft/aibast-agents-library.git")
    ok, detail, _ = field(agent(), repo, tmp_path, stub, [inst])
    assert not ok and "does not follow rapp-installer (origin microsoft/aibast-agents-library)" in detail
    # The owner says so for that path: green, and the acknowledgement is in the evidence.
    a = agent()
    sha = subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    for r in g.RINGS[:g.RINGS.index("field")]:
        a._append(ev(repo), {"sha": sha, "ring": r, "green": True, "detail": "ok", "at": "t"})
    out = a.perform(action="run", repo=str(repo), ring="field", installs=str(inst), installer=stub,
                    scratch=str(tmp_path / "scratch"), field_timeout=60, ack_not_following=str(inst),
                    allow_copy="" if sys.platform == "darwin" else "yes")
    assert "field for" in out and "GREEN" in out, out
    last = json.loads(open(ev(repo)).read().splitlines()[-1])
    assert last["ring"] == "field" and last["green"] is True
    assert last["installs"][0]["acknowledged"] is True
    assert any("acknowledged by the owner" in n for n in last["installs"][0]["notes"])


def test_field_a_stale_lock_on_the_real_install_is_refused_by_name(repo, tmp_path, stub, monkeypatch):
    monkeypatch.setenv("STUB_MODE", "honest")
    inst = make_install(tmp_path, "home3")
    lock = inst / "src" / ".git" / "index.lock"
    lock.write_text("")
    old = time.time() - 43 * 3600
    os.utime(lock, (old, old))
    ok, detail, _ = field(agent(), repo, tmp_path, stub, [inst])
    assert not ok
    assert "stale .git/index.lock (43h+ old, empty)" in detail and "needs attention" in detail
    assert "words disagree" not in detail, detail
    assert lock.exists() and head(inst) != "", "the real install's lock is the owner's: never removed"


@pytest.mark.parametrize("mode,says", [
    ("lie-nothing", 'says "Nothing was changed" but head'),
    ("lie-version", 'says "Upgrade complete: v9.9.9'),
    ("lie-mix", '"may be a mix of the two versions" but nothing changed'),
])
def test_field_an_installer_that_lies_is_refused(repo, tmp_path, stub, monkeypatch, mode, says):
    monkeypatch.setenv("STUB_MODE", mode)
    inst = make_install(tmp_path, "home4")
    ok, detail, _ = field(agent(), repo, tmp_path, stub, [inst])
    assert not ok and "the installer's words disagree with what happened" in detail and says in detail, detail


def test_field_safety_refusals(repo, tmp_path, stub, monkeypatch):
    inst = make_install(tmp_path, "home5")
    a = agent()
    ok, detail, *_ = a._field(str(repo), installs=str(inst), installer=stub, port="7071")
    assert not ok and "never runs on 7071" in detail
    outside = os.path.join(os.path.expanduser("~"), "grail-field-never-created")
    ok, detail, *_ = a._field(str(repo), installs=str(inst), installer=stub, scratch=outside)
    assert not ok and "not under the temp dir" in detail and not os.path.exists(outside)
    monkeypatch.setattr(g.sys, "platform", "linux")
    ok, detail, _ = a._field(str(repo), installs=str(inst), installer=stub, scratch=str(tmp_path / "scratch"))
    assert not ok and "no copy-on-write copy" in detail and "allow_copy=yes" in detail
    assert head(inst) and not (inst.parent / "scratch" / "x").exists()


def test_served_is_refused_until_pages_serves_the_tagged_install_sh(repo, tmp_path, monkeypatch):
    (repo / "install.sh").write_text("#!/bin/bash\necho tagged\n")
    sh(repo, "git", "add", "install.sh")
    sh(repo, "git", "commit", "-q", "-m", "installer")
    sh(repo, "git", "tag", "brainstem-v0.6.20")
    a = agent()
    monkeypatch.setattr(a, "_fetch_url", lambda url: b"#!/bin/bash\necho old\n")
    out = a.perform(action="served", repo=str(repo), tag="brainstem-v0.6.20")
    assert out.startswith("Refused: Pages serves install.sh sha256") and "not deployed yet" in out
    seen = {}
    def fake_field(repo_, **kw):
        seen.update(kw, bytes=open(kw["installer"], "rb").read())
        return True, "field ok", {"installs": []}
    monkeypatch.setattr(a, "_fetch_url", lambda url: (seen.setdefault("url", url), b"#!/bin/bash\necho tagged\n")[1])
    monkeypatch.setattr(a, "_field", fake_field)
    out = a.perform(action="served", repo=str(repo), tag="brainstem-v0.6.20", scratch=str(tmp_path / "scratch"))
    assert "GREEN" in out, out
    assert seen["bytes"] == b"#!/bin/bash\necho tagged\n" and seen["expect_version"] == "0.6.20"
    assert "?nocache=" in seen["url"]
    last = json.loads(open(ev(repo)).read().splitlines()[-1])
    assert last["ring"] == "served" and last["green"] is True and last["tag"] == "brainstem-v0.6.20"
