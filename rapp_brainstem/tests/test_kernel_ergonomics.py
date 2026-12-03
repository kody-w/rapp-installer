"""
Hermetic regression tests for v0.6.19 kernel ergonomics:
  1. load_agents() (st_mtime_ns, st_size) cache hit, explicit invalidation, edit reload, and delete eviction
  2. POST /chat worker mode + optional model override + backward-compatible call_copilot signature
  3. Stock index.html integrity (dark #0d1117 theme, RAPP Brainstem heading, startTour() onboarding)
"""
import os
import textwrap

import brainstem as bs


_SAMPLE_AGENT = textwrap.dedent("""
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
    (agents_dir / "basic_agent.py").write_text(
        "class BasicAgent:\n"
        "    def __init__(self, name=None, metadata=None):\n"
        "        self.name = name\n"
        "        self.metadata = metadata or {}\n",
        encoding="utf-8",
    )
    sample_path = agents_dir / "sample_agent.py"
    sample_path.write_text(
        _SAMPLE_AGENT.format(cls="SampleAgent", agent_name="SampleTool", tag="v1"),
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

    # Cache hit on unchanged (st_mtime_ns, st_size)
    second = bs.load_agents()
    assert list(second.keys()) == ["SampleTool"]
    assert calls["count"] == 1

    # Explicit invalidation forces reload even if stat is identical
    bs._invalidate_agent_cache(str(sample_path))
    third = bs.load_agents()
    assert list(third.keys()) == ["SampleTool"]
    assert calls["count"] == 2

    # Content update with new size reloads updated agent
    sample_path.write_text(
        _SAMPLE_AGENT.format(cls="SampleAgent", agent_name="SampleTool", tag="v2_updated"),
        encoding="utf-8",
    )
    fourth = bs.load_agents()
    assert fourth["SampleTool"].perform() == "ok:v2_updated"
    assert calls["count"] == 3

    # File removal evicts entry from cache and returned agent map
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

    # Without model in payload, call_copilot is invoked without model_override kwarg
    r1 = c.post("/chat", json={"user_input": "hello", "worker": True})
    assert r1.status_code == 200
    assert r1.get_json()["response"] == "plain reply"
    assert seen[-1]["tools"] is None

    seen.clear()

    def override_stub(messages, tools=None, model_override=None):
        seen.append({"tools": tools, "model_override": model_override})
        return {"choices": [{"message": {"role": "assistant", "content": "model reply"}}]}, model_override or "gpt-4o"

    monkeypatch.setattr(bs, "call_copilot", override_stub)
    r2 = c.post("/chat", json={"user_input": "hello", "model": "claude-sonnet-4.5"})
    assert r2.status_code == 200
    assert r2.get_json()["requested_model"] == "claude-sonnet-4.5"
    assert seen[-1]["model_override"] == "claude-sonnet-4.5"
    assert isinstance(seen[-1]["tools"], list) and len(seen[-1]["tools"]) == 1


def test_stock_index_html_preserved():
    index = open(os.path.join(bs._BASE_DIR, "index.html"), encoding="utf-8").read()
    assert "RAPP Brainstem" in index
    assert "#0d1117" in index
    assert "startTour()" in index
    assert '<body class="light-mode">' not in index
