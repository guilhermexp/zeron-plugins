"""Tests for projects.py. Fakes for Zeron's MCP and git, temp dirs only: nothing
here calls the real Zeron or touches a real state directory."""
import calendar
import importlib.util
import json
import unittest.mock
import os
import shutil
import stat
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("projects", HERE / "projects.py")
P = importlib.util.module_from_spec(spec)
spec.loader.exec_module(P)

CHAT = "11111111-2222-3333-4444-555555555555"
LOCAL = "device-local"


class FakeClient:
    """read_chat as Zeron answers it: newest window by default, `offset` newest skipped."""

    def __init__(self, messages=(), cwd=None, projects=(), device=LOCAL, children=(), devices=()):
        self.messages = list(messages)
        self.cwd = cwd
        self.projects = list(projects)
        self.device = device
        self.children = list(children)
        self.devices = list(devices)
        self.reads = []
        self.created = []

    def whoami(self):
        return {"localDeviceId": self.device}

    def list_devices(self):
        return {"devices": self.devices}

    def list_children(self, chat):
        return {"chats": [c for c in self.children if c.get("parentChatId") == chat]}

    def create_chat(self, arguments):
        self.created.append(arguments)
        return {"chat": {"id": "99999999-8888-7777-6666-555555555555"}, "status": "started"}

    def get_chat(self, chat):
        return {"id": chat, "cwd": self.cwd}

    def list_projects(self):
        return {"projects": self.projects}

    def read_chat(self, chat, limit, offset):
        assert limit <= 500, "read_chat allows 500 at most"
        self.reads.append((limit, offset))
        end = len(self.messages) - offset
        return {"chatId": chat, "total": len(self.messages),
                "messages": self.messages[max(0, end - limit):end]}


def message(n, *tools, stamp=None):
    return {"id": f"m{n}", "role": "assistant", "createdAt": stamp if stamp is not None else 1000 + n,
            "text": "", "tools": list(tools)}


def make_git(calls=None):
    """A fake `git rev-parse`, answering from `.git` entries on disk (a directory,
    or a file `gitdir: <main>/.git/worktrees/<name>` as a worktree has)."""
    def git(directory, timeout=None):
        if calls is not None:
            calls.append(directory)
        x = directory
        while True:
            dot = os.path.join(x, ".git")
            if os.path.isdir(dot):
                return x, dot, dot
            if os.path.isfile(dot):
                gitdir = Path(dot).read_text().split("gitdir:", 1)[1].strip()
                return x, os.path.dirname(os.path.dirname(gitdir)), gitdir
            if os.path.dirname(x) == x:
                return None
            x = os.path.dirname(x)
    return git


def fake_main(directory, timeout=None):
    """`git worktree list`'s first entry, from a linked worktree's `.git` file."""
    x = directory
    while True:
        dot = os.path.join(x, ".git")
        if os.path.isfile(dot):
            gitdir = Path(dot).read_text().split("gitdir:", 1)[1].strip()
            return os.path.dirname(os.path.dirname(os.path.dirname(gitdir)))
        if os.path.isdir(dot):
            return x
        if os.path.dirname(x) == x:
            return None
        x = os.path.dirname(x)


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(os.path.realpath(tempfile.mkdtemp(prefix="pw-test-")))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.home = self.tmp / "home"
        self.home.mkdir()
        self.state = self.tmp / "state"
        self.herdr = self.tmp / "herdr"
        self.herdr.mkdir()
        self.env = {"HOME": str(self.home), "PROJECTS_WORKED_STATE": str(self.state),
                    "HERDR_WORKERS_STATE": str(self.herdr)}
        self.calls = []

    def repo(self, *parts):
        path = self.home.joinpath(*parts)
        (path / ".git").mkdir(parents=True)
        return path

    def folder(self, *parts):
        path = self.home.joinpath(*parts)
        path.mkdir(parents=True, exist_ok=True)
        return path

    def worktree(self, main, name):
        wt = self.home / name
        wt.mkdir()
        gitdir = main / ".git" / "worktrees" / name
        gitdir.mkdir(parents=True)
        (wt / ".git").write_text(f"gitdir: {gitdir}\n")
        return wt

    def registered(self, *paths, device=LOCAL):
        return [{"deviceId": device, "path": str(p), "name": "x"} for p in paths]

    def run_refresh(self, client, **kw):
        kw.setdefault("git", make_git(self.calls))
        kw.setdefault("main", fake_main)
        return P.refresh(CHAT, client, env=self.env, home=str(self.home), **kw)

    def names(self, result):
        return [p["name"] for p in result["projects"]]


