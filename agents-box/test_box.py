"""Consumer-facing guards for the Agents Box backend (box.py) and its window rules."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve().parent


def load_box():
    spec = importlib.util.spec_from_file_location("box", HERE / "box.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


box = load_box()


class BoxCacheStaleness(unittest.TestCase):
    """A box cache that can't be refreshed for BOX_STALE_SECONDS stops counting in the pill."""

    SESSION = {"name": "live", "created": "2026-11-23T07:00:00Z", "agent": "codex",
               "agent_state": "waiting", "exited": False}
    REG = {"box": "agents-us", "session": "live", "chat": "chat-a",
           "session_created": "2026-11-23T07:00:00Z", "created_at": 1}

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.cache = self.root / ".box-sessions.json"
        self.ran = []
        for item in (patch.object(box, "BOX_CACHE", self.cache),
                     patch.object(box, "REQUEST_DEADLINE", time.monotonic() + 30),
                     patch.object(box, "box_registrations", return_value={"live": self.REG})):
            item.start()
            self.addCleanup(item.stop)

    def cached(self, age):
        self.cache.write_text(json.dumps({"at": time.time() - age, "sessions": [self.SESSION]}))

    def listing(self, refresh="fail", left=30):
        """list_sessions with a fake `agents-box`: refresh is ok, fail, raise or missing."""
        def run(command, **options):
            self.ran.append(command)
            if refresh == "raise":
                raise subprocess.TimeoutExpired("agents-box", 8)
            if refresh == "ok":
                return SimpleNamespace(returncode=0, stdout=json.dumps([{**self.SESSION, "agent_state": "running"}]))
            return SimpleNamespace(returncode=255, stdout="")
        tool = None if refresh == "missing" else "/fake/agents-box"
        with patch.object(box.shutil, "which", side_effect=lambda name: tool if name == "agents-box" else None), \
             patch.object(box.subprocess, "run", side_effect=run), \
             patch.object(box, "REQUEST_DEADLINE", time.monotonic() + left):
            return box.list_sessions()

    def test_a_fresh_cache_maps_states_without_asking_the_box(self):
        self.cached(5)
        result = self.listing()
        self.assertEqual([s["status"] for s in result["sessions"]], ["blocked"])
        self.assertEqual((result["box_available"], result["box_stale"]), (True, False))
        self.assertEqual(self.ran, [])

    def test_an_old_cache_the_refresh_cannot_renew_keeps_rows_without_state(self):
        for refresh, left in (("fail", 30), ("raise", 30), ("missing", 30), ("fail", 5)):  # 5 s: not attempted.
            self.cached(200)
            self.ran.clear()
            result = self.listing(refresh, left)
            rows = result["sessions"]
            self.assertEqual([s["session"] for s in rows], ["live"], (refresh, left))
            self.assertEqual([s["status"] for s in rows], [None], (refresh, left))
            self.assertEqual((result["box_available"], result["box_stale"]), (False, True), (refresh, left))
        self.assertEqual(json.loads(self.cache.read_text())["sessions"], [self.SESSION])  # Cache left as it was.

    def test_a_cache_younger_than_the_limit_keeps_serving_its_states_when_refresh_fails(self):
        self.cached(box.BOX_STALE_SECONDS - 30)
        result = self.listing("fail")
        self.assertEqual(len(self.ran), 1)  # It did try.
        self.assertEqual([s["status"] for s in result["sessions"]], ["blocked"])
        self.assertEqual((result["box_available"], result["box_stale"]), (True, False))

    def test_no_cache_and_a_failing_box_lists_nothing_and_is_not_stale(self):
        result = self.listing("fail")
        self.assertEqual(result["sessions"], [])
        self.assertEqual((result["box_available"], result["box_stale"]), (False, False))

    def test_a_successful_refresh_of_an_old_cache_is_fresh_and_keeps_the_file_format(self):
        self.cached(500)
        result = self.listing("ok")
        self.assertEqual([s["status"] for s in result["sessions"]], ["working"])
        self.assertEqual((result["box_available"], result["box_stale"]), (True, False))
        saved = json.loads(self.cache.read_text())
        self.assertEqual(sorted(saved), ["at", "sessions"])
        self.assertLess(time.time() - saved["at"], 5)

    def test_a_slow_failed_refresh_ages_the_cache_by_the_time_it_took(self):
        self.cached(115)
        now = time.time()
        with patch.object(box.shutil, "which", return_value="/fake/agents-box"), \
             patch.object(box.subprocess, "run", side_effect=subprocess.TimeoutExpired("agents-box", 8)), \
             patch.object(box.time, "time", side_effect=[now, now + 10]):
            sessions, stale = box.box_state()
        self.assertEqual(sessions, [self.SESSION])
        self.assertTrue(stale)  # 125 s old by the time it gave up.
        self.cached(115)
        with patch.object(box.shutil, "which", return_value="/fake/agents-box"), \
             patch.object(box.subprocess, "run", side_effect=subprocess.TimeoutExpired("agents-box", 8)):
            self.assertFalse(box.box_state(now=time.time())[1])  # An explicit `now` is honored.

    def test_a_slow_good_answer_is_stamped_when_it_arrived(self):
        now = time.time()
        answer = SimpleNamespace(returncode=0, stdout=json.dumps([self.SESSION]))
        with patch.object(box.shutil, "which", return_value="/fake/agents-box"), \
             patch.object(box.subprocess, "run", return_value=answer), \
             patch.object(box.time, "time", side_effect=[now, now + 7]):
            box.box_state()
        self.assertEqual(json.loads(self.cache.read_text())["at"], now + 7)
        with patch.object(box.shutil, "which", return_value="/fake/agents-box"), \
             patch.object(box.subprocess, "run", return_value=answer):
            box.box_state(now=now + 100)  # An explicit `now` is stamped as given.
        self.assertEqual(json.loads(self.cache.read_text())["at"], now + 100)

    def test_a_good_answer_that_could_not_be_saved_is_still_fresh(self):
        self.cached(500)
        self.cache.with_suffix(".tmp").mkdir()  # The cache can't be written.
        result = self.listing("ok")
        self.assertEqual([s["status"] for s in result["sessions"]], ["working"])
        self.assertEqual((result["box_available"], result["box_stale"]), (True, False))

    def test_the_limits_are_the_decided_ones(self):
        self.assertEqual((box.BOX_CACHE_SECONDS, box.BOX_STALE_SECONDS), (20, 120))


