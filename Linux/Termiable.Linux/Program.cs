using System.Runtime.InteropServices;
using System.Text;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux;

internal static class Program
{
    public static int Main(string[] args)
    {
        Console.InputEncoding = Encoding.UTF8;
        Console.OutputEncoding = new UTF8Encoding(false);

        string? customDataDirectory = null;
        string? explicitChannel = null;

        for (var i = 0; i < args.Length; i++)
        {
            var arg = args[i];
            switch (arg)
            {
                case "--version":
                case "-v":
                    PrintVersion(explicitChannel);
                    return 0;

                case "--help":
                case "-h":
                    Console.WriteLine("Usage: Termiable [--data <dir>] [--channel dev|prod] [--dev|--prod] [--version]");
                    return 0;

                case "--dev":
                    explicitChannel = "dev";
                    break;

                case "--prod":
                    explicitChannel = "prod";
                    break;

                case "--channel" when i + 1 < args.Length:
                    explicitChannel = ParseChannel(args[++i]);
                    if (explicitChannel is null) return InvalidChannelError();
                    break;

                case var c when c.StartsWith("--channel=", StringComparison.Ordinal):
                    explicitChannel = ParseChannel(c["--channel=".Length..]);
                    if (explicitChannel is null) return InvalidChannelError();
                    break;

                case "--data" when i + 1 < args.Length:
                    customDataDirectory = args[++i];
                    break;

                case var d when d.StartsWith("--data=", StringComparison.Ordinal):
                    customDataDirectory = d["--data=".Length..];
                    break;

                default:
                    Console.Error.WriteLine($"Unsupported option: {arg}");
                    Console.Error.WriteLine("Usage: Termiable [--data <dir>] [--channel dev|prod] [--dev|--prod] [--version]");
                    return 64;
            }
        }

        if (explicitChannel is not null)
            Environment.SetEnvironmentVariable("TERMIABLE_CHANNEL", explicitChannel);

        var channel = explicitChannel ?? AppChannel.Current;
        var dataDirectory = !string.IsNullOrWhiteSpace(customDataDirectory)
            ? Path.GetFullPath(AppChannel.ExpandHome(customDataDirectory))
            : AppChannel.Directory(channel);

        try
        {
            Directory.CreateDirectory(dataDirectory);
            if (!OperatingSystem.IsWindows())
            {
                try
                {
                    File.SetUnixFileMode(dataDirectory,
                        UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
                }
                catch { }
            }
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine($"Failed to initialize Termiable profile directory '{dataDirectory}': {ex.Message}");
            return 1;
        }

        var lockPath = Path.Combine(dataDirectory, "instance.lock");
        FileStream? lockStream;
        try
        {
            lockStream = new FileStream(lockPath, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
            lockStream.SetLength(0);
            var pidBytes = Encoding.UTF8.GetBytes($"{Environment.ProcessId}\n");
            lockStream.Write(pidBytes, 0, pidBytes.Length);
            lockStream.Flush();
        }
        catch (IOException)
        {
            Console.Error.WriteLine($"Termiable is already running for profile '{dataDirectory}' ({lockPath}).");
            return 1;
        }

        using (lockStream)
        {
            var wayland = Environment.GetEnvironmentVariable("WAYLAND_DISPLAY");
            var x11 = Environment.GetEnvironmentVariable("DISPLAY");
            if (OperatingSystem.IsLinux() && string.IsNullOrWhiteSpace(wayland) && string.IsNullOrWhiteSpace(x11))
            {
                Console.Error.WriteLine(
                    "Termiable cannot start without a graphical display: neither WAYLAND_DISPLAY nor DISPLAY is set.");
                return 1;
            }

            int gtkOk;
            try
            {
                gtkOk = LinuxNative.tl_gtk_init();
            }
            catch (DllNotFoundException ex)
            {
                Console.Error.WriteLine($"Termiable native GTK4 library could not be loaded: {ex.Message}");
                return 1;
            }

            if (gtkOk == 0)
            {
                Console.Error.WriteLine(
                    "GTK4 initialization failed. Verify that an active Wayland (WAYLAND_DISPLAY) or X11 (DISPLAY) session is reachable.");
                return 1;
            }

            var store = new WorkspaceStore(dataDirectory);
            var state = store.Load();

            using var mainWindow = new MainWindow(store, state, channel);
            using var sigTerm = OperatingSystem.IsWindows()
                ? null
                : PosixSignalRegistration.Create(PosixSignal.SIGTERM, ctx =>
                {
                    ctx.Cancel = true;
                    GtkUi.Dispatch(mainWindow.RequestGracefulShutdown);
                });
            using var sigInt = OperatingSystem.IsWindows()
                ? null
                : PosixSignalRegistration.Create(PosixSignal.SIGINT, ctx =>
                {
                    ctx.Cancel = true;
                    GtkUi.Dispatch(mainWindow.RequestGracefulShutdown);
                });
            mainWindow.Present();
            LinuxNative.tl_gtk_main_run();
        }

        return 0;
    }

    private static string? ParseChannel(string raw) => raw.Trim().ToLowerInvariant() switch
    {
        "dev" or "development" => "dev",
        "prod" or "production" or "stable" => "prod",
        _ => null
    };

    private static int InvalidChannelError()
    {
        Console.Error.WriteLine("Invalid --channel value. Expected 'dev' or 'prod'.");
        return 64;
    }

    private static void PrintVersion(string? explicitChannel)
    {
        if (explicitChannel is not null)
            Environment.SetEnvironmentVariable("TERMIABLE_CHANNEL", explicitChannel);
        var rev = string.IsNullOrWhiteSpace(AppChannel.Revision) ? "dev" : AppChannel.Revision;
        Console.WriteLine($"{AppChannel.DisplayName} ({AppChannel.Current}) {rev}");
    }
}
