"""tools/controllers/grail_release_agent.py, the release process as code: its rules, each tested as a refusal on a throwaway repo (no installs, no network)."""
import json
import os
import subprocess
import sys

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "tools", "controllers"))
import grail_release_agent as g  # noqa: E402


def sh(cwd, *cmd):
    subprocess.run(cmd, cwd=cwd, check=True, capture_output=True)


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
    for r in ["candidate", "local", "ring0", "ring2", "cards"]:            # pretend the earlier rings passed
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
