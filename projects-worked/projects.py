"""Projects Worked backend: which projects a Zeron chat worked on.

Run by service.luau as `python3 -B -c <bootstrap>` with one JSON request on
stdin ({"chat": id}); prints {"projects": [{"name", "path"}], "partial": bool}.
Python 3 standard library only. Read-only towards Zeron (MCP read_chat,
list_projects, whoami, get_chat); the only thing it writes is its own cache
under $XDG_STATE_HOME/projects-worked (PROJECTS_WORKED_STATE overrides it).
"""
import json
import os
import re
import select
import shutil
import subprocess
import sys
import tempfile
import time
from datetime import datetime
from pathlib import Path

BUDGET_SECONDS = 20.0       # whole request; service.luau's timeout is 25 s
GIT_CALLS_PER_REFRESH = 40
PAGE = 500                  # read_chat's maximum per call
RESCAN = 5                  # newest messages re-read every refresh (a streaming one grows)
NULL_TTL = 600              # seconds a "not in a repository" answer is believed
ROOT_TTL = 3600             # and a repository's (a nested one may appear, one may go)
MAPPING_GRACE = 3.0         # seconds past the scan's deadline the mapping may still use
MAX_PATHS = 4000
CACHE_VERSION = 1
CACHE_KEEP_SECONDS = 30 * 24 * 3600
CHAT_ID = re.compile(r"^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$")  # a chat is a UUID


class Unresolved(Exception):
    """The git budget of this refresh is spent; the path is looked at again next time."""


# --------------------------------------------------------------------------
# Paths in tool lines

_QUOTED = re.compile(r"""(["'])((?:~|/)[^"'\n]*?)\1""")
_BARE = re.compile(r"""(?<![\w.~:/$])(~/[^\s;"'`<>|&()\\]*|/[^\s;"'`<>|&()\\]*)""")
_TRAIL = ".,:;)]}>'\"`"


def extract_paths(line, home):
    """Absolute paths (and `~/…`, expanded) named in one summarized tool line."""
    line = line.split(" → ", 1)[0]  # " → result" is not what the call touched
    line = line.replace("${HOME}", home).replace("$HOME", home)
    found = []

    def add(raw, trim=True):
        if "…" in raw:  # truncated summary: the cut segment is unknown, drop it
            raw = raw.split("…", 1)[0].rsplit("/", 1)[0]
        if trim:  # prose punctuation after a bare path; a quoted path is literal
            raw = raw.strip().rstrip(_TRAIL)
        if raw.startswith("~/"):
            raw = home + raw[1:]
        if not raw.startswith("/") or raw == "/":
            return
        path = os.path.normpath(raw)
        if path not in found:
            found.append(path)

    def quoted(match):
        add(match.group(2), trim=False)
        return " " * (match.end() - match.start())

    rest = _QUOTED.sub(quoted, line)
    for match in _BARE.finditer(rest):
        add(match.group(1))
    return found


# --------------------------------------------------------------------------
# Path -> project

def real(path):
    return os.path.realpath(path)


def under(path, root):
    """Segment-aware prefix test."""
    return path == root or path.startswith(root.rstrip("/") + "/")


