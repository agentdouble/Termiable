using System.Buffers.Binary;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Reflection;
using System.Text;

namespace Termiable.Core.Identity;

public enum InterfaceAppearanceMode
{
    System,
    Day,
    Night
}

public static class AppChannel
{
    private static string? Metadata(string name) =>
        Assembly.GetEntryAssembly()?.GetCustomAttributes<AssemblyMetadataAttribute>()
            .FirstOrDefault(attribute => attribute.Key == name)?.Value;

    public static string Current { get; } =
        (Environment.GetEnvironmentVariable("TERMIABLE_CHANNEL") ?? Metadata("MimpliChannel")) == "prod" ? "prod" : "dev";

    public static string Revision { get; } = Metadata("MimpliRevision") ?? "";

    public static string DisplayName => Current == "prod" ? "Termiable" : "Termiable Dev";
    public static string Title => DisplayName;

    public static string Directory(string channel)
    {
        var isProd = channel == "prod";
        if (OperatingSystem.IsWindows())
        {
            var localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            var folder = isProd ? "Stable" : "Dev";
            var termiable = Path.Combine(localAppData, "Termiable", folder);
            var legacy = Path.Combine(localAppData, "Mimpli", folder);
            if (!File.Exists(Path.Combine(termiable, "workspace.json")) &&
                File.Exists(Path.Combine(legacy, "workspace.json")))
            {
                return legacy;
            }
            return termiable;
        }

        if (OperatingSystem.IsLinux())
        {
            var xdgData = Environment.GetEnvironmentVariable("XDG_DATA_HOME");
            if (string.IsNullOrWhiteSpace(xdgData))
                xdgData = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".local", "share");
            return Path.Combine(xdgData, "termiable", isProd ? "stable" : "dev");
        }

        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        return Path.Combine(home, "Library", "Application Support",
            isProd ? "com.agentdouble.termia" : "com.agentdouble.termish.dev");
    }

    public static string KanbanFilePath(string channel, string? customDataDirectory = null, bool isPrimaryStore = true)
    {
        if (Environment.GetEnvironmentVariable("MIMPLI_KANBAN_FILE") is { Length: > 0 } envFile)
            return Path.GetFullPath(ExpandHome(envFile));
        if (!isPrimaryStore && !string.IsNullOrWhiteSpace(customDataDirectory))
            return Path.Combine(customDataDirectory, "kanban.json");
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        var stateRoot = Environment.GetEnvironmentVariable("XDG_STATE_HOME");
        if (string.IsNullOrWhiteSpace(stateRoot))
            stateRoot = Path.Combine(home, ".local", "state");
        return Path.Combine(stateRoot, "mimpli", channel == "prod" ? "kanban.json" : "kanban-dev.json");
    }

    public static string SoftwareFactoryHome()
    {
        if (Environment.GetEnvironmentVariable("SFACTORY_HOME") is { Length: > 0 } sfHome)
            return Path.GetFullPath(ExpandHome(sfHome));
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        var stateRoot = Environment.GetEnvironmentVariable("XDG_STATE_HOME");
        if (string.IsNullOrWhiteSpace(stateRoot))
            stateRoot = Path.Combine(home, ".local", "state");
        return Path.Combine(stateRoot, "softwarefactory");
    }

    public static string ExpandHome(string path)
    {
        if (string.IsNullOrEmpty(path)) return path;
        var home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        if (path == "~") return home;
        if (path.StartsWith("~/", StringComparison.Ordinal) || path.StartsWith("~\\", StringComparison.Ordinal))
            return Path.Combine(home, path[2..]);
        return path;
    }
}

