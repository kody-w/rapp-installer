"""Stress for the card drive and agent versions: random sequences checked against rules that must always
hold, mutated card files, concurrent requests, and a real RAR card file (so a change in RAR's card format
fails here, not on people's machines)."""
import hashlib
import random
import threading
from io import BytesIO
from pathlib import Path

import pytest

import brainstem as bs
from test_card_drive import AGENT, NAME, card_file, esc, post, drive, client  # noqa: F401

REAL = Path(__file__).parent / "fixtures" / "rar_real.card.html"


def variant(i):
    return AGENT.replace(b"hello from a card", f"hello {i}".encode())


def accept_for(*agents):
    return hashlib.sha256("\n".join(sorted(hashlib.sha256(a).hexdigest() for a in agents)).encode()).hexdigest()


def kept_anywhere(drive, octets):
    places = list(drive.glob("*_agent.py")) + list((drive / ".past").glob("*.py"))
    return any(p.read_bytes() == octets for p in places)


def check_rules(drive):
    agents = bs.load_agents()
    assert not bs._quarantine_snapshot(), bs._quarantine_snapshot()           # nothing clashes or is quarantined
    pasts = [n for n in agents if n.startswith("HelloCard_v")]
    assert len(pasts) <= 1, pasts                                            # one past version answers, at most
    assert not pasts or (drive / NAME).exists()                              # and only beside its agent file
    assert sorted(p.name for p in drive.glob("*_agent.py")) in (["basic_agent.py"], ["basic_agent.py", NAME])
    kept = [e["version"] for e in bs._versions_log() if e["event"] == "kept" and e["agent"] == NAME]
    assert kept == list(range(1, len(kept) + 1))                             # numbers in order, never reused


@pytest.mark.parametrize("seed", range(6))
def test_random_sequences_never_lose_a_version_and_never_clash(client, drive, monkeypatch, seed):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    monkeypatch.setattr(bs, "_auto_install", lambda p: False)
    rnd = random.Random(seed)
    for step in range(120):
        op = rnd.choice(["drop", "drop", "card", "card", "eject", "delete", "broken"])
        before = (drive / NAME).read_bytes() if (drive / NAME).exists() else None
        if op == "drop":
            new = variant(rnd.randrange(8))
            r = client.post("/agents/import", data={"file": (BytesIO(new), NAME)}, content_type="multipart/form-data")
        elif op == "broken":
            new = b"broken " + str(rnd.random()).encode()
            r = client.post("/agents/import", data={"file": (BytesIO(new), NAME)}, content_type="multipart/form-data")
        elif op == "card":
            new = variant(rnd.randrange(8))
            r = post(client, "/agents/import", card_file(new), accept=accept_for(new))
        elif op == "eject":
            r = client.post("/drive/eject", json={"filename": NAME})
        else:
            r = client.delete(f"/agents/{NAME}")
        assert r.status_code < 500, (seed, step, op, r.get_data()[:200])
        if before is not None and op in ("drop", "card", "broken"):
            assert kept_anywhere(drive, before), (seed, step, op)                # replacing never loses the old bytes
        check_rules(drive)


def test_a_mutated_card_is_either_refused_or_shows_exactly_the_code_it_installs():
    rnd = random.Random(1)
    base = card_file()
    pieces = [b"<!--", b"-->", b"<template>", b"</section>", b'<section id="rar-card-text">', b"</pre>", b"&lt;", b"<",
              b'"', b"\n", b"AAAA", b"<pre>"]
    accepted = 0
    for _ in range(1500):
        data = bytearray(base)
        for _ in range(rnd.randint(1, 3)):
            at = rnd.randrange(len(data))
            kind = rnd.random()
            if kind < 0.4:
                data[at] = rnd.randrange(256)
            elif kind < 0.7:
                del data[at:at + rnd.randint(1, 40)]
            else:
                data[at:at] = rnd.choice(pieces)
        try:
            got = bs.read_card_file(bytes(data))
        except ValueError:
            continue
        accepted += 1
        text = bytes(data).decode("utf-8")
        section = text[text.index('<section id="rar-card-text"'):]
        section = section[:section.index("</section>")]
        for a in got["agents"]:
            assert esc(a["agent"].decode()) in section                         # what installs is what it shows
            assert a["sha256"] == hashlib.sha256(a["agent"]).hexdigest()
    assert accepted > 0                                                        # some mutations are harmless


def test_concurrent_drops_inserts_and_ejects_stay_consistent(drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    errors = []

    def worker(n):
        c = bs.app.test_client()
        rnd = random.Random(n)
        try:
            for i in range(12):
                op = rnd.choice(["own", "card", "eject"])
                if op == "own":
                    own = AGENT.replace(b"HelloCard", f"Own{n}".encode()).replace(b"hello from a card", f"{i}".encode())
                    r = c.post("/agents/import", data={"file": (BytesIO(own), f"own{n}_agent.py")},
                               content_type="multipart/form-data")
                elif op == "card":
                    new = variant(rnd.randrange(4))
                    r = post(c, "/agents/import", card_file(new), accept=accept_for(new))
                else:
                    r = c.post("/drive/eject", json={"filename": NAME})
                if r.status_code >= 500:
                    errors.append((n, i, op, r.get_data()[:200]))
        except Exception as e:                                                # noqa: BLE001
            errors.append((n, repr(e)))

    threads = [threading.Thread(target=worker, args=(n,)) for n in range(6)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    assert not errors, errors
    agents = bs.load_agents()
    assert not bs._quarantine_snapshot()
    assert all(f"Own{n}" in agents for n in range(6) if (drive / f"own{n}_agent.py").exists())
    assert len([n for n in agents if n.startswith("HelloCard_v")]) <= 1
    kept = [e["version"] for e in bs._versions_log() if e["event"] == "kept" and e["agent"] == NAME]
    assert kept == list(range(1, len(kept) + 1))


def test_a_real_rar_card_file_reads_and_inserts(client, drive, monkeypatch):
    monkeypatch.setattr(bs, "card_reviewed", lambda sha: True)
    data = REAL.read_bytes()
    got = bs.read_card_file(data)
    assert len(got["agents"]) == 1 and got["agents"][0]["filename"].endswith("_agent.py")
    r = post(client, "/agents/import", data)
    assert r.get_json()["status"] == "ok", r.get_json()
    assert (drive / got["agents"][0]["filename"]).read_bytes() == got["agents"][0]["agent"]
