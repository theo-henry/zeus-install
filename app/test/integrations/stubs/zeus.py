#!/usr/bin/env python3
"""A stub of `scripts/zeus.py` for the integration tests of the app: `version --json` and `integrations policy`, with the
checks, order, codes, messages, and output of the policy query (docs/integrations.md, zeus `integrations policy`).

The test workspace is the folder above this script's folder. Its fixtures:
- `.zeus/sessions/<id>.json`: `window` ({"pid"}), `project_id`, `ended_at`, `automation`, `mode` ("eu"), `integration_project`.
- `clients/<project>/project.json`: `name` and `policy.data_rows`.
- `clients/<project>/.client-names`: "protected" or "unknown" (the Client names state).
- `.zeus-stub-too-old`: when it exists, zeus has no `integrations policy` (exit 2), and `version` does not list it.
- `.zeus-stub-fail`: when it exists, the policy query fails (exit 1).
"""
import fcntl
import hashlib
import json
import os
import re
import secrets
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MESSAGES = {
    "session-unknown": "Zeus does not know this chat yet. Send a message, then try again.",
    "session-ended": "This chat has ended.",
    "window-mismatch": "Zeus could not match this chat to its Claude Code process.",
    "automation": "Scheduled runs cannot use integrations.",
    "mode-eu": "Integrations are off in EU mode.",
    "no-project": "Choose a project for this chat first.",
    "project-missing": "This project no longer exists in Zeus.",
    "project-invalid": "The project of this chat is not set up correctly.",
    "project-switched": "This chat already read integration content for another project. Start a new chat in this project.",
    "client-names-protected": "Integrations are off for projects with Client names protection.",
    "client-names-unknown": "Zeus could not check the Client names setting of this project.",
    "zero-data-copy": "Integrations are off for zero-data-copy projects.",
}


def fail(text, code=2):
    print(json.dumps({"status": "error", "error": text}))
    sys.exit(code)


def fingerprint(path):
    try:
        info = os.stat(path)
        return {"path": str(path), "exists": True, "mtime_ns": info.st_mtime_ns, "size": info.st_size}
    except FileNotFoundError:
        return {"path": str(path), "exists": False, "mtime_ns": None, "size": None}


def instance(project):
    folder = ROOT / "clients" / project / ".zeus"
    folder.mkdir(parents=True, exist_ok=True)
    path = folder / "instance.json"
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
        with os.fdopen(fd, "w") as handle:
            json.dump({"schema": 1, "instance": "p-" + secrets.token_hex(8)}, handle)
    except FileExistsError:
        pass
    return json.loads(path.read_text())["instance"]


