#!/usr/bin/env python3
"""Scan skills inside a project and count their usage across local session transcripts."""

from __future__ import annotations

import argparse
from datetime import datetime
from functools import lru_cache
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import time
from typing import Any, Dict, Iterable, List, Optional, Set, Tuple

CACHE_VERSION = 1
MAX_CACHE_ENTRIES = 5000
MAX_DESCRIPTION_LEN = 200
MAX_SYMLINK_HOPS = 8
MAX_READ_BYTES = 512 * 1024

SKILL_CANDIDATE_DIRS = (
    ".agents/skills",
    ".claude/skills",
    ".pi/skills",
    ".pi/agent/skills",
    ".codex/skills",
    "skills",
)

FALLBACK_IGNORE_DIRS = frozenset({
    "node_modules",
    "target",
    "dist",
    "build",
    ".git",
    ".tmp",
    ".venv",
    "venv",
    "__pycache__",
})

SKILL_URI_RE = re.compile(r"^skill://([^/:?#]+)(?:/SKILL\.md)?(?=$|:)")
OMP_USER_RE = re.compile(r"\[Skill directory: ([^\]\n]+)\]")
PI_SKILL_TAG_RE = re.compile(r'<skill\s+[^>]*location="([^"]+)/SKILL\.md"')
CLAUDE_BASE_RE = re.compile(r'Base directory for this skill: ([^\n"\\]+)')
SKILL_MD_RE = re.compile(
    r'((?:~|/|\.{0,2}/?)[^\s"\'`;|&<>()]*?/skills/[A-Za-z0-9_.:-]+)/SKILL\.md'
)

HARNESS_LABELS = {
    "pi": "Pi",
    "omp": "OMP",
    "acp.own.omp": "OMP",
    "claude": "Claude",
    "claude-code": "Claude",
    "codex": "Codex",
    "antigravity": "Antigravity",
    "opencode": "OpenCode",
    "cursor": "Cursor",
    "grok": "Grok",
}


def normalize_harness(raw: str) -> str:
    key = (raw or "").strip().lower()
    if not key:
        return ""
    if key in HARNESS_LABELS:
        return HARNESS_LABELS[key]
    return key.capitalize()


@lru_cache(maxsize=8192)
def realpath_cached(path: str) -> str:
    return os.path.realpath(path)


@lru_cache(maxsize=4096)
def git_common_dir(path: str) -> Optional[str]:
    if not path:
        return None
    cur = os.path.abspath(os.path.expanduser(path))
    if not os.path.exists(cur):
        parent = os.path.dirname(cur)
        if not parent or parent == cur or not os.path.exists(parent):
            return None
        cur = parent
    elif os.path.isfile(cur):
        cur = os.path.dirname(cur)

    while True:
        dot_git = os.path.join(cur, ".git")
        if os.path.isdir(dot_git):
            return realpath_cached(dot_git)
        if os.path.isfile(dot_git):
            try:
                with open(dot_git, "r", encoding="utf-8", errors="replace") as fh:
                    first = fh.readline().strip()
                if first.startswith("gitdir:"):
                    raw_gitdir = first[len("gitdir:"):].strip()
                    gitdir = (
                        raw_gitdir
                        if os.path.isabs(raw_gitdir)
                        else os.path.join(cur, raw_gitdir)
                    )
                    gitdir = os.path.normpath(gitdir)
                    commondir_file = os.path.join(gitdir, "commondir")
                    if os.path.isfile(commondir_file):
                        with open(commondir_file, "r", encoding="utf-8", errors="replace") as cfh:
                            raw_common = cfh.readline().strip()
                        if raw_common:
                            common = (
                                raw_common
                                if os.path.isabs(raw_common)
                                else os.path.join(gitdir, raw_common)
                            )
                            return realpath_cached(os.path.normpath(common))
                    return realpath_cached(gitdir)
            except OSError:
                return None
        parent = os.path.dirname(cur)
        if parent == cur:
            return None
        cur = parent


def find_git_worktree_root(path: str) -> Optional[str]:
    cur = os.path.abspath(os.path.expanduser(path))
    while True:
        if os.path.exists(os.path.join(cur, ".git")):
            return cur
        parent = os.path.dirname(cur)
        if parent == cur:
            return None
        cur = parent


def is_within(candidate: str, root: str) -> bool:
    if not candidate or not root:
        return False
    norm_root = root.rstrip(os.sep) or os.sep
    if norm_root == os.sep:
        return candidate.startswith(os.sep)
    return candidate == norm_root or candidate.startswith(norm_root + os.sep)


def resolve_project_root(project_path: Optional[str], cwd: Optional[str]) -> Optional[str]:
    if project_path:
        expanded = os.path.abspath(os.path.expanduser(project_path))
        if os.path.isdir(expanded):
            return expanded
    if cwd:
        expanded = os.path.abspath(os.path.expanduser(cwd))
        if os.path.isdir(expanded):
            git_root = find_git_worktree_root(expanded)
            return git_root or expanded
    return None


def cwd_matches_project(
    candidate_cwd: str,
    project_root_real: str,
    project_git_common: Optional[str],
) -> bool:
    if not candidate_cwd:
        return False
    cand = os.path.expanduser(candidate_cwd)
    cand_real = realpath_cached(cand)
    if is_within(cand_real, project_root_real):
        return True
    if project_git_common:
        cand_common = git_common_dir(cand)
        if cand_common and cand_common == project_git_common:
            return True
    return False


def resolve_path(raw_path: str, base_cwd: str) -> str:
    expanded = os.path.expanduser(raw_path.strip())
    if os.path.isabs(expanded):
        return os.path.normpath(expanded)
    if base_cwd:
        return os.path.normpath(os.path.join(os.path.expanduser(base_cwd), expanded))
    return os.path.abspath(expanded)


