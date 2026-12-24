"""Read-only snapshot executed on agents-us. Stdout is a small metadata allowlist."""
from datetime import datetime
import json
import os
from pathlib import Path
import re
import subprocess


def berth(*args):
    raw = subprocess.check_output([str(Path.home()/".local/bin/berth"), "runs", "agents-us",
                                   "--template", "exec", *args, "--json"], timeout=2,
                                  stderr=subprocess.DEVNULL)
    return json.loads(raw)


def epoch(text):
    if text:
        return int(datetime.fromisoformat(re.sub(r"(\.\d{6})\d+", r"\1", text).replace("Z", "+00:00")).timestamp())


def executions():
    rows = {}
    for item in berth("--limit","80") + berth("--status","active","--limit","200"):
        key = item["id"]
        rows[key] = dict(id=key, status=item["status"], project=Path(item.get("path") or "").name,
                         started=epoch(item.get("created")), finished=epoch(item.get("finished")))
    return list(rows.values())


def checkouts(root=Path.home()/"box-test", locks=Path("/proc/locks")):
    # Inspect the kernel's locks without briefly acquiring a lock and blocking new tests.
    held = set()
    for line in locks.read_text().splitlines():
        fields = line.split()
        if fields[1:4] == ["FLOCK","ADVISORY","WRITE"]:
            major,minor,ino = fields[5].split(":")
            held.add((int(major,16),int(minor,16),int(ino)))
    rows = []
    for meta in root.glob("*/.box-test"):
        if not re.fullmatch(r"[\w.-]+-[a-f0-9]{8}", meta.parent.name):
            continue
        try:
            info = (meta/"lock").stat()
            if (os.major(info.st_dev),os.minor(info.st_dev),info.st_ino) not in held:
                continue
            stamp = (meta/"last-used").stat().st_mtime_ns
            rows.append(dict(area=meta.parent.name, started=int(stamp/1e9), stamp=stamp))
        except FileNotFoundError:
            continue
    return rows


FIELDS = {b"GITHUB_REPOSITORY":"repo", b"GITHUB_RUN_ID":"run", b"GITHUB_RUN_ATTEMPT":"attempt",
          b"GITHUB_JOB":"job", b"RUNNER_NAME":"runner", b"GITHUB_SHA":"sha",
          b"GITHUB_REF_NAME":"ref", b"GITHUB_EVENT_NAME":"event"}


def identity(raw):
    fields = {}
    for entry in raw.split(b"\0"):
        key, _, value = entry.partition(b"=")
        if key in FIELDS:
            fields[FIELDS[key]] = value[:180].decode("utf-8","replace")
    return fields


def descendants(pid):
    pending, seen = [pid], set()
    while pending and len(seen) < 512:
        current = pending.pop()
        if current in seen:
            continue
        seen.add(current)
        node = Path("/proc")/current
        yield node
        for kids in (node/"task").glob("*/children"):
            try:
                pending.extend(kids.read_text().split())
            except OSError:
                continue


def trigger(root, job):
    # A workflow_run uses the default branch SHA, which can be unrelated to the push.
    if job.get("event") != "workflow_run":
        return None
    path = root / "_work/_temp/_github_workflow/event.json"
    try:
        if not path.resolve().is_relative_to(root.resolve()) or path.stat().st_size > 8_000_000:
            return None
        run = json.loads(path.read_bytes())["workflow_run"]
        source = dict(sha=run["head_sha"], ref=run["head_branch"], event=run["event"], run=str(run["id"]))
        if type(run.get("run_attempt")) is int and run["run_attempt"] > 0:
            source["attempt"] = str(run["run_attempt"])
        return source
    except (OSError, ValueError, TypeError, KeyError):
        return None


def runners():
    # Use the start of the runner worker. One test process may spawn hundreds of children.
    hz = os.sysconf("SC_CLK_TCK")
    boot = int(re.search(r"^btime (\d+)", Path("/proc/stat").read_text(), re.M)[1])
    rows = []
    for proc in Path("/proc").glob("[0-9]*"):
        try:
            if proc.stat().st_uid != os.getuid() or (proc/"comm").read_text().strip() != "Runner.Worker":
                continue
            ticks = int((proc/"stat").read_text().rsplit(")",1)[1].split()[19])
        except (OSError, ValueError, IndexError):
            continue
        for child in descendants(proc.name):
            try:
                job = identity((child/"environ").read_bytes())
            except OSError:
                continue
            if job.get("repo") and job.get("run") and job.get("job") and job.get("runner"):
                try:
                    home = (proc/"cwd").resolve(strict=True).parent
                    if home.is_relative_to(Path.home()/".local/state/runner-up"):
                        job["trigger"] = trigger(home, job)
                except OSError:
                    pass
                rows.append(dict(job, started=boot + ticks//hz, worker=f"{proc.name}-{ticks}"))
                break
        else:
            rows.append(dict(worker=f"{proc.name}-{ticks}", started=boot + ticks//hz))
    return rows


if __name__ == "__main__":
    snapshot = {}
    for source, collect in (("ci",runners), ("test",checkouts), ("exec",executions)):
        try:
            snapshot[source] = collect()
        except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
            snapshot[source] = None
    print(json.dumps(snapshot))
