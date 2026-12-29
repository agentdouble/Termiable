using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading.Channels;
using Microsoft.Win32.SafeHandles;
using Termiable.Core.Terminal;
using static Mimpli.Windows.Terminal.ConsoleNative;

namespace Mimpli.Windows.Terminal;

internal sealed class ConsoleProcess : ITerminalProcess
{
    private const int InputLimit = 1024 * 1024;
    private static readonly HashSet<string> IgnoredHelperExes = new(StringComparer.OrdinalIgnoreCase)
    {
        "conhost.exe",
        "openconsole.exe"
    };

    private static readonly HashSet<string> ShellExes = new(StringComparer.OrdinalIgnoreCase)
    {
        "pwsh.exe",
        "powershell.exe",
        "cmd.exe"
    };

    private readonly object gate = new();
    private readonly FileStream input;
    private readonly FileStream output;
    private readonly SafeFileHandle job;
    private readonly SafeWaitHandle processHandle;
    private readonly ProcessWaitHandle processWait;
    private readonly Task reader;
    private readonly Task writer;
    private readonly Action<TerminalExitInfo> finished;
    private readonly RegisteredWaitHandle wait;
    private readonly Channel<byte[]> writes = Channel.CreateBounded<byte[]>(new BoundedChannelOptions(128)
    {
        SingleReader = true
    });

    private nint console;
    private volatile bool inputClosed;
    private volatile bool finalized;
    private volatile bool forceDisposed;
    private Exception? error;
    private int pendingInput;

    public int ProcessId { get; }

    private ConsoleProcess(
        int processId,
        nint console,
        SafeFileHandle write,
        SafeFileHandle read,
        SafeFileHandle job,
        SafeWaitHandle process,
        Action<ReadOnlyMemory<byte>> receive,
        Action<TerminalExitInfo> finished)
    {
        ProcessId = processId;
        this.console = console;
        this.job = job;
        processHandle = process;
        processWait = new ProcessWaitHandle(process);
        this.finished = finished;
        input = new FileStream(write, FileAccess.Write);
        output = new FileStream(read, FileAccess.Read);

        lock (gate)
        {
            reader = Task.Factory.StartNew(
                () => ReadToEof(receive),
                CancellationToken.None,
                TaskCreationOptions.LongRunning,
                TaskScheduler.Default);
            writer = Task.Run(WriteLoop);
            wait = ThreadPool.RegisterWaitForSingleObject(
                processWait,
                (_, _) => OnChildProcessExited(),
                null,
                Timeout.Infinite,
                executeOnlyOnce: true);
        }
    }

    internal static ConsoleProcess Start(
        ConsoleCommand command,
        int columns,
        int rows,
        Action<ReadOnlyMemory<byte>> receive,
        Action<TerminalExitInfo> finished)
    {
        Check(CreatePipe(out var consoleInput, out var write, 0, 0));
        using var childInput = consoleInput;
        SafeFileHandle? read = null;
        SafeFileHandle? job = null;
        SafeWaitHandle? process = null;
        nint console = 0;
        try
        {
            Check(CreatePipe(out read, out var childOutput, 0, 0));
            using (childOutput)
            {
                Marshal.ThrowExceptionForHR(
                    CreatePseudoConsole(new((short)columns, (short)rows), childInput, childOutput, 0, out console));
            }
            childInput.Dispose();

            job = CreateJobObject(0, null);
            Check(!job.IsInvalid);
            var limits = new ExtendedLimits { Basic = new BasicLimits { Flags = KillOnJobClose } };
            Check(SetInformationJobObject(job, JobExtendedLimits, ref limits, Marshal.SizeOf<ExtendedLimits>()));

            var (procHandle, pid) = Launch(command, console, job);
            process = procHandle;
            return new ConsoleProcess(pid, console, write, read, job, process, receive, finished);
        }
        catch
        {
            job?.Dispose();
            process?.Dispose();
            write.Dispose();
            read?.Dispose();
            if (console != 0)
                ClosePseudoConsole(console);
            throw;
        }
    }