class BoxSessions(unittest.TestCase):
    """Box sessions show under the chat that registered them, and only while live."""

    def reg(self, session, chat, created="2026-11-23T07:00:00Z", at=1):
        return {"box": "agents-us", "session": session, "chat": chat, "session_created": created, "created_at": at}

    def test_rows_follow_registration_liveness_and_reuse(self):
        sessions = [
            {"name": "live", "created": "2026-11-23T07:00:00Z", "agent": "codex", "agent_state": "waiting",
             "exited": False, "state_since": "2026-11-23T02:50:12.555188969-05:00"},
            {"name": "gone", "created": "2026-11-23T07:00:00Z", "exited": True},
            {"name": "reused", "created": "2026-11-24T00:00:00Z", "exited": False},
            {"name": "unregistered", "created": "2026-11-23T07:00:00Z", "exited": False},
        ]
        regs = {"live": self.reg("live", "chat-a"), "gone": self.reg("gone", "chat-a"),
                "reused": self.reg("reused", "chat-a")}
        rows = box.box_workers(sessions, regs)
        self.assertEqual([(r["session"], r["parent"], r["status"]) for r in rows],
                         [("live", "chat-a", "blocked")])
        self.assertEqual(rows[0]["at"], 1795420212)
        self.assertEqual(rows[0]["title"], "live (box)")

    def test_newest_registration_names_the_chat(self):
        with tempfile.TemporaryDirectory() as root:
            Path(root, "a.json").write_text(json.dumps(self.reg("s", "old-chat", at=1)))
            Path(root, "b.json").write_text(json.dumps(self.reg("s", "new-chat", at=2)))
            self.assertEqual(box.box_registrations(root)["s"]["chat"], "new-chat")

    def test_registrations_of_another_box_are_ignored(self):
        with tempfile.TemporaryDirectory() as root:
            Path(root, "a.json").write_text(json.dumps({**self.reg("s", "chat-a"), "box": "other-box"}))
            self.assertEqual(box.box_registrations(root), {})

    def test_agent_labels_come_from_the_plugins_own_map(self):
        rows = box.box_workers(
            [{"name": n, "created": "c", "agent": a, "exited": False} for n, a in
             (("a", "claude"), ("b", "codex"), ("c", "pi"), ("d", "opencode"), ("e", "omp"), ("f", "grok"))],
            {n: self.reg(n, "chat", created="c") for n in "abcdef"})
        self.assertEqual([r["agent_label"] for r in rows],
                         ["Claude Code", "Codex", "Pi", "OpenCode", "OMP CLI", "grok"])
        source = (HERE / "box.py").read_text(encoding="utf-8")
        # Never reads the other plugin's catalog or state (the `herdr` CLI itself is fine).
        for other in ("herdr-workers", "agents.json", "worker.json"):
            self.assertNotIn(other, source.lower())


