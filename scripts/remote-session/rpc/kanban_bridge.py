import base64
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import sys
import tempfile
import time


def sf_home():
    env = os.environ.get("SFACTORY_HOME", "").strip()
    if env:
        return Path(os.path.realpath(os.path.expanduser(env)))
    return Path(os.path.realpath(os.path.expanduser("~/.local/state/softwarefactory")))


def resolve_kanban_path():
    for key in ("SFACTORY_KANBAN_FILE", "MIMPLI_KANBAN_FILE"):
        val = os.environ.get(key, "").strip()
        if val:
            return Path(os.path.expanduser(val))
    db_path = sf_home() / "factory.sqlite3"
    if db_path.is_file():
        try:
            conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=0.2)
            try:
                row = conn.execute("SELECT value FROM settings WHERE key='kanban_file' LIMIT 1").fetchone()
                if row and isinstance(row[0], str) and row[0].strip():
                    return Path(os.path.expanduser(row[0].strip()))
            finally:
                conn.close()
        except Exception:
            pass
    return Path.home() / ".local/state/mimpli/kanban.json"


@contextmanager
def sibling_lock(path):
    path = Path(path)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    lock_path = path.parent / ("." + path.name + ".lock")
    fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN)
    finally:
        os.close(fd)


def read_raw_bytes(path):
    path = Path(path)
    if not path.is_file():
        return None
    for attempt in range(3):
        try:
            return path.read_bytes()
        except FileNotFoundError:
            return None
        except OSError:
            if attempt < 2:
                time.sleep(0.05)
                continue
            raise
    return None


def fingerprint_bytes(raw):
    if raw is None:
        return "missing"
    return f"{len(raw)}:{hashlib.sha256(raw).hexdigest()[:24]}"


def parse_board(raw):
    if raw is None or not raw.strip():
        return {"version": 1, "tickets": []}
    data = json.loads(raw.decode("utf-8"))
    if isinstance(data, list):
        return {"version": 1, "tickets": [t for t in data if isinstance(t, dict)]}
    if not isinstance(data, dict):
        raise ValueError("Unexpected kanban.json format")
    tickets = data.get("tickets")
    data["tickets"] = [t for t in tickets if isinstance(t, dict)] if isinstance(tickets, list) else []
    data.setdefault("version", 1)
    return data


def atomic_write_board(path, doc):
    path = Path(path)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    payload = (json.dumps(doc, indent=2, sort_keys=True, ensure_ascii=False) + "\n").encode("utf-8")
    fd, tmp_name = tempfile.mkstemp(prefix=".kanban-", suffix=".tmp", dir=str(path.parent))
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(tmp_path, 0o600)
        os.replace(tmp_path, path)
    except Exception:
        try:
            tmp_path.unlink()
        except OSError:
            pass
        raise
    return payload


def normalize_remote_path(raw):
    if not isinstance(raw, str):
        return None
    cleaned = raw.strip()
    if not cleaned:
        return None
    return os.path.realpath(os.path.expanduser(cleaned))


def discover_projects(projects_root):
    found = []
    seen = set()

    def add(name, path, pid=None):
        norm = normalize_remote_path(path)
        if not norm or norm in seen:
            return
        seen.add(norm)
        label = (name or "").strip() or os.path.basename(norm.rstrip("/")) or norm
        found.append({"id": pid, "name": label, "path": norm})

    # 1. Projects registered in SoftwareFactory SQLite
    db_path = sf_home() / "factory.sqlite3"
    if db_path.is_file():
        try:
            conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=0.2)
            try:
                rows = conn.execute("SELECT name, profile FROM projects ORDER BY name COLLATE NOCASE").fetchall()
                for name, profile_raw in rows:
                    repo = None
                    try:
                        profile = json.loads(profile_raw)
                        if isinstance(profile, dict):
                            repo = profile.get("repo")
                    except Exception:
                        pass
                    if repo:
                        add(name, repo)
            finally:
                conn.close()
        except Exception:
            pass

    # 2. Projects in remote Mimpli workspace.json if present
    ws_path = Path.home() / "Library/Application Support/com.agentdouble.termia/workspace.json"
    if ws_path.is_file():
        try:
            ws = json.loads(ws_path.read_text(encoding="utf-8"))
            items = ws if isinstance(ws, list) else ws.get("projects", [])
            if isinstance(items, list):
                for item in items:
                    if not isinstance(item, dict) or item.get("archivedAt") is not None:
                        continue
                    path = item.get("path")
                    if path:
                        add(item.get("displayName"), path, pid=item.get("id"))
        except Exception:
            pass

    # 3. Git repositories directly under configured projects_root and common roots
    roots = []
    for candidate in (projects_root, "~/Projets", "~/Projects"):
        norm = normalize_remote_path(candidate)
        if norm and norm not in roots and os.path.isdir(norm):
            roots.append(norm)
    for root in roots:
        try:
            entries = sorted(os.scandir(root), key=lambda e: e.name.casefold())
        except OSError:
            continue
        for entry in entries:
            if entry.name.startswith("."):
                continue
            try:
                if entry.is_dir() and os.path.exists(os.path.join(entry.path, ".git")):
                    add(entry.name, entry.path)
            except OSError:
                continue

    found.sort(key=lambda p: p["name"].casefold())
    return found