public readonly record struct ThemePalette(
    bool IsNight,
    uint Sidebar,
    uint Canvas,
    uint Selected,
    uint Hover,
    uint Border,
    uint Text,
    uint Muted,
    uint Accent,
    uint Spark,
    uint Attention,
    uint CardSurface,
    uint InputSurface)
{
    public static readonly ThemePalette Night = new(
        IsNight: true,
        Sidebar: 0x16161Au,
        Canvas: 0x101013u,
        Selected: 0x222228u,
        Hover: 0x1C1C22u,
        Border: 0x27272Bu,
        Text: 0xFAFAF4u,
        Muted: 0x9E9EA8u,
        Accent: 0xFF8204u,
        Spark: 0xFA500Fu,
        Attention: 0xFF5229u,
        CardSurface: 0x18181Du,
        InputSurface: 0x141418u);

    public static readonly ThemePalette Day = new(
        IsNight: false,
        Sidebar: 0xF5F4EFu,
        Canvas: 0xFBFBF8u,
        Selected: 0xEAE8E1u,
        Hover: 0xEFECE6u,
        Border: 0xE4E3DEu,
        Text: 0x18181Bu,
        Muted: 0x6D6D78u,
        Accent: 0xFA500Fu,
        Spark: 0xFA500Fu,
        Attention: 0xE10500u,
        CardSurface: 0xF4F3EEu,
        InputSurface: 0xFFFFFFu);
}

public readonly record struct MachineAccent(string Name, uint Night, uint Day)
{
    public uint Color(bool isNight) => isNight ? Night : Day;
}

public static class WorkspaceTheme
{
    public static readonly MachineAccent[] MachineAccents =
    [
        new("Teal", 0x2DD4BFu, 0x0D9488u),
        new("Cobalt", 0x60A5FAu, 0x2563EBu),
        new("Violet", 0xA78BFAu, 0x7C3AEDu),
        new("Emerald", 0x4ADE80u, 0x16A34Au),
        new("Rose", 0xF472B6u, 0xDB2777u),
        new("Sky", 0x38BDF8u, 0x0284C7u),
    ];

    public static ThemePalette ForMode(InterfaceAppearanceMode mode, bool? systemDarkOverride = null)
    {
        var isDark = mode switch
        {
            InterfaceAppearanceMode.Night => true,
            InterfaceAppearanceMode.Day => false,
            _ => systemDarkOverride ?? DetectSystemDarkMode(),
        };
        return isDark ? ThemePalette.Night : ThemePalette.Day;
    }

    public static InterfaceAppearanceMode ParseMode(string? raw, bool fallbackDark = true)
    {
        return raw?.Trim().ToLowerInvariant() switch
        {
            "system" => InterfaceAppearanceMode.System,
            "day" or "light" => InterfaceAppearanceMode.Day,
            "night" or "dark" => InterfaceAppearanceMode.Night,
            _ => fallbackDark ? InterfaceAppearanceMode.Night : InterfaceAppearanceMode.Day,
        };
    }

    public static string FormatMode(InterfaceAppearanceMode mode) => mode switch
    {
        InterfaceAppearanceMode.System => "system",
        InterfaceAppearanceMode.Day => "day",
        _ => "night",
    };

    public static MachineAccent AccentForMachine(int index) =>
        MachineAccents[Math.Abs(index) % MachineAccents.Length];

    public static MachineAccent AccentForMachine(Guid id)
    {
        var bytes = id.ToByteArray();
        var hash = BitConverter.ToUInt32(bytes, 0) ^ BitConverter.ToUInt32(bytes, 4);
        return MachineAccents[hash % (uint)MachineAccents.Length];
    }

    public static string Monogram(string? name)
    {
        if (string.IsNullOrWhiteSpace(name)) return "SH";
        var trimmed = name.Trim();
        var parts = trimmed.Split([' ', '-', '_', '.'], StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length >= 2 && parts[0].Length > 0 && parts[1].Length > 0)
            return $"{char.ToUpperInvariant(parts[0][0])}{char.ToUpperInvariant(parts[1][0])}";
        var letters = trimmed.Where(char.IsLetterOrDigit).Take(2).Select(char.ToUpperInvariant).ToArray();
        return letters.Length switch
        {
            2 => new string(letters),
            1 => new string([letters[0], letters[0]]),
            _ => "SH"
        };
    }

