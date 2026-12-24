"""Reconstruct live todo checklists from local Pi and OMP journal calls.

Zeron 0.3.39 strips `input` from `ToolCall::Unknown` in its doc store and only
populates `session.todos` from `kind: "todo"` events. Recent Pi and native RPC
OMP sessions emit `kind: "unknown", name: "todo"`, whose full payload stays
in `~/.zeron/orgs/*/*/journals/<chat_id>.jsonl`.
"""
import copy
import json
import os
from pathlib import Path
import re
import time

UUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
STATE_HOME = Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local/state"))
CACHE_FILE = STATE_HOME / "agents-box" / ".pi-todos-cache.json"
CACHE_VERSION = 1
MAX_CACHED_CHATS = 64
MAX_ITEMS = 64
MAX_TEXT = 240
MAX_PENDING = 32
MAX_CHATS_PER_CALL = 16

PI_STATUS = {
    "pending": "pending",
    "in_progress": "doing",
    "doing": "doing",
    "completed": "done",
    "done": "done",
    "deleted": "deleted",
}


def _empty_state():
    return {
        "active": None,
        "pi_items": [],
        "pi_next_id": 1,
        "omp_items": [],
        "omp_next_id": 1,
        "last_native_seq": 0,
        "last_custom_seq": 0,
        "line_seq": 0,
    }


def _cap_text(value):
    if not isinstance(value, str):
        return ""
    text = " ".join(value.split())
    if len(text) <= MAX_TEXT:
        return text
    return text[: MAX_TEXT - 1].rstrip() + "…"


def _parse_int(value):
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value
    if isinstance(value, float) and value.is_integer():
        return int(value)
    if isinstance(value, str) and value.strip().isdigit():
        return int(value.strip())
    return None


def _decode_json_list(value):
    if isinstance(value, str):
        try:
            value = json.loads(value)
        except ValueError:
            return None
    if not isinstance(value, list):
        return None
    out = []
    for item in value:
        if isinstance(item, str):
            try:
                item = json.loads(item)
            except ValueError:
                pass
        out.append(item)
    return out


def _omp_normalize_active(items):
    first_doing = None
    for idx, item in enumerate(items):
        if item["state"] == "doing":
            if first_doing is None:
                first_doing = idx
            else:
                item["state"] = "pending"
    if first_doing is None:
        for item in items:
            if item["state"] == "pending":
                item["state"] = "doing"
                break


def _omp_task_list(value):
    if isinstance(value, str):
        return [value] if value.strip() else []
    if isinstance(value, list):
        return [t for t in value if isinstance(t, str) and t.strip()]
    return []


def _omp_matches(item_text, targets):
    stripped = {t.strip() for t in targets}
    return item_text in targets or item_text.strip() in stripped


def _apply_pi(state, inp, seq):
    action = inp.get("action")
    tasks_raw = _decode_json_list(inp.get("tasks")) if "tasks" in inp else None
    if action == "create" or (action is None and isinstance(tasks_raw, list)):
        if state["active"] != "pi":
            state["pi_items"] = []
            state["pi_next_id"] = 1
            state["active"] = "pi"
        created = False
        if isinstance(tasks_raw, list):
            for spec in tasks_raw:
                if not isinstance(spec, dict):
                    continue
                text = _cap_text(spec.get("subject") or spec.get("activeForm") or spec.get("description"))
                if not text:
                    continue
                state["pi_items"].append({"id": state["pi_next_id"], "text": text, "state": "pending"})
                state["pi_next_id"] += 1
                created = True
        elif inp.get("subject") is not None:
            text = _cap_text(inp.get("subject") or inp.get("activeForm") or inp.get("description"))
            if text:
                state["pi_items"].append({"id": state["pi_next_id"], "text": text, "state": "pending"})
                state["pi_next_id"] += 1
                created = True
        if created:
            state["last_custom_seq"] = seq
        return

    if action == "update":
        tid = _parse_int(inp.get("id"))
        if tid is None:
            return
        for item in state["pi_items"]:
            if item["id"] != tid:
                continue
            changed = False
            raw_status = inp.get("status")
            if isinstance(raw_status, str) and raw_status in PI_STATUS:
                new_status = PI_STATUS[raw_status]
                if item["state"] != new_status:
                    item["state"] = new_status
                    changed = True
            if isinstance(inp.get("subject"), str):
                text = _cap_text(inp["subject"])
                if text and item["text"] != text:
                    item["text"] = text
                    changed = True
            if changed:
                state["active"] = "pi"
                state["last_custom_seq"] = seq
            return
        return

    if action == "delete":
        tid = _parse_int(inp.get("id"))
        if tid is None:
            return
        for item in state["pi_items"]:
            if item["id"] == tid and item["state"] != "deleted":
                item["state"] = "deleted"
                state["active"] = "pi"
                state["last_custom_seq"] = seq
                return
        return

    if action == "clear":
        state["pi_items"] = []
        state["pi_next_id"] = 1
        state["active"] = "pi"
        state["last_custom_seq"] = seq


