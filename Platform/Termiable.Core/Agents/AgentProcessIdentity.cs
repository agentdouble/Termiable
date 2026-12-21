using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Termiable.Core.Execution;
using Termiable.Core.Workspace;

namespace Termiable.Core.Agents;

public enum CodexTitleKind
{
    Name,
    ThreadId,
    ThreadPrefix
}

public sealed record CodexTitleMatch(CodexTitleKind Kind, string Value, Guid? ThreadId = null);

public sealed record AgyConversationTitle(string Text, bool IsFinal);

public sealed record DiscoveredAgentIdentity(
    SessionAgentKind Agent,
    string? ConversationId,
    string? ConversationTitle,
    bool TitleIsFinal = true,
    bool VerifiedOnDisk = false);

public static partial class CodexTerminalTitle
{
    private const string UuidTemplate = "00000000-0000-0000-0000-000000000000";

    private static readonly string[] ActionRequiredPrefixes =
    [
        "[ ! ] Action Required | ",
        "[ . ] Action Required | ",
        "Action Required | "
    ];

    public static HashSet<string> ProjectNames(string? path)
    {
        var names = new HashSet<string>(StringComparer.Ordinal);
        if (string.IsNullOrWhiteSpace(path))
            return names;

        var normalized = path.Trim().Replace('\\', '/').TrimEnd('/');
        var lastLeaf = normalized.Split('/', StringSplitOptions.RemoveEmptyEntries).LastOrDefault();
        if (!string.IsNullOrEmpty(lastLeaf))
            names.Add(lastLeaf);

        try
        {
            if (Path.IsPathFullyQualified(path) && Directory.Exists(path))
            {
                var current = new DirectoryInfo(path);
                while (current is not null)
                {
                    if (!string.IsNullOrEmpty(current.Name))
                    {
                        if (ReferenceEquals(current.FullName, path) ||
                            File.Exists(Path.Combine(current.FullName, ".git")) ||
                            Directory.Exists(Path.Combine(current.FullName, ".git")))
                        {
                            names.Add(current.Name);
                            if (File.Exists(Path.Combine(current.FullName, ".git")) ||
                                Directory.Exists(Path.Combine(current.FullName, ".git")))
                            {
                                break;
                            }
                        }
                    }
                    current = current.Parent;
                }
            }
        }
        catch
        {
            // Ignore inaccessible paths; basename already captured.
        }

        foreach (var longName in names.Where(n => n.Length > 24).ToArray())
            names.Add(longName[..21] + "...");

        return names;
    }

    public static CodexTitleMatch? Parse(string? terminalTitle, IReadOnlySet<string>? projectNames = null)
    {
        if (string.IsNullOrWhiteSpace(terminalTitle))
            return null;

        var title = terminalTitle.Trim();
        if (title.StartsWith("codex | ", StringComparison.Ordinal))
        {
            var thread = title["codex | ".Length..].Trim();
            if (Guid.TryParse(thread, out var id))
                return new CodexTitleMatch(CodexTitleKind.ThreadId, id.ToString("D").ToLowerInvariant(), id);

            if (thread.EndsWith("...", StringComparison.Ordinal))
            {
                var prefix = thread[..^3].ToLowerInvariant();
                if (IsThreadPrefix(prefix))
                    return new CodexTitleMatch(CodexTitleKind.ThreadPrefix, prefix);
            }

            if (thread.Length == 0 || (projectNames is not null && projectNames.Contains(thread)))
                return null;

            return new CodexTitleMatch(CodexTitleKind.Name, thread);
        }

        if (title.StartsWith("● ", StringComparison.Ordinal))
            title = title[2..];

        foreach (var prefix in ActionRequiredPrefixes)
        {
            if (title.StartsWith(prefix, StringComparison.Ordinal))
            {
                title = title[prefix.Length..];
                break;
            }
        }

        if (title.Length > 0 && title[0] is >= '\u2800' and <= '\u28FF')
        {
            title = title[1..].TrimStart();
            if (title.StartsWith("| ", StringComparison.Ordinal))
                title = title[2..];
        }

        var separatorIndex = title.LastIndexOf(" | ", StringComparison.Ordinal);
        if (separatorIndex < 0)
            return null;

        var context = title[(separatorIndex + 3)..].Trim();
        if (projectNames is not null && projectNames.Count > 0 && !projectNames.Contains(context))
            return null;

        var name = title[..separatorIndex].Trim();
        if (name.Length == 0 || string.Equals(name, "codex", StringComparison.OrdinalIgnoreCase) || Guid.TryParse(name, out _))
            return null;

        return new CodexTitleMatch(CodexTitleKind.Name, name);
    }

