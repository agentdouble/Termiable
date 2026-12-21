using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Threading.Channels;
using Termiable.Core.Terminal;
using Termiable.Linux.Native;

namespace Termiable.Linux.Terminal;

internal sealed unsafe class PosixPtyProcess : ITerminalProcess
{
    private const int MaximumPendingBytes = 1024 * 1024;

    private readonly int rootPid;
    private volatile int masterFd;
    private readonly Channel<byte[]> inputQueue = Channel.CreateUnbounded<byte[]>(
        new UnboundedChannelOptions { SingleReader = true });
    private readonly Action<ReadOnlyMemory<byte>> onOutput;
    private readonly Action<TerminalExitInfo> onExit;
    private long pendingBytes;
    private int disposed;
    private int exitReported;

    public int ProcessId => rootPid;

    private PosixPtyProcess(int masterFd, int rootPid, Action<ReadOnlyMemory<byte>> onOutput, Action<TerminalExitInfo> onExit)
    {
        this.masterFd = masterFd;
        this.rootPid = rootPid;
        this.onOutput = onOutput;
        this.onExit = onExit;

        var readThread = new Thread(ReadLoop) { IsBackground = true, Name = $"Termiable-PTY-Read-{rootPid}" };
        var writeThread = new Thread(WriteLoop) { IsBackground = true, Name = $"Termiable-PTY-Write-{rootPid}" };
        readThread.Start();
        writeThread.Start();
    }

    public static PosixPtyProcess Start(
        ConsoleCommand command,
        short columns,
        short rows,
        short pixelWidth,
        short pixelHeight,
        Action<ReadOnlyMemory<byte>> onOutput,
        Action<TerminalExitInfo> onExit)
    {
        var argvStrings = new List<string>(command.Arguments.Count + 1) { command.Executable };
        argvStrings.AddRange(command.Arguments);

        var envMap = new Dictionary<string, string>(StringComparer.Ordinal);
        foreach (System.Collections.DictionaryEntry entry in Environment.GetEnvironmentVariables())
        {
            if (entry.Key is string k && entry.Value is string v)
                envMap[k] = v;
        }
        envMap["TERM"] = "xterm-256color";
        envMap["COLORTERM"] = "truecolor";
        envMap["TERM_PROGRAM"] = "Mimpli";
        envMap.Remove("NO_COLOR");
        if (string.IsNullOrWhiteSpace(envMap.GetValueOrDefault("LANG")))
            envMap["LANG"] = "en_US.UTF-8";

        if (command.Environment is not null)
        {
            foreach (var (k, v) in command.Environment)
            {
                if (v is null) envMap.Remove(k);
                else envMap[k] = v;
            }
        }

        var argvPtrs = new nint[argvStrings.Count + 1];
        var envPtrs = new nint[envMap.Count + 1];
        try
        {
            for (var i = 0; i < argvStrings.Count; i++)
                argvPtrs[i] = Marshal.StringToCoTaskMemUTF8(argvStrings[i]);
            var eIdx = 0;
            foreach (var (k, v) in envMap)
                envPtrs[eIdx++] = Marshal.StringToCoTaskMemUTF8($"{k}={v}");

            Span<byte> errBuf = stackalloc byte[512];
            int fd;
            int pid;
            fixed (nint* pArgv = argvPtrs)
            fixed (nint* pEnv = envPtrs)
            fixed (byte* pErr = errBuf)
            {
                fd = LinuxNative.tl_pty_spawn(command.Executable, pArgv, pEnv, command.Directory,
                    columns, rows, pixelWidth, pixelHeight, out pid, pErr, errBuf.Length);
            }

            if (fd < 0)
            {
                var nul = errBuf.IndexOf((byte)0);
                var msg = Encoding.UTF8.GetString(nul >= 0 ? errBuf[..nul] : errBuf);
                throw new InvalidOperationException(string.IsNullOrWhiteSpace(msg) ? "Failed to spawn POSIX PTY." : msg);
            }

            return new PosixPtyProcess(fd, pid, onOutput, onExit);
        }
        finally
        {
            foreach (var p in argvPtrs) if (p != 0) Marshal.FreeCoTaskMem(p);
            foreach (var p in envPtrs) if (p != 0) Marshal.FreeCoTaskMem(p);
        }
    }

    public bool Send(byte[] bytes)
    {
        if (Volatile.Read(ref disposed) != 0 || masterFd < 0) return false;
        if (bytes.Length == 0) return true;
        if (Interlocked.Add(ref pendingBytes, bytes.Length) > MaximumPendingBytes)
        {
            Interlocked.Add(ref pendingBytes, -bytes.Length);
            return false;
        }
        var copy = bytes.ToArray();
        if (!inputQueue.Writer.TryWrite(copy))
        {
            Interlocked.Add(ref pendingBytes, -copy.Length);
            return false;
        }
        return true;
    }

