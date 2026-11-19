using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Mimpli.Windows.Workspace;

namespace Mimpli.Windows.Control;

internal sealed class SkillInstaller(ControlServer server)
{
    private readonly Dictionary<string, SkillResult[]> results = new(StringComparer.Ordinal);
    private const string ReceiptFile = ".mimpli-windows.json";
    private const int Revision = 1;
    private sealed record Receipt(int Revision, Dictionary<string, string> Hashes);
    internal sealed record SkillResult(string Agent, string State, string Path);

    private static byte[] Skill() => File.ReadAllBytes(Path.Combine(AppContext.BaseDirectory, "Shell", "Skill.md"));

    internal async Task Enroll(ExecutionLocation location)
    {
        var host = location.Distribution ?? "Windows";
        if (!results.TryAdd(host, [])) return;
        try
        {
            results[host] = location.Kind == HostKind.Wsl ? await InstallWsl(location) : await Task.Run(InstallWindows);
            var status = Path.Combine(Path.GetDirectoryName(server.Registration)!, "skills.json");
            var temporary = status + "." + Guid.NewGuid().ToString("N");
            try
            {
                File.WriteAllBytes(temporary, JsonSerializer.SerializeToUtf8Bytes(new
                {
                    skills = results.SelectMany(result => result.Value.Select(item => new
                    {
                        name = "mimpli", host = result.Key, agent = item.Agent, state = item.State, path = item.Path
                    }))
                }, ControlWire.Json));
                File.Move(temporary, status, true);
            }
            finally { File.Delete(temporary); }
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or InvalidOperationException or
                                           TimeoutException or System.ComponentModel.Win32Exception)
        {
            results.Remove(host);
        }
    }

    private static SkillResult[] InstallWindows()
    {
        const string launcher = """
            $path = $env:MIMPLI_CONTROL_EXE
            if (-not $path) {
                $channels = if ($args -contains '--prod') { @('Stable') } elseif ($args -contains '--dev') { @('Dev') } else { @('Dev', 'Stable') }
                foreach ($channel in $channels) {
                    $access = Join-Path $env:LOCALAPPDATA "Mimpli/$channel/Control/access.json"
                    if (Test-Path -LiteralPath $access) {
                        $path = (Get-Content -LiteralPath $access -Raw | ConvertFrom-Json).executable
                        if ($path) { break }
                    }
                }
            }
            if (-not $path) { Write-Error 'Open the selected Mimpli app first.'; exit 1 }
            & $path @args
            exit $LASTEXITCODE
            """;
        Dictionary<string, byte[]> files = new()
        {
            ["SKILL.md"] = Skill(),
            ["scripts/mimpli.ps1"] = Encoding.UTF8.GetBytes(launcher + "\n")
        };
        return new[] { ("codex", ".agents"), ("claude", ".claude") }.Select(pair =>
        {
            var folder = Path.Combine(ExecutionLocation.Home.Directory, pair.Item2, "skills", "mimpli");
            return new SkillResult(pair.Item1, Install(folder, files), folder);
        }).ToArray();
    }

    private static string Install(string directory, IReadOnlyDictionary<string, byte[]> files)
    {
        if (new DirectoryInfo(directory).LinkTarget is not null || File.Exists(directory)) return "preserved";
        var existed = Directory.Exists(directory);
        if (existed)
        {
            var receiptPath = Path.Combine(directory, ReceiptFile);
            if (!File.Exists(receiptPath)) return "preserved";
            Receipt? receipt;
            try { receipt = JsonSerializer.Deserialize<Receipt>(File.ReadAllBytes(receiptPath), ControlWire.Json); }
            catch (JsonException) { return "preserved"; }
            if (receipt is null || receipt.Revision > Revision || !Matches(directory, receipt.Hashes)) return "preserved";
            if (files.All(pair => receipt.Hashes.TryGetValue(pair.Key, out var hash) && hash == Hash(pair.Value))) return "current";
        }
        var parent = Path.GetDirectoryName(directory)!;
        Directory.CreateDirectory(parent);
        var temporary = directory + "." + Guid.NewGuid().ToString("N");
        try
        {
            foreach (var pair in files)
            {
                var path = Path.Combine(temporary, pair.Key);
                Directory.CreateDirectory(Path.GetDirectoryName(path)!);
                File.WriteAllBytes(path, pair.Value);
            }
            File.WriteAllBytes(Path.Combine(temporary, ReceiptFile), JsonSerializer.SerializeToUtf8Bytes(new Receipt(Revision,
                files.ToDictionary(pair => pair.Key, pair => Hash(pair.Value))), ControlWire.Json));
            if (!existed) Directory.Move(temporary, directory);
            else
            {
                var previous = temporary + ".old";
                Directory.Move(directory, previous);
                try { Directory.Move(temporary, directory); }
                catch { Directory.Move(previous, directory); throw; }
                Directory.Delete(previous, true);
            }
            return existed ? "updated" : "installed";
        }
        finally { if (Directory.Exists(temporary)) Directory.Delete(temporary, true); }
    }

