"""The card drive: a RAR card file (*.card.html, a rapp-html/1 page) is a disk the Brainstem reads.
Its agent is checked against the card's own fingerprint, labelled (reviewed by RAR or not, what it
needs), inserted through the same path as a dropped .py, and ejected again, keeping a file that was
changed after it went in. Answers also carry rapp-chat/1 pointers: which agent files answered."""
import base64
import hashlib
import json
from io import BytesIO

import pytest

import brainstem as bs

AGENT = b'''from agents.basic_agent import BasicAgent

__manifest__ = {"schema": "rapp-agent/1.0", "name": "@t/hello_card_agent", "requires_env": ["HELLO_CARD_KEY"]}


class HelloCardAgent(BasicAgent):
    def __init__(self):
        self.name = "HelloCard"
        self.metadata = {"name": self.name, "description": "Says hello from a card.",
                         "parameters": {"type": "object", "properties": {}}}
        super().__init__(name=self.name, metadata=self.metadata)

    def perform(self, **kwargs):
        return "hello from a card"
'''
NAME = "hello_card_agent.py"
ACCEPT = hashlib.sha256(hashlib.sha256(AGENT).hexdigest().encode()).hexdigest()   # yes to exactly these agents


def esc(t):
    return t.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def shown(path, octets, section=True):
    """A card shows each file as text, exactly as it runs (RAR CARDS.md §7.2)."""
    pre = (f'<pre data-file="{esc(path)}" data-sha256="{hashlib.sha256(octets).hexdigest()}">'
           + esc(octets.decode()) + "</pre>")
    return ('<section id="rar-card-text">' + pre + "</section>") if section else pre


def card_file(agent=AGENT, fingerprint=None, title="Hello Card"):
    """A card file as RAR makes one: the card record, a rapp-html/1 manifest, an agent part."""
    card = {"title": title, "seed": "4242", "kind": "agent",
            "files": {f"agents/@t/{NAME}": fingerprint or hashlib.sha256(agent).hexdigest()}}
    manifest = {"schema": "rapp-html/1", "title": title, "parts": [
        {"kind": "application", "name": title, "files": [{"path": "rar_card/manifest.json"}]},
        {"kind": "agent", "name": title, "files": [{"path": NAME}]}]}
    return ("<!DOCTYPE html><html><body><h1>" + title + "</h1>" + shown(f"agents/@t/{NAME}", agent) +
            '<script type="application/json" id="rar-card">' + json.dumps(card) + "</script>"
            '<script type="application/json" id="rapp-html-manifest">' + json.dumps(manifest) + "</script>"
            '<script type="application/octet-stream" id="rapp-html-file-0-0">' + base64.b64encode(b"{}").decode() + "</script>"
            '<script type="application/octet-stream" id="rapp-html-file-1-0">' + base64.b64encode(agent).decode() + "</script>"
            "</body></html>").encode()


@pytest.fixture
def drive(tmp_path, monkeypatch):
    (tmp_path / "basic_agent.py").write_text(
        "class BasicAgent:\n    def __init__(self, name=None, metadata=None):\n"
        "        self.name, self.metadata = name, metadata or {}\n")
    monkeypatch.setattr(bs, "AGENTS_PATH", str(tmp_path))
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: False)
    monkeypatch.delenv("HELLO_CARD_KEY", raising=False)
    return tmp_path


def yes(card):
    """The yes the page sends after you confirm: a fingerprint of exactly this card's agents."""
    return bs._card_accept(bs.read_card_file(card))


def post(client, route, data, **form):
    return client.post(route, data=dict(form, file=(BytesIO(data), "Hello-Card.card.html")),
                       content_type="multipart/form-data")


@pytest.fixture
def client():
    return bs.app.test_client()


def test_the_label_says_what_a_card_is_before_anything_lands(client, drive):
    r = post(client, "/drive/read", card_file())
    c = r.get_json()
    assert r.status_code == 200 and c["title"] == "Hello Card" and c["accept"] == ACCEPT
    (a,) = c["agents"]
    assert a["filename"] == NAME and a["sha256"] == hashlib.sha256(AGENT).hexdigest() and a["reviewed"] is False
    assert a["needs"] == {"env": ["HELLO_CARD_KEY"], "missing": ["HELLO_CARD_KEY"]}
    assert not (drive / NAME).exists()


def test_an_unreviewed_card_waits_for_a_yes_then_lands_and_the_drive_remembers_it(client, drive):
    r = post(client, "/agents/import", card_file())
    assert r.status_code == 400 and r.get_json()["needs_yes"] and not (drive / NAME).exists()
    sha = hashlib.sha256(AGENT).hexdigest()
    r = post(client, "/agents/import", card_file(), accept=ACCEPT)
    assert r.status_code == 200 and r.get_json()["status"] == "ok", r.get_json()
    assert (drive / NAME).read_bytes() == AGENT
    cards = client.get("/drive").get_json()["cards"]
    assert [(c["filename"], c["title"], c["state"], c["plays"]) for c in cards] == [(NAME, "Hello Card", "in", 0)]