def _apply_omp(state, inp, seq):
    op = inp.get("op")
    if op is None and isinstance(inp.get("list"), list):
        op = "init"

    if op == "init":
        items = []
        next_id = state["omp_next_id"]
        raw_list = inp.get("list")
        if isinstance(raw_list, list) and raw_list:
            for group in raw_list:
                if not isinstance(group, dict):
                    continue
                phase = _cap_text(group.get("phase")) or "Tasks"
                for raw in group.get("items") or []:
                    text = _cap_text(raw)
                    if text:
                        items.append({"id": next_id, "phase": phase, "text": text, "state": "pending"})
                        next_id += 1
        elif isinstance(inp.get("items"), list):
            for raw in inp["items"]:
                text = _cap_text(raw)
                if text:
                    items.append({"id": next_id, "phase": "Tasks", "text": text, "state": "pending"})
                    next_id += 1
        else:
            return
        _omp_normalize_active(items)
        state["omp_items"] = items
        state["omp_next_id"] = next_id
        state["active"] = "omp"
        state["last_custom_seq"] = seq
        return

    if op == "drop":
        state["omp_items"] = []
        state["active"] = "omp"
        state["last_custom_seq"] = seq
        return

    if op == "start":
        targets = _omp_task_list(inp.get("task"))
        if not targets:
            return
        target = targets[0]
        hit = None
        for idx, item in enumerate(state["omp_items"]):
            if _omp_matches(item["text"], [target]):
                hit = idx
                break
        if hit is None:
            return
        for idx, item in enumerate(state["omp_items"]):
            if idx == hit:
                item["state"] = "doing"
            elif item["state"] == "doing":
                item["state"] = "pending"
        state["active"] = "omp"
        state["last_custom_seq"] = seq
        return

    if op == "done":
        targets = _omp_task_list(inp.get("task"))
        if not targets:
            return
        changed = False
        for item in state["omp_items"]:
            if _omp_matches(item["text"], targets) and item["state"] != "done":
                item["state"] = "done"
                changed = True
        if changed:
            _omp_normalize_active(state["omp_items"])
            state["active"] = "omp"
            state["last_custom_seq"] = seq
        return

    if op == "rm":
        targets = _omp_task_list(inp.get("task"))
        if not targets:
            return
        kept = [item for item in state["omp_items"] if not _omp_matches(item["text"], targets)]
        if len(kept) != len(state["omp_items"]):
            _omp_normalize_active(kept)
            state["omp_items"] = kept
            state["active"] = "omp"
            state["last_custom_seq"] = seq
        return

    if op == "append":
        raw_items = inp.get("items")
        if not isinstance(raw_items, list):
            return
        texts = [_cap_text(x) for x in raw_items]
        texts = [t for t in texts if t]
        if not texts:
            return
        phase = _cap_text(inp.get("phase"))
        items = state["omp_items"]
        if not phase:
            for item in items:
                if item["state"] == "doing":
                    phase = item["phase"]
                    break
        if not phase:
            for item in items:
                if item["state"] == "pending":
                    phase = item["phase"]
                    break
        if not phase:
            phase = items[-1]["phase"] if items else "Tasks"
        insert_at = len(items)
        for idx, item in enumerate(items):
            if item["phase"] == phase:
                insert_at = idx + 1
        next_id = state["omp_next_id"]
        new_rows = []
        for text in texts:
            new_rows.append({"id": next_id, "phase": phase, "text": text, "state": "pending"})
            next_id += 1
        items[insert_at:insert_at] = new_rows
        _omp_normalize_active(items)
        state["omp_next_id"] = next_id
        state["active"] = "omp"
        state["last_custom_seq"] = seq