    private static bool Matches(string directory, Dictionary<string, string> hashes)
    {
        var actual = Directory.GetFiles(directory, "*", SearchOption.AllDirectories)
            .Where(path => Path.GetFileName(path) != ReceiptFile)
            .ToDictionary(path => Path.GetRelativePath(directory, path).Replace('\\', '/'), StringComparer.Ordinal);
        return actual.Count == hashes.Count && hashes.All(pair => actual.TryGetValue(pair.Key, out var present) &&
            new FileInfo(present).LinkTarget is null && Hash(File.ReadAllBytes(present)) == pair.Value);
    }

    private static string Hash(byte[] content) => Convert.ToHexStringLower(SHA256.HashData(content));

    private async Task<SkillResult[]> InstallWsl(ExecutionLocation location)
    {
        const string script = """
            import hashlib, json, pathlib, shlex, shutil, subprocess, sys, tempfile
            data = sys.stdin.buffer.read()
            exe = subprocess.check_output(['wslpath', '-u', sys.argv[1]], text=True).rstrip('\n')
            launcher = '#!/bin/sh\nif [ -n "$MIMPLI_CONTROL_EXE" ]; then exec "$MIMPLI_CONTROL_EXE" "$@"; fi\n'
            launcher += 'exec ' + shlex.join([exe, '--config', sys.argv[2]]) + ' "$@"\n'
            files = {'SKILL.md': data, 'scripts/mimpli': launcher.encode()}
            hashes = {name: hashlib.sha256(value).hexdigest() for name, value in files.items()}
            receipt = '.mimpli-windows.json'
            results = []
            for agent, folder in [('codex', '.agents'), ('claude', '.claude')]:
                path = pathlib.Path.home() / folder / 'skills' / 'mimpli'
                exists = path.exists()
                status = 'preserved'
                if not path.is_symlink() and not path.is_file():
                    current = None
                    expected = None
                    if exists and (path / receipt).is_file():
                        try:
                            meta = json.loads((path / receipt).read_bytes())
                            if meta['revision'] <= 1:
                                expected = meta['hashes']
                                entries = [p for p in path.rglob('*') if p.is_file() and p.name != receipt]
                                if not any(p.is_symlink() for p in entries):
                                    current = {str(p.relative_to(path)): hashlib.sha256(p.read_bytes()).hexdigest() for p in entries}
                        except (ValueError, KeyError, OSError): pass
                    if not exists or current is not None and current == expected:
                        if current == hashes:
                            status = 'current'
                        else:
                            path.parent.mkdir(parents=True, exist_ok=True)
                            temp = pathlib.Path(tempfile.mkdtemp(prefix='.mimpli-', dir=path.parent))
                            try:
                                for name, value in files.items():
                                    file = temp / name
                                    file.parent.mkdir(parents=True, exist_ok=True)
                                    file.write_bytes(value)
                                    if name == 'scripts/mimpli': file.chmod(0o700)
                                (temp / receipt).write_text(json.dumps({'revision': 1, 'hashes': hashes}))
                                if exists:
                                    old = temp.with_suffix('.old')
                                    path.rename(old)
                                    try: temp.rename(path)
                                    except OSError:
                                        old.rename(path)
                                        raise
                                    shutil.rmtree(old)
                                else:
                                    temp.rename(path)
                            finally:
                                if temp.exists(): shutil.rmtree(temp)
                            status = 'updated' if exists else 'installed'
                results.append({'agent': agent, 'state': status, 'path': str(path)})
            print(json.dumps(results))
            """;
        var start = location with { Directory = "~" };
        var output = await CommandRunner.Run(start.Command([], "python3", "-c", script, server.Executable, server.Registration), Skill());
        return JsonSerializer.Deserialize<SkillResult[]>(output, ControlWire.Json) ?? [];
    }
}
