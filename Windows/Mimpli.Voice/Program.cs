using System.Runtime.Versioning;
using System.Text;
using Mimpli.Voice;
using Termiable.Core.Voice;

[assembly: SupportedOSPlatform("windows")]

const string usage = """
    Mimpli.Voice serve                 dictation for a Termiable window, over the standard streams
    Mimpli.Voice transcribe FILE.wav   text of a 16 kHz mono recording
    Mimpli.Voice warm                  prepares the graphics card, so that the first dictation is fast
    Mimpli.Voice fetch FOLDER          downloads the models to a folder
    Options: --cpu  --loopback  --verbose
    """;

Console.OutputEncoding = new UTF8Encoding(encoderShouldEmitUTF8Identifier: false);
var options = args.Where(static argument => argument.StartsWith("--", StringComparison.Ordinal)).ToHashSet();
var words = args.Where(static argument => !argument.StartsWith("--", StringComparison.Ordinal)).ToArray();
Transcriber NewTranscriber() => new(VoiceModelStore.Default, !options.Contains("--cpu"), options.Contains("--verbose"));

try
{
    switch (words)
    {
        case ["serve"]:
        {
            using var input = new StreamReader(Console.OpenStandardInput(), Encoding.UTF8);
            using var transcriber = NewTranscriber();
            var session = new Session(transcriber, VoiceModelStore.Default, Console.Out, options.Contains("--loopback"));
            await session.RunAsync(input);
            return 0;
        }
        case ["transcribe", var file]:
        {
            var samples = WavFile.Read(file);
            await VoiceModelStore.Default.EnsureAsync(VoiceModels.All);
            using var transcriber = NewTranscriber();
            var result = await transcriber.TranscribeAsync(samples, "fr", VoiceText.Prompt([]), CancellationToken.None);
            Console.WriteLine(result.Text);
            Console.Error.WriteLine($"{result.Device} · {result.Audio.TotalSeconds:0.0} s d’audio en {result.Elapsed.TotalSeconds:0.00} s");
            return 0;
        }
        case ["warm"]:
        {
            await VoiceModelStore.Default.EnsureAsync(VoiceModels.All);
            using var transcriber = NewTranscriber();
            await transcriber.PreloadAsync();
            return 0;
        }
        case ["fetch", var folder]:
        {
            var shown = -1L;
            await new VoiceModelStore([folder], folder).EnsureAsync(VoiceModels.All, (received, total) =>
            {
                if (received * 10 / total == shown)
                    return;
                shown = received * 10 / total;
                Console.WriteLine($"{shown * 10} %");
            });
            return 0;
        }
        default:
            Console.Error.WriteLine(usage);
            return 2;
    }
}
catch (Exception error)
{
    Console.Error.WriteLine(error is VoiceException ? error.Message : error);
    return 1;
}