    private static (SafeWaitHandle Handle, int ProcessId) Launch(ConsoleCommand command, nint console, SafeFileHandle job)
    {
        nuint size = 0;
        InitializeProcThreadAttributeList(0, 1, 0, ref size);
        Check(size > 0);
        var attributes = Marshal.AllocHGlobal((nint)size);
        nint environment = 0;
        var initialized = false;
        try
        {
            Check(InitializeProcThreadAttributeList(attributes, 1, 0, ref size));
            initialized = true;
            Check(UpdateProcThreadAttribute(attributes, 0, PseudoconsoleAttribute, console, (nuint)nint.Size, 0, 0));
            var info = new StartupInfoEx
            {
                Startup = new StartupInfo
                {
                    Size = Marshal.SizeOf<StartupInfoEx>(),
                    Flags = StartfUseStdHandles
                },
                Attributes = attributes
            };
            if (command.Environment is { Count: > 0 } variables)
            {
                var entries = new SortedDictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                foreach (System.Collections.DictionaryEntry pair in Environment.GetEnvironmentVariables())
                {
                    if (pair.Key is string key && pair.Value is string val)
                        entries[key] = val;
                }
                foreach (var (key, val) in variables)
                {
                    if (val is null)
                        entries.Remove(key);
                    else
                        entries[key] = val;
                }
                environment = Marshal.StringToHGlobalUni(
                    string.Join('\0', entries.Select(pair => pair.Key + "=" + pair.Value)) + "\0");
            }

            var directory = !string.IsNullOrWhiteSpace(command.Directory) && Directory.Exists(command.Directory)
                ? command.Directory
                : null;

            Check(CreateProcess(
                command.Executable,
                command.CommandLine(),
                0,
                0,
                false,
                SuspendedWithAttributes | UnicodeEnvironment,
                environment,
                directory,
                ref info,
                out var child));

            var process = new SafeWaitHandle(child.Process, true);
            using var thread = new SafeWaitHandle(child.Thread, true);
            try
            {
                Check(AssignProcessToJobObject(job, process));
                Check(ResumeThread(thread) != uint.MaxValue);
                return (process, (int)child.ProcessId);
            }
            catch
            {
                TerminateProcess(process, 1);
                process.Dispose();
                throw;
            }
        }
        finally
        {
            if (initialized)
                DeleteProcThreadAttributeList(attributes);
            Marshal.FreeHGlobal(attributes);
            if (environment != 0)
                Marshal.FreeHGlobal(environment);
        }
    }

    public bool Send(byte[] bytes)
    {
        if (inputClosed || bytes.Length > InputLimit)
            return false;
        if (Interlocked.Add(ref pendingInput, bytes.Length) <= InputLimit && writes.Writer.TryWrite(bytes))
            return true;
        Interlocked.Add(ref pendingInput, -bytes.Length);
        return false;
    }

    public void Resize(short columns, short rows, short pixelWidth = 0, short pixelHeight = 0)
    {
        lock (gate)
        {
            if (console != 0 && !finalized)
                Marshal.ThrowExceptionForHR(ResizePseudoConsole(console, new(columns, rows)));
        }
    }

    internal void Resize(int columns, int rows) =>
        Resize((short)Math.Clamp(columns, 1, short.MaxValue), (short)Math.Clamp(rows, 1, short.MaxValue));

    /// <summary>
    /// When the child process exits naturally, close ONLY the PseudoConsole handle so conhost.exe
    /// flushes all remaining buffered VT bytes into the output pipe and closes its write end.
    /// ReadToEof() then drains 100% of trailing bytes to EOF before handles are disposed.
    /// </summary>
    private void OnChildProcessExited()
    {
        nint hpcon;
        lock (gate)
        {
            inputClosed = true;
            writes.Writer.TryComplete();
            hpcon = console;
            console = 0;
        }
        if (hpcon != 0)
            ClosePseudoConsole(hpcon);
    }

