using System.Text.Json;

namespace Mimpli.Windows.Workspace;

internal static class WslCheckpoint
{
    private const string Inspect = """
        import glob, json, os, pathlib, re, sys
        owner = os.getuid()
        home = pathlib.Path(os.environ.get('CODEX_HOME', pathlib.Path.home() / '.codex'))
        if not home.is_absolute(): home = pathlib.Path.home() / '.codex'
        root = str((home / 'sessions').resolve()) + '/'
        tty_ids = {}
        matches = {}
        for name in sys.argv[1:]:
            if not re.fullmatch(r'/dev/pts/[0-9]{1,8}', name): continue
            try:
                tty_ids[os.stat(name).st_rdev] = name
                matches[name] = set()
            except OSError: pass
        for pid in glob.glob('/proc/[0-9]*'):
            try:
                if os.stat(pid).st_uid != owner: continue
                row = pathlib.Path(pid, 'stat').read_text().rsplit(')', 1)[1].split()
                dev, foreground = int(row[4]), int(row[5])
                if dev not in tty_ids or foreground < 1 or foreground != int(row[2]): continue
                name = pathlib.Path(pid, 'comm').read_text().strip()
                if name not in ('codex', 'codex-linux-x64', 'codex-linux-arm64'): continue
                for fd in os.scandir(pid + '/fd'):
                    try: path = os.readlink(fd.path)
                    except OSError: continue
                    if not path.startswith(root): continue
                    match = re.search(r'([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\.jsonl$', path, re.I)
                    if match: matches[tty_ids[dev]].add(match[1])
            except (OSError, ValueError, IndexError, UnicodeDecodeError): continue
        print(json.dumps({tty:next(iter(ids)) for tty,ids in matches.items() if len(ids)==1}))
        """;

    internal static async Task<Dictionary<string, Guid>> InspectThreads(ExecutionLocation location, string[] ttys)
    {
        try
        {
            var command = (location with { Directory = "~" }).Command([], "python3", ["-c", Inspect, .. ttys]);
            var bytes = await CommandRunner.Run(command, seconds: 3);
            return JsonSerializer.Deserialize<Dictionary<string, Guid>>(bytes) ?? [];
        }
        catch (Exception) { return []; }
    }
}
