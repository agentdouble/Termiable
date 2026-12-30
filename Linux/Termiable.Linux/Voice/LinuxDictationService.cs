using System.Diagnostics;
using System.Text;
using System.Text.Json;
using Termiable.Core.Execution;
using Termiable.Core.Voice;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Voice;

internal sealed record LinuxVoiceProbeResult(
    bool Ready,
    string? PythonPath,
    string? DaemonScriptPath,
    string? RecorderTool,
    string? SttBackend,
    string? ModelName,
    string Summary);

/// <summary>
/// Drives <c>Voice/linux_voice_daemon.py</c> over stdin/stdout <see cref="VoiceWire"/> NDJSON.
/// Mirrors <c>Windows/Mimpli.Windows/Voice/DictationService.cs</c> on Linux.
/// </summary>
internal sealed class LinuxDictationService : IDisposable
{
    private Process? engine;
    private DictationPhase phase = DictationPhase.Idle;
    private bool disposed;

    public DictationPhase Phase => phase;
    public event Action? PhaseChanged;
    public event Action<double>? LevelChanged;
    public event Action<string>? Transcribed;
    public event Action<string>? Noticed;

    public static string? ResolveDaemonScript()
    {
        string[] candidates =
        [
            Path.Combine(AppContext.BaseDirectory, "Voice", "linux_voice_daemon.py"),
            Path.Combine(Directory.GetCurrentDirectory(), "scripts", "voice", "linux_voice_daemon.py")
        ];
        return candidates.FirstOrDefault(File.Exists);
    }

    public static string? ResolveSetupScript()
    {
        string[] candidates =
        [
            Path.Combine(AppContext.BaseDirectory, "Voice", "setup_linux_voice_env.sh"),
            Path.Combine(Directory.GetCurrentDirectory(), "scripts", "voice", "setup_linux_voice_env.sh")
        ];
        return candidates.FirstOrDefault(File.Exists);
    }

    public static string? ResolvePython()
    {
        var custom = Environment.GetEnvironmentVariable("TERMISH_LINUX_VOICE_PYTHON");
        if (!string.IsNullOrWhiteSpace(custom) && File.Exists(custom))
            return custom;

        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        string[] venvCandidates =
        [
            Path.Combine(home, ".local", "share", "termish", "linux-voice-venv", "bin", "python"),
            Path.Combine(home, ".local", "share", "termish", "voice-venv", "bin", "python")
        ];
        foreach (var candidate in venvCandidates)
        {
            if (File.Exists(candidate))
                return candidate;
        }
        return Executable.TryFind("python3") ?? Executable.TryFind("python");
    }

    public static async Task<LinuxVoiceProbeResult> ProbeAsync(CancellationToken cancellation = default)
    {
        var py = ResolvePython();
        var script = ResolveDaemonScript();
        if (py is null || script is null)
        {
            return new LinuxVoiceProbeResult(
                Ready: false,
                PythonPath: py,
                DaemonScriptPath: script,
                RecorderTool: null,
                SttBackend: null,
                ModelName: null,
                Summary: py is null
                    ? "Python 3 introuvable sur le système."
                    : "Script linux_voice_daemon.py introuvable.");
        }

        try
        {
            var res = await CommandRunner.Execute(new(py, [script, "--probe"]), seconds: 8, cancellation: cancellation)
                .ConfigureAwait(false);
            var stdout = res.StdoutText.Trim();
            if (res.ExitCode == 0 && stdout.StartsWith('{'))
            {
                using var doc = JsonDocument.Parse(stdout);
                var root = doc.RootElement;
                var ready = root.TryGetProperty("ready", out var r) && r.ValueKind == JsonValueKind.True;
                var rec = GetStr(root, "recorder");
                var stt = GetStr(root, "stt_backend");
                var model = GetStr(root, "model");
                var summary = GetStr(root, "summary") ?? (ready ? "Dictée locale prête." : "Moteur STT non configuré.");
                return new LinuxVoiceProbeResult(ready, py, script, rec, stt, model, summary);
            }
            var err = res.StderrText.Trim();
            return new LinuxVoiceProbeResult(false, py, script, null, null, null,
                string.IsNullOrEmpty(err) ? "Diagnostic vocal indisponible." : err);
        }
        catch (Exception ex)
        {
            return new LinuxVoiceProbeResult(false, py, script, null, null, null, ex.GetBaseException().Message);
        }
    }