    public static bool DetectSystemDarkMode()
    {
        try
        {
            if (OperatingSystem.IsWindows())
            {
                using var key = Microsoft.Win32.Registry.CurrentUser.OpenSubKey(
                    @"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
                if (key?.GetValue("AppsUseLightTheme") is int light)
                    return light == 0;
                return true;
            }
            if (OperatingSystem.IsLinux())
            {
                var gtkTheme = Environment.GetEnvironmentVariable("GTK_THEME");
                if (!string.IsNullOrEmpty(gtkTheme) && gtkTheme.Contains("dark", StringComparison.OrdinalIgnoreCase))
                    return true;
                var start = new ProcessStartInfo("gsettings")
                {
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true
                };
                start.ArgumentList.Add("get");
                start.ArgumentList.Add("org.gnome.desktop.interface");
                start.ArgumentList.Add("color-scheme");
                using var proc = Process.Start(start);
                if (proc is not null && proc.WaitForExit(500))
                {
                    var output = proc.StandardOutput.ReadToEnd();
                    if (output.Contains("prefer-light", StringComparison.OrdinalIgnoreCase))
                        return false;
                    if (output.Contains("prefer-dark", StringComparison.OrdinalIgnoreCase))
                        return true;
                }
            }
        }
        catch
        {
            // Default to dark architectural palette when OS query is unavailable.
        }
        return true;
    }

    public static string Hex(uint rgb) => $"#{rgb & 0xFFFFFF:X6}";
}

public static class AgentVectorIcons
{
    public const string CodexPath =
        "M8.086.457a6.105 6.105 0 013.046-.415c1.333.153 2.521.72 3.564 1.7a.117.117 0 00.107.029c1.408-.346 2.762-.224 4.061.366l.063.03.154.076c1.357.703 2.33 1.77 2.918 3.198.278.679.418 1.388.421 2.126a5.655 5.655 0 01-.18 1.631.167.167 0 00.04.155 5.982 5.982 0 011.578 2.891c.385 1.901-.01 3.615-1.183 5.14l-.182.22a6.063 6.063 0 01-2.934 1.851.162.162 0 00-.108.102c-.255.736-.511 1.364-.987 1.992-1.199 1.582-2.962 2.462-4.948 2.451-1.583-.008-2.986-.587-4.21-1.736a.145.145 0 00-.14-.032c-.518.167-1.04.191-1.604.185a5.924 5.924 0 01-2.595-.622 6.058 6.058 0 01-2.146-1.781c-.203-.269-.404-.522-.551-.821a7.74 7.74 0 01-.495-1.283 6.11 6.11 0 01-.017-3.064.166.166 0 00.008-.074.115.115 0 00-.037-.064 5.958 5.958 0 01-1.38-2.202 5.196 5.196 0 01-.333-1.589 6.915 6.915 0 01.188-2.132c.45-1.484 1.309-2.648 2.577-3.493.282-.188.55-.334.802-.438.286-.12.573-.22.861-.304a.129.129 0 00.087-.087A6.016 6.016 0 015.635 2.31C6.315 1.464 7.132.846 8.086.457zm-.804 7.85a.848.848 0 00-1.473.842l1.694 2.965-1.688 2.848a.849.849 0 001.46.864l1.94-3.272a.849.849 0 00.007-.854l-1.94-3.393zm5.446 6.24a.849.849 0 000 1.695h4.848a.849.849 0 000-1.696h-4.848z";

    public const string ClaudePath =
        "M4.709 15.955l4.72-2.647.08-.23-.08-.128H9.2l-.79-.048-2.698-.073-2.339-.097-2.266-.122-.571-.121L0 11.784l.055-.352.48-.321.686.06 1.52.103 2.278.158 1.652.097 2.449.255h.389l.055-.157-.134-.098-.103-.097-2.358-1.596-2.552-1.688-1.336-.972-.724-.491-.364-.462-.158-1.008.656-.722.881.06.225.061.893.686 1.908 1.476 2.491 1.833.365.304.145-.103.019-.073-.164-.274-1.355-2.446-1.446-2.49-.644-1.032-.17-.619a2.97 2.97 0 01-.104-.729L6.283.134 6.696 0l.996.134.42.364.62 1.414 1.002 2.229 1.555 3.03.456.898.243.832.091.255h.158V9.01l.128-1.706.237-2.095.23-2.695.08-.76.376-.91.747-.492.584.28.48.685-.067.444-.286 1.851-.559 2.903-.364 1.942h.212l.243-.242.985-1.306 1.652-2.064.73-.82.85-.904.547-.431h1.033l.76 1.129-.34 1.166-1.064 1.347-.881 1.142-1.264 1.7-.79 1.36.073.11.188-.02 2.856-.606 1.543-.28 1.841-.315.833.388.091.395-.328.807-1.969.486-2.309.462-3.439.813-.042.03.049.061 1.549.146.662.036h1.622l3.02.225.79.522.474.638-.079.485-1.215.62-1.64-.389-3.829-.91-1.312-.329h-.182v.11l1.093 1.068 2.006 1.81 2.509 2.33.127.578-.322.455-.34-.049-2.205-1.657-.851-.747-1.926-1.62h-.128v.17l.444.649 2.345 3.521.122 1.08-.17.353-.608.213-.668-.122-1.374-1.925-1.415-2.167-1.143-1.943-.14.08-.674 7.254-.316.37-.729.28-.607-.461-.322-.747.322-1.476.389-1.924.315-1.53.286-1.9.17-.632-.012-.042-.14.018-1.434 1.967-2.18 2.945-1.726 1.845-.414.164-.717-.37.067-.662.401-.589 2.388-3.036 1.44-1.882.93-1.086-.006-.158h-.055L4.132 18.56l-1.13.146-.487-.456.061-.746.231-.243 1.908-1.312-.006.006z";