class OpenSession(unittest.TestCase):
    """The Box tab: `berth attach` over SSH, only for the chat's own sessions."""

    def setUp(self):
        regs = {"mine": {"box": "agents-us", "session": "mine", "chat": "chat-a", "created_at": 1},
                "theirs": {"box": "agents-us", "session": "theirs", "chat": "chat-b", "created_at": 1}}
        # No Herdr installed here: the Box tab of the panel is the fallback.
        for item in (patch.object(box, "box_registrations", return_value=regs),
                     patch.object(box.shutil, "which", side_effect=lambda n: "/usr/bin/ssh" if n == "ssh" else None)):
            item.start()
            self.addCleanup(item.stop)

    def test_own_session_opens_berth_attach_over_ssh(self):
        result = box.open_session({"session": "mine"}, "chat-a")
        viewer = result["viewer"]
        self.assertEqual((viewer["chat"], viewer["session"], viewer["kind"]), ("chat-a", "mine", "box"))
        self.assertEqual(viewer["command"], "ssh -t agents-us-agent '$HOME/.local/bin/berth attach agents-us/mine'")

    def test_another_chats_session_is_refused(self):
        with self.assertRaises(PermissionError):
            box.open_session({"session": "theirs"}, "chat-a")

    def test_unknown_or_malformed_session_is_refused(self):
        for name in ("missing", "../x", "a b", ""):
            with self.assertRaises(ValueError, msg=name):
                box.open_session({"session": name}, "chat-a")

    def test_dispatch_needs_a_parent_to_open_and_answers_errors_as_json(self):
        with self.assertRaises(PermissionError):
            box.dispatch({"operation": "open_session", "args": {"session": "mine"}, "parent": None})
        with self.assertRaises(ValueError):
            box.dispatch({"operation": "stop_session", "args": {}, "parent": "chat-a"})