def _apply_custom_todo(state, inp, seq):
    if not isinstance(inp, dict):
        return
    if "action" in inp or ("tasks" in inp and "op" not in inp and "list" not in inp):
        _apply_pi(state, inp, seq)
    elif "op" in inp or "list" in inp:
        _apply_omp(state, inp, seq)


def _is_mutating_custom_todo(inp):
    if not isinstance(inp, dict):
        return False
    if "action" in inp:
        return inp.get("action") in ("create", "update", "delete", "clear")
    if "tasks" in inp and "op" not in inp and "list" not in inp:
        return True
    if "op" in inp:
        return inp.get("op") in ("init", "start", "done", "rm", "drop", "append")
    return isinstance(inp.get("list"), list)


def _process_event(state, pending, obj):
    ev = obj.get("event")
    if not isinstance(ev, dict):
        return
    state["line_seq"] += 1
    raw_seq = obj.get("seq")
    seq = raw_seq if isinstance(raw_seq, int) and not isinstance(raw_seq, bool) else state["line_seq"]
    ev_type = ev.get("type")

    if ev_type == "toolCall":
        call = ev.get("call")
        if not isinstance(call, dict):
            return
        kind = call.get("kind")
        if kind == "todo":
            state["last_native_seq"] = max(state["last_native_seq"], seq)
            return
        if kind == "unknown" and call.get("name") == "todo":
            inp = call.get("input")
            if not _is_mutating_custom_todo(inp):
                return
            call_id = ev.get("id")
            if isinstance(call_id, str) and call_id:
                pending.append({"id": call_id, "seq": seq, "input": inp})
                if len(pending) > MAX_PENDING:
                    del pending[:-MAX_PENDING]
            else:
                _apply_custom_todo(state, inp, seq)
        return

    if ev_type == "toolResult":
        call_id = ev.get("id")
        if not isinstance(call_id, str) or not pending:
            return
        for idx, entry in enumerate(pending):
            if entry["id"] == call_id:
                pending.pop(idx)
                if ev.get("isError") is not True:
                    _apply_custom_todo(state, entry["input"], entry["seq"])
                return


def _build_projection(confirmed, pending):
    if pending:
        state = copy.deepcopy(confirmed)
        for entry in pending:
            _apply_custom_todo(state, entry["input"], entry["seq"])
    else:
        state = confirmed

    if state["last_custom_seq"] <= 0 or state["last_native_seq"] >= state["last_custom_seq"]:
        return {"override": False, "items": []}

    active = state["active"]
    items = []
    if active == "pi":
        for row in state["pi_items"]:
            if row["state"] == "deleted":
                continue
            items.append({"id": f"pi:{row['id']}", "text": row["text"], "state": row["state"]})
    elif active == "omp":
        for row in state["omp_items"]:
            items.append({"id": f"omp:{row['id']}", "text": row["text"], "state": row["state"]})
    else:
        return {"override": False, "items": []}

    if len(items) > MAX_ITEMS:
        items = items[-MAX_ITEMS:]
    return {"override": True, "items": items}


def _find_journal(chat_id, data_dir):
    matches = []
    for path in data_dir.glob(f"orgs/*/*/journals/{chat_id}.jsonl"):
        try:
            matches.append((path.stat().st_mtime_ns, path))
        except OSError:
            continue
    if not matches:
        return None
    matches.sort(key=lambda pair: pair[0], reverse=True)
    return matches[0][1]


