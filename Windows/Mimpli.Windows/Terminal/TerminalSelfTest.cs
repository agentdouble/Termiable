using System.IO;
using System.Text;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Core.Terminal;
using Termiable.Core.Workspace;

namespace Mimpli.Windows.Terminal;

internal static class TerminalSelfTest
{
    internal static int Run()
    {
        try
        {
            VerifyCanvasIncrementalRender();
            VerifyConPtyPowerShellBootstrap();
            Console.WriteLine("Windows WPF TerminalCanvas incremental rendering + ConPTY PowerShell verification passed");
            return 0;
        }
        catch (Exception error)
        {
            Console.Error.WriteLine("TerminalSelfTest FAILED: " + error);
            return 1;
        }
    }

    private static void VerifyCanvasIncrementalRender()
    {
        var palette = TerminalPalette.Create("Termiable", night: true, custom: null);
        using var engine = new TerminalEngine(80, 24, 1000);
        var canvas = new TerminalCanvas(engine);
        canvas.SetAppearance(palette, 13.5);

        const int width = 760;
        const int height = 460;
        var host = new Window
        {
            Width = width,
            Height = height,
            WindowStyle = WindowStyle.None,
            ResizeMode = ResizeMode.NoResize,
            ShowInTaskbar = false,
            ShowActivated = false,
            Left = -2000,
            Top = -2000,
            Content = canvas
        };

        try
        {
            host.Show();
            PumpWpfRender();

            var initialNonBg = CountNonBackgroundPixels(canvas, width, height, palette.Colors.Background);

            // Feed text and update via ApplyState(engine.State()) — the exact Receive() code path.
            _ = engine.Feed(Encoding.UTF8.GetBytes("PS C:\\Users\\dev> echo TERMIABLE_RENDER_OK\r\nTERMIABLE_RENDER_OK\r\n"));
            var stateAfterFeed = engine.State();
            if (stateAfterFeed.FirstDamage < 0 || stateAfterFeed.LastDamage < stateAfterFeed.FirstDamage)
                throw new InvalidOperationException($"Expected non-empty damage after Feed, got {stateAfterFeed.FirstDamage}..{stateAfterFeed.LastDamage}.");

            canvas.ApplyState(stateAfterFeed, redraw: false);
            PumpWpfRender();

            var renderedNonBg = CountNonBackgroundPixels(canvas, width, height, palette.Colors.Background);
            Console.WriteLine($"Incremental render check: damage={stateAfterFeed.FirstDamage}..{stateAfterFeed.LastDamage}, initialPixels={initialNonBg}, afterFeedPixels={renderedNonBg}");
            if (renderedNonBg <= initialNonBg + 150)
                throw new InvalidOperationException($"TerminalCanvas did not paint visible text pixels (initial={initialNonBg}, afterFeed={renderedNonBg}).");

            // Verify DEC 2026 SynchronizedOutput deferred frame redraws when cleared.
            _ = engine.Feed(Encoding.UTF8.GetBytes("\u001b[?2026hSYNC_FRAME_LINE_1\r\nSYNC_FRAME_LINE_2\r\n"));
            var syncOn = engine.State();
            if (!syncOn.Modes.HasFlag(TerminalModes.SynchronizedOutput))
                throw new InvalidOperationException("DEC 2026 SynchronizedOutput mode did not activate.");

            _ = engine.Feed(Encoding.UTF8.GetBytes("\u001b[?2026l"));
            var syncOff = engine.State();
            canvas.ApplyState(syncOff, redraw: true);
            PumpWpfRender();

            var afterSyncNonBg = CountNonBackgroundPixels(canvas, width, height, palette.Colors.Background);
            Console.WriteLine($"DEC 2026 sync redraw check: beforeSyncPixels={renderedNonBg}, afterSyncPixels={afterSyncNonBg}");
            if (afterSyncNonBg <= renderedNonBg + 100)
                throw new InvalidOperationException($"DEC 2026 deferred frame did not paint visible text pixels (before={renderedNonBg}, afterSync={afterSyncNonBg}).");
        }
        finally
        {
            host.Close();
            PumpWpfRender();
        }
    }

