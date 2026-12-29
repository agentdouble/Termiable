using Termiable.Core.Voice;

namespace Mimpli.Voice;

/// <summary>
/// Serves one Termiable window over its standard streams, one dictation at a time. It ends with the
/// window: a closed input stream stops it.
/// </summary>
internal sealed class Session(Transcriber transcriber, VoiceModelStore models, TextWriter output, bool loopback)
{
    private readonly Lock gate = new();
    private Microphone? microphone;
    private CancellationTokenSource? work;
    private VoiceRequest? current;

    internal async Task RunAsync(TextReader input)
    {
        while (await input.ReadLineAsync() is { } line)
        {
            switch (VoiceWire.Read<VoiceRequest>(line))
            {
                case { Op: VoiceRequest.Start } request:
                    Start(request);
                    break;
                case { Op: VoiceRequest.Stop }:
                    Finish(failure: null);
                    break;
                case { Op: VoiceRequest.Cancel }:
                    Cancel();
                    break;
            }
        }
        Cancel();
    }

    private void Start(VoiceRequest request)
    {
        lock (gate)
        {
            if (current is not null)
                return;
            current = request;
            work = new CancellationTokenSource();
            if (!models.IsComplete(VoiceModels.All))
            {
                _ = DownloadAsync(work);
                return;
            }

            // Both start now: the weights load while the user speaks.
            microphone = new Microphone(loopback)
            {
                Started = () => Send(new VoiceEvent(VoiceEvent.Recording)),
                Level = level => Send(new VoiceEvent(VoiceEvent.Level) { Value = Math.Round(level, 3) }),
                Ended = Finish
            };
            microphone.Start();
        }
        _ = transcriber.PreloadAsync().ContinueWith(
            static task => Console.Error.WriteLine($"Preload failed: {task.Exception?.GetBaseException().Message}"),
            TaskContinuationOptions.OnlyOnFaulted);
    }

    private async Task DownloadAsync(CancellationTokenSource job)
    {
        try
        {
            long reported = 0;
            await models.EnsureAsync(VoiceModels.All, (received, total) =>
            {
                if (received - reported < 2_000_000 && received < total)
                    return;
                reported = received;
                Send(new VoiceEvent(VoiceEvent.Download) { Received = received, Total = total });
            }, job.Token);
            Close(job, new VoiceEvent(VoiceEvent.ModelReady));
        }
        catch (Exception error)
        {
            Close(job, Failure(error, "Le modèle de dictée n’a pas pu être téléchargé."));
        }
    }

    /// <summary>The user stopped speaking, or the microphone stopped by itself.</summary>
    private void Finish(Exception? failure)
    {
        Microphone? recorded;
        CancellationTokenSource? job;
        VoiceRequest? request;
        lock (gate)
        {
            recorded = microphone;
            microphone = null;
            job = work;
            request = current;
        }
        if (recorded is null || job is null || request is null)
            return;

        // An unplugged microphone keeps what it heard until then.
        var samples = recorded.Stop();
        if (failure is not null && samples.Length < Microphone.SampleRate / 2)
        {
            Close(job, Failure(failure, "Le microphone ne répond pas."));
            return;
        }
        Send(new VoiceEvent(VoiceEvent.Transcribing));
        _ = TranscribeAsync(samples, request, job);
    }

    private async Task TranscribeAsync(short[] samples, VoiceRequest request, CancellationTokenSource job)
    {
        try
        {
            var result = await Task.Run(
                () => transcriber.TranscribeAsync(samples, request.Language ?? "fr", request.Prompt ?? "", job.Token),
                job.Token);
            Close(job, new VoiceEvent(VoiceEvent.Transcript)
            {
                Text = result.Text,
                Device = result.Device,
                AudioMs = (long)result.Audio.TotalMilliseconds,
                ElapsedMs = (long)result.Elapsed.TotalMilliseconds
            });
        }
        catch (Exception error)
        {
            Close(job, Failure(error, "La transcription a échoué."));
        }
    }

    private void Cancel()
    {
        Microphone? recorded;
        CancellationTokenSource? job;
        lock (gate)
        {
            recorded = microphone;
            microphone = null;
            job = work;
        }
        recorded?.Stop();
        if (job is null)
            return;
        job.Cancel();
        Close(job, new VoiceEvent(VoiceEvent.Cancelled));
    }

    /// <summary>Ends a dictation with its last event. A dictation already ended says nothing more.</summary>
    private void Close(CancellationTokenSource job, VoiceEvent last)
    {
        lock (gate)
        {
            if (work != job)
                return;
            work = null;
            current = null;
        }
        Send(last);
    }

    private static VoiceEvent Failure(Exception error, string summary)
    {
        Console.Error.WriteLine(error);
        return new VoiceEvent(VoiceEvent.Failed)
        {
            Message = error is VoiceException or InvalidDataException or IOException ? error.Message : summary
        };
    }

    private void Send(VoiceEvent message)
    {
        lock (output)
        {
            output.WriteLine(VoiceWire.Write(message));
            output.Flush();
        }
    }
}