def project_checks(project, blocked):
    """Checks 7, 9, 10, 11. Returns (name, instance, data_rows, protected)."""
    path = ROOT / "clients" / project / "project.json"
    if not path.exists():
        blocked.append("project-missing")
        return None, None, None, None
    try:
        data = json.loads(path.read_text())
    except ValueError:
        blocked.append("project-invalid")
        return None, None, None, None
    names = ROOT / "clients" / project / ".client-names"
    protected = names.read_text().strip() if names.exists() else "no"
    protected = True if protected == "protected" else "unknown" if protected == "unknown" else False
    if protected is True:
        blocked.append("client-names-protected")
    if protected == "unknown":
        blocked.append("client-names-unknown")
    rows = (data.get("policy") or {}).get("data_rows", True)
    if rows is False:
        blocked.append("zero-data-copy")
    return data.get("name"), instance(project), rows, protected


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def policy(args):
    session = args[args.index("--session") + 1] if "--session" in args else None
    project_id = args[args.index("--project") + 1] if "--project" in args else None
    pid = args[args.index("--claude-pid") + 1] if "--claude-pid" in args else None
    use = "--use" in args
    if (session is None) == (project_id is None):
        fail("Give --session or --project.")
    if session is not None and (not pid or not pid.isdigit() or int(pid) <= 0):
        fail("--session needs --claude-pid.")
    if project_id is not None and not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,63}", project_id):
        fail("Use a project ID with lowercase letters, digits, and hyphens.")
    blocked, inputs = [], []
    record, mode, automation = None, None, None
    name = inst = rows = protected = None
    if session is not None:
        path = ROOT / ".zeus" / "sessions" / f"{session}.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        inputs.append(fingerprint(path))
        with open(ROOT / ".zeus" / "sessions.lock", "a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            if not path.exists():
                blocked.append("session-unknown")
            else:
                record = json.loads(path.read_text())
                if record.get("ended_at"):
                    blocked.append("session-ended")
            if record is not None and not blocked:
                window = (record.get("window") or {}).get("pid")
                if window != int(pid) or not alive(window):
                    blocked.append("window-mismatch")
                if record.get("automation"):
                    blocked.append("automation")
                mode = "simple-eu" if record.get("mode") == "eu" else "standard"
                if mode != "standard":
                    blocked.append("mode-eu")
                automation = bool(record.get("automation"))
                project_id = record.get("project_id")
                if not project_id:
                    blocked.append("no-project")
                else:
                    before = len(blocked)
                    project_path = ROOT / "clients" / project_id / "project.json"
                    if not project_path.exists():
                        blocked.append("project-missing")
                    elif record.get("integration_project") and record["integration_project"] != project_id:
                        blocked.append("project-switched")
                    if len(blocked) == before or blocked[-1] == "project-switched":
                        name, inst, rows, protected = project_checks(project_id, blocked)
            if use and not blocked and record is not None and not record.get("integration_project"):
                record["integration_project"] = project_id
                path.write_text(json.dumps(record))
                inputs[0] = fingerprint(path)
    else:
        name, inst, rows, protected = project_checks(project_id, blocked)
    if project_id:
        inputs.append(fingerprint(ROOT / "clients" / project_id / "project.json"))
        inputs.append(fingerprint(ROOT / "clients" / project_id / ".zeus" / "instance.json"))
        inputs.append(fingerprint(ROOT / "clients" / project_id / ".client-names"))
    eligible = not blocked
    integration_project = record.get("integration_project") if record else None
    has_project = bool(project_id) and not {"session-unknown", "session-ended", "no-project"} & set(blocked)
    values = {"format": 1, "session": session, "eligible": eligible, "blocked_by": blocked, "project": project_id if has_project else None,
              "instance": inst, "mode": mode, "automation": automation, "integration_project": integration_project,
              "data_rows": rows, "protected": protected}
    revision = "sha256:" + hashlib.sha256(json.dumps(values, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
    print(json.dumps({
        "status": "ok", "format": 1, "session": session, "eligible": eligible, "reason": blocked[0] if blocked else None,
        "message": MESSAGES[blocked[0]] if blocked else None, "blocked_by": blocked,
        "project": {"id": project_id, "name": name, "instance": inst} if has_project else None,
        "mode": mode, "automation": automation, "integration_project": integration_project,
        "external_content": {"read": eligible, "write": False}, "revision": revision, "inputs": inputs,
    }))


def main():
    args = sys.argv[1:]
    if "--workspace" in args:
        index = args.index("--workspace")
        del args[index:index + 2]
    too_old = (ROOT / ".zeus-stub-too-old").exists()
    if args[:1] == ["version"]:
        commands = ["version", "use"] + ([] if too_old else ["integrations policy"])
        print(json.dumps({"format": 1, "contract": 5, "commit": None, "branch": None, "commands": commands}))
        return
    if args[:2] == ["integrations", "policy"] and not too_old:
        if (ROOT / ".zeus-stub-fail").exists():
            sys.exit(1)
        (ROOT / ".zeus").mkdir(exist_ok=True)
        with open(ROOT / ".zeus" / "policy-calls.log", "a") as log:
            log.write(" ".join(args[2:]) + "\n")
        return policy(args[2:])
    fail("unknown command")


if __name__ == "__main__":
    main()
