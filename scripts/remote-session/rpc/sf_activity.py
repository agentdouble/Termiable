import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import sys


def sf_home():
    env = os.environ.get("SFACTORY_HOME", "").strip()
    if env:
        return Path(os.path.realpath(os.path.expanduser(env)))
    return Path(os.path.realpath(os.path.expanduser("~/.local/state/softwarefactory")))


def is_lock_held(path):
    try:
        fd = os.open(str(path), os.O_RDONLY)
    except OSError:
        return False
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except OSError as exc:
            return exc.errno in (errno.EWOULDBLOCK, errno.EAGAIN)
        fcntl.flock(fd, fcntl.LOCK_UN)
        return False
    finally:
        os.close(fd)


def read_tail_utf8(path, max_bytes):
    try:
        with open(path, "rb") as handle:
            handle.seek(0, os.SEEK_END)
            end = handle.tell()
            start = max(0, end - max_bytes)
            handle.seek(start)
            data = handle.read()
    except OSError:
        return ""
    text = data.decode("utf-8", errors="replace")
    if start > 0:
        nl = text.find("\n")
        if nl >= 0:
            text = text[nl + 1:]
    return text


def log_looks_finished(path):
    tail = read_tail_utf8(path, 4096)
    lines = [line.strip() for line in tail.splitlines() if line.strip()]
    for line in reversed(lines[-6:]):
        if (
            '"event":"result"' in line
            or '"event": "result"' in line
            or '"type":"result"' in line
            or '"type": "result"' in line
            or '"type":"turn.completed"' in line
        ):
            return True
    return False


def agent_title(parts):
    if len(parts) < 2:
        return "Agent"
    d = parts[-2]
    g = parts[-3] if len(parts) >= 3 else ""
    if g == "bug-hunt":
        return "Chasseur de bugs"
    if d.startswith("review-"):
        return "Revue design"
    if d.startswith("chat-"):
        return "Conversation"
    mapping = {
        "coordinator": "Coordinateur",
        "coordinator-repair": "Coordinateur · réparation",
        "reviewer": "Vérificateur",
        "diagnostician": "Diagnostic",
        "revision-router": "Révision",
    }
    if d in mapping:
        return mapping[d]
    if d.startswith("worker-"):
        return "Worker · " + d[len("worker-"):]
    return d


def extract_pr_number(url):
    m = re.search(r"/pull/(\d+)", str(url or ""))
    return int(m.group(1)) if m else None


def active_unblock_state(home, job_id):
    jobs_dir = home / "unblock/jobs"
    job_lock = jobs_dir / f"{job_id}.lock"
    if is_lock_held(job_lock):
        try:
            obj = json.loads((jobs_dir / f"{job_id}.json").read_text(encoding="utf-8"))
            if isinstance(obj, dict) and isinstance(obj.get("run_id"), str):
                return obj["run_id"], str(obj.get("stage") or "diagnosing")
        except Exception:
            pass
    legacy_lock = home / "unblock/unblocker.lock"
    if is_lock_held(legacy_lock):
        try:
            obj = json.loads((home / "unblock/active.json").read_text(encoding="utf-8"))
            if isinstance(obj, dict) and obj.get("job_id") == job_id and isinstance(obj.get("run_id"), str):
                return obj["run_id"], str(obj.get("stage") or "diagnosing")
        except Exception:
            pass
    return None, None


def latest_attempt_dir(run_dir):
    if not run_dir.is_dir():
        return None
    attempts = [p.name for p in run_dir.iterdir() if p.name.startswith("attempt-")]
    if not attempts:
        return None
    def key(name):
        parts = name.split("-")
        try:
            num = int(parts[1]) if len(parts) > 1 else 0
        except ValueError:
            num = 0
        return (num, name)
    return max(attempts, key=key)


def discover_run_logs(run_dir):
    if not run_dir.is_dir():
        return []
    results = []
    skip_dirs = {"integration", "checkout", "worktrees", "objects.git"}
    for entry in run_dir.iterdir():
        name = entry.name
        if name.startswith("."):
            continue
        if name.startswith("attempt-") and entry.is_dir():
            for child in entry.iterdir():
                cname = child.name
                if cname.startswith(".") or cname in skip_dirs or not child.is_dir():
                    continue
                direct = child / "agent.log"
                if direct.is_file():
                    results.append(direct)
                if cname == "bug-hunt":
                    bh = child / "agent/agent.log"
                    if bh.is_file():
                        results.append(bh)
                elif cname == "design":
                    for rev in child.iterdir():
                        if rev.name.startswith("review-"):
                            log = rev / "agent.log"
                            if log.is_file():
                                results.append(log)
                elif cname == "checks":
                    for item in child.iterdir():
                        if item.is_file() and item.suffix == ".log":
                            results.append(item)
                elif cname == "proofs":
                    for root, dirs, files in os.walk(child):
                        dirs[:] = [d for d in dirs if d not in ("checkout", "node_modules") and not d.startswith(".")]
                        for fn in files:
                            if fn.endswith(".log"):
                                results.append(Path(root) / fn)
        elif name.startswith("chat-") and entry.is_dir():
            log = entry / "agent.log"
            if log.is_file():
                results.append(log)
        elif name.startswith("pr-") and entry.is_dir():
            design = entry / "design"
            if design.is_dir():
                for rev in design.iterdir():
                    if rev.name.startswith("review-"):
                        log = rev / "agent.log"
                        if log.is_file():
                            results.append(log)
    return results