    public void Start(string prompt, string language = "fr")
    {
        if (disposed || phase != DictationPhase.Idle)
            return;

        try
        {
            EnsureEngine();
            Send(new VoiceRequest(VoiceRequest.Start, language, prompt));
            MoveTo(DictationPhase.Starting);
        }
        catch (Exception ex)
        {
            Noticed?.Invoke(ex.GetBaseException().Message);
        }
    }

    public void Finish()
    {
        if (phase == DictationPhase.Starting)
            Cancel();
        else if (phase == DictationPhase.Recording)
            TrySend(new VoiceRequest(VoiceRequest.Stop));
    }

    public void Cancel()
    {
        if (phase == DictationPhase.Idle)
            return;
        TrySend(new VoiceRequest(VoiceRequest.Cancel));
    }

    private void EnsureEngine()
    {
        if (engine is { HasExited: false })
            return;

        var py = ResolvePython()
            ?? throw new FileNotFoundException("Python 3 est introuvable pour la dictée Linux.");
        var script = ResolveDaemonScript()
            ?? throw new FileNotFoundException("Le démon vocal Linux (linux_voice_daemon.py) est introuvable.");

        var info = new ProcessStartInfo(py)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardInputEncoding = new UTF8Encoding(false),
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8
        };
        info.ArgumentList.Add(script);
        info.ArgumentList.Add("serve");

        var started = new Process { StartInfo = info, EnableRaisingEvents = true };
        started.OutputDataReceived += (_, e) =>
        {
            if (e.Data is { } line && VoiceWire.Read<VoiceEvent>(line) is { } message)
                GtkUi.Dispatch(() => Receive(started, message));
        };
        started.ErrorDataReceived += static (_, e) =>
        {
            if (!string.IsNullOrWhiteSpace(e.Data))
                Console.Error.WriteLine("[Termiable Voice] " + e.Data);
        };
        started.Exited += (_, _) => GtkUi.Dispatch(() => EngineExited(started));
        started.Start();
        started.BeginOutputReadLine();
        started.BeginErrorReadLine();
        engine = started;
    }

    private void Receive(Process sender, VoiceEvent message)
    {
        if (disposed || sender != engine)
            return;

        switch (message.Event)
        {
            case VoiceEvent.Recording:
                MoveTo(DictationPhase.Recording);
                break;
            case VoiceEvent.Level:
                LevelChanged?.Invoke(message.Value ?? 0);
                break;
            case VoiceEvent.Transcribing:
                MoveTo(DictationPhase.Transcribing);
                break;
            case VoiceEvent.Transcript:
                MoveTo(DictationPhase.Idle);
                if (string.IsNullOrWhiteSpace(message.Text))
                    Noticed?.Invoke("Aucune parole n’a été reconnue.");
                else
                    Transcribed?.Invoke(message.Text);
                break;
            case VoiceEvent.Cancelled:
                MoveTo(DictationPhase.Idle);
                break;
            case VoiceEvent.Failed:
                MoveTo(DictationPhase.Idle);
                Noticed?.Invoke(message.Message ?? "La dictée a échoué.");
                break;
        }
    }

    private void EngineExited(Process ended)
    {
        if (ended != engine)
            return;
        engine = null;
        ended.Dispose();
        if (disposed || phase == DictationPhase.Idle)
            return;
        MoveTo(DictationPhase.Idle);
        Noticed?.Invoke("Le moteur de dictée s’est arrêté.");
    }

    private void MoveTo(DictationPhase next)
    {
        if (phase == next) return;
        phase = next;
        PhaseChanged?.Invoke();
    }

    private void Send(VoiceRequest request)
    {
        engine!.StandardInput.WriteLine(VoiceWire.Write(request));
        engine.StandardInput.Flush();
    }

    private void TrySend(VoiceRequest request)
    {
        try
        {
            if (engine is { HasExited: false })
                Send(request);
        }
        catch { }
    }

    private static string? GetStr(JsonElement el, string key) =>
        el.TryGetProperty(key, out var prop) && prop.ValueKind == JsonValueKind.String ? prop.GetString() : null;

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        try { engine?.StandardInput.Close(); } catch { }
        try { if (engine is { HasExited: false }) engine.Kill(entireProcessTree: true); } catch { }
        engine?.Dispose();
        engine = null;
    }
}
