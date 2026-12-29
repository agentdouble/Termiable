using System.Diagnostics;
using System.IO;
using System.Text;
using System.Windows.Threading;
using Termiable.Core.Voice;

namespace Mimpli.Windows.Voice;

internal enum DictationPhase { Idle, Starting, Recording, Transcribing, Downloading }

/// <summary>
/// Drives <c>Mimpli.Voice.exe</c>, which owns the microphone and the speech model. It is a process of its
/// own so that a graphics driver fault ends a dictation, not the terminals.
/// Everything here runs on the interface thread.
/// </summary>
internal sealed class DictationService(Dispatcher dispatcher) : IDisposable
{
    private readonly string executable = Path.Combine(AppContext.BaseDirectory, "Mimpli.Voice.exe");
    private Process? engine;
    private bool avoidGpu;
    private bool disposed;

    internal DictationPhase Phase { get; private set; }

    internal event Action? PhaseChanged;
    /// <summary>Loudness between 0 and 1, several times a second while recording.</summary>
    internal event Action<double>? LevelChanged;
    /// <summary>Share of the model already downloaded, between 0 and 1.</summary>
    internal event Action<double>? DownloadProgressed;
    internal event Action<string>? Transcribed;
    /// <summary>A sentence for the user: what went wrong, or that the model just arrived.</summary>
    internal event Action<string>? Noticed;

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

    internal void Start(string prompt)
    {
        if (disposed || Phase != DictationPhase.Idle)
            return;
        try
        {
            EnsureEngine();
            Send(new VoiceRequest(VoiceRequest.Start, "fr", prompt));
            MoveTo(DictationPhase.Starting);
        }
        catch (Exception error) when (error is IOException or System.ComponentModel.Win32Exception)
        {
            Noticed?.Invoke(error is FileNotFoundException ? error.Message : "Le moteur de dictée ne démarre pas.");
        }
    }

    /// <summary>Ends the recording and asks for its text.</summary>
    internal void Finish()
    {
        if (Phase == DictationPhase.Starting)
            Cancel();
        else if (Phase == DictationPhase.Recording)
            TrySend(new VoiceRequest(VoiceRequest.Stop));
    }

    internal void Cancel()
    {
        if (Phase == DictationPhase.Idle)
            return;
        TrySend(new VoiceRequest(VoiceRequest.Cancel));
    }

    private void EnsureEngine()
    {
        if (engine is { HasExited: false })
            return;
        if (!File.Exists(executable))
            throw new FileNotFoundException("Le moteur de dictée n’est pas installé avec Termiable.");

        var info = new ProcessStartInfo(executable)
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
        info.ArgumentList.Add("serve");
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
            case VoiceEvent.Download:
                MoveTo(DictationPhase.Downloading);
                DownloadProgressed?.Invoke(message.Total is > 0 ? (double)(message.Received ?? 0) / message.Total.Value : 0);
                break;
            case VoiceEvent.Transcript:
                MoveTo(DictationPhase.Idle);
                if (string.IsNullOrWhiteSpace(message.Text))
                    Noticed?.Invoke("Aucune parole n’a été reconnue.");
                else
                    Transcribed?.Invoke(message.Text);
                break;
            case VoiceEvent.ModelReady:
                MoveTo(DictationPhase.Idle);
                Noticed?.Invoke("La dictée est prête. Tu peux parler après un clic sur le microphone.");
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
        if (disposed || Phase == DictationPhase.Idle)
            return;
        // Whatever broke while the model ran, the next attempt stays off the graphics card.
        avoidGpu = true;
        MoveTo(DictationPhase.Idle);
        Noticed?.Invoke("Le moteur de dictée s’est arrêté. Tu peux recommencer.");
    }

    private void MoveTo(DictationPhase next)
    {
        if (Phase == next)
            return;
        Phase = next;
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
