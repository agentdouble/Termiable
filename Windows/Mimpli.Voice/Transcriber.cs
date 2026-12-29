using System.Diagnostics;
using Termiable.Core.Voice;
using Whisper.net;
using Whisper.net.LibraryLoader;
using Whisper.net.Logger;

namespace Mimpli.Voice;

internal sealed record Transcription(string Text, string Device, TimeSpan Audio, TimeSpan Elapsed);

/// <summary>
/// Whisper, loaded on demand and released after a while: its weights take about one gigabyte of
/// graphics memory.
/// </summary>
internal sealed class Transcriber : IDisposable
{
    private static readonly TimeSpan IdleBeforeRelease = TimeSpan.FromMinutes(10);

    private readonly VoiceModelStore models;
    private readonly SemaphoreSlim gate = new(1, 1);
    private readonly Timer release;
    private bool useGpu;
    private string? gpuName;
    private WhisperFactory? speech;
    private WhisperVadFactory? detection;

    internal Transcriber(VoiceModelStore models, bool useGpu, bool verbose)
    {
        this.models = models;
        this.useGpu = useGpu;
        release = new Timer(_ => ReleaseIfIdle());
        RuntimeOptions.RuntimeLibraryOrder = useGpu
            ? [RuntimeLibrary.Vulkan, RuntimeLibrary.Cpu]
            : [RuntimeLibrary.Cpu];
        LogProvider.AddLogger((_, line) =>
        {
            if (line is null)
                return;
            if (verbose)
                Console.Error.WriteLine(line.TrimEnd());
            // "ggml_vulkan: 0 = NVIDIA GeForce RTX 4090 (NVIDIA) | uma: 0 | …"
            if (gpuName is null && line.StartsWith("ggml_vulkan: 0 = ", StringComparison.Ordinal))
                gpuName = line[17..].Split(" (", 2)[0].Split(" |", 2)[0].Trim();
        });
    }

    /// <summary>
    /// Loads the weights while the user speaks, so that the text comes sooner. The first run on a machine
    /// also compiles the graphics programs, which takes several seconds: a second of silence triggers it.
    /// </summary>
    internal async Task PreloadAsync()
    {
        await gate.WaitAsync();
        try
        {
            if (speech is not null)
                return;
            Load();
            await using var processor = speech!.CreateBuilder().WithLanguage("fr").Build();
            await foreach (var _ in processor.ProcessAsync(new float[Microphone.SampleRate * 5 / 4]))
            {
            }
        }
        finally
        {
            release.Change(IdleBeforeRelease, Timeout.InfiniteTimeSpan);
            gate.Release();
        }
    }

    internal async Task<Transcription> TranscribeAsync(short[] samples, string language, string prompt, CancellationToken cancellation)
    {
        await gate.WaitAsync(cancellation);
        try
        {
            var watch = Stopwatch.StartNew();
            Load();
            string text;
            try
            {
                text = await RecogniseAsync(samples, language, prompt, cancellation);
            }
            catch (Exception error) when (useGpu && error is not OperationCanceledException)
            {
                // A full or faulty graphics card must not cost the user what they just said.
                Console.Error.WriteLine($"GPU transcription failed, retrying on the CPU: {error.Message}");
                Release();
                useGpu = false;
                Load();
                text = await RecogniseAsync(samples, language, prompt, cancellation);
            }
            return new Transcription(
                text,
                useGpu && gpuName is not null ? gpuName : "CPU",
                TimeSpan.FromSeconds(samples.Length / (double)Microphone.SampleRate),
                watch.Elapsed);
        }
        finally
        {
            release.Change(IdleBeforeRelease, Timeout.InfiniteTimeSpan);
            gate.Release();
        }
    }

    private async Task<string> RecogniseAsync(short[] samples, string language, string prompt, CancellationToken cancellation)
    {
        var audio = Normalise(samples);
        if (audio.Length == 0)
            return "";

        using (var detector = detection!.CreateBuilder().WithThreshold(0.3f).Build())
        {
            if (detector.DetectSpeech(audio).Count == 0)
                return "";
        }

        await using var processor = speech!.CreateBuilder()
            .WithLanguage(language)
            .WithPrompt(prompt)
            .WithCarryInitialPrompt(true)
            .WithNoContext()
            .WithTemperature(0)
            .WithProbabilities()
            .WithThreads(Math.Clamp(Environment.ProcessorCount / 2, 1, 8))
            .Build();
        var segments = new List<VoiceSegment>();
        await foreach (var segment in processor.ProcessAsync(audio, cancellation))
            segments.Add(new VoiceSegment(segment.Text, segment.NoSpeechProbability, segment.Probability));
        return VoiceText.Clean(segments, prompt);
    }

    /// <summary>Raises a quiet microphone, and pads what is too short for the model.</summary>
    private static float[] Normalise(short[] samples)
    {
        var peak = samples.Length == 0 ? 0 : samples.Max(static sample => Math.Abs((int)sample)) / 32768f;
        if (peak < 0.002f)
            return [];
        var gain = peak < 0.35f ? Math.Min(10f, 0.7f / peak) : 1f;
        var audio = new float[Math.Max(samples.Length, Microphone.SampleRate * 5 / 4)];
        for (var i = 0; i < samples.Length; i++)
            audio[i] = Math.Clamp(samples[i] / 32768f * gain, -1f, 1f);
        return audio;
    }

    private void Load()
    {
        release.Change(Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
        speech ??= WhisperFactory.FromPath(Locate(VoiceModels.Speech), new WhisperFactoryOptions { UseGpu = useGpu });
        detection ??= WhisperVadFactory.FromPath(Locate(VoiceModels.SpeechDetection), new WhisperFactoryOptions { UseGpu = false });
    }

    private string Locate(VoiceModel model) =>
        models.Find(model) ?? throw new VoiceException($"Le modèle {model.FileName} est introuvable.");

    private void ReleaseIfIdle()
    {
        if (!gate.Wait(0))
            return;
        try
        {
            Release();
        }
        finally
        {
            gate.Release();
        }
    }

    private void Release()
    {
        speech?.Dispose();
        detection?.Dispose();
        speech = null;
        detection = null;
    }

    public void Dispose()
    {
        release.Dispose();
        gate.Wait();
        Release();
    }
}