    public const string AgyPath =
        "M21.751 22.607c1.34 1.005 3.35.335 1.508-1.508C17.73 15.74 18.904 1 12.037 1 5.17 1 6.342 15.74.815 21.1c-2.01 2.009.167 2.511 1.507 1.506 5.192-3.517 4.857-9.714 9.715-9.714 4.857 0 4.522 6.197 9.714 9.715z";

    public static string PathFor(string? agent) => agent?.ToLowerInvariant() switch
    {
        "claude" or "claude-code" => ClaudePath,
        "agy" or "antigravity" => AgyPath,
        _ => CodexPath
    };

    public static string SvgFor(string? agent, uint colorRgb, int size = 16)
    {
        var path = PathFor(agent);
        var rule = agent?.ToLowerInvariant() is "claude" or "claude-code" ? "nonzero" : "evenodd";
        return $"<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"{size}\" height=\"{size}\" viewBox=\"0 0 24 24\"><path fill=\"{WorkspaceTheme.Hex(colorRgb)}\" fill-rule=\"{rule}\" clip-rule=\"{rule}\" d=\"{path}\"/></svg>";
    }
}

/// <summary>
/// Pure cross-platform software renderer for the sculpted Monolith T icon (SVG, RGBA, PNG and ICO).
/// Matches scripts/make-icon.swift for both prod (Solar Flame Orange) and dev (Carbon Obsidian + DEV pill).
/// </summary>
public static class MonolithIconRenderer
{
    public static string BuildSvg(bool isProd)
    {
        var bgTop = isProd ? "#FF8C00" : "#1D1D24";
        var bgMid = isProd ? "#FF6B04" : "#131318";
        var bgBot = isProd ? "#FA4606" : "#0C0C10";
        var markTop = isProd ? "#FDFCF8" : "#FF9A0E";
        var markBot = isProd ? "#F6F5EE" : "#FA4D0B";
        var centerOffset = isProd ? -6 : -24;
        var devBadge = isProd ? "" :
            """
            <rect x="434" y="840" width="156" height="46" rx="12" fill="#FFFFFF" fill-opacity="0.09" stroke="#FFFFFF" stroke-opacity="0.18" stroke-width="2"/>
            <text x="512" y="872" text-anchor="middle" font-family="monospace" font-weight="700" font-size="26" letter-spacing="4" fill="#FAFAF4">DEV</text>
            """;

        return $"""
            <svg xmlns="http://www.w3.org/2000/svg" width="512" height="512" viewBox="0 0 1024 1024">
              <defs>
                <linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">
                  <stop offset="0%" stop-color="{bgTop}"/>
                  <stop offset="53%" stop-color="{bgMid}"/>
                  <stop offset="100%" stop-color="{bgBot}"/>
                </linearGradient>
                <linearGradient id="mark" x1="0" y1="0" x2="0" y2="1">
                  <stop offset="0%" stop-color="{markTop}"/>
                  <stop offset="100%" stop-color="{markBot}"/>
                </linearGradient>
              </defs>
              <rect x="64" y="64" width="896" height="896" rx="200" fill="url(#bg)"/>
              <g transform="translate(512, {512 + centerOffset})">
                <rect x="-254" y="-226" width="508" height="132" fill="url(#mark)"/>
                <polygon points="74,-94 -74,-8 -74,232 74,146" fill="url(#mark)"/>
              </g>
              {devBadge}
            </svg>
            """;
    }

