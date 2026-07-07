#!/usr/bin/env python3
"""Claude Code hook: maintains per-session traffic-light state files.

Registered for SessionStart, UserPromptSubmit, PostToolUse, Notification,
Stop and SessionEnd. Reads the hook payload from stdin and writes
~/.claude/session-status/<session_id>.json for the menu bar app.

Runs on every tool call (PostToolUse), so keep imports minimal.
"""
import json
import os
import re
import sys
import time

STATE_DIR = os.path.expanduser("~/.claude/session-status")

EVENT_STATES = {
    "SessionStart": "red",       # waiting for first prompt
    "UserPromptSubmit": "green", # working
    "PostToolUse": "green",      # working (clears yellow after a permission grant)
    "Notification": "yellow",    # blocked on user decision
    "Stop": "red",               # turn finished
}


def shell_cwd(claude_pid):
    """cwd of the shell that launched claude (claude's parent).

    The shell is blocked while claude runs, so this never changes for the
    lifetime of the session -- unlike claude's own cwd, which can drift.
    """
    import subprocess  # lazy: only needed once per session
    try:
        shell_pid = int(subprocess.check_output(
            ["ps", "-o", "ppid=", "-p", str(claude_pid)], text=True))
        if shell_pid <= 1:
            return ""
        out = subprocess.check_output(
            ["lsof", "-a", "-p", str(shell_pid), "-d", "cwd", "-Fn"], text=True)
        for line in out.splitlines():
            if line.startswith("n"):
                return line[1:]
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return ""


def latest_topic(transcript_path, fallback):
    """Last ai-title in the transcript tail.

    Claude Code sets the terminal (= Ghostty tab) title to this topic, so the
    menu bar app can select the exact tab by it. Reads only the file tail to
    stay cheap on state transitions.
    """
    if not transcript_path:
        return fallback
    topic = fallback
    try:
        with open(transcript_path, "rb") as f:
            f.seek(0, os.SEEK_END)
            f.seek(max(0, f.tell() - 262144))
            tail = f.read().decode("utf-8", "replace")
    except OSError:
        return fallback
    for line in tail.splitlines():
        if '"ai-title"' not in line:
            continue
        try:
            entry = json.loads(line)
        except ValueError:
            continue
        if entry.get("type") == "ai-title" and entry.get("aiTitle"):
            topic = entry["aiTitle"]
    return topic


def main():
    try:
        data = json.load(sys.stdin)
    except ValueError:
        return
    event = data.get("hook_event_name", "")
    # session_id becomes a filename: reject anything but a plain token
    session_id = str(data.get("session_id", ""))
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", session_id):
        return

    path = os.path.join(STATE_DIR, session_id + ".json")

    if event == "SessionEnd":
        try:
            os.unlink(path)
        except FileNotFoundError:
            pass
        return

    state = EVENT_STATES.get(event)
    if state is None:
        return

    prev = {}
    try:
        with open(path) as f:
            prev = json.load(f)
    except (OSError, ValueError):
        pass
    prev_state = prev.get("state")
    # Notification also fires for idle reminders at the prompt; only treat it
    # as "blocked" when a turn is actually in progress.
    if event == "Notification" and prev_state != "green":
        return
    # Same state: keep the file untouched so time-in-state stays accurate.
    if state == prev_state:
        return

    claude_pid = os.getppid()  # the claude process; used to prune dead sessions
    if claude_pid <= 1:
        return  # claude already exited; the entry would never be pruned
    payload = {
        # shape mirrored in the Makefile demo target
        "state": state,
        "cwd": data.get("cwd", ""),
        # where the launching shell sits = what Ghostty reports for the tab;
        # computed once per session (~100ms), then carried forward
        "tab_cwd": prev.get("tab_cwd") or shell_cwd(claude_pid),
        "topic": latest_topic(data.get("transcript_path", ""), prev.get("topic", "")),
        "pid": claude_pid,
        "updated_at": int(time.time()),
    }
    os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
    os.chmod(STATE_DIR, 0o700)  # repair a pre-existing looser dir; cwd/pid stay private
    # Atomic write; the non-.json suffix keeps the menu bar app from reading it.
    tmp = f"{path}.tmp.{os.getpid()}"
    try:
        with open(tmp, "w") as f:
            json.dump(payload, f)
        os.replace(tmp, path)
    except OSError:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass


if __name__ == "__main__":
    try:
        main()
    except Exception:
        pass  # a status dot is never worth surfacing hook errors in the session