def snapshot(req):
    home = sf_home()
    job_id = str(req.get("job_id") or "")
    pr_urls = req.get("pr_urls") or []
    db_path = home / "factory.sqlite3"
    run_dir = home / "runs" / job_id
    controller_live = is_lock_held(run_dir / "lock")

    state = "unknown"
    attempt = 0
    feedback = None
    repo_slug = None
    plan_tasks = []
    plan_criteria = []
    events = []
    unblock_runs = []
    pr_numbers = {n for n in (extract_pr_number(u) for u in pr_urls) if n is not None}

    if db_path.is_file():
        try:
            conn = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=0.2)
            try:
                row = conn.execute(
                    "SELECT state, attempt, plan, feedback, profile FROM jobs WHERE id=? LIMIT 1",
                    (job_id,),
                ).fetchone()
                if row:
                    state = str(row[0] or "unknown")
                    attempt = int(row[1] or 0)
                    plan_raw = str(row[2] or "")
                    fb_raw = str(row[3] or "").strip()
                    feedback = fb_raw if fb_raw else None
                    profile_raw = str(row[4] or "")
                    try:
                        prof = json.loads(profile_raw)
                        if isinstance(prof, dict) and isinstance(prof.get("github_origin"), str) and prof["github_origin"]:
                            repo_slug = prof["github_origin"]
                    except Exception:
                        pass
                    try:
                        plan = json.loads(plan_raw)
                        if isinstance(plan, dict):
                            if isinstance(plan.get("criteria"), list):
                                plan_criteria = [str(c) for c in plan["criteria"] if isinstance(c, str)]
                            if isinstance(plan.get("tasks"), list):
                                for t in plan["tasks"]:
                                    if isinstance(t, dict) and isinstance(t.get("id"), str) and t["id"]:
                                        plan_tasks.append({
                                            "id": t["id"],
                                            "instructions": str(t.get("instructions") or "").strip(),
                                        })
                    except Exception:
                        pass

                for seq, t_str, kind, detail in conn.execute(
                    "SELECT seq, time, kind, detail FROM events WHERE job=? ORDER BY seq DESC LIMIT 120",
                    (job_id,),
                ).fetchall():
                    events.append({
                        "seq": int(seq or 0),
                        "time": str(t_str or ""),
                        "kind": str(kind or ""),
                        "detail": str(detail or ""),
                    })

                for url, slug in conn.execute(
                    "SELECT url, slug FROM task_outputs WHERE job=?",
                    (job_id,),
                ).fetchall():
                    num = extract_pr_number(url)
                    if num is not None:
                        pr_numbers.add(num)
                    if not repo_slug and isinstance(slug, str) and slug:
                        repo_slug = slug

                try:
                    for r in conn.execute(
                        "SELECT id, state, action, summary, sf_commit, sf_branch, error, created_at "
                        "FROM unblock_runs WHERE job_id=? ORDER BY rowid DESC LIMIT 20",
                        (job_id,),
                    ).fetchall():
                        unblock_runs.append({
                            "id": str(r[0] or ""),
                            "state": str(r[1] or ""),
                            "action": str(r[2] or ""),
                            "summary": str(r[3] or ""),
                            "sf_commit": str(r[4] or ""),
                            "sf_branch": str(r[5] or ""),
                            "error": str(r[6] or ""),
                            "created_at": str(r[7] or ""),
                        })
                except sqlite3.OperationalError:
                    pass
            finally:
                conn.close()
        except Exception:
            pass

    sources = []
    seen = set()

    def add_source(path, title, kind, is_live, attempt_tag=None, message_path=None):
        resolved = os.path.realpath(str(path))
        if resolved in seen:
            return
        seen.add(resolved)
        try:
            st = os.stat(resolved)
            mtime = float(st.st_mtime)
            size = int(st.st_size)
        except OSError:
            mtime = 0.0
            size = 0
        sources.append({
            "path": resolved,
            "title": title,
            "kind": kind,
            "mtime": mtime,
            "size": size,
            "is_live": bool(is_live),
            "attempt_tag": attempt_tag,
            "message_path": str(message_path) if (message_path and Path(message_path).is_file()) else None,
        })

    active_ub_run, active_ub_stage = active_unblock_state(home, job_id)
    ub_ids = []
    if active_ub_run:
        ub_ids.append(active_ub_run)
    for r in unblock_runs:
        if r["id"] and r["id"] not in ub_ids:
            ub_ids.append(r["id"])
    for rid in ub_ids:
        ub_dir = home / "unblock" / rid
        this_active = (active_ub_run == rid)
        for folder, title, live_stages in (
            ("fixer-agent", "Débloqueur · Fix SF", {"fixing_sf", "testing_sf"}),
            ("diagnosis-agent", "Débloqueur · Diagnostic", {"diagnosing"}),
        ):
            log_path = ub_dir / folder / "agent.log"
            if log_path.is_file():
                live = this_active and (active_ub_stage in live_stages)
                add_source(log_path, title, "unblocker", live, message_path=log_path.parent / "message.txt")

    latest_attempt = latest_attempt_dir(run_dir)
    run_prefix = os.path.realpath(str(run_dir)).rstrip("/") + "/"
    for log_path in discover_run_logs(run_dir):
        resolved = os.path.realpath(str(log_path))
        rel = resolved[len(run_prefix):] if resolved.startswith(run_prefix) else log_path.name
        parts = [p for p in rel.split("/") if p]
        att_prefix = next((p for p in parts if p.startswith("attempt-")), None)
        att_num = att_prefix.split("-")[1] if (att_prefix and len(att_prefix.split("-")) > 1) else None
        is_agent = log_path.name == "agent.log"
        if is_agent:
            kind = "agent"
            title = agent_title(parts)
        elif "checks" in parts:
            kind = "check"
            title = f"Test · {log_path.stem}"
        else:
            kind = "check"
            proof_name = log_path.parent.name
            title = f"Preuve · {log_path.stem}" if proof_name == "proofs" else f"Preuve · {proof_name}"
        in_latest = att_prefix is not None and att_prefix == latest_attempt
        live = controller_live and in_latest and is_agent and (not log_looks_finished(log_path))
        att_tag = f"T{att_num}" if att_num else None
        add_source(
            log_path,
            title,
            kind,
            live,
            attempt_tag=att_tag,
            message_path=(log_path.parent / "message.txt") if is_agent else None,
        )

    if repo_slug and pr_numbers:
        slug_hash = hashlib.sha256(repo_slug.lower().encode("utf-8")).hexdigest()
        merge_dir = home / "merge-runs" / slug_hash
        merge_live = is_lock_held(merge_dir / "lock")
        for pr_num in sorted(pr_numbers, reverse=True):
            pr_dir = merge_dir / f"pr-{pr_num}"
            if not pr_dir.is_dir():
                continue
            for child in pr_dir.iterdir():
                if child.name.startswith(".") or not child.is_dir():
                    continue
                log_path = child / "agent.log"
                if not log_path.is_file():
                    continue
                live = merge_live and (not log_looks_finished(log_path))
                title = f"Conflit · PR #{pr_num}" if child.name.startswith("conflict-") else f"Fusion · PR #{pr_num}"
                add_source(log_path, title, "merger", live, message_path=child / "message.txt")

    sys.stdout.write(json.dumps({
        "job_id": job_id,
        "state": state,
        "attempt": attempt,
        "is_controller_live": controller_live,
        "feedback": feedback,
        "active_unblock_run_id": active_ub_run,
        "active_unblock_stage": active_ub_stage,
        "plan_tasks": plan_tasks,
        "plan_criteria": plan_criteria,
        "events": events,
        "unblock_runs": unblock_runs,
        "sources": sources,
    }, ensure_ascii=False))


def tail(req):
    home = os.path.realpath(str(sf_home()))
    raw_path = str(req.get("path") or "")
    target = os.path.realpath(os.path.expanduser(raw_path))
    if not (target == home or target.startswith(home.rstrip("/") + "/")):
        raise ValueError("Log path outside SoftwareFactory home.")
    max_bytes = max(1024, min(int(req.get("max_bytes") or 262144), 1_048_576))
    text = read_tail_utf8(target, max_bytes)
    sys.stdout.write(json.dumps({"text": text}, ensure_ascii=False))


def main():
    req = json.loads(sys.stdin.read() or "{}")
    op = req.get("op", "snapshot")
    if op == "snapshot":
        snapshot(req)
    elif op == "tail":
        tail(req)
    else:
        raise ValueError(f"Unknown activity op: {op}")


main()
