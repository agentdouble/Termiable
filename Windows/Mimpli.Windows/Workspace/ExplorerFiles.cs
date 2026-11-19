using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Microsoft.VisualBasic.FileIO;

namespace Mimpli.Windows.Workspace;

internal sealed record FileEntry(string Name, string Path, bool Directory, long Length);
internal sealed record FileRevision(byte[] Bytes, string Fingerprint);

internal sealed class ExplorerFiles(IReadOnlyList<SshConnection> connections)
{
    internal const int Limit = 10 * 1024 * 1024;

    private const string FileScript = """
        import hashlib, json, os, shutil, stat, sys, tempfile, time
        op, path, arg = sys.argv[1:]
        path = os.path.expanduser(path)
        max_size = 10 * 1024 * 1024
        def snapshot(file):
            if not stat.S_ISREG(os.stat(file).st_mode): raise ValueError('Choose a regular file.')
            with open(file, 'rb') as handle:
                data = handle.read(max_size + 1)
            if len(data) > max_size: raise ValueError('The file exceeds 10 MB.')
            return data
        if op == 'list':
            with os.scandir(path) as entries:
                result = []
                for e in entries:
                    try:
                        directory = e.is_dir()
                        length = 0 if directory else e.stat().st_size
                        result.append({'name': e.name, 'path': e.path, 'directory': directory, 'length': length})
                    except (FileNotFoundError, PermissionError):
                        continue
            print(json.dumps(sorted(result, key=lambda e: (not e['directory'], e['name'].casefold()))))
        elif op == 'read':
            sys.stdout.buffer.write(snapshot(path))
        elif op == 'write':
            data = sys.stdin.buffer.read(max_size + 1)
            if len(data) > max_size: raise ValueError('The file exceeds 10 MB.')
            path = os.path.realpath(path)
            mode = stat.S_IMODE(os.stat(path).st_mode)
            fd, temporary = tempfile.mkstemp(prefix='.mimpli-', dir=os.path.dirname(path))
            try:
                with os.fdopen(fd, 'wb') as handle:
                    handle.write(data)
                    handle.flush()
                    os.fsync(handle.fileno())
                    os.fchmod(handle.fileno(), mode)
                if hashlib.sha256(snapshot(path)).hexdigest() != arg:
                    raise ValueError('The file changed on disk. Reload it before saving.')
                os.replace(temporary, path)
            finally:
                if os.path.exists(temporary): os.unlink(temporary)
        elif op == 'newfile':
            with open(path, 'xb'): pass
        elif op == 'newdir':
            os.mkdir(path)
        elif op == 'move':
            if os.path.lexists(arg): raise FileExistsError('The destination already exists.')
            os.rename(path, arg)
        elif op == 'trash':
            root = os.path.expanduser(os.environ.get('XDG_DATA_HOME', '~/.local/share'))
            root = os.path.join(root, 'Trash')
            files = os.path.join(root, 'files')
            info = os.path.join(root, 'info')
            os.makedirs(files, mode=0o700, exist_ok=True)
            os.makedirs(info, mode=0o700, exist_ok=True)
            from urllib.parse import quote_from_bytes
            source = quote_from_bytes(os.fsencode(os.path.abspath(path)))
            name = os.path.basename(path.rstrip('/'))
            candidate = name
            number = 0
            while os.path.lexists(os.path.join(files, candidate)) or os.path.lexists(os.path.join(info, candidate + '.trashinfo')):
                number += 1
                candidate = str(number) + '-' + name
            annotation = os.path.join(info, candidate + '.trashinfo')
            claimed = False
            try:
                with open(annotation, 'x', encoding='utf-8') as handle:
                    claimed = True
                    handle.write('[Trash Info]\nPath=' + source + '\nDeletionDate=' + time.strftime('%Y-%m-%dT%H:%M:%S') + '\n')
                shutil.move(path, os.path.join(files, candidate))
            except Exception:
                if claimed: os.unlink(annotation)
                raise
        """;

    internal Task<FileEntry[]> List(ExecutionLocation location)
    {
        if (location.Kind != HostKind.Windows) return ListRemote(location);
        return Task.Run(() => new DirectoryInfo(location.Directory).EnumerateFileSystemInfos()
            .Select(item => new FileEntry(item.Name, item.FullName, item is DirectoryInfo, item is FileInfo file ? file.Length : 0))
            .OrderByDescending(item => item.Directory).ThenBy(item => item.Name, StringComparer.OrdinalIgnoreCase)
            .ToArray());
    }

    private async Task<FileEntry[]> ListRemote(ExecutionLocation location)
    {
        var output = await Run(location, "list").ConfigureAwait(false);
        return JsonSerializer.Deserialize<FileEntry[]>(output, WorkspaceStore.Json) ?? [];
    }

    internal async Task<FileRevision> Read(ExecutionLocation location)
    {
        var data = location.Kind == HostKind.Windows
            ? await ReadLocal(location.Directory).ConfigureAwait(false)
            : await Run(location, "read").ConfigureAwait(false);
        return new(data, Fingerprint(data));
    }