class ExtractPaths(unittest.TestCase):
    H = "/Users/x"

    def test_variable_assignment_and_cd(self):
        line = "exec: S=/Users/x/proj; cd $S; git status → done None"
        self.assertEqual(P.extract_paths(line, self.H), ["/Users/x/proj"])

    def test_write_edit_and_flags(self):
        self.assertEqual(P.extract_paths("write: /Users/x/proj/src/a.py", self.H), ["/Users/x/proj/src/a.py"])
        self.assertEqual(P.extract_paths("exec: git -C /Users/x/a log && ls /Users/x/b", self.H),
                         ["/Users/x/a", "/Users/x/b"])

    def test_tilde_and_home_variable(self):
        self.assertEqual(P.extract_paths("exec: cd ~/work/p && ls", self.H), ["/Users/x/work/p"])
        self.assertEqual(P.extract_paths("exec: cat $HOME/q/f ${HOME}/r/g", self.H),
                         ["/Users/x/q/f", "/Users/x/r/g"])
        self.assertEqual(P.extract_paths("exec: echo ~user/x", self.H), [])

    def test_truncated_paths_drop_the_cut_segment(self):
        self.assertEqual(P.extract_paths("exec: cd /Users/x/proj/sr…", self.H), ["/Users/x/proj"])
        self.assertEqual(P.extract_paths("read: /Users/x/proj/…", self.H), ["/Users/x/proj"])
        # (a path cut right below $HOME leaves $HOME, which maps to nothing later)
        self.assertEqual(P.extract_paths("exec: cd /Users/x/proj && ls /Users/x/o\u2026", self.H),
                         ["/Users/x/proj", "/Users/x"])

    def test_quoted_paths_keep_spaces(self):
        self.assertEqual(P.extract_paths('exec: cd "/Users/x/My Projects/app" && ls', self.H),
                         ["/Users/x/My Projects/app"])
        self.assertEqual(P.extract_paths("exec: ls '/Users/x/a b/c'", self.H), ["/Users/x/a b/c"])

    def test_quoted_path_keeps_its_literal_trailing_punctuation(self):
        self.assertEqual(P.extract_paths('exec: cd "/Users/x/work/app." && ls', self.H), ["/Users/x/work/app."])
        self.assertEqual(P.extract_paths("exec: ls /Users/x/work/app.", self.H), ["/Users/x/work/app"])

    def test_urls_regexes_and_relative_paths_are_not_paths(self):
        self.assertEqual(P.extract_paths("exec: curl https://example.com/a/b", self.H), [])
        self.assertEqual(P.extract_paths("exec: sed -i s/foo/bar/ file.py ./rel ../up", self.H), [])
        self.assertEqual(P.extract_paths("exec: git commit -m 'fix a/b'", self.H), [])

    def test_trailing_punctuation_and_result_part(self):
        self.assertEqual(P.extract_paths("exec: ls /Users/x/a, /Users/x/b. → /Users/x/ignored", self.H),
                         ["/Users/x/a", "/Users/x/b"])

    def test_dotdot_is_normalised(self):
        self.assertEqual(P.extract_paths("exec: ls /Users/x/a/../b", self.H), ["/Users/x/b"])