class FakeHerdr:
    """Herdr's CLI as subprocess.run sees it: a snapshot plus every call made."""

    def __init__(self, workspaces=(), tabs=(), fail=()):
        self.workspaces = [dict(w) for w in workspaces]
        self.tabs = [dict(t) for t in tabs]
        self.fail = set(fail)
        self.calls = []
        self.n = 0

    def __call__(self, argv, **kwargs):
        assert argv[0] == "herdr", argv
        args = argv[1:]
        self.calls.append(args)
        verb = " ".join(args[:2])
        if verb in self.fail:
            return subprocess.CompletedProcess(argv, 1, "", "rejected")
        out = ""
        if verb == "status server":
            out = "status: running\n"
        elif verb == "api snapshot":
            out = json.dumps({"result": {"snapshot": {"workspaces": self.workspaces, "tabs": self.tabs, "panes": []}}})
        elif verb in ("workspace create", "tab create"):
            self.n += 1
            label = args[args.index("--label") + 1]
            ws = args[args.index("--workspace") + 1] if "--workspace" in args else f"w{self.n}"
            if verb == "workspace create":
                self.workspaces.append({"workspace_id": ws, "label": label})
            tab = {"tab_id": f"{ws}:t{self.n}", "workspace_id": ws, "label": label}
            self.tabs.append(tab)
            out = json.dumps({"result": {"workspace": {"workspace_id": ws}, "tab": {"tab_id": tab["tab_id"]},
                                         "root_pane": {"pane_id": f"{tab['tab_id']}:p"}}})
        elif verb == "tab rename":
            next(t for t in self.tabs if t["tab_id"] == args[2])["label"] = args[3]
        return subprocess.CompletedProcess(argv, 0, out, "")

    def verbs(self):
        return [" ".join(a[:2]) for a in self.calls]


class OpenSessionInHerdr(unittest.TestCase):
    """A box session opens as a tab of Herdr, in its own "☁ agents-us" workspace,
    next to the local workers; the panel only brings its Herdr tab forward."""

    WORKSPACE = "☁ agents-us"
    LABEL = "☁ agents-us · mine"
    ATTACH = "exec ssh -t agents-us-agent '$HOME/.local/bin/berth attach agents-us/mine'"

    def setUp(self):
        regs = {"mine": {"box": "agents-us", "session": "mine", "chat": "chat-a", "created_at": 1}}
        tools = {"ssh": "/usr/bin/ssh", "herdr": "/opt/homebrew/bin/herdr"}
        for item in (patch.object(box, "box_registrations", return_value=regs),
                     patch.object(box.shutil, "which", side_effect=tools.get),
                     patch.object(box, "REQUEST_DEADLINE", time.monotonic() + 30),
                     patch.object(box.subprocess, "Popen", side_effect=AssertionError("server already runs"))):
            item.start()
            self.addCleanup(item.stop)

    def open(self, fake):
        with patch.object(box.subprocess, "run", side_effect=fake):
            return box.open_session({"session": "mine"}, "chat-a")

    def test_first_open_creates_the_box_workspace_and_attaches_there(self):
        fake = FakeHerdr(workspaces=[{"workspace_id": "wR", "label": "orchestrator.v5"}])
        viewer = self.open(fake)["viewer"]
        self.assertEqual((viewer["chat"], viewer["session"], viewer["kind"]), ("chat-a", "mine", "herdr"))
        self.assertEqual(viewer["command"], "/opt/homebrew/bin/herdr")
        create = next(a for a in fake.calls if a[:2] == ["workspace", "create"])
        self.assertEqual(create[create.index("--label") + 1], self.WORKSPACE)
        self.assertIn("--no-focus", create)
        tab = fake.tabs[-1]
        self.assertEqual(tab["label"], self.LABEL)
        self.assertIn(["pane", "run", f"{tab['tab_id']}:p", self.ATTACH], fake.calls)
        meta = next(a for a in fake.calls if a[:2] == ["pane", "report-metadata"])
        self.assertIn("agents-box", meta)
        self.assertIn(self.LABEL, meta)
        self.assertEqual(fake.calls[-1], ["tab", "focus", tab["tab_id"]])

    def test_an_existing_box_workspace_gets_a_new_tab(self):
        fake = FakeHerdr(workspaces=[{"workspace_id": "wB", "label": self.WORKSPACE}])
        self.open(fake)
        create = next(a for a in fake.calls if a[:2] == ["tab", "create"])
        self.assertEqual(create[create.index("--workspace") + 1], "wB")
        self.assertEqual(create[create.index("--label") + 1], self.LABEL)
        self.assertNotIn("workspace create", fake.verbs())

    def test_the_session_tab_already_open_is_only_focused(self):
        fake = FakeHerdr(workspaces=[{"workspace_id": "wB", "label": self.WORKSPACE}],
                         tabs=[{"tab_id": "wB:t9", "workspace_id": "wB", "label": self.LABEL}])
        viewer = self.open(fake)["viewer"]
        self.assertEqual(viewer["kind"], "herdr")
        for verb in ("tab create", "workspace create", "pane run"):
            self.assertNotIn(verb, fake.verbs())
        self.assertEqual(fake.calls[-1], ["tab", "focus", "wB:t9"])

    def test_a_herdr_failure_falls_back_to_the_box_tab(self):
        fake = FakeHerdr(fail={"workspace create"})
        viewer = self.open(fake)["viewer"]
        self.assertEqual(viewer["kind"], "box")
        self.assertEqual(viewer["command"], "ssh -t agents-us-agent '$HOME/.local/bin/berth attach agents-us/mine'")
        self.assertTrue(viewer.get("herdr_error"))

    def test_never_closes_tabs_nor_panes(self):
        source = (HERE / "box.py").read_text(encoding="utf-8")
        for verb in ('"close"', "tab close", "pane close", "workspace close"):
            self.assertNotIn(verb, source)


