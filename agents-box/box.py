"""Agents Box local service. Reads snapshots and origin receipts, and builds
an attach command only for interactive sessions registered to the requesting chat.
No execution, notification or delegation state is changed by this plugin."""
from datetime import datetime
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import time

STATE_HOME = Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local/state"))
STATE_ROOT = STATE_HOME / "agents-box"
REQUEST_DEADLINE = time.monotonic() + 22

BOX = "agents-us"
BOX_SSH = os.environ.get("AGENTS_BOX_SSH", "agents-us-agent")
BOX_REGISTRATIONS = STATE_HOME / "box-notify" / "registrations"
BOX_CACHE = STATE_ROOT / ".box-sessions.json"
BOX_CACHE_SECONDS = 20  # Each refresh is an SSH round trip (~2 s).
# A cache the box couldn't renew for this long no longer says what its sessions do now.
BOX_STALE_SECONDS = 120
BOX_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,120}$")
# berth's agent states, in the words the window draws (working, waiting on the person, idle).
BOX_STATES = {"running": "working", "waiting": "blocked", "finished": "idle"}
# Each agent's name, this plugin's own (never another plugin's catalog).
AGENT_LABELS = {"claude": "Claude Code", "codex": "Codex", "pi": "Pi", "opencode": "OpenCode", "omp": "OMP CLI"}