    public static byte[] RenderRgba(int size, bool isProd)
    {
        var pixels = new byte[size * size * 4];
        // 2x2 supersampling for crisp edges at every icon resolution (16..256).
        for (var py = 0; py < size; py++)
        {
            for (var px = 0; px < size; px++)
            {
                int rSum = 0, gSum = 0, bSum = 0, aSum = 0;
                for (var sy = 0; sy < 2; sy++)
                {
                    for (var sx = 0; sx < 2; sx++)
                    {
                        var x = (px + (sx + 0.5) * 0.5) / size * 1024.0;
                        var y = (py + (sy + 0.5) * 0.5) / size * 1024.0;
                        Sample(x, y, isProd, out var r, out var g, out var b, out var a);
                        rSum += r;
                        gSum += g;
                        bSum += b;
                        aSum += a;
                    }
                }
                var offset = (py * size + px) * 4;
                pixels[offset] = (byte)(rSum / 4);
                pixels[offset + 1] = (byte)(gSum / 4);
                pixels[offset + 2] = (byte)(bSum / 4);
                pixels[offset + 3] = (byte)(aSum / 4);
            }
        }
        return pixels;
    }

    private static void Sample(double x, double y, bool isProd, out byte r, out byte g, out byte b, out byte a)
    {
        const double tileMin = 64.0, tileMax = 960.0, radius = 200.0;
        if (!InsideRoundedRect(x, y, tileMin, tileMin, tileMax - tileMin, tileMax - tileMin, radius))
        {
            r = g = b = a = 0;
            return;
        }
        a = 255;
        var t = Math.Clamp((y - tileMin) / (tileMax - tileMin), 0.0, 1.0);
        uint bg;
        if (isProd)
            bg = t < 0.52 ? LerpRgb(0xFF8C00u, 0xFF6B04u, t / 0.52) : LerpRgb(0xFF6B04u, 0xFA4606u, (t - 0.52) / 0.48);
        else
            bg = t < 0.55 ? LerpRgb(0x1D1D24u, 0x131318u, t / 0.55) : LerpRgb(0x131318u, 0x0C0C10u, (t - 0.55) / 0.45);

        var cx = x - 512.0;
        var cy = y - (isProd ? 506.0 : 488.0);
        var inTopBar = cx >= -254.0 && cx <= 254.0 && cy >= -226.0 && cy <= -94.0;
        // Stem parallelogram: x in [-74, 74], top bevel line from (-74, -8) to (74, -94) => yTop(cx) = -51 - (86/148)*cx
        var yTop = -51.0 - (86.0 / 148.0) * cx;
        var inStem = cx >= -74.0 && cx <= 74.0 && cy >= yTop && cy <= yTop + 240.0;
        if (inTopBar || inStem)
        {
            var mt = Math.Clamp((cy + 226.0) / 458.0, 0.0, 1.0);
            bg = isProd ? LerpRgb(0xFDFCF8u, 0xF6F5EEu, mt) : LerpRgb(0xFF9A0Eu, 0xFA4D0Bu, mt);
        }
        else if (!isProd && InsideRoundedRect(x, y, 434.0, 840.0, 156.0, 46.0, 12.0))
        {
            bg = LerpRgb(bg, 0xFF8204u, 0.32);
        }

        r = (byte)((bg >> 16) & 0xFF);
        g = (byte)((bg >> 8) & 0xFF);
        b = (byte)(bg & 0xFF);
    }

    private static bool InsideRoundedRect(double x, double y, double rx, double ry, double rw, double rh, double rad)
    {
        if (x < rx || x > rx + rw || y < ry || y > ry + rh) return false;
        var qx = Math.Max(0.0, Math.Max(rx + rad - x, x - (rx + rw - rad)));
        var qy = Math.Max(0.0, Math.Max(ry + rad - y, y - (ry + rh - rad)));
        return qx * qx + qy * qy <= rad * rad;
    }