class StateLocation(unittest.TestCase):
    def test_cache_lives_under_xdg_state_home_agents_box(self):
        with tempfile.TemporaryDirectory() as state, patch.dict(os.environ, {"XDG_STATE_HOME": state}):
            fresh = load_box()
        self.assertEqual(fresh.BOX_CACHE, Path(state) / "agents-box" / ".box-sessions.json")
        self.assertEqual(fresh.BOX_REGISTRATIONS, Path(state) / "box-notify" / "registrations")


class NeverStopsSessions(unittest.TestCase):
    def test_backend_only_reads_and_attaches(self):
        source = (HERE / "box.py").read_text(encoding="utf-8")
        for verb in ("session stop", "session kill", "\"stop\"", "\"kill\"", "\"rm\"", "unlink("):
            self.assertNotIn(verb, source)


class StaleSessionList(unittest.TestCase):
    """init.luau can't run here; its source is checked for the stale rules (no Luau harness)."""

    def source(self):
        return (HERE / "init.luau").read_text(encoding="utf-8")

    def function(self, text, opening):
        start = text.index(opening)
        return text[start:text.index("\nend", start)]

    def test_three_consecutive_failures_mark_the_list_stale_and_a_success_clears_it(self):
        text = self.source()
        self.assertRegex(text, r"local FAILURES_TO_STALE = 3\b")
        self.assertRegex(text, r"local EVERY_MS = 5000\b")
        self.assertIn('ui.state("agents_box.stale", false)', text)
        refresh = self.function(text, "local function refresh()")
        success, failure = refresh.split("end, function(err: any)")
        self.assertIn("failures = 0", success)
        self.assertIn("stale:set(false)", success)
        self.assertIn("failures += 1", failure)
        self.assertRegex(failure, r"failures >= FAILURES_TO_STALE")
        self.assertIn("stale:set(true)", failure)

    def test_stale_counts_no_pill_and_marks_no_state_but_rows_stay(self):
        text = self.source()
        running = self.function(text, "local running = ui.computed")
        self.assertIn("stale:get()", running)
        self.assertLess(running.index("stale:get()"), running.index("for _, s in sessions:get()"))
        lanes = self.function(text, "local lanes = ui.computed")
        self.assertIn("local unknown = stale:get()", lanes)
        self.assertRegex(lanes, r"status = if unknown then nil else STATES\[s\.status\]")
        self.assertIn("table.insert(out, {", lanes)

    def test_pill_is_native_and_list_is_its_own(self):
        text = self.source()
        self.assertIn('require("@ds/session_row")', text)
        self.assertIn("SessionRow.subagents(", text)
        self.assertIn('id = "agents-box-lanes"', text)
        self.assertIn('at = "#panel-home-lanes"', text)
        self.assertIn('at = "#sidebar >> .session-title"', text)
        self.assertNotIn("herdr-workers", text)

    def test_deep_link_without_native_panel_session(self):
        text = self.source()
        self.assertIn('at = "#panel-home-open"', text)
        self.assertIn('zeron.context("route")', text)
        self.assertIn('if row.chat == chat and not unknown then', text)
        self.assertIn('chat=l.chat,ref=l.id', text)

    def test_rows_draw_their_second_line(self):
        # ds/panel_home draws a lane's `detail` only in a non-compact view; without
        # `view` it is compact and the `<agent> · <location>` line never shows.
        text = self.source()
        self.assertRegex(text, r"view = function\(\)[^\n]*compact = false")
        self.assertIn("detail = `{s.agent_label} · {s.name}`", text)


