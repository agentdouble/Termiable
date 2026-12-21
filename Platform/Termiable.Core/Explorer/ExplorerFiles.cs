using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;

namespace Termiable.Core.Explorer;

public sealed record FileEntry(
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("path")] string Path,
    [property: JsonPropertyName("directory")] bool Directory,
    [property: JsonPropertyName("length")] long Length = 0,
    [property: JsonPropertyName("symbolicLink")] bool SymbolicLink = false);

public sealed record DirectoryListingResult(
    string Path,
    IReadOnlyList<FileEntry>? Entries,
    string? Error)
{
    public bool IsSuccess => Error is null && Entries is not null;
}

public sealed record FileRevision(byte[] Bytes, string Fingerprint);

public sealed class ExplorerFiles(IReadOnlyList<SshConnection> connections)
{
    public const int MaxFileSize = 10 * 1024 * 1024;
    public const int Limit = MaxFileSize;
    public const int MaxDirectoryBatchSize = 16;

    // Compatible with scripts/remote-session/rpc/fs.py while returning file size and XDG .trashinfo metadata.
    private const string RemoteFsScript = """
        import hashlib, json, os, shutil, stat, subprocess, sys, tempfile, time
        from urllib.parse import quote_from_bytes

        action = sys.argv[1]
        raw_path = sys.argv[2] if len(sys.argv) > 2 else "."
        extra = sys.argv[3] if len(sys.argv) > 3 else ""
        path = os.path.abspath(os.path.expanduser(raw_path))
        limit = 10 * 1024 * 1024

        def safe_entry(entry):
            try:
                is_link = entry.is_symlink()
                is_dir = entry.is_dir()
                size = 0 if is_dir else entry.stat().st_size
                return {
                    "name": entry.name,
                    "path": entry.path,
                    "directory": is_dir,
                    "length": size,
                    "symbolicLink": is_link,
                }
            except OSError:
                return None

        def list_entries(directory):
            result = []
            with os.scandir(directory) as entries:
                for e in entries:
                    if e.name in (".git", ".DS_Store"):
                        continue
                    item = safe_entry(e)
                    if item is not None:
                        result.append(item)
            result.sort(key=lambda x: (not x["directory"], x["name"].casefold()))
            return result

        def read_regular(target_path):
            st = os.stat(target_path)
            if not stat.S_ISREG(st.st_mode):
                raise RuntimeError("Choose a regular file.")
            with open(target_path, "rb") as f:
                data = f.read(limit + 1)
            if len(data) > limit:
                raise RuntimeError("The file exceeds 10 MB.")
            return data

        try:
            if action == "list":
                print(json.dumps(list_entries(path)))
            elif action == "list-directories":
                requested = json.load(sys.stdin)
                listings = []
                for directory in requested[:16]:
                    try:
                        resolved = os.path.abspath(os.path.expanduser(directory))
                        listings.append({"path": directory, "entries": list_entries(resolved)})
                    except OSError as err:
                        listings.append({"path": directory, "error": str(err)})
                print(json.dumps(listings))
            elif action == "read":
                sys.stdout.buffer.write(read_regular(path))
            elif action == "write":
                payload = sys.stdin.buffer.read(limit + 1)
                if len(payload) > limit:
                    raise RuntimeError("The file exceeds 10 MB.")
                if hashlib.sha256(read_regular(path)).hexdigest() != extra.lower():
                    raise RuntimeError("The file changed on disk. Reload it before saving.")
                target = os.path.realpath(path)
                mode = stat.S_IMODE(os.stat(target).st_mode)
                fd, temporary = tempfile.mkstemp(prefix=".mimpli-", dir=os.path.dirname(target))
                try:
                    with os.fdopen(fd, "wb") as handle:
                        handle.write(payload)
                        handle.flush()
                        os.fsync(handle.fileno())
                    os.chmod(temporary, mode)
                    if hashlib.sha256(read_regular(target)).hexdigest() != extra.lower():
                        raise RuntimeError("The file changed on disk. Reload it before saving.")
                    os.replace(temporary, target)
                finally:
                    if os.path.exists(temporary):
                        os.unlink(temporary)
            elif action in ("mkdir", "newdir"):
                os.mkdir(path)
            elif action in ("create", "newfile"):
                with open(path, "xb"):
                    pass
            elif action == "move":
                dest = os.path.abspath(os.path.expanduser(extra))
                if dest == path or dest.startswith(path.rstrip("/") + "/"):
                    raise RuntimeError("Choose a different destination.")
                if os.path.lexists(dest):
                    same = False
                    try:
                        same = os.path.samefile(path, dest)
                    except OSError:
                        same = False
                    if not same:
                        raise FileExistsError("The destination already exists.")
                os.rename(path, dest)
            elif action == "trash":
                xdg_data = os.environ.get("XDG_DATA_HOME", "").strip()
                trash_root = os.path.join(os.path.expanduser(xdg_data) if xdg_data else os.path.expanduser("~/.local/share"), "Trash")
                files_dir = os.path.join(trash_root, "files")
                info_dir = os.path.join(trash_root, "info")
                os.makedirs(files_dir, mode=0o700, exist_ok=True)
                os.makedirs(info_dir, mode=0o700, exist_ok=True)
                encoded_source = quote_from_bytes(os.fsencode(os.path.abspath(path)), safe="/-._~")
                base_name = os.path.basename(path.rstrip("/")) or "item"
                candidate = base_name
                counter = 0
                claimed = False
                info_path = ""
                while not claimed:
                    if os.path.lexists(os.path.join(files_dir, candidate)) or os.path.lexists(os.path.join(info_dir, candidate + ".trashinfo")):
                        counter += 1
                        candidate = f"{counter}-{base_name}"
                        continue
                    info_path = os.path.join(info_dir, candidate + ".trashinfo")
                    try:
                        with open(info_path, "x", encoding="utf-8") as fh:
                            claimed = True
                            fh.write(f"[Trash Info]\nPath={encoded_source}\nDeletionDate={time.strftime('%Y-%m-%dT%H:%M:%S')}\n")
                    except FileExistsError:
                        counter += 1
                        candidate = f"{counter}-{base_name}"
                try:
                    shutil.move(path, os.path.join(files_dir, candidate))
                except Exception:
                    try:
                        os.unlink(info_path)
                    except OSError:
                        pass
                    raise
            elif action == "roots":
                roots = []
                for pane in [p for p in extra.split(",") if p]:
                    res = subprocess.run(
                        ["tmux", "-L", "termish", "display-message", "-p", "-t", "=termish-" + pane + ":0.0", "#{pane_current_path}"],
                        stdin=subprocess.DEVNULL,
                        capture_output=True,
                        text=True,
                    )
                    val = res.stdout.strip() if res.returncode == 0 else ""
                    if val and os.path.isdir(val) and val not in roots:
                        roots.append(val)
                if not roots:
                    roots.append(path)
                print(json.dumps(roots))
            else:
                raise RuntimeError(f"Unsupported explorer action: {action}")
        except Exception as error:
            print(str(error), file=sys.stderr)
            sys.exit(1)
        """;