def clean_optional(val):
    if val is None or not isinstance(val, str):
        return None
    s = val.strip()
    return s if s else None


def normalize_urls(urls, primary=None):
    result = []
    seen = set()
    for candidate in ([primary] if primary else []) + list(urls or []):
        if not isinstance(candidate, str):
            continue
        c = candidate.strip()
        if c and c not in seen:
            seen.add(c)
            result.append(c)
    return result


def set_optional(target, key, val):
    if val is None or val == "" or val == [] or val is False:
        target.pop(key, None)
    else:
        target[key] = val


def merged_feedback(existing, next_text):
    cleaned_next = next_text.strip()
    cleaned_existing = clean_optional(existing)
    if not cleaned_existing or cleaned_existing == cleaned_next:
        return cleaned_next
    return cleaned_existing + "\n\n" + cleaned_next


def pause_matches(entry, name, path):
    ep = normalize_remote_path(entry.get("path")) if isinstance(entry, dict) else None
    cp = normalize_remote_path(path)
    if ep and cp and ep == cp:
        return True
    en = (entry.get("name") if isinstance(entry, dict) else str(entry or "")).strip()
    cn = (name or "").strip()
    return bool(en and cn and en.casefold() == cn.casefold())


def normalize_pause_projects(items):
    result = []
    for item in items:
        if isinstance(item, str):
            n = item.strip()
            if not n:
                continue
            entry = {"name": n}
        elif isinstance(item, dict):
            p = normalize_remote_path(item.get("path"))
            n = (item.get("name") or "").strip() or (os.path.basename(p.rstrip("/")) if p else "")
            if not n and not p:
                continue
            entry = {"name": n}
            if p:
                entry["path"] = p
        else:
            continue
        if not any(pause_matches(existing, entry.get("name"), entry.get("path")) for existing in result):
            result.append(entry)
    result.sort(key=lambda e: (e.get("name", "").casefold(), e.get("path", "").casefold()))
    return result


def ensure_pause(doc):
    pause = doc.get("pause")
    if not isinstance(pause, dict):
        pause = {"all": False, "projects": []}
    pause["all"] = bool(pause.get("all", False))
    pause["projects"] = normalize_pause_projects(pause.get("projects") or [])
    doc["pause"] = pause
    return pause