def _strip_quotes(value: str) -> str:
    s = value.strip()
    if len(s) >= 2 and s[0] == s[-1] and s[0] in ('"', "'"):
        return s[1:-1].strip()
    return s


def parse_frontmatter(skill_md_path: str, fallback_name: str) -> Tuple[str, str]:
    lines: List[str] = []
    try:
        with open(skill_md_path, "r", encoding="utf-8", errors="replace") as fh:
            for _ in range(60):
                line = fh.readline()
                if not line:
                    break
                lines.append(line)
    except OSError:
        return fallback_name, ""

    if not lines or lines[0].strip() != "---":
        return fallback_name, ""

    fm_lines: List[str] = []
    for line in lines[1:]:
        if line.strip() == "---":
            break
        fm_lines.append(line.rstrip("\r\n"))

    name = ""
    description = ""
    i = 0
    while i < len(fm_lines):
        raw = fm_lines[i]
        m = re.match(r"^([A-Za-z0-9_-]+):\s*(.*)$", raw)
        if not m:
            i += 1
            continue
        key = m.group(1).lower()
        val = m.group(2).strip()
        if val in (">", ">-", "|", "|-", ">+", "|+"):
            collected: List[str] = []
            j = i + 1
            while j < len(fm_lines):
                nxt = fm_lines[j]
                if nxt.startswith((" ", "\t")):
                    collected.append(nxt.strip())
                    j += 1
                elif nxt.strip() == "":
                    j += 1
                else:
                    break
            val = " ".join(part for part in collected if part)
            i = j
        else:
            val = _strip_quotes(val)
            i += 1
        if key == "name" and not name:
            name = val
        elif key == "description" and not description:
            description = val

    name = re.sub(r"\s+", " ", name).strip() or fallback_name
    description = re.sub(r"\s+", " ", description).strip()
    if len(description) > MAX_DESCRIPTION_LEN:
        description = description[: MAX_DESCRIPTION_LEN - 1].rstrip() + "…"
    return name, description


def discover_skills(project_root: str) -> Tuple[List[Dict[str, Any]], Dict[str, str], Dict[str, str], Dict[str, str]]:
    skills_by_id: Dict[str, Dict[str, Any]] = {}
    by_logical_dir: Dict[str, str] = {}
    by_real_dir: Dict[str, str] = {}
    by_name: Dict[str, str] = {}

    def register_entry(entry_path: str, entry_name: str) -> None:
        skill_md = os.path.join(entry_path, "SKILL.md")
        if not os.path.isfile(skill_md):
            return
        norm_dir = os.path.normpath(os.path.abspath(entry_path))
        real_dir = realpath_cached(norm_dir)

        if real_dir in by_real_dir:
            existing_id = by_real_dir[real_dir]
            by_logical_dir.setdefault(norm_dir, existing_id)
            skills_by_id[existing_id]["logical_dirs"].add(norm_dir)
            return

        if entry_name in skills_by_id:
            by_logical_dir.setdefault(norm_dir, entry_name)
            skills_by_id[entry_name]["logical_dirs"].add(norm_dir)
            return

        fm_name, description = parse_frontmatter(skill_md, entry_name)
        rel_path = os.path.relpath(skill_md, project_root)
        skills_by_id[entry_name] = {
            "id": entry_name,
            "name": fm_name,
            "description": description,
            "rel_path": rel_path,
            "logical_dirs": {norm_dir},
            "real_dir": real_dir,
        }
        by_logical_dir[norm_dir] = entry_name
        by_real_dir[real_dir] = entry_name
        by_name.setdefault(entry_name.lower(), entry_name)
        by_name.setdefault(fm_name.lower(), entry_name)

    for rel_dir in SKILL_CANDIDATE_DIRS:
        cand = os.path.join(project_root, rel_dir)
        if not os.path.isdir(cand):
            continue
        try:
            entries = sorted(os.scandir(cand), key=lambda e: e.name)
        except OSError:
            continue
        for entry in entries:
            if entry.name.startswith("."):
                continue
            try:
                if not entry.is_dir(follow_symlinks=True):
                    continue
            except OSError:
                continue
            register_entry(entry.path, entry.name)

    if not skills_by_id:
        try:
            entries = sorted(os.scandir(project_root), key=lambda e: e.name)
        except OSError:
            entries = []
        for entry in entries:
            if entry.name.startswith(".") or entry.name in FALLBACK_IGNORE_DIRS:
                continue
            try:
                if not entry.is_dir(follow_symlinks=True):
                    continue
            except OSError:
                continue
            register_entry(entry.path, entry.name)

    return list(skills_by_id.values()), by_logical_dir, by_real_dir, by_name


def match_skill_dir(
    raw_dir: str,
    event_cwd: str,
    tmp_real: str,
    tmp_logical: str,
    by_logical_dir: Dict[str, str],
    by_real_dir: Dict[str, str],
) -> Optional[str]:
    if not raw_dir:
        return None
    cur = resolve_path(raw_dir, event_cwd)
    if is_within(cur, tmp_logical):
        return None

    for _ in range(MAX_SYMLINK_HOPS):
        if cur in by_logical_dir:
            return by_logical_dir[cur]
        parent = os.path.dirname(cur)
        base = os.path.basename(cur)
        if parent and base:
            parent_real = realpath_cached(parent)
            if is_within(parent_real, tmp_real):
                return None
            via_parent = os.path.normpath(os.path.join(parent_real, base))
            if via_parent in by_logical_dir:
                return by_logical_dir[via_parent]
        if os.path.islink(cur):
            try:
                target = os.readlink(cur)
            except OSError:
                break
            cur = os.path.normpath(
                target if os.path.isabs(target) else os.path.join(parent, target)
            )
            if is_within(cur, tmp_logical):
                return None
        else:
            break

    real = realpath_cached(cur)
    if is_within(real, tmp_real):
        return None
    return by_real_dir.get(real)


