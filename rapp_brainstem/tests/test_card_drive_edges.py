"""The card drive at its edges: what the twentieth review found, each kept from coming back.
A card's agents go in whole or not at all, whatever fails along the way; every agent a card puts in
can be listed, ejected and deleted; and every message says what really happened."""
import base64
import hashlib
import json
import os
import threading

import pytest

import brainstem as bs
from test_card_drive import AGENT, drive, client, post, yes, history  # noqa: F401  (fixtures)


def agent(name, says):
    return (AGENT.replace(b"HelloCard", name.encode()).replace(b"hello_card", name.lower().encode())
            .replace(b"hello from a card", says.encode()))


def page(rows, title="Pair"):
    """A card file carrying each (file name, bytes) in rows as an agent."""
    card = {"title": title, "seed": "7", "files": {"agents/" + n: hashlib.sha256(b).hexdigest() for n, b in rows}}
    manifest = {"parts": [{"kind": "agent", "files": [{"path": n}]} for n, _ in rows]}
    esc = lambda t: t.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
    pre = "".join(f'<pre data-file="agents/{n}" data-sha256="{hashlib.sha256(b).hexdigest()}">' + esc(b.decode()) + "</pre>"
                  for n, b in rows)
    return ('<section id="rar-card-text">' + pre + "</section>"
            + '<script type="application/json" id="rar-card">' + json.dumps(card) + "</script>"
            '<script type="application/json" id="rapp-html-manifest">' + json.dumps(manifest) + "</script>"
            + "".join(f'<script type="application/octet-stream" id="rapp-html-file-{i}-0">' + base64.b64encode(b).decode()
                      + "</script>" for i, (_, b) in enumerate(rows))).encode()


def files(d):
    return {p.name: p.read_bytes() for p in d.iterdir() if p.is_file() and p.name.endswith(".py")}


@pytest.mark.parametrize("name", ["_weather_agent.py", "__weather_agent.py"])
def test_a_card_agent_whose_name_starts_with_an_underscore_never_goes_in(client, drive, name):
    # Such a name couldn't be listed, ejected or deleted (the routes clean leading "_" off names).
    c = page([(name, agent("Weather", "w"))], "Weather")
    r = post(client, "/agents/import", c, accept="yes")
    assert r.status_code == 400 and "carries no agent" in r.get_json()["error"]
    assert name not in files(drive)


def test_when_the_drive_record_cant_be_written_the_insert_is_undone(client, drive, monkeypatch):
    mine = agent("Alpha", "mine")
    (drive / "alpha_agent.py").write_bytes(mine)
    c = page([("alpha_agent.py", agent("Alpha", "card")), ("beta_agent.py", agent("Beta", "card"))])

    def locked(d):
        raise PermissionError(1, "Operation not permitted")
    monkeypatch.setattr(bs, "_drive_write", locked)
    r = post(client, "/agents/import", c, accept=yes(c))
    assert r.status_code == 400
    msg = r.get_json()["error"]
    assert "agents/.drive.json" in msg and "None of its agents were installed" in msg
    assert files(drive) == {"basic_agent.py": (drive / "basic_agent.py").read_bytes(), "alpha_agent.py": mine}
    assert [(e["event"], e["agent"]) for e in history(drive)] == [("kept", "alpha_agent.py"), ("restored", "alpha_agent.py")]


def test_a_card_agent_that_fails_to_load_is_never_said_to_be_saved(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "_auto_install", lambda p: False)
    broke = agent("Broke", "x").replace(b"from agents.basic_agent", b"import nonexistent_mod_xyz\nfrom agents.basic_agent")
    c = page([("broke_agent.py", broke)], "Broke")
    r = post(client, "/agents/import", c, accept=yes(c))
    msg = r.get_json()["error"]
    assert r.status_code == 400 and "did not load as an agent" in msg and "Saved" not in msg
    assert "broke_agent.py" not in files(drive)