class Mapping(Base):
    def mapper(self, registered=(), **kw):
        kw.setdefault("main", fake_main)
        return P.Mapper([str(p) for p in registered], str(self.home), {}, git=make_git(self.calls), **kw)

    def test_registered_longest_prefix_wins_among_registered(self):
        outer, inner = self.folder("outer"), self.folder("outer", "inner")
        m = self.mapper([outer, inner])
        self.assertEqual(m.project_of(str(inner / "f.txt")), str(inner))
        self.assertEqual(m.project_of(str(outer / "g.txt")), str(outer))

    def test_prefix_is_segment_aware(self):
        proj = self.folder("proj")
        self.folder("proj-two")
        m = self.mapper([proj])
        self.assertIsNone(m.project_of(str(self.home / "proj-two" / "f")))

    def test_registered_nested_folder_inside_a_repo_wins(self):
        repo = self.repo("mono")
        nested = self.folder("mono", "packages", "app")
        m = self.mapper([nested])
        self.assertEqual(m.project_of(str(nested / "src" / "x.py")), str(nested))
        self.assertEqual(m.project_of(str(repo / "README.md")), str(repo))

    def test_repo_inside_registered_non_git_folder_wins(self):
        outer = self.folder("work")
        repo = self.repo("work", "tool")
        m = self.mapper([outer])
        self.assertEqual(m.project_of(str(repo / "src" / "a.py")), str(repo))
        self.assertEqual(m.project_of(str(outer / "notes.md")), str(outer))

    def test_registered_alone_and_git_alone(self):
        reg = self.folder("plain")
        repo = self.repo("unreg")
        m = self.mapper([reg])
        self.assertEqual(m.project_of(str(reg / "a")), str(reg))
        self.assertEqual(m.project_of(str(repo / "b")), str(repo))

    def test_worktree_maps_to_main_repository(self):
        main = self.repo("main")
        wt = self.worktree(main, "main-wt")
        m = self.mapper()
        self.assertEqual(m.project_of(str(wt / "src" / "f.py")), str(main))

    def test_registered_worktree_still_maps_to_main(self):
        main = self.repo("main")
        wt = self.worktree(main, "main-wt")
        m = self.mapper([wt])
        self.assertEqual(m.project_of(str(wt / "f")), str(main))

    def test_truncated_or_deleted_paths_use_deepest_existing_ancestor(self):
        repo = self.repo("r")
        m = self.mapper()
        self.assertEqual(m.project_of(str(repo / "gone" / "deeper" / "f.py")), str(repo))

    def test_home_root_and_unmatched_are_ignored(self):
        self.folder("plain", "dir")
        m = self.mapper()
        for path in (str(self.home), str(self.home / "plain" / "dir" / "f"), "/", "/dev/null"):
            self.assertIsNone(m.project_of(path), path)

    def test_home_that_is_a_repository_is_ignored(self):
        (self.home / ".git").mkdir()
        sub = self.folder("loose")
        m = self.mapper()
        self.assertIsNone(m.project_of(str(sub / "f")))
        self.assertEqual(self.calls, [])  # never looked above $HOME

    def test_repository_outside_home_is_ignored_unless_registered(self):
        outside = self.tmp / "outside" / "brew"
        (outside / ".git").mkdir(parents=True)
        self.assertIsNone(self.mapper().project_of(str(outside / "bin" / "x")))
        self.assertEqual(self.calls, [])
        self.assertEqual(self.mapper([outside]).project_of(str(outside / "bin" / "x")), str(outside))

    def test_registered_home_is_ignored(self):
        m = self.mapper([self.home])
        self.assertIsNone(m.project_of(str(self.home / "x" / "y")))

    def test_directory_answers_are_cached_and_shared_with_ancestors(self):
        repo = self.repo("r")
        deep = self.folder("r", "a", "b", "c")
        m = self.mapper()
        m.project_of(str(deep / "f"))
        m.project_of(str(repo / "a" / "other"))
        m.project_of(str(repo / "a" / "b" / "x"))
        self.assertEqual(len(self.calls), 1)

    def test_nested_repository_is_not_hidden_by_a_cached_ancestor(self):
        outer = self.repo("outer")
        self.mapper().project_of(str(outer / "f"))
        cache = {}
        m = P.Mapper([], str(self.home), cache, git=make_git(self.calls), main=fake_main)
        m.project_of(str(outer / "f"))
        inner = self.repo("outer", "vendor", "inner")
        self.assertEqual(m.project_of(str(inner / "g")), str(inner))

    def test_git_that_cannot_answer_is_unresolved_not_a_non_repository(self):
        repo = self.repo("a")

        def broken(directory, timeout=None):
            raise P.Unresolved(directory)
        m = P.Mapper([], str(self.home), {}, git=broken, main=fake_main)
        with self.assertRaises(P.Unresolved):
            m.project_of(str(repo / "f"))
        self.assertEqual(m.cache, {})  # nothing was remembered as "not a repository"

    def test_real_git_failures_are_unresolved(self):
        with unittest.mock.patch.object(P.subprocess, "run", side_effect=subprocess.TimeoutExpired("git", 5)):
            with self.assertRaises(P.Unresolved):
                P.git_facts("/x")
            with self.assertRaises(P.Unresolved):
                P.main_worktree("/x")
        with unittest.mock.patch.object(P.subprocess, "run", side_effect=FileNotFoundError("git")):
            with self.assertRaises(P.Unresolved):
                P.git_facts("/x")

    def test_no_git_is_started_past_the_deadline(self):
        repo = self.repo("a")
        m = self.mapper(deadline=time.monotonic() - 1)
        with self.assertRaises(P.Unresolved):
            m.project_of(str(repo / "f"))
        self.assertEqual(self.calls, [])

    def test_git_timeout_is_capped_by_the_time_left(self):
        repo = self.repo("a")
        seen = []

        def git(directory, timeout=None):
            seen.append(timeout)
            return str(repo), str(repo / ".git"), str(repo / ".git")
        m = P.Mapper([], str(self.home), {}, git=git, main=fake_main, deadline=time.monotonic() + 2)
        m.project_of(str(repo / "f"))
        self.assertLessEqual(seen[0], 2)

    def test_cached_answers_expire(self):
        outer = self.repo("outer")
        clock = [1000.0]
        cache = {}
        m = P.Mapper([], str(self.home), cache, git=make_git(self.calls), main=fake_main, now=lambda: clock[0])
        m.project_of(str(outer / "sub" / "f"))
        self.folder("outer", "sub")
        clock[0] += P.ROOT_TTL + 1  # long after: a repository created inside meanwhile is noticed
        (outer / "sub" / ".git").mkdir()
        self.assertEqual(m.project_of(str(outer / "sub" / "f")), str(outer / "sub"))

    def test_git_budget_raises_unresolved(self):
        a, b = self.repo("a"), self.repo("b")
        m = self.mapper(git_budget=1)
        self.assertEqual(m.project_of(str(a / "f")), str(a))
        with self.assertRaises(P.Unresolved):
            m.project_of(str(b / "f"))

    def test_symlinked_paths_resolve_to_the_same_project(self):
        repo = self.repo("real")
        link = self.home / "link"
        link.symlink_to(repo)
        self.assertEqual(self.mapper().project_of(str(link / "f")), str(repo))

    @unittest.skipUnless(shutil.which("git"), "git is not installed")
    def test_real_git_separate_git_dir_maps_to_the_checkout_not_the_metadata_folder(self):
        work = self.home / "work" / "app"
        work.mkdir(parents=True)
        (self.home / "metadata").mkdir()
        meta = self.home / "metadata" / ".git"
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null"}
        for args in (["init", "-q", f"--separate-git-dir={meta}"], ["commit", "-q", "--allow-empty", "-m", "i"]):
            subprocess.run(["git", "-C", str(work), *args], check=True, env=env, capture_output=True)
        m = P.Mapper([], str(self.home), {})
        self.assertEqual(m.project_of(str(work / "f")), str(work))

    @unittest.skipUnless(shutil.which("git"), "git is not installed")
    def test_real_git_worktree_maps_to_its_main_repository(self):
        main = self.home / "realrepo"
        main.mkdir()
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_SYSTEM": "/dev/null"}
        for args in (["init", "-q"], ["commit", "-q", "--allow-empty", "-m", "i"],
                     ["worktree", "add", "-q", str(self.home / "realwt")]):
            subprocess.run(["git", "-C", str(main), *args], check=True, env=env, capture_output=True)
        m = P.Mapper([], str(self.home), {})
        self.assertEqual(m.project_of(str(self.home / "realwt" / "f")), str(main))
        self.assertEqual(m.project_of(str(main / "sub" / "f")), str(main))