    private static uint LerpRgb(uint c0, uint c1, double t)
    {
        t = Math.Clamp(t, 0.0, 1.0);
        var r = (uint)Math.Round(((c0 >> 16) & 0xFF) * (1 - t) + ((c1 >> 16) & 0xFF) * t);
        var g = (uint)Math.Round(((c0 >> 8) & 0xFF) * (1 - t) + ((c1 >> 8) & 0xFF) * t);
        var b = (uint)Math.Round((c0 & 0xFF) * (1 - t) + (c1 & 0xFF) * t);
        return (r << 16) | (g << 8) | b;
    }

    public static byte[] RenderPng(int size, bool isProd)
    {
        var rgba = RenderRgba(size, isProd);
        using var output = new MemoryStream();
        output.Write([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);

        Span<byte> ihdr = stackalloc byte[13];
        BinaryPrimitives.WriteUInt32BigEndian(ihdr[..4], (uint)size);
        BinaryPrimitives.WriteUInt32BigEndian(ihdr[4..8], (uint)size);
        ihdr[8] = 8;  // bit depth
        ihdr[9] = 6;  // RGBA
        ihdr[10] = 0;
        ihdr[11] = 0;
        ihdr[12] = 0;
        WritePngChunk(output, "IHDR"u8, ihdr);

        using var compressed = new MemoryStream();
        using (var zlib = new ZLibStream(compressed, CompressionLevel.Optimal, leaveOpen: true))
        {
            var stride = size * 4;
            for (var y = 0; y < size; y++)
            {
                zlib.WriteByte(0); // filter type None
                zlib.Write(rgba, y * stride, stride);
            }
        }
        WritePngChunk(output, "IDAT"u8, compressed.ToArray());
        WritePngChunk(output, "IEND"u8, []);
        return output.ToArray();
    }

    public static byte[] RenderIco(bool isProd)
    {
        int[] sizes = [16, 32, 64, 128, 256];
        var pngs = sizes.Select(s => RenderPng(s, isProd)).ToArray();
        using var ico = new MemoryStream();
        Span<byte> header = stackalloc byte[6];
        BinaryPrimitives.WriteUInt16LittleEndian(header[..2], 0);
        BinaryPrimitives.WriteUInt16LittleEndian(header[2..4], 1);
        BinaryPrimitives.WriteUInt16LittleEndian(header[4..6], (ushort)sizes.Length);
        ico.Write(header);

        var offset = 6 + sizes.Length * 16;
        Span<byte> entry = stackalloc byte[16];
        for (var i = 0; i < sizes.Length; i++)
        {
            entry.Clear();
            entry[0] = sizes[i] == 256 ? (byte)0 : (byte)sizes[i];
            entry[1] = sizes[i] == 256 ? (byte)0 : (byte)sizes[i];
            BinaryPrimitives.WriteUInt16LittleEndian(entry[4..6], 1);
            BinaryPrimitives.WriteUInt16LittleEndian(entry[6..8], 32);
            BinaryPrimitives.WriteUInt32LittleEndian(entry[8..12], (uint)pngs[i].Length);
            BinaryPrimitives.WriteUInt32LittleEndian(entry[12..16], (uint)offset);
            ico.Write(entry);
            offset += pngs[i].Length;
        }
        foreach (var png in pngs)
            ico.Write(png);
        return ico.ToArray();
    }

    private static void WritePngChunk(Stream output, ReadOnlySpan<byte> type, ReadOnlySpan<byte> data)
    {
        Span<byte> lenBytes = stackalloc byte[4];
        BinaryPrimitives.WriteUInt32BigEndian(lenBytes, (uint)data.Length);
        output.Write(lenBytes);
        output.Write(type);
        output.Write(data);
        var crc = Crc32(type, data);
        BinaryPrimitives.WriteUInt32BigEndian(lenBytes, crc);
        output.Write(lenBytes);
    }

    private static uint Crc32(ReadOnlySpan<byte> type, ReadOnlySpan<byte> data)
    {
        uint crc = 0xFFFFFFFFu;
        foreach (var b in type) crc = StepCrc(crc, b);
        foreach (var b in data) crc = StepCrc(crc, b);
        return ~crc;
    }

    private static uint StepCrc(uint crc, byte b)
    {
        crc ^= b;
        for (var k = 0; k < 8; k++)
            crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320u : crc >> 1;
        return crc;
    }
}