    public static string ComputeFingerprint(ReadOnlySpan<byte> bytes) =>
        Convert.ToHexStringLower(SHA256.HashData(bytes));

    public static void ValidateName(string name, bool windowsTarget = false)
    {
        if (string.IsNullOrEmpty(name) ||
            name is "." or ".." ||
            name.Contains('/') ||
            name.Contains('\0') ||
            (windowsTarget && (name.Contains('\\') || name.Contains(':'))))
        {
            throw new InvalidOperationException("Enter a valid file or folder name without path separators.");
        }
    }

    public Task<FileEntry[]> List(ExecutionLocation location, CancellationToken cancellation = default)
    {
        if (location.Kind != HostKind.Local)
            return ListRemoteAsync(location, cancellation);

        return Task.Run(() => ListLocalDirectory(AppChannel.ExpandHome(location.Directory)), cancellation);
    }

    public async Task<IReadOnlyList<DirectoryListingResult>> ListDirectories(
        ExecutionLocation baseLocation,
        IReadOnlyList<string> directories,
        CancellationToken cancellation = default)
    {
        ArgumentNullException.ThrowIfNull(directories);
        if (directories.Count == 0)
            return [];

        if (baseLocation.Kind == HostKind.Local)
        {
            return await Task.Run(() =>
            {
                var results = new DirectoryListingResult[directories.Count];
                for (var i = 0; i < directories.Count; i++)
                {
                    var dir = directories[i];
                    try
                    {
                        var entries = ListLocalDirectory(AppChannel.ExpandHome(dir));
                        results[i] = new DirectoryListingResult(dir, entries, null);
                    }
                    catch (Exception ex)
                    {
                        results[i] = new DirectoryListingResult(dir, null, ex.Message);
                    }
                }
                return (IReadOnlyList<DirectoryListingResult>)results;
            }, cancellation).ConfigureAwait(false);
        }

        if (directories.Count == 1)
        {
            try
            {
                var single = await ListRemoteAsync(baseLocation with { Directory = directories[0] }, cancellation).ConfigureAwait(false);
                return [new DirectoryListingResult(directories[0], single, null)];
            }
            catch (Exception ex)
            {
                return [new DirectoryListingResult(directories[0], null, ex.Message)];
            }
        }

        // Batch remote directory listings up to 16 folders per round-trip.
        var allResults = new List<DirectoryListingResult>(directories.Count);
        for (var offset = 0; offset < directories.Count; offset += MaxDirectoryBatchSize)
        {
            var count = Math.Min(MaxDirectoryBatchSize, directories.Count - offset);
            var batch = new string[count];
            for (var i = 0; i < count; i++)
                batch[i] = directories[offset + i];

            var inputBytes = JsonSerializer.SerializeToUtf8Bytes(batch, WorkspaceStore.Json);
            var output = await RunRemoteAsync(baseLocation with { Directory = "." }, "list-directories", "", inputBytes, cancellation)
                .ConfigureAwait(false);

            using var doc = JsonDocument.Parse(output);
            if (doc.RootElement.ValueKind != JsonValueKind.Array || doc.RootElement.GetArrayLength() != batch.Length)
                throw new InvalidDataException("The remote directory listing response is incomplete.");

            var idx = 0;
            foreach (var item in doc.RootElement.EnumerateArray())
            {
                var requestedPath = batch[idx++];
                if (item.TryGetProperty("entries", out var entriesEl) && entriesEl.ValueKind == JsonValueKind.Array)
                {
                    var parsed = JsonSerializer.Deserialize<FileEntry[]>(entriesEl.GetRawText(), WorkspaceStore.Json) ?? [];
                    allResults.Add(new DirectoryListingResult(requestedPath, SortEntries(parsed), null));
                }
                else
                {
                    var err = item.TryGetProperty("error", out var errEl) && errEl.ValueKind == JsonValueKind.String
                        ? errEl.GetString()
                        : "Directory listing failed.";
                    allResults.Add(new DirectoryListingResult(requestedPath, null, err));
                }
            }
        }

        return allResults;
    }