    private void ReadToEof(Action<ReadOnlyMemory<byte>> receive)
    {
        try
        {
            var buffer = new byte[32768];
            int count;
            while ((count = output.Read(buffer)) > 0)
            {
                if (!forceDisposed)
                    receive(buffer.AsMemory(0, count));
            }
        }
        catch (Exception failure) when (failure is IOException or ObjectDisposedException or OperationCanceledException or InvalidOperationException)
        {
            if (!inputClosed && !forceDisposed)
                error = failure;
        }
        finally
        {
            _ = CompleteShutdownAsync(terminateJobFirst: false);
        }
    }

    private async Task WriteLoop()
    {
        try
        {
            await foreach (var bytes in writes.Reader.ReadAllAsync().ConfigureAwait(false))
            {
                if (inputClosed || forceDisposed)
                    break;
                await input.WriteAsync(bytes).ConfigureAwait(false);
                await input.FlushAsync().ConfigureAwait(false);
                Interlocked.Add(ref pendingInput, -bytes.Length);
            }
        }
        catch (Exception failure) when (failure is IOException or ObjectDisposedException)
        {
            if (!inputClosed && !forceDisposed)
                error = failure;
            OnChildProcessExited();
        }
    }

    private async Task CompleteShutdownAsync(bool terminateJobFirst)
    {
        nint hpcon;
        lock (gate)
        {
            if (finalized)
                return;
            finalized = true;
            inputClosed = true;
            writes.Writer.TryComplete();
            wait.Unregister(null);
            hpcon = console;
            console = 0;
        }

        if (terminateJobFirst)
        {
            try { job.Dispose(); } catch { }
        }
        if (hpcon != 0)
        {
            try { ClosePseudoConsole(hpcon); } catch { }
        }

        try { await writer.WaitAsync(TimeSpan.FromSeconds(2)).ConfigureAwait(false); } catch { }
        if (Task.CurrentId != reader.Id)
        {
            try { await reader.WaitAsync(TimeSpan.FromSeconds(2)).ConfigureAwait(false); } catch { }
        }

        var exitCode = 0;
        try
        {
            if (!processHandle.IsClosed && !processHandle.IsInvalid && GetExitCodeProcess(processHandle, out var rawCode))
                exitCode = unchecked((int)rawCode);
        }
        catch { }

        if (!terminateJobFirst)
        {
            try { job.Dispose(); } catch { }
        }
        try { input.Dispose(); } catch { }
        try { output.Dispose(); } catch { }
        try { processWait.Dispose(); } catch { }
        try { processHandle.Dispose(); } catch { }

        if (!forceDisposed)
            finished(new TerminalExitInfo(exitCode, error));
    }

    public void Dispose()
    {
        forceDisposed = true;
        _ = Task.Run(() => CompleteShutdownAsync(terminateJobFirst: true));
    }

    // -------------------------------------------------------------------------
    // ITerminalProcess Process Tree & Foreground Inspection
    // -------------------------------------------------------------------------

    public IReadOnlyList<int> GetForegroundPids()
    {
        var descendants = InspectDescendants();
        if (descendants.Count == 0)
            return ProcessId > 0 ? [ProcessId] : [];

        var ordered = descendants.Select(static d => d.Pid).Reverse().ToList();
        if (ProcessId > 0 && !ordered.Contains(ProcessId))
            ordered.Add(ProcessId);
        return ordered;
    }

    public bool IsForegroundShell()
    {
        if (finalized || ProcessId <= 0)
            return false;
        var descendants = InspectDescendants();
        return descendants.All(static d => ShellExes.Contains(d.ExeName));
    }

    public string? TryGetForegroundDirectory()
    {
        if (!OperatingSystem.IsWindows() || IntPtr.Size != 8 || finalized || ProcessId <= 0)
            return null;

        foreach (var candidatePid in GetForegroundPids())
        {
            if (TryReadProcessCurrentDirectory64(candidatePid) is { Length: > 0 } dir && Directory.Exists(dir))
                return Path.TrimEndingDirectorySeparator(dir);
        }
        return null;
    }