class BoxTabByHerdr(unittest.TestCase):
    """Zeron applies one replacement of the panel's tab module: Herdr Workers owns it
    and opens the Box tab this plugin asks for; Agents Box extends only the chat composer and transcript."""

    def test_only_composer_and_transcript_extended_never_panel_state(self):
        manifest = json.loads((HERE / "zeron-plugin.json").read_text(encoding="utf-8"))
        self.assertIn("ui.replace", manifest["permissions"])
        expected = ["@app/screens/chat/" + name for name in ("lanes", "asks", "session", "lane_tab")]
        self.assertEqual(manifest["ui"]["replace"], expected)
        init = (HERE / "init.luau").read_text(encoding="utf-8")
        self.assertEqual(init.count("ui.override {"), len(expected))
        for name in expected:
            self.assertIn(f'module = "{name}"', init)
        self.assertFalse((HERE / "panel_state.luau").exists())
        self.assertNotIn('module = "@app/screens/panel/state"', (HERE / "init.luau").read_text(encoding="utf-8"))

    def test_click_asks_for_the_tab_and_warns_without_a_confirmation(self):
        text = (HERE / "init.luau").read_text(encoding="utf-8")
        self.assertIn('zeron.store("view_request", nil)', text)
        self.assertIn('zeron.store("view_shown", nil)', text)
        self.assertRegex(text, r"ui\.after\(3000,")
        self.assertIn('zeron.toast(zeron.s("box.needs_herdr"))', text)
        # The request says which panel tab to bring: "herdr" (the session's Herdr tab) or "box".
        self.assertIn("kind = viewer.kind", text)
        locale = json.loads((HERE / "locales" / "en.json").read_text(encoding="utf-8"))
        self.assertIn("Herdr Workers", locale["box"]["needs_herdr"])


if __name__ == "__main__":
    unittest.main()

class BackgroundActivity(unittest.TestCase):
    def test_background_preserves_source_and_waiting(self):
        base = dict(BoxCacheStaleness.SESSION,agent_state='finished',background=True,
                    state_since='2026-12-20T04:39:42Z')
        reg = {'live':BoxCacheStaleness.REG}
        def status(stale=False, **kw):
            return box.box_workers([dict(base,**kw)], reg, stale)[0]['status']
        self.assertEqual(status(), 'working')
        self.assertEqual(status(background=False), 'idle')
        self.assertEqual(status(stale=True), None)
        self.assertEqual(status(agent_state='waiting'), 'blocked')
        self.assertEqual(box.box_workers([dict(base,created='later')],reg), [])
        self.assertEqual(box.box_workers([dict(base,exited=True)],reg), [])

class BackgroundRefresh(unittest.TestCase):
    def test_covered_window_keeps_lease_while_work_exists(self):
        src=(HERE/'init.luau').read_text()
        self.assertNotIn('if not zeron.window().shown then',src)
        self.assertIn('ui.every(EVERY_MS, refreshIfNeeded)',src)
        self.assertIn('if zeron.window(true).shown or following then',src)
        self.assertIn('following = next(grouped) ~= nil',src)
