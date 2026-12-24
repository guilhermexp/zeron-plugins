"""Exercise the signed plugin's JSON entry point with an isolated local box and Zeron."""
import json
import os
from pathlib import Path
import subprocess
import shutil
import sys
import tempfile
import time
import unittest

HERE = Path(__file__).resolve().parent
CHILD = "a1234567-1111-4111-8222-333333333333"
PARENT = "b1234567-1111-4111-8222-333333333333"
OTHER = "c1234567-1111-4111-8222-333333333333"
SHA = "6133bcf55" + "d" * 31
REPO = "org/repo"
RUN = "r_test1234"


def call(command, output, key="call"):
    return [{"type": "toolCall", "id": key, "call": {"kind": "exec", "command": command}},
            {"type": "toolResult", "id": key, "isError": False, "output": output}]


class Activity(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = self.root = Path(tmp.name)
        self.journals = root / ".zeron/orgs/org_test/user_test/journals"
        self.journals.mkdir(parents=True)
        self.project = root / "project"
        self.delegation = self.project / ".tmp/delegations/task.json"
        self.delegation.parent.mkdir(parents=True)
        self.delegation.write_text(json.dumps({"state": "running", "worker":
            f"bg_run:b084439cf -> box-exec agents-us/repo/db (codex exec, run {RUN})"}))
        tool = root / "agents-box"
        tool.write_text('#!/bin/sh\ncase "$1" in\n sessions) echo "[]" ;;\n --sh) cat "$HOME/remote.json" ;;\n *) exit 42 ;;\nesac\n')
        tool.chmod(0o700)
        self.now = int(time.time())
        self.remote = {"exec": [{"id": RUN, "project": "repo-db", "started": self.now-3300,
                                "finished": self.now-180, "status": "succeeded"}], "test": [], "ci": []}
        self.events = [{"type": "sessionStarted", "cwd": str(self.project), "harness": "pi"},
            *call("zeron tool call whoami", json.dumps({"chat": {"id": CHILD, "parentChatId": PARENT, "childKind": "subagent"}})),
            {"type": "toolCall", "id": "bg", "call": {"kind": "custom", "name": "bg_run", "input": {
                 "command": "/usr/bin/box-exec agents-us/repo/db --timeout 150m -- codex exec PRIVATE"}}},
            {"type": "toolResult", "id": "bg", "isError": False,
             "output": "Started background task Codex (b084439cf)"},
            *call("git -c color.ui=false push origin main",
                  "To https://github.com/org/repo.git\n   4c6de117d..6133bcf55  main -> main", "push")]
        self.write(CHILD, self.events)

    def write(self, chat, events):
        (self.journals / (chat + ".jsonl")).write_text("".join(
            json.dumps({"seq": i, "event": event}) + "\n" for i, event in enumerate(events, 1)))

    def load(self):
        (self.root / "remote.json").write_text(json.dumps(self.remote))
        env = {"HOME": str(self.root), "PATH": f"{self.root}:/usr/bin:/bin", "ZERON_DATA_DIR": str(self.root / ".zeron")}
        raw = subprocess.check_output([sys.executable, "-B", str(HERE/"box.py")],
            input='{"operation":"list_sessions"}', cwd=self.root, text=True, env=env, timeout=8)
        self.assertNotIn("PRIVATE", raw)
        result = json.loads(raw)
        self.assertIn("activity", result, "the plugin returned only interactive sessions")
        return result["activity"]

    def job(self, runner, name="unit"):
        return {"repo": REPO, "sha": SHA, "ref": "main", "event": "push", "run": "5050786", "attempt": "1",
                "runner": runner, "job": name, "started": self.now - 120}

    def test_side_chat_owns_push_run_and_checkout_even_with_old_cache(self):
        self.events[2]["output"] = json.dumps({"chat": {
            "id": CHILD, "parentChatId": PARENT, "childKind": None}})
        self.write(CHILD, self.events)
        self.remote["ci"] = [self.job("pool-1", "image")]
        self.remote["exec"][0].update(status="running", finished=None)
        area, stamp = "project-abcd1234", self.now * 10**9
        self.remote["test"] = [dict(area=area, stamp=stamp, started=self.now)]
        key = f"{area}.{stamp}"
        state = self.root/".local/state/agents-box"
        (state/"origins").mkdir(parents=True)
        (state/"origins"/(key+".json")).write_text(json.dumps(dict(
            kind="test",id=key,origin=CHILD,parent=PARENT,project="project",status="working")))
        rows = self.load()
        self.assertEqual({r["kind"] for r in rows}, {"exec","ci","test"})
        self.assertEqual([r["chats"] for r in rows], [[CHILD]] * 3)
        # Before 0.2.1 the technical index stored only parentChatId.
        path = state/"technical-index.json"
        index = json.loads(path.read_text())
        index[CHILD]["parent"] = PARENT
        path.write_text(json.dumps(index))
        self.assertEqual([r["chats"] for r in self.load()], [[CHILD]] * 3)

    def test_delegated_task_propagates_only_up_to_side_chat(self):
        self.write(PARENT, call("zeron tool call whoami", json.dumps(
            {"chat":{"id":PARENT, "parentChatId":OTHER, "childKind":None}})))
        self.write(CHILD, [self.events[0], *self.events[3:]])
        (self.journals.parent/"delegated-tasks.json").write_text(json.dumps({"tasks":[
            {"childChatId":CHILD,"parentChatId":PARENT}]}))
        row, = self.load()
        self.assertEqual(row["chats"], [CHILD, PARENT])

    def test_monitor_shutdown_cannot_hide_a_completed_delivery(self):
        self.write(OTHER, call("agents-box run get agents-us/" + RUN + " --json", self.delegation.read_text()))
        row, = self.load()
        self.assertEqual(row["status"], "succeeded")
        self.assertEqual(row["origin"], CHILD)
        self.assertEqual(set(row["chats"]), {CHILD, PARENT})
        self.assertEqual(row["duration"], 3120)
        self.assertTrue(row["pending"])
        self.assertIn("codex", row["agent"].lower())
        self.assertEqual(json.loads(self.delegation.read_text())["state"], "running")
        reg = json.loads(self.delegation.read_text())
        self.delegation.write_text(json.dumps(dict(reg, state="accepted", acceptance={"at": "now"})))
        self.assertFalse(any(r["pending"] for r in self.load()))

    def test_three_runners_two_jobs_multiple_processes(self):
        self.remote["ci"] = [self.job("pool-1"), self.job("pool-1"), self.job("pool-2"), self.job("pool-3", "ui")]
        jobs = [r for r in self.load() if r["kind"] == "ci"]
        self.assertEqual(len({r["id"] for r in jobs}), 3)
        self.assertEqual(len(jobs), 3)
        for r in jobs:
            self.assertEqual(r["project"], REPO)
            self.assertEqual(r["status"], "working")
            self.assertEqual(r["origin"], CHILD)
            self.assertIn(PARENT, r["chats"])

    def test_ambiguous_push_does_not_assign_a_chat(self):
        self.write(OTHER, self.events[-2:])
        self.remote["ci"] = [self.job("pool-1")]
        job, = [r for r in self.load() if r["kind"] == "ci"]
        self.assertFalse(job["chats"])

    def test_unattributed_checkout_is_visible_only_in_overview(self):
        self.remote["test"] = [{"area": "project-abcd1234", "started": self.now - 30}]
        row, = [r for r in self.load() if r["kind"] == "test"]
        self.assertEqual(row["project"], "project")
        self.assertEqual(row["status"], "working")
        self.assertFalse(row["chats"])

    def test_chained_workflow_matches_parent_event(self):
        self.remote["ci"] = [dict(self.job("runner-2","image"), event="workflow_run",sha="d"*40,
                                  trigger=dict(event="push",ref="main",sha=SHA,run="130"))]
        job, = [r for r in self.load() if r["kind"] == "ci"]
        self.assertEqual(job["origin"],CHILD)

    def rerun(self, **updates):
        reply = dict(attempt=1, status="queued", headSha=SHA, conclusion="",
                     url="https://github.com/org/repo/actions/runs/5050786")
        reply.update(updates)
        return call("ssh -o BatchMode=yes agents-us-agent 'bash -s' <<'SH'\n"
                    "set -euo pipefail\ncd /home/agent/projects/repo\n"
                    "gh run rerun 5050786 --failed\n"
                    "gh run view 5050786 --json attempt,status,headSha,url,conclusion\nSH",
                    '["PRIVATE",false]\n' + json.dumps(reply) + '\n', "retry")

    def test_rerun_overrides_push_only_for_exact_attempt(self):
        self.write(OTHER, self.rerun())
        self.remote["ci"] = [dict(self.job("pool-"+n), attempt=n) for n in ("1","2","3")]
        jobs = {r["id"].split("/")[4]: r["chats"] for r in self.load() if r["kind"]=="ci"}
        self.assertEqual(jobs, {"1":[CHILD,PARENT], "2":[OTHER], "3":[CHILD,PARENT]})
        index = self.root / ".local/state/agents-box/technical-index.json"
        for value in ("PRIVATE", "gh run", "ssh ", "https://"):
            self.assertNotIn(value, index.read_text())

    def test_rerun_followup_uses_upstream_attempt_not_own(self):
        self.write(CHILD, self.events[:-2] + self.rerun())
        self.write(OTHER, call("gh run view 5050786 --json url,status", self.rerun()[1]["output"]))
        self.remote["ci"] = [dict(self.job("runner-2","image"), event="workflow_run",
            run="52555",sha="d"*40, trigger=dict(event="push",ref="main",sha=SHA,run="5050786",attempt="2"))]
        row, = [r for r in self.load() if r["kind"] == "ci"]
        self.assertEqual(row["chats"], [CHILD,PARENT])

    def test_rerun_requires_a_successful_unambiguous_receipt(self):
        self.write(CHILD, self.events[:-2])
        self.remote["ci"] = [dict(self.job("pool-1"), attempt="2")]
        error = self.rerun()
        error[1]["isError"] = True
        echo = self.rerun()
        echo[0]["call"]["command"] = "echo gh run rerun 5050786 --failed"
        wrong_id = self.rerun()
        wrong_id[0]["call"]["command"] = wrong_id[0]["call"]["command"].replace("5050786", "842")
        masked = self.rerun()
        masked[0]["call"]["command"] = masked[0]["call"]["command"].replace("set -euo pipefail", "true")
        for events in (error, echo, wrong_id, masked, self.rerun(headSha="a"*40),
                       self.rerun(status="completed"), self.rerun(attempt=2),
                       self.rerun(url="https://github.com/another/repo/actions/runs/5050786")):
            with self.subTest(events=events):
                (self.journals / (OTHER + ".jsonl")).unlink(missing_ok=True)
                self.write(OTHER, events)
                row, = [r for r in self.load() if r["kind"] == "ci"]
                self.assertFalse(row["chats"])

    def test_conflicting_retry_owners_never_fall_back_to_original_push(self):
        self.write(CHILD, self.events + self.rerun())
        self.write(OTHER, self.rerun())
        self.remote["ci"] = [dict(self.job("pool-1"), attempt="2")]
        job, = [r for r in self.load() if r["kind"]=="ci"]
        self.assertFalse(job["chats"])

    def test_schedule_never_infers_push(self):
        self.remote["ci"] = [dict(self.job("runner-2"), event="schedule")]
        job, = [r for r in self.load() if r["kind"] == "ci"]
        self.assertFalse(job["chats"])

    def test_pi_task_requires_matching_live_process_and_origin(self):
        task = 'b012abcde'
        folder = f"{OTHER}-{os.getpid()}"
        output = f".pi/tasks/{folder}/{task}.output"
        path = (self.project / output).with_suffix(".json")
        path.parent.mkdir(parents=True)
        (self.project / output).touch()
        def local():
            return [row for row in self.load() if row["kind"] == "pi"]
        with subprocess.Popen([sys.executable, "-c", "import sys; sys.stdin.read()"],
                              stdin=subprocess.PIPE, start_new_session=True) as child:
            name = "Aguardar liberação da Box"
            receipt = dict(id=task, pid=child.pid, status="running", name=name, command="PRIVATE",
                           cwd=str(self.project), outputPath=output, startTime=int(time.time()*1000))
            events = [dict(self.events[0], sessionId=OTHER),
                      {"type":"toolCall","id":"local","call":{"kind":"unknown","name":"bg_run",
                       "input":{"command":"PRIVATE"}}},
                      {"type":"toolResult","id":"local","isError":False,"output":
                       f"Started background task {name} ({task})\nStatus: running\nPID: {child.pid}\nOutput: {output}\n"}]
            self.write(CHILD, events)
            self.write(PARENT, [events[0], events[-1]])
            # A journal already indexed by the previous plugin still owns its live task.
            journal = (self.journals/(CHILD+".jsonl")).stat()
            index = self.root/".local/state/agents-box/technical-index.json"
            index.parent.mkdir(parents=True)
            index.write_text(json.dumps({CHILD:dict(inode=journal.st_ino,offset=journal.st_size,
                mtime=journal.st_mtime_ns,cwd=str(self.project))}))
            path.write_text(json.dumps(receipt))
            rows = local()
            self.assertEqual(len(rows), 1)
            row, = rows
            self.assertEqual(row["chats"], [CHILD])
            self.assertEqual(row["id"], f"pi/{folder}/{task}")
            self.assertEqual(row["status"], "working")
            self.assertEqual((row.get("title"), row["agent"]), (name, "Pi"))
            self.assertNotIn("PRIVATE",json.dumps(row))
            self.assertNotIn("Aguardar",index.read_text())
            self.assertNotIn("PRIVATE",index.read_text())
            for bad in (None, 42, "", "PRIVATE", task, "ssh host", "gh run watch 10",
                        "PING\nTOKEN", "token secreto", "x" * 128, "foo | bash", "/tmp/out"):
                path.write_text(json.dumps(dict(receipt, name=bad)))
                self.assertEqual(local()[0]["title"], "Tarefa do Pi", bad)
            for mismatch in (dict(status="killed"),dict(status="completed"),dict(startTime=1000),
                             dict(pid=os.getpid()),dict(id="b12345678"),dict(outputPath="../PRIVATE")):
                path.write_text(json.dumps(dict(receipt, **mismatch)))
                self.assertFalse(local(), mismatch)
            path.write_text(json.dumps(receipt))
            original = path.with_suffix(".other")
            path.rename(original)
            path.symlink_to(original)
            self.assertFalse(local(), "reject a redirected Pi receipt")
            path.unlink()
            original.rename(path)
            with (self.journals/(PARENT+".jsonl")).open("a") as journal:
                for event in events:
                    journal.write(json.dumps({"event":event})+"\n")
            self.assertFalse(local(), "a duplicated launch is ambiguous")
            self.write(PARENT, [events[0]])
            self.assertEqual(len(local()), 1)
        self.assertFalse(local(), "a stale receipt must not outlive its process")

    def test_cross_source_isolation_without_ssh(self):
        self.remote["ci"] = [self.job("runner-2","image")]
        self.load()
        cache = self.root / ".local/state/agents-box/activity.json"
        data = json.loads(cache.read_text())
        data["ci"]["at"] -= 150
        data["exec"]["at"] -= 150
        cache.write_text(json.dumps(data))
        self.remote["ci"] = None
        rows = self.load()
        self.assertEqual(next(r for r in rows if r["kind"]=="ci")["status"],"unknown")
        self.assertEqual(next(r for r in rows if r["kind"]=="exec")["status"],"succeeded")

    def test_exact_area_incarnation_and_native_parent(self):
        area = "project-abcd1234"
        stamp = self.now * 10**9
        key = f"{area}.{stamp}"
        path = self.root/".local/state/agents-box/origins"/(key+".json")
        path.parent.mkdir(parents=True)
        path.write_text(json.dumps(dict(kind="test",id=key,agent="pi",origin=CHILD,
                                       parent=PARENT,project="project",status="working")))
        self.remote["test"] = [dict(area=area,stamp=stamp,started=self.now),
                               dict(area=area,stamp=stamp+1,started=self.now)]
        rows = [r for r in self.load() if r["kind"]=="test"]
        self.assertEqual(len(rows),2)
        self.assertEqual(rows[0]["chats"],[CHILD,PARENT])
        self.assertFalse(rows[1]["chats"])

    def test_pending_receipt_outlives_shipyard_history_window(self):
        self.assertTrue(self.load()[0]["pending"])
        self.remote["exec"] = []
        cache = self.root / ".local/state/agents-box/activity.json"
        data = json.loads(cache.read_text())
        data["attempt"] -= 200
        data["exec"]["at"] -= 200
        cache.write_text(json.dumps(data))
        row, = self.load()
        self.assertTrue(row["pending"])
        self.assertEqual(row["duration"],3120)

    def test_distinct_ancestors_and_cycle(self):
        folder = self.journals.parent
        (folder/"delegated-tasks.json").write_text(json.dumps({"tasks":[
            {"childChatId":PARENT,"parentChatId":OTHER},
            {"childChatId":OTHER,"parentChatId":PARENT}]}))
        row, = self.load()
        self.assertEqual(row["chats"],[CHILD,PARENT,OTHER])

class ActivityWindow(unittest.TestCase):
    def test_side_chat_uses_its_native_tasks(self):
        module = "@app/screens/chat/asks"
        self.assertIn(module, json.loads((HERE/"zeron-plugin.json").read_text())["ui"]["replace"])
        self.assertIn('module = "' + module + '"', (HERE/"init.luau").read_text())
        bridge = (HERE/"chat_asks.luau").read_text()
        self.assertIn('require("@app-original/screens/chat/asks")', bridge)
        self.assertNotIn("stop_task(", bridge)
        self.assertNotIn("ui.button", bridge)

    @unittest.skipUnless(shutil.which("lua"), "local Lua interpreter unavailable")
    def test_composer_routing(self):
        subprocess.run(["lua", "test_composer.lua"], cwd=HERE, check=True, timeout=4)

    def test_no_extra_chrome(self):
        source = (HERE/"init.luau").read_text()
        for tag in ("#page-title","#session-header","slot:zeron.panel.details","ui.popover","Aceite","agents-box-overview"):
            self.assertNotIn(tag,source)
        self.assertEqual(source.count('call("open_session"'),1)
        self.assertIn('at = "#panel-home-lanes"',source)
        self.assertIn('r.activity',source)

    def test_use_native_tasks_without_controls(self):
        bridge = (HERE/'chat_lanes.luau').read_text()
        self.assertIn('require("@app-original/screens/chat/lanes")',bridge)
        self.assertIn('original.tasks(session)',bridge)
        self.assertIn('stops = false',bridge)
        self.assertIn('original.open_task(session, ref)',bridge)
        self.assertNotIn('stop_task(',bridge)
        self.assertNotIn('ui.button',bridge)
        self.assertNotIn('ui.text',bridge)