def git_facts(directory, timeout=5):
    """(toplevel, common git dir, this checkout's git dir) of the repository holding `directory`, or None
    when git says there is none. A git that cannot run or does not answer in
    time is Unresolved (asked again next time), never "not a repository"."""
    try:
        done = subprocess.run(
            ["git", "-C", directory, "rev-parse", "--path-format=absolute",
             "--show-toplevel", "--git-common-dir", "--git-dir"],
            capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise Unresolved(directory) from error
    lines = done.stdout.splitlines()
    if done.returncode != 0 or len(lines) < 3:
        return None
    return lines[0].strip(), lines[1].strip(), lines[2].strip()


def main_worktree(directory, timeout=5):
    """The main checkout of the repository `directory` belongs to (git's first
    `worktree list` entry), or None for a bare repository or when git cannot say."""
    try:
        done = subprocess.run(["git", "-C", directory, "worktree", "list", "--porcelain"],
                              capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise Unresolved(directory) from error
    if done.returncode != 0:
        return None
    block = done.stdout.split("\n\n", 1)[0].splitlines()
    if not block or not block[0].startswith("worktree ") or "bare" in block[1:]:
        return None
    return block[0][len("worktree "):].strip()


class Mapper:
    """Maps a path to the folder of the project it belongs to.

    registered: this device's registered project paths. git: callable
    directory -> (toplevel, common git dir) | None. `cache` is the persisted
    {directory: {"root", "top", "at"}} map; at most `git_budget` git calls per
    instance, after which new directories raise Unresolved."""

    def __init__(self, registered, home, cache, git=git_facts, git_budget=GIT_CALLS_PER_REFRESH, now=time.time,
                 deadline=None, main=main_worktree):
        self.home = real(home)
        self.registered = sorted(
            {real(p) for p in registered if p and real(p) not in (self.home, "/")},
            key=len, reverse=True)
        self.cache = cache
        self.git = git
        self.main = main
        self.git_left = git_budget
        self.now = now
        self.deadline = deadline  # absolute time.monotonic(); git is not started past it

    def registered_for(self, path):
        for root in self.registered:
            if under(path, root):
                return root
        return None

    def _time_left(self):
        return 5 if self.deadline is None else min(5, self.deadline - time.monotonic())

    def _git_entry(self, directory):
        if self.git_left <= 0 or self._time_left() <= 0:
            raise Unresolved(directory)
        self.git_left -= 1
        facts = self.git(directory, self._time_left())
        if not facts:
            return {"root": None, "top": None}
        top, common, gitdir = real(facts[0]), real(facts[1]), real(facts[2])
        if gitdir == common:
            root = top  # the main checkout itself (whatever the git dir's name or place)
        else:
            # A linked worktree: git names the main checkout (its first `worktree list` entry).
            if self.git_left <= 0 or self._time_left() <= 0:
                raise Unresolved(directory)
            self.git_left -= 1
            main = self.main(directory, self._time_left())
            root = real(main) if main else top
        if not under(root, self.home) or root == self.home:  # a dotfiles repo at $HOME, or one outside it
            return {"root": None, "top": None}
        return {"root": root, "top": top}

    def repo_of(self, path):
        """{"root": main repository, "top": the checkout's own top level} or {"root": None}."""
        directory = path
        while directory != "/" and not os.path.isdir(directory):
            directory = os.path.dirname(directory)
        chain = []
        x = directory
        while True:
            # Git is only asked about folders strictly inside $HOME: never $HOME
            # itself, never above it, never elsewhere (/opt/homebrew, /usr/local).
            if x == self.home or not under(x, self.home):
                entry = {"root": None, "top": None}
                break
            hit = self.cache.get(x)
            if hit and self.now() - hit.get("at", 0) < (ROOT_TTL if hit.get("root") is not None else NULL_TTL):
                entry = hit
                break
            chain.append(x)
            if os.path.lexists(os.path.join(x, ".git")):
                entry = self._git_entry(x)
                break
            parent = os.path.dirname(x)
            if parent == x:
                entry = {"root": None, "top": None}
                break
            x = parent
        stamp = self.now()
        for item in chain:
            self.cache[item] = {"root": entry.get("root"), "top": entry.get("top"), "at": stamp}
        return entry

    def project_of(self, path):
        """The project folder for `path`, or None. May raise Unresolved."""
        path = real(path)
        a = self.registered_for(path)
        repo = self.repo_of(path)
        b, top = repo.get("root"), repo.get("top")
        if a and (not b or len(a) > len(top)):
            return a  # a registered folder nested deeper than the repository's checkout
        return b or a


# --------------------------------------------------------------------------
# Zeron MCP (read only)

class MCP:
    """Zeron's MCP over stdio, as herdr-dispatch.py's, trimmed to reads."""

    def __init__(self, binary, deadline):
        self.deadline = deadline
        self.sequence = 0
        self.buffer = b""
        self.proc = subprocess.Popen([binary, "mcp"], stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        try:
            self.call("initialize", {"protocolVersion": "2024-11-05", "capabilities": {},
                                     "clientInfo": {"name": "projects-worked", "version": "1"}})
            self.proc.stdin.write(b'{"jsonrpc":"2.0","method":"notifications/initialized"}\n')
            self.proc.stdin.flush()
        except BaseException:
            self.close()
            raise

    def call(self, method, params):
        now = time.monotonic()
        budget = min(30, self.deadline - now)
        if budget <= 0:
            raise TimeoutError("Request deadline reached before the Zeron MCP call")
        end = now + budget
        self.sequence += 1
        request = {"jsonrpc": "2.0", "id": self.sequence, "method": method, "params": params}
        self.proc.stdin.write(json.dumps(request).encode() + b"\n")
        self.proc.stdin.flush()
        while True:
            while b"\n" in self.buffer:
                line, self.buffer = self.buffer.split(b"\n", 1)
                reply = json.loads(line)
                if reply.get("id") == self.sequence:
                    if "error" in reply or reply.get("result", {}).get("isError"):
                        raise RuntimeError("Zeron rejected " + method)
                    return reply["result"]
            remaining = end - time.monotonic()
            if remaining <= 0 or not select.select([self.proc.stdout], [], [], remaining)[0]:
                raise TimeoutError("Zeron MCP response timed out")
            chunk = os.read(self.proc.stdout.fileno(), 65536)
            if not chunk:
                raise RuntimeError("Zeron MCP disconnected")
            self.buffer += chunk

    def tool(self, name, arguments):
        result = self.call("tools/call", {"name": name, "arguments": arguments})
        if "structuredContent" in result:
            return result["structuredContent"]
        return json.loads(next(item["text"] for item in result["content"] if item["type"] == "text"))

    # The reads this backend makes, and the one write (a side chat the person asked for).
    def whoami(self):
        return self.tool("whoami", {})

    def list_devices(self):
        return self.tool("list_devices", {})

    def list_children(self, chat):
        # Archived too: an orchestrator archives a worker's chat once it accepts the delivery.
        return self.tool("list_chats", {"parent": chat, "include_archived": True, "limit": 500})

    def create_chat(self, arguments):
        return self.tool("create_chat", arguments)

    def get_chat(self, chat):
        return self.tool("get_chat", {"chat": chat})

    def list_projects(self):
        return self.tool("list_projects", {})

    def read_chat(self, chat, limit, offset):
        return self.tool("read_chat", {"chat": chat, "limit": limit, "offset": offset})

    def close(self):
        try:
            self.proc.stdin.close()
        except (OSError, ValueError):
            pass
        try:
            self.proc.wait(timeout=2)
        except subprocess.TimeoutExpired:
            self.proc.kill()
        finally:
            self.proc.stdout.close()


def zeron_binary():
    found = shutil.which("zeron")
    if found:
        return found
    for app in ("Zeron.app", "Zeron 2.app"):
        candidate = Path("/Applications") / app / "Contents/MacOS/zeron"
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return str(candidate)
    raise RuntimeError("The Zeron executable is not available")


# --------------------------------------------------------------------------
# Cache

def state_root(env=os.environ):
    if env.get("PROJECTS_WORKED_STATE"):
        return Path(env["PROJECTS_WORKED_STATE"])
    base = env.get("XDG_STATE_HOME") or str(Path.home() / ".local/state")
    return Path(base) / "projects-worked"


def herdr_root(env=os.environ):
    if env.get("HERDR_WORKERS_STATE"):
        return Path(env["HERDR_WORKERS_STATE"])
    base = env.get("XDG_STATE_HOME") or str(Path.home() / ".local/state")
    return Path(base) / "herdr-workers"


def fresh_cache():
    return {"version": CACHE_VERSION, "low": 0, "high": 0, "tail": {}, "paths": {}, "roots": {}, "kept": {}}


def load_cache(directory, chat):
    try:
        data = json.loads((directory / f"{chat}.json").read_text())
        if data.get("version") == CACHE_VERSION and isinstance(data.get("paths"), dict):
            for key, default in fresh_cache().items():
                data.setdefault(key, default)
            return data
    except (OSError, ValueError, AttributeError):
        pass
    return fresh_cache()


def save_cache(directory, chat, cache, now=time.time):
    created = not directory.exists()
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    if created:  # only a folder this plugin made is its to chmod
        os.chmod(directory, 0o700)
    stamp = now()
    cache["roots"] = {d: e for d, e in cache["roots"].items()
                      if stamp - e.get("at", 0) < (ROOT_TTL if e.get("root") is not None else NULL_TTL)}
    fd, temporary = tempfile.mkstemp(dir=directory, prefix=f".{chat}.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w") as handle:
            json.dump(cache, handle)
        os.chmod(temporary, 0o600)
        os.replace(temporary, directory / f"{chat}.json")
    except BaseException:
        try:
            os.unlink(temporary)
        except OSError:
            pass
        raise
    for old in directory.glob("*.json"):  # this plugin's own cache files, for chats not looked at in a month
        if not CHAT_ID.match(old.stem):
            continue
        try:
            if stamp - old.stat().st_mtime > CACHE_KEEP_SECONDS:
                old.unlink()
        except OSError:
            pass


# --------------------------------------------------------------------------
# Scanning the transcript

def absorb(cache, messages, first_index, home):
    """Record the paths of `messages`, the first of which is message `first_index`."""
    paths = cache["paths"]
    for offset, message in enumerate(messages):
        index = first_index + offset
        stamp = int(message.get("createdAt") or 0)
        for line in message.get("tools") or []:
            if not isinstance(line, str):
                continue
            for path in extract_paths(line, home):
                seen = paths.get(path)
                mark = [stamp, index]
                if seen is None or tuple(mark) > tuple(seen):
                    paths[path] = mark


def scan(client, chat, cache, home, deadline):
    """Fetch the new messages (plus the newest RESCAN again), then older history
    until the time is spent. Returns True when the whole chat has been read."""
    first = client.read_chat(chat, RESCAN, 0)
    total = int(first.get("total", len(first.get("messages", []))))
    window = first.get("messages", [])
    if total < cache["high"] or total == 0:
        cache.update(fresh_cache(), roots=cache["roots"])  # the chat shrank: start over
    # A message we already scanned must still be the one at its place.
    for message_index in range(total - len(window), total):
        known = cache["tail"].get(str(message_index))
        if known and known != window[message_index - (total - len(window))].get("id"):
            cache.update(fresh_cache(), roots=cache["roots"])
            break
    if cache["high"] == 0:
        cache["low"] = cache["high"] = total  # nothing read yet: history is read downwards from the newest
        newest_floor = total
    else:
        newest_floor = max(0, cache["high"] - RESCAN)

    def page(hi, lo):
        """Messages [lo, hi) (at most PAGE of them, the newest ones of that range); returns them and their first index."""
        size = min(PAGE, hi - lo)
        reply = client.read_chat(chat, size, total - hi)
        if int(reply.get("total", total)) != total:
            raise RuntimeError("chat changed while reading")
        messages = reply.get("messages", [])[-size:]
        start = hi - len(messages)
        absorb(cache, messages, start, home)
        return start, messages

    def remember_tail(start, messages):
        for position, message in enumerate(messages):
            cache["tail"][str(start + position)] = message.get("id")
        for key in [k for k in cache["tail"] if int(k) < cache["high"] - RESCAN]:
            del cache["tail"][key]

    try:
        if total - newest_floor <= len(window):  # the cheap first read already covers it
            absorb(cache, window, total - len(window), home)
            cache["tail"] = {str(total - len(window) + i): m.get("id") for i, m in enumerate(window)}
            cache["high"] = total
        else:
            # New messages, oldest page first: each page extends the scanned range [low, high),
            # so a refresh that runs out of time resumes where it stopped instead of at the newest page.
            cache["tail"] = {}
            cache["high"] = newest_floor
            first_chunk = True
            while cache["high"] < total:
                if not first_chunk and time.monotonic() >= deadline:
                    return False
                first_chunk = False
                hi = min(total, cache["high"] + PAGE)
                start, messages = page(hi, cache["high"])
                if not messages:
                    return False
                cache["high"] = hi
                remember_tail(start, messages)
        first_page = True  # every refresh moves at least one page further back
        low = cache["low"]
        while low > 0 and (first_page or time.monotonic() < deadline):
            first_page = False
            start, messages = page(low, 0)
            low = start if messages else 0
            cache["low"] = low
        return cache["low"] == 0
    except (TimeoutError, RuntimeError):
        return False


# --------------------------------------------------------------------------
# Herdr workers delegated by the chat

def worker_cwds(root, chat):
    """[(cwd, mtime_ms)] of every worker whose parent is `chat`."""
    found = []
    try:
        entries = list(Path(root).glob("*/worker.json"))
    except OSError:
        return found
    for path in entries:
        try:
            data = json.loads(path.read_text())
            if data.get("parent") == chat and isinstance(data.get("cwd"), str) and data["cwd"].startswith("/"):
                found.append((data["cwd"], int(path.stat().st_mtime * 1000)))
        except (OSError, ValueError, AttributeError):
            continue
    return found


# --------------------------------------------------------------------------
# Chats the chat created (subagents, side chats), on any device

def iso_ms(value):
    """An ISO timestamp ("…Z") in milliseconds, or 0."""
    if not isinstance(value, str) or not value:
        return 0
    try:
        return int(datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp() * 1000)
    except ValueError:
        return 0


def child_stamp(chat):
    return max(iso_ms(chat.get("lastMessageAt")), iso_ms(chat.get("createdAt")))


def remote_project(chat, device_projects):
    """(path, name, project id or None) of the project a chat on another device works in.
    Paths there are never looked at: only its record and that device's registered projects."""
    own = chat.get("project")
    if isinstance(own, dict) and isinstance(own.get("path"), str) and own["path"].startswith("/"):
        path = os.path.normpath(own["path"])
        return path, own.get("name") or os.path.basename(path), own.get("id")
    cwd = os.path.normpath(chat["cwd"])
    registered = sorted((p for p in device_projects if isinstance(p.get("path"), str) and p["path"].startswith("/")),
                        key=lambda p: len(p["path"]), reverse=True)

    def row(p):
        path = os.path.normpath(p["path"])
        return path, p.get("name") or os.path.basename(path), p.get("id")

    holder = next((p for p in registered if under(cwd, os.path.normpath(p["path"]))), None)
    if holder and (holder.get("git") or os.path.normpath(holder["path"]) == cwd):
        return row(holder)
    # A worktree beside its repository, named after it (Hermes-dench-stt beside Hermes-dench).
    for p in registered:
        if not p.get("git"):
            continue
        repo = os.path.normpath(p["path"])
        parent = os.path.dirname(repo)
        if under(cwd, parent) and cwd != parent:
            segment = cwd[len(parent.rstrip("/")) + 1:].split("/", 1)[0]
            if segment.startswith(os.path.basename(repo) + "-"):
                return row(p)
    if holder:  # a plain folder (Documents): the folder right under it is the project
        base = os.path.normpath(holder["path"])
        segment = cwd[len(base.rstrip("/")) + 1:].split("/", 1)[0]
        path = os.path.join(base, segment)
        return path, segment, None
    return cwd, os.path.basename(cwd) or cwd, None


# --------------------------------------------------------------------------
# One refresh

def refresh(chat, client, env=os.environ, home=None, git=git_facts, budget=BUDGET_SECONDS, own_cwd=None,
            main=main_worktree):
    if not CHAT_ID.match(chat or ""):
        raise ValueError("A chat id is required")
    home = home or env.get("HOME") or str(Path.home())
    deadline = time.monotonic() + budget
    directory = state_root(env)
    cache = load_cache(directory, chat)

    local = client.whoami().get("localDeviceId")
    try:
        cwd = client.get_chat(chat).get("cwd") or own_cwd
    except (RuntimeError, TimeoutError, OSError, ValueError):
        cwd = own_cwd
    every_project = [p for p in client.list_projects().get("projects", [])
                     if isinstance(p, dict) and isinstance(p.get("path"), str)]
    registered = [p["path"] for p in every_project if p.get("deviceId") == local]
    local_ids = {}
    for p in every_project:
        if p.get("deviceId") == local and p.get("id"):
            local_ids.setdefault(real(p["path"]), p["id"])

    # The chats it created (its subagents and side chats), wherever they run.
    children_failed = False
    try:
        children = [c for c in client.list_children(chat).get("chats", [])
                    if isinstance(c, dict) and c.get("parentChatId") == chat
                    and isinstance(c.get("cwd"), str) and c["cwd"].startswith("/") and c.get("deviceId")]
    except (RuntimeError, TimeoutError, OSError, ValueError, KeyError, StopIteration):
        children, children_failed = [], True
    device_names = {p["deviceId"]: p["deviceName"] for p in every_project
                    if p.get("deviceId") and p.get("deviceName")}
    if any(c["deviceId"] != local for c in children):
        try:
            for d in client.list_devices().get("devices", []):
                if isinstance(d, dict) and d.get("id") and d.get("name"):
                    device_names[d["id"]] = d["name"]
        except (RuntimeError, TimeoutError, OSError, ValueError, KeyError, StopIteration):
            pass

    complete = scan(client, chat, cache, home, deadline)

    # The mapping may run a little past the scan's time (it still has to save and answer in 25 s).
    mapper = Mapper(registered, home, cache["roots"], git=git, git_budget=GIT_CALLS_PER_REFRESH,
                    deadline=deadline + MAPPING_GRACE, main=main)
    own = None
    if cwd:
        try:
            own = mapper.project_of(cwd)
        except Unresolved:
            pass
        own = own or real(cwd)

    # Newest first; whatever could not be looked at this time is left for the next refresh.
    found = {}
    resolved = {}
    pending = False

    def note(root, key):
        if root and root != own and (root not in found or key > found[root]):
            found[root] = key

    for root, mark in cache["kept"].items():  # projects whose paths were folded away below
        note(root, (int(mark[0]), int(mark[1])))
    ordered = sorted(cache["paths"].items(), key=lambda kv: tuple(kv[1]), reverse=True)
    for path, mark in ordered:
        try:
            root = mapper.project_of(path)
        except Unresolved:
            pending = True
            continue
        resolved[path] = root
        note(root, (int(mark[0]), int(mark[1])))
    for cwd_of_worker, stamp in worker_cwds(herdr_root(env), chat):
        try:
            root = mapper.project_of(cwd_of_worker)
        except Unresolved:
            pending = True
            continue
        note(root, (stamp, 0))

    # Its children: on this device, mapped as any path here; elsewhere, by that device's projects.
    remote = {}  # (device, path) -> [mark, name, project id]
    for c in children:
        stamp = (child_stamp(c), 0)
        if c["deviceId"] == local:
            try:
                root = mapper.project_of(c["cwd"])
            except Unresolved:
                pending = True
                continue
            note(root, stamp)
            continue
        path, name, project_id = remote_project(c, [p for p in every_project if p.get("deviceId") == c["deviceId"]])
        key = (c["deviceId"], path)
        if key not in remote or stamp > remote[key][0]:
            remote[key] = [stamp, name, project_id]

    # Too many paths: the oldest resolved ones are folded into their project's last-seen mark,
    # so a project never drops off the list because its path was forgotten.
    if len(cache["paths"]) > MAX_PATHS:
        for path, mark in reversed(ordered):
            if len(cache["paths"]) <= MAX_PATHS:
                break
            if path not in resolved:
                continue
            root = resolved[path]
            if root:
                seen = cache["kept"].get(root)
                if seen is None or tuple(mark) > tuple(seen):
                    cache["kept"][root] = mark
            del cache["paths"][path]

    save_cache(directory, chat, cache)
    rows = []
    for root, mark in found.items():
        name = os.path.basename(root.rstrip("/")) or root
        rows.append((mark, {"name": name, "label": name, "path": root, "device": local, "remote": False,
                            "project": local_ids.get(root)}))
    for (device, path), (mark, name, project_id) in remote.items():
        device_name = device_names.get(device) or device[:8]
        rows.append((mark, {"name": name, "label": f"{device_name} - {name}", "path": path, "device": device,
                            "device_name": device_name, "remote": True, "project": project_id}))
    rows.sort(key=lambda r: r[0], reverse=True)
    return {"projects": [row for _, row in rows], "partial": bool(pending or not complete or children_failed)}


# --------------------------------------------------------------------------
# A side chat in one of the listed projects

MAX_PROMPT = 20000


def side_chat(request, client):
    """Create a side chat of `chat` in a project on its device, sent `prompt` as its
    first message: {"chat": the new chat's id}."""
    chat = str(request.get("chat") or "")
    prompt = str(request.get("prompt") or "").strip()
    device = request.get("device")
    project = request.get("project")
    path = request.get("path")
    if not CHAT_ID.match(chat):
        raise ValueError("A chat id is required")
    if not prompt or len(prompt) > MAX_PROMPT:
        raise ValueError("Write the side chat's first message")
    if not isinstance(device, str) or not device:
        raise ValueError("The project's device is required")
    if not isinstance(path, str) or not path.startswith("/"):
        raise ValueError("The project's folder is required")
    arguments = {"parent": chat, "kind": "side", "prompt": prompt, "device": device, "wait": False}
    if isinstance(project, str) and project:
        arguments["project"] = project
    else:
        arguments["cwd"] = path
    reply = client.create_chat(arguments)
    made = reply.get("chat") if isinstance(reply, dict) else None
    new_id = (made.get("id") if isinstance(made, dict) else made) or (reply or {}).get("chatId") or (reply or {}).get("id")
    if not isinstance(new_id, str) or not new_id:
        raise RuntimeError("Zeron did not say which chat it made")
    return {"chat": new_id}


def main():
    try:
        request = json.loads(sys.stdin.read() or "{}")
        deadline = time.monotonic() + BUDGET_SECONDS
        client = MCP(zeron_binary(), deadline + 2)
        try:
            if request.get("op") == "side_chat":
                result = side_chat(request, client)
            else:
                result = refresh(str(request.get("chat") or ""), client, own_cwd=request.get("cwd"))
        finally:
            client.close()
        print(json.dumps(result))
        return 0
    except Exception as error:  # reported to service.luau as the call's failure
        print(json.dumps({"error": f"{type(error).__name__}: {error}"}))
        return 1


if __name__ == "__main__":
    sys.exit(main())
