using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text.Json;
using Microsoft.Web.WebView2.Core;
using Termiable.Core.Control;

namespace Mimpli.Windows.Browser;

internal sealed class BrowserProfile(string directory)
{
    private Task<CoreWebView2Environment>? profile;
    private Task? restoration;
    private readonly SemaphoreSlim gate = new(1);
    private string Store => Path.Combine(directory, "Browser", "session.dpapi");
    private sealed record SessionCookie(
        string Name,
        string Value,
        string Domain,
        string Path,
        bool Secure,
        bool HttpOnly,
        CoreWebView2CookieSameSiteKind SameSite);

    internal async Task<CoreWebView2Environment> Environment()
    {
        try
        {
            return await (profile ??= CoreWebView2Environment.CreateAsync(userDataFolder: Path.Combine(directory, "Browser")));
        }
        catch
        {
            profile = null;
            throw;
        }
    }

    internal Task RestoreSession(CoreWebView2CookieManager manager) => restoration ??= Restore(manager);

    private async Task Restore(CoreWebView2CookieManager manager)
    {
        if (!File.Exists(Store)) return;
        try
        {
            var cookies = await Task.Run(() =>
            {
                if (new FileInfo(Store).Length > 8 * 1024 * 1024) return [];
                var decrypted = WindowsDataProtection.Transform(File.ReadAllBytes(Store), encrypt: false);
                try { return JsonSerializer.Deserialize<SessionCookie[]>(decrypted, ControlWire.Json) ?? []; }
                finally { CryptographicOperations.ZeroMemory(decrypted); }
            });
            foreach (var item in cookies)
            {
                var cookie = manager.CreateCookie(item.Name, item.Value, item.Domain, item.Path);
                cookie.IsSecure = item.Secure;
                cookie.IsHttpOnly = item.HttpOnly;
                cookie.SameSite = item.SameSite;
                manager.AddOrUpdateCookie(cookie);
            }
            File.Delete(Store);
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException or JsonException or
                                           ArgumentException or COMException or System.ComponentModel.Win32Exception)
        {
        }
    }

    internal async Task FlushSession(CoreWebView2CookieManager manager)
    {
        await gate.WaitAsync();
        try
        {
            var cookies = (await manager.GetCookiesAsync(""))
                .Where(cookie => cookie.IsSession)
                .Select(cookie => new SessionCookie(
                    cookie.Name, cookie.Value, cookie.Domain, cookie.Path, cookie.IsSecure, cookie.IsHttpOnly, cookie.SameSite))
                .ToArray();
            await Task.Run(() =>
            {
                var bytes = JsonSerializer.SerializeToUtf8Bytes(cookies, ControlWire.Json);
                try
                {
                    if (bytes.Length > 8 * 1024 * 1024)
                        throw new IOException("The browser session snapshot is too large.");
                    var temporary = Store + "." + Guid.NewGuid().ToString("N");
                    try
                    {
                        File.WriteAllBytes(temporary, WindowsDataProtection.Transform(bytes, encrypt: true));
                        File.Move(temporary, Store, true);
                    }
                    finally
                    {
                        if (File.Exists(temporary))
                            File.Delete(temporary);
                    }
                }
                finally
                {
                    CryptographicOperations.ZeroMemory(bytes);
                }
            });
        }
        finally
        {
            gate.Release();
        }
    }
}

internal static unsafe class WindowsDataProtection
{
    [StructLayout(LayoutKind.Sequential)]
    private struct Blob { internal int Length; internal nint Data; }

    internal static byte[] Transform(byte[] value, bool encrypt)
    {
        var pinned = GCHandle.Alloc(value, GCHandleType.Pinned);
        var output = new Blob();
        try
        {
            var input = new Blob { Length = value.Length, Data = pinned.AddrOfPinnedObject() };
            var succeeded = encrypt
                ? Protect(ref input, null, 0, 0, 0, 1, out output)
                : Unprotect(ref input, 0, 0, 0, 0, 1, out output);
            if (!succeeded) throw new System.ComponentModel.Win32Exception();
            var bytes = new byte[output.Length];
            Marshal.Copy(output.Data, bytes, 0, bytes.Length);
            return bytes;
        }
        finally
        {
            if (output.Data != 0)
            {
                if (!encrypt)
                    CryptographicOperations.ZeroMemory(new Span<byte>((void*)output.Data, output.Length));
                LocalFree(output.Data);
            }
            pinned.Free();
        }
    }

    [DllImport("crypt32.dll", EntryPoint = "CryptProtectData", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool Protect(ref Blob input, string? description, nint entropy, nint reserved, nint prompt,
        uint flags, out Blob output);

    [DllImport("crypt32.dll", EntryPoint = "CryptUnprotectData", SetLastError = true)]
    private static extern bool Unprotect(ref Blob input, nint description, nint entropy, nint reserved, nint prompt,
        uint flags, out Blob output);

    [DllImport("kernel32.dll")]
    private static extern nint LocalFree(nint allocation);
}
