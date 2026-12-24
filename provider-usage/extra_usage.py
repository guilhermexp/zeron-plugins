#!/usr/bin/env python3
"""Read-only usage collector for Antigravity and OpenCode Go.

Reads optional JSON options from stdin (e.g. {"force": true}) and prints:
{"disabled": [...], "usage": [...], "accounts": [...], "fetched_at": <epoch_ms>}

Never prints tokens, API keys, or secrets.
"""

from __future__ import annotations

import base64
import concurrent.futures
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

ANTIGRAVITY_QUOTA_URL = "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary"
ANTIGRAVITY_USER_AGENT = "antigravity/hub/2.9.1 darwin/arm64"
OPENCODE_GO_USAGE_URL = "https://opencode.ai/zen/go/v1/usage"
OPENCODE_USER_AGENT = "opencode/1.0"
MIN_VALID_RESET_MS = 86_400_000  # Ignore dummy 1970-01-01 timestamps


def clamp(value: float, low: float, high: float) -> float:
    return max(low, min(high, value))


def parse_iso_ms(value: Any) -> int | None:
    if isinstance(value, (int, float)):
        num = int(value)
        if num > 100_000_000_000:
            return num if num > MIN_VALID_RESET_MS else None
        if num > 86_400:
            return num * 1000
        return None
    if not isinstance(value, str):
        return None
    text = value.strip()
    if not text:
        return None
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(text)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    ms = int(dt.timestamp() * 1000)
    if ms <= MIN_VALID_RESET_MS:
        return None
    return ms


