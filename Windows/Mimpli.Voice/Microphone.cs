using System.Runtime.InteropServices;

namespace Mimpli.Voice;

/// <summary>
/// Records the default microphone with WASAPI, which converts it to the 16 kHz mono Whisper expects.
/// The same code can record what the speakers play instead: that is how capture is checked on a machine
/// without a microphone.
/// </summary>
internal sealed class Microphone : IDisposable
{
    internal const int SampleRate = 16_000;
    private const int MaxSeconds = 10 * 60;

    private readonly Thread thread;
    private readonly List<short> samples = [];
    private readonly Lock gate = new();
    private volatile bool stopping;
    private Exception? failure;

    /// <summary>All three run on the recording thread.</summary>
    internal required Action Started { get; init; }
    internal required Action<double> Level { get; init; }
    /// <summary>The recording ended by itself: refused, unplugged, or too long.</summary>
    internal required Action<Exception?> Ended { get; init; }

    internal Microphone(bool loopback = false)
    {
        thread = new Thread(() => Run(loopback)) { IsBackground = true, Name = "Microphone" };
        thread.SetApartmentState(ApartmentState.MTA);
    }

    internal void Start() => thread.Start();

    internal short[] Stop()
    {
        stopping = true;
        if (thread.IsAlive && Thread.CurrentThread != thread)
            thread.Join();
        lock (gate)
            return [.. samples];
    }

    public void Dispose() => Stop();

    private void Run(bool loopback)
    {
        try
        {
            Record(loopback);
        }
        catch (Exception error)
        {
            failure = error;
        }
        if (!stopping)
            Ended(failure);
    }

    private void Record(bool loopback)
    {
        var enumerator = (IMMDeviceEnumerator)new MMDeviceEnumerator();
        var found = enumerator.GetDefaultAudioEndpoint(loopback ? DataFlow.Render : DataFlow.Capture, role: 0, out var device);
        if (found == NotFound)
            throw new VoiceException("Aucun microphone n’est branché.");
        Check(found);

        var clientId = typeof(IAudioClient).GUID;
        Check(device!.Activate(ref clientId, ClsCtxAll, 0, out var activated));
        var client = (IAudioClient)activated;

        var format = new WaveFormat
        {
            Tag = 1,
            Channels = 1,
            SamplesPerSecond = SampleRate,
            BytesPerSecond = SampleRate * 2,
            BlockAlign = 2,
            BitsPerSample = 16
        };
        var flags = AutoConvert | GoodConversion | (loopback ? Loopback : 0);
        var ready = client.Initialize(shareMode: 0, flags, bufferDuration: 5_000_000, periodicity: 0, ref format, 0);
        if (ready == AccessDenied)
            throw new VoiceException("Windows bloque le microphone. L’accès s’autorise dans Paramètres, Confidentialité, Microphone.");
        Check(ready);

        var captureId = typeof(IAudioCaptureClient).GUID;
        Check(client.GetService(ref captureId, out var service));
        var capture = (IAudioCaptureClient)service;
        Check(client.Start());
        Started();

        try
        {
            var meter = new LevelMeter(Level);
            while (!stopping)
            {
                Thread.Sleep(15);
                Drain(capture, meter);
                if (samples.Count >= MaxSeconds * SampleRate)
                    return;
            }
            Drain(capture, meter);
        }
        finally
        {
            client.Stop();
        }
    }

    private void Drain(IAudioCaptureClient capture, LevelMeter meter)
    {
        while (true)
        {
            Check(capture.GetNextPacketSize(out var waiting));
            if (waiting == 0)
                return;
            Check(capture.GetBuffer(out var data, out var frames, out var flags, out _, out _));
            var packet = new short[frames];
            if ((flags & SilentPacket) == 0)
                Marshal.Copy(data, packet, 0, packet.Length);
            Check(capture.ReleaseBuffer(frames));
            lock (gate)
                samples.AddRange(packet);
            meter.Add(packet);
        }
    }

    private static void Check(int result)
    {
        if (result == DeviceLost)
            throw new VoiceException("Le microphone a été débranché.");
        if (result < 0)
            throw new VoiceException($"Le microphone ne répond pas (0x{result:X8}).");
    }

    /// <summary>Turns samples into about sixteen readings a second, on the scale the ear uses.</summary>
    private sealed class LevelMeter(Action<double> report)
    {
        private const int Window = SampleRate / 16;
        private double energy;
        private int count;

        internal void Add(short[] packet)
        {
            foreach (var sample in packet)
            {
                var value = sample / 32768.0;
                energy += value * value;
                if (++count < Window)
                    continue;
                var decibels = 10 * Math.Log10(energy / count + 1e-10);
                report(Math.Clamp((decibels + 55) / 45, 0, 1));
                energy = 0;
                count = 0;
            }
        }
    }

    private const int NotFound = unchecked((int)0x80070490);
    private const int AccessDenied = unchecked((int)0x80070005);
    private const int DeviceLost = unchecked((int)0x88890004);
    private const uint ClsCtxAll = 0x17;
    private const uint Loopback = 0x00020000;
    private const uint GoodConversion = 0x08000000;
    private const uint AutoConvert = 0x80000000;
    private const uint SilentPacket = 0x2;

    private enum DataFlow { Render = 0, Capture = 1 }

    [StructLayout(LayoutKind.Sequential, Pack = 2)]
    private struct WaveFormat
    {
        public ushort Tag;
        public ushort Channels;
        public uint SamplesPerSecond;
        public uint BytesPerSecond;
        public ushort BlockAlign;
        public ushort BitsPerSample;
        public ushort ExtraSize;
    }

    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    private class MMDeviceEnumerator;

    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDeviceEnumerator
    {
        [PreserveSig] int EnumAudioEndpoints(DataFlow flow, uint states, out nint devices);
        [PreserveSig] int GetDefaultAudioEndpoint(DataFlow flow, int role, out IMMDevice? device);
    }

    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IMMDevice
    {
        [PreserveSig] int Activate(ref Guid id, uint context, nint parameters, [MarshalAs(UnmanagedType.IUnknown)] out object instance);
    }

    [ComImport, Guid("1CB9AD4C-DBFA-4C32-B178-C2F568A703B2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioClient
    {
        [PreserveSig] int Initialize(int shareMode, uint flags, long bufferDuration, long periodicity, ref WaveFormat format, nint session);
        [PreserveSig] int GetBufferSize(out uint frames);
        [PreserveSig] int GetStreamLatency(out long latency);
        [PreserveSig] int GetCurrentPadding(out uint frames);
        [PreserveSig] int IsFormatSupported(int shareMode, ref WaveFormat format, out nint closest);
        [PreserveSig] int GetMixFormat(out nint format);
        [PreserveSig] int GetDevicePeriod(out long normal, out long minimum);
        [PreserveSig] int Start();
        [PreserveSig] int Stop();
        [PreserveSig] int Reset();
        [PreserveSig] int SetEventHandle(nint handle);
        [PreserveSig] int GetService(ref Guid id, [MarshalAs(UnmanagedType.IUnknown)] out object service);
    }

    [ComImport, Guid("C8ADBD64-E71E-48A0-A4DE-185C395CD317"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IAudioCaptureClient
    {
        [PreserveSig] int GetBuffer(out nint data, out uint frames, out uint flags, out ulong position, out ulong clock);
        [PreserveSig] int ReleaseBuffer(uint frames);
        [PreserveSig] int GetNextPacketSize(out uint frames);
    }
}

/// <summary>A failure whose message can be shown as it is.</summary>
internal sealed class VoiceException(string message) : Exception(message);