    public IReadOnlyList<string> GetForegroundOpenFiles() => [];

    private List<(int Pid, string ExeName)> InspectDescendants()
    {
        var result = new List<(int Pid, string ExeName)>();
        if (!OperatingSystem.IsWindows() || ProcessId <= 0)
            return result;

        var snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if (snapshot == INVALID_HANDLE_VALUE || snapshot == 0)
            return result;

        try
        {
            var byParent = new Dictionary<int, List<(int Pid, string Exe)>>();
            var entry = new ProcessEntry32W { Size = (uint)Marshal.SizeOf<ProcessEntry32W>() };
            if (Process32First(snapshot, ref entry))
            {
                do
                {
                    var pid = (int)entry.ProcessId;
                    var ppid = (int)entry.ParentProcessId;
                    var exe = entry.ExeFile ?? "";
                    if (pid > 0 && !IgnoredHelperExes.Contains(exe))
                    {
                        if (!byParent.TryGetValue(ppid, out var list))
                        {
                            list = [];
                            byParent[ppid] = list;
                        }
                        list.Add((pid, exe));
                    }
                }
                while (Process32Next(snapshot, ref entry));
            }

            var seen = new HashSet<int> { ProcessId };
            var queue = new Queue<int>();
            queue.Enqueue(ProcessId);
            while (queue.Count > 0)
            {
                var cur = queue.Dequeue();
                if (!byParent.TryGetValue(cur, out var children))
                    continue;
                foreach (var child in children)
                {
                    if (!seen.Add(child.Pid))
                        continue;
                    result.Add(child);
                    queue.Enqueue(child.Pid);
                }
            }
        }
        finally
        {
            _ = CloseHandle(snapshot);
        }

        return result;
    }

    private static string? TryReadProcessCurrentDirectory64(int pid)
    {
        var handle = OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ, false, pid);
        if (handle == 0)
            return null;

        try
        {
            if (NtQueryInformationProcess(handle, 0, out var pbi, Marshal.SizeOf<ProcessBasicInformation>(), out _) != 0 ||
                pbi.PebBaseAddress == 0)
            {
                return null;
            }

            // On x64 Windows: PEB + 0x20 -> RTL_USER_PROCESS_PARAMETERS*
            var ptrBuf = new byte[8];
            if (!ReadProcessMemory(handle, pbi.PebBaseAddress + 0x20, ptrBuf, 8, out var readPtr) || readPtr != 8)
                return null;

            var paramsPtr = (nint)BitConverter.ToInt64(ptrBuf, 0);
            if (paramsPtr == 0)
                return null;

            // RTL_USER_PROCESS_PARAMETERS + 0x38 -> CurrentDirectory.DosPath (UNICODE_STRING, 16 bytes on x64)
            var usBuf = new byte[16];
            if (!ReadProcessMemory(handle, paramsPtr + 0x38, usBuf, 16, out var readUs) || readUs != 16)
                return null;

            var byteLen = BitConverter.ToUInt16(usBuf, 0);
            var strPtr = (nint)BitConverter.ToInt64(usBuf, 8);
            if (byteLen is 0 or > 4096 || (byteLen % 2) != 0 || strPtr == 0)
                return null;

            var rawChars = new byte[byteLen];
            if (!ReadProcessMemory(handle, strPtr, rawChars, byteLen, out var readChars) || readChars != byteLen)
                return null;

            return Encoding.Unicode.GetString(rawChars).TrimEnd('\0');
        }
        catch
        {
            return null;
        }
        finally
        {
            _ = CloseHandle(handle);
        }
    }

    private static void Check(bool success)
    {
        if (!success)
            throw new Win32Exception();
    }

    private sealed class ProcessWaitHandle : WaitHandle
    {
        internal ProcessWaitHandle(SafeWaitHandle handle) => SafeWaitHandle = new SafeWaitHandle(handle.DangerousGetHandle(), ownsHandle: false);
    }
}