def box_state(now=None):
    """(sessions, stale): the box's sessions (`berth sessions --json`), cached
    BOX_CACHE_SECONDS; the last good list while the box can't be reached, None
    before any. `stale` once that list, still unrenewed, is older than
    BOX_STALE_SECONDS: its states are no longer to be believed."""
    asked_at = now
    now = time.time() if now is None else now
    try:
        cached = json.loads(BOX_CACHE.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        cached = None
    if cached and now - cached.get("at", 0) < BOX_CACHE_SECONDS:
        return cached["sessions"], False
    tool = shutil.which("agents-box")
    if tool and REQUEST_DEADLINE - time.monotonic() > 10:
        try:
            result = subprocess.run([tool, "--activity"], capture_output=True, text=True,
                                    encoding="utf-8", timeout=8)
            sessions = json.loads(result.stdout) if result.returncode == 0 else None
            if isinstance(sessions, list):
                try:  # Saving is best effort: the answer is good either way.
                    BOX_CACHE.parent.mkdir(parents=True, exist_ok=True)
                    temporary = BOX_CACHE.with_suffix(".tmp")
                    stamp = now if asked_at is not None else time.time()  # When the answer arrived.
                    temporary.write_text(json.dumps({"at": stamp, "sessions": sessions}), encoding="utf-8")
                    temporary.replace(BOX_CACHE)
                except OSError:
                    pass
                return sessions, False
        except (OSError, ValueError, subprocess.TimeoutExpired):
            pass
    if not cached:
        return None, False
    # The refresh may have taken seconds: age the cache by the clock now (unless the caller fixed it).
    later = now if asked_at is not None else time.time()
    return cached["sessions"], later - cached.get("at", 0) > BOX_STALE_SECONDS


def box_registrations(root=None):
    """Each box session's chat, from its newest notify registration."""
    root = Path(BOX_REGISTRATIONS if root is None else root)
    found = {}
    for path in (root.glob("*.json") if root.is_dir() else ()):
        try:
            reg = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        name, chat = reg.get("session"), reg.get("chat")
        if reg.get("box") != BOX or not isinstance(name, str) or not isinstance(chat, str):
            continue
        if name not in found or reg.get("created_at", 0) > found[name].get("created_at", 0):
            found[name] = reg
    return found


def iso_seconds(text):
    try:
        return int(datetime.fromisoformat(re.sub(r"(\.\d{6})\d+", r"\1", text).replace("Z", "+00:00")).timestamp())
    except (TypeError, ValueError):
        return None


def box_workers(sessions, registrations, stale=False):
    """Live box sessions a chat registered, as rows. A session name reused since
    its registration (a different `created`) isn't that chat's. From a stale list
    the rows stay (to open) but carry no status, so none is counted."""
    rows = []
    for s in sessions or ():
        name = s.get("name")
        reg = registrations.get(name)
        if not reg or s.get("exited") or not isinstance(name, str) or not BOX_NAME.match(name):
            continue
        if reg.get("session_created") and reg["session_created"] != s.get("created"):
            continue
        agent = s.get("agent") or s.get("preset")
        # (berth's `title` is the prompt's first words: the session's name is its title.)
        rows.append({
            "session": name, "parent": reg["chat"],
            "name": s.get("location") or f"{BOX}/{name}",
            "agent": agent, "agent_label": AGENT_LABELS.get(agent, agent or "Box"),
            "title": f"{name} (box)", "phase": s.get("agent_state"),
            "status": (None if stale else "working" if s.get("agent_state") == "finished"
                       and s.get("background") is True else BOX_STATES.get(s.get("agent_state"), "idle")),
            "created": iso_seconds(s.get("created")), "at": iso_seconds(s.get("state_since")),
        })
    return rows


def list_sessions():
    """Every chat's box sessions (by `parent`)."""
    sessions, stale = box_state()
    return {"sessions": box_workers(sessions, box_registrations(), stale),
            "box_available": sessions is not None and not stale, "box_stale": stale}


HERDR_WORKSPACE = f"☁ {BOX}"


def herdr(arguments, timeout=3, check=True):
    remaining = REQUEST_DEADLINE - time.monotonic()
    if remaining <= 0:
        raise TimeoutError("Backend deadline reached")
    result = subprocess.run(["herdr", *arguments], capture_output=True, text=True,
                            encoding="utf-8", timeout=min(timeout, remaining))
    if check and result.returncode:
        raise RuntimeError(f"Herdr rejected `{' '.join(arguments[:2])}`")
    return result


def herdr_json(arguments):
    return json.loads(herdr(arguments).stdout)["result"]


def ensure_herdr_server(wait=8.0):
    """Herdr's headless server, started detached when none runs (as Herdr Workers does)."""
    if "status: running" in herdr(["status", "server"], check=False).stdout:
        return
    subprocess.Popen(["herdr", "server"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                     stderr=subprocess.DEVNULL, start_new_session=True)
    deadline = time.monotonic() + wait
    while time.monotonic() < deadline:
        time.sleep(0.25)
        if "status: running" in herdr(["status", "server"], check=False).stdout:
            return
    raise RuntimeError("Herdr's server did not start")


def herdr_tab(name, attach):
    """The session's tab in Herdr's "☁ agents-us" workspace, found by its label in
    the live snapshot (so a tab someone shut is simply made again), else made
    there running `exec <attach>`: when the attach ends the tab's shell ends with
    it. An open tab is only focused, never attached twice. Focus is server-wide,
    so the panel's Herdr viewer shows it."""
    ensure_herdr_server()
    snapshot = herdr_json(["api", "snapshot"])["snapshot"]
    label = f"{HERDR_WORKSPACE} · {name}"
    tab = next((t["tab_id"] for t in snapshot.get("tabs", []) if t.get("label") == label), None)
    if tab is None:
        workspace = next((w["workspace_id"] for w in snapshot.get("workspaces", [])
                          if w.get("label") == HERDR_WORKSPACE), None)
        home = str(Path.home())
        if workspace:
            created = herdr_json(["tab", "create", "--workspace", workspace, "--cwd", home,
                                  "--label", label, "--no-focus"])
        else:
            created = herdr_json(["workspace", "create", "--cwd", home,
                                  "--label", HERDR_WORKSPACE, "--no-focus"])
            herdr(["tab", "rename", created["tab"]["tab_id"], label], check=False)
        tab, pane = created["tab"]["tab_id"], created["root_pane"]["pane_id"]
        herdr(["pane", "run", pane, f"exec {attach}"])
        # Display only: marks the pane as the box's, in another environment.
        herdr(["pane", "report-metadata", pane, "--source", "agents-box", "--title", label,
               "--display-agent", f"Box · {BOX} (nuvem)"], check=False)
    herdr(["tab", "focus", tab])
    return tab


def open_session(args, parent):
    """The chat's box session, `berth attach` over SSH, as a tab of Herdr (the
    panel brings its Herdr viewer forward); without Herdr, the panel's own Box
    tab. Closing either detaches; the session keeps running."""
    name = args.get("session")
    if not isinstance(name, str) or not BOX_NAME.match(name):
        raise ValueError("Use a box session listed for this chat")
    reg = box_registrations().get(name)
    if not reg:
        raise ValueError("Use a box session listed for this chat")
    if not parent or reg["chat"] != parent:
        raise PermissionError("This box session belongs to another chat")
    if shutil.which("ssh") is None:
        raise RuntimeError("ssh is unavailable for the panel")
    remote = f"$HOME/.local/bin/berth attach {BOX}/{name}"
    attach = f"ssh -t {shlex.quote(BOX_SSH)} {shlex.quote(remote)}"
    viewer = {"chat": parent, "session": name, "kind": "box", "command": attach}
    executable = shutil.which("herdr")
    if executable:
        try:
            tab = herdr_tab(name, attach)
            # The same command Herdr Workers' viewer runs, so the panel reuses that tab.
            viewer.update(kind="herdr", command=shlex.quote(executable), tab=tab)
        except (OSError, ValueError, KeyError, RuntimeError, subprocess.SubprocessError) as error:
            viewer["herdr_error"] = str(error) or type(error).__name__
    return {"session": name, "viewer": viewer}


def dispatch(request):
    operation = request.get("operation")
    args = request.get("args") or {}
    parent = request.get("parent")
    if operation == "list_sessions":
        reply = list_sessions()
        try:
            from box_activity import listing
            reply.update(listing(REQUEST_DEADLINE))
        except (ImportError, OSError, ValueError, TypeError, KeyError, AttributeError) as error:
            # A corrupt or unavailable source must not disable attaching to a live session.
            reply.update(activity=[], activity_stale=["exec","test","ci"], activity_error=type(error).__name__)
        return reply
    if operation == "sync_links":
        from box_bridge import sync_links
        return sync_links(args.get("rows") or [])
    if operation == "open_activity":
        from box_bridge import open_activity
        return open_activity(parent,args.get("ref"))
    if operation == "read_todos":
        from pi_todos import read_todos
        return read_todos(args.get("chats") or [])
    if operation == "open_session":
        if not isinstance(parent, str) or not parent:
            raise PermissionError("A parent chat id is required")
        return open_session(args, parent)
    raise ValueError(f"Unknown operation: {operation}")


if __name__ == "__main__":
    os.umask(0o077)
    try:
        print(json.dumps(dispatch(json.load(sys.stdin)), ensure_ascii=False))
    except Exception as error:  # The service reads `error` from the JSON answer.
        detail = str(error) if isinstance(error, (ValueError, PermissionError, RuntimeError)) else type(error).__name__
        print(json.dumps({"error": detail}, ensure_ascii=False))
        sys.exit(1)