    private static void VerifyConPtyPowerShellBootstrap()
    {
        var palette = TerminalPalette.Create("Termiable", night: true, custom: null);
        using var engine = new TerminalEngine(80, 24, 1000);

        var location = ExecutionLocation.Home;
        var baseCmd = location.Shell([], Guid.NewGuid());
        var shellRoot = MainWindow.ResolveShellRootDirectory();
        var psScript = Path.Combine(shellRoot, "mimpli.ps1");
        if (!File.Exists(psScript))
            throw new FileNotFoundException("Bundled mimpli.ps1 was not found.", psScript);

        var env = new Dictionary<string, string?>(StringComparer.Ordinal)
        {
            ["TERM_PROGRAM"] = "Termiable",
            ["COLORTERM"] = "truecolor",
            ["MIMPLI_SHELL_ROOT"] = shellRoot
        };
        var configured = MainWindow.ConfigurePowerShellCommand(baseCmd, env, psScript);
        var cmdLineLength = configured.CommandLine().Length;
        if (cmdLineLength > 2048)
            throw new InvalidOperationException($"PowerShell launch command line is unexpectedly long ({cmdLineLength} chars).");

        var marker = "CONPTY_WIN_" + Guid.NewGuid().ToString("N")[..8];
        var gate = new object();
        var markerFound = new ManualResetEventSlim(false);
        var sawPromptBytes = new ManualResetEventSlim(false);
        var chunks = new List<byte[]>();

        ConsoleProcess? process = null;
        process = ConsoleProcess.Start(
            configured,
            80,
            24,
            bytes =>
            {
                var copy = bytes.ToArray();
                byte[]? reply;
                lock (gate)
                {
                    chunks.Add(copy);
                    reply = engine.Feed(copy);
                    var text = engine.Text(80);
                    if (text.Length > 0)
                        sawPromptBytes.Set();
                    if (text.Contains(marker, StringComparison.Ordinal))
                        markerFound.Set();
                }
                if (reply is { Length: > 0 })
                    process?.Send(reply);
            },
            _ => { });
        using var _ownedProcess = process;

        sawPromptBytes.Wait(TimeSpan.FromSeconds(10));
        process.Send(Encoding.UTF8.GetBytes($"Write-Output ('{marker}')\r"));

        if (!markerFound.Wait(TimeSpan.FromSeconds(20)))
        {
            string captured;
            lock (gate)
                captured = engine.Text(80);
            throw new TimeoutException($"ConPTY PowerShell did not echo marker '{marker}'. Captured output:\n{captured}");
        }

        // Replay the exact captured ConPTY chunks through a live WPF Window + TerminalCanvas.
        const int width = 760;
        const int height = 460;
        using var renderEngine = new TerminalEngine(80, 24, 1000);
        var renderCanvas = new TerminalCanvas(renderEngine);
        renderCanvas.SetAppearance(palette, 13.5);
        var host = new Window
        {
            Width = width,
            Height = height,
            WindowStyle = WindowStyle.None,
            ResizeMode = ResizeMode.NoResize,
            ShowInTaskbar = false,
            ShowActivated = false,
            Left = -2000,
            Top = -2000,
            Content = renderCanvas
        };

        try
        {
            host.Show();
            PumpWpfRender();
            var baselinePixels = CountNonBackgroundPixels(renderCanvas, width, height, palette.Colors.Background);

            List<byte[]> snapshot;
            lock (gate)
                snapshot = [.. chunks];

            foreach (var chunk in snapshot)
            {
                _ = renderEngine.Feed(chunk);
                renderCanvas.ApplyState(renderEngine.State(), redraw: false);
            }
            PumpWpfRender();

            var conPtyPixels = CountNonBackgroundPixels(renderCanvas, width, height, palette.Colors.Background);
            Console.WriteLine($"Live ConPTY WPF render check: cmdLineChars={cmdLineLength}, chunks={snapshot.Count}, baselinePixels={baselinePixels}, conPtyPixels={conPtyPixels}");
            if (conPtyPixels <= baselinePixels + 100)
                throw new InvalidOperationException($"Live ConPTY output rendered no visible text pixels (baseline={baselinePixels}, rendered={conPtyPixels}).");
        }
        finally
        {
            host.Close();
            PumpWpfRender();
        }
    }

    internal static void PumpWpfRender()
    {
        var frame = new DispatcherFrame();
        _ = Dispatcher.CurrentDispatcher.BeginInvoke(
            DispatcherPriority.ContextIdle,
            new DispatcherOperationCallback(_ =>
            {
                frame.Continue = false;
                return null;
            }),
            null);
        Dispatcher.PushFrame(frame);
    }

    private static int CountNonBackgroundPixels(FrameworkElement element, int width, int height, uint bgRgb)
    {
        var w = Math.Max(1, (int)Math.Ceiling(element.ActualWidth > 0 ? element.ActualWidth : width));
        var h = Math.Max(1, (int)Math.Ceiling(element.ActualHeight > 0 ? element.ActualHeight : height));
        var bmp = new RenderTargetBitmap(w, h, 96, 96, PixelFormats.Pbgra32);
        bmp.Render(element);
        var stride = w * 4;
        var pixels = new byte[stride * h];
        bmp.CopyPixels(pixels, stride, 0);

        var bgR = (byte)(bgRgb >> 16);
        var bgG = (byte)(bgRgb >> 8);
        var bgB = (byte)bgRgb;
        var count = 0;

        for (var i = 0; i < pixels.Length; i += 4)
        {
            var b = pixels[i];
            var g = pixels[i + 1];
            var r = pixels[i + 2];
            if (Math.Abs(r - bgR) > 12 || Math.Abs(g - bgG) > 12 || Math.Abs(b - bgB) > 12)
                count++;
        }

        return count;
    }
}
