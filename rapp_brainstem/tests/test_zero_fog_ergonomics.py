"""
Hermetic regression tests for Zero-Fog Front Door & ergonomic kernel improvements:
  1. mtime_ns + size cache & invalidation in load_agents()
  2. /chat worker mode, model override forwarding, and call_copilot signature compatibility
  3. Loopback-only /outputs/<relpath> serving (allowlist, traversal, non-loopback)
  4. index.html zero-fog UI invariants & missing /outputs/ empty-state fallback
"""
import os
import textwrap

import brainstem as bs


_SIMPLE_AGENT = textwrap.dedent("""
    from agents.basic_agent import BasicAgent

    class {cls}(BasicAgent):
        def __init__(self):
            self.name = "{agent_name}"
            self.metadata = {{
                "name": self.name,
                "description": "Test agent {tag}",
                "parameters": {{"type": "object", "properties": {{}}, "required": []}},
            }}
            super().__init__(name=self.name, metadata=self.metadata)

        def perform(self, **kwargs):
            return "ok:{tag}"
""").lstrip()


def test_load_agents_caches_and_invalidates_on_change_and_delete(tmp_path, monkeypatch):
    agents_dir = tmp_path / "agents"
    agents_dir.mkdir()
    # Provide shared BasicAgent base class matching bundled layout
    (agents_dir / "basic_agent.py").write_text(
        "class BasicAgent:\n"
        "    def __init__(self, name=None, metadata=None):\n"
        "        self.name = name\n"
        "        self.metadata = metadata or {}\n",
        encoding="utf-8",
    )
    sample_path = agents_dir / "sample_agent.py"
    sample_path.write_text(
        _SIMPLE_AGENT.format(cls="SampleAgent", agent_name="SampleTool", tag="v1"),
        encoding="utf-8",
    )

    monkeypatch.setattr(bs, "AGENTS_PATH", str(agents_dir))
    bs._invalidate_agent_cache()

    calls = {"count": 0}
    real_loader = bs._load_agent_from_file

    def tracked_loader(path):
        if os.path.basename(path) == "sample_agent.py":
            calls["count"] += 1
        return real_loader(path)

    monkeypatch.setattr(bs, "_load_agent_from_file", tracked_loader)

    first = bs.load_agents()
    assert list(first.keys()) == ["SampleTool"]
    assert calls["count"] == 1

    # Second call with unchanged mtime_ns + size hits cache
    second = bs.load_agents()
    assert list(second.keys()) == ["SampleTool"]
    assert calls["count"] == 1

    # Explicit invalidation forces reload even if stat signature is unchanged
    bs._invalidate_agent_cache(str(sample_path))
    third = bs.load_agents()
    assert list(third.keys()) == ["SampleTool"]
    assert calls["count"] == 2

    # Updating file content with a distinct size reloads the new implementation
    sample_path.write_text(
        _SIMPLE_AGENT.format(cls="SampleAgent", agent_name="SampleTool", tag="v2_updated"),
        encoding="utf-8",
    )
    fourth = bs.load_agents()
    assert fourth["SampleTool"].perform() == "ok:v2_updated"
    assert calls["count"] == 3

    # Removing the file evicts it from the cache and loaded map
    sample_path.unlink()
    fifth = bs.load_agents()
    assert fifth == {}


def test_chat_worker_mode_model_override_and_compat(tmp_path, monkeypatch):
    soul_path = tmp_path / "soul.md"
    soul_path.write_text("You are concise.", encoding="utf-8")
    monkeypatch.setattr(bs, "SOUL_PATH", str(soul_path))
    monkeypatch.setattr(bs, "load_agents", lambda: {
        "Helper": type("A", (), {
            "name": "Helper",
            "metadata": {"name": "Helper", "description": "help", "parameters": {"type": "object", "properties": {}}},
            "to_tool": lambda self: {
                "type": "function",
                "function": {"name": self.name, "description": "help", "parameters": {"type": "object", "properties": {}}},
            },
            "system_context": lambda self: None,
        })()
    })

    seen = []

    def legacy_stub(messages, tools=None):
        seen.append({"tools": tools})
        return {"choices": [{"message": {"role": "assistant", "content": "plain reply"}}]}, "gpt-4o"

    monkeypatch.setattr(bs, "call_copilot", legacy_stub)
    c = bs.app.test_client()

    # Without model in payload, call_copilot is called without model_override kwarg (legacy test compat)
    r1 = c.post("/chat", json={"user_input": "hello", "worker": True})
    assert r1.status_code == 200
    assert r1.get_json()["response"] == "plain reply"
    assert seen[-1]["tools"] is None  # worker=True hides tool declarations

    seen.clear()

    def override_stub(messages, tools=None, model_override=None):
        seen.append({"tools": tools, "model_override": model_override})
        return {"choices": [{"message": {"role": "assistant", "content": "model reply"}}]}, model_override or "gpt-4o"

    monkeypatch.setattr(bs, "call_copilot", override_stub)
    r2 = c.post("/chat", json={"user_input": "hello", "model": "claude-sonnet-4.5"})
    assert r2.status_code == 200
    assert seen[-1]["model_override"] == "claude-sonnet-4.5"
    assert isinstance(seen[-1]["tools"], list) and len(seen[-1]["tools"]) == 1


def test_outputs_route_security_and_serving(tmp_path, monkeypatch):
    outputs_dir = tmp_path / "outputs"
    outputs_dir.mkdir()
    nested = outputs_dir / "notes"
    nested.mkdir()
    (outputs_dir / "keeper_home.html").write_text("<h1>My World</h1>", encoding="utf-8")
    (nested / "brief.md").write_text("# Brief", encoding="utf-8")
    (outputs_dir / "secret.py").write_text("TOKEN = 'nope'", encoding="utf-8")
    (outputs_dir / ".env").write_text("GITHUB_TOKEN=nope", encoding="utf-8")
    (tmp_path / "outside.html").write_text("<h1>Escape</h1>", encoding="utf-8")

    monkeypatch.setenv("LENS_FANOUT_OUTPUT_DIR", str(outputs_dir))
    c = bs.app.test_client()

    r_ok = c.get("/outputs/keeper_home.html")
    assert r_ok.status_code == 200 and b"My World" in r_ok.data

    r_nested = c.get("/outputs/notes/brief.md")
    assert r_nested.status_code == 200 and b"# Brief" in r_nested.data

    assert c.get("/outputs/secret.py").status_code == 403
    assert c.get("/outputs/.env").status_code == 403
    assert c.get("/outputs/../outside.html").status_code == 403
    assert c.get("/outputs/missing.html").status_code == 404

    r_remote = c.get("/outputs/keeper_home.html", environ_base={"REMOTE_ADDR": "10.0.0.5"})
    assert r_remote.status_code == 403


def test_index_html_zero_fog_invariants():
    index = open(os.path.join(bs._BASE_DIR, "index.html"), encoding="utf-8").read()
    assert "RAPP Brainstem" in index
    assert 'id="space-drawer"' in index
    assert 'id="hood-panel"' in index
    assert 'id="attachment-bar"' in index
    assert "evt.type === 'status'" in index
    assert "srcdoc" in index and "openSpaceDrawer" in index
