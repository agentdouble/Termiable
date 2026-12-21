using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Termiable.Core.Control;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Browser;

internal sealed class LinuxBrowserProfile
{
    private readonly string browserDir;
    private readonly string sessionEncPath;
    private readonly string keyPath;
    private readonly SemaphoreSlim gate = new(1);
    private nint networkSession;
    private Task? restoration;

    private sealed record StoredCookie(
        string Name,
        string Value,
        string Domain,
        string Path,
        bool Secure,
        bool HttpOnly,
        int SameSite,
        long Expires);

    public LinuxBrowserProfile(string profileDirectory)
    {
        browserDir = Path.Combine(profileDirectory, "Browser");
        sessionEncPath = Path.Combine(browserDir, "session.enc");
        keyPath = Path.Combine(browserDir, "session.key");
    }

    public nint EnsureNetworkSession()
    {
        if (networkSession != 0) return networkSession;
        var dataDir = Path.Combine(browserDir, "Data");
        var cacheDir = Path.Combine(browserDir, "Cache");
        var cookieDb = Path.Combine(browserDir, "cookies.sqlite");
        var downloads = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads");
        Directory.CreateDirectory(browserDir);
        TrySetMode0700(browserDir);
        networkSession = LinuxNative.tl_web_session_create(dataDir, cacheDir, cookieDb, downloads);
        return networkSession;
    }

    public Task EnsureSessionRestoredAsync() => restoration ??= RestoreSessionCookiesAsync();

    private async Task RestoreSessionCookiesAsync()
    {
        var session = EnsureNetworkSession();
        if (!File.Exists(sessionEncPath) || !File.Exists(keyPath)) return;
        try
        {
            var encrypted = await File.ReadAllBytesAsync(sessionEncPath).ConfigureAwait(false);
            if (encrypted.Length is < 28 or > 8 * 1024 * 1024) return;
            var key = await File.ReadAllBytesAsync(keyPath).ConfigureAwait(false);
            if (key.Length != 32) return;

            var plain = DecryptAesGcm(key, encrypted);
            StoredCookie[] cookies;
            try
            {
                cookies = JsonSerializer.Deserialize<StoredCookie[]>(plain, ControlWire.Json) ?? [];
            }
            finally
            {
                CryptographicOperations.ZeroMemory(plain);
                CryptographicOperations.ZeroMemory(key);
            }

            if (cookies.Length > 0)
            {
                var sb = new StringBuilder();
                foreach (var c in cookies)
                {
                    if (string.IsNullOrEmpty(c.Name) || string.IsNullOrEmpty(c.Domain)) continue;
                    sb.Append(SanitizeTsv(c.Name)).Append('\t')
                      .Append(SanitizeTsv(c.Value)).Append('\t')
                      .Append(SanitizeTsv(c.Domain)).Append('\t')
                      .Append(SanitizeTsv(string.IsNullOrEmpty(c.Path) ? "/" : c.Path)).Append('\t')
                      .Append(c.Secure ? '1' : '0').Append('\t')
                      .Append(c.HttpOnly ? '1' : '0').Append('\t')
                      .Append(c.SameSite).Append('\t')
                      .Append(c.Expires).Append('\n');
                }

                var tcs = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
                var doneCb = GtkUi.Pin<LinuxNative.VoidCb>(_ => tcs.TrySetResult());
                await GtkUi.InvokeAsync(() =>
                    LinuxNative.tl_web_cookies_import_json(session, sb.ToString(), doneCb, 0));
                await tcs.Task.WaitAsync(TimeSpan.FromSeconds(5));
            }
            File.Delete(sessionEncPath);
        }
        catch
        {
            // Ignore corrupted/stale session snapshot.
        }
    }