def ts_of(value: Any) -> int:
    if value is None:
        return 0
    if isinstance(value, (int, float)):
        num = float(value)
        if num <= 0:
            return 0
        if num > 1e11:
            num /= 1000.0
        return int(num)
    if isinstance(value, str):
        s = value.strip()
        if not s:
            return 0
        if s.endswith("Z"):
            s = s[:-1] + "+00:00"
        try:
            return int(datetime.fromisoformat(s).timestamp())
        except ValueError:
            # Handle fractional seconds > 6 digits or minor formatting quirks.
            trimmed = re.sub(r"(\.\d{6})\d+", r"\1", s)
            try:
                return int(datetime.fromisoformat(trimmed).timestamp())
            except ValueError:
                return 0
    return 0


def cache_file_path() -> Path:
    xdg = os.environ.get("XDG_STATE_HOME")
    base = Path(xdg) if xdg else Path.home() / ".local" / "state"
    return base / "zeron-project-skills" / f"cache-v{CACHE_VERSION}.json"


def load_cache() -> Dict[str, Any]:
    path = cache_file_path()
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
        if isinstance(data, dict) and data.get("version") == CACHE_VERSION and isinstance(data.get("files"), dict):
            return data
    except (OSError, ValueError):
        pass
    return {"version": CACHE_VERSION, "files": {}}


def save_cache(cache: Dict[str, Any]) -> None:
    files: Dict[str, Any] = cache["files"]
    if len(files) > MAX_CACHE_ENTRIES:
        stale = [p for p in files if not os.path.exists(p)]
        for p in stale:
            files.pop(p, None)

    path = cache_file_path()
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        fd, tmp_name = tempfile.mkstemp(prefix=".cache-", suffix=".tmp", dir=str(path.parent))
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(json.dumps(cache, separators=(",", ":"), ensure_ascii=False))
            os.replace(tmp_name, path)
        except Exception:
            try:
                os.unlink(tmp_name)
            except OSError:
                pass
            raise
    except OSError:
        pass


def _extract_text_blocks(content: Any) -> Iterable[str]:
    if isinstance(content, str):
        yield content
    elif isinstance(content, list):
        for item in content:
            if isinstance(item, dict) and item.get("type") == "text":
                txt = item.get("text")
                if isinstance(txt, str):
                    yield txt


def parse_pi_or_omp_header(filepath: str) -> Tuple[List[str], List[str]]:
    cwds: List[str] = []
    sids: List[str] = []
    try:
        with open(filepath, "r", encoding="utf-8", errors="replace") as fh:
            for _ in range(5):
                line = fh.readline()
                if not line:
                    break
                if '"session"' not in line:
                    continue
                obj = json.loads(line)
                if isinstance(obj, dict) and obj.get("type") == "session":
                    cwd = obj.get("cwd")
                    sid = obj.get("id")
                    if isinstance(cwd, str) and cwd:
                        cwds.append(cwd)
                    if isinstance(sid, str) and sid:
                        sids.append(sid)
                    break
    except (OSError, ValueError):
        pass
    return cwds, sids


