using System.IO;
using System.Runtime.InteropServices;
using System.Text.Json;

namespace Mimpli.Windows.Workspace;

internal static class CodexMetadata
{
    internal sealed record Conversation(Guid Id, string? Title);

    private const string LinuxQuery = """
        import json, os, pathlib, re, sqlite3, sys
        value, prefix = sys.argv[1:]
        home = pathlib.Path(os.environ.get('CODEX_HOME', pathlib.Path.home() / '.codex'))
        if not home.is_absolute(): home = pathlib.Path.home() / '.codex'
        def version(path):
            match = re.fullmatch(r'state_(\d+)\.sqlite', path.name)
            return int(match[1]) if match else -1
        matches = {}
        for path in sorted(home.glob('state_*.sqlite'), key=version, reverse=True):
            if version(path) < 0: continue
            try:
                with sqlite3.connect(path.resolve().as_uri() + '?mode=ro', uri=True, timeout=0.25) as db:
                    args = (value, value + 'g') if prefix == '1' else (value,)
                    where = 'id >= ? AND id < ?' if prefix == '1' else 'id = ?'
                    query = "SELECT id, substr(COALESCE(NULLIF(title,''),first_user_message),1,240) FROM threads WHERE " + where + " LIMIT 2"
                    for identifier, title in db.execute(query, args): matches.setdefault(identifier, title)
            except sqlite3.Error: continue
            if len(matches) > 1 or matches and prefix == '0': break
        print(json.dumps([{'id': key, 'title': value} for key, value in matches.items()]))
        """;

    internal static async Task<Conversation[]> Query(ExecutionLocation target, IReadOnlyList<SshConnection> connections,
        string value, bool prefix)
    {
        try
        {
            value = value.ToLowerInvariant();
            if (target.Kind == HostKind.Windows)
                return OperatingSystem.IsWindows() ? await Task.Run(() => ReadWindows(value, prefix)).ConfigureAwait(false) : [];
            var output = await CommandRunner.Run((target with { Directory = "~" }).Command(connections, "python3",
                "-c", LinuxQuery, value, prefix ? "1" : "0"), seconds: 4).ConfigureAwait(false);
            return JsonSerializer.Deserialize<Conversation[]>(output, WorkspaceStore.Json) ?? [];
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or TimeoutException or
                                           InvalidOperationException or JsonException or System.ComponentModel.Win32Exception or
                                           DllNotFoundException or EntryPointNotFoundException)
        {
            return [];
        }
    }

    internal static string? Format(string? title)
    {
        if (title is null) return null;
        var compact = string.Join(' ', title.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
        var safe = new string(compact.Where(character => !char.IsControl(character)).ToArray());
        return safe.Length switch { 0 => null, > 64 => safe[..61] + "...", _ => safe };
    }

    private static Conversation[] ReadWindows(string parameter, bool prefix)
    {
        var home = Environment.GetEnvironmentVariable("CODEX_HOME");
        if (string.IsNullOrWhiteSpace(home) || !Path.IsPathFullyQualified(home)) home = Path.Combine(ExecutionLocation.Home.Directory, ".codex");
        if (!Directory.Exists(home)) return [];
        var files = Directory.EnumerateFiles(home, "state_*.sqlite").Select(file =>
        {
            var name = Path.GetFileNameWithoutExtension(file);
            return (File: file, Version: name.Length > 6 && int.TryParse(name[6..], out var version) ? version : -1);
        }).Where(value => value.Version >= 0).OrderByDescending(value => value.Version);
        var results = new Dictionary<Guid, Conversation>();
        foreach (var file in files)
        {
            foreach (var result in Read(file.File, parameter, prefix))
                results.TryAdd(result.Id, result);
            if (results.Count > 1 || results.Count > 0 && !prefix) break;
        }
        return results.Values.ToArray();
    }

    private static List<Conversation> Read(string path, string parameter, bool prefix)
    {
        const string select = "SELECT id, substr(COALESCE(NULLIF(title,''),first_user_message),1,240) FROM threads WHERE ";
        var query = select + (prefix ? "id >= ?1 AND id < ?1 || 'g' LIMIT 2" : "id = ?1 LIMIT 1");
        nint database = 0;
        nint statement = 0;
        List<Conversation> result = [];
        try
        {
            if (Open(path, out database, 1, 0) != 0 || Prepare(database, query, -1, out statement, 0) != 0 ||
                Bind(statement, 1, parameter, -1, -1) != 0) return result;
            while (Step(statement) == 100)
                if (Guid.TryParse(Marshal.PtrToStringUTF8(Column(statement, 0)), out var id))
                    result.Add(new(id, Marshal.PtrToStringUTF8(Column(statement, 1))));
        }
        finally
        {
            if (statement != 0) Finalize(statement);
            if (database != 0) Close(database);
        }
        return result;
    }

    [DllImport("winsqlite3.dll", EntryPoint = "sqlite3_open_v2", CallingConvention = CallingConvention.Cdecl)]
    private static extern int Open([MarshalAs(UnmanagedType.LPUTF8Str)] string path, out nint database, int flags, nint vfs);
    [DllImport("winsqlite3.dll", EntryPoint = "sqlite3_prepare_v2", CallingConvention = CallingConvention.Cdecl)]
    private static extern int Prepare(nint database, [MarshalAs(UnmanagedType.LPUTF8Str)] string sql, int length, out nint statement, nint tail);
    [DllImport("winsqlite3.dll", EntryPoint = "sqlite3_bind_text", CallingConvention = CallingConvention.Cdecl)]
    private static extern int Bind(nint statement, int index, [MarshalAs(UnmanagedType.LPUTF8Str)] string text, int length, nint destructor);
    [DllImport("winsqlite3.dll", EntryPoint = "sqlite3_step", CallingConvention = CallingConvention.Cdecl)]
    private static extern int Step(nint statement);
    [DllImport("winsqlite3.dll", EntryPoint = "sqlite3_column_text", CallingConvention = CallingConvention.Cdecl)]
    private static extern nint Column(nint statement, int index);
    [DllImport("winsqlite3.dll", EntryPoint = "sqlite3_finalize", CallingConvention = CallingConvention.Cdecl)]
    private static extern int Finalize(nint statement);
    [DllImport("winsqlite3.dll", EntryPoint = "sqlite3_close", CallingConvention = CallingConvention.Cdecl)]
    private static extern int Close(nint database);
}