    public async Task FlushSessionAsync()
    {
        if (networkSession == 0) return;
        await gate.WaitAsync();
        try
        {
            var tcs = new TaskCompletionSource<byte[]>(TaskCreationOptions.RunContinuationsAsynchronously);
            var cb = CreateExportCookiesCallback(tcs);

            await GtkUi.InvokeAsync(() => LinuxNative.tl_web_cookies_export_json(networkSession, cb, 0));
            var jsonBytes = await tcs.Task.WaitAsync(TimeSpan.FromSeconds(4));

            var all = JsonSerializer.Deserialize<StoredCookie[]>(jsonBytes, ControlWire.Json) ?? [];
            // Persist session cookies (Expires <= 0) encrypted at rest with AES-256-GCM.
            var sessionCookies = all.Where(c => c.Expires <= 0).ToArray();
            var payload = JsonSerializer.SerializeToUtf8Bytes(sessionCookies, ControlWire.Json);
            try
            {
                var key = LoadOrCreateKey();
                try
                {
                    var encrypted = EncryptAesGcm(key, payload);
                    var tmp = sessionEncPath + "." + Guid.NewGuid().ToString("N");
                    await File.WriteAllBytesAsync(tmp, encrypted).ConfigureAwait(false);
                    TrySetMode0600(tmp);
                    File.Move(tmp, sessionEncPath, overwrite: true);
                }
                finally
                {
                    CryptographicOperations.ZeroMemory(key);
                }
            }
            finally
            {
                CryptographicOperations.ZeroMemory(payload);
                CryptographicOperations.ZeroMemory(jsonBytes);
            }
        }
        finally
        {
            gate.Release();
        }
    }

    private static unsafe LinuxNative.BytesCb CreateExportCookiesCallback(TaskCompletionSource<byte[]> tcs) =>
        GtkUi.Pin<LinuxNative.BytesCb>((_, bytes, len, errPtr) =>
        {
            if (errPtr != 0)
            {
                tcs.TrySetException(new InvalidOperationException(LinuxNative.PtrToUtf8(errPtr)));
                return;
            }
            var copy = len > 0 ? new ReadOnlySpan<byte>(bytes, len).ToArray() : "[]"u8.ToArray();
            tcs.TrySetResult(copy);
        });

    private byte[] LoadOrCreateKey()
    {
        Directory.CreateDirectory(browserDir);
        TrySetMode0700(browserDir);
        if (File.Exists(keyPath))
        {
            var existing = File.ReadAllBytes(keyPath);
            if (existing.Length == 32) return existing;
        }
        var fresh = RandomNumberGenerator.GetBytes(32);
        var tmp = keyPath + "." + Guid.NewGuid().ToString("N");
        File.WriteAllBytes(tmp, fresh);
        TrySetMode0600(tmp);
        File.Move(tmp, keyPath, overwrite: true);
        return fresh;
    }

    private static byte[] EncryptAesGcm(byte[] key, byte[] plaintext)
    {
        var nonce = RandomNumberGenerator.GetBytes(12);
        var tag = new byte[16];
        var cipher = new byte[plaintext.Length];
        using var aes = new AesGcm(key, 16);
        aes.Encrypt(nonce, plaintext, cipher, tag);
        var output = new byte[12 + 16 + cipher.Length];
        Buffer.BlockCopy(nonce, 0, output, 0, 12);
        Buffer.BlockCopy(tag, 0, output, 12, 16);
        Buffer.BlockCopy(cipher, 0, output, 28, cipher.Length);
        return output;
    }

    private static byte[] DecryptAesGcm(byte[] key, byte[] blob)
    {
        var nonce = blob.AsSpan(0, 12);
        var tag = blob.AsSpan(12, 16);
        var cipher = blob.AsSpan(28);
        var plain = new byte[cipher.Length];
        using var aes = new AesGcm(key, 16);
        aes.Decrypt(nonce, cipher, tag, plain);
        return plain;
    }

    private static string SanitizeTsv(string s) => s.Replace("\t", " ").Replace("\r", "").Replace("\n", "");

    private static void TrySetMode0700(string path)
    {
        if (!OperatingSystem.IsWindows())
            try { File.SetUnixFileMode(path, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute); } catch { }
    }

    private static void TrySetMode0600(string path)
    {
        if (!OperatingSystem.IsWindows())
            try { File.SetUnixFileMode(path, UnixFileMode.UserRead | UnixFileMode.UserWrite); } catch { }
    }
}
