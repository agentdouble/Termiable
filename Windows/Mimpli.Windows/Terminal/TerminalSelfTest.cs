using System.IO;
using System.Text;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Termiable.Core.Execution;
using Termiable.Core.Terminal;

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
        canvas.Measure(new Size(width, height));
        canvas.Arrange(new Rect(0, 0, width, height));
        canvas.UpdateLayout();

        // Render initial blank terminal so all cached DrawingGroups are populated.
        var initialNonBg = CountNonBackgroundPixels(canvas, width, height, palette.Colors.Background);

        // Feed text and update via ApplyState(engine.State()) — the exact Receive() code path.
        _ = engine.Feed(Encoding.UTF8.GetBytes("PS C:\\Users\\dev> echo TERMIABLE_RENDER_OK\r\nTERMIABLE_RENDER_OK\r\n"));
        var stateAfterFeed = engine.State();
        if (stateAfterFeed.FirstDamage < 0 || stateAfterFeed.LastDamage < stateAfterFeed.FirstDamage)
            throw new InvalidOperationException($"Expected non-empty damage after Feed, got {stateAfterFeed.FirstDamage}..{stateAfterFeed.LastDamage}.");

        canvas.ApplyState(stateAfterFeed, redraw: false);
        var renderedNonBg = CountNonBackgroundPixels(canvas, width, height, palette.Colors.Background);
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
        var afterSyncNonBg = CountNonBackgroundPixels(canvas, width, height, palette.Colors.Background);
        if (afterSyncNonBg <= renderedNonBg + 100)
            throw new InvalidOperationException($"DEC 2026 deferred frame did not paint visible text pixels (before={renderedNonBg}, afterSync={afterSyncNonBg}).");
    }

    private static void VerifyConPtyPowerShellBootstrap()
    {
        var palette = TerminalPalette.Create("Termiable", night: true, custom: null);
        using var engine = new TerminalEngine(80, 24, 1000);
        var canvas = new TerminalCanvas(engine);
        canvas.SetAppearance(palette, 13.5);
        canvas.Measure(new Size(760, 460));
        canvas.Arrange(new Rect(0, 0, 760, 460));
        canvas.UpdateLayout();
        var baselinePixels = CountNonBackgroundPixels(canvas, 760, 460, palette.Colors.Background);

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
            canvas.Columns,
            canvas.Rows,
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

        // Wait briefly for PowerShell startup, then send an echo command.
        sawPromptBytes.Wait(TimeSpan.FromSeconds(10));
        process.Send(Encoding.UTF8.GetBytes($"Write-Output ('{marker}')\r"));

        if (!markerFound.Wait(TimeSpan.FromSeconds(20)))
        {
            string captured;
            lock (gate)
                captured = engine.Text(80);
            throw new TimeoutException($"ConPTY PowerShell did not echo marker '{marker}'. Captured output:\n{captured}");
        }

        // Feed the exact captured bytes into a fresh engine+canvas incrementally on the STA thread to verify rendering.
        using var renderEngine = new TerminalEngine(canvas.Columns, canvas.Rows, 1000);
        var renderCanvas = new TerminalCanvas(renderEngine);
        renderCanvas.SetAppearance(palette, 13.5);
        renderCanvas.Measure(new Size(760, 460));
        renderCanvas.Arrange(new Rect(0, 0, 760, 460));
        renderCanvas.UpdateLayout();
        _ = CountNonBackgroundPixels(renderCanvas, 760, 460, palette.Colors.Background);

        List<byte[]> snapshot;
        lock (gate)
            snapshot = [.. chunks];

        foreach (var chunk in snapshot)
        {
            _ = renderEngine.Feed(chunk);
            renderCanvas.ApplyState(renderEngine.State(), redraw: false);
        }

        var conPtyPixels = CountNonBackgroundPixels(renderCanvas, 760, 460, palette.Colors.Background);
        if (conPtyPixels <= baselinePixels + 100)
            throw new InvalidOperationException($"Live ConPTY output rendered no visible text pixels (baseline={baselinePixels}, rendered={conPtyPixels}).");
    }

    private static int CountNonBackgroundPixels(UIElement element, int width, int height, uint bgRgb)
    {
        var bmp = new RenderTargetBitmap(width, height, 96, 96, PixelFormats.Pbgra32);
        bmp.Render(element);
        var stride = width * 4;
        var pixels = new byte[stride * height];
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