    public async Task<FileRevision> Read(ExecutionLocation location, CancellationToken cancellation = default)
    {
        var bytes = location.Kind == HostKind.Local
            ? await ReadLocalFileAsync(AppChannel.ExpandHome(location.Directory), cancellation).ConfigureAwait(false)
            : await RunRemoteAsync(location, "read", cancellation: cancellation).ConfigureAwait(false);
        return new FileRevision(bytes, ComputeFingerprint(bytes));
    }

    public async Task<string> Save(
        ExecutionLocation location,
        byte[] data,
        string expectedFingerprint,
        CancellationToken cancellation = default)
    {
        ArgumentNullException.ThrowIfNull(data);
        if (data.Length > MaxFileSize)
            throw new IOException("The file exceeds 10 MB.");

        if (location.Kind != HostKind.Local)
        {
            await RunRemoteAsync(location, "write", expectedFingerprint, data, cancellation).ConfigureAwait(false);
            return ComputeFingerprint(data);
        }

        var rawPath = AppChannel.ExpandHome(location.Directory);
        var resolvedTarget = new FileInfo(rawPath).ResolveLinkTarget(returnFinalTarget: true)?.FullName ?? rawPath;

        var currentBytes = await ReadLocalFileAsync(resolvedTarget, cancellation).ConfigureAwait(false);
        if (!string.Equals(ComputeFingerprint(currentBytes), expectedFingerprint, StringComparison.OrdinalIgnoreCase))
            throw new IOException("The file changed on disk. Reload it before saving.");

        UnixFileMode? unixMode = null;
        if (!OperatingSystem.IsWindows())
        {
            try { unixMode = File.GetUnixFileMode(resolvedTarget); }
            catch { }
        }

        var parentDir = Path.GetDirectoryName(resolvedTarget) ?? ".";
        var tempPath = Path.Combine(parentDir, $".mimpli-{Guid.NewGuid():N}.tmp");
        try
        {
            await using (var tempStream = new FileStream(tempPath, FileMode.CreateNew, FileAccess.Write, FileShare.None, 65536, useAsync: true))
            {
                await tempStream.WriteAsync(data, cancellation).ConfigureAwait(false);
                await tempStream.FlushAsync(cancellation).ConfigureAwait(false);
                tempStream.Flush(flushToDisk: true);
            }

            if (unixMode.HasValue && !OperatingSystem.IsWindows())
            {
                try { File.SetUnixFileMode(tempPath, unixMode.Value); }
                catch { }
            }

            var recheckBytes = await ReadLocalFileAsync(resolvedTarget, cancellation).ConfigureAwait(false);
            if (!string.Equals(ComputeFingerprint(recheckBytes), expectedFingerprint, StringComparison.OrdinalIgnoreCase))
                throw new IOException("The file changed on disk. Reload it before saving.");

            if (OperatingSystem.IsWindows())
                File.Replace(tempPath, resolvedTarget, destinationBackupFileName: null);
            else
                File.Move(tempPath, resolvedTarget, overwrite: true);
        }
        finally
        {
            if (File.Exists(tempPath))
            {
                try { File.Delete(tempPath); } catch { }
            }
        }

        return ComputeFingerprint(data);
    }

