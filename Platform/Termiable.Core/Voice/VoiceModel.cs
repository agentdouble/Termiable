namespace Termiable.Core.Voice;

/// <summary>One file of weights, pinned to a revision and to its content.</summary>
public sealed record VoiceModel(string FileName, Uri Source, long Size, string Sha256);

public static class VoiceModels
{
    /// <summary>Whisper large-v3-turbo, the model Termiable for macOS dictates with, in its compact form.</summary>
    public static VoiceModel Speech { get; } = new(
        "ggml-large-v3-turbo-q5_0.bin",
        new Uri("https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-large-v3-turbo-q5_0.bin"),
        574_041_195,
        "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2");

    /// <summary>Silero VAD: tells speech from silence, on which Whisper makes sentences up.</summary>
    public static VoiceModel SpeechDetection { get; } = new(
        "ggml-silero-v6.2.0.bin",
        new Uri("https://huggingface.co/ggml-org/whisper-vad/resolve/9ffd54a1e1ee413ddf265af9913beaf518d1639b/ggml-silero-v6.2.0.bin"),
        885_098,
        "2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987");

    public static IReadOnlyList<VoiceModel> All { get; } = [SpeechDetection, Speech];
}