def parse_pi_or_omp_full(filepath: str, source: str, file_mtime: int) -> Dict[str, Any]:
    cwd = ""
    sid = ""
    cwds: Set[str] = set()
    sids: Set[str] = set()
    pending: Dict[str, Tuple[str, str, int]] = {}
    events: List[Dict[str, Any]] = []
    harness = "Pi" if source == "pi" else "OMP"

    try:
        with open(filepath, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                if not line.strip():
                    continue
                try:
                    obj = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(obj, dict):
                    continue
                ltype = obj.get("type")
                if ltype == "session":
                    c = obj.get("cwd")
                    s = obj.get("id")
                    if isinstance(c, str) and c:
                        cwd = c
                        cwds.add(c)
                    if isinstance(s, str) and s:
                        sid = s
                        sids.add(s)
                    continue
                if ltype != "message":
                    continue
                msg = obj.get("message")
                if not isinstance(msg, dict):
                    continue
                role = msg.get("role")
                ev_ts = ts_of(obj.get("timestamp") or msg.get("timestamp")) or file_mtime
                content = msg.get("content")

                if role == "assistant" and isinstance(content, list):
                    for item in content:
                        if not isinstance(item, dict) or item.get("type") != "toolCall":
                            continue
                        if item.get("name") != "read":
                            continue
                        tid = item.get("id")
                        args = item.get("arguments")
                        if not isinstance(tid, str) or not isinstance(args, dict):
                            continue
                        raw_path = args.get("path")
                        if not isinstance(raw_path, str) or not raw_path:
                            continue
                        m = SKILL_URI_RE.match(raw_path.strip())
                        if m:
                            pending[tid] = ("", m.group(1), ev_ts)
                        elif raw_path.endswith("/SKILL.md") or raw_path == "SKILL.md":
                            resolved = resolve_path(raw_path, cwd)
                            pending[tid] = (os.path.dirname(resolved), "", ev_ts)
                elif role == "toolResult":
                    tid = msg.get("toolCallId")
                    if isinstance(tid, str) and tid in pending:
                        sdir, sname, call_ts = pending.pop(tid)
                        if msg.get("isError"):
                            continue
                        details = msg.get("details")
                        if isinstance(details, dict):
                            rp = details.get("resolvedPath")
                            if isinstance(rp, str) and rp:
                                sdir = os.path.dirname(rp) if rp.endswith("/SKILL.md") else rp
                                sname = ""
                        events.append({
                            "c": cwd,
                            "s": sid,
                            "h": harness,
                            "t": ev_ts or call_ts,
                            "d": sdir,
                            "n": sname,
                        })
                elif role == "user":
                    for txt in _extract_text_blocks(content):
                        if "[Skill directory:" in txt:
                            for m in OMP_USER_RE.finditer(txt):
                                events.append({
                                    "c": cwd,
                                    "s": sid,
                                    "h": harness,
                                    "t": ev_ts,
                                    "d": m.group(1).strip(),
                                    "n": "",
                                })
                        if "<skill " in txt and "SKILL.md" in txt:
                            for m in PI_SKILL_TAG_RE.finditer(txt):
                                events.append({
                                    "c": cwd,
                                    "s": sid,
                                    "h": harness,
                                    "t": ev_ts,
                                    "d": m.group(1).strip(),
                                    "n": "",
                                })
    except OSError:
        pass

    return {
        "cwds": sorted(cwds),
        "session_ids": sorted(sids),
        "parsed": True,
        "events": events,
    }


def parse_claude_header(filepath: str) -> Tuple[List[str], List[str]]:
    cwds: List[str] = []
    sids: List[str] = []
    try:
        with open(filepath, "r", encoding="utf-8", errors="replace") as fh:
            for _ in range(25):
                line = fh.readline()
                if not line:
                    break
                if '"cwd"' not in line:
                    continue
                try:
                    obj = json.loads(line)
                except ValueError:
                    continue
                if isinstance(obj, dict):
                    c = obj.get("cwd")
                    s = obj.get("sessionId")
                    if isinstance(c, str) and c:
                        cwds.append(c)
                        if isinstance(s, str) and s:
                            sids.append(s)
                        break
    except OSError:
        pass
    return cwds, sids


def parse_claude_full(filepath: str, file_mtime: int) -> Dict[str, Any]:
    cwd = ""
    sid = ""
    cwds: Set[str] = set()
    sids: Set[str] = set()
    pending: Dict[str, Tuple[str, int]] = {}
    events: List[Dict[str, Any]] = []

    try:
        with open(filepath, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                if not line.strip():
                    continue
                try:
                    obj = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(obj, dict):
                    continue
                c = obj.get("cwd")
                if isinstance(c, str) and c:
                    cwd = c
                    cwds.add(c)
                s = obj.get("sessionId")
                if isinstance(s, str) and s:
                    sid = s
                    sids.add(s)

                ltype = obj.get("type")
                if ltype not in ("assistant", "user"):
                    continue
                msg = obj.get("message")
                if not isinstance(msg, dict):
                    continue
                content = msg.get("content")
                ev_ts = ts_of(obj.get("timestamp")) or file_mtime

                if ltype == "assistant" and isinstance(content, list):
                    for item in content:
                        if not isinstance(item, dict) or item.get("type") != "tool_use":
                            continue
                        if item.get("name") != "Read":
                            continue
                        tid = item.get("id")
                        inp = item.get("input")
                        if not isinstance(tid, str) or not isinstance(inp, dict):
                            continue
                        fp = inp.get("file_path")
                        if isinstance(fp, str) and (fp.endswith("/SKILL.md") or fp == "SKILL.md"):
                            resolved = resolve_path(fp, cwd)
                            pending[tid] = (os.path.dirname(resolved), ev_ts)
                elif ltype == "user":
                    if isinstance(content, str):
                        if "Base directory for this skill:" in content:
                            for m in CLAUDE_BASE_RE.finditer(content):
                                events.append({
                                    "c": cwd,
                                    "s": sid,
                                    "h": "Claude",
                                    "t": ev_ts,
                                    "d": m.group(1).strip(),
                                    "n": "",
                                })
                    elif isinstance(content, list):
                        for item in content:
                            if not isinstance(item, dict):
                                continue
                            itype = item.get("type")
                            if itype == "text":
                                txt = item.get("text")
                                if isinstance(txt, str) and "Base directory for this skill:" in txt:
                                    for m in CLAUDE_BASE_RE.finditer(txt):
                                        events.append({
                                            "c": cwd,
                                            "s": sid,
                                            "h": "Claude",
                                            "t": ev_ts,
                                            "d": m.group(1).strip(),
                                            "n": "",
                                        })
                            elif itype == "tool_result":
                                tid = item.get("tool_use_id")
                                if isinstance(tid, str) and tid in pending:
                                    sdir, call_ts = pending.pop(tid)
                                    if not item.get("is_error"):
                                        events.append({
                                            "c": cwd,
                                            "s": sid,
                                            "h": "Claude",
                                            "t": ev_ts or call_ts,
                                            "d": sdir,
                                            "n": "",
                                        })
    except OSError:
        pass

    return {
        "cwds": sorted(cwds),
        "session_ids": sorted(sids),
        "parsed": True,
        "events": events,
    }


def parse_codex_header(filepath: str) -> Tuple[List[str], List[str]]:
    cwds: List[str] = []
    sids: List[str] = []
    try:
        with open(filepath, "r", encoding="utf-8", errors="replace") as fh:
            for _ in range(5):
                line = fh.readline()
                if not line:
                    break
                if '"session_meta"' not in line:
                    continue
                obj = json.loads(line)
                if isinstance(obj, dict) and obj.get("type") == "session_meta":
                    payload = obj.get("payload")
                    if isinstance(payload, dict):
                        c = payload.get("cwd")
                        s = payload.get("id")
                        if isinstance(c, str) and c:
                            cwds.append(c)
                        if isinstance(s, str) and s:
                            sids.append(s)
                    break
    except (OSError, ValueError):
        pass
    return cwds, sids


def parse_codex_full(filepath: str, file_mtime: int) -> Dict[str, Any]:
    cwd = ""
    sid = ""
    cwds: Set[str] = set()
    sids: Set[str] = set()
    events: List[Dict[str, Any]] = []

    try:
        with open(filepath, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                is_meta = '"session_meta"' in line
                if not is_meta and "SKILL.md" not in line:
                    continue
                try:
                    obj = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(obj, dict):
                    continue
                ltype = obj.get("type")
                payload = obj.get("payload")
                if not isinstance(payload, dict):
                    continue
                if ltype == "session_meta":
                    c = payload.get("cwd")
                    s = payload.get("id")
                    if isinstance(c, str) and c:
                        cwd = c
                        cwds.add(c)
                    if isinstance(s, str) and s:
                        sid = s
                        sids.add(s)
                    continue
                if ltype != "response_item":
                    continue
                ptype = payload.get("type")
                if ptype not in ("function_call", "custom_tool_call", "local_shell_call"):
                    continue
                if payload.get("name") == "apply_patch":
                    continue
                raw_parts: List[str] = []
                for field in ("arguments", "input", "action"):
                    val = payload.get(field)
                    if isinstance(val, str):
                        raw_parts.append(val)
                    elif isinstance(val, (dict, list)):
                        raw_parts.append(json.dumps(val, ensure_ascii=False))
                raw_text = "\n".join(raw_parts)
                if not raw_text or "SKILL.md" not in raw_text:
                    continue
                if "apply_patch" in raw_text or "*** Update File" in raw_text:
                    continue
                unescaped = raw_text.replace("\\/", "/")
                ev_ts = ts_of(obj.get("timestamp")) or file_mtime
                for m in SKILL_MD_RE.finditer(unescaped):
                    events.append({
                        "c": cwd,
                        "s": sid,
                        "h": "Codex",
                        "t": ev_ts,
                        "d": resolve_path(m.group(1), cwd),
                        "n": "",
                    })
    except OSError:
        pass

    return {
        "cwds": sorted(cwds),
        "session_ids": sorted(sids),
        "parsed": True,
        "events": events,
    }


def parse_zeron_header(filepath: str) -> Tuple[List[str], List[str]]:
    cwds: List[str] = []
    sids: List[str] = []
    seen_cwds: Set[str] = set()
    seen_sids: Set[str] = set()
    try:
        with open(filepath, "r", encoding="utf-8", errors="replace") as fh:
            for _ in range(15):
                line = fh.readline()
                if not line:
                    break
                if '"sessionStarted"' not in line:
                    continue
                try:
                    obj = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(obj, dict):
                    continue
                ev = obj.get("event")
                if not isinstance(ev, dict) or ev.get("type") != "sessionStarted":
                    continue
                c = ev.get("cwd")
                s = ev.get("sessionId")
                if isinstance(c, str) and c and c not in seen_cwds:
                    seen_cwds.add(c)
                    cwds.append(c)
                if isinstance(s, str) and s and s not in seen_sids:
                    seen_sids.add(s)
                    sids.append(s)
    except OSError:
        pass
    return cwds, sids


def parse_zeron_full(filepath: str, file_mtime: int) -> Dict[str, Any]:
    cur_cwd = ""
    cur_sid = ""
    cur_harness = ""
    cwds: Set[str] = set()
    sids: Set[str] = set()
    pending: Dict[str, Tuple[List[Tuple[str, str]], str, str, str]] = {}
    counted_ids: Set[str] = set()
    events: List[Dict[str, Any]] = []

    try:
        with open(filepath, "r", encoding="utf-8", errors="replace") as fh:
            for line in fh:
                if (
                    '"sessionStarted"' not in line
                    and '"toolCall"' not in line
                    and '"toolResult"' not in line
                ):
                    continue
                try:
                    obj = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(obj, dict):
                    continue
                ev = obj.get("event")
                if not isinstance(ev, dict):
                    continue
                etype = ev.get("type")
                if etype == "sessionStarted":
                    c = ev.get("cwd")
                    s = ev.get("sessionId")
                    h = ev.get("harness")
                    if isinstance(c, str) and c:
                        cur_cwd = c
                        cwds.add(c)
                    if isinstance(s, str) and s:
                        cur_sid = s
                        sids.add(s)
                    if isinstance(h, str) and h:
                        cur_harness = normalize_harness(h)
                elif etype == "toolCall":
                    cid = ev.get("id")
                    if not isinstance(cid, str) or not cid or cid in pending or cid in counted_ids:
                        continue
                    call = ev.get("call")
                    if not isinstance(call, dict):
                        continue
                    kind = call.get("kind")
                    items: List[Tuple[str, str]] = []
                    if kind == "readFile":
                        raw_path = call.get("path")
                        if isinstance(raw_path, str) and raw_path:
                            m = SKILL_URI_RE.match(raw_path.strip())
                            if m:
                                items.append(("", m.group(1)))
                            elif raw_path.endswith("/SKILL.md") or raw_path == "SKILL.md":
                                resolved = resolve_path(raw_path, cur_cwd)
                                items.append((os.path.dirname(resolved), ""))
                    elif kind == "unknown" and call.get("name") == "Skill":
                        inp = call.get("input")
                        if isinstance(inp, dict):
                            sname = inp.get("skill")
                            if isinstance(sname, str) and sname.strip():
                                items.append(("", sname.strip()))
                    elif kind == "exec":
                        cmd = call.get("command")
                        if (
                            isinstance(cmd, str)
                            and "SKILL.md" in cmd
                            and "apply_patch" not in cmd
                            and "*** Update File" not in cmd
                        ):
                            unescaped = cmd.replace("\\/", "/")
                            for m in SKILL_MD_RE.finditer(unescaped):
                                items.append((resolve_path(m.group(1), cur_cwd), ""))
                    if items:
                        pending[cid] = (items, cur_cwd, cur_sid, cur_harness)
                elif etype == "toolResult":
                    cid = ev.get("id")
                    if isinstance(cid, str) and cid in pending:
                        items, ev_cwd, ev_sid, ev_harness = pending.pop(cid)
                        if not ev.get("isError") and cid not in counted_ids:
                            counted_ids.add(cid)
                            for sdir, sname in items:
                                events.append({
                                    "c": ev_cwd,
                                    "s": ev_sid,
                                    "h": ev_harness,
                                    "t": file_mtime,
                                    "d": sdir,
                                    "n": sname,
                                })
    except OSError:
        pass

    return {
        "cwds": sorted(cwds),
        "session_ids": sorted(sids),
        "parsed": True,
        "events": events,
    }


def _stat_info(filepath: str) -> Optional[Tuple[int, int, int]]:
    try:
        st = os.stat(filepath)
        return st.st_mtime_ns, st.st_size, int(st.st_mtime)
    except OSError:
        return None


def _get_or_update_entry(
    filepath: str,
    source: str,
    cache_files: Dict[str, Any],
    project_root_real: str,
    project_git_common: Optional[str],
    header_fn: Any,
    full_fn: Any,
    use_cache: bool,
) -> Tuple[Optional[Dict[str, Any]], bool]:
    info = _stat_info(filepath)
    if info is None:
        return None, False
    mtime_ns, size, mtime_s = info
    dirty = False

    cached = cache_files.get(filepath) if use_cache else None
    if (
        isinstance(cached, dict)
        and cached.get("mtime_ns") == mtime_ns
        and cached.get("size") == size
        and cached.get("source") == source
    ):
        cwds = cached.get("cwds") or []
        matches = any(cwd_matches_project(c, project_root_real, project_git_common) for c in cwds)
        if not matches:
            return cached, False
        if cached.get("parsed"):
            return cached, False
    else:
        cwds, sids = header_fn(filepath)
        cached = {
            "mtime_ns": mtime_ns,
            "size": size,
            "source": source,
            "cwds": cwds,
            "session_ids": sids,
            "parsed": False,
            "events": [],
        }
        cache_files[filepath] = cached
        dirty = True
        if not any(cwd_matches_project(c, project_root_real, project_git_common) for c in cwds):
            return cached, dirty

    parsed_data = full_fn(filepath, mtime_s)
    cached.update(parsed_data)
    cached["mtime_ns"] = mtime_ns
    cached["size"] = size
    cached["source"] = source
    cache_files[filepath] = cached
    return cached, True


def _iter_project_dir_files(
    base_dir: Path,
    recursive_claude: bool,
    cache_files: Dict[str, Any],
    project_root_real: str,
    project_git_common: Optional[str],
    header_fn: Any,
) -> List[str]:
    if not base_dir.is_dir():
        return []
    matched_files: List[str] = []
    try:
        subdirs = sorted(os.scandir(base_dir), key=lambda e: e.name)
    except OSError:
        return []

    for sub in subdirs:
        try:
            if not sub.is_dir(follow_symlinks=True):
                continue
        except OSError:
            continue

        direct_jsonl: List[str] = []
        try:
            for item in os.scandir(sub.path):
                if item.name.endswith(".jsonl") and item.is_file():
                    direct_jsonl.append(item.path)
        except OSError:
            continue

        dir_matches = False
        checked = 0
        for sample in direct_jsonl[:3]:
            cached = cache_files.get(sample)
            if isinstance(cached, dict) and cached.get("cwds"):
                cwds = cached["cwds"]
            else:
                cwds, _ = header_fn(sample)
            if cwds:
                checked += 1
                if any(cwd_matches_project(c, project_root_real, project_git_common) for c in cwds):
                    dir_matches = True
                    break
                if checked >= 2:
                    break

        if not dir_matches:
            continue

        matched_files.extend(direct_jsonl)
        if recursive_claude:
            try:
                for item in os.scandir(sub.path):
                    if item.is_dir(follow_symlinks=False):
                        subagents_dir = os.path.join(item.path, "subagents")
                        if os.path.isdir(subagents_dir):
                            for sa in os.scandir(subagents_dir):
                                if sa.name.endswith(".jsonl") and sa.is_file():
                                    matched_files.append(sa.path)
            except OSError:
                pass

    return matched_files


def _iter_codex_files(codex_root: Path) -> List[str]:
    if not codex_root.is_dir():
        return []
    return [str(p) for p in codex_root.rglob("rollout-*.jsonl") if p.is_file()]


def _iter_zeron_journals(zeron_orgs: Path) -> List[str]:
    if not zeron_orgs.is_dir():
        return []
    results: List[str] = []
    try:
        for org in os.scandir(zeron_orgs):
            if not org.is_dir():
                continue
            try:
                for user in os.scandir(org.path):
                    if not user.is_dir():
                        continue
                    journals = os.path.join(user.path, "journals")
                    if not os.path.isdir(journals):
                        continue
                    try:
                        for jf in os.scandir(journals):
                            if jf.name.endswith(".jsonl") and jf.is_file():
                                results.append(jf.path)
                    except OSError:
                        continue
            except OSError:
                continue
    except OSError:
        pass
    return results


def scan_project(
    project_path: Optional[str],
    cwd: Optional[str],
    use_cache: bool = True,
) -> Dict[str, Any]:
    project_root = resolve_project_root(project_path, cwd)
    if not project_root:
        raise ValueError("Projeto ou cwd não encontrado no disco")

    project_root_real = realpath_cached(project_root)
    project_git_common = git_common_dir(project_root)
    tmp_logical = os.path.normpath(os.path.join(project_root, ".tmp"))
    tmp_real = realpath_cached(tmp_logical)

    discovered, by_logical_dir, by_real_dir, by_name = discover_skills(project_root)
    stats: Dict[str, Dict[str, Any]] = {
        sk["id"]: {
            "id": sk["id"],
            "name": sk["name"],
            "description": sk["description"],
            "rel_path": sk["rel_path"],
            "uses": 0,
            "sessions": set(),
            "harnesses": set(),
            "last_ts": 0,
        }
        for sk in discovered
    }

    now = int(time.time())
    if not discovered:
        return {
            "project_root": project_root,
            "total_skills": 0,
            "used_skills": 0,
            "total_uses": 0,
            "scanned_at": now,
            "skills": [],
        }

    home = Path.home()
    cache = load_cache() if use_cache else {"version": CACHE_VERSION, "files": {}}
    cache_files: Dict[str, Any] = cache["files"]
    dirty = False

    def collect_native(
        source: str,
        files: List[str],
        header_fn: Any,
        full_fn: Any,
    ) -> Tuple[List[Tuple[str, Dict[str, Any]]], Set[str]]:
        nonlocal dirty
        matched_events: List[Tuple[str, Dict[str, Any]]] = []
        sids: Set[str] = set()
        for fp in files:
            entry, changed = _get_or_update_entry(
                fp,
                source,
                cache_files,
                project_root_real,
                project_git_common,
                header_fn,
                lambda p, m, fn=full_fn, src=source: (
                    fn(p, src, m) if src in ("pi", "omp") else fn(p, m)
                ),
                use_cache,
            )
            if changed:
                dirty = True
            if not entry:
                continue
            cwds = entry.get("cwds") or []
            if not any(cwd_matches_project(c, project_root_real, project_git_common) for c in cwds):
                continue
            for sid in entry.get("session_ids") or []:
                if sid:
                    sids.add(sid)
            for ev in entry.get("events") or []:
                matched_events.append((fp, ev))
        return matched_events, sids

    native_events: List[Tuple[str, Dict[str, Any]]] = []
    seen_native_sids: Set[str] = set()

    # 1. Pi
    pi_files = _iter_project_dir_files(
        home / ".pi" / "agent" / "sessions",
        False,
        cache_files,
        project_root_real,
        project_git_common,
        parse_pi_or_omp_header,
    )
    ev_list, sids = collect_native("pi", pi_files, parse_pi_or_omp_header, parse_pi_or_omp_full)
    native_events.extend(ev_list)
    seen_native_sids.update(sids)

    # 2. OMP
    omp_roots = [home / ".omp" / "agent" / "sessions"]
    omp_profiles = home / ".omp" / "profiles"
    if omp_profiles.is_dir():
        try:
            for prof in sorted(os.scandir(omp_profiles), key=lambda e: e.name):
                if prof.is_dir():
                    omp_roots.append(Path(prof.path) / "agent" / "sessions")
        except OSError:
            pass
    for omp_root in omp_roots:
        omp_files = _iter_project_dir_files(
            omp_root,
            False,
            cache_files,
            project_root_real,
            project_git_common,
            parse_pi_or_omp_header,
        )
        ev_list, sids = collect_native("omp", omp_files, parse_pi_or_omp_header, parse_pi_or_omp_full)
        native_events.extend(ev_list)
        seen_native_sids.update(sids)

    # 3. Claude Code
    claude_files = _iter_project_dir_files(
        home / ".claude" / "projects",
        True,
        cache_files,
        project_root_real,
        project_git_common,
        parse_claude_header,
    )
    ev_list, sids = collect_native("claude", claude_files, parse_claude_header, parse_claude_full)
    native_events.extend(ev_list)
    seen_native_sids.update(sids)

    # 4. Codex
    codex_files = _iter_codex_files(home / ".codex" / "sessions")
    ev_list, sids = collect_native("codex", codex_files, parse_codex_header, parse_codex_full)
    native_events.extend(ev_list)
    seen_native_sids.update(sids)

    # 5. Zeron journals
    zeron_files = _iter_zeron_journals(home / ".zeron" / "orgs")
    zeron_events: List[Tuple[str, Dict[str, Any]]] = []
    for fp in zeron_files:
        entry, changed = _get_or_update_entry(
            fp,
            "zeron",
            cache_files,
            project_root_real,
            project_git_common,
            parse_zeron_header,
            parse_zeron_full,
            use_cache,
        )
        if changed:
            dirty = True
        if not entry:
            continue
        cwds = entry.get("cwds") or []
        if not any(cwd_matches_project(c, project_root_real, project_git_common) for c in cwds):
            continue
        for ev in entry.get("events") or []:
            zeron_events.append((fp, ev))

    if use_cache and dirty:
        save_cache(cache)

    dir_match_cache: Dict[Tuple[str, str], Optional[str]] = {}

    def apply_event(fp: str, ev: Dict[str, Any]) -> None:
        ev_cwd = ev.get("c") or ""
        if ev_cwd and not cwd_matches_project(ev_cwd, project_root_real, project_git_common):
            return
        skill_id: Optional[str] = None
        ev_dir = ev.get("d") or ""
        ev_name = ev.get("n") or ""
        if ev_dir:
            base_cwd = ev_cwd or project_root
            ckey = (ev_dir, base_cwd)
            if ckey in dir_match_cache:
                skill_id = dir_match_cache[ckey]
            else:
                skill_id = match_skill_dir(
                    ev_dir,
                    base_cwd,
                    tmp_real,
                    tmp_logical,
                    by_logical_dir,
                    by_real_dir,
                )
                dir_match_cache[ckey] = skill_id
        elif ev_name:
            norm_name = ev_name.split(":")[-1].strip().lower()
            skill_id = by_name.get(norm_name)

        if not skill_id or skill_id not in stats:
            return
        rec = stats[skill_id]
        rec["uses"] += 1
        rec["sessions"].add(ev.get("s") or fp)
        hlabel = ev.get("h") or ""
        if hlabel:
            rec["harnesses"].add(hlabel)
        ev_ts = int(ev.get("t") or 0)
        if ev_ts > rec["last_ts"]:
            rec["last_ts"] = ev_ts

    for fp, ev in native_events:
        apply_event(fp, ev)

    for fp, ev in zeron_events:
        ev_sid = ev.get("s") or ""
        if ev_sid and ev_sid in seen_native_sids:
            continue
        apply_event(fp, ev)

    out_skills: List[Dict[str, Any]] = []
    used_skills = 0
    total_uses = 0
    for rec in stats.values():
        uses = int(rec["uses"])
        sessions_count = len(rec["sessions"])
        if uses > 0:
            used_skills += 1
            total_uses += uses
        out_skills.append({
            "id": rec["id"],
            "name": rec["name"],
            "description": rec["description"],
            "rel_path": rec["rel_path"],
            "uses": uses,
            "sessions": sessions_count,
            "harnesses": sorted(rec["harnesses"]),
            "last_ts": int(rec["last_ts"]),
        })

    out_skills.sort(key=lambda s: (-s["uses"], -s["sessions"], s["name"].lower()))

    return {
        "project_root": project_root,
        "total_skills": len(out_skills),
        "used_skills": used_skills,
        "total_uses": total_uses,
        "scanned_at": now,
        "skills": out_skills,
    }


def count_project_skills(
    project_path: Optional[str],
    cwd: Optional[str],
) -> Dict[str, Any]:
    project_root = resolve_project_root(project_path, cwd)
    if not project_root:
        raise ValueError("Projeto ou cwd não encontrado no disco")

    discovered, _, _, _ = discover_skills(project_root)
    skills_out: List[Dict[str, Any]] = [
        {
            "id": sk["id"],
            "name": sk["name"],
            "description": sk["description"],
            "rel_path": sk["rel_path"],
        }
        for sk in discovered
    ]
    skills_out.sort(key=lambda s: s["name"].lower())
    return {
        "project_root": project_root,
        "total_skills": len(skills_out),
        "count_only": True,
        "skills": skills_out,
    }


def split_frontmatter(raw: str) -> str:
    if not raw.startswith(("---\n", "---\r\n")):
        return raw
    lines = raw.splitlines(keepends=True)
    for idx in range(1, len(lines)):
        if lines[idx].strip() == "---":
            body = "".join(lines[idx + 1 :])
            return body.lstrip("\r\n")
    return raw


def read_project_skill(
    project_path: Optional[str],
    cwd: Optional[str],
    skill_id: str,
) -> Dict[str, Any]:
    if not isinstance(skill_id, str) or not skill_id.strip():
        raise ValueError("skill_id obrigatório")
    wanted = skill_id.strip()

    project_root = resolve_project_root(project_path, cwd)
    if not project_root:
        raise ValueError("Projeto ou cwd não encontrado no disco")

    discovered, _, _, _ = discover_skills(project_root)
    match = next((sk for sk in discovered if sk["id"] == wanted), None)
    if match is None:
        raise ValueError("Skill não encontrada neste projeto")

    full_path = os.path.join(project_root, match["rel_path"])
    try:
        total_size = os.path.getsize(full_path)
        with open(full_path, "rb") as fh:
            data = fh.read(MAX_READ_BYTES + 1)
    except OSError as exc:
        raise ValueError(f"Não foi possível ler SKILL.md: {exc}") from exc

    truncated = len(data) > MAX_READ_BYTES
    if truncated:
        data = data[:MAX_READ_BYTES]
    raw = data.decode("utf-8", errors="replace")
    body = split_frontmatter(raw)
    line_count = 0 if not raw else raw.count("\n") + (0 if raw.endswith("\n") else 1)

    return {
        "id": match["id"],
        "name": match["name"],
        "description": match["description"],
        "rel_path": match["rel_path"],
        "raw": raw,
        "body": body,
        "lines": line_count,
        "size": total_size,
        "truncated": truncated,
    }


def main() -> int:
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--project-path", dest="project_path", default=None)
    parser.add_argument("--cwd", dest="cwd", default=None)
    parser.add_argument("--no-cache", dest="no_cache", action="store_true")
    parser.add_argument("--force", dest="force", action="store_true")
    parser.add_argument("--count-only", dest="count_only", action="store_true")
    parser.add_argument("--read", dest="read_skill_id", default=None)

    has_cli = len(sys.argv) > 1
    op = "scan"
    skill_id: Optional[str] = None
    if has_cli:
        args = parser.parse_args()
        project_path = args.project_path
        cwd = args.cwd
        use_cache = not args.no_cache
        if args.read_skill_id is not None:
            op = "read"
            skill_id = args.read_skill_id
        elif args.count_only:
            op = "count"
    else:
        raw = sys.stdin.read().strip() if not sys.stdin.isatty() else ""
        payload: Dict[str, Any] = {}
        if raw:
            try:
                decoded = json.loads(raw)
                if isinstance(decoded, dict):
                    payload = decoded
            except ValueError:
                print(json.dumps({"error": "Entrada JSON inválida"}, ensure_ascii=False))
                return 1
        project_path = payload.get("project_path") if isinstance(payload.get("project_path"), str) else None
        cwd = payload.get("cwd") if isinstance(payload.get("cwd"), str) else None
        use_cache = not bool(payload.get("no_cache"))
        raw_op = payload.get("op")
        if isinstance(raw_op, str):
            norm_op = raw_op.strip().lower()
            if norm_op == "count":
                op = "count"
            elif norm_op == "read":
                op = "read"
                raw_sid = payload.get("skill_id")
                skill_id = raw_sid if isinstance(raw_sid, str) else ""

    try:
        if op == "count":
            result = count_project_skills(project_path, cwd)
        elif op == "read":
            result = read_project_skill(project_path, cwd, skill_id or "")
        else:
            result = scan_project(project_path, cwd, use_cache=use_cache)
    except Exception as exc:
        print(json.dumps({"error": str(exc)}, ensure_ascii=False))
        return 1

    print(json.dumps(result, ensure_ascii=False, separators=(",", ":")))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
