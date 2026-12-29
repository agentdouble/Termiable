using System.Diagnostics;
using System.IO;
using System.Text;
using System.Windows.Threading;
using Termiable.Core.Voice;

namespace Mimpli.Windows.Voice;

/// <summary>The program that listens and transcribes. The self-tests bring their own.</summary>
internal sealed record DictationEngine(string Executable, params string[] Arguments)
{
    internal static DictationEngine Installed { get; } = new(Path.Combine(AppContext.BaseDirectory, "Mimpli.Voice.exe"), "serve");
}

/// <summary>
/// Drives <c>Mimpli.Voice.exe</c>, which owns the microphone and the speech model. It is a process of its
/// own so that a graphics driver fault ends a dictation, not the terminals.
/// One engine serves every place that dictates, one at a time. Everything here runs on the interface thread.
/// </summary>
internal sealed class DictationService(Dispatcher dispatcher, DictationEngine? program = null) : IDisposable
{
    private readonly DictationEngine program = program ?? DictationEngine.Installed;
    private Process? engine;
    private DictationClient? speaker;
    private bool avoidGpu;
    private bool disposed;

    internal DictationClient NewClient() => new(this);

    /// <summary>Starts the engine ahead of time. It holds neither the microphone nor the model yet.</summary>
    internal void Prepare()
    {
        try
        {
            EnsureEngine();
        }
        catch (Exception error) when (error is IOException or System.ComponentModel.Win32Exception)
        {
            // Reported when the user asks for a dictation.
            Debug.WriteLine(error);
        }
    }

    internal void Start(DictationClient client, string prompt)
    {
        if (disposed || client.Phase != DictationPhase.Idle)
            return;
        if (speaker is { Phase: not DictationPhase.Idle })
        {
            client.Notice("Une autre dictée est en cours dans Termiable.");
            return;
        }
        speaker = client;
        try
        {
            EnsureEngine();
            Send(new VoiceRequest(VoiceRequest.Start, "fr", prompt));
            client.MoveTo(DictationPhase.Starting);
        }
        catch (Exception error) when (error is IOException or System.ComponentModel.Win32Exception)
        {
            client.Notice(error is FileNotFoundException ? error.Message : "Le moteur de dictée ne démarre pas.");
        }
    }

    /// <summary>Ends the recording and asks for its text.</summary>
    internal void Finish(DictationClient client)
    {
        if (client.Phase == DictationPhase.Starting)
            Cancel(client);
        else if (client.Phase == DictationPhase.Recording)
            TrySend(new VoiceRequest(VoiceRequest.Stop));
    }

    internal void Cancel(DictationClient client)
    {
        if (client.Phase == DictationPhase.Idle)
            return;
        TrySend(new VoiceRequest(VoiceRequest.Cancel));
    }

    private void EnsureEngine()
    {
        if (engine is { HasExited: false })
            return;
        if (!File.Exists(program.Executable))
            throw new FileNotFoundException("Le moteur de dictée n’est pas installé avec Termiable.");

        var info = new ProcessStartInfo(program.Executable)
        {
            CreateNoWindow = true,
            UseShellExecute = false,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardInputEncoding = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false),
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8
        };
        foreach (var argument in program.Arguments)
            info.ArgumentList.Add(argument);
        if (avoidGpu)
            info.ArgumentList.Add("--cpu");