    public async Task<string> Create(
        ExecutionLocation parentLocation,
        string name,
        bool directory,
        CancellationToken cancellation = default)
    {
        ValidateName(name, parentLocation.UsesWindowsPaths);
        var childLocation = parentLocation with { Directory = parentLocation.Combine(name) };
        await New(childLocation, directory, cancellation).ConfigureAwait(false);
        return childLocation.Directory;
    }

    public Task New(ExecutionLocation location, bool directory, CancellationToken cancellation = default)
    {
        if (location.Kind != HostKind.Local)
            return RunRemoteAsync(location, directory ? "mkdir" : "create", cancellation: cancellation);

        return Task.Run(() =>
        {
            var path = AppChannel.ExpandHome(location.Directory);
            if (directory)
            {
                if (Directory.Exists(path) || File.Exists(path))
                    throw new IOException("The folder already exists.");
                Directory.CreateDirectory(path);
            }
            else
            {
                using var _ = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None);
            }
        }, cancellation);
    }

    public Task Move(
        ExecutionLocation location,
        string destination,
        bool directory = false,
        CancellationToken cancellation = default)
    {
        if (location.Kind != HostKind.Local)
            return RunRemoteAsync(location, "move", destination, cancellation: cancellation);

        return Task.Run(() =>
        {
            var src = Path.GetFullPath(AppChannel.ExpandHome(location.Directory));
            var dst = Path.GetFullPath(AppChannel.ExpandHome(destination));
            var comparison = OperatingSystem.IsWindows() ? StringComparison.OrdinalIgnoreCase : StringComparison.Ordinal;

            var prefixWithSep = Path.TrimEndingDirectorySeparator(src) + Path.DirectorySeparatorChar;
            if (string.Equals(src, dst, comparison) || dst.StartsWith(prefixWithSep, comparison))
                throw new IOException("Choose a different destination.");

            if (File.Exists(dst) || Directory.Exists(dst))
                throw new IOException("The destination already exists.");

            if (directory || Directory.Exists(src))
                Directory.Move(src, dst);
            else
                File.Move(src, dst);
        }, cancellation);
    }

    public Task Trash(ExecutionLocation location, bool directory = false, CancellationToken cancellation = default)
    {
        if (location.Kind != HostKind.Local)
            return RunRemoteAsync(location, "trash", cancellation: cancellation);

        var fullPath = Path.GetFullPath(AppChannel.ExpandHome(location.Directory));
        if (OperatingSystem.IsWindows())
            return TrashWindowsAsync(fullPath, directory, cancellation);

        return Task.Run(() => TrashXdgLocal(fullPath), cancellation);
    }

    public async Task<IReadOnlyList<string>> RemoteRoots(
        ExecutionLocation location,
        IEnumerable<Guid> paneIds,
        CancellationToken cancellation = default)
    {
        if (location.Kind != HostKind.Ssh)
            return [location.Directory];

        var joinedPanes = string.Join(',', paneIds.Select(id => id.ToString("D").ToLowerInvariant()));
        var output = await RunRemoteAsync(location, "roots", joinedPanes, cancellation: cancellation).ConfigureAwait(false);
        return JsonSerializer.Deserialize<string[]>(output, WorkspaceStore.Json) ?? [location.Directory];
    }

    private async Task<FileEntry[]> ListRemoteAsync(ExecutionLocation location, CancellationToken cancellation)
    {
        var output = await RunRemoteAsync(location, "list", cancellation: cancellation).ConfigureAwait(false);
        var entries = JsonSerializer.Deserialize<FileEntry[]>(output, WorkspaceStore.Json) ?? [];
        return SortEntries(entries);
    }

    private static FileEntry[] ListLocalDirectory(string directoryPath)
    {
        var dirInfo = new DirectoryInfo(directoryPath);
        if (!dirInfo.Exists)
            throw new DirectoryNotFoundException($"Directory not found: {directoryPath}");

        var list = new List<FileEntry>();
        foreach (var item in dirInfo.EnumerateFileSystemInfos())
        {
            if (item.Name is ".git" or ".DS_Store")
                continue;

            try
            {
                var isSymlink = item.LinkTarget is not null || (item.Attributes & FileAttributes.ReparsePoint) != 0;
                var isDir = item is DirectoryInfo;
                if (isSymlink && !isDir && Directory.Exists(item.FullName))
                    isDir = true;

                long length = 0;
                if (!isDir && item is FileInfo fi)
                {
                    try { length = fi.Length; }
                    catch { length = 0; }
                }

                list.Add(new FileEntry(item.Name, item.FullName, isDir, length, isSymlink));
            }
            catch (Exception ex) when (ex is UnauthorizedAccessException or IOException)
            {
                // Skip entries deleted or locked mid-scan.
            }
        }

        return SortEntries(list);
    }

    private static FileEntry[] SortEntries(IEnumerable<FileEntry> entries) =>
        entries
            .OrderByDescending(e => e.Directory)
            .ThenBy(e => e.Name, StringComparer.OrdinalIgnoreCase)
            .ThenBy(e => e.Name, StringComparer.Ordinal)
            .ToArray();

    private static async Task<byte[]> ReadLocalFileAsync(string path, CancellationToken cancellation)
    {
        if (Directory.Exists(path))
            throw new IOException("Choose a regular file.");

        await using var stream = new FileStream(
            path,
            FileMode.Open,
            FileAccess.Read,
            FileShare.ReadWrite | FileShare.Delete,
            bufferSize: 65536,
            useAsync: true);

        if (stream.Length > MaxFileSize)
            throw new IOException("The file exceeds 10 MB.");

        using var output = new MemoryStream(stream.CanSeek ? (int)Math.Min(stream.Length, MaxFileSize) : 65536);
        var buffer = new byte[65536];
        int read;
        while ((read = await stream.ReadAsync(buffer, cancellation).ConfigureAwait(false)) > 0)
        {
            if (output.Length + read > MaxFileSize)
                throw new IOException("The file exceeds 10 MB.");
            output.Write(buffer, 0, read);
        }
        return output.ToArray();
    }

    private static async Task TrashWindowsAsync(string fullPath, bool directory, CancellationToken cancellation)
    {
        var trimmed = Path.TrimEndingDirectorySeparator(fullPath);
        if (!File.Exists(trimmed) && !Directory.Exists(trimmed))
            throw new FileNotFoundException("The selected file or folder no longer exists.", trimmed);

        var sentNative = await Task.Run(() => TryWin32RecycleBin(trimmed), cancellation).ConfigureAwait(false);
        if (sentNative)
            return;

        // Fallback via PowerShell Shell.Application / built-in Windows shell Recycle Bin verb.
        var powershell = Executable.Find(
            "powershell.exe",
            Path.Combine(Environment.SystemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe"));
        var escaped = trimmed.Replace("'", "''");
        var isDirLiteral = (directory || Directory.Exists(trimmed)) ? "$true" : "$false";
        var script = $$"""
            $ErrorActionPreference = 'Stop'
            $target = '{{escaped}}'
            $isDir = {{isDirLiteral}}
            try {
                Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop
                if ($isDir) {
                    [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($target, 'OnlyErrorDialogs', 'SendToRecycleBin')
                } else {
                    [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile($target, 'OnlyErrorDialogs', 'SendToRecycleBin')
                }
            } catch {
                $shell = New-Object -ComObject Shell.Application
                $parent = Split-Path -LiteralPath $target -Parent
                $leaf = Split-Path -LiteralPath $target -Leaf
                $ns = $shell.NameSpace($parent)
                $item = if ($ns) { $ns.ParseName($leaf) } else { $null }
                if (-not $item) { throw "Cannot move '$target' to Recycle Bin." }
                $item.InvokeVerb('delete')
            }
            """;
        var encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(script));
        await CommandRunner.Run(
            new(powershell, ["-NoLogo", "-NoProfile", "-NonInteractive", "-EncodedCommand", encoded]),
            seconds: 15,
            cancellation: cancellation).ConfigureAwait(false);
    }

    private static bool TryWin32RecycleBin(string trimmedFullPath)
    {
        if (!OperatingSystem.IsWindows() || IntPtr.Size != 8)
            return false;

        try
        {
            var doubleNullFrom = trimmedFullPath + "\0\0";
            var op = new Win32Shell.SHFILEOPSTRUCTW64
            {
                wFunc = Win32Shell.FO_DELETE,
                pFrom = doubleNullFrom,
                fFlags = Win32Shell.FOF_ALLOWUNDO | Win32Shell.FOF_NOCONFIRMATION | Win32Shell.FOF_NOERRORUI | Win32Shell.FOF_SILENT
            };
            var rc = Win32Shell.SHFileOperationW(ref op);
            return rc == 0 && !op.fAnyOperationsAborted && !File.Exists(trimmedFullPath) && !Directory.Exists(trimmedFullPath);
        }
        catch
        {
            return false;
        }
    }

    private static void TrashXdgLocal(string fullPath)
    {
        var trimmed = fullPath.Length > 1 ? Path.TrimEndingDirectorySeparator(fullPath) : fullPath;
        var fileInfo = new FileInfo(trimmed);
        var dirInfo = new DirectoryInfo(trimmed);
        var existsAsSymlink = fileInfo.LinkTarget is not null || dirInfo.LinkTarget is not null;
        if (!existsAsSymlink && !fileInfo.Exists && !dirInfo.Exists)
            throw new FileNotFoundException("The selected file or folder does not exist.", trimmed);

        var xdgData = Environment.GetEnvironmentVariable("XDG_DATA_HOME");
        if (string.IsNullOrWhiteSpace(xdgData))
            xdgData = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".local", "share");

        var trashRoot = Path.Combine(xdgData, "Trash");
        var filesDir = Path.Combine(trashRoot, "files");
        var infoDir = Path.Combine(trashRoot, "info");

        Directory.CreateDirectory(filesDir);
        Directory.CreateDirectory(infoDir);
        TryRestrictDirectory(trashRoot);
        TryRestrictDirectory(filesDir);
        TryRestrictDirectory(infoDir);

        var baseName = Path.GetFileName(trimmed);
        if (string.IsNullOrEmpty(baseName))
            baseName = "item";

        var encodedPath = PercentEncodeXdgTrashPath(trimmed);
        var deletionDate = DateTime.Now.ToString("yyyy-MM-dd'T'HH:mm:ss", CultureInfo.InvariantCulture);
        var trashInfoContent = $"[Trash Info]\nPath={encodedPath}\nDeletionDate={deletionDate}\n";

        var candidate = baseName;
        var counter = 0;
        string infoPath;

        while (true)
        {
            var targetFilePath = Path.Combine(filesDir, candidate);
            infoPath = Path.Combine(infoDir, candidate + ".trashinfo");

            if (PathExistsOrSymlink(targetFilePath) || PathExistsOrSymlink(infoPath))
            {
                counter++;
                candidate = $"{counter}-{baseName}";
                continue;
            }

            try
            {
                using var infoStream = new FileStream(infoPath, FileMode.CreateNew, FileAccess.Write, FileShare.None);
                var infoBytes = Encoding.UTF8.GetBytes(trashInfoContent);
                infoStream.Write(infoBytes);
                infoStream.Flush(flushToDisk: true);
                break;
            }
            catch (IOException)
            {
                counter++;
                candidate = $"{counter}-{baseName}";
            }
        }

        var destinationPath = Path.Combine(filesDir, candidate);
        try
        {
            MovePathAcrossFilesystems(trimmed, destinationPath);
        }
        catch
        {
            try { File.Delete(infoPath); } catch { }
            throw;
        }
    }

    private static void MovePathAcrossFilesystems(string source, string destination)
    {
        var isDir = Directory.Exists(source) && new DirectoryInfo(source).LinkTarget is null;
        try
        {
            if (isDir)
                Directory.Move(source, destination);
            else
                File.Move(source, destination);
        }
        catch (IOException)
        {
            // Handle cross-device EXDEV moves (e.g., /tmp -> ~/.local/share/Trash).
            if (isDir)
            {
                CopyDirectoryRecursive(source, destination);
                Directory.Delete(source, recursive: true);
            }
            else
            {
                File.Copy(source, destination, overwrite: false);
                File.Delete(source);
            }
        }
    }

    private static void CopyDirectoryRecursive(string sourceDir, string destinationDir)
    {
        Directory.CreateDirectory(destinationDir);
        foreach (var file in Directory.EnumerateFiles(sourceDir))
        {
            var destFile = Path.Combine(destinationDir, Path.GetFileName(file));
            var fi = new FileInfo(file);
            if (fi.LinkTarget is { } target)
                File.CreateSymbolicLink(destFile, target);
            else
                File.Copy(file, destFile, overwrite: false);
        }
        foreach (var subDir in Directory.EnumerateDirectories(sourceDir))
        {
            var destSub = Path.Combine(destinationDir, Path.GetFileName(subDir));
            var di = new DirectoryInfo(subDir);
            if (di.LinkTarget is { } target)
                Directory.CreateSymbolicLink(destSub, target);
            else
                CopyDirectoryRecursive(subDir, destSub);
        }
    }

    private static bool PathExistsOrSymlink(string path) =>
        File.Exists(path) ||
        Directory.Exists(path) ||
        new FileInfo(path).LinkTarget is not null ||
        new DirectoryInfo(path).LinkTarget is not null;

    private static string PercentEncodeXdgTrashPath(string path)
    {
        var bytes = Encoding.UTF8.GetBytes(path);
        var sb = new StringBuilder(bytes.Length + 16);
        foreach (var b in bytes)
        {
            var ch = (char)b;
            var unreserved = (b is >= (byte)'A' and <= (byte)'Z') ||
                             (b is >= (byte)'a' and <= (byte)'z') ||
                             (b is >= (byte)'0' and <= (byte)'9') ||
                             ch is '/' or '-' or '.' or '_' or '~';
            if (unreserved)
                sb.Append(ch);
            else
                sb.Append('%').Append(b.ToString("X2", CultureInfo.InvariantCulture));
        }
        return sb.ToString();
    }

    private static void TryRestrictDirectory(string path)
    {
        if (OperatingSystem.IsWindows())
            return;
        try
        {
            File.SetUnixFileMode(path, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        }
        catch { }
    }

    private Task<byte[]> RunRemoteAsync(
        ExecutionLocation location,
        string action,
        string extra = "",
        byte[]? input = null,
        CancellationToken cancellation = default)
    {
        var home = location with { Directory = "~" };
        var cmd = home.Command(connections, "python3", "-c", RemoteFsScript, action, location.Directory, extra);
        return CommandRunner.Run(cmd, input, seconds: 30, cancellation: cancellation);
    }

    private static class Win32Shell
    {
        internal const uint FO_DELETE = 0x0003;
        internal const ushort FOF_SILENT = 0x0004;
        internal const ushort FOF_NOCONFIRMATION = 0x0010;
        internal const ushort FOF_ALLOWUNDO = 0x0040;
        internal const ushort FOF_NOERRORUI = 0x0400;

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        internal struct SHFILEOPSTRUCTW64
        {
            public nint hwnd;
            public uint wFunc;
            [MarshalAs(UnmanagedType.LPWStr)]
            public string pFrom;
            [MarshalAs(UnmanagedType.LPWStr)]
            public string? pTo;
            public ushort fFlags;
            [MarshalAs(UnmanagedType.Bool)]
            public bool fAnyOperationsAborted;
            public nint hNameMappings;
            [MarshalAs(UnmanagedType.LPWStr)]
            public string? lpszProgressTitle;
        }

        [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
        internal static extern int SHFileOperationW(ref SHFILEOPSTRUCTW64 lpFileOp);
    }
}

public sealed record TextFile(
    string Text,
    string LineEndings,
    bool HasBom,
    bool BigEndian,
    bool Utf16)
{
    private static readonly UTF8Encoding StrictUtf8 = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    private static readonly HashSet<string> BinaryExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        ".pdf", ".png", ".jpg", ".jpeg", ".gif", ".heic", ".webp", ".tiff", ".tif",
        ".bmp", ".ico", ".woff", ".woff2", ".ttf", ".otf", ".zip", ".gz", ".tar",
        ".7z", ".exe", ".dll", ".so", ".dylib", ".pdb", ".mp3", ".mp4", ".mov", ".wasm"
    };

    public static TextFile? Read(byte[] bytes, string? filePath = null)
    {
        ArgumentNullException.ThrowIfNull(bytes);

        if (!string.IsNullOrEmpty(filePath) && BinaryExtensions.Contains(Path.GetExtension(filePath)))
            return null;

        ReadOnlySpan<byte> input = bytes;
        var utf8Bom = input.StartsWith((ReadOnlySpan<byte>)[0xEF, 0xBB, 0xBF]);
        var utf16Be = input.StartsWith((ReadOnlySpan<byte>)[0xFE, 0xFF]);
        var utf16Le = input.StartsWith((ReadOnlySpan<byte>)[0xFF, 0xFE]);
        var utf16 = utf16Be || utf16Le;

        if (!utf16 && input.Contains((byte)0))
            return null;

        if (utf16 && (input.Length % 2) != 0)
            return null;

        Encoding encoding = utf16
            ? new UnicodeEncoding(bigEndian: utf16Be, byteOrderMark: false, throwOnInvalidBytes: true)
            : StrictUtf8;

        try
        {
            var body = input[(utf16 ? 2 : utf8Bom ? 3 : 0)..];
            var text = encoding.GetString(body);
            foreach (var ch in text)
            {
                if (char.IsControl(ch) && ch is not ('\r' or '\n' or '\t' or '\f'))
                    return null;
            }

            var firstBreak = text.IndexOfAny(['\r', '\n']);
            var lineEndings = firstBreak < 0
                ? "\n"
                : text[firstBreak] == '\r'
                    ? (firstBreak + 1 < text.Length && text[firstBreak + 1] == '\n' ? "\r\n" : "\r")
                    : "\n";

            return new TextFile(
                Text: text,
                LineEndings: lineEndings,
                HasBom: utf8Bom || utf16,
                BigEndian: utf16Be,
                Utf16: utf16);
        }
        catch (DecoderFallbackException)
        {
            return null;
        }
    }

    public byte[] Encode(string text)
    {
        ArgumentNullException.ThrowIfNull(text);
        var normalized = string.Equals(text, Text, StringComparison.Ordinal)
            ? text
            : text.Replace("\r\n", "\n", StringComparison.Ordinal)
                  .Replace('\r', '\n')
                  .Replace("\n", LineEndings, StringComparison.Ordinal);

        Encoding encoding = Utf16
            ? new UnicodeEncoding(BigEndian, HasBom, throwOnInvalidBytes: true)
            : new UTF8Encoding(HasBom, throwOnInvalidBytes: true);

        var preamble = encoding.GetPreamble();
        var payload = encoding.GetBytes(normalized);
        if (preamble.Length == 0)
            return payload;

        var combined = new byte[preamble.Length + payload.Length];
        Buffer.BlockCopy(preamble, 0, combined, 0, preamble.Length);
        Buffer.BlockCopy(payload, 0, combined, preamble.Length, payload.Length);
        return combined;
    }
}
