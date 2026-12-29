using System.Buffers.Binary;

namespace Mimpli.Voice;

/// <summary>Reads the 16 kHz mono PCM files used to check dictation without a microphone.</summary>
internal static class WavFile
{
    internal static short[] Read(string path)
    {
        var bytes = File.ReadAllBytes(path).AsSpan();
        if (bytes.Length < 12 || !bytes[..4].SequenceEqual("RIFF"u8) || !bytes.Slice(8, 4).SequenceEqual("WAVE"u8))
            throw new InvalidDataException($"{path} n’est pas un fichier WAV.");

        var formatIsRight = false;
        for (var at = 12; at + 8 <= bytes.Length;)
        {
            var id = bytes.Slice(at, 4);
            var size = (int)Math.Min(BinaryPrimitives.ReadUInt32LittleEndian(bytes[(at + 4)..]), bytes.Length - at - 8);
            var chunk = bytes.Slice(at + 8, size);
            if (id.SequenceEqual("fmt "u8) && size >= 16)
            {
                formatIsRight =
                    BinaryPrimitives.ReadUInt16LittleEndian(chunk) == 1 &&
                    BinaryPrimitives.ReadUInt16LittleEndian(chunk[2..]) == 1 &&
                    BinaryPrimitives.ReadUInt32LittleEndian(chunk[4..]) == Microphone.SampleRate &&
                    BinaryPrimitives.ReadUInt16LittleEndian(chunk[14..]) == 16;
            }
            else if (id.SequenceEqual("data"u8))
            {
                if (!formatIsRight)
                    break;
                var samples = new short[size / 2];
                for (var i = 0; i < samples.Length; i++)
                    samples[i] = BinaryPrimitives.ReadInt16LittleEndian(chunk[(i * 2)..]);
                return samples;
            }
            at += 8 + size + (size & 1);
        }
        throw new InvalidDataException($"{path} doit être en PCM 16 bits, mono, 16 kHz.");
    }
}