class Refresh(Base):
    def test_projects_from_transcript_named_by_folder(self):
        repo = self.repo("code", "suprema-cli")
        reg = self.folder("code", "pppoker-cli")
        own = self.repo("own")
        client = FakeClient(
            [message(0, f"exec: cd {repo} && git status → done"),
             message(1, f"write: {reg}/src/a.py"),
             message(2, f"edit: {own}/x")],
            cwd=str(own), projects=self.registered(reg))
        result = self.run_refresh(client)
        self.assertEqual([(p["name"], p["path"]) for p in result["projects"]],
                         [("pppoker-cli", str(reg)), ("suprema-cli", str(repo))])
        self.assertFalse(result["partial"])

    def test_own_project_is_excluded_even_through_a_worktree_or_subfolder(self):
        main = self.repo("own")
        wt = self.worktree(main, "own-wt")
        other = self.repo("other")
        client = FakeClient(
            [message(0, f"exec: cd {wt} && ls", f"write: {main}/docs/a.md", f"read: {other}/f")],
            cwd=str(wt))
        self.assertEqual(self.names(self.run_refresh(client)), ["other"])

    def test_own_registered_non_git_project_is_excluded(self):
        own = self.folder("plain-own")
        other = self.repo("o2")
        client = FakeClient([message(0, f"write: {own}/a", f"write: {other}/b")], cwd=str(own),
                            projects=self.registered(own))
        self.assertEqual(self.names(self.run_refresh(client)), ["o2"])

    def test_non_matching_paths_are_ignored(self):
        self.folder(".local", "state")
        plain = self.folder("scratch", "plugin")
        client = FakeClient(
            [message(0, f"exec: ls {self.home}/.local/state", f"write: {plain}/init.luau", "exec: cat /dev/null /etc/hosts",
                     "exec: ls /tmp/nothing-here")],
            cwd=str(self.home / "elsewhere"))
        result = self.run_refresh(client)
        self.assertEqual(result["projects"], [])
        self.assertFalse(result["partial"])

    def test_other_devices_projects_are_ignored(self):
        mine = self.folder("mine")
        theirs = self.folder("theirs")
        client = FakeClient([message(0, f"write: {mine}/a", f"write: {theirs}/b")], cwd="/nowhere",
                            projects=self.registered(mine) + self.registered(theirs, device="device-other"))
        self.assertEqual(self.names(self.run_refresh(client)), ["mine"])

    def test_order_is_most_recently_touched_first(self):
        a, b, c = self.repo("a"), self.repo("b"), self.repo("c")
        client = FakeClient([message(0, f"write: {a}/1"), message(1, f"write: {b}/1"),
                             message(2, f"write: {c}/1"), message(3, f"write: {a}/2")], cwd="/nowhere")
        self.assertEqual(self.names(self.run_refresh(client)), ["a", "c", "b"])

    def test_workers_by_parent_and_their_recency(self):
        wa, wb, other = self.repo("wa"), self.repo("wb"), self.repo("not-mine")
        chat_repo = self.repo("chat-repo")

        def worker(name, parent, cwd, mtime):
            d = self.herdr / name
            d.mkdir()
            f = d / "worker.json"
            f.write_text(json.dumps({"worker_id": name, "parent": parent, "cwd": str(cwd)}))
            os.utime(f, (mtime, mtime))

        now = time.time()
        worker("w1", CHAT, wa, now - 100)
        worker("w2", CHAT, wb, now - 10)
        worker("w3", "someone-else", other, now)
        (self.herdr / "broken").mkdir()
        (self.herdr / "broken" / "worker.json").write_text("{not json")
        client = FakeClient([message(0, f"write: {chat_repo}/x", stamp=int(now * 1000) - 50_000)],
                            cwd="/nowhere")
        self.assertEqual(self.names(self.run_refresh(client)), ["wb", "chat-repo", "wa"])

    def test_worker_in_a_worktree_counts_for_the_main_repo_and_own_is_excluded(self):
        main = self.repo("proj")
        wt = self.worktree(main, "proj-wt")
        d = self.herdr / "w"
        d.mkdir()
        (d / "worker.json").write_text(json.dumps({"parent": CHAT, "cwd": str(wt)}))
        self.assertEqual(self.names(self.run_refresh(FakeClient([], cwd="/nowhere"))), ["proj"])
        self.assertEqual(self.names(self.run_refresh(FakeClient([], cwd=str(main)))), [])

    def test_incremental_scan_reads_only_new_messages_and_the_newest_five(self):
        repos = [self.repo(f"r{i}") for i in range(3)]
        messages = [message(i, f"write: {repos[i % 3]}/f") for i in range(1200)]
        client = FakeClient(messages, cwd="/nowhere")
        first = self.run_refresh(client)
        self.assertEqual(sorted(self.names(first)), ["r0", "r1", "r2"])
        self.assertFalse(first["partial"])
        self.assertEqual(client.reads, [(5, 0), (500, 0), (500, 500), (200, 1000)])  # pages of at most 500
        # Nothing new: one cheap read of the newest five.
        client.reads.clear()
        self.run_refresh(client)
        self.assertEqual(client.reads, [(5, 0)])
        # Three new messages: the new ones plus the newest five re-read, nothing older.
        extra = self.repo("fresh")
        client.messages += [message(1200 + i, f"write: {extra}/f") for i in range(3)]
        client.reads.clear()
        result = self.run_refresh(client)
        self.assertEqual(self.names(result)[0], "fresh")
        self.assertEqual(client.reads, [(5, 0), (8, 0)])

    def test_streaming_message_that_grows_is_picked_up(self):
        a, b = self.repo("a"), self.repo("b")
        client = FakeClient([message(0, f"write: {a}/x"), message(1, f"write: {a}/y")], cwd="/nowhere")
        self.assertEqual(self.names(self.run_refresh(client)), ["a"])
        client.messages[1]["tools"].append(f"write: {b}/z")
        self.assertEqual(sorted(self.names(self.run_refresh(client))), ["a", "b"])

    def test_first_run_continues_next_refresh_when_time_runs_out(self):
        repos = [self.repo(f"p{i}") for i in range(3)]
        messages = [message(i, f"write: {repos[i // 400]}/f") for i in range(1200)]
        client = FakeClient(messages, cwd="/nowhere")
        # No time at all: each refresh still moves one page (500 messages) further back.
        first = self.run_refresh(client, budget=0)
        self.assertTrue(first["partial"])
        self.assertEqual(self.names(first), ["p2", "p1"])  # messages 700..1199
        client.reads.clear()
        second = self.run_refresh(client, budget=0)
        self.assertTrue(second["partial"])
        self.assertEqual(self.names(second), ["p2", "p1", "p0"])  # 200..699 added
        self.assertEqual(client.reads, [(5, 0), (500, 500)])  # continued below where it stopped
        third = self.run_refresh(client, budget=0)
        self.assertFalse(third["partial"])
        self.assertEqual(self.names(third), ["p2", "p1", "p0"])

    def test_a_long_run_of_new_messages_is_checkpointed_and_resumed_not_restarted(self):
        repos = [self.repo(f"q{i}") for i in range(3)]
        client = FakeClient([message(i, f"write: {repos[0]}/f") for i in range(10)], cwd="/nowhere")
        self.run_refresh(client)
        for i in range(10, 1210):  # 1200 new messages: 400 per repository, oldest first
            client.messages.append(message(i, f"write: {repos[1 + (i - 10) // 600]}/f"))
        client.reads.clear()
        part = self.run_refresh(client, budget=0)  # no time: one page of the new range per refresh
        self.assertTrue(part["partial"])
        self.assertEqual(client.reads, [(5, 0), (500, 705)])  # the OLDEST new page, from the old watermark
        client.reads.clear()
        self.run_refresh(client, budget=0)
        self.assertEqual(client.reads, [(5, 0), (500, 210)])  # then the next one, not the newest again
        client.reads.clear()
        done = self.run_refresh(client, budget=0)
        self.assertEqual(client.reads, [(5, 0), (215, 0)])
        self.assertFalse(done["partial"])
        self.assertEqual(self.names(done), ["q2", "q1", "q0"])

    def test_forgotten_paths_keep_their_project_on_the_list(self):
        old, new = self.repo("old"), self.repo("new")
        original = P.MAX_PATHS
        P.MAX_PATHS = 3
        self.addCleanup(setattr, P, "MAX_PATHS", original)
        client = FakeClient([message(0, f"write: {old}/a"), message(1, *[f"write: {new}/f{i}" for i in range(6)])],
                            cwd="/nowhere")
        first = self.run_refresh(client)
        self.assertEqual(self.names(first), ["new", "old"])
        data = json.loads((self.state / f"{CHAT}.json").read_text())
        self.assertEqual(len(data["paths"]), 3)
        self.assertIn(str(old), data["kept"])
        second = self.run_refresh(client)
        self.assertEqual(self.names(second), ["new", "old"])
        self.assertFalse(second["partial"])

    def test_cache_pruning_only_touches_this_plugins_files_and_leaves_the_folder_alone(self):
        self.state.mkdir()
        os.chmod(self.state, 0o755)
        stranger = self.state / "settings.json"
        stranger.write_text("{}")
        ours = self.state / "99999999-aaaa-bbbb-cccc-dddddddddddd.json"
        ours.write_text("{}")
        long_ago = time.time() - P.CACHE_KEEP_SECONDS - 100
        for f in (stranger, ours):
            os.utime(f, (long_ago, long_ago))
        self.run_refresh(FakeClient([], cwd="/nowhere"))
        self.assertTrue(stranger.exists())
        self.assertFalse(ours.exists())
        self.assertEqual(stat.S_IMODE(os.stat(self.state).st_mode), 0o755)

    def test_chat_that_changed_under_the_cache_is_rescanned(self):
        a, b = self.repo("a"), self.repo("b")
        client = FakeClient([message(0, f"write: {a}/x")], cwd="/nowhere")
        self.run_refresh(client)
        client.messages = [{**message(7, f"write: {b}/x"), "id": "other-id"}]
        self.assertEqual(self.names(self.run_refresh(client)), ["b"])  # nothing of the old chat is believed

    def test_git_lookups_are_bounded_per_refresh_and_finish_next_time(self):
        repos = [self.repo(f"g{i}") for i in range(5)]
        client = FakeClient([message(i, f"write: {repos[i]}/f") for i in range(5)], cwd="/nowhere")
        original = P.GIT_CALLS_PER_REFRESH
        P.GIT_CALLS_PER_REFRESH = 2
        self.addCleanup(setattr, P, "GIT_CALLS_PER_REFRESH", original)
        # Mapper's default is read at call time through refresh's own construction.
        first = self.run_refresh(client)
        self.assertEqual(len(self.calls), 2)
        self.assertTrue(first["partial"])
        self.assertEqual(self.names(first), ["g4", "g3"])
        second = self.run_refresh(client)
        self.assertEqual(self.names(second), ["g4", "g3", "g2", "g1"])
        third = self.run_refresh(client)
        self.assertEqual(self.names(third), ["g4", "g3", "g2", "g1", "g0"])
        self.assertFalse(third["partial"])
        self.assertEqual(len(self.calls), 5)  # earlier answers were cached, not asked again

    def test_cache_permissions_and_contents(self):
        a = self.repo("a")
        self.run_refresh(FakeClient([message(0, f"write: {a}/x")], cwd="/nowhere"))
        self.assertEqual(stat.S_IMODE(os.stat(self.state).st_mode), 0o700)
        f = self.state / f"{CHAT}.json"
        self.assertEqual(stat.S_IMODE(os.stat(f).st_mode), 0o600)
        data = json.loads(f.read_text())
        self.assertEqual(data["high"], 1)
        self.assertEqual(data["low"], 0)
        self.assertIn(f"{a}/x", data["paths"])
        self.assertIn("m0", data["tail"].values())
        self.assertEqual([p.name for p in self.state.iterdir()], [f"{CHAT}.json"])

    def test_rejects_a_bad_chat_id(self):
        with self.assertRaises(ValueError):
            P.refresh("../../etc/passwd", FakeClient(), env=self.env, home=str(self.home))

    def test_failure_to_read_the_chat_raises(self):
        class Broken(FakeClient):
            def read_chat(self, *a):
                raise RuntimeError("Zeron rejected tools/call")
        with self.assertRaises(RuntimeError):
            self.run_refresh(Broken(cwd="/nowhere"))

    def test_empty_chat(self):
        self.assertEqual(self.run_refresh(FakeClient([], cwd="/nowhere")), {"projects": [], "partial": False})

    def test_local_rows_carry_device_and_registered_project_id(self):
        reg, bare = self.repo("reg"), self.repo("bare")
        client = FakeClient([message(0, f"write: {reg}/x"), message(1, f"write: {bare}/y")], cwd="/nowhere",
                            projects=[{"deviceId": LOCAL, "path": str(reg), "name": "reg", "id": "p-reg"}])
        rows = {p["name"]: p for p in self.run_refresh(client)["projects"]}
        self.assertEqual(rows["reg"], {"name": "reg", "label": "reg", "path": str(reg), "device": LOCAL,
                                       "remote": False, "project": "p-reg"})
        self.assertIsNone(rows["bare"]["project"])
        self.assertFalse(rows["bare"]["remote"])