def test_files_go_back_even_when_the_history_cant_be_written(client, drive, monkeypatch):
    mine = agent("Alpha", "mine")
    (drive / "alpha_agent.py").write_bytes(mine)
    real_append, real_install = bs._versions_append, bs._install_agent_payload

    def append(entry):
        if entry.get("event") == "restored":
            raise PermissionError(1, "Operation not permitted")
        return real_append(entry)

    def install(name, payload, how="drop"):
        if name == "beta_agent.py":
            return {"error": "Couldn't keep the previous version"}, 200
        return real_install(name, payload, how)
    monkeypatch.setattr(bs, "_versions_append", append)
    monkeypatch.setattr(bs, "_install_agent_payload", install)
    c = page([("alpha_agent.py", agent("Alpha", "card")), ("beta_agent.py", agent("Beta", "card"))])
    r = post(client, "/agents/import", c, accept=yes(c))
    assert r.status_code == 400 and (drive / "alpha_agent.py").read_bytes() == mine


def test_any_interruption_during_an_insert_still_puts_everything_back(client, drive, monkeypatch):
    mine = agent("Alpha", "mine")
    (drive / "alpha_agent.py").write_bytes(mine)
    real_install = bs._install_agent_payload

    def install(name, payload, how="drop"):
        if name == "beta_agent.py":
            raise KeyboardInterrupt
        return real_install(name, payload, how)
    monkeypatch.setattr(bs, "_install_agent_payload", install)
    c = page([("alpha_agent.py", agent("Alpha", "card")), ("beta_agent.py", agent("Beta", "card"))])
    with pytest.raises(KeyboardInterrupt):
        post(client, "/agents/import", c, accept=yes(c))
    assert (drive / "alpha_agent.py").read_bytes() == mine and not (drive / "beta_agent.py").exists()


