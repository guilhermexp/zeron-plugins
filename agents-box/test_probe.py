"""The remote probe emits identity, never the command or environment."""
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import box_probe as probe

class Probe(unittest.TestCase):
    def test_exec_summary(self):
        data = [{"id":"r_demo","status":"succeeded","created":"2026-12-19T13:00:00Z",
                 "finished":"2026-12-19T13:02:00Z","path":"/home/agent/projects/example",
                 "title":"PRIVATE","output":"PRIVATE"}]
        with patch.object(probe, "berth", return_value=data):
            result = probe.executions()
        self.assertEqual(len(result), 1)
        self.assertNotIn("PRIVATE", str(result))
        self.assertEqual(result[0]["finished"] - result[0]["started"],120)

    def test_only_locked_area(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp) / "project-10000000/.box-test"
            folder.mkdir(parents=True)
            lock = folder / 'lock'
            lock.touch()
            stamp = folder/'last-used'
            stamp.touch()
            table = Path(tmp) / 'locks'
            table.write_text('')
            self.assertEqual(probe.checkouts(Path(tmp), table), [])
            import os
            s = lock.stat()
            table.write_text(f"18: FLOCK ADVISORY WRITE 15 {os.major(s.st_dev):x}:{os.minor(s.st_dev):x}:{s.st_ino} 0 EOF\n")
            row, = probe.checkouts(Path(tmp),table)
            self.assertEqual(row['area'],folder.parent.name)
            self.assertEqual(row['stamp'],stamp.stat().st_mtime_ns)

    def test_environment_whitelist(self):
        env = b"GITHUB_REPOSITORY=org/project\0SECRET=PRIVATE\0GITHUB_RUN_ID=4231\0GITHUB_JOB=unit\0RUNNER_NAME=linux-1\0GITHUB_REF_NAME=main\0GITHUB_EVENT_NAME=push\0"
        data = probe.identity(env)
        self.assertEqual(data["repo"],"org/project")
        self.assertEqual(data["runner"],"linux-1")
        self.assertNotIn("PRIVATE", str(data))

    def test_workflow_uses_triggering_push_not_default_branch(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            path = root / '_work/_temp/_github_workflow/event.json'
            path.parent.mkdir(parents=True)
            path.write_text('{"workflow_run":{"event":"push","head_sha":"abcd1234","head_branch":"feature","id":841},"secret":"PRIVATE"}')
            result = probe.trigger(root,dict(event='workflow_run',sha='different',ref='main'))
            self.assertEqual(result, dict(sha='abcd1234',ref='feature',event='push',run='841'))
            self.assertFalse(probe.trigger(root,dict(event='schedule')))
            path.write_text(json.dumps({"workflow_run":{"event":"push","head_sha":"abcd1234",
                "head_branch":"feature","id":841,"run_attempt":2,"secret":"PRIVATE"}}))
            self.assertEqual(probe.trigger(root, dict(event="workflow_run")), dict(result, attempt="2"))