def apply_mutation(doc, req):
    op = req.get("op")
    tickets = doc["tickets"]

    if op == "create":
        ticket = req["ticket"]
        tickets.append(ticket)
        return

    if op == "update":
        tid = str(req["id"]).lower()
        patch = req["patch"]
        target = next((t for t in tickets if str(t.get("id", "")).lower() == tid), None)
        if target is None:
            return
        changed = patch.get("changed_fields")
        changed_set = set(changed) if isinstance(changed, list) else None
        def should_apply(field):
            return changed_set is None or field in changed_set
        target["title"] = patch["title"]
        target["description"] = patch["description"]
        if should_apply("status"):
            target["status"] = patch["status"]
        set_optional(target, "project_id", clean_optional(patch.get("project_id")))
        set_optional(target, "project_name", clean_optional(patch.get("project_name")))
        set_optional(target, "project_path", clean_optional(patch.get("project_path")))
        if should_apply("progress"):
            set_optional(target, "progress", clean_optional(patch.get("progress")))
        if should_apply("pr_url"):
            existing_urls = [u for u in (target.get("pr_urls") or []) if isinstance(u, str) and u.strip()]
            prev_primary = clean_optional(target.get("pr_url")) or (existing_urls[0] if existing_urls else None)
            cleaned_pr = clean_optional(patch.get("pr_url"))
            remaining = [u for u in existing_urls if u != prev_primary]
            if cleaned_pr:
                remaining = normalize_urls(remaining, primary=cleaned_pr)
            else:
                remaining = normalize_urls(remaining, primary=None)
            set_optional(target, "pr_url", cleaned_pr or (remaining[0] if remaining else None))
            set_optional(target, "pr_urls", remaining)
        if should_apply("branch"):
            set_optional(target, "branch", clean_optional(patch.get("branch")))
        if "job_id" in patch and clean_optional(patch.get("job_id")):
            target["job_id"] = clean_optional(patch.get("job_id"))
        if should_apply("paused"):
            set_optional(target, "paused", True if patch.get("paused") else None)
        if should_apply("needs_attention"):
            set_optional(target, "needs_attention", True if patch.get("needs_attention") else None)
        if should_apply("error"):
            set_optional(target, "error", clean_optional(patch.get("error")))
        if "added_reply" in patch and isinstance(patch["added_reply"], dict):
            replies = target.get("replies")
            if not isinstance(replies, list):
                replies = []
            replies.append(patch["added_reply"])
            target["replies"] = replies
            if target.get("job_id") and target.get("status") not in ("done", "rejected"):
                reply_text = str(patch["added_reply"].get("text") or "").strip()
                if reply_text:
                    target["review_feedback"] = merged_feedback(target.get("review_feedback"), reply_text)
        elif "review_feedback" in patch:
            set_optional(target, "review_feedback", clean_optional(patch.get("review_feedback")))
        target["updated_at"] = patch["updated_at"]
        return

    if op == "move":
        tid = str(req["id"]).lower()
        idx = next((i for i, t in enumerate(tickets) if str(t.get("id", "")).lower() == tid), None)
        if idx is None:
            return
        ticket = tickets.pop(idx)
        status = req["status"]
        ticket["status"] = status
        ticket["updated_at"] = req["updated_at"]
        target_index = req.get("target_index")
        if target_index is not None:
            visible_ids = {str(v).lower() for v in (req.get("visible_ids") or [])}
            col_indices = [
                i for i, item in enumerate(tickets)
                if item.get("status") == status and (not visible_ids or str(item.get("id", "")).lower() in visible_ids)
            ]
            if 0 <= target_index < len(col_indices):
                tickets.insert(col_indices[target_index], ticket)
            elif col_indices:
                tickets.insert(col_indices[-1] + 1, ticket)
            else:
                tickets.append(ticket)
        else:
            tickets.append(ticket)
        return

    if op == "delete":
        tid = str(req["id"]).lower()
        doc["tickets"] = [t for t in tickets if str(t.get("id", "")).lower() != tid]
        return

    if op == "delete_many":
        tids = {str(raw).lower() for raw in (req.get("ids") or [])}
        doc["tickets"] = [t for t in tickets if str(t.get("id", "")).lower() not in tids]
        return

    if op == "set_project_pause":
        pause = ensure_pause(doc)
        name = req.get("name", "")
        path = req.get("path")
        paused = bool(req.get("paused"))
        projects = [p for p in pause["projects"] if not pause_matches(p, name, path)]
        if paused:
            entry = {"name": name}
            norm = normalize_remote_path(path)
            if norm:
                entry["path"] = norm
            projects.append(entry)
        pause["projects"] = normalize_pause_projects(projects)
        pause["updated_at"] = req["updated_at"]
        return

    if op == "set_all_pause":
        pause = ensure_pause(doc)
        pause["all"] = bool(req.get("paused"))
        if req.get("clear_projects"):
            pause["projects"] = []
        pause["updated_at"] = req["updated_at"]
        return

    if op == "set_ticket_pause":
        tid = str(req["id"]).lower()
        target = next((t for t in tickets if str(t.get("id", "")).lower() == tid), None)
        if target is None:
            return
        paused = bool(req.get("paused"))
        if bool(target.get("paused", False)) == paused:
            return
        if paused:
            target["paused"] = True
            target["progress"] = "En pause · Fusion" if target.get("status") == "merge" else "En pause"
        else:
            target.pop("paused", None)
            if target.get("progress") in ("En pause", "En pause · Fusion", "En pause · Échec"):
                target.pop("progress", None)
        target["updated_at"] = req["updated_at"]
        return

    if op == "resume_ticket":
        tid = str(req["id"]).lower()
        target = next((t for t in tickets if str(t.get("id", "")).lower() == tid), None)
        if target is None:
            return
        target["resume_requested"] = True
        target.pop("paused", None)
        target.pop("needs_attention", None)
        target.pop("error", None)
        target["progress"] = "Reprise fusion…" if target.get("status") == "merge" else "Reprise…"
        target["updated_at"] = req["updated_at"]
        return

    if op == "set_project_color":
        colors = doc.get("project_colors")
        if not isinstance(colors, dict):
            colors = {}
        for rk in req.get("remove_keys") or []:
            colors.pop(rk, None)
        key = req["key"]
        color = req.get("color")
        if color:
            colors[key] = color
        else:
            colors.pop(key, None)
        if colors:
            doc["project_colors"] = colors
        else:
            doc.pop("project_colors", None)
        return

    raise ValueError(f"Unknown kanban op: {op}")


def main():
    req = json.loads(sys.stdin.read() or "{}")
    path = resolve_kanban_path()
    op = req.get("op", "load")
    if op == "load":
        raw = read_raw_bytes(path)
        fp = fingerprint_bytes(raw)
        projects = discover_projects(req.get("projects_root") or "~/Projects")
        if req.get("previous_fingerprint") and req["previous_fingerprint"] == fp:
            out = {
                "kanban_path": str(path),
                "fingerprint": fp,
                "unchanged": True,
                "raw_b64": None,
                "projects": projects,
            }
        else:
            out = {
                "kanban_path": str(path),
                "fingerprint": fp,
                "unchanged": False,
                "raw_b64": base64.b64encode(raw).decode("ascii") if raw is not None else None,
                "projects": projects,
            }
        sys.stdout.write(json.dumps(out, ensure_ascii=False))
        return

    with sibling_lock(path):
        raw = read_raw_bytes(path)
        doc = parse_board(raw)
        apply_mutation(doc, req)
        written = atomic_write_board(path, doc)
    out = {
        "kanban_path": str(path),
        "fingerprint": fingerprint_bytes(written),
        "raw_b64": base64.b64encode(written).decode("ascii"),
    }
    sys.stdout.write(json.dumps(out, ensure_ascii=False))


main()
