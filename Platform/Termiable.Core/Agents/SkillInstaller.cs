using System.Collections.Concurrent;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Termiable.Core.Control;
using Termiable.Core.Execution;

namespace Termiable.Core.Agents;

public sealed record SkillInstallResult(
    [property: JsonPropertyName("agent")] string Agent,
    [property: JsonPropertyName("state")] string State,
    [property: JsonPropertyName("path")] string Path,
    [property: JsonPropertyName("message")][property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Message = null);

public sealed class SkillInstaller
{
    public const string ReceiptFileName = ".mimpli-skill.json";
    private const string LegacyWindowsReceiptFileName = ".mimpli-windows.json";
    public const int CurrentRevision = 5;

    private static readonly (string Agent, string Folder)[] TargetAgents =
    [
        ("codex", ".agents"),
        ("claude", ".claude")
    ];

    private sealed record SkillReceipt(
        [property: JsonPropertyName("owner")] string Owner,
        [property: JsonPropertyName("name")] string Name,
        [property: JsonPropertyName("revision")] int Revision,
        [property: JsonPropertyName("hashes")] Dictionary<string, string> Hashes);

    private readonly string profileDir;
    private readonly string controlExecutable;
    private readonly string registrationPath;
    private readonly ConcurrentDictionary<string, SkillInstallResult[]> resultsByHost = new(StringComparer.Ordinal);
    private readonly SemaphoreSlim writeGate = new(1, 1);

    public SkillInstaller(ControlServer server)
        : this(
            Path.GetDirectoryName(Path.GetDirectoryName(server.Registration)!)!,
            server.Address.Executable ?? ControlServer.ResolveControlExecutable(),
            server.Registration)
    {
    }

    public SkillInstaller(string profileDir, string controlExecutable, string registrationPath)
    {
        this.profileDir = profileDir;
        this.controlExecutable = controlExecutable;
        this.registrationPath = registrationPath;
    }

    public string SkillsStatusPath => Path.Combine(profileDir, "Control", "skills.json");

    public async Task<IReadOnlyList<SkillInstallResult>> EnrollAsync(
        ExecutionLocation location,
        bool force = false,
        CancellationToken cancellation = default)
    {
        var hostKey = location.Kind switch
        {
            HostKind.Wsl => location.Distribution ?? "WSL",
            _ => OperatingSystem.IsWindows() ? "Windows" : "Linux"
        };

        if (!force && resultsByHost.TryGetValue(hostKey, out var cached) && cached.Length > 0)
            return cached;

        SkillInstallResult[] installed;
        try
        {
            installed = location.Kind == HostKind.Wsl
                ? await InstallWslAsync(location, cancellation).ConfigureAwait(false)
                : await Task.Run(() => InstallLocal(ExecutionLocation.Home.Directory), cancellation).ConfigureAwait(false);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or InvalidOperationException or TimeoutException or System.ComponentModel.Win32Exception)
        {
            return [];
        }

        resultsByHost[hostKey] = installed;
        await WriteSkillsStatusAsync(cancellation).ConfigureAwait(false);
        return installed;
    }

    public SkillInstallResult[] InstallLocal(string? homeDirectory = null)
    {
        var home = string.IsNullOrWhiteSpace(homeDirectory) ? ExecutionLocation.Home.Directory : homeDirectory;
        var skillMarkdown = LoadBundledSkillMarkdown();
        var files = new Dictionary<string, byte[]>(StringComparer.Ordinal)
        {
            ["SKILL.md"] = skillMarkdown
        };

        if (OperatingSystem.IsWindows())
            files["scripts/mimpli.ps1"] = Encoding.UTF8.GetBytes(BuildWindowsLauncherScript());
        else
            files["scripts/mimpli"] = Encoding.UTF8.GetBytes(BuildLinuxLauncherScript());

        var results = new SkillInstallResult[TargetAgents.Length];
        for (var i = 0; i < TargetAgents.Length; i++)
        {
            var (agent, folder) = TargetAgents[i];
            var destination = Path.Combine(home, folder, "skills", "mimpli");
            var (state, message) = InstallIntoDirectory(destination, files);
            results[i] = new SkillInstallResult(agent, state, destination, message);
        }
        return results;
    }

    private (string State, string? Message) InstallIntoDirectory(
        string directory,
        IReadOnlyDictionary<string, byte[]> files)
    {
        // Never overwrite symlinks (including broken symlinks or symlinked files/folders).
        if (IsSymlinkOrFile(directory))
            return ("preserved", "An existing personal skill or symbolic link was preserved.");

        var existed = Directory.Exists(directory);
        if (existed)
        {
            if (!TryReadVerifiedReceipt(directory, out var existingReceipt, out var existingHashes))
                return ("preserved", "An existing personal skill or local edit was preserved.");

            if (existingReceipt.Revision > CurrentRevision)
                return ("newer", null);

            var targetHashes = files.ToDictionary(p => p.Key, p => ComputeSha256(p.Value), StringComparer.Ordinal);
            if (HashesEqual(existingHashes, targetHashes))
            {
                var canonicalPath = Path.Combine(directory, ReceiptFileName);
                if (!File.Exists(canonicalPath))
                    WriteCanonicalReceipt(canonicalPath, targetHashes);
                return ("current", null);
            }
        }

        var parent = Path.GetDirectoryName(directory)!;
        Directory.CreateDirectory(parent);

        var staging = Path.Combine(parent, $".mimpli-skill-{Guid.NewGuid():N}");
        var backup = Path.Combine(parent, $".mimpli-prev-{Guid.NewGuid():N}");
        try
        {
            Directory.CreateDirectory(staging);
            foreach (var (relPath, content) in files)
            {
                var fullPath = Path.Combine(staging, relPath.Replace('/', Path.DirectorySeparatorChar));
                Directory.CreateDirectory(Path.GetDirectoryName(fullPath)!);
                File.WriteAllBytes(fullPath, content);
                if (!OperatingSystem.IsWindows() && relPath.StartsWith("scripts/", StringComparison.Ordinal))
                {
                    try
                    {
                        File.SetUnixFileMode(fullPath,
                            UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute |
                            UnixFileMode.GroupRead | UnixFileMode.GroupExecute |
                            UnixFileMode.OtherRead | UnixFileMode.OtherExecute);
                    }
                    catch { }
                }
            }

            var hashes = files.ToDictionary(p => p.Key, p => ComputeSha256(p.Value), StringComparer.Ordinal);
            WriteCanonicalReceipt(Path.Combine(staging, ReceiptFileName), hashes);

            if (!existed)
            {
                Directory.Move(staging, directory);
            }
            else
            {
                Directory.Move(directory, backup);
                try
                {
                    Directory.Move(staging, directory);
                }
                catch
                {
                    if (!Directory.Exists(directory) && Directory.Exists(backup))
                        Directory.Move(backup, directory);
                    throw;
                }
                try { Directory.Delete(backup, recursive: true); } catch { }
            }

            return (existed ? "updated" : "installed", null);
        }
        finally
        {
            if (Directory.Exists(staging))
            {
                try { Directory.Delete(staging, recursive: true); } catch { }
            }
        }
    }

    private static bool IsSymlinkOrFile(string path)
    {
        try
        {
            if (File.Exists(path))
                return true;
            var dirInfo = new DirectoryInfo(path);
            if (dirInfo.LinkTarget is not null)
                return true;
            var fileInfo = new FileInfo(path);
            if (fileInfo.LinkTarget is not null)
                return true;
            if (dirInfo.Exists && (dirInfo.Attributes & FileAttributes.ReparsePoint) != 0)
                return true;
        }
        catch
        {
            return true;
        }
        return false;
    }

    private static bool TryReadVerifiedReceipt(
        string directory,
        out SkillReceipt receipt,
        out Dictionary<string, string> actualHashes)
    {
        receipt = default!;
        actualHashes = [];

        var canonicalPath = Path.Combine(directory, ReceiptFileName);
        var legacyPath = Path.Combine(directory, LegacyWindowsReceiptFileName);
        var receiptFile = File.Exists(canonicalPath) ? canonicalPath : (File.Exists(legacyPath) ? legacyPath : null);
        if (receiptFile is null || new FileInfo(receiptFile).LinkTarget is not null)
            return false;

        Dictionary<string, string>? expectedHashes;
        int revision;
        try
        {
            using var doc = JsonDocument.Parse(File.ReadAllBytes(receiptFile));
            var root = doc.RootElement;
            if (root.ValueKind != JsonValueKind.Object)
                return false;

            if (root.TryGetProperty("owner", out var ownerEl) &&
                ownerEl.ValueKind == JsonValueKind.String &&
                !string.Equals(ownerEl.GetString(), "mimpli", StringComparison.Ordinal))
            {
                return false;
            }

            if (root.TryGetProperty("name", out var nameEl) &&
                nameEl.ValueKind == JsonValueKind.String &&
                !string.Equals(nameEl.GetString(), "mimpli", StringComparison.Ordinal))
            {
                return false;
            }

            revision = root.TryGetProperty("revision", out var revEl) && revEl.TryGetInt32(out var r) ? r : 1;
            var hashesProp = root.TryGetProperty("hashes", out var hEl) ? hEl
                : (root.TryGetProperty("files", out var fEl) ? fEl : default);
            if (hashesProp.ValueKind != JsonValueKind.Object)
                return false;

            expectedHashes = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (var prop in hashesProp.EnumerateObject())
            {
                if (prop.Value.ValueKind != JsonValueKind.String || prop.Value.GetString() is not { } hv)
                    return false;
                var colon = hv.LastIndexOf(':');
                expectedHashes[prop.Name] = colon >= 0 ? hv[(colon + 1)..] : hv;
            }
        }
        catch
        {
            return false;
        }

        // Inspect every entry in directory; reject if any child is a symlink or diverges from receipt SHA-256.
        try
        {
            foreach (var subDir in Directory.EnumerateDirectories(directory, "*", SearchOption.AllDirectories))
            {
                var di = new DirectoryInfo(subDir);
                if (di.LinkTarget is not null || (di.Attributes & FileAttributes.ReparsePoint) != 0)
                    return false;
            }

            foreach (var file in Directory.EnumerateFiles(directory, "*", SearchOption.AllDirectories))
            {
                var fi = new FileInfo(file);
                if (fi.LinkTarget is not null || (fi.Attributes & FileAttributes.ReparsePoint) != 0)
                    return false;

                var fileName = fi.Name;
                if (fileName is ReceiptFileName or LegacyWindowsReceiptFileName or ".DS_Store")
                    continue;

                var rel = Path.GetRelativePath(directory, file).Replace('\\', '/');
                actualHashes[rel] = ComputeSha256(File.ReadAllBytes(file));
            }
        }
        catch
        {
            return false;
        }

        if (!HashesEqual(actualHashes, expectedHashes))
            return false;

        receipt = new SkillReceipt("mimpli", "mimpli", revision, expectedHashes);
        return true;
    }

    private static void WriteCanonicalReceipt(string receiptPath, Dictionary<string, string> hashes)
    {
        var ordered = new SortedDictionary<string, string>(hashes, StringComparer.Ordinal);
        var payload = new
        {
            owner = "mimpli",
            name = "mimpli",
            revision = CurrentRevision,
            hashes = ordered
        };
        File.WriteAllBytes(receiptPath, JsonSerializer.SerializeToUtf8Bytes(payload, ControlWire.Json));
    }

    private static bool HashesEqual(IReadOnlyDictionary<string, string> a, IReadOnlyDictionary<string, string> b)
    {
        if (a.Count != b.Count)
            return false;
        foreach (var (k, v) in a)
        {
            if (!b.TryGetValue(k, out var other) || !string.Equals(v, other, StringComparison.OrdinalIgnoreCase))
                return false;
        }
        return true;
    }

    private async Task<SkillInstallResult[]> InstallWslAsync(ExecutionLocation location, CancellationToken cancellation)
    {
        const string wslScript = """
            import hashlib, json, pathlib, shlex, shutil, subprocess, sys, tempfile

            skill_md = sys.stdin.buffer.read()
            win_exe, win_cfg, rev_str = sys.argv[1], sys.argv[2], sys.argv[3]
            rev = int(rev_str)
            wsl_exe = subprocess.check_output(["wslpath", "-u", win_exe], text=True).rstrip("\n")

            launcher = (
                "#!/bin/sh\n"
                "set -eu\n"
                "if [ -n \"${MIMPLI_CONTROL_EXE:-}\" ] && [ -x \"${MIMPLI_CONTROL_EXE}\" ]; then\n"
                "    if [ -n \"${MIMPLI_CONTROL_CONFIG:-}\" ]; then\n"
                "        exec \"$MIMPLI_CONTROL_EXE\" --config \"$MIMPLI_CONTROL_CONFIG\" \"$@\"\n"
                "    fi\n"
                "    exec \"$MIMPLI_CONTROL_EXE\" \"$@\"\n"
                "fi\n"
                "export WSLENV=\"${WSLENV:+$WSLENV:}MIMPLI_BROWSER_TOKEN:MIMPLI_PANE_ID\"\n"
                "exec " + shlex.join([wsl_exe, "--config", win_cfg]) + " \"$@\"\n"
            )

            files = {"SKILL.md": skill_md, "scripts/mimpli": launcher.encode("utf-8")}
            hashes = {k: hashlib.sha256(v).hexdigest() for k, v in sorted(files.items())}
            receipt_name = ".mimpli-skill.json"
            legacy_name = ".mimpli-windows.json"
            results = []

            for agent, folder in [("codex", ".agents"), ("claude", ".claude")]:
                dest = pathlib.Path.home() / folder / "skills" / "mimpli"
                existed = dest.exists() or dest.is_symlink()
                status = "preserved"
                if not dest.is_symlink() and not dest.is_file():
                    can_write = not existed
                    current_hashes = None
                    if existed:
                        rfile = dest / receipt_name if (dest / receipt_name).is_file() else (dest / legacy_name if (dest / legacy_name).is_file() else None)
                        if rfile and not rfile.is_symlink():
                            try:
                                meta = json.loads(rfile.read_bytes())
                                mrev = int(meta.get("revision", 1))
                                expected = {k: str(v).split(":")[-1] for k, v in meta.get("hashes", {}).items()}
                                has_link = any(p.is_symlink() for p in dest.rglob("*"))
                                if not has_link:
                                    entries = [p for p in dest.rglob("*") if p.is_file() and p.name not in (receipt_name, legacy_name, ".DS_Store")]
                                    current_hashes = {p.relative_to(dest).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest() for p in entries}
                                    if current_hashes == expected:
                                        if mrev > rev:
                                            status = "newer"
                                        elif current_hashes == hashes:
                                            if not (dest / receipt_name).is_file():
                                                (dest / receipt_name).write_text(json.dumps({"owner": "mimpli", "name": "mimpli", "revision": rev, "hashes": hashes}), encoding="utf-8")
                                            status = "current"
                                        else:
                                            can_write = True
                            except (ValueError, KeyError, OSError):
                                pass
                    if can_write:
                        dest.parent.mkdir(parents=True, exist_ok=True)
                        temp = pathlib.Path(tempfile.mkdtemp(prefix=".mimpli-skill-", dir=dest.parent))
                        try:
                            for rel, data in files.items():
                                fpath = temp / rel
                                fpath.parent.mkdir(parents=True, exist_ok=True)
                                fpath.write_bytes(data)
                                if rel.startswith("scripts/"):
                                    fpath.chmod(0o755)
                            (temp / receipt_name).write_text(json.dumps({"owner": "mimpli", "name": "mimpli", "revision": rev, "hashes": hashes}), encoding="utf-8")
                            if existed:
                                backup = temp.with_suffix(".old")
                                dest.rename(backup)
                                try:
                                    temp.rename(dest)
                                except OSError:
                                    backup.rename(dest)
                                    raise
                                shutil.rmtree(backup, ignore_errors=True)
                            else:
                                temp.rename(dest)
                            status = "updated" if existed else "installed"
                        finally:
                            if temp.exists():
                                shutil.rmtree(temp, ignore_errors=True)
                results.append({"agent": agent, "state": status, "path": str(dest)})

            print(json.dumps(results))
            """;

        var home = location with { Directory = "~" };
        var cmd = home.Command(
            [],
            "python3",
            "-c",
            wslScript,
            controlExecutable,
            registrationPath,
            CurrentRevision.ToString(System.Globalization.CultureInfo.InvariantCulture));
        var output = await CommandRunner.Run(cmd, LoadBundledSkillMarkdown(), seconds: 15, cancellation: cancellation).ConfigureAwait(false);
        return JsonSerializer.Deserialize<SkillInstallResult[]>(output, ControlWire.Json) ?? [];
    }

    private async Task WriteSkillsStatusAsync(CancellationToken cancellation)
    {
        await writeGate.WaitAsync(cancellation).ConfigureAwait(false);
        try
        {
            var controlDir = Path.GetDirectoryName(SkillsStatusPath)!;
            Directory.CreateDirectory(controlDir);

            var items = resultsByHost
                .OrderBy(kvp => kvp.Key, StringComparer.Ordinal)
                .SelectMany(kvp => kvp.Value.Select(item => new
                {
                    name = "mimpli",
                    host = kvp.Key,
                    agent = item.Agent,
                    state = item.State,
                    path = item.Path,
                    message = item.Message
                }))
                .ToArray();

            var temp = SkillsStatusPath + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                await File.WriteAllBytesAsync(
                    temp,
                    JsonSerializer.SerializeToUtf8Bytes(new { skills = items }, ControlWire.Json),
                    cancellation).ConfigureAwait(false);
                File.Move(temp, SkillsStatusPath, overwrite: true);
            }
            finally
            {
                if (File.Exists(temp))
                {
                    try { File.Delete(temp); } catch { }
                }
            }
        }
        finally
        {
            writeGate.Release();
        }
    }

    private string BuildWindowsLauncherScript()
    {
        var fallbackExe = controlExecutable.Replace("'", "''");
        return $$"""
            $explicitChannel = $args -contains '--dev' -or $args -contains '--prod'
            $exe = if (-not $explicitChannel) { $env:MIMPLI_CONTROL_EXE } else { $null }
            if (-not $exe -or -not (Test-Path -LiteralPath $exe)) {
                $channels = if ($args -contains '--prod') { @('Stable') } elseif ($args -contains '--dev') { @('Dev') } else { @('Dev', 'Stable') }
                foreach ($product in @('Termiable', 'Mimpli')) {
                    foreach ($channel in $channels) {
                        $access = Join-Path $env:LOCALAPPDATA "$product/$channel/Control/access.json"
                        if (Test-Path -LiteralPath $access) {
                            try {
                                $candidate = (Get-Content -LiteralPath $access -Raw | ConvertFrom-Json).executable
                                if ($candidate -and (Test-Path -LiteralPath $candidate)) {
                                    $exe = $candidate
                                    break
                                }
                            } catch {}
                        }
                    }
                    if ($exe) { break }
                }
            }
            if (-not $exe -and (Test-Path -LiteralPath '{{fallbackExe}}')) {
                $exe = '{{fallbackExe}}'
            }
            if (-not $exe) {
                Write-Error 'Open the selected Termiable app first.'
                exit 1
            }
            if ($exe.EndsWith('.dll', [System.StringComparison]::OrdinalIgnoreCase)) {
                & dotnet $exe @args
            } else {
                & $exe @args
            }
            exit $LASTEXITCODE
            """ + "\n";
    }

    private string BuildLinuxLauncherScript()
    {
        var quotedFallback = Posix.Quote(controlExecutable);
        return $$"""
            #!/bin/sh
            set -eu

            run_control() {
                target="$1"
                shift
                case "$target" in
                    *.dll) exec dotnet "$target" "$@" ;;
                    *) exec "$target" "$@" ;;
                esac
            }

            explicit_channel=""
            for arg in "$@"; do
                case "$arg" in
                    --dev) explicit_channel="dev" ;;
                    --prod) explicit_channel="stable" ;;
                esac
            done

            if [ -z "$explicit_channel" ] && [ -n "${MIMPLI_CONTROL_EXE:-}" ] && [ -r "${MIMPLI_CONTROL_EXE}" ]; then
                run_control "$MIMPLI_CONTROL_EXE" "$@"
            fi

            data_root="${XDG_DATA_HOME:-$HOME/.local/share}/termiable"
            if [ -n "$explicit_channel" ]; then
                channels="$explicit_channel"
            else
                channels="dev stable"
            fi

            for ch in $channels; do
                access="$data_root/$ch/Control/access.json"
                if [ -r "$access" ] && command -v python3 >/dev/null 2>&1; then
                    exe=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])) .get("executable",""))' "$access" 2>/dev/null || true)
                    if [ -n "$exe" ] && [ -r "$exe" ]; then
                        if [ -z "$explicit_channel" ]; then
                            run_control "$exe" --config "$access" "$@"
                        else
                            run_control "$exe" "$@"
                        fi
                    fi
                fi
            done

            fallback={{quotedFallback}}
            if [ -r "$fallback" ]; then
                run_control "$fallback" "$@"
            fi

            echo "Open Termiable first to use its local control CLI." >&2
            exit 1
            """ + "\n";
    }

    public static byte[] LoadBundledSkillMarkdown()
    {
        string[] directCandidates =
        [
            Path.Combine(AppContext.BaseDirectory, "skills", "mimpli", "SKILL.md"),
            Path.Combine(AppContext.BaseDirectory, "Skills", "mimpli", "SKILL.md"),
            Path.Combine(AppContext.BaseDirectory, "Shell", "Skill.md")
        ];

        foreach (var candidate in directCandidates)
        {
            if (File.Exists(candidate))
                return File.ReadAllBytes(candidate);
        }

        var dir = AppContext.BaseDirectory;
        for (var i = 0; i < 8 && dir is not null; i++, dir = Path.GetDirectoryName(dir))
        {
            var repoSkill = Path.Combine(dir, "skills", "mimpli", "SKILL.md");
            if (File.Exists(repoSkill))
                return File.ReadAllBytes(repoSkill);

            var shellSkill = Path.Combine(dir, "scripts", "windows-shell", "Skill.md");
            if (File.Exists(shellSkill))
                return File.ReadAllBytes(shellSkill);
        }

        return Encoding.UTF8.GetBytes(FallbackSkillMarkdown);
    }

    private static string ComputeSha256(byte[] content) =>
        Convert.ToHexStringLower(SHA256.HashData(content));

    private const string FallbackSkillMarkdown = """
        ---
        name: mimpli
        description: Organize Termiable spaces and projects, open sessions or worktrees, and operate its terminals through the local CLI.
        ---

        # Mimpli

        Use the local CLI while Termiable is open. On Windows run `scripts/mimpli.ps1`
        from this skill directory. On Linux and WSL run `scripts/mimpli`. Termiable
        terminals also provide the `mimpli` command directly.

        1. Run `state` to discover exact UUIDs.
        2. Run `tools ACTION` for one action's schema.
        3. Run `call ACTION '{"argument":"value"}'` and verify the result.

        Use `state spaces`, `state projects [SPACE_UUID]`, `state sessions [PROJECT_UUID]`,
        `state panes SESSION_UUID`, or `state kanban [PROJECT_UUID]` for focused output,
        and `state --full` only when needed.
        """;
}
