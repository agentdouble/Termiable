using System.IO;
using System.Text;
using Termiable.Core.Voice;

namespace Mimpli.Windows.Voice;

/// <summary>Plays the part of <c>Mimpli.Voice.exe</c> for the self-tests: it always hears the same sentence.</summary>
internal static class StandInVoice
{
    internal const string Command = "--stand-in-voice";

    internal static DictationEngine Saying(string words) => new(Environment.ProcessPath!, Command, words);

    internal static int Run(string words)
    {
        using var input = new StreamReader(Console.OpenStandardInput(), Encoding.UTF8);
        using var output = new StreamWriter(Console.OpenStandardOutput(), new UTF8Encoding(false)) { AutoFlush = true };
        void Send(VoiceEvent message) => output.WriteLine(VoiceWire.Write(message));

        while (input.ReadLine() is { } line)
        {
            switch (VoiceWire.Read<VoiceRequest>(line)?.Op)
            {
                case VoiceRequest.Start:
                    Send(new VoiceEvent(VoiceEvent.Recording));
                    Send(new VoiceEvent(VoiceEvent.Level) { Value = 0.6 });
                    break;
                case VoiceRequest.Stop:
                    Send(new VoiceEvent(VoiceEvent.Transcribing));
                    Send(new VoiceEvent(VoiceEvent.Transcript) { Text = words });
                    break;
                case VoiceRequest.Cancel:
                    Send(new VoiceEvent(VoiceEvent.Cancelled));
                    break;
            }
        }
        return 0;
    }
}