def test_a_file_dropped_while_rar_is_asked_still_needs_a_yes_to_be_replaced(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    mine = agent("Weather", "MY OWN")
    real = bs._agents_write_lock

    class DropFirst:                           # another request held the lock and dropped your file
        def __enter__(self):
            real.__enter__()
            (drive / "weather_agent.py").write_bytes(mine)

        def __exit__(self, *a):
            return real.__exit__(*a)
    monkeypatch.setattr(bs, "_agents_write_lock", DropFirst())
    c = page([("weather_agent.py", agent("Weather", "card"))], "T")
    r = post(client, "/agents/import", c)
    assert r.status_code == 400 and r.get_json().get("needs_yes")
    assert (drive / "weather_agent.py").read_bytes() == mine


def test_deleting_a_file_never_loaded_records_unknown_not_broken(client, drive):
    (drive / "weather_agent.py").write_bytes(agent("Weather", "w"))       # written after the last load
    assert client.delete("/agents/weather_agent.py").status_code == 200
    assert history(drive)[-1]["event"] == "kept" and history(drive)[-1]["worked"] is None
    (drive / "weather_agent.py").write_bytes(agent("Weather", "w2"))
    bs.load_agents()
    assert client.delete("/agents/weather_agent.py").status_code == 200
    assert history(drive)[-1]["worked"] is True


def test_a_differently_spelled_file_that_is_the_same_file_is_never_overwritten(client, drive):
    (drive / "Weather_Agent.py").write_bytes(agent("Weather", "mine"))
    if not bs._agents_dir_ignores_case():
        pytest.skip("this folder tells letter case apart: they are two files")
    c = page([("weather_agent.py", agent("Weather", "card"))], "T")
    r = post(client, "/agents/import", c, accept=yes(c))
    assert r.status_code == 400 and "Weather_Agent.py" in r.get_json()["error"] and "Nothing was changed" in r.get_json()["error"]
    assert sorted(os.listdir(drive)) == ["Weather_Agent.py", "basic_agent.py"]
    assert b"mine" in (drive / "Weather_Agent.py").read_bytes()


SCRUB_CASES = {
    "saved to /Users/kw/Documents/a.txt": "saved to ~/Documents/a.txt",
    "open C:\\Users\\kw\\x.txt": "open ~\\x.txt",
    '{"path": "C:\\\\Users\\\\kw\\\\x"}': '{"path": "~\\\\x"}',
    "\\\\wsl.localhost\\Ubuntu\\home\\kw\\notes.txt": "~\\notes.txt",
    "\\\\wsl$\\Ubuntu\\home\\kw\\notes.txt": "~\\notes.txt",
    '{"p": "\\\\\\\\wsl.localhost\\\\Ubuntu\\\\home\\\\kw\\\\n.txt"}': '{"p": "~\\\\n.txt"}',
    "\\\\wsl$\\Ubuntu\\root\\.bashrc": "~\\.bashrc",
    "/mnt/c/Users/kw/x": "~/x",
    "/home/kw/x and /root/.ssh/id": "~/x and ~/.ssh/id",
    "https://example.com/Users/123": "https://example.com/Users/123",
    "\\\\server\\share\\home\\x": "\\\\server\\share\\home\\x",
}


def test_an_exported_chat_says_tilde_for_every_home_folder_the_notes_name():
    """Runs the page's own scrubber (node on CI, JavaScriptCore on a Mac) over the cases the notes promise."""
    import shutil, subprocess, sys, tempfile
    from pathlib import Path
    page = (Path(bs.__file__).parent / "index.html").read_text(encoding="utf-8")
    start = page.index("const home = s =>")
    fn = page[start:page.index(": home(v);", start) + 10]          # home() and deep(), as the page has them
    body = fn + "\nfunction go(c) { return JSON.stringify(c.map(deep)); }\n"
    nested = {"role": "assistant", "content": [{"type": "text", "text": "see /Users/kw/notes.txt"}],
              "meta": {"paths": ["C:\\Users\\kw\\a.txt"], "n": 3, "ok": True, "none": None}}
    cases = list(SCRUB_CASES) + [nested]
    with tempfile.TemporaryDirectory() as tmp:
        data = os.path.join(tmp, "cases.json")
        with open(data, "w") as f:
            json.dump(cases, f)
        prog = os.path.join(tmp, "p.js")
        if shutil.which("node"):
            with open(prog, "w") as f:
                f.write(body + "process.stdout.write(go(JSON.parse(require('fs').readFileSync(process.argv[2], 'utf8'))));")
            r = subprocess.run(["node", prog, data], capture_output=True, text=True, timeout=60)
        elif sys.platform == "darwin" and shutil.which("osascript"):
            with open(prog, "w") as f:
                f.write(body + "function run(argv) { return go(JSON.parse($.NSString.stringWithContentsOfFileEncodingError(argv[0], 4, null).js)); }")
            r = subprocess.run(["osascript", "-l", "JavaScript", prog, data], capture_output=True, text=True, timeout=60)
        else:
            pytest.skip("no JavaScript engine here")
    assert r.returncode == 0, r.stderr
    got = json.loads(r.stdout)
    assert dict(zip(cases[:-1], got[:-1])) == SCRUB_CASES
    assert got[-1] == {"role": "assistant", "content": [{"type": "text", "text": "see ~/notes.txt"}],
                       "meta": {"paths": ["~\\a.txt"], "n": 3, "ok": True, "none": None}}


def test_rar_is_never_asked_while_the_agents_lock_is_held(client, drive, monkeypatch):
    # A slow RAR answer (up to 6 s) under the lock would make every chat wait for it.
    real = bs._agents_write_lock
    held = []

    class Watch:
        def __enter__(self):
            real.__enter__()
            held.append(True)

        def __exit__(self, *a):
            held.pop()
            return real.__exit__(*a)
    asked_under_lock = []
    monkeypatch.setattr(bs, "_agents_write_lock", Watch())
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: asked_under_lock.append(bool(held)) or True)
    (drive / "alpha_agent.py").write_bytes(agent("Alpha", "mine"))
    c = page([("alpha_agent.py", agent("Alpha", "card")), ("beta_agent.py", agent("Beta", "card"))])
    assert post(client, "/agents/import", c).status_code == 400           # replaces yours: needs a yes
    assert post(client, "/agents/import", c, accept=yes(c)).status_code == 200
    assert asked_under_lock and not any(asked_under_lock)