def _load_cache(cache_path):
    try:
        data = json.loads(cache_path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {"version": CACHE_VERSION, "chats": {}}
    if not isinstance(data, dict) or data.get("version") != CACHE_VERSION or not isinstance(data.get("chats"), dict):
        return {"version": CACHE_VERSION, "chats": {}}
    return data


def _save_cache(cache_path, cache):
    chats = cache["chats"]
    if len(chats) > MAX_CACHED_CHATS:
        keep = sorted(chats.items(), key=lambda kv: kv[1].get("seen_at", 0), reverse=True)[:MAX_CACHED_CHATS]
        cache["chats"] = dict(keep)
    try:
        cache_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        tmp = cache_path.with_suffix(".tmp")
        tmp.write_text(json.dumps(cache, ensure_ascii=False), encoding="utf-8")
        os.chmod(tmp, 0o600)
        tmp.replace(cache_path)
    except OSError:
        pass


def _update_chat(entry, path, now):
    try:
        st = path.stat()
    except OSError:
        return None, False

    if (
        isinstance(entry, dict)
        and entry.get("path") == str(path)
        and entry.get("inode") == st.st_ino
        and entry.get("size") == st.st_size
        and entry.get("mtime_ns") == st.st_mtime_ns
        and isinstance(entry.get("state"), dict)
        and isinstance(entry.get("pending"), list)
    ):
        entry["seen_at"] = now
        return entry, False

    reset = (
        not isinstance(entry, dict)
        or entry.get("path") != str(path)
        or entry.get("inode") != st.st_ino
        or not isinstance(entry.get("offset"), int)
        or st.st_size < entry["offset"]
        or not isinstance(entry.get("state"), dict)
        or not isinstance(entry.get("pending"), list)
    )
    if reset:
        state = _empty_state()
        pending = []
        offset = 0
    else:
        state = entry["state"]
        pending = entry["pending"]
        offset = entry["offset"]

    try:
        with path.open("rb") as fh:
            fh.seek(offset)
            while True:
                line_start = fh.tell()
                raw = fh.readline()
                if not raw:
                    break
                if not raw.endswith(b"\n"):
                    fh.seek(line_start)
                    break
                offset = fh.tell()
                if b'"toolCall"' not in raw and b'"toolResult"' not in raw:
                    continue
                try:
                    obj = json.loads(raw.decode("utf-8", errors="replace"))
                except ValueError:
                    continue
                if isinstance(obj, dict):
                    _process_event(state, pending, obj)
    except OSError:
        return None, False

    updated = {
        "path": str(path),
        "inode": st.st_ino,
        "size": st.st_size,
        "mtime_ns": st.st_mtime_ns,
        "offset": offset,
        "seen_at": now,
        "state": state,
        "pending": pending,
    }
    return updated, True


def read_todos(chat_ids, data_dir=None, cache_path=None):
    data_dir = Path(os.environ.get("ZERON_DATA_DIR", str(Path.home() / ".zeron"))) if data_dir is None else Path(data_dir)
    cache_path = CACHE_FILE if cache_path is None else Path(cache_path)
    if not isinstance(chat_ids, list):
        return {"chats": {}}

    ids = []
    seen = set()
    for raw in chat_ids:
        if isinstance(raw, str) and UUID.fullmatch(raw) and raw not in seen:
            seen.add(raw)
            ids.append(raw)
            if len(ids) >= MAX_CHATS_PER_CALL:
                break
    if not ids:
        return {"chats": {}}

    cache = _load_cache(cache_path)
    dirty = False
    now = int(time.time())
    out = {}
    for chat_id in ids:
        path = _find_journal(chat_id, data_dir)
        if path is None:
            continue
        entry, changed = _update_chat(cache["chats"].get(chat_id), path, now)
        if entry is None:
            continue
        cache["chats"][chat_id] = entry
        if changed:
            dirty = True
        proj = _build_projection(entry["state"], entry["pending"])
        if proj["override"]:
            out[chat_id] = proj

    if dirty:
        _save_cache(cache_path, cache)
    return {"chats": out}