MINI = "device-mini"


def child(cwd, device=MINI, project=None, last="2026-11-26T05:00:00Z", parent=CHAT):
    return {"id": f"c-{cwd}-{last}", "parentChatId": parent, "deviceId": device, "cwd": cwd,
            "project": project, "createdAt": "2026-11-26T01:00:00Z", "lastMessageAt": last}


class Remote(Base):
    def mini_projects(self):
        return [{"deviceId": MINI, "deviceName": "Mac-mini-M1", "path": "/Users/c/Documents", "name": "Documents",
                 "id": "p-docs", "git": False},
                {"deviceId": MINI, "deviceName": "Mac-mini-M1", "path": "/Users/c/Documents/Hermes-dench",
                 "name": "Hermes-dench", "id": "p-hermes", "git": True}]

    def client(self, children, messages=(), cwd="/nowhere", projects=None):
        return FakeClient(list(messages), cwd=cwd, children=children,
                          projects=self.mini_projects() if projects is None else projects,
                          devices=[{"id": MINI, "name": "Mac-mini-M1"}, {"id": LOCAL, "name": "MacBook"}])

    def test_child_chat_on_another_device_is_listed_with_the_device_name(self):
        result = self.run_refresh(self.client([child("/Users/c/Documents/Hermes-dench/sub")]))
        self.assertEqual(result["projects"], [{
            "name": "Hermes-dench", "label": "Mac-mini-M1 - Hermes-dench", "path": "/Users/c/Documents/Hermes-dench",
            "device": MINI, "device_name": "Mac-mini-M1", "remote": True, "project": "p-hermes"}])

    def test_the_childs_own_project_record_wins(self):
        rows = self.run_refresh(self.client([child("/Users/c/x/wt", project={
            "id": "p-x", "name": "X", "path": "/Users/c/x"})]))["projects"]
        self.assertEqual((rows[0]["label"], rows[0]["project"], rows[0]["path"]), ("Mac-mini-M1 - X", "p-x", "/Users/c/x"))

    def test_sibling_worktree_maps_to_its_registered_repository(self):
        rows = self.run_refresh(self.client([child("/Users/c/Documents/Hermes-dench-stt")]))["projects"]
        self.assertEqual(rows[0]["label"], "Mac-mini-M1 - Hermes-dench")

    def test_unregistered_folder_under_a_plain_folder_is_named_by_its_own_folder(self):
        rows = self.run_refresh(self.client([child("/Users/c/Documents/loose/deep")]))["projects"]
        self.assertEqual((rows[0]["label"], rows[0]["project"], rows[0]["path"]),
                         ("Mac-mini-M1 - loose", None, "/Users/c/Documents/loose"))

    def test_several_children_in_one_project_are_one_row_dated_by_the_newest(self):
        a = self.repo("a")
        stamp_a = int(calendar.timegm(time.strptime("2026-11-26T04:00:00", "%Y-%m-%dT%H:%M:%S")) * 1000)
        rows = self.run_refresh(self.client(
            [child("/Users/c/Documents/Hermes-dench", last="2026-11-26T02:00:00Z"),
             child("/Users/c/Documents/Hermes-dench-x", last="2026-11-26T06:00:00Z")],
            messages=[message(0, f"write: {a}/f", stamp=stamp_a)]))["projects"]
        self.assertEqual([r["label"] for r in rows], ["Mac-mini-M1 - Hermes-dench", "a"])

    def test_child_chat_on_this_device_counts_as_a_local_project(self):
        other = self.repo("other")
        rows = self.run_refresh(self.client([child(str(other), device=LOCAL)]))["projects"]
        self.assertEqual((rows[0]["label"], rows[0]["remote"]), ("other", False))

    def test_own_project_is_not_hidden_on_another_device(self):
        rows = self.run_refresh(self.client([child("/Users/c/Documents/Hermes-dench")],
                                            cwd="/Users/c/Documents/Hermes-dench"))["projects"]
        self.assertEqual(len(rows), 1)

    def test_other_chats_children_are_ignored(self):
        self.assertEqual(self.run_refresh(self.client([child("/Users/c/Documents/Hermes-dench", parent="other")]))
                         ["projects"], [])

    def test_children_failing_to_list_keeps_the_rest_and_marks_partial(self):
        a = self.repo("a")

        class Broken(FakeClient):
            def list_children(self, chat):
                raise RuntimeError("Zeron rejected tools/call")
        result = self.run_refresh(Broken([message(0, f"write: {a}/f")], cwd="/nowhere"))
        self.assertEqual(self.names(result), ["a"])
        self.assertTrue(result["partial"])