        var started = new Process { StartInfo = info, EnableRaisingEvents = true };
        started.OutputDataReceived += (_, e) =>
        {
            if (e.Data is { } line && VoiceWire.Read<VoiceEvent>(line) is { } message)
                dispatcher.InvokeAsync(() => Receive(started, message), DispatcherPriority.Normal);
        };
        started.ErrorDataReceived += static (_, e) => Debug.WriteLine(e.Data);
        started.Exited += (_, _) => dispatcher.InvokeAsync(() => EngineExited(started));
        started.Start();
        started.BeginOutputReadLine();
        started.BeginErrorReadLine();
        engine = started;
    }

    private void Receive(Process sender, VoiceEvent message)
    {
        if (disposed || sender != engine || speaker is not { } client)
            return;
        switch (message.Event)
        {
            case VoiceEvent.Recording:
                client.MoveTo(DictationPhase.Recording);
                break;
            case VoiceEvent.Level:
                client.Level(message.Value ?? 0);
                break;
            case VoiceEvent.Transcribing:
                client.MoveTo(DictationPhase.Transcribing);
                break;
            case VoiceEvent.Download:
                client.MoveTo(DictationPhase.Downloading);
                client.Download(message.Total is > 0 ? (double)(message.Received ?? 0) / message.Total.Value : 0);
                break;
            case VoiceEvent.Transcript:
                client.MoveTo(DictationPhase.Idle);
                if (string.IsNullOrWhiteSpace(message.Text))
                    client.Notice("Aucune parole n’a été reconnue.");
                else
                    client.Transcript(message.Text);
                break;
            case VoiceEvent.ModelReady:
                client.MoveTo(DictationPhase.Idle);
                client.Notice("La dictée est prête. Tu peux parler après un clic sur le microphone.");
                break;
            case VoiceEvent.Cancelled:
                client.MoveTo(DictationPhase.Idle);
                break;
            case VoiceEvent.Failed:
                client.MoveTo(DictationPhase.Idle);
                client.Notice(message.Message ?? "La dictée a échoué.");
                break;
        }
    }

    private void EngineExited(Process ended)
    {
        if (ended != engine)
            return;
        engine = null;
        ended.Dispose();
        if (disposed || speaker is not { Phase: not DictationPhase.Idle } client)
            return;
        // Whatever broke while the model ran, the next attempt stays off the graphics card.
        avoidGpu = true;
        client.MoveTo(DictationPhase.Idle);
        client.Notice("Le moteur de dictée s’est arrêté. Tu peux recommencer.");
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
            if (engine is not null)
                Send(request);
        }
        catch (Exception error) when (error is IOException or InvalidOperationException)
        {
            // The engine just ended: EngineExited reports it.
            Debug.WriteLine(error);
        }
    }

    public void Dispose()
    {
        if (disposed)
            return;
        disposed = true;
        try
        {
            // Closing its input ends the engine, and with it any recording.
            engine?.StandardInput.Close();
        }
        catch (IOException)
        {
        }
        engine = null;
    }
}

/// <summary>One place that dictates, with its own state: the CTO composer, or the shortcut for all applications.</summary>
internal sealed class DictationClient(DictationService service) : IDisposable
{
    internal DictationPhase Phase { get; private set; }

    internal event Action? PhaseChanged;
    /// <summary>Loudness between 0 and 1, several times a second while recording.</summary>
    internal event Action<double>? LevelChanged;
    /// <summary>Share of the model already downloaded, between 0 and 1.</summary>
    internal event Action<double>? DownloadProgressed;
    internal event Action<string>? Transcribed;
    /// <summary>A sentence for the user: what went wrong, or that the model just arrived.</summary>
    internal event Action<string>? Noticed;

    internal void Prepare() => service.Prepare();
    internal void Start(string prompt) => service.Start(this, prompt);
    internal void Finish() => service.Finish(this);
    internal void Cancel() => service.Cancel(this);

    internal void MoveTo(DictationPhase next)
    {
        if (Phase == next)
            return;
        Phase = next;
        PhaseChanged?.Invoke();
    }

    internal void Level(double level) => LevelChanged?.Invoke(level);
    internal void Download(double share) => DownloadProgressed?.Invoke(share);
    internal void Transcript(string words) => Transcribed?.Invoke(words);
    internal void Notice(string message) => Noticed?.Invoke(message);

    public void Dispose()
    {
        Cancel();
        PhaseChanged = null;
        LevelChanged = null;
        DownloadProgressed = null;
        Transcribed = null;
        Noticed = null;
    }
}