    public static bool IsThreadPrefix(string? prefix)
    {
        if (string.IsNullOrEmpty(prefix) || prefix.Length is < 24 or >= 36)
            return false;

        for (var i = 0; i < prefix.Length; i++)
        {
            var expected = UuidTemplate[i];
            var ch = char.ToLowerInvariant(prefix[i]);
            if (expected == '-')
            {
                if (ch != '-') return false;
            }
            else if (!((ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f')))
            {
                return false;
            }
        }
        return true;
    }
}

public static partial class AgentProcessIdentity
{
    private const double MaxClaudeStartSkewSeconds = 45.0;

    [GeneratedRegex(@"^rollout-\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\.jsonl$", RegexOptions.CultureInvariant)]
    private static partial Regex CodexRolloutFileRegex();

    [GeneratedRegex(@"([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\.jsonl$", RegexOptions.CultureInvariant)]
    private static partial Regex TrailingUuidJsonlRegex();

    private const string RemoteProbeScript = """
        import glob, json, os, pathlib, re, sqlite3, subprocess, sys

        mode = sys.argv[1]
        agent = sys.argv[2]
        tty_arg = sys.argv[3] if len(sys.argv) > 3 else ""
        pane_id = sys.argv[4] if len(sys.argv) > 4 else ""
        known_id = sys.argv[5] if len(sys.argv) > 5 else ""
        prefix_arg = sys.argv[6] if len(sys.argv) > 6 else ""
        cwd_arg = sys.argv[7] if len(sys.argv) > 7 else ""

        def clean_title(raw):
            if not raw:
                return None
            compact = " ".join(str(raw).split())
            safe = "".join(ch for ch in compact if ord(ch) >= 32 and ord(ch) != 127)
            if not safe:
                return None
            return safe[:61] + "..." if len(safe) > 64 else safe

        def codex_home():
            cfg = os.environ.get("CODEX_HOME", "")
            p = pathlib.Path(cfg) if cfg else (pathlib.Path.home() / ".codex")
            return p if p.is_absolute() else (pathlib.Path.home() / ".codex")

        def claude_home():
            cfg = os.environ.get("CLAUDE_CONFIG_DIR", "")
            p = pathlib.Path(cfg) if cfg else (pathlib.Path.home() / ".claude")
            return p if p.is_absolute() else (pathlib.Path.home() / ".claude")

        def agy_home():
            cfg = os.environ.get("AGY_DATA_DIR", "")
            p = pathlib.Path(cfg) if cfg else (pathlib.Path.home() / ".gemini" / "antigravity-cli")
            return p if p.is_absolute() else (pathlib.Path.home() / ".gemini" / "antigravity-cli")

        def encoded_claude_dir(p):
            out = []
            for ch in p:
                o = ord(ch)
                if (48 <= o <= 57) or (65 <= o <= 90) or (97 <= o <= 122) or o == 45:
                    out.append(ch)
                else:
                    out.append("-")
            return "".join(out)

        def has_claude_transcript(session_id, cwd_hint=None):
            projects = claude_home() / "projects"
            if not projects.is_dir():
                return None
            fname = session_id.lower() + ".jsonl"
            if cwd_hint:
                for cand in {cwd_hint, os.path.realpath(cwd_hint)}:
                    direct = projects / encoded_claude_dir(cand) / fname
                    try:
                        if direct.is_file() and direct.stat().st_size > 0:
                            return direct
                    except OSError:
                        pass
            try:
                for sub in os.scandir(projects):
                    if not sub.is_dir():
                        continue
                    f = pathlib.Path(sub.path) / fname
                    try:
                        if f.is_file() and f.stat().st_size > 0:
                            return f
                    except OSError:
                        continue
            except OSError:
                pass
            return None

        def extract_jsonl_prompt(path_obj):
            try:
                with open(path_obj, "r", encoding="utf-8", errors="replace") as fh:
                    for idx, line in enumerate(fh):
                        if idx > 80:
                            break
                        line = line.strip()
                        if not line:
                            continue
                        try:
                            row = json.loads(line)
                        except ValueError:
                            continue
                        if not isinstance(row, dict):
                            continue
                        rtype = row.get("type")
                        payload = row.get("payload")
                        if rtype == "session_meta" and isinstance(payload, dict):
                            t = clean_title(payload.get("title") or payload.get("name"))
                            if t:
                                return t
                        if rtype == "event_msg" and isinstance(payload, dict) and payload.get("type") == "user_message":
                            t = clean_title(payload.get("message"))
                            if t:
                                return t
                        if rtype == "user" and isinstance(row.get("message"), dict):
                            content = row["message"].get("content")
                            if isinstance(content, str):
                                t = clean_title(content)
                                if t and not t.startswith("<"):
                                    return t
                            elif isinstance(content, list):
                                for part in content:
                                    if isinstance(part, dict) and isinstance(part.get("text"), str):
                                        txt = part["text"].strip()
                                        if txt and not txt.startswith("<"):
                                            t = clean_title(txt)
                                            if t:
                                                return t
                        if rtype == "response_item" and isinstance(payload, dict) and payload.get("role") == "user":
                            content = payload.get("content")
                            if isinstance(content, list):
                                for part in content:
                                    if isinstance(part, dict) and isinstance(part.get("text"), str):
                                        txt = part["text"].strip()
                                        if txt and not txt.startswith("<environment_context") and not txt.startswith("# AGENTS.md"):
                                            t = clean_title(txt)
                                            if t:
                                                return t
            except OSError:
                pass
            return None

        def codex_dbs():
            home = codex_home()
            if not home.is_dir():
                return []
            items = []
            for p in home.glob("state_*.sqlite"):
                m = re.fullmatch(r"state_(\d+)\.sqlite", p.name)
                if m:
                    items.append((int(m.group(1)), p))
            items.sort(key=lambda x: x[0], reverse=True)
            return [p for _, p in items]

        def open_ro_sqlite(path_obj):
            try:
                return sqlite3.connect(path_obj.resolve().as_uri() + "?mode=ro", uri=True, timeout=0.4)
            except sqlite3.Error:
                return sqlite3.connect(str(path_obj), timeout=0.4)

        def query_codex_sqlite(val, is_prefix):
            matches = {}
            for db_path in codex_dbs():
                try:
                    with open_ro_sqlite(db_path) as db:
                        if is_prefix:
                            rows = db.execute(
                                "SELECT id, substr(COALESCE(NULLIF(title,''), first_user_message), 1, 240) "
                                "FROM threads WHERE id >= ? AND id < ? LIMIT 2",
                                (val, val + "g"),
                            ).fetchall()
                        else:
                            rows = db.execute(
                                "SELECT id, substr(COALESCE(NULLIF(title,''), first_user_message), 1, 240) "
                                "FROM threads WHERE id = ? LIMIT 1",
                                (val,),
                            ).fetchall()
                        for rid, rtitle in rows:
                            if rid:
                                matches.setdefault(rid.lower(), clean_title(rtitle))
                except sqlite3.Error:
                    continue
                if len(matches) > 1 or (matches and not is_prefix):
                    break
            return matches

        def find_codex_rollout(val, is_prefix):
            sessions = codex_home() / "sessions"
            if not sessions.is_dir():
                return []
            found = {}
            pat = re.compile(r"([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\.jsonl$", re.I)
            for root_dir, _, files in os.walk(sessions):
                for fn in files:
                    if not fn.endswith(".jsonl") or val.lower() not in fn.lower():
                        continue
                    m = pat.search(fn)
                    if not m:
                        continue
                    uid = m.group(1).lower()
                    if (is_prefix and uid.startswith(val.lower())) or (not is_prefix and uid == val.lower()):
                        full = pathlib.Path(root_dir) / fn
                        try:
                            if full.stat().st_size > 0:
                                found.setdefault(uid, full)
                        except OSError:
                            pass
                        if len(found) > 1:
                            return list(found.items())
            return list(found.items())

        def codex_index_title(uid):
            idx_file = codex_home() / "session_index.jsonl"
            if not idx_file.is_file():
                return None
            title = None
            try:
                with open(idx_file, "r", encoding="utf-8", errors="replace") as fh:
                    for line in fh:
                        try:
                            row = json.loads(line)
                        except ValueError:
                            continue
                        if isinstance(row, dict) and str(row.get("id", "")).lower() == uid.lower():
                            title = clean_title(row.get("thread_name") or row.get("title"))
            except OSError:
                pass
            return title

        if mode == "can_resume":
            uid = known_id.lower()
            ok = False
            if agent == "codex":
                ok = bool(find_codex_rollout(uid, False)) or (uid in query_codex_sqlite(uid, False))
            elif agent == "claude":
                ok = has_claude_transcript(uid, cwd_arg) is not None
            elif agent == "agy":
                dbf = agy_home() / "conversations" / (uid + ".db")
                try:
                    ok = dbf.is_file() and dbf.stat().st_size > 0
                except OSError:
                    ok = False
            print(json.dumps({"canResume": ok}))
            sys.exit(0)

        target_tty = tty_arg
        pane_pid = 0
        if pane_id and not target_tty:
            res = subprocess.run(
                ["tmux", "-L", "termish", "display-message", "-p", "-t", "=termish-" + pane_id + ":0.0", "#{pane_tty}\t#{pane_pid}"],
                stdin=subprocess.DEVNULL, capture_output=True, text=True
            )
            if res.returncode == 0 and res.stdout.strip():
                parts = res.stdout.strip().split("\t")
                if parts[0].startswith("/dev/"):
                    target_tty = parts[0]
                if len(parts) > 1 and parts[1].isdigit():
                    pane_pid = int(parts[1])

        tty_rdev = None
        if target_tty and target_tty.startswith("/dev/"):
            try:
                tty_rdev = os.stat(target_tty).st_rdev
            except OSError:
                tty_rdev = None

        btime = None
        try:
            for line in pathlib.Path("/proc/stat").read_text().splitlines():
                if line.startswith("btime "):
                    btime = float(line.split()[1])
                    break
        except OSError:
            pass
        try:
            clk_tck = float(os.sysconf("SC_CLK_TCK"))
        except (ValueError, OSError, AttributeError):
            clk_tck = 100.0

        uid_owner = os.getuid()
        proc_rows = {}
        children = {}
        for pdir in glob.glob("/proc/[0-9]*"):
            try:
                st = os.stat(pdir)
                if st.st_uid != uid_owner:
                    continue
                pid = int(os.path.basename(pdir))
                raw = pathlib.Path(pdir, "stat").read_text()
                after = raw.rsplit(")", 1)[1].split()
                ppid = int(after[1])
                pgrp = int(after[2])
                tty_nr = int(after[4])
                tpgid = int(after[5])
                start_ticks = int(after[19])
                start_sec = (btime + start_ticks / clk_tck) if btime is not None else None
                proc_rows[pid] = (ppid, pgrp, tty_nr, tpgid, start_sec)
                children.setdefault(ppid, []).append(pid)
            except (OSError, ValueError, IndexError):
                continue

        candidate_pids = []
        seen_pids = set()
        if tty_rdev is not None:
            for pid, (_, pgrp, tty_nr, tpgid, _) in proc_rows.items():
                if tty_nr == tty_rdev and tpgid > 0 and pgrp == tpgid:
                    seen_pids.add(pid)
                    candidate_pids.append(pid)
        if pane_pid > 0:
            stack = [pane_pid]
            while stack:
                cur = stack.pop()
                for ch in children.get(cur, []):
                    if ch not in seen_pids:
                        seen_pids.add(ch)
                        candidate_pids.append(ch)
                    stack.append(ch)
        if tty_rdev is not None and not candidate_pids:
            for pid, (_, _, tty_nr, _, _) in proc_rows.items():
                if tty_nr == tty_rdev and pid not in seen_pids:
                    seen_pids.add(pid)
                    candidate_pids.append(pid)

        open_paths = []
        for pid in candidate_pids:
            fd_dir = f"/proc/{pid}/fd"
            try:
                for entry in os.scandir(fd_dir):
                    try:
                        open_paths.append(os.readlink(entry.path))
                    except OSError:
                        continue
            except OSError:
                continue

        conv_id = None
        conv_title = None
        title_final = True
        verified = False

        if agent == "codex":
            rollouts = set()
            locks = set()
            roll_re = re.compile(r"^rollout-\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-([0-9a-fA-F-]{36})\.jsonl$")
            uuid_re = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
            for p in open_paths:
                name = os.path.basename(p)
                parent = os.path.basename(os.path.dirname(p))
                m = roll_re.match(name)
                if m and uuid_re.match(m.group(1)):
                    rollouts.add(m.group(1).lower())
                    continue
                if parent == "thread-writer-locks" and name.endswith(".lock"):
                    stem = name[:-5]
                    if uuid_re.match(stem):
                        locks.add(stem.lower())
            if len(rollouts) == 1:
                conv_id = next(iter(rollouts))
            elif not rollouts and len(locks) == 1:
                conv_id = next(iter(locks))
            if not conv_id and known_id:
                conv_id = known_id.lower()
            if not conv_id and prefix_arg:
                sq = query_codex_sqlite(prefix_arg.lower(), True)
                if len(sq) == 1:
                    conv_id, conv_title = next(iter(sq.items()))
                elif len(sq) == 0:
                    ro = find_codex_rollout(prefix_arg.lower(), True)
                    if len(ro) == 1:
                        conv_id = ro[0][0]
            if conv_id:
                sq = query_codex_sqlite(conv_id, False)
                if conv_id in sq:
                    verified = True
                    conv_title = conv_title or sq[conv_id]
                ro = find_codex_rollout(conv_id, False)
                if ro:
                    verified = True
                    if not conv_title:
                        conv_title = codex_index_title(conv_id) or extract_jsonl_prompt(ro[0][1])
                elif not conv_title:
                    conv_title = codex_index_title(conv_id)

        elif agent == "claude":
            sdir = claude_home() / "sessions"
            matched = []
            seen_ids = set()
            uuid_re = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
            for pid in candidate_pids:
                sfile = sdir / f"{pid}.json"
                if not sfile.is_file():
                    continue
                try:
                    meta = json.loads(sfile.read_text(encoding="utf-8"))
                except (OSError, ValueError):
                    continue
                if not isinstance(meta, dict):
                    continue
                rec_pid = meta.get("pid")
                if rec_pid is not None and int(rec_pid) != pid:
                    continue
                started_at = meta.get("startedAt")
                proc_info = proc_rows.get(pid)
                if started_at is not None and proc_info and proc_info[4] is not None:
                    rec_sec = float(started_at) / 1000.0 if float(started_at) > 1e11 else float(started_at)
                    if abs(rec_sec - proc_info[4]) > 45.0:
                        continue
                sid = str(meta.get("sessionId") or "").strip().lower()
                if uuid_re.match(sid) and sid not in seen_ids:
                    seen_ids.add(sid)
                    matched.append((sid, meta.get("cwd")))
            if len(matched) == 1:
                sid, mcwd = matched[0]
                tpath = has_claude_transcript(sid, mcwd or cwd_arg)
                if tpath is not None:
                    conv_id = sid
                    verified = True
                    conv_title = extract_jsonl_prompt(tpath)
            elif not matched and known_id:
                tpath = has_claude_transcript(known_id.lower(), cwd_arg)
                if tpath is not None:
                    conv_id = known_id.lower()
                    verified = True
                    conv_title = extract_jsonl_prompt(tpath)

        elif agent == "agy":
            presence = set()
            dbs = set()
            uuid_re = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
            for p in open_paths:
                name = os.path.basename(p)
                parent = os.path.basename(os.path.dirname(p))
                if parent == "presence" and name.endswith(".lock"):
                    stem = name[:-5]
                    if uuid_re.match(stem):
                        presence.add(stem.lower())
                        continue
                if parent == "conversations":
                    for suf in (".db", ".db-wal", ".db-shm"):
                        if name.endswith(suf):
                            stem = name[:-len(suf)]
                            if uuid_re.match(stem):
                                dbs.add(stem.lower())
                            break
            if len(presence) == 1:
                conv_id = next(iter(presence))
            elif not presence and len(dbs) == 1:
                conv_id = next(iter(dbs))
            if not conv_id and known_id:
                conv_id = known_id.lower()
            if conv_id:
                ah = agy_home()
                dbf = ah / "conversations" / (conv_id + ".db")
                try:
                    verified = dbf.is_file() and dbf.stat().st_size > 0
                except OSError:
                    verified = False
                sum_db = ah / "conversation_summaries.db"
                if sum_db.is_file():
                    try:
                        with open_ro_sqlite(sum_db) as db:
                            row = db.execute(
                                "SELECT substr(title, 1, 240), substr(preview, 1, 240) "
                                "FROM conversation_summaries WHERE conversation_id = ? LIMIT 1",
                                (conv_id,),
                            ).fetchone()
                            if row:
                                t = clean_title(row[0])
                                if t:
                                    conv_title = t
                                    title_final = True
                                else:
                                    p = clean_title(row[1])
                                    if p:
                                        conv_title = p
                                        title_final = False
                    except sqlite3.Error:
                        pass

        print(json.dumps({
            "conversationId": conv_id,
            "conversationTitle": conv_title,
            "titleIsFinal": title_final,
            "verifiedOnDisk": verified,
        }))
        """;

    private const string BatchWslInspectScript = """
        import glob, json, os, pathlib, re, sys

        req = json.loads(sys.stdin.read() or "{}")
        uid_owner = os.getuid()
        uuid_re = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
        roll_re = re.compile(r"^rollout-\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-([0-9a-fA-F-]{36})\.jsonl$")

        def claude_home():
            cfg = os.environ.get("CLAUDE_CONFIG_DIR", "")
            p = pathlib.Path(cfg) if cfg else (pathlib.Path.home() / ".claude")
            return p if p.is_absolute() else (pathlib.Path.home() / ".claude")

        def agy_home():
            cfg = os.environ.get("AGY_DATA_DIR", "")
            p = pathlib.Path(cfg) if cfg else (pathlib.Path.home() / ".gemini" / "antigravity-cli")
            return p if p.is_absolute() else (pathlib.Path.home() / ".gemini" / "antigravity-cli")

        btime = None
        try:
            for line in pathlib.Path("/proc/stat").read_text().splitlines():
                if line.startswith("btime "):
                    btime = float(line.split()[1])
                    break
        except OSError:
            pass
        try:
            clk_tck = float(os.sysconf("SC_CLK_TCK"))
        except (ValueError, OSError, AttributeError):
            clk_tck = 100.0

        tty_map = {}
        for tty_name, agent_name in req.items():
            if not re.fullmatch(r"/dev/pts/[0-9]{1,8}", tty_name):
                continue
            try:
                tty_map[os.stat(tty_name).st_rdev] = (tty_name, agent_name)
            except OSError:
                continue

        by_tty_pids = {v[0]: [] for v in tty_map.values()}
        proc_start = {}
        for pdir in glob.glob("/proc/[0-9]*"):
            try:
                if os.stat(pdir).st_uid != uid_owner:
                    continue
                pid = int(os.path.basename(pdir))
                after = pathlib.Path(pdir, "stat").read_text().rsplit(")", 1)[1].split()
                pgrp, tty_nr, tpgid, start_ticks = int(after[2]), int(after[4]), int(after[5]), int(after[19])
                if tty_nr in tty_map and tpgid > 0 and pgrp == tpgid:
                    by_tty_pids[tty_map[tty_nr][0]].append(pid)
                    proc_start[pid] = (btime + start_ticks / clk_tck) if btime is not None else None
            except (OSError, ValueError, IndexError):
                continue

        out = {}
        for _, (tty_name, agent_name) in tty_map.items():
            pids = by_tty_pids.get(tty_name, [])
            if not pids:
                continue
            fds = []
            for pid in pids:
                try:
                    for fd in os.scandir(f"/proc/{pid}/fd"):
                        try:
                            fds.append(os.readlink(fd.path))
                        except OSError:
                            pass
                except OSError:
                    pass
            if agent_name in ("codex", ""):
                rolls, locks = set(), set()
                for p in fds:
                    nm, par = os.path.basename(p), os.path.basename(os.path.dirname(p))
                    m = roll_re.match(nm)
                    if m and uuid_re.match(m.group(1)):
                        rolls.add(m.group(1).lower())
                    elif par == "thread-writer-locks" and nm.endswith(".lock") and uuid_re.match(nm[:-5]):
                        locks.add(nm[:-5].lower())
                cid = next(iter(rolls)) if len(rolls) == 1 else (next(iter(locks)) if not rolls and len(locks) == 1 else None)
                if cid:
                    out[tty_name] = {"agent": "codex", "id": cid}
                    continue
            if agent_name in ("agy", "antigravity", ""):
                pres, dbs = set(), set()
                for p in fds:
                    nm, par = os.path.basename(p), os.path.basename(os.path.dirname(p))
                    if par == "presence" and nm.endswith(".lock") and uuid_re.match(nm[:-5]):
                        pres.add(nm[:-5].lower())
                    elif par == "conversations":
                        for suf in (".db", ".db-wal", ".db-shm"):
                            if nm.endswith(suf) and uuid_re.match(nm[:-len(suf)]):
                                dbs.add(nm[:-len(suf)].lower())
                                break
                cid = next(iter(pres)) if len(pres) == 1 else (next(iter(dbs)) if not pres and len(dbs) == 1 else None)
                if cid and (agy_home() / "conversations" / (cid + ".db")).is_file():
                    out[tty_name] = {"agent": "agy", "id": cid}
                    continue
            if agent_name in ("claude", "claude-code", ""):
                ch = claude_home()
                sids = set()
                for pid in pids:
                    sf = ch / "sessions" / f"{pid}.json"
                    if not sf.is_file():
                        continue
                    try:
                        meta = json.loads(sf.read_text(encoding="utf-8"))
                    except (OSError, ValueError):
                        continue
                    if meta.get("pid") is not None and int(meta["pid"]) != pid:
                        continue
                    sa = meta.get("startedAt")
                    ps = proc_start.get(pid)
                    if sa is not None and ps is not None:
                        rs = float(sa) / 1000.0 if float(sa) > 1e11 else float(sa)
                        if abs(rs - ps) > 45.0:
                            continue
                    sid = str(meta.get("sessionId") or "").lower()
                    if uuid_re.match(sid):
                        sids.add(sid)
                if len(sids) == 1:
                    sid = next(iter(sids))
                    projs = ch / "projects"
                    if projs.is_dir() and any(( pathlib.Path(d.path) / (sid + ".jsonl") ).is_file() for d in os.scandir(projs) if d.is_dir()):
                        out[tty_name] = {"agent": "claude", "id": sid}

        print(json.dumps(out))
        """;

    public static CodexTitleMatch? ParseCodexTitle(string? terminalTitle, IReadOnlySet<string>? projectNames = null) =>
        CodexTerminalTitle.Parse(terminalTitle, projectNames);

    public static string? CleanClaudeTitle(string? terminalTitle, bool reportedStatus = true)
    {
        if (string.IsNullOrWhiteSpace(terminalTitle))
            return null;

        var span = terminalTitle.AsSpan().Trim();
        var hadClaudePrefix = false;

        if (span.StartsWith("✳ ".AsSpan(), StringComparison.Ordinal) ||
            span.StartsWith("◐ ".AsSpan(), StringComparison.Ordinal) ||
            span.StartsWith("● ".AsSpan(), StringComparison.Ordinal) ||
            span.StartsWith("✻ ".AsSpan(), StringComparison.Ordinal) ||
            span.StartsWith("✽ ".AsSpan(), StringComparison.Ordinal) ||
            span.StartsWith("✶ ".AsSpan(), StringComparison.Ordinal) ||
            span.StartsWith("✢ ".AsSpan(), StringComparison.Ordinal) ||
            span.StartsWith("· ".AsSpan(), StringComparison.Ordinal))
        {
            span = span[2..].TrimStart();
            hadClaudePrefix = true;
        }
        else if (span.Length >= 2 && IsSpinnerGlyph(span[0]) && char.IsWhiteSpace(span[1]))
        {
            span = span[2..].TrimStart();
            hadClaudePrefix = true;
        }

        if (!hadClaudePrefix && !reportedStatus)
            return null;

        while (span.Length >= 2 && IsSpinnerGlyph(span[0]) && char.IsWhiteSpace(span[1]))
            span = span[2..].TrimStart();

        var cleaned = FormatTitle(span.ToString());
        if (cleaned is null)
            return null;

        if (cleaned.Equals("Claude", StringComparison.OrdinalIgnoreCase) ||
            cleaned.Equals("Claude Code", StringComparison.OrdinalIgnoreCase) ||
            cleaned.Equals("claude-code", StringComparison.OrdinalIgnoreCase) ||
            cleaned.Equals("Mimpli", StringComparison.OrdinalIgnoreCase) ||
            cleaned.Equals("Termiable", StringComparison.OrdinalIgnoreCase) ||
            cleaned.Equals("Termiable Dev", StringComparison.OrdinalIgnoreCase))
        {
            return null;
        }

        return cleaned;
    }

    private static bool IsSpinnerGlyph(char c) =>
        (c >= '\u2800' && c <= '\u28FF') ||
        c is '✳' or '◐' or '◓' or '◑' or '◒' or '●' or '✻' or '✽' or '✶' or '✢' or '·' or '⠋' or '⠙' or '⠹' or '⠸' or '⠼' or '⠴' or '⠦' or '⠧' or '⠇' or '⠏';

    public static string? FormatTitle(string? raw, int maxLength = 64)
    {
        if (string.IsNullOrWhiteSpace(raw))
            return null;

        var parts = raw.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length == 0)
            return null;

        var compact = string.Join(' ', parts);
        var sb = new StringBuilder(compact.Length);
        foreach (var ch in compact)
        {
            if (!char.IsControl(ch))
                sb.Append(ch);
        }

        if (sb.Length == 0)
            return null;

        var result = sb.ToString().Trim();
        if (result.Length == 0)
            return null;

        return result.Length > maxLength && maxLength > 3
            ? result[..(maxLength - 3)] + "..."
            : result;
    }

    public static Guid? CodexThreadFromOpenFiles(IEnumerable<string> openPaths)
    {
        var rollouts = new HashSet<Guid>();
        var locks = new HashSet<Guid>();

        foreach (var rawPath in openPaths)
        {
            if (string.IsNullOrWhiteSpace(rawPath))
                continue;

            var normalized = rawPath.Replace('\\', '/');
            var slash = normalized.LastIndexOf('/');
            var name = slash >= 0 ? normalized[(slash + 1)..] : normalized;

            var rolloutMatch = CodexRolloutFileRegex().Match(name);
            if (rolloutMatch.Success && Guid.TryParse(rolloutMatch.Groups[1].Value, out var rolloutId))
            {
                rollouts.Add(rolloutId);
                continue;
            }

            if (slash > 0 && name.EndsWith(".lock", StringComparison.OrdinalIgnoreCase))
            {
                var parentSpan = normalized.AsSpan(0, slash);
                var parentSlash = parentSpan.LastIndexOf('/');
                var parent = parentSlash >= 0 ? parentSpan[(parentSlash + 1)..] : parentSpan;
                if (parent.Equals("thread-writer-locks", StringComparison.Ordinal) &&
                    Guid.TryParse(name.AsSpan(0, name.Length - 5), out var lockId))
                {
                    locks.Add(lockId);
                }
            }
        }

        if (rollouts.Count > 0)
            return rollouts.Count == 1 ? rollouts.First() : null;
        return locks.Count == 1 ? locks.First() : null;
    }

    public static Guid? AgyConversationFromOpenFiles(IEnumerable<string> openPaths)
    {
        var presenceIds = new HashSet<Guid>();
        var databaseIds = new HashSet<Guid>();

        foreach (var rawPath in openPaths)
        {
            if (string.IsNullOrWhiteSpace(rawPath))
                continue;

            var normalized = rawPath.Replace('\\', '/');
            var slash = normalized.LastIndexOf('/');
            if (slash <= 0)
                continue;

            var name = normalized[(slash + 1)..];
            var parentSpan = normalized.AsSpan(0, slash);
            var parentSlash = parentSpan.LastIndexOf('/');
            var parent = parentSpan[(parentSlash + 1)..];

            if (parent.Equals("presence", StringComparison.Ordinal) &&
                name.EndsWith(".lock", StringComparison.OrdinalIgnoreCase) &&
                Guid.TryParse(name.AsSpan(0, name.Length - 5), out var presenceId))
            {
                presenceIds.Add(presenceId);
                continue;
            }

            if (parent.Equals("conversations", StringComparison.Ordinal))
            {
                foreach (var suffix in new[] { ".db", ".db-wal", ".db-shm" })
                {
                    if (name.EndsWith(suffix, StringComparison.OrdinalIgnoreCase))
                    {
                        if (Guid.TryParse(name.AsSpan(0, name.Length - suffix.Length), out var dbId))
                            databaseIds.Add(dbId);
                        break;
                    }
                }
            }
        }

        if (presenceIds.Count > 0)
            return presenceIds.Count == 1 ? presenceIds.First() : null;
        return databaseIds.Count == 1 ? databaseIds.First() : null;
    }

    public static string EncodedClaudeProjectDirectory(string path)
    {
        if (string.IsNullOrEmpty(path))
            return "";

        var sb = new StringBuilder(path.Length);
        foreach (var rune in path.EnumerateRunes())
        {
            var v = rune.Value;
            var allowed = (v is >= '0' and <= '9') ||
                          (v is >= 'A' and <= 'Z') ||
                          (v is >= 'a' and <= 'z') ||
                          v == '-';
            sb.Append(allowed ? (char)v : '-');
        }
        return sb.ToString();
    }

    public static async Task<DiscoveredAgentIdentity> DiscoverAsync(
        ExecutionLocation location,
        IReadOnlyList<SshConnection> connections,
        SessionAgentKind agent,
        string? terminalTitle = null,
        int? shellPid = null,
        string? ttyDevice = null,
        Guid? paneId = null,
        string? knownConversationId = null,
        CancellationToken cancellation = default)
    {
        var projectNames = CodexTerminalTitle.ProjectNames(location.Directory);
        string? titleFromTerminal = null;
        string? codexIdHint = knownConversationId;
        string? codexPrefixHint = null;

        if (agent == SessionAgentKind.Codex)
        {
            var parsed = CodexTerminalTitle.Parse(terminalTitle, projectNames);
            switch (parsed?.Kind)
            {
                case CodexTitleKind.ThreadId:
                    codexIdHint = parsed.Value;
                    break;
                case CodexTitleKind.ThreadPrefix:
                    codexPrefixHint = parsed.Value;
                    break;
                case CodexTitleKind.Name:
                    titleFromTerminal = FormatTitle(parsed.Value);
                    break;
            }
        }
        else if (agent == SessionAgentKind.Claude)
        {
            titleFromTerminal = CleanClaudeTitle(terminalTitle, reportedStatus: true);
        }

        if (location.Kind is HostKind.Wsl or HostKind.Ssh)
        {
            var remote = await DiscoverRemoteAsync(
                location,
                connections,
                agent,
                ttyDevice,
                paneId,
                agent == SessionAgentKind.Codex ? codexIdHint : knownConversationId,
                codexPrefixHint,
                cancellation).ConfigureAwait(false);

            var mergedTitle = agent == SessionAgentKind.Claude
                ? (titleFromTerminal ?? remote.ConversationTitle)
                : (remote.ConversationTitle ?? titleFromTerminal);
            return remote with { ConversationTitle = mergedTitle };
        }

        return await Task.Run(() =>
            DiscoverLocal(location, agent, titleFromTerminal, shellPid, ttyDevice, codexIdHint ?? knownConversationId, codexPrefixHint),
            cancellation).ConfigureAwait(false);
    }

    public static async Task<Dictionary<string, SavedAgentConversation>> InspectWslConversationsAsync(
        ExecutionLocation location,
        IReadOnlyDictionary<string, SessionAgentKind?> ttyAgents,
        CancellationToken cancellation = default)
    {
        var result = new Dictionary<string, SavedAgentConversation>(StringComparer.Ordinal);
        if (location.Kind != HostKind.Wsl || ttyAgents.Count == 0)
            return result;

        try
        {
            var payload = ttyAgents.ToDictionary(
                kvp => kvp.Key,
                kvp => kvp.Value?.ToSlug() ?? "",
                StringComparer.Ordinal);
            var command = (location with { Directory = "~" }).Command([], "python3", "-c", BatchWslInspectScript);
            var stdout = await CommandRunner.Run(
                command,
                JsonSerializer.SerializeToUtf8Bytes(payload),
                seconds: 4,
                cancellation: cancellation).ConfigureAwait(false);

            using var doc = JsonDocument.Parse(stdout);
            if (doc.RootElement.ValueKind != JsonValueKind.Object)
                return result;

            foreach (var prop in doc.RootElement.EnumerateObject())
            {
                if (prop.Value.ValueKind != JsonValueKind.Object)
                    continue;
                var ag = prop.Value.TryGetProperty("agent", out var agEl) ? agEl.GetString() : null;
                var id = prop.Value.TryGetProperty("id", out var idEl) ? idEl.GetString() : null;
                if (!string.IsNullOrEmpty(ag) && !string.IsNullOrEmpty(id) && Guid.TryParse(id, out var parsed))
                    result[prop.Name] = new SavedAgentConversation(ag, parsed.ToString("D").ToLowerInvariant());
            }
        }
        catch
        {
            // Ignore transient WSL inspection failures.
        }
        return result;
    }

    public static bool CanResume(
        ExecutionLocation location,
        SavedAgentConversation? conversation,
        IReadOnlyList<SshConnection> connections) =>
        CanResumeAsync(location, conversation, connections).GetAwaiter().GetResult();

    public static async Task<bool> CanResumeAsync(
        ExecutionLocation location,
        SavedAgentConversation? conversation,
        IReadOnlyList<SshConnection> connections,
        CancellationToken cancellation = default)
    {
        if (conversation is null ||
            !SessionAgentKindExtensions.TryParse(conversation.Agent, out var agent) ||
            !Guid.TryParse(conversation.Id, out var parsedId))
        {
            return false;
        }

        var normalizedId = parsedId.ToString("D").ToLowerInvariant();

        if (location.Kind is HostKind.Wsl or HostKind.Ssh)
        {
            try
            {
                var home = location with { Directory = "~" };
                var cmd = home.Command(
                    connections,
                    "python3",
                    "-c",
                    RemoteProbeScript,
                    "can_resume",
                    agent.ToSlug(),
                    "",
                    "",
                    normalizedId,
                    "",
                    location.Directory);
                var output = await CommandRunner.Run(cmd, seconds: 5, cancellation: cancellation).ConfigureAwait(false);
                using var doc = JsonDocument.Parse(output);
                return doc.RootElement.TryGetProperty("canResume", out var ok) && ok.ValueKind == JsonValueKind.True;
            }
            catch
            {
                return false;
            }
        }

        return agent switch
        {
            SessionAgentKind.Codex => HasLocalCodexConversation(normalizedId),
            SessionAgentKind.Claude => FindLocalClaudeTranscript(normalizedId, location.Directory) is not null,
            SessionAgentKind.Agy => HasLocalAgyConversation(normalizedId),
            _ => false
        };
    }

    private static async Task<DiscoveredAgentIdentity> DiscoverRemoteAsync(
        ExecutionLocation location,
        IReadOnlyList<SshConnection> connections,
        SessionAgentKind agent,
        string? ttyDevice,
        Guid? paneId,
        string? knownId,
        string? prefixHint,
        CancellationToken cancellation)
    {
        try
        {
            var home = location with { Directory = "~" };
            var cmd = home.Command(
                connections,
                "python3",
                "-c",
                RemoteProbeScript,
                "discover",
                agent.ToSlug(),
                ttyDevice ?? "",
                paneId?.ToString("D") ?? "",
                knownId ?? "",
                prefixHint ?? "",
                location.Directory);
            var output = await CommandRunner.Run(cmd, seconds: 5, cancellation: cancellation).ConfigureAwait(false);
            using var doc = JsonDocument.Parse(output);
            var root = doc.RootElement;
            var id = root.TryGetProperty("conversationId", out var idEl) && idEl.ValueKind == JsonValueKind.String
                ? idEl.GetString()
                : null;
            var title = root.TryGetProperty("conversationTitle", out var tEl) && tEl.ValueKind == JsonValueKind.String
                ? FormatTitle(tEl.GetString())
                : null;
            var isFinal = !root.TryGetProperty("titleIsFinal", out var fEl) || fEl.ValueKind != JsonValueKind.False;
            var verified = root.TryGetProperty("verifiedOnDisk", out var vEl) && vEl.ValueKind == JsonValueKind.True;
            return new DiscoveredAgentIdentity(agent, id, title, isFinal, verified);
        }
        catch
        {
            return new DiscoveredAgentIdentity(agent, null, null, TitleIsFinal: false, VerifiedOnDisk: false);
        }
    }

    private static DiscoveredAgentIdentity DiscoverLocal(
        ExecutionLocation location,
        SessionAgentKind agent,
        string? titleFromTerminal,
        int? shellPid,
        string? ttyDevice,
        string? knownId,
        string? prefixHint)
    {
        var candidatePids = CollectLocalCandidatePids(shellPid, ttyDevice);

        return agent switch
        {
            SessionAgentKind.Codex => DiscoverLocalCodex(candidatePids, titleFromTerminal, knownId, prefixHint),
            SessionAgentKind.Claude => DiscoverLocalClaude(location.Directory, candidatePids, titleFromTerminal, knownId),
            SessionAgentKind.Agy => DiscoverLocalAgy(candidatePids, knownId),
            _ => new DiscoveredAgentIdentity(agent, null, titleFromTerminal)
        };
    }

    private static DiscoveredAgentIdentity DiscoverLocalCodex(
        IReadOnlyList<int> candidatePids,
        string? titleFromTerminal,
        string? knownId,
        string? prefixHint)
    {
        Guid? resolvedId = null;

        if (!OperatingSystem.IsWindows())
        {
            var openFiles = CollectPosixOpenFiles(candidatePids);
            resolvedId = CodexThreadFromOpenFiles(openFiles);
        }
        else if (candidatePids.Count > 0)
        {
            resolvedId = FindWindowsLockedCodexThread(candidatePids);
        }

        if (!resolvedId.HasValue && !string.IsNullOrWhiteSpace(knownId) && Guid.TryParse(knownId, out var parsedKnown))
            resolvedId = parsedKnown;

        string? sqliteTitle = null;
        if (!resolvedId.HasValue && CodexTerminalTitle.IsThreadPrefix(prefixHint))
        {
            var prefixMatches = QueryLocalCodexSqlite(prefixHint!, isPrefix: true);
            if (prefixMatches.Count == 1)
            {
                resolvedId = prefixMatches[0].Id;
                sqliteTitle = prefixMatches[0].Title;
            }
            else if (prefixMatches.Count == 0)
            {
                var fileMatches = FindLocalCodexRolloutFiles(prefixHint!, isPrefix: true);
                if (fileMatches.Count == 1)
                    resolvedId = fileMatches[0].Id;
            }
        }

        if (!resolvedId.HasValue)
            return new DiscoveredAgentIdentity(SessionAgentKind.Codex, null, titleFromTerminal, VerifiedOnDisk: false);

        var normalizedId = resolvedId.Value.ToString("D").ToLowerInvariant();
        var verified = false;

        var exactMatches = QueryLocalCodexSqlite(normalizedId, isPrefix: false);
        if (exactMatches.Count > 0)
        {
            verified = true;
            sqliteTitle ??= exactMatches[0].Title;
        }

        var rolloutFiles = FindLocalCodexRolloutFiles(normalizedId, isPrefix: false);
        if (rolloutFiles.Count > 0)
            verified = true;

        var title = sqliteTitle
            ?? ReadLocalCodexIndexTitle(normalizedId)
            ?? (rolloutFiles.Count > 0 ? ExtractPromptTitleFromJsonl(rolloutFiles[0].Path) : null)
            ?? titleFromTerminal;

        return new DiscoveredAgentIdentity(SessionAgentKind.Codex, normalizedId, title, TitleIsFinal: true, VerifiedOnDisk: verified);
    }

    private static DiscoveredAgentIdentity DiscoverLocalClaude(
        string workingDirectory,
        IReadOnlyList<int> candidatePids,
        string? titleFromTerminal,
        string? knownId)
    {
        var claudeHome = ResolveLocalClaudeHome();
        var sessionsDir = Path.Combine(claudeHome, "sessions");
        var matched = new List<(Guid Id, string? Cwd)>();
        var uniqueIds = new HashSet<Guid>();

        if (Directory.Exists(sessionsDir))
        {
            foreach (var pid in candidatePids)
            {
                if (pid <= 0) continue;
                var sessionFile = Path.Combine(sessionsDir, $"{pid}.json");
                if (!File.Exists(sessionFile)) continue;
                if (TryReadClaudeSessionMetadata(sessionFile, pid, out var sessionId, out var cwd) &&
                    uniqueIds.Add(sessionId))
                {
                    matched.Add((sessionId, cwd));
                }
            }
        }

        string? normalizedId = null;
        string? transcriptFile = null;

        if (matched.Count == 1)
        {
            var candidateId = matched[0].Id.ToString("D").ToLowerInvariant();
            transcriptFile = FindLocalClaudeTranscript(candidateId, matched[0].Cwd ?? workingDirectory);
            if (transcriptFile is not null)
                normalizedId = candidateId;
        }
        else if (matched.Count == 0 && !string.IsNullOrWhiteSpace(knownId) && Guid.TryParse(knownId, out var parsedKnown))
        {
            var candidateId = parsedKnown.ToString("D").ToLowerInvariant();
            transcriptFile = FindLocalClaudeTranscript(candidateId, workingDirectory);
            if (transcriptFile is not null)
                normalizedId = candidateId;
        }

        var title = titleFromTerminal ?? (transcriptFile is not null ? ExtractPromptTitleFromJsonl(transcriptFile) : null);
        return new DiscoveredAgentIdentity(
            SessionAgentKind.Claude,
            normalizedId,
            title,
            TitleIsFinal: titleFromTerminal is not null,
            VerifiedOnDisk: normalizedId is not null && transcriptFile is not null);
    }

    private static DiscoveredAgentIdentity DiscoverLocalAgy(
        IReadOnlyList<int> candidatePids,
        string? knownId)
    {
        Guid? resolvedId = null;
        if (!OperatingSystem.IsWindows())
        {
            var openFiles = CollectPosixOpenFiles(candidatePids);
            resolvedId = AgyConversationFromOpenFiles(openFiles);
        }
        else if (candidatePids.Count > 0)
        {
            resolvedId = FindWindowsLockedAgyConversation(candidatePids);
        }

        if (!resolvedId.HasValue && !string.IsNullOrWhiteSpace(knownId) && Guid.TryParse(knownId, out var parsedKnown))
            resolvedId = parsedKnown;

        if (!resolvedId.HasValue)
            return new DiscoveredAgentIdentity(SessionAgentKind.Agy, null, null, TitleIsFinal: false, VerifiedOnDisk: false);

        var normalizedId = resolvedId.Value.ToString("D").ToLowerInvariant();
        var verified = HasLocalAgyConversation(normalizedId);
        var summary = ReadLocalAgyTitle(normalizedId);

        return new DiscoveredAgentIdentity(
            SessionAgentKind.Agy,
            verified ? normalizedId : null,
            summary?.Text,
            TitleIsFinal: summary?.IsFinal ?? false,
            VerifiedOnDisk: verified);
    }

    public static AgyConversationTitle? ReadLocalAgyTitle(string conversationId)
    {
        if (!Guid.TryParse(conversationId, out var id))
            return null;

        var normalized = id.ToString("D").ToLowerInvariant();
        var summaryDb = Path.Combine(ResolveLocalAgyHome(), "conversation_summaries.db");
        using var reader = SqliteReader.TryOpen(summaryDb);
        if (reader is null)
            return null;

        var rows = reader.Query(
            "SELECT substr(title, 1, 240), substr(preview, 1, 240) FROM conversation_summaries WHERE conversation_id = ?1 LIMIT 1",
            row => (Title: row.GetString(0), Preview: row.GetString(1)),
            (1, normalized));

        if (rows.Count == 0)
            return null;

        if (FormatTitle(rows[0].Title) is { } finalTitle)
            return new AgyConversationTitle(finalTitle, IsFinal: true);
        if (FormatTitle(rows[0].Preview) is { } previewTitle)
            return new AgyConversationTitle(previewTitle, IsFinal: false);
        return null;
    }

    private static bool TryReadClaudeSessionMetadata(string filePath, int expectedPid, out Guid sessionId, out string? cwd)
    {
        sessionId = Guid.Empty;
        cwd = null;
        try
        {
            var info = new FileInfo(filePath);
            if (!info.Exists || info.Length is <= 0 or > 262_144)
                return false;

            using var doc = JsonDocument.Parse(File.ReadAllBytes(filePath));
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
                return false;

            if (root.TryGetProperty("pid", out var pidEl) && pidEl.TryGetInt32(out var recordedPid) && recordedPid != expectedPid)
                return false;

            if (root.TryGetProperty("startedAt", out var startEl) && startEl.TryGetDouble(out var recordedStart))
            {
                var recordedSeconds = recordedStart > 1e11 ? recordedStart / 1000.0 : recordedStart;
                var liveStartSeconds = TryGetProcessStartEpochSeconds(expectedPid);
                if (liveStartSeconds.HasValue && Math.Abs(recordedSeconds - liveStartSeconds.Value) > MaxClaudeStartSkewSeconds)
                    return false;
            }

            if (!root.TryGetProperty("sessionId", out var sidEl) ||
                sidEl.ValueKind != JsonValueKind.String ||
                !Guid.TryParse(sidEl.GetString(), out sessionId))
            {
                return false;
            }

            cwd = root.TryGetProperty("cwd", out var cwdEl) && cwdEl.ValueKind == JsonValueKind.String
                ? cwdEl.GetString()
                : null;
            return true;
        }
        catch
        {
            return false;
        }
    }

    private static string? FindLocalClaudeTranscript(string normalizedUuid, string? cwdHint)
    {
        var projectsDir = Path.Combine(ResolveLocalClaudeHome(), "projects");
        if (!Directory.Exists(projectsDir))
            return null;

        var fileName = normalizedUuid + ".jsonl";
        if (!string.IsNullOrWhiteSpace(cwdHint))
        {
            var candidates = new HashSet<string>(StringComparer.Ordinal) { cwdHint };
            try
            {
                var resolved = new DirectoryInfo(cwdHint).ResolveLinkTarget(returnFinalTarget: true)?.FullName;
                if (!string.IsNullOrEmpty(resolved))
                    candidates.Add(resolved);
            }
            catch { }

            foreach (var candidate in candidates)
            {
                var direct = Path.Combine(projectsDir, EncodedClaudeProjectDirectory(candidate), fileName);
                if (IsNonEmptyFile(direct))
                    return direct;
            }
        }

        try
        {
            foreach (var dir in Directory.EnumerateDirectories(projectsDir))
            {
                var candidate = Path.Combine(dir, fileName);
                if (IsNonEmptyFile(candidate))
                    return candidate;
            }
        }
        catch
        {
            // Ignore unreadable project subdirectories.
        }
        return null;
    }

    private static bool HasLocalAgyConversation(string normalizedUuid)
    {
        var dbPath = Path.Combine(ResolveLocalAgyHome(), "conversations", normalizedUuid + ".db");
        return IsNonEmptyFile(dbPath);
    }

    private static bool HasLocalCodexConversation(string normalizedUuid)
    {
        if (FindLocalCodexRolloutFiles(normalizedUuid, isPrefix: false).Count > 0)
            return true;
        return QueryLocalCodexSqlite(normalizedUuid, isPrefix: false).Count > 0;
    }

    private static List<(Guid Id, string? Title)> QueryLocalCodexSqlite(string parameter, bool isPrefix)
    {
        var home = ResolveLocalCodexHome();
        if (!Directory.Exists(home))
            return [];

        var dbFiles = Directory.EnumerateFiles(home, "state_*.sqlite")
            .Select(path =>
            {
                var stem = Path.GetFileNameWithoutExtension(path);
                return (Path: path, Version: stem.Length > 6 && int.TryParse(stem[6..], out var v) ? v : -1);
            })
            .Where(item => item.Version >= 0)
            .OrderByDescending(item => item.Version);

        var matches = new Dictionary<Guid, (Guid Id, string? Title)>();
        var sql = "SELECT id, substr(COALESCE(NULLIF(title,''), first_user_message), 1, 240) FROM threads WHERE " +
                  (isPrefix ? "id >= ?1 AND id < ?1 || 'g' LIMIT 2" : "id = ?1 LIMIT 1");
        var normalizedParam = parameter.ToLowerInvariant();

        foreach (var db in dbFiles)
        {
            using var reader = SqliteReader.TryOpen(db.Path);
            if (reader is null)
                continue;

            var rows = reader.Query(
                sql,
                row => (RawId: row.GetString(0), RawTitle: row.GetString(1)),
                (1, normalizedParam));

            foreach (var (rawId, rawTitle) in rows)
            {
                if (Guid.TryParse(rawId, out var id))
                    matches.TryAdd(id, (id, FormatTitle(rawTitle)));
            }

            if (matches.Count > 1 || (matches.Count > 0 && !isPrefix))
                break;
        }

        return [.. matches.Values];
    }

    private static List<(Guid Id, string Path)> FindLocalCodexRolloutFiles(string value, bool isPrefix)
    {
        var sessionsDir = Path.Combine(ResolveLocalCodexHome(), "sessions");
        if (!Directory.Exists(sessionsDir))
            return [];

        var found = new Dictionary<Guid, string>();
        try
        {
            var options = new EnumerationOptions
            {
                RecurseSubdirectories = true,
                IgnoreInaccessible = true,
                AttributesToSkip = FileAttributes.ReparsePoint
            };

            foreach (var file in Directory.EnumerateFiles(sessionsDir, $"*{value}*.jsonl", options))
            {
                var match = TrailingUuidJsonlRegex().Match(Path.GetFileName(file));
                if (!match.Success || !Guid.TryParse(match.Groups[1].Value, out var id))
                    continue;

                var idText = id.ToString("D");
                var hit = isPrefix
                    ? idText.StartsWith(value, StringComparison.OrdinalIgnoreCase)
                    : idText.Equals(value, StringComparison.OrdinalIgnoreCase);

                if (hit && IsNonEmptyFile(file))
                {
                    found.TryAdd(id, file);
                    if (found.Count > 1)
                        break;
                }
            }
        }
        catch
        {
            // Ignore filesystem enumeration failures.
        }

        return found.Select(kvp => (kvp.Key, kvp.Value)).ToList();
    }

    private static string? ReadLocalCodexIndexTitle(string normalizedUuid)
    {
        var indexPath = Path.Combine(ResolveLocalCodexHome(), "session_index.jsonl");
        if (!File.Exists(indexPath))
            return null;

        string? title = null;
        try
        {
            using var stream = new FileStream(indexPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            using var reader = new StreamReader(stream, Encoding.UTF8);
            while (reader.ReadLine() is { } line)
            {
                if (!line.Contains(normalizedUuid, StringComparison.OrdinalIgnoreCase))
                    continue;
                try
                {
                    using var doc = JsonDocument.Parse(line);
                    var root = doc.RootElement;
                    if (root.ValueKind == JsonValueKind.Object &&
                        root.TryGetProperty("id", out var idEl) &&
                        string.Equals(idEl.GetString(), normalizedUuid, StringComparison.OrdinalIgnoreCase))
                    {
                        var candidate = root.TryGetProperty("thread_name", out var tn) ? tn.GetString()
                            : (root.TryGetProperty("title", out var tl) ? tl.GetString() : null);
                        if (FormatTitle(candidate) is { } formatted)
                            title = formatted;
                    }
                }
                catch (JsonException) { }
            }
        }
        catch
        {
            // Ignore concurrent writes.
        }
        return title;
    }

    private static string? ExtractPromptTitleFromJsonl(string filePath)
    {
        try
        {
            using var stream = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            using var reader = new StreamReader(stream, Encoding.UTF8);
            for (var lineIndex = 0; lineIndex < 80 && reader.ReadLine() is { } line; lineIndex++)
            {
                if (string.IsNullOrWhiteSpace(line))
                    continue;
                try
                {
                    using var doc = JsonDocument.Parse(line);
                    var root = doc.RootElement;
                    if (root.ValueKind != JsonValueKind.Object)
                        continue;

                    var type = root.TryGetProperty("type", out var typeEl) && typeEl.ValueKind == JsonValueKind.String
                        ? typeEl.GetString()
                        : null;

                    if (type == "session_meta" &&
                        root.TryGetProperty("payload", out var metaPayload) &&
                        metaPayload.ValueKind == JsonValueKind.Object)
                    {
                        var metaTitle = metaPayload.TryGetProperty("title", out var mt) && mt.ValueKind == JsonValueKind.String
                            ? mt.GetString()
                            : (metaPayload.TryGetProperty("name", out var mn) && mn.ValueKind == JsonValueKind.String ? mn.GetString() : null);
                        if (FormatTitle(metaTitle) is { } cleanedMeta)
                            return cleanedMeta;
                    }

                    if (type == "event_msg" &&
                        root.TryGetProperty("payload", out var eventPayload) &&
                        eventPayload.ValueKind == JsonValueKind.Object &&
                        eventPayload.TryGetProperty("type", out var evType) &&
                        evType.GetString() == "user_message" &&
                        eventPayload.TryGetProperty("message", out var msgEl) &&
                        msgEl.ValueKind == JsonValueKind.String &&
                        FormatTitle(msgEl.GetString()) is { } cleanedMsg)
                    {
                        return cleanedMsg;
                    }

                    if (type == "user" &&
                        root.TryGetProperty("message", out var claudeMsg) &&
                        claudeMsg.ValueKind == JsonValueKind.Object &&
                        claudeMsg.TryGetProperty("content", out var claudeContent))
                    {
                        if (ExtractUserContentText(claudeContent) is { } cleanedClaude)
                            return cleanedClaude;
                    }

                    if (type == "response_item" &&
                        root.TryGetProperty("payload", out var itemPayload) &&
                        itemPayload.ValueKind == JsonValueKind.Object &&
                        itemPayload.TryGetProperty("role", out var roleEl) &&
                        roleEl.GetString() == "user" &&
                        itemPayload.TryGetProperty("content", out var itemContent))
                    {
                        if (ExtractUserContentText(itemContent) is { } cleanedItem)
                            return cleanedItem;
                    }
                }
                catch (JsonException)
                {
                    // Skip malformed JSON line.
                }
            }
        }
        catch
        {
            // Ignore IO races.
        }
        return null;
    }

    private static string? ExtractUserContentText(JsonElement content)
    {
        if (content.ValueKind == JsonValueKind.String)
        {
            var raw = content.GetString()?.Trim();
            if (!string.IsNullOrEmpty(raw) && !IsSystemContextBlock(raw))
                return FormatTitle(raw);
        }
        else if (content.ValueKind == JsonValueKind.Array)
        {
            foreach (var part in content.EnumerateArray())
            {
                if (part.ValueKind == JsonValueKind.Object &&
                    part.TryGetProperty("text", out var textEl) &&
                    textEl.ValueKind == JsonValueKind.String)
                {
                    var raw = textEl.GetString()?.Trim();
                    if (!string.IsNullOrEmpty(raw) && !IsSystemContextBlock(raw) && FormatTitle(raw) is { } formatted)
                        return formatted;
                }
            }
        }
        return null;
    }

    private static bool IsSystemContextBlock(string text) =>
        text.StartsWith("<environment_context", StringComparison.OrdinalIgnoreCase) ||
        text.StartsWith("<user_instructions", StringComparison.OrdinalIgnoreCase) ||
        text.StartsWith("<permissions", StringComparison.OrdinalIgnoreCase) ||
        text.StartsWith("<system", StringComparison.OrdinalIgnoreCase) ||
        text.StartsWith("# AGENTS.md", StringComparison.OrdinalIgnoreCase);

    private static string ResolveLocalCodexHome()
    {
        var env = Environment.GetEnvironmentVariable("CODEX_HOME");
        if (!string.IsNullOrWhiteSpace(env) && Path.IsPathFullyQualified(env))
            return env;
        return Path.Combine(ExecutionLocation.Home.Directory, ".codex");
    }

    private static string ResolveLocalClaudeHome()
    {
        var env = Environment.GetEnvironmentVariable("CLAUDE_CONFIG_DIR");
        if (!string.IsNullOrWhiteSpace(env) && Path.IsPathFullyQualified(env))
            return env;
        return Path.Combine(ExecutionLocation.Home.Directory, ".claude");
    }

    private static string ResolveLocalAgyHome()
    {
        var env = Environment.GetEnvironmentVariable("AGY_DATA_DIR");
        if (!string.IsNullOrWhiteSpace(env) && Path.IsPathFullyQualified(env))
            return env;
        return Path.Combine(ExecutionLocation.Home.Directory, ".gemini", "antigravity-cli");
    }

    private static bool IsNonEmptyFile(string path)
    {
        try
        {
            var info = new FileInfo(path);
            return info.Exists && info.Length > 0;
        }
        catch
        {
            return false;
        }
    }

    private static IReadOnlyList<int> CollectLocalCandidatePids(int? shellPid, string? ttyDevice)
    {
        if (OperatingSystem.IsWindows())
            return shellPid is > 0 ? CollectWindowsProcessTree(shellPid.Value) : [];

        if (OperatingSystem.IsLinux())
            return CollectLinuxCandidatePids(shellPid, ttyDevice);

        return shellPid is > 0 ? [shellPid.Value] : [];
    }

    private static List<int> CollectLinuxCandidatePids(int? shellPid, string? ttyDevice)
    {
        var result = new List<int>();
        var seen = new HashSet<int>();
        if (!Directory.Exists("/proc"))
            return shellPid is > 0 ? [shellPid.Value] : result;

        var resolvedTty = ttyDevice;
        if (string.IsNullOrWhiteSpace(resolvedTty) && shellPid is > 0)
        {
            try
            {
                var fd0 = $"/proc/{shellPid.Value}/fd/0";
                var link = File.ResolveLinkTarget(fd0, returnFinalTarget: false)?.FullName;
                if (link is not null && link.StartsWith("/dev/pts/", StringComparison.Ordinal))
                    resolvedTty = link;
            }
            catch { }
        }

        int? targetTtyNr = null;
        if (shellPid is > 0 && TryReadLinuxProcStat(shellPid.Value, out _, out _, out var shellTtyNr, out _, out _) && shellTtyNr > 0)
        {
            targetTtyNr = shellTtyNr;
        }
        else if (!string.IsNullOrWhiteSpace(resolvedTty) &&
                 resolvedTty.StartsWith("/dev/pts/", StringComparison.Ordinal) &&
                 int.TryParse(resolvedTty["/dev/pts/".Length..], NumberStyles.None, CultureInfo.InvariantCulture, out var ptsMinor))
        {
            // Linux devpts major 136..143: makedev(136 + (minor >> 8), minor & 0xff)
            var major = 136 + (ptsMinor >> 8);
            var minor = ptsMinor & 0xFF;
            targetTtyNr = (major << 8) | minor | ((ptsMinor & ~0xFF) << 12);
        }

        var childrenByParent = new Dictionary<int, List<int>>();
        var foregroundOnTty = new List<int>();
        var allOnTty = new List<int>();

        try
        {
            foreach (var dir in Directory.EnumerateDirectories("/proc"))
            {
                var leaf = Path.GetFileName(dir);
                if (!int.TryParse(leaf, NumberStyles.None, CultureInfo.InvariantCulture, out var pid) || pid <= 0)
                    continue;

                if (!TryReadLinuxProcStat(pid, out var ppid, out var pgrp, out var ttyNr, out var tpgid, out _))
                    continue;

                if (!childrenByParent.TryGetValue(ppid, out var kids))
                {
                    kids = [];
                    childrenByParent[ppid] = kids;
                }
                kids.Add(pid);

                if (targetTtyNr.HasValue && ttyNr == targetTtyNr.Value)
                {
                    allOnTty.Add(pid);
                    if (tpgid > 0 && pgrp == tpgid)
                        foregroundOnTty.Add(pid);
                }
            }
        }
        catch
        {
            // Ignore concurrent /proc mutations.
        }

        foreach (var fg in foregroundOnTty)
        {
            if (seen.Add(fg))
                result.Add(fg);
        }

        if (shellPid is > 0)
        {
            var stack = new Stack<int>();
            stack.Push(shellPid.Value);
            while (stack.Count > 0)
            {
                var current = stack.Pop();
                if (seen.Add(current))
                    result.Add(current);
                if (childrenByParent.TryGetValue(current, out var kids))
                {
                    foreach (var kid in kids)
                        stack.Push(kid);
                }
            }
        }

        if (result.Count == 0)
        {
            foreach (var pid in allOnTty)
            {
                if (seen.Add(pid))
                    result.Add(pid);
            }
        }

        return result;
    }

    private static List<string> CollectPosixOpenFiles(IReadOnlyList<int> pids)
    {
        var paths = new List<string>();
        if (!OperatingSystem.IsLinux() || pids.Count == 0)
            return paths;

        foreach (var pid in pids)
        {
            var fdDir = $"/proc/{pid}/fd";
            if (!Directory.Exists(fdDir))
                continue;

            try
            {
                foreach (var entry in Directory.EnumerateFileSystemEntries(fdDir))
                {
                    try
                    {
                        var target = File.ResolveLinkTarget(entry, returnFinalTarget: false)?.FullName;
                        if (!string.IsNullOrEmpty(target))
                            paths.Add(target);
                    }
                    catch
                    {
                        // FD closed concurrently or socket/pipe pseudo-link.
                    }
                }
            }
            catch
            {
                // Process exited or permission denied.
            }
        }
        return paths;
    }

    private static bool TryReadLinuxProcStat(
        int pid,
        out int ppid,
        out int pgrp,
        out int ttyNr,
        out int tpgid,
        out long startTicks)
    {
        ppid = pgrp = ttyNr = tpgid = 0;
        startTicks = 0;
        try
        {
            var text = File.ReadAllText($"/proc/{pid}/stat");
            var closeParen = text.LastIndexOf(')');
            if (closeParen < 0 || closeParen + 2 >= text.Length)
                return false;

            var fields = text[(closeParen + 2)..].Split(' ', StringSplitOptions.RemoveEmptyEntries);
            if (fields.Length < 20)
                return false;

            return int.TryParse(fields[1], NumberStyles.Integer, CultureInfo.InvariantCulture, out ppid) &&
                   int.TryParse(fields[2], NumberStyles.Integer, CultureInfo.InvariantCulture, out pgrp) &&
                   int.TryParse(fields[4], NumberStyles.Integer, CultureInfo.InvariantCulture, out ttyNr) &&
                   int.TryParse(fields[5], NumberStyles.Integer, CultureInfo.InvariantCulture, out tpgid) &&
                   long.TryParse(fields[19], NumberStyles.Integer, CultureInfo.InvariantCulture, out startTicks);
        }
        catch
        {
            return false;
        }
    }

    private static double? TryGetProcessStartEpochSeconds(int pid)
    {
        try
        {
            if (OperatingSystem.IsWindows())
            {
                using var proc = Process.GetProcessById(pid);
                return new DateTimeOffset(proc.StartTime.ToUniversalTime()).ToUnixTimeMilliseconds() / 1000.0;
            }

            if (OperatingSystem.IsLinux() &&
                TryReadLinuxProcStat(pid, out _, out _, out _, out _, out var startTicks) &&
                TryGetLinuxBootTimeSeconds(out var btime))
            {
                return btime + (startTicks / GetLinuxClockTicksPerSecond());
            }
        }
        catch
        {
            // Process may have exited or lacked access.
        }
        return null;
    }

    private static double? cachedLinuxBootTime;
    private static double? cachedLinuxClkTck;

    private static bool TryGetLinuxBootTimeSeconds(out double bootTime)
    {
        if (cachedLinuxBootTime.HasValue)
        {
            bootTime = cachedLinuxBootTime.Value;
            return true;
        }
        bootTime = 0;
        try
        {
            foreach (var line in File.ReadLines("/proc/stat"))
            {
                if (line.StartsWith("btime ", StringComparison.Ordinal) &&
                    double.TryParse(line.AsSpan(6).Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out var parsed))
                {
                    cachedLinuxBootTime = parsed;
                    bootTime = parsed;
                    return true;
                }
            }
        }
        catch { }
        return false;
    }

    private static double GetLinuxClockTicksPerSecond()
    {
        if (cachedLinuxClkTck.HasValue)
            return cachedLinuxClkTck.Value;

        const int SC_CLK_TCK = 2;
        double value = 100.0;
        try
        {
            var raw = PosixNative.Sysconf(SC_CLK_TCK);
            if (raw > 0)
                value = raw;
        }
        catch { }
        cachedLinuxClkTck = value;
        return value;
    }

    private static List<int> CollectWindowsProcessTree(int rootPid)
    {
        var result = new List<int>();
        if (!OperatingSystem.IsWindows() || rootPid <= 0)
            return result;

        var snapshot = Win32Native.CreateToolhelp32Snapshot(Win32Native.TH32CS_SNAPPROCESS, 0);
        if (snapshot == Win32Native.INVALID_HANDLE_VALUE || snapshot == 0)
            return [rootPid];

        try
        {
            var childrenByParent = new Dictionary<int, List<int>>();
            var entry = new Win32Native.PROCESSENTRY32W { dwSize = (uint)Marshal.SizeOf<Win32Native.PROCESSENTRY32W>() };
            if (Win32Native.Process32FirstW(snapshot, ref entry))
            {
                do
                {
                    var pid = (int)entry.th32ProcessID;
                    var ppid = (int)entry.th32ParentProcessID;
                    if (pid > 0)
                    {
                        if (!childrenByParent.TryGetValue(ppid, out var list))
                        {
                            list = [];
                            childrenByParent[ppid] = list;
                        }
                        list.Add(pid);
                    }
                }
                while (Win32Native.Process32NextW(snapshot, ref entry));
            }

            var seen = new HashSet<int>();
            var stack = new Stack<int>();
            stack.Push(rootPid);
            while (stack.Count > 0)
            {
                var current = stack.Pop();
                if (!seen.Add(current))
                    continue;
                result.Add(current);
                if (childrenByParent.TryGetValue(current, out var kids))
                {
                    foreach (var kid in kids)
                        stack.Push(kid);
                }
            }
        }
        finally
        {
            _ = Win32Native.CloseHandle(snapshot);
        }
        return result;
    }

    private static Guid? FindWindowsLockedAgyConversation(IReadOnlyList<int> candidatePids)
    {
        var pidSet = new HashSet<int>(candidatePids);
        var agyHome = ResolveLocalAgyHome();

        var presenceDir = Path.Combine(agyHome, "presence");
        var presenceHits = new HashSet<Guid>();
        if (Directory.Exists(presenceDir))
        {
            var lockFiles = new DirectoryInfo(presenceDir)
                .EnumerateFiles("*.lock")
                .OrderByDescending(f => f.LastWriteTimeUtc)
                .Take(16);

            foreach (var file in lockFiles)
            {
                var stem = Path.GetFileNameWithoutExtension(file.Name);
                if (!Guid.TryParse(stem, out var id))
                    continue;

                if (WindowsFileHeldByAnyPid(file.FullName, pidSet) || LockFileMentionsAnyPid(file.FullName, pidSet))
                    presenceHits.Add(id);
            }
        }

        if (presenceHits.Count > 0)
            return presenceHits.Count == 1 ? presenceHits.First() : null;

        var convDir = Path.Combine(agyHome, "conversations");
        var dbHits = new HashSet<Guid>();
        if (Directory.Exists(convDir))
        {
            var recentDbs = new DirectoryInfo(convDir)
                .EnumerateFiles("*.db")
                .OrderByDescending(f => f.LastWriteTimeUtc)
                .Take(12);

            foreach (var dbFile in recentDbs)
            {
                var stem = Path.GetFileNameWithoutExtension(dbFile.Name);
                if (!Guid.TryParse(stem, out var id))
                    continue;

                if (WindowsFileHeldByAnyPid(dbFile.FullName, pidSet) ||
                    WindowsFileHeldByAnyPid(dbFile.FullName + "-wal", pidSet))
                {
                    dbHits.Add(id);
                }
            }
        }

        return dbHits.Count == 1 ? dbHits.First() : null;
    }

    private static Guid? FindWindowsLockedCodexThread(IReadOnlyList<int> candidatePids)
    {
        var pidSet = new HashSet<int>(candidatePids);
        var codexHome = ResolveLocalCodexHome();

        var sessionsDir = Path.Combine(codexHome, "sessions");
        var rolloutHits = new HashSet<Guid>();
        if (Directory.Exists(sessionsDir))
        {
            try
            {
                var recentRollouts = new DirectoryInfo(sessionsDir)
                    .EnumerateFiles("rollout-*.jsonl", new EnumerationOptions { RecurseSubdirectories = true, IgnoreInaccessible = true })
                    .Where(f => f.LastWriteTimeUtc >= DateTime.UtcNow.AddDays(-2))
                    .OrderByDescending(f => f.LastWriteTimeUtc)
                    .Take(12);

                foreach (var file in recentRollouts)
                {
                    var match = CodexRolloutFileRegex().Match(file.Name);
                    if (match.Success &&
                        Guid.TryParse(match.Groups[1].Value, out var id) &&
                        WindowsFileHeldByAnyPid(file.FullName, pidSet))
                    {
                        rolloutHits.Add(id);
                    }
                }
            }
            catch { }
        }

        if (rolloutHits.Count > 0)
            return rolloutHits.Count == 1 ? rolloutHits.First() : null;

        var locksDir = Path.Combine(codexHome, "thread-writer-locks");
        var lockHits = new HashSet<Guid>();
        if (Directory.Exists(locksDir))
        {
            var locks = new DirectoryInfo(locksDir)
                .EnumerateFiles("*.lock")
                .OrderByDescending(f => f.LastWriteTimeUtc)
                .Take(16);

            foreach (var file in locks)
            {
                var stem = Path.GetFileNameWithoutExtension(file.Name);
                if (Guid.TryParse(stem, out var id) &&
                    (WindowsFileHeldByAnyPid(file.FullName, pidSet) || LockFileMentionsAnyPid(file.FullName, pidSet)))
                {
                    lockHits.Add(id);
                }
            }
        }

        return lockHits.Count == 1 ? lockHits.First() : null;
    }

    private static bool LockFileMentionsAnyPid(string filePath, HashSet<int> pidSet)
    {
        try
        {
            using var stream = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            if (stream.Length is <= 0 or > 16384)
                return false;
            using var reader = new StreamReader(stream, Encoding.UTF8);
            var text = reader.ReadToEnd().Trim();
            if (int.TryParse(text, NumberStyles.Integer, CultureInfo.InvariantCulture, out var plainPid))
                return pidSet.Contains(plainPid);

            using var doc = JsonDocument.Parse(text);
            if (doc.RootElement.ValueKind == JsonValueKind.Object &&
                doc.RootElement.TryGetProperty("pid", out var pidEl) &&
                pidEl.TryGetInt32(out var jsonPid))
            {
                return pidSet.Contains(jsonPid);
            }
        }
        catch
        {
            // File may be exclusively locked without FileShare.Read; Restart Manager handles that path.
        }
        return false;
    }

    private static bool WindowsFileHeldByAnyPid(string filePath, HashSet<int> pidSet)
    {
        if (!OperatingSystem.IsWindows() || !File.Exists(filePath))
            return false;

        var sessionKey = Guid.NewGuid().ToString("N");
        if (Win32Native.RmStartSession(out var handle, 0, sessionKey) != 0)
            return false;

        try
        {
            string[] resources = [filePath];
            if (Win32Native.RmRegisterResources(handle, 1, resources, 0, null, 0, null) != 0)
                return false;

            uint needed = 0;
            uint count = 0;
            uint rebootReasons = 0;
            var rc = Win32Native.RmGetList(handle, out needed, ref count, null, ref rebootReasons);
            if (rc == Win32Native.ERROR_MORE_DATA && needed > 0)
            {
                count = needed;
                var infos = new Win32Native.RM_PROCESS_INFO[count];
                rc = Win32Native.RmGetList(handle, out needed, ref count, infos, ref rebootReasons);
                if (rc == 0)
                {
                    for (var i = 0; i < count; i++)
                    {
                        if (pidSet.Contains(infos[i].Process.dwProcessId))
                            return true;
                    }
                }
            }
        }
        catch
        {
            // Restart Manager unavailable or timed out.
        }
        finally
        {
            _ = Win32Native.RmEndSession(handle);
        }
        return false;
    }

    private static class PosixNative
    {
        [DllImport("libc", EntryPoint = "sysconf", CallingConvention = CallingConvention.Cdecl)]
        internal static extern long Sysconf(int name);
    }

    private static class Win32Native
    {
        internal const uint TH32CS_SNAPPROCESS = 0x00000002;
        internal const int ERROR_MORE_DATA = 234;
        internal static readonly nint INVALID_HANDLE_VALUE = -1;

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        internal struct PROCESSENTRY32W
        {
            public uint dwSize;
            public uint cntUsage;
            public uint th32ProcessID;
            public nint th32DefaultHeapID;
            public uint th32ModuleID;
            public uint cntThreads;
            public uint th32ParentProcessID;
            public int pcPriClassBase;
            public uint dwFlags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
            public string szExeFile;
        }

        [StructLayout(LayoutKind.Sequential)]
        internal struct FILETIME
        {
            public uint dwLowDateTime;
            public uint dwHighDateTime;
        }

        [StructLayout(LayoutKind.Sequential)]
        internal struct RM_UNIQUE_PROCESS
        {
            public int dwProcessId;
            public FILETIME ProcessStartTime;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        internal struct RM_PROCESS_INFO
        {
            public RM_UNIQUE_PROCESS Process;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
            public string strAppName;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)]
            public string strServiceShortName;
            public int ApplicationType;
            public uint AppStatus;
            public uint TSSessionId;
            [MarshalAs(UnmanagedType.Bool)]
            public bool bRestartable;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern nint CreateToolhelp32Snapshot(uint dwFlags, uint th32ProcessID);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool Process32FirstW(nint hSnapshot, ref PROCESSENTRY32W lppe);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool Process32NextW(nint hSnapshot, ref PROCESSENTRY32W lppe);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool CloseHandle(nint hObject);

        [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
        internal static extern int RmStartSession(out uint pSessionHandle, int dwSessionFlags, string strSessionKey);

        [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
        internal static extern int RmRegisterResources(
            uint dwSessionHandle,
            uint nFiles,
            string[]? rgsFilenames,
            uint nApplications,
            RM_UNIQUE_PROCESS[]? rgApplications,
            uint nServices,
            string[]? rgsServiceNames);

        [DllImport("rstrtmgr.dll", CharSet = CharSet.Unicode)]
        internal static extern int RmGetList(
            uint dwSessionHandle,
            out uint pnProcInfoNeeded,
            ref uint pnProcInfo,
            [In, Out] RM_PROCESS_INFO[]? rgAffectedApps,
            ref uint lpdwRebootReasons);

        [DllImport("rstrtmgr.dll")]
        internal static extern int RmEndSession(uint dwSessionHandle);
    }
}