    public void Resize(short columns, short rows, short pixelWidth = 0, short pixelHeight = 0)
    {
        var fd = masterFd;
        if (fd >= 0 && Volatile.Read(ref disposed) == 0)
            _ = LinuxNative.tl_pty_resize(fd, columns, rows, pixelWidth, pixelHeight);
    }

    public string? TryGetForegroundDirectory()
    {
        var fd = masterFd;
        if (fd < 0 || Volatile.Read(ref disposed) != 0) return null;
        Span<byte> buf = stackalloc byte[4096];
        fixed (byte* ptr = buf)
        {
            var len = LinuxNative.tl_pty_foreground_cwd(fd, rootPid, ptr, buf.Length);
            return len > 0 ? Encoding.UTF8.GetString(buf[..len]) : null;
        }
    }

    public string? ReadForegroundInfoJson()
    {
        var fd = masterFd;
        if (fd < 0 || Volatile.Read(ref disposed) != 0) return null;
        var buf = new byte[65536];
        fixed (byte* ptr = buf)
        {
            var len = LinuxNative.tl_pty_foreground_info(fd, rootPid, ptr, buf.Length);
            return len > 0 ? Encoding.UTF8.GetString(buf, 0, len) : null;
        }
    }

    public IReadOnlyList<int> GetForegroundPids()
    {
        var json = ReadForegroundInfoJson();
        if (string.IsNullOrEmpty(json)) return [];
        try
        {
            using var doc = JsonDocument.Parse(json);
            return doc.RootElement.GetProperty("pids").EnumerateArray()
                .Select(p => p.GetProperty("pid").GetInt32())
                .ToArray();
        }
        catch { return []; }
    }

    public IReadOnlyList<string> GetForegroundOpenFiles()
    {
        var json = ReadForegroundInfoJson();
        if (string.IsNullOrEmpty(json)) return [];
        try
        {
            using var doc = JsonDocument.Parse(json);
            return doc.RootElement.GetProperty("files").EnumerateArray()
                .Select(f => f.GetString()!)
                .Where(s => !string.IsNullOrEmpty(s))
                .ToArray();
        }
        catch { return []; }
    }

    public bool IsForegroundShell()
    {
        var json = ReadForegroundInfoJson();
        if (string.IsNullOrEmpty(json)) return false;
        try
        {
            using var doc = JsonDocument.Parse(json);
            return doc.RootElement.TryGetProperty("is_shell", out var prop) && prop.GetBoolean();
        }
        catch { return false; }
    }

    private void ReadLoop()
    {
        var buffer = new byte[32768];
        Exception? readErr = null;
        try
        {
            while (Volatile.Read(ref disposed) == 0)
            {
                var fd = masterFd;
                if (fd < 0) break;
                int count;
                fixed (byte* ptr = buffer)
                    count = LinuxNative.tl_pty_read(fd, ptr, buffer.Length);
                if (count <= 0) break;
                onOutput(buffer.AsMemory(0, count));
            }
        }
        catch (Exception ex)
        {
            if (Volatile.Read(ref disposed) == 0) readErr = ex;
        }

        inputQueue.Writer.TryComplete();
        var exitCode = 0;
        for (var i = 0; i < 15; i++)
        {
            var waited = LinuxNative.tl_pty_wait_nonblock(rootPid, out var code);
            if (waited != 0)
            {
                if (waited > 0) exitCode = code;
                break;
            }
            Thread.Sleep(20);
        }

        if (Interlocked.Exchange(ref exitReported, 1) == 0)
            onExit(new TerminalExitInfo(exitCode, readErr));
    }

    private void WriteLoop()
    {
        try
        {
            var reader = inputQueue.Reader;
            while (reader.WaitToReadAsync().AsTask().GetAwaiter().GetResult())
            {
                while (reader.TryRead(out var chunk))
                {
                    Interlocked.Add(ref pendingBytes, -chunk.Length);
                    var fd = masterFd;
                    if (fd < 0 || Volatile.Read(ref disposed) != 0) return;
                    fixed (byte* ptr = chunk)
                    {
                        if (LinuxNative.tl_pty_write(fd, ptr, chunk.Length) < 0)
                            return;
                    }
                }
            }
        }
        catch
        {
            // Pipe closed during shutdown.
        }
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref disposed, 1) != 0) return;
        inputQueue.Writer.TryComplete();
        var fd = Interlocked.Exchange(ref masterFd, -1);
        LinuxNative.tl_pty_terminate_tree(rootPid, fd);
        if (Interlocked.Exchange(ref exitReported, 1) == 0)
            onExit(new TerminalExitInfo(0, null));
    }
}
