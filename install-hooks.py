#!/usr/bin/env python3
"""Register the claude-traffic hook in ~/.claude/settings.json (idempotent).

With --uninstall, removes every hook entry pointing at hook.py instead.
Backs up settings.json before any change and keeps the file at mode 600.
"""
import json
import os
import shutil
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import hook  # noqa: E402  single source for the handled event list

SETTINGS = os.path.expanduser("~/.claude/settings.json")
HOOK_CMD = os.path.join(HERE, "hook.py")
EVENTS = [*hook.EVENT_STATES, "SessionEnd"]


def hook_entry(event):
    # Deliberately synchronous everywhere: an async PostToolUse can finish
    # after Stop and repaint a finished session green. The hook is ~20ms.
    return {"hooks": [{"type": "command", "command": HOOK_CMD, "timeout": 10}]}


def is_ours(entry):
    return any(h.get("command") == HOOK_CMD for h in entry.get("hooks", []))


def main():
    uninstall = "--uninstall" in sys.argv
    with open(SETTINGS) as f:
        settings = json.load(f)
    hooks = settings.setdefault("hooks", {})

    changed = []
    if uninstall:
        for event in list(hooks):
            kept = [e for e in hooks[event] if not is_ours(e)]
            if len(kept) != len(hooks[event]):
                changed.append(event)
                if kept:
                    hooks[event] = kept
                else:
                    del hooks[event]
    else:
        for event in EVENTS:
            entries = hooks.setdefault(event, [])
            if not any(is_ours(e) for e in entries):
                entries.append(hook_entry(event))
                changed.append(event)
    if not hooks:
        del settings["hooks"]

    if not changed:
        print("hooks: no changes needed")
        return

    # settings.json holds secrets (env tokens): backup and temp file must be
    # 0600 from the moment they exist, and never follow a planted symlink.
    backup = SETTINGS + ".bak." + time.strftime("%Y%m%d-%H%M%S")
    shutil.copy2(SETTINGS, backup)
    os.chmod(backup, 0o600)
    tmp = SETTINGS + ".tmp"
    try:
        os.unlink(tmp)
    except FileNotFoundError:
        pass
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(settings, f, indent=2)
        f.write("\n")
    os.replace(tmp, SETTINGS)

    print(f"backup: {backup}")
    print(f"hooks {'removed' if uninstall else 'added'}: {', '.join(changed)}")
    print("restart running claude sessions (or open /hooks) to pick up the change")


if __name__ == "__main__":
    main()