    private static async Task<byte[]> ReadLocal(string path)
    {
        await using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 65536, true);
        if (stream.Length > Limit) throw new IOException("The file exceeds 10 MB.");
        using var output = new MemoryStream((int)stream.Length);
        var buffer = new byte[65536];
        int count;
        while ((count = await stream.ReadAsync(buffer).ConfigureAwait(false)) > 0)
        {
            if (output.Length + count > Limit) throw new IOException("The file exceeds 10 MB.");
            output.Write(buffer, 0, count);
        }
        return output.ToArray();
    }

    internal async Task<string> Save(ExecutionLocation location, byte[] data, string fingerprint)
    {
        if (data.Length > Limit) throw new IOException("The file exceeds 10 MB.");
        if (location.Kind != HostKind.Windows)
        {
            await Run(location, "write", fingerprint, data).ConfigureAwait(false);
            return Fingerprint(data);
        }

        var path = new FileInfo(location.Directory).ResolveLinkTarget(true)?.FullName ?? location.Directory;
        var temp = path + ".mimpli-" + Guid.NewGuid().ToString("N");
        try
        {
            await File.WriteAllBytesAsync(temp, data).ConfigureAwait(false);
            if (Fingerprint(await ReadLocal(path).ConfigureAwait(false)) != fingerprint)
                throw new IOException("The file changed on disk. Reload it before saving.");
            File.Replace(temp, path, null);
        }
        finally
        {
            File.Delete(temp);
        }
        return Fingerprint(data);
    }

    internal Task New(ExecutionLocation location, bool directory)
    {
        if (location.Kind != HostKind.Windows) return Run(location, directory ? "newdir" : "newfile");
        return Task.Run(() =>
        {
            if (directory)
            {
                if (Directory.Exists(location.Directory)) throw new IOException("The folder already exists.");
                Directory.CreateDirectory(location.Directory);
            }
            else using (File.Open(location.Directory, FileMode.CreateNew, FileAccess.Write)) { }
        });
    }

    internal Task Move(ExecutionLocation location, string destination, bool directory)
    {
        if (location.Kind != HostKind.Windows) return Run(location, "move", destination);
        return Task.Run(() =>
        {
            if (directory) Directory.Move(location.Directory, destination);
            else File.Move(location.Directory, destination);
        });
    }

    internal Task Trash(ExecutionLocation location, bool directory)
    {
        if (location.Kind != HostKind.Windows) return Run(location, "trash");
        return Task.Run(() =>
        {
            if (directory)
                FileSystem.DeleteDirectory(location.Directory, UIOption.OnlyErrorDialogs, RecycleOption.SendToRecycleBin);
            else
                FileSystem.DeleteFile(location.Directory, UIOption.OnlyErrorDialogs, RecycleOption.SendToRecycleBin);
        });
    }

    private Task<byte[]> Run(ExecutionLocation location, string action, string argument = "", byte[]? input = null)
    {
        var home = location with { Directory = "~" };
        return CommandRunner.Run(home.Command(connections, "python3", "-c", FileScript, action,
            location.Directory, argument), input);
    }

    private static string Fingerprint(byte[] bytes) => Convert.ToHexStringLower(SHA256.HashData(bytes));
}

internal sealed record TextFile(string Text, string LineEndings, bool HasBom, bool BigEndian, bool Utf16)
{
    private static readonly UTF8Encoding Utf8 = new(false, true);

    internal static TextFile? Read(byte[] bytes)
    {
        ReadOnlySpan<byte> input = bytes;
        var utf8Bom = input.StartsWith(new byte[] { 0xef, 0xbb, 0xbf });
        var big = input.StartsWith(new byte[] { 0xfe, 0xff });
        var little = input.StartsWith(new byte[] { 0xff, 0xfe });
        var utf16 = big || little;
        if (!utf16 && input.Contains((byte)0)) return null;
        Encoding encoding = utf16 ? new UnicodeEncoding(big, false, true) : Utf8;
        try
        {
            var text = encoding.GetString(input[(utf16 ? 2 : utf8Bom ? 3 : 0)..]);
            if (text.Any(c => char.IsControl(c) && c is not ('\r' or '\n' or '\t' or '\f'))) return null;
            var first = text.IndexOfAny(['\r', '\n']);
            var lineEndings = first < 0 ? Environment.NewLine :
                text[first] == '\r' ? first + 1 < text.Length && text[first + 1] == '\n' ? "\r\n" : "\r" : "\n";
            return new(text, lineEndings, utf8Bom || utf16, big, utf16);
        }
        catch (DecoderFallbackException) { return null; }
    }

    internal byte[] Encode(string text)
    {
        if (text != Text)
            text = text.Replace("\r\n", "\n").Replace('\r', '\n').Replace("\n", LineEndings);
        Encoding encoding = Utf16 ? new UnicodeEncoding(BigEndian, HasBom, true) : new UTF8Encoding(HasBom, true);
        return [.. encoding.GetPreamble(), .. encoding.GetBytes(text)];
    }
}
