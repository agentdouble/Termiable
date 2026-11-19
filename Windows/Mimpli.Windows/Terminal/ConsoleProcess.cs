using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading.Channels;
using Microsoft.Win32.SafeHandles;
using static Mimpli.Windows.Terminal.ConsoleNative;

namespace Mimpli.Windows.Terminal;

internal sealed class ConsoleProcess : IDisposable
{
    private readonly object gate = new();
    private readonly FileStream input;
    private readonly FileStream output;
    private readonly SafeFileHandle job;
    private readonly WaitHandle process;
    private readonly Task reader;
    private readonly Task writer;
    private readonly Action<Exception?> finished;
    private readonly RegisteredWaitHandle wait;
    private readonly Channel<byte[]> writes = Channel.CreateBounded<byte[]>(new BoundedChannelOptions(128)
    {
        SingleReader = true
    });
    private nint console;
    private volatile bool closed;
    private Exception? error;
    private int pendingInput;
    private const int InputLimit = 1024 * 1024;

    private ConsoleProcess(nint console, SafeFileHandle write, SafeFileHandle read, SafeFileHandle job,
        SafeWaitHandle process, Action<ReadOnlyMemory<byte>> receive, Action<Exception?> finished)
    {
        this.console = console;
        this.job = job;
        this.process = new ProcessWaitHandle(process);
        this.finished = finished;
        input = new FileStream(write, FileAccess.Write);
        output = new FileStream(read, FileAccess.Read);
        lock (gate)
        {
            reader = Task.Factory.StartNew(() => Read(receive), CancellationToken.None,
                TaskCreationOptions.LongRunning, TaskScheduler.Default);
            writer = Task.Run(Write);
            wait = ThreadPool.RegisterWaitForSingleObject(this.process, (_, _) => Dispose(), null,
                Timeout.Infinite, executeOnlyOnce: true);
        }
    }

    internal static ConsoleProcess Start(ConsoleCommand command, int columns, int rows,
        Action<ReadOnlyMemory<byte>> receive, Action<Exception?> finished)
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
                Marshal.ThrowExceptionForHR(CreatePseudoConsole(new((short)columns, (short)rows), childInput, childOutput, 0, out console));
            childInput.Dispose();
            job = CreateJobObject(0, null);
            Check(!job.IsInvalid);
            var limits = new ExtendedLimits { Basic = new BasicLimits { Flags = KillOnJobClose } };
            Check(SetInformationJobObject(job, JobExtendedLimits, ref limits, Marshal.SizeOf<ExtendedLimits>()));
            process = Launch(command, console, job);
            return new ConsoleProcess(console, write, read, job, process, receive, finished);
        }
        catch
        {
            job?.Dispose();
            process?.Dispose();
            write.Dispose();
            read?.Dispose();
            if (console != 0) ClosePseudoConsole(console);
            throw;
        }
    }

    private static SafeWaitHandle Launch(ConsoleCommand command, nint console, SafeFileHandle job)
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
                Startup = new StartupInfo { Size = Marshal.SizeOf<StartupInfoEx>() },
                Attributes = attributes
            };
            if (command.Environment is { Count: > 0 } variables)
            {
                var entries = new SortedDictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                foreach (System.Collections.DictionaryEntry pair in Environment.GetEnvironmentVariables())
                    entries[(string)pair.Key] = (string)pair.Value!;
                foreach (var pair in variables) entries[pair.Key] = pair.Value;
                environment = Marshal.StringToHGlobalUni(string.Join('\0', entries.Select(pair => pair.Key + "=" + pair.Value)) + "\0");
            }
            Check(CreateProcess(command.Executable, command.CommandLine(), 0, 0, false, SuspendedWithAttributes | UnicodeEnvironment,
                environment, command.Directory, ref info, out var child));
            var process = new SafeWaitHandle(child.Process, true);
            using var thread = new SafeWaitHandle(child.Thread, true);
            try
            {
                Check(AssignProcessToJobObject(job, process));
                Check(ResumeThread(thread) != uint.MaxValue);
                return process;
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
            if (initialized) DeleteProcThreadAttributeList(attributes);
            Marshal.FreeHGlobal(attributes);
            Marshal.FreeHGlobal(environment);
        }
    }

    internal bool Send(byte[] bytes)
    {
        if (closed || bytes.Length > InputLimit) return false;
        if (Interlocked.Add(ref pendingInput, bytes.Length) <= InputLimit && writes.Writer.TryWrite(bytes))
            return true;
        Interlocked.Add(ref pendingInput, -bytes.Length);
        return false;
    }

    internal void Resize(int columns, int rows)
    {
        lock (gate)
            if (!closed)
                Marshal.ThrowExceptionForHR(ResizePseudoConsole(console, new((short)columns, (short)rows)));
    }

    private void Read(Action<ReadOnlyMemory<byte>> receive)
    {
        try
        {
            var buffer = new byte[32768];
            int count;
            while ((count = output.Read(buffer)) > 0)
                receive(buffer.AsMemory(0, count));
        }
        catch (Exception failure) when (failure is IOException or OperationCanceledException or InvalidOperationException)
        {
            if (!closed) error = failure;
        }
        finally
        {
            Dispose();
        }
    }

    private async Task Write()
    {
        try
        {
            await foreach (var bytes in writes.Reader.ReadAllAsync())
            {
                if (closed) break;
                input.Write(bytes);
                input.Flush();
                Interlocked.Add(ref pendingInput, -bytes.Length);
            }
        }
        catch (IOException failure)
        {
            if (!closed) error = failure;
            Dispose();
        }
    }

    public void Dispose()
    {
        lock (gate)
        {
            if (closed) return;
            closed = true;
            writes.Writer.TryComplete();
            wait.Unregister(null);
            var handle = console;
            console = 0;
            _ = Task.Run(async () =>
            {
                job.Dispose();
                ClosePseudoConsole(handle);
                await Task.WhenAll(reader, writer);
                input.Dispose();
                output.Dispose();
                process.Dispose();
                finished(error);
            });
        }
    }

    private static void Check(bool success)
    {
        if (!success) throw new Win32Exception();
    }

    private sealed class ProcessWaitHandle : WaitHandle
    {
        internal ProcessWaitHandle(SafeWaitHandle handle) => SafeWaitHandle = handle;
    }
}