class SideChat(unittest.TestCase):
    def test_creates_a_side_chat_of_the_chat_in_the_project_on_its_device(self):
        client = FakeClient()
        out = P.side_chat({"chat": CHAT, "prompt": "  oi  ", "device": MINI, "project": "p-hermes",
                           "path": "/Users/c/Documents/Hermes-dench"}, client)
        self.assertEqual(out, {"chat": "99999999-8888-7777-6666-555555555555"})
        self.assertEqual(client.created, [{"parent": CHAT, "kind": "side", "prompt": "oi", "device": MINI,
                                           "project": "p-hermes", "wait": False}])

    def test_without_a_project_id_the_folder_is_its_cwd(self):
        client = FakeClient()
        P.side_chat({"chat": CHAT, "prompt": "x", "device": LOCAL, "path": "/Users/me/bare"}, client)
        self.assertEqual(client.created[0]["cwd"], "/Users/me/bare")
        self.assertNotIn("project", client.created[0])

    def test_rejects_what_it_cannot_send(self):
        for bad in ({"chat": "nope", "prompt": "x", "device": MINI, "path": "/a"},
                    {"chat": CHAT, "prompt": "   ", "device": MINI, "path": "/a"},
                    {"chat": CHAT, "prompt": "x", "path": "/a"},
                    {"chat": CHAT, "prompt": "x", "device": MINI}):
            with self.assertRaises(ValueError):
                P.side_chat(bad, FakeClient())


if __name__ == "__main__":
    unittest.main()