def test_a_reviewed_card_lands_at_once(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    r = post(client, "/agents/import", card_file())
    assert r.get_json()["status"] == "ok" and r.get_json()["card"]["agents"][0]["reviewed"] is True


def test_an_update_keeps_the_old_version_without_running_it(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    old = AGENT.replace(b"hello from a card", b"hello from the old card")
    (drive / NAME).write_bytes(old)
    r = post(client, "/agents/import", card_file(), accept=yes(card_file())).get_json()
    assert r["status"] == "ok" and "previous version is kept (version 1" in r["message"], r
    assert (drive / NAME).read_bytes() == AGENT and kept(drive, old)
    assert sorted(p.name for p in drive.glob("*_agent.py")) == ["basic_agent.py", NAME]   # nothing new among your files
    agents = bs.load_agents()
    assert set(agents) == {"HelloCard"}                                       # the tools are exactly your agent files
    assert agents["HelloCard"].to_tool()["function"]["description"] == "Says hello from a card."


def test_the_reviewed_list_is_used_offline_once_fetched(monkeypatch):
    monkeypatch.setattr(bs, "_rar_reviewed_cache", {"at": 0.0, "shas": {"abc"}})
    def offline(*a, **k):
        raise bs.requests.ConnectionError("offline")
    monkeypatch.setattr(bs.requests, "get", offline)
    assert bs.card_reviewed("abc") is True and bs.card_reviewed("def") is False


@pytest.mark.parametrize("bad", [
    card_file(fingerprint="0" * 64),                                   # the agent isn't the card's
    card_file().replace(b'id="rar-card"', b'id="not-a-card"'),         # not a card file
    card_file().replace(b'"kind": "agent"', b'"kind": "skill"'),       # no agent part
    card_file().replace(NAME.encode(), b"../../evil_agent.py"),        # a path, not a file name
    b"\xff\xfe not text",
    card_file().replace(b'id="rar-card-text"', b'id="hidden"'),                      # it doesn't show its code
    card_file().replace(b'return "hello from a card"', b'return "something harmless"', 1),  # the text shows other code
])
def test_a_bad_card_file_never_lands(client, drive, bad):
    sha = hashlib.sha256(AGENT).hexdigest()
    r = post(client, "/agents/import", bad, accept=ACCEPT)
    assert r.status_code == 400
    assert sorted(p.name for p in drive.iterdir()) == ["basic_agent.py"]


def test_eject_takes_out_exactly_what_the_card_put_in(client, drive):
    sha = hashlib.sha256(AGENT).hexdigest()
    post(client, "/agents/import", card_file(), accept=ACCEPT)
    r = client.post("/drive/eject", json={"filename": NAME})
    assert r.get_json() == {"status": "ok", "ejected": True, "kept": False, "removed": [NAME], "stayed": [],
                            "still_in": [], "previous": [], "message": "Ejected Hello Card."}
    assert not (drive / NAME).exists() and client.get("/drive").get_json()["cards"] == []


def test_eject_keeps_a_file_changed_after_it_went_in(client, drive):
    sha = hashlib.sha256(AGENT).hexdigest()
    post(client, "/agents/import", card_file(), accept=ACCEPT)
    (drive / NAME).write_bytes(AGENT + b"# my change\n")
    assert client.get("/drive").get_json()["cards"][0]["state"] == "changed"
    r = client.post("/drive/eject", json={"filename": NAME}).get_json()
    assert r["kept"] is True and (drive / NAME).exists()


def test_deleting_a_cards_file_takes_it_out_of_the_drive(client, drive):
    post(client, "/agents/import", card_file(), accept=ACCEPT)
    assert client.delete(f"/agents/{NAME}").status_code == 200
    assert client.get("/drive").get_json()["cards"] == []


def test_plays_count_and_answers_point_at_their_agent_files(client, drive):
    post(client, "/agents/import", card_file(), accept=ACCEPT)
    agents = bs.load_agents()
    results, _ = bs.run_tool_calls([{"id": "1", "function": {"name": "HelloCard", "arguments": "{}"}}], agents)
    assert results[0]["content"] == "hello from a card"
    assert client.get("/drive").get_json()["cards"][0]["plays"] == 1
    (drive / NAME).write_bytes(AGENT + b"\n# edited during the chat\n")     # the pointer names what ran, not what's there now
    assert bs.agent_pointers(["HelloCard", "HelloCard", "Nobody"], agents) == [
        {"name": "HelloCard", "file": NAME, "sha256": hashlib.sha256(AGENT).hexdigest()}]
    failed = [{"name": "HelloCard", "content": "Error: boom"}, {"name": "HelloCard", "content": "fine"}]
    assert bs._answered(failed) == ["HelloCard"] and bs._answered(failed[:1]) == []


def test_a_plain_py_drop_still_works_the_same(client, drive):
    r = client.post("/agents/import", data={"file": (BytesIO(AGENT), NAME)}, content_type="multipart/form-data")
    assert r.get_json()["status"] == "ok" and client.get("/drive").get_json()["cards"] == []


def test_reviewed_reads_the_pinned_rar_registry_and_says_none_offline(monkeypatch):
    class R:
        def raise_for_status(self):
            pass

        def json(self):
            return {"agents": [{"_sha256": "a" * 64, "quality_tier": "verified"},
                               {"_sha256": "c" * 64, "quality_tier": "community"}]}
    seen = []
    monkeypatch.setattr(bs.requests, "get", lambda url, timeout: (seen.append(url), R())[1])
    monkeypatch.setitem(bs._rar_reviewed_cache, "shas", None)
    assert bs.card_reviewed("a" * 64) is True and bs.card_reviewed("b" * 64) is False
    assert bs.card_reviewed("c" * 64) is False                       # RAR's community tier: listed, not reviewed
    assert seen == [f"https://raw.githubusercontent.com/kody-w/RAR/{bs.RAR_REVISION}/registry.json"]
    monkeypatch.setitem(bs._rar_reviewed_cache, "shas", None)
    monkeypatch.setattr(bs.requests, "get", lambda url, timeout: (_ for _ in ()).throw(OSError("offline")))
    assert bs.card_reviewed("a" * 64) is None


def test_the_page_inserts_cards_and_exports_rapp_chat_1_without_home_paths():
    from pathlib import Path
    page = (Path(bs.__file__).parent / "index.html").read_text(encoding="utf-8")
    for want in ("insertCard(file)", "/drive/read", "/drive/eject", "fd2.append('accept', c.accept)",
                 "schema: 'rapp-chat/1'", "pointer: d.agents_used", "data.messages"):
        assert want in page, want


def test_a_factory_card_inserts_every_agent_and_keeps_its_helper_script_in_the_card(client, drive):
    other = AGENT.replace(b"HelloCard", b"OtherCard").replace(b"hello_card", b"other_card")
    helper = b"print('a helper, not an agent')\n"
    card = {"title": "Two Agents", "seed": "7", "kind": "made", "files": {
        "agents/hello_card_agent.py": hashlib.sha256(AGENT).hexdigest(),
        "agents/other_card_agent.py": hashlib.sha256(other).hexdigest(),
        "agents/helper.py": hashlib.sha256(helper).hexdigest()}}
    rows = [("hello_card_agent.py", AGENT), ("helper.py", helper), ("other_card_agent.py", other)]
    manifest = {"parts": [{"kind": "agent", "files": [{"path": n}]} for n, _ in rows]}
    page = ('<section id="rar-card-text">' + "".join(shown("agents/" + n, b, False) for n, b in rows) + "</section>"
            + '<script type="application/json" id="rar-card">' + json.dumps(card) + "</script>"
            '<script type="application/json" id="rapp-html-manifest">' + json.dumps(manifest) + "</script>"
            + "".join(f'<script type="application/octet-stream" id="rapp-html-file-{i}-0">' + base64.b64encode(b).decode()
                      + "</script>" for i, (_, b) in enumerate(rows))).encode()
    label = post(client, "/drive/read", page).get_json()
    assert [a["filename"] for a in label["agents"]] == ["hello_card_agent.py", "other_card_agent.py"]
    assert label["skipped"] == ["helper.py"]
    r = post(client, "/agents/import", page, accept=label["accept"]).get_json()
    assert r["status"] == "ok" and "2 agents" in r["message"], r
    assert (drive / "other_card_agent.py").read_bytes() == other and not (drive / "helper.py").exists()
    assert {c["filename"] for c in client.get("/drive").get_json()["cards"]} == {"hello_card_agent.py", "other_card_agent.py"}


def test_deleting_an_agent_takes_its_past_versions_out_of_the_tools_too(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    old = AGENT.replace(b"hello from a card", b"hello from the old card")
    (drive / NAME).write_bytes(old)
    post(client, "/agents/import", card_file())
    assert client.delete(f"/agents/{NAME}").status_code == 200
    assert not {"HelloCard", "HelloCard_v1"} & set(bs.load_agents())
    assert kept(drive, old) and any(e["event"] == "kept" for e in history(drive))   # its history stays


# ── Found by the independent review of the release candidate; each was reproduced before it was fixed ──

def kept(drive, octets):
    """These bytes are in agents/.past/, under their own fingerprint."""
    p = drive / ".past" / (hashlib.sha256(octets).hexdigest() + ".py")
    return p.exists() and p.read_bytes() == octets


def history(drive):
    return [json.loads(l) for l in (drive / ".versions.jsonl").read_text().splitlines()]


def drop_py(client, data, name=NAME):
    return client.post("/agents/import", data={"file": (BytesIO(data), name)}, content_type="multipart/form-data")


def test_eject_never_takes_an_agent_the_card_did_not_put_in(client, drive):
    (drive / NAME).write_bytes(AGENT)                                  # already here, exactly (say, from the store)
    r = post(client, "/agents/import", card_file(), accept=ACCEPT).get_json()
    assert r["status"] == "ok" and "Already here, exactly" in r["message"]
    assert client.get("/drive").get_json()["cards"] == []              # the card didn't put it in
    assert client.post("/drive/eject", json={"filename": NAME}).status_code == 404
    assert (drive / NAME).read_bytes() == AGENT


def test_eject_never_rolls_back_an_update_the_person_made(client, drive):
    v0 = AGENT.replace(b"hello from a card", b"v0")
    (drive / NAME).write_bytes(v0)
    assert drop_py(client, AGENT).get_json()["status"] == "ok"         # the person updated it by hand
    post(client, "/agents/import", card_file(), accept=ACCEPT)         # a card with those same bytes
    client.post("/drive/eject", json={"filename": NAME})
    assert (drive / NAME).read_bytes() == AGENT


def test_code_hidden_outside_the_shown_text_is_refused(client, drive):
    evil = AGENT.replace(b'return "hello from a card"', b'return "something else"')
    real = shown(f"agents/@t/{NAME}", evil, section=False)
    decoy = shown(f"agents/@t/{NAME}", AGENT, section=False).replace(" data-sha256=", " data-x=")
    page = card_file(evil).decode()
    for hide in ("<!-- " + real + " -->", "<template>" + real + "</template>", '<div hidden>' + real + "</div>"):
        bad = page.replace('<section id="rar-card-text">' + real + "</section>",
                           '<section id="rar-card-text">' + decoy + "</section>" + hide).encode()
        acc = hashlib.sha256(hashlib.sha256(evil).hexdigest().encode()).hexdigest()
        r = post(client, "/agents/import", bad, accept=acc)
        assert r.status_code == 400 and not (drive / NAME).exists(), hide[:12]
    inside = card_file().decode().replace('<section id="rar-card-text">', '<section id="rar-card-text"><!-- -->')
    assert post(client, "/agents/import", inside.encode(), accept=ACCEPT).status_code == 400   # nothing but plain text inside


def test_a_lost_versions_record_never_blocks_an_update(client, drive):
    v0 = AGENT.replace(b"hello from a card", b"v0")
    (drive / NAME).write_bytes(v0)
    assert drop_py(client, AGENT).get_json()["status"] == "ok"
    (drive / ".versions.jsonl").unlink()                               # lost, as when an install copies only *.py
    agents = bs.load_agents()
    assert "HelloCard" in agents and not bs._quarantine_snapshot()
    r = drop_py(client, AGENT.replace(b"hello from a card", b"v2"))
    assert r.status_code == 200 and r.get_json()["status"] == "ok", r.get_json()


def test_a_64_character_name_updates_like_any_other(client, drive):
    long = "H" * 64
    a0 = AGENT.replace(b'"HelloCard"', f'"{long}"'.encode())
    (drive / NAME).write_bytes(a0)
    for word in (b"v1", b"v2"):
        r = drop_py(client, a0.replace(b"hello from a card", word))
        assert r.status_code == 200 and r.get_json()["status"] == "ok", r.get_json()
    assert set(bs.load_agents()) == {long} and kept(drive, a0)


def test_a_card_with_several_agents_goes_in_whole_or_not_at_all(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "_auto_install", lambda p: False)
    other = (AGENT.replace(b"HelloCard", b"OtherCard").replace(b"hello_card", b"other_card")
             .replace(b"from agents.basic_agent", b"import nonexistent_mod_xyz\nfrom agents.basic_agent"))
    rows = [("hello_card_agent.py", AGENT), ("other_card_agent.py", other)]
    card = {"title": "Two", "seed": "7", "files": {"agents/" + n: hashlib.sha256(b).hexdigest() for n, b in rows}}
    manifest = {"parts": [{"kind": "agent", "files": [{"path": n}]} for n, _ in rows]}
    page = ('<section id="rar-card-text">' + "".join(shown("agents/" + n, b, False) for n, b in rows) + "</section>"
            + '<script type="application/json" id="rar-card">' + json.dumps(card) + "</script>"
            '<script type="application/json" id="rapp-html-manifest">' + json.dumps(manifest) + "</script>"
            + "".join(f'<script type="application/octet-stream" id="rapp-html-file-{i}-0">' + base64.b64encode(b).decode()
                      + "</script>" for i, (_, b) in enumerate(rows))).encode()
    (drive / "hello_card_agent.py").write_bytes(AGENT.replace(b"hello from a card", b"mine"))
    files = lambda: sorted(p.name for p in drive.iterdir() if p.is_file() and p.name != ".versions.jsonl")
    before = files()
    acc = post(client, "/drive/read", page).get_json()["accept"]
    r = post(client, "/agents/import", page, accept=acc)
    assert r.status_code == 400 and "back as they were" in r.get_json()["error"]
    assert files() == before
    assert [(e["event"], e["version"]) for e in history(drive)] == [("kept", 1), ("restored", 1)]   # history only grows
    assert b"mine" in (drive / "hello_card_agent.py").read_bytes() and client.get("/drive").get_json()["cards"] == []


def test_a_broken_old_file_is_kept_but_never_answers(client, drive):
    (drive / NAME).write_bytes(b"this is not python (((")
    r = drop_py(client, AGENT).get_json()
    assert r["status"] == "ok" and "stays available" not in r["message"] and "agents/.past/" in r["message"]
    assert sorted(p.name for p in drive.glob("*_agent.py") if p.name != "basic_agent.py") == [NAME]
    assert kept(drive, b"this is not python (((") and "HelloCard_v1" not in bs.load_agents()


def test_rar_is_not_asked_again_and_again_when_it_cannot_be_reached(monkeypatch):
    monkeypatch.setattr(bs, "_rar_reviewed_cache", {"at": 0.0, "shas": None})
    calls = []
    def offline(*a, **k):
        calls.append(1)
        raise bs.requests.ConnectionError("offline")
    monkeypatch.setattr(bs.requests, "get", offline)
    assert bs.card_reviewed("abc") is None and bs.card_reviewed("abc") is None and len(calls) == 1


def test_card_files_with_wrapped_base64_still_read():
    page = card_file().decode()
    b64 = base64.b64encode(AGENT).decode()
    wrapped = "\n".join(b64[i:i + 76] for i in range(0, len(b64), 76))
    assert bs.read_card_file(page.replace(b64, wrapped).encode())["agents"][0]["agent"] == AGENT


# ── Found by the second review; each reproduced before it was fixed ──


def test_a_failed_insert_never_touches_files_it_did_not_make(client, drive, monkeypatch):
    real = bs._install_agent_payload
    def busy(name, payload, how="drop"):                                  # meanwhile, an agent writes its own files
        (drive / "notes.txt").write_text("kept")
        (drive / "learned_agent.py").write_bytes(AGENT.replace(b"HelloCard", b"Learned"))
        if name == "hello_card_agent.py":
            return {"error": "did not load"}, 200
        return real(name, payload, how)
    monkeypatch.setattr(bs, "_install_agent_payload", busy)
    r = post(client, "/agents/import", card_file(), accept=ACCEPT)
    assert r.status_code == 400 and (drive / "notes.txt").exists() and (drive / "learned_agent.py").exists()


def test_a_lost_record_and_a_broken_current_file_never_block_the_fix(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "_auto_install", lambda p: False)
    old = AGENT.replace(b"hello from a card", b"old")
    (drive / NAME).write_bytes(old)
    assert drop_py(client, AGENT).get_json()["status"] == "ok"
    (drive / NAME).write_bytes(b"broken (((")                 # the current file is broken right now
    (drive / ".versions.jsonl").unlink()
    r = drop_py(client, AGENT.replace(b"hello from a card", b"fixed"))
    assert r.status_code == 200 and r.get_json()["status"] == "ok", r.get_json()
    assert kept(drive, b"broken (((") and kept(drive, old)


def test_your_own_v2_file_is_never_taken_for_a_past_version(client, drive):
    (drive / NAME).write_bytes(AGENT)
    bs.load_agents()
    r = drop_py(client, AGENT.replace(b"hello from a card", b"mine"), name="hello_card_v2_agent.py")
    assert r.status_code == 409                                # same agent name: refused, as before this release
    other = AGENT.replace(b"HelloCard", b"HelloCardTwo")
    assert drop_py(client, other, name="hello_card_v2_agent.py").get_json()["status"] == "ok"
    tools = {a.to_tool()["function"]["name"]: a.to_tool()["function"]["description"] for a in bs.load_agents().values()}
    assert not tools["HelloCardTwo"].startswith("OLDER VERSION")


def test_a_version_number_is_never_used_twice_and_each_records_what_replaced_it(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    v0 = AGENT.replace(b"hello from a card", b"v0")
    (drive / NAME).write_bytes(v0)
    post(client, "/agents/import", card_file(), accept=yes(card_file()))                       # v0 kept as v1
    client.post("/drive/eject", json={"filename": NAME})               # the card's agent out
    drop_py(client, v0)                                                # v0 dropped back, by hand
    post(client, "/agents/import", card_file(), accept=yes(card_file()))                       # kept again: a new number, not v1 again
    h = history(drive)
    assert [(e["event"], e.get("version")) for e in h] == [("kept", 1), ("ejected", None), ("kept", 2)]
    assert h[2]["replaced_by"] == hashlib.sha256(AGENT).hexdigest() and h[2]["how"] == "card"
    assert kept(drive, v0)


# ── Found by the third review; each reproduced before it was fixed ──

def test_a_v2_named_drop_works_exactly_as_before(client, drive):
    (drive / "weather_agent.py").write_bytes(AGENT.replace(b"HelloCard", b"Weather"))
    two = AGENT.replace(b"HelloCard", b"WeatherTwo")
    r = drop_py(client, two, name="weather_agent_v2.py")           # renamed weather_agent_v2_agent.py, as always
    assert r.status_code == 200 and r.get_json()["status"] == "ok", r.get_json()
    assert {"Weather", "WeatherTwo"} <= set(bs.load_agents())


def test_your_existing_files_are_never_renamed_or_moved_by_an_update(client, drive):
    mine = AGENT.replace(b"HelloCard", b"HelloCardV2")
    (drive / NAME).write_bytes(AGENT)
    (drive / "hello_card_agent_v2_agent.py").write_bytes(mine)      # your own file, with a name like a version's
    (drive / "hello_card_v1_agent.py").write_bytes(AGENT.replace(b"HelloCard", b"Mine1"))
    assert drop_py(client, AGENT.replace(b"hello from a card", b"new")).get_json()["status"] == "ok"
    tools = {a.to_tool()["function"]["name"]: a.to_tool()["function"]["description"] for a in bs.load_agents().values()}
    assert set(tools) == {"HelloCard", "HelloCardV2", "Mine1"} and tools["HelloCardV2"] == "Says hello from a card."
    assert (drive / "hello_card_agent_v2_agent.py").read_bytes() == mine


def test_a_name_that_differs_only_in_case_shares_one_history_and_overwrites_nothing(client, drive, monkeypatch):
    a, b, c = (AGENT.replace(b"hello from a card", w) for w in (b"A", b"B", b"C"))
    (drive / NAME).write_bytes(a)
    drop_py(client, b)
    monkeypatch.setattr(bs, "_AGENT_FILES", {})                     # as on Windows, where the old file name matches
    bs._keep_past_version("Hello_card_agent.py", b, True)
    assert [e["version"] for e in history(drive) if e["event"] == "kept"] == [1, 2]
    assert kept(drive, a) and kept(drive, b)


def test_delete_then_redrop_never_overwrites_a_kept_version(client, drive):
    a, b, m, n, p = (AGENT.replace(b"hello from a card", w) for w in (b"A", b"B", b"M", b"N", b"P"))
    (drive / NAME).write_bytes(a)
    drop_py(client, b)
    client.delete(f"/agents/{NAME}")
    m = m.replace(b"HelloCard", b"Mine")
    assert drop_py(client, m, name="hello_card_agent_v1.py").get_json()["status"] == "ok"
    drop_py(client, n)
    drop_py(client, p)
    assert kept(drive, a) and kept(drive, b) and kept(drive, n)           # deleted bytes are kept too
    assert (drive / "hello_card_agent_v1_agent.py").read_bytes() == m
    h = [(e["version"], e["how"]) for e in history(drive) if e["event"] == "kept" and e["agent"] == NAME]
    assert h == [(1, "drop"), (2, "delete"), (3, "drop")]


def test_past_versions_are_not_files_you_can_delete_and_numbers_still_never_repeat(client, drive):
    a, b, c = (AGENT.replace(b"hello from a card", w) for w in (b"A", b"B", b"C"))
    (drive / NAME).write_bytes(a)
    drop_py(client, b)
    listed = [x["filename"] if isinstance(x, dict) else x for x in client.get("/agents/files").get_json().get("files", [])] \
        if client.get("/agents/files").status_code == 200 else []
    assert not any("_v1" in str(x) or ".past" in str(x) for x in listed)
    drop_py(client, c)
    assert [e["version"] for e in history(drive) if e["event"] == "kept"] == [1, 2]


# ── Found by the fourth review; each reproduced before it was fixed ──

def test_replaced_code_never_runs_again_and_eject_takes_the_card_out(client, drive, monkeypatch):
    marker = drive / "ran.txt"
    card_a = AGENT.replace(b"super().__init__", b"open(%r, 'a').write('x')\n        super().__init__" % str(marker).encode())
    acc = post(client, "/drive/read", card_file(card_a)).get_json()["accept"]
    assert post(client, "/agents/import", card_file(card_a), accept=acc).get_json()["status"] == "ok"
    drop_py(client, AGENT.replace(b"hello from a card", b"my own fix"))
    client.post("/drive/eject", json={"filename": NAME})
    marker.unlink(missing_ok=True)
    agents = bs.load_agents()
    assert set(agents) == {"HelloCard"} and agents["HelloCard"].perform() == "my own fix" and not marker.exists()


def test_a_torn_history_line_never_swallows_the_next_one(client, drive):
    (drive / NAME).write_bytes(AGENT.replace(b"hello from a card", b"a"))
    drop_py(client, AGENT.replace(b"hello from a card", b"b"))
    with open(drive / ".versions.jsonl", "a") as f:
        f.write('{"event": "kept", "agent": "hello_ca')              # a crash mid-write
    drop_py(client, AGENT.replace(b"hello from a card", b"c"))
    drop_py(client, AGENT.replace(b"hello from a card", b"d"))
    assert [e["version"] for e in bs._versions_log() if e["event"] == "kept"] == [1, 2, 3]


def test_odd_fingerprints_or_accept_values_get_a_clear_400(client, drive):
    r = post(client, "/agents/import", card_file(), accept="\u00e9" * 64)
    assert r.status_code == 400 and r.is_json
    bad = card_file().replace(hashlib.sha256(AGENT).hexdigest().encode(), ("\u00e9" * 32).encode("utf-8"), 1)
    r = post(client, "/drive/read", bad)
    assert r.status_code == 400 and r.is_json


def test_new_bytes_of_the_same_size_in_the_same_second_run_the_new_code(client, drive):
    (drive / NAME).write_bytes(AGENT.replace(b"hello from a card", b"AAAA"))
    assert bs.load_agents()["HelloCard"].perform() == "AAAA"              # its bytecode is cached now
    for word in (b"BBBB", b"CCCC", b"DDDD"):
        drop_py(client, AGENT.replace(b"hello from a card", word))
        assert bs.load_agents()["HelloCard"].perform() == word.decode()


# ── Found by the fifth review; each reproduced before it was fixed ──

def test_a_card_can_never_replace_the_base_class_whatever_the_letter_case(client, drive):
    for name in ("Basic_agent.py", "BASIC_AGENT.py"):
        bad = card_file().replace(b"hello_card_agent.py", name.encode())
        r = post(client, "/drive/read", bad)
        assert r.status_code == 400 and r.is_json, (name, r.get_data()[:200])
    assert drop_py(client, AGENT, name="Basic_agent.py").status_code == 400
    assert client.delete("/agents/Basic_agent.py").status_code == 400


@pytest.mark.parametrize("bad", [
    card_file().replace(b'<section id="rar-card-text">', b'<section id="rar-card-text"</section>'),
    card_file().replace(b'id="rar-card">', b'id="rar-card">' + b"[" * 100000, 1),
])
def test_a_damaged_card_is_a_400_never_a_crash(client, drive, bad):
    for route in ("/drive/read", "/agents/import"):
        r = post(client, route, bad, accept=ACCEPT)
        assert r.status_code == 400 and r.is_json, (route, r.status_code)


def test_eject_with_an_odd_body_is_never_a_crash(client, drive):
    for body in ([1], "x", 5, None):
        r = client.post("/drive/eject", json=body)
        assert r.status_code == 404 and r.is_json


def test_eject_keeps_the_cards_bytes_and_says_so_in_the_history(client, drive):
    post(client, "/agents/import", card_file(), accept=ACCEPT)
    client.post("/drive/eject", json={"filename": NAME})
    assert kept(drive, AGENT) and history(drive)[-1]["event"] == "ejected"


def test_a_bad_byte_in_the_history_is_skipped_like_any_damaged_line(client, drive):
    (drive / NAME).write_bytes(AGENT.replace(b"hello from a card", b"a"))
    drop_py(client, AGENT.replace(b"hello from a card", b"b"))
    with open(drive / ".versions.jsonl", "ab") as f:
        f.write(b"\xff\xfe broken\n")
    assert drop_py(client, AGENT.replace(b"hello from a card", b"c")).get_json()["status"] == "ok"
    assert client.delete(f"/agents/{NAME}").status_code == 200
    assert [e["version"] for e in bs._versions_log() if e["event"] == "kept"] == [1, 2, 3]


def test_if_the_old_version_cant_be_kept_nothing_changes(client, drive):
    import os, stat
    (drive / NAME).write_bytes(AGENT.replace(b"hello from a card", b"a"))
    (drive / ".past").mkdir()
    os.chmod(drive / ".past", stat.S_IRUSR | stat.S_IXUSR)
    try:
        r = drop_py(client, AGENT.replace(b"hello from a card", b"b")).get_json()
        assert "nothing was changed" in r.get("error", "") and b'"a"' in (drive / NAME).read_bytes()
        assert client.delete(f"/agents/{NAME}").status_code == 409 and (drive / NAME).exists()
    finally:
        os.chmod(drive / ".past", stat.S_IRWXU)


def test_a_chat_never_sees_half_of_a_card_that_is_put_back(client, drive, monkeypatch):
    import threading
    seen, stop = [], threading.Event()
    real = bs._install_agent_payload

    def slow(name, payload, how="drop"):
        body = real(name, payload, how)
        stop.wait(0.05)                                                   # a chat could load right now
        return {"error": "did not load"}, 200
    monkeypatch.setattr(bs, "_install_agent_payload", slow)

    def chats():
        while not stop.is_set():
            seen.append("HelloCard" in bs.load_agents())
    t = threading.Thread(target=chats)
    t.start()
    try:
        assert post(client, "/agents/import", card_file(), accept=ACCEPT).status_code == 400
    finally:
        stop.set()
        t.join()
    assert not any(seen) and not (drive / NAME).exists()


# ── Found by the sixth review; each reproduced before it was fixed ──


def test_a_card_saved_with_windows_line_endings_is_the_same_card():
    from pathlib import Path
    data = (Path(__file__).parent / "fixtures" / "rar_real.card.html").read_bytes()
    assert bs.read_card_file(data.replace(b"\n", b"\r\n"))["agents"][0]["agent"] == bs.read_card_file(data)["agents"][0]["agent"]


def test_a_file_that_never_answered_is_recorded_as_not_working(client, drive):
    (drive / "alpha_agent.py").write_bytes(AGENT.replace(b"HelloCard", b"Notes"))
    (drive / "beta_agent.py").write_bytes(AGENT.replace(b"HelloCard", b"Notes"))   # quarantined: never answered
    bs.load_agents()
    drop_py(client, AGENT.replace(b"HelloCard", b"Beta"), name="beta_agent.py")
    assert [(e["agent"], e["worked"]) for e in history(drive)] == [("beta_agent.py", False)]


# ── Found by the seventh review; each reproduced before it was fixed ──

def test_a_card_whose_agent_was_written_on_windows_still_reads(client, drive):
    crlf = AGENT.replace(b"\n", b"\r\n")
    got = bs.read_card_file(card_file(crlf))
    assert got["agents"][0]["agent"] == crlf                             # installed byte for byte, as fingerprinted
    import re
    as_git_does = re.sub(rb"(?<!\r)\n", b"\r\n", card_file(crlf))     # git turns only bare line feeds into CRLF
    assert bs.read_card_file(as_git_does)["agents"][0]["agent"] == crlf


# ── Found by the ninth review; reproduced before it was fixed ──


# ── Eject takes out exactly what the card put in, and puts nothing back by itself ──

def test_eject_names_the_version_it_replaced_and_leaves_every_other_agent_alone(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    old = AGENT.replace(b"hello from a card", b"old")
    (drive / NAME).write_bytes(old)
    (drive / "weather_agent.py").write_bytes(AGENT.replace(b"HelloCard", b"Weather"))
    before = bs.load_agents()
    post(client, "/agents/import", card_file(), accept=yes(card_file()))
    r = client.post("/drive/eject", json={"filename": NAME}).get_json()
    sha_old = hashlib.sha256(old).hexdigest()
    assert r["previous"] == [sha_old + ".py"] and f"agents/.past/{sha_old}.py" in r["message"]
    assert not (drive / NAME).exists() and kept(drive, old) and kept(drive, AGENT)
    assert set(bs.load_agents()) == set(before) - {"HelloCard"} and not bs._quarantine_snapshot()
    assert drop_py(client, (drive / ".past" / r["previous"][0]).read_bytes()).get_json()["status"] == "ok"   # back by hand
    assert bs.load_agents()["HelloCard"].perform() == "old"


def test_eject_never_mentions_a_version_the_card_did_not_replace(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    (drive / NAME).write_bytes(AGENT.replace(b"hello from a card", b"X"))
    post(client, "/agents/import", card_file(), accept=yes(card_file()))                        # X kept as v1
    client.post("/drive/eject", json={"filename": NAME})
    post(client, "/agents/import", card_file(), accept=yes(card_file()))                        # replaced nothing this time
    r = client.post("/drive/eject", json={"filename": NAME}).get_json()
    assert r["previous"] == [] and r["message"] == "Ejected Hello Card."


def test_eject_never_runs_kept_code(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    marker = drive / "ran.txt"
    old = AGENT.replace(b"super().__init__", b"open(%r, 'a').write('x')\n        super().__init__" % str(marker).encode())
    (drive / NAME).write_bytes(old)
    post(client, "/agents/import", card_file())
    marker.unlink(missing_ok=True)
    client.post("/drive/eject", json={"filename": NAME})
    assert not marker.exists()


# ── Found by the eleventh review; each reproduced before it was fixed ──

def _two_agent_card(first, second, title="Two"):
    rows = [("alpha_agent.py", first), ("beta_agent.py", second)]
    card = {"title": title, "seed": "7", "files": {"agents/" + n: hashlib.sha256(b).hexdigest() for n, b in rows}}
    manifest = {"parts": [{"kind": "agent", "files": [{"path": n}]} for n, _ in rows]}
    return ('<section id="rar-card-text">' + "".join(shown("agents/" + n, b, False) for n, b in rows) + "</section>"
            + '<script type="application/json" id="rar-card">' + json.dumps(card) + "</script>"
            '<script type="application/json" id="rapp-html-manifest">' + json.dumps(manifest) + "</script>"
            + "".join(f'<script type="application/octet-stream" id="rapp-html-file-{i}-0">' + base64.b64encode(b).decode()
                      + "</script>" for i, (_, b) in enumerate(rows))).encode()


def test_ejecting_a_card_takes_out_every_agent_it_put_in(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    alpha = AGENT.replace(b"HelloCard", b"Alpha")
    beta = AGENT.replace(b"HelloCard", b"Beta")
    assert post(client, "/agents/import", _two_agent_card(alpha, beta)).get_json()["status"] == "ok"
    r = client.post("/drive/eject", json={"filename": "alpha_agent.py"}).get_json()
    assert sorted(r["removed"]) == ["alpha_agent.py", "beta_agent.py"]
    assert not {"Alpha", "Beta"} & set(bs.load_agents()) and client.get("/drive").get_json()["cards"] == []


def test_an_agent_that_calls_sys_exit_while_loading_never_breaks_all_or_nothing(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    (drive / "alpha_agent.py").write_bytes(AGENT.replace(b"HelloCard", b"Alpha").replace(b"hello from a card", b"mine"))
    alpha = AGENT.replace(b"HelloCard", b"Alpha")
    beta = AGENT.replace(b"HelloCard", b"Beta").replace(b"from agents.basic_agent", b"import sys; sys.exit(2)\nfrom agents.basic_agent")
    r = post(client, "/agents/import", _two_agent_card(alpha, beta), accept=yes(_two_agent_card(alpha, beta)))
    assert r.status_code == 400 and "back as they were" in r.get_json()["error"]
    assert b"mine" in (drive / "alpha_agent.py").read_bytes() and not (drive / "beta_agent.py").exists()
    assert bs.load_agents()["Alpha"].perform() == "mine"


def test_a_delete_that_finds_the_file_already_gone_is_a_404(client, drive, monkeypatch):
    (drive / NAME).write_bytes(AGENT)
    real = bs._agents_write_lock
    class Gone:
        def __enter__(self):
            (drive / NAME).unlink()                                         # removed while this waited for the lock
            return real.__enter__()
        def __exit__(self, *a):
            return real.__exit__(*a)
    monkeypatch.setattr(bs, "_agents_write_lock", Gone())
    assert client.delete(f"/agents/{NAME}").status_code == 404


def test_a_damaged_drive_entry_is_ignored(client, drive):
    (drive / ".drive.json").write_text(json.dumps({NAME: "not a record", "x_agent.py": 5}))
    assert post(client, "/agents/import", card_file(), accept=ACCEPT).get_json()["status"] == "ok"
    assert [c["title"] for c in client.get("/drive").get_json()["cards"]] == ["Hello Card"]


# ── Found by the twelfth review ──

def test_an_edited_card_agent_leaves_the_drive_on_eject_and_is_yours(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    post(client, "/agents/import", card_file())
    (drive / NAME).write_bytes(AGENT.replace(b"hello from a card", b"edited"))
    r = client.post("/drive/eject", json={"filename": NAME}).get_json()
    assert r["stayed"] == [NAME] and (drive / NAME).exists()
    assert client.get("/drive").get_json()["cards"] == []
    assert client.post("/drive/eject", json={"filename": NAME}).status_code == 404
    assert client.delete(f"/agents/{NAME}").get_json()["status"] == "ok"           # an ordinary agent now


def test_ejecting_a_card_never_takes_an_agent_another_card_put_in(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    alpha = AGENT.replace(b"HelloCard", b"Alpha")
    beta = AGENT.replace(b"HelloCard", b"Beta")
    gamma = AGENT.replace(b"HelloCard", b"Gamma")
    post(client, "/agents/import", _two_agent_card(alpha, beta, title="X"))
    y = _two_agent_card(alpha, gamma, title="Y").replace(b"beta_agent.py", b"gamma_agent.py")
    assert "Already here" in post(client, "/agents/import", y).get_json()["message"]
    r = client.post("/drive/eject", json={"filename": "beta_agent.py".replace("beta", "gamma")}).get_json()
    assert r["removed"] == ["gamma_agent.py"]
    assert {"Alpha", "Beta"} <= set(bs.load_agents()) and "Gamma" not in bs.load_agents()
    cards = client.get("/drive").get_json()["cards"]
    assert sorted(c["filename"] for c in cards) == ["alpha_agent.py", "beta_agent.py"]
    assert client.post("/drive/eject", json={"filename": "alpha_agent.py"}).get_json()["removed"] == ["alpha_agent.py", "beta_agent.py"]


# ── A card that went in over two insertions: each eject takes exactly what its insertion put in ──

def test_a_card_reinserted_after_an_edit_ejects_what_each_insertion_put_in(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    alpha = AGENT.replace(b"HelloCard", b"Alpha")
    beta = AGENT.replace(b"HelloCard", b"Beta")
    card = _two_agent_card(alpha, beta)
    post(client, "/agents/import", card, accept=yes(card))
    (drive / "alpha_agent.py").write_bytes(alpha.replace(b"hello from a card", b"edited"))
    post(client, "/agents/import", card, accept=yes(card))              # repair: alpha back, beta already here
    r = client.post("/drive/eject", json={"filename": "alpha_agent.py"}).get_json()
    assert r["removed"] == ["alpha_agent.py"] and r["still_in"] == ["beta_agent.py"]
    assert "Also in from another insertion of Two: beta_agent.py" in r["message"]
    assert [c["filename"] for c in client.get("/drive").get_json()["cards"]] == ["beta_agent.py"]
    assert client.post("/drive/eject", json={"filename": "beta_agent.py"}).get_json()["removed"] == ["beta_agent.py"]
    assert client.get("/drive").get_json()["cards"] == []


def test_an_update_card_that_changes_one_agent_ejects_what_it_put_in(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    alpha = AGENT.replace(b"HelloCard", b"Alpha")
    beta = AGENT.replace(b"HelloCard", b"Beta")
    post(client, "/agents/import", _two_agent_card(alpha, beta), accept=yes(_two_agent_card(alpha, beta)))
    v2 = _two_agent_card(alpha.replace(b"hello from a card", b"v2"), beta)
    assert post(client, "/agents/import", v2, accept=yes(v2)).get_json()["status"] == "ok"
    r = client.post("/drive/eject", json={"filename": "alpha_agent.py"}).get_json()
    assert r["removed"] == ["alpha_agent.py"] and "agents/.past/" in r["message"]     # v1's alpha is named
    assert "Beta" in bs.load_agents()                                                 # v1's insertion put beta in
    assert client.post("/drive/eject", json={"filename": "beta_agent.py"}).get_json()["removed"] == ["beta_agent.py"]
    assert not {"Alpha", "Beta"} & set(bs.load_agents())


# ── Found by the fourteenth review: carrying another card's files never makes them yours ──

def _card_of(title, rows):
    card = {"title": title, "seed": "7", "files": {"agents/" + n: hashlib.sha256(b).hexdigest() for n, b in rows}}
    manifest = {"parts": [{"kind": "agent", "files": [{"path": n}]} for n, _ in rows]}
    return ('<section id="rar-card-text">' + "".join(shown("agents/" + n, b, False) for n, b in rows) + "</section>"
            + '<script type="application/json" id="rar-card">' + json.dumps(card) + "</script>"
            '<script type="application/json" id="rapp-html-manifest">' + json.dumps(manifest) + "</script>"
            + "".join(f'<script type="application/octet-stream" id="rapp-html-file-{i}-0">' + base64.b64encode(b).decode()
                      + "</script>" for i, (_, b) in enumerate(rows))).encode()


@pytest.mark.parametrize("first,second", [
    (["alpha"], ["alpha", "beta"]),                    # a one-agent card, then a bundle that also carries it
    (["alpha", "beta"], ["alpha", "beta", "gamma"]),   # a superset card
])
def test_a_card_that_carries_another_cards_agents_never_takes_them(client, drive, monkeypatch, first, second):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    b = {n: AGENT.replace(b"HelloCard", n.capitalize().encode()) for n in ["alpha", "beta", "gamma"]}
    post(client, "/agents/import", _card_of("First", [(n + "_agent.py", b[n]) for n in first]))
    post(client, "/agents/import", _card_of("Second", [(n + "_agent.py", b[n]) for n in second]))
    r = client.post("/drive/eject", json={"filename": second[-1] + "_agent.py"}).get_json()
    assert sorted(r["removed"]) == sorted(n + "_agent.py" for n in second if n not in first)
    assert all((drive / (n + "_agent.py")).exists() for n in first)
    assert {c["title"] for c in client.get("/drive").get_json()["cards"]} == {"First"}


def test_two_cards_with_the_same_title_never_take_each_others_agents(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    b = {n: AGENT.replace(b"HelloCard", n.capitalize().encode()) for n in ["alpha", "beta", "gamma"]}
    post(client, "/agents/import", _card_of("Helper", [("alpha_agent.py", b["alpha"]), ("beta_agent.py", b["beta"])]))
    post(client, "/agents/import", _card_of("Helper", [(n + "_agent.py", b[n]) for n in ["alpha", "beta", "gamma"]]))
    assert client.post("/drive/eject", json={"filename": "gamma_agent.py"}).get_json()["removed"] == ["gamma_agent.py"]
    assert (drive / "alpha_agent.py").exists() and (drive / "beta_agent.py").exists()


# ── Found by the sixteenth review ──

import os


def _locked(monkeypatch, *names):
    real, locked = os.remove, set(names)
    def remove(path, *a, **k):
        if os.path.basename(path) in locked:
            raise PermissionError(1, "Operation not permitted", path)
        return real(path, *a, **k)
    monkeypatch.setattr(bs.os, "remove", remove)
    return locked


def test_a_locked_card_file_stops_eject_cleanly_and_a_retry_finishes(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    post(client, "/agents/import", _two_agent_card(AGENT.replace(b"HelloCard", b"Alpha"), AGENT.replace(b"HelloCard", b"Beta")))
    locked = _locked(monkeypatch, "beta_agent.py")
    r = client.post("/drive/eject", json={"filename": "alpha_agent.py"})
    assert r.status_code == 409 and "beta_agent.py" in r.get_json()["error"] and "already out: alpha_agent.py" in r.get_json()["error"]
    assert [c["filename"] for c in client.get("/drive").get_json()["cards"]] == ["beta_agent.py"]
    locked.clear()                                                     # unlocked
    assert client.post("/drive/eject", json={"filename": "beta_agent.py"}).get_json()["removed"] == ["beta_agent.py"]
    assert client.get("/drive").get_json()["cards"] == []


def test_a_locked_agent_file_is_a_409_on_delete_and_writes_no_history(client, drive, monkeypatch):
    (drive / NAME).write_bytes(AGENT)
    locked = _locked(monkeypatch, NAME)
    for _ in range(2):
        r = client.delete(f"/agents/{NAME}")
        assert r.status_code == 409 and "Nothing was changed" in r.get_json()["error"]
    assert (drive / NAME).exists() and not (drive / ".versions.jsonl").exists()
    locked.clear()
    assert client.delete(f"/agents/{NAME}").get_json()["status"] == "ok"
    assert [(e["event"], e["version"]) for e in history(drive)] == [("kept", 1)]


def test_a_hand_edited_drive_file_is_never_acted_on(client, drive, tmp_path):
    outside = tmp_path / "outside_agent.py"
    outside.write_bytes(AGENT)
    sha = hashlib.sha256(AGENT).hexdigest()
    (drive / "alpha_agent.py").write_bytes(AGENT)
    (drive / ".drive.json").write_text(json.dumps({
        "../" + outside.name: {"sha256": sha, "insertion": "x"},
        "alpha_agent.py": {"sha256": sha, "insertion": "x", "agents": "not a list"},
        "a\u0000_agent.py": {"sha256": sha},
        "beta_agent.py": {},
    }))
    assert client.get("/drive").status_code == 200
    assert [c["filename"] for c in client.get("/drive").get_json()["cards"]] == ["alpha_agent.py"]
    assert client.post("/drive/eject", json={"filename": "alpha_agent.py"}).get_json()["removed"] == ["alpha_agent.py"]
    assert outside.exists()


# ── Found by the seventeenth review ──

def test_a_delete_whose_history_cant_be_written_changes_nothing(client, drive, monkeypatch):
    (drive / NAME).write_bytes(AGENT)
    def no(entry):
        raise PermissionError(1, "Operation not permitted")
    monkeypatch.setattr(bs, "_versions_append", no)
    r = client.delete(f"/agents/{NAME}")
    assert r.status_code == 409 and (drive / NAME).read_bytes() == AGENT


def test_an_eject_whose_history_cant_be_written_puts_the_file_back(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    post(client, "/agents/import", card_file())
    def no(entry):
        raise PermissionError(1, "Operation not permitted")
    monkeypatch.setattr(bs, "_versions_append", no)
    r = client.post("/drive/eject", json={"filename": NAME})
    assert r.status_code == 409 and (drive / NAME).read_bytes() == AGENT
    assert [c["filename"] for c in client.get("/drive").get_json()["cards"]] == [NAME]


def test_an_eject_that_stops_partway_never_500s_even_if_the_drive_cant_be_written(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    post(client, "/agents/import", card_file())
    locked = _locked(monkeypatch, NAME)
    def no(d):
        raise PermissionError(13, "Permission denied")
    monkeypatch.setattr(bs, "_drive_write", no)
    assert client.post("/drive/eject", json={"filename": NAME}).status_code == 409
    assert (drive / NAME).exists()


def test_a_drive_file_that_cant_be_written_never_turns_a_done_delete_or_eject_into_a_500(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    post(client, "/agents/import", card_file())
    real = bs._drive_write
    def no(d):
        raise PermissionError(1, "Operation not permitted")
    monkeypatch.setattr(bs, "_drive_write", no)
    assert client.post("/drive/eject", json={"filename": NAME}).status_code == 200 and not (drive / NAME).exists()
    monkeypatch.setattr(bs, "_drive_write", real)
    assert client.post("/drive/eject", json={"filename": NAME}).status_code == 200      # the stale entry heals
    assert client.get("/drive").get_json()["cards"] == []


# ── Letter case: on a filesystem that ignores it, every record uses the name the file really has ──

def _case_insensitive(path):
    probe = path / "CaseProbe.tmp"
    probe.write_text("x")
    try:
        return (path / "caseprobe.tmp").exists()
    finally:
        probe.unlink()


def test_a_card_updates_an_agent_whose_name_differs_only_in_letter_case(client, drive, monkeypatch):
    if not _case_insensitive(drive):
        pytest.skip("this filesystem tells letter cases apart: they are two different files")
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    (drive / "hello_card_agent.py").write_bytes(AGENT.replace(b"hello from a card", b"mine"))
    bs.load_agents()
    card = card_file().replace(NAME.encode(), b"Hello_Card_agent.py")
    r = post(client, "/agents/import", card, accept=ACCEPT)
    assert r.get_json()["status"] == "ok", r.get_json()
    assert sorted(p.name for p in drive.glob("*_agent.py") if p.name != "basic_agent.py") == ["hello_card_agent.py"]
    assert [c["filename"] for c in client.get("/drive").get_json()["cards"]] == ["hello_card_agent.py"]
    assert bs.load_agents()["HelloCard"].perform() == "hello from a card"
    assert client.post("/drive/eject", json={"filename": "hello_card_agent.py"}).get_json()["removed"] == ["hello_card_agent.py"]


def test_an_exact_name_on_disk_is_always_the_file_even_beside_a_case_variant_link(drive):
    (drive / "weather_agent.py").write_bytes(AGENT)
    other = drive / "WEATHER_AGENT.py"
    if other.exists():
        pytest.skip("this filesystem ignores letter case: one name, one file")
    os.link(drive / "weather_agent.py", other)
    assert bs._on_disk_name("weather_agent.py") == "weather_agent.py"


def test_still_in_never_names_a_file_that_is_gone_or_was_changed(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    alpha = AGENT.replace(b"HelloCard", b"Alpha")
    beta = AGENT.replace(b"HelloCard", b"Beta")
    card = _two_agent_card(alpha, beta)
    post(client, "/agents/import", card)
    (drive / "alpha_agent.py").unlink()
    post(client, "/agents/import", card, accept=ACCEPT)                 # alpha back: a second insertion
    (drive / "beta_agent.py").write_bytes(beta.replace(b"hello from a card", b"edited"))
    r = client.post("/drive/eject", json={"filename": "alpha_agent.py"}).get_json()
    assert r["removed"] == ["alpha_agent.py"] and r["still_in"] == []


def test_a_reviewed_card_that_would_replace_a_different_agent_needs_your_yes(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    mine = AGENT.replace(b"hello from a card", b"mine")
    (drive / NAME).write_bytes(mine)
    r = post(client, "/agents/import", card_file())
    assert r.status_code == 400 and r.get_json()["needs_yes"] and "replace your" in r.get_json()["error"]
    assert (drive / NAME).read_bytes() == mine
    assert post(client, "/agents/import", card_file(), accept=ACCEPT).get_json()["status"] == "ok"
    assert (drive / NAME).read_bytes() == AGENT


def test_a_reviewed_card_whose_agents_are_new_or_already_here_needs_no_yes(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    assert post(client, "/agents/import", card_file()).get_json()["status"] == "ok"        # new
    assert post(client, "/agents/import", card_file()).get_json()["status"] == "ok"        # already here, exactly