def read_disabled_harnesses() -> list[str]:
    zeron_dir = Path(os.environ.get("ZERON_DATA_DIR", str(Path.home() / ".zeron")))
    prefs_path = zeron_dir / "harness-prefs.json"
    if not prefs_path.is_file():
        return []
    try:
        data = json.loads(prefs_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return []
    disabled = data.get("disabled")
    if not isinstance(disabled, list):
        return []
    return [str(item) for item in disabled if isinstance(item, str) and item]


def find_codexbar() -> str | None:
    found = shutil.which("codexbar")
    if found:
        return found
    for candidate in ("/opt/homebrew/bin/codexbar", "/usr/local/bin/codexbar"):
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def make_window(label: str, used_percent: float, resets_at: Any) -> dict[str, Any]:
    used = round(clamp(float(used_percent), 0.0, 100.0), 4)
    remaining = round(clamp(100.0 - used, 0.0, 100.0), 4)
    win: dict[str, Any] = {
        "label": label,
        "used": used,
        "remaining": remaining,
    }
    reset_ms = parse_iso_ms(resets_at)
    if reset_ms is not None:
        win["resets_at"] = reset_ms
    return win


def fetch_antigravity_via_codexbar(now_ms: int) -> dict[str, Any] | None:
    codexbar_bin = find_codexbar()
    if not codexbar_bin:
        return None
    try:
        proc = subprocess.run(
            [codexbar_bin, "usage", "--provider", "antigravity", "--format", "json"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=18,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0 or not proc.stdout.strip():
        return None
    try:
        payload = json.loads(proc.stdout)
    except json.JSONDecodeError:
        return None
    if not isinstance(payload, list) or not payload:
        return None
    entry = payload[0]
    if not isinstance(entry, dict):
        return None
    usage = entry.get("usage")
    if not isinstance(usage, dict):
        return None

    fetched_ms = parse_iso_ms(usage.get("updatedAt")) or now_ms
    extra = usage.get("extraRateWindows")
    windows: list[dict[str, Any]] = []

    if isinstance(extra, list) and extra:
        id_map = {
            "antigravity-quota-summary-gemini-weekly": (0, "Weekly"),
            "antigravity-quota-summary-gemini-5h": (1, "5h"),
            "antigravity-quota-summary-3p-weekly": (2, "Weekly (Claude/GPT)"),
            "antigravity-quota-summary-3p-5h": (3, "5h (Claude/GPT)"),
        }
        collected: list[tuple[int, int, dict[str, Any]]] = []
        for idx, item in enumerate(extra):
            if not isinstance(item, dict):
                continue
            win_obj = item.get("window")
            if not isinstance(win_obj, dict):
                continue
            used_pct = win_obj.get("usedPercent")
            if not isinstance(used_pct, (int, float)):
                continue
            win_id = str(item.get("id") or "")
            if win_id in id_map:
                priority, label = id_map[win_id]
            else:
                priority = 10
                label = str(item.get("title") or win_id or f"Window {idx + 1}")
            collected.append((priority, idx, make_window(label, used_pct, win_obj.get("resetsAt"))))
        collected.sort(key=lambda t: (t[0], t[1]))
        windows = [t[2] for t in collected]

    if not windows:
        primary = usage.get("primary")
        if isinstance(primary, dict) and isinstance(primary.get("usedPercent"), (int, float)):
            windows.append(make_window("5h", primary["usedPercent"], primary.get("resetsAt")))
        secondary = usage.get("secondary")
        if isinstance(secondary, dict) and isinstance(secondary.get("usedPercent"), (int, float)):
            windows.append(make_window("Weekly (Claude/GPT)", secondary["usedPercent"], secondary.get("resetsAt")))

    if not windows:
        return None

    return {
        "usage": {
            "provider": "antigravity",
            "account": "antigravity-local",
            "active": True,
            "plan": None,
            "fetched_at": fetched_ms,
            "windows": windows,
        },
        "account": {
            "provider": "antigravity",
            "account": "antigravity-local",
            "active": True,
        },
    }


def fetch_antigravity_via_keychain(now_ms: int) -> dict[str, Any] | None:
    try:
        proc = subprocess.run(
            ["security", "find-generic-password", "-s", "gemini", "-a", "antigravity", "-w"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=10,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    raw = proc.stdout.strip()
    if not raw.startswith("go-keyring-base64:"):
        return None
    try:
        blob = json.loads(base64.b64decode(raw.split(":", 1)[1].strip()))
    except (ValueError, json.JSONDecodeError):
        return None
    token = blob.get("token")
    if not isinstance(token, dict):
        return None
    access_token = token.get("access_token")
    if not isinstance(access_token, str) or not access_token:
        return None

    req = urllib.request.Request(
        ANTIGRAVITY_QUOTA_URL,
        data=b"{}",
        headers={
            "User-Agent": ANTIGRAVITY_USER_AGENT,
            "Content-Type": "application/json",
            "Authorization": f"Bearer {access_token}",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=8) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        if exc.code in (401, 403):
            return {
                "usage": {
                    "provider": "antigravity",
                    "account": "antigravity-local",
                    "active": True,
                    "plan": None,
                    "fetched_at": now_ms,
                    "error": f"Sign-in required (HTTP {exc.code})",
                    "windows": [],
                },
                "account": {
                    "provider": "antigravity",
                    "account": "antigravity-local",
                    "active": True,
                },
            }
        return None
    except (OSError, urllib.error.URLError, json.JSONDecodeError):
        return None

    groups = payload.get("groups")
    if not isinstance(groups, list):
        return None

    collected: list[tuple[int, int, dict[str, Any]]] = []
    idx = 0
    for group in groups:
        if not isinstance(group, dict):
            continue
        group_name = group.get("displayName")
        buckets = group.get("buckets")
        if not isinstance(buckets, list):
            continue
        for bucket in buckets:
            if not isinstance(bucket, dict) or bucket.get("disabled") is True:
                continue
            rem_frac = bucket.get("remainingFraction")
            if not isinstance(rem_frac, (int, float)):
                continue
            bucket_id = str(bucket.get("bucketId") or "")
            window_raw = str(bucket.get("window") or "")
            low_win = window_raw.lower()
            is_gemini = bucket_id.startswith("gemini-")
            is_3p = bucket_id.startswith("3p-")
            if is_gemini and low_win == "weekly":
                priority, label = 0, "Weekly"
            elif is_gemini and low_win == "5h":
                priority, label = 1, "5h"
            elif is_3p and low_win == "weekly":
                priority, label = 2, "Weekly (Claude/GPT)"
            elif is_3p and low_win == "5h":
                priority, label = 3, "5h (Claude/GPT)"
            else:
                priority = 10
                name = group_name or bucket.get("displayName") or bucket_id
                label = f"{window_raw} ({name})" if window_raw else str(name)
            used_pct = (1.0 - float(rem_frac)) * 100.0
            collected.append((priority, idx, make_window(label, used_pct, bucket.get("resetTime"))))
            idx += 1

    if not collected:
        return None
    collected.sort(key=lambda t: (t[0], t[1]))
    return {
        "usage": {
            "provider": "antigravity",
            "account": "antigravity-local",
            "active": True,
            "plan": None,
            "fetched_at": now_ms,
            "windows": [t[2] for t in collected],
        },
        "account": {
            "provider": "antigravity",
            "account": "antigravity-local",
            "active": True,
        },
    }


def fetch_antigravity(now_ms: int) -> dict[str, Any] | None:
    return fetch_antigravity_via_codexbar(now_ms) or fetch_antigravity_via_keychain(now_ms)


def fetch_opencode_go(now_ms: int) -> dict[str, Any] | None:
    db_path = Path.home() / ".local" / "share" / "opencode" / "opencode.db"
    if not db_path.is_file():
        return None

    cred_id: str | None = None
    api_key: str | None = None
    conn: sqlite3.Connection | None = None
    try:
        conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=5.0)
        row = conn.execute(
            "SELECT id, label, value FROM credential WHERE integration_id = ? AND active = 1 LIMIT 1",
            ("opencode-go",),
        ).fetchone()
        if not row:
            return None
        cred_id = str(row[0] or "opencode-go")
        raw_val = row[2]
        if isinstance(raw_val, str) and raw_val.strip():
            parsed = json.loads(raw_val)
            if isinstance(parsed, dict):
                key_val = parsed.get("key")
                if isinstance(key_val, str) and key_val.strip():
                    api_key = key_val.strip()
    except (sqlite3.Error, json.JSONDecodeError, OSError):
        return None
    finally:
        if conn is not None:
            try:
                conn.close()
            except sqlite3.Error:
                pass

    if not api_key or not cred_id:
        return None

    account_meta = {
        "provider": "opencode",
        "account": cred_id,
        "active": True,
        "name": "OpenCode Go",
        "plan": "OpenCode Go",
    }

    req = urllib.request.Request(
        OPENCODE_GO_USAGE_URL,
        headers={
            "Authorization": f"Bearer {api_key}",
            "Accept": "application/json",
            "User-Agent": OPENCODE_USER_AGENT,
        },
        method="GET",
    )
    try:
        with urllib.request.urlopen(req, timeout=8) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        body_lower = ""
        try:
            body_lower = exc.read().decode("utf-8", errors="ignore").lower()
        except OSError:
            pass
        if exc.code in (401, 403) and "cloudflare" not in body_lower and "error 1010" not in body_lower:
            err_msg = f"Sign-in required (HTTP {exc.code})"
        else:
            err_msg = f"Usage unavailable (HTTP {exc.code})"
        return {
            "usage": {
                "provider": "opencode",
                "account": cred_id,
                "active": True,
                "plan": "OpenCode Go",
                "fetched_at": now_ms,
                "error": err_msg,
                "windows": [],
            },
            "account": account_meta,
        }
    except (OSError, urllib.error.URLError, json.JSONDecodeError):
        return {
            "usage": {
                "provider": "opencode",
                "account": cred_id,
                "active": True,
                "plan": "OpenCode Go",
                "fetched_at": now_ms,
                "error": "Usage request failed",
                "windows": [],
            },
            "account": account_meta,
        }

    usage_obj = payload.get("usage") if isinstance(payload, dict) else None
    if not isinstance(usage_obj, dict):
        return None

    windows: list[dict[str, Any]] = []
    for key, label in (("weekly", "Weekly"), ("rolling", "5h"), ("monthly", "Monthly")):
        entry = usage_obj.get(key)
        if isinstance(entry, dict) and isinstance(entry.get("percent"), (int, float)):
            windows.append(make_window(label, entry["percent"], entry.get("resetsAt")))

    if not windows:
        return None

    return {
        "usage": {
            "provider": "opencode",
            "account": cred_id,
            "active": True,
            "plan": "OpenCode Go",
            "fetched_at": now_ms,
            "windows": windows,
        },
        "account": account_meta,
    }


def find_bailian() -> str | None:
    for name in ("bailian", "bl"):
        found = shutil.which(name)
        if found:
            return found
    for candidate in (
        "/opt/homebrew/bin/bailian",
        "/opt/homebrew/bin/bl",
        "/usr/local/bin/bailian",
        "/usr/local/bin/bl",
    ):
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def first_numeric(payload: dict[str, Any], *keys: str) -> float | None:
    for key in keys:
        val = payload.get(key)
        if isinstance(val, (int, float)) and not isinstance(val, bool):
            return float(val)
    return None


def first_present(payload: dict[str, Any], *keys: str) -> Any:
    for key in keys:
        if payload.get(key) is not None:
            return payload.get(key)
    return None


def fetch_qwen_token_plan(now_ms: int) -> dict[str, Any] | None:
    if not (Path.home() / ".bailian" / "config.json").is_file():
        return None
    bailian_bin = find_bailian()
    if not bailian_bin:
        return None

    account_meta = {
        "provider": "qwen",
        "account": "bailian-token-plan",
        "active": True,
        "name": "Qwen",
        "plan": "Token Plan",
    }

    env = dict(os.environ)
    env["BAILIAN_CALLER_TYPE"] = "script"
    env["BAILIAN_CALLER_NAME"] = "antigravity"
    env["BAILIAN_SKILL_NAME"] = "bailian-cli"
    env["BAILIAN_SKILL_VERSION"] = "2.14.0"

    try:
        proc = subprocess.run(
            [bailian_bin, "usage", "token-plan", "--output", "json", "--config", "token-plan"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=12,
            env=env,
        )
    except (OSError, subprocess.SubprocessError):
        return None

    if proc.returncode != 0:
        combined = f"{proc.stderr}\n{proc.stdout}".lower()
        if any(tok in combined for tok in ("no console access token", "unauthorized", "expired", "401", "403")):
            return {
                "usage": {
                    "provider": "qwen",
                    "account": "bailian-token-plan",
                    "active": True,
                    "plan": "Token Plan",
                    "fetched_at": now_ms,
                    "error": "Sign-in required (run bailian auth login --console)",
                    "windows": [],
                },
                "account": account_meta,
            }
        return None

    stdout = proc.stdout or ""
    brace_idx = stdout.find("{")
    if brace_idx < 0:
        return None
    try:
        payload = json.loads(stdout[brace_idx:])
    except json.JSONDecodeError:
        return None
    if not isinstance(payload, dict) or payload.get("hasQuotaData") is False:
        return None

    windows: list[dict[str, Any]] = []
    specs = (
        ("Weekly", ("per1WeekPercentage", "perWeekPercentage"), ("per1WeekResetTime", "perWeekResetTime")),
        ("5h", ("per5HourPercentage", "per5HoursPercentage"), ("per5HourResetTime", "per5HoursResetTime")),
        ("Monthly", ("per1MonthPercentage", "perMonthPercentage"), ("per1MonthResetTime", "perMonthResetTime")),
    )
    for label, pct_keys, reset_keys in specs:
        pct = first_numeric(payload, *pct_keys)
        if pct is not None:
            windows.append(make_window(label, pct, first_present(payload, *reset_keys)))

    if not windows:
        return None

    return {
        "usage": {
            "provider": "qwen",
            "account": "bailian-token-plan",
            "active": True,
            "plan": "Token Plan",
            "fetched_at": now_ms,
            "windows": windows,
        },
        "account": account_meta,
    }


def main() -> int:
    try:
        raw_stdin = sys.stdin.read().strip()
        if raw_stdin:
            json.loads(raw_stdin)
    except json.JSONDecodeError:
        pass

    now_ms = int(time.time() * 1000)
    disabled = read_disabled_harnesses()
    disabled_set = set(disabled)

    usage_items: list[dict[str, Any]] = []
    account_items: list[dict[str, Any]] = []

    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        futures: list[concurrent.futures.Future[dict[str, Any] | None]] = []
        if "antigravity" not in disabled_set:
            futures.append(pool.submit(fetch_antigravity, now_ms))
        if "opencode" not in disabled_set:
            futures.append(pool.submit(fetch_opencode_go, now_ms))
        if not ({"qwen", "qwen-code", "acp.qwen-code"} & disabled_set):
            futures.append(pool.submit(fetch_qwen_token_plan, now_ms))

        for fut in futures:
            try:
                res = fut.result()
            except Exception:
                res = None
            if isinstance(res, dict):
                if isinstance(res.get("usage"), dict):
                    usage_items.append(res["usage"])
                if isinstance(res.get("account"), dict):
                    account_items.append(res["account"])

    out = {
        "disabled": disabled,
        "usage": usage_items,
        "accounts": account_items,
        "fetched_at": now_ms,
    }
    sys.stdout.write(json.dumps(out))
    sys.stdout.flush()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
