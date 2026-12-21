using System.Net.NetworkInformation;
using System.Text;

namespace Termiable.Core.Workspace;

public static class RemoteReconnectPolicy
{
    private static readonly int[] BackoffSeconds = [1, 2, 4, 8, 15, 30];

    public static int DelaySeconds(int attempt) =>
        BackoffSeconds[Math.Clamp(attempt, 0, BackoffSeconds.Length - 1)];

    /// <summary>
    /// Exit code 75 means tmux detached while session still exists; 255 means SSH transport dropped.
    /// Exit code 0 means the remote shell exited intentionally and should not auto-reconnect.
    /// </summary>
    public static bool ShouldAutoReconnect(int exitCode, string? diagnostic, bool userDisconnected)
    {
        if (userDisconnected || exitCode == 0) return false;
        if (IsPermanentAuthOrConfigFailure(diagnostic)) return false;
        return exitCode is 75 or 255 or > 128 || exitCode != 0;
    }

    public static bool IsPermanentAuthOrConfigFailure(string? diagnostic)
    {
        if (string.IsNullOrWhiteSpace(diagnostic)) return false;
        return diagnostic.Contains("Permission denied", StringComparison.OrdinalIgnoreCase) ||
               diagnostic.Contains("Host key verification failed", StringComparison.OrdinalIgnoreCase) ||
               diagnostic.Contains("Install tmux on this machine", StringComparison.OrdinalIgnoreCase) ||
               diagnostic.Contains("Bad configuration option", StringComparison.OrdinalIgnoreCase);
    }

    public static bool IsReconnectKeyInput(ReadOnlySpan<byte> bytes)
    {
        if (bytes.Length == 1 && bytes[0] is (byte)'\r' or (byte)'\n')
            return true;
        var text = Encoding.ASCII.GetString(bytes);
        return text is "\u001b[13u" ||
               (text.StartsWith("\u001b[27;", StringComparison.Ordinal) && text.EndsWith(";13~", StringComparison.Ordinal));
    }
}

/// <summary>
/// Tracks system sleep/wake gaps (>= 10s) and network changes so stale half-open SSH sessions recycle immediately.
/// </summary>
public sealed class RemoteReconnectMonitor : IDisposable
{
    private readonly Timer heartbeat;
    private DateTimeOffset lastTick = DateTimeOffset.UtcNow;
    private bool disposed;

    public event Action<bool>? WakeOrNetworkChanged; // bool = wokeFromSleep

    public RemoteReconnectMonitor()
    {
        NetworkChange.NetworkAddressChanged += OnNetworkChanged;
        heartbeat = new Timer(OnHeartbeat, null, TimeSpan.FromSeconds(5), TimeSpan.FromSeconds(5));
    }

    private void OnNetworkChanged(object? sender, EventArgs e)
    {
        if (!disposed)
            WakeOrNetworkChanged?.Invoke(false);
    }

    private void OnHeartbeat(object? state)
    {
        if (disposed) return;
        var now = DateTimeOffset.UtcNow;
        var elapsed = now - lastTick;
        lastTick = now;
        // A 5s timer jumping >= 15s indicates system sleep / suspend gap (>= 10s real sleep).
        if (elapsed >= TimeSpan.FromSeconds(15))
            WakeOrNetworkChanged?.Invoke(true);
    }

    public void Dispose()
    {
        if (disposed) return;
        disposed = true;
        NetworkChange.NetworkAddressChanged -= OnNetworkChanged;
        heartbeat.Dispose();
    }
}
