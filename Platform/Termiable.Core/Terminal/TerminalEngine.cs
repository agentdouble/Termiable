using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;
using Termiable.Core.Execution;

namespace Termiable.Core.Terminal;

[Flags]
public enum TerminalModes
{
    None = 0,
    CursorVisible = 1,
    ApplicationCursor = 2,
    BracketedPaste = 4,
    SgrMouse = 8,
    AlternateScroll = 16,
    AlternateScreen = 32,
    FocusReporting = 64,
    SynchronizedOutput = 128,
    ApplicationKeypad = 256,
    ColorSchemeReporting = 512,
    CursorBlinking = 1024,
    GraphemeClustering = 2048
}

public enum TerminalCursorShape
{
    Block = 0,
    Underline = 1,
    Bar = 2
}

public enum TerminalUnderlineStyle : uint
{
    None = 0,
    Single = 1,
    Double = 2,
    Curly = 3,
    Dotted = 4,
    Dashed = 5
}

[Flags]
public enum KittyKeyboardFlags
{
    None = 0,
    Disambiguate = 1,
    ReportEventTypes = 2,
    ReportAlternateKeys = 4,
    ReportAllKeys = 8,
    ReportAssociatedText = 16
}

public readonly record struct TerminalState(
    int Columns,
    int Rows,
    int CursorColumn,
    int CursorRow,
    int History,
    int MouseTracking,
    TerminalModes Modes,
    int FirstDamage,
    int LastDamage);

public readonly record struct TerminalExtendedState(
    KittyKeyboardFlags KittyFlags,
    int ModifyOtherKeys,
    TerminalCursorShape CursorShape,
    bool HasPendingClipboard,
    int PendingChatableCount);

[Flags]
public enum CellFlags : uint
{
    None = 0,
    Bold = 1,
    Dim = 2,
    Inverse = 4,
    Underline = 8,
    Italic = 16,
    Strikethrough = 32,
    Hidden = 64,
    Overline = 128,
    HasHyperlink = 2048
}

public readonly record struct TerminalCell(int Width, uint Foreground, uint Background, CellFlags Flags, string? Text)
{
    public TerminalUnderlineStyle UnderlineStyle =>
        (TerminalUnderlineStyle)(((uint)Flags >> 8) & 0x7u);
}

public sealed unsafe class TerminalEngine : IDisposable
{
    static TerminalEngine()
    {
        // Ensure shared assembly NativeLibrary resolver registration (checks MIMPLI_TERMINAL_LIBRARY & AppContext.BaseDirectory).
        SqliteReader.EnsureResolverRegistered();
    }

    private readonly TerminalHandle handle;
    private readonly Native.BytesCallback readBytes;
    private readonly Native.CellCallback readCell;
    private byte[]? reply;
    private string? text;
    private TerminalCell[]? line;

    public TerminalEngine(int columns, int rows, int history)
    {
        handle = Native.Create(columns, rows, history);
        readBytes = ReadBytes;
        readCell = ReadCell;
    }

    public TerminalState State()
    {
        int* values = stackalloc int[9];
        Native.State(handle, values);
        return new(values[0], values[1], values[2], values[3], values[4],
            values[5], (TerminalModes)values[6], values[7], values[8]);
    }

    public TerminalExtendedState ExtendedState()
    {
        int* values = stackalloc int[6];
        Native.ExtendedState(handle, values);
        return new(
            (KittyKeyboardFlags)values[0],
            values[1],
            (TerminalCursorShape)values[2],
            values[3] != 0,
            values[4]);
    }

    public void Resize(int columns, int rows) => Native.Resize(handle, columns, rows);

    public void SetCellPixels(int width, int height) => Native.SetCellPixels(handle, width, height);

    public byte[]? SetTheme(uint foregroundRgb, uint backgroundRgb, uint cursorRgb)
    {
        reply = null;
        Native.SetTheme(handle, foregroundRgb, backgroundRgb, cursorRgb, readBytes, 1);
        return reply;
    }

    public void ResetInputModes() => Native.ResetInputModes(handle);

    public byte[]? Feed(ReadOnlySpan<byte> data)
    {
        reply = null;
        fixed (byte* bytes = data)
            Native.Feed(handle, bytes, data.Length, readBytes, 1);
        return reply;
    }

    public string? PopClipboard()
    {
        text = null;
        return Native.PopEvent(handle, 0, readBytes, 0) != 0 ? text : null;
    }

    public string? PopChatable()
    {
        text = null;
        return Native.PopEvent(handle, 1, readBytes, 0) != 0 ? text : null;
    }

    public bool IsWrapped(int row, int scrollback) => Native.IsWrapped(handle, row, scrollback) != 0;

    public TerminalCell[] Row(int row, int scrollback, int columns)
    {
        line = new TerminalCell[columns];
        Native.Row(handle, row, scrollback, readCell, 0);
        var result = line;
        line = null;
        return result;
    }

    public string Metadata(int field)
    {
        text = null;
        Native.Metadata(handle, field, readBytes, 0);
        return text ?? "";
    }

    public string Text(int lines)
    {
        text = null;
        Native.Text(handle, lines, readBytes, 0);
        return text ?? "";
    }

    public string? Link(int row, int column, int scrollback)
    {
        text = null;
        Native.Link(handle, row, column, scrollback, readBytes, 0);
        return text;
    }

    public (string Text, int Offset)? LinkText(int row, int column, int scrollback)
    {
        text = null;
        var offset = Native.LinkText(handle, row, column, scrollback, readBytes, 0);
        return offset >= 0 && text is { } result ? (result, offset) : null;
    }

    private void ReadBytes(nint kind, byte* bytes, int length)
    {
        var span = new ReadOnlySpan<byte>(bytes, length);
        if (kind == 1) reply = span.ToArray();
        else text = Encoding.UTF8.GetString(span);
    }

    private void ReadCell(nint context, int column, int width, uint foreground, uint background,
        uint flags, byte* bytes, int length)
    {
        if (line is null || (uint)column >= (uint)line.Length) return;
        var glyph = length == 0 ? "" : Encoding.UTF8.GetString(bytes, length);
        line[column] = new(width, foreground, background, (CellFlags)flags, glyph);
    }

    public void Dispose() => handle.Dispose();

    private sealed class TerminalHandle() : SafeHandleZeroOrMinusOneIsInvalid(true)
    {
        protected override bool ReleaseHandle()
        {
            Native.Destroy(handle);
            return true;
        }
    }

    private static class Native
    {
        private const string Library = "MimpliTerminalNative";

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        internal delegate void BytesCallback(nint context, byte* data, int length);

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        internal delegate void CellCallback(nint context, int column, int width, uint foreground,
            uint background, uint flags, byte* text, int length);

        [DllImport(Library, EntryPoint = "mimpli_terminal_create", CallingConvention = CallingConvention.Cdecl)]
        internal static extern TerminalHandle Create(int columns, int rows, int history);

        [DllImport(Library, EntryPoint = "mimpli_terminal_destroy", CallingConvention = CallingConvention.Cdecl)]
        internal static extern void Destroy(nint handle);

        [DllImport(Library, EntryPoint = "mimpli_terminal_resize", CallingConvention = CallingConvention.Cdecl)]
        internal static extern void Resize(TerminalHandle handle, int columns, int rows);

        [DllImport(Library, EntryPoint = "mimpli_terminal_set_cell_pixels", CallingConvention = CallingConvention.Cdecl)]
        internal static extern void SetCellPixels(TerminalHandle handle, int width, int height);

        [DllImport(Library, EntryPoint = "mimpli_terminal_set_theme", CallingConvention = CallingConvention.Cdecl)]
        internal static extern void SetTheme(TerminalHandle handle, uint foreground, uint background, uint cursor,
            BytesCallback callback, nint context);

        [DllImport(Library, EntryPoint = "mimpli_terminal_reset_input_modes", CallingConvention = CallingConvention.Cdecl)]
        internal static extern void ResetInputModes(TerminalHandle handle);

        [DllImport(Library, EntryPoint = "mimpli_terminal_feed", CallingConvention = CallingConvention.Cdecl)]
        internal static extern void Feed(TerminalHandle handle, byte* data, int length, BytesCallback callback, nint context);

        [DllImport(Library, EntryPoint = "mimpli_terminal_state", CallingConvention = CallingConvention.Cdecl)]
        internal static extern void State(TerminalHandle handle, int* values);

        [DllImport(Library, EntryPoint = "mimpli_terminal_extended_state", CallingConvention = CallingConvention.Cdecl)]
        internal static extern void ExtendedState(TerminalHandle handle, int* values);

        [DllImport(Library, EntryPoint = "mimpli_terminal_pop_event", CallingConvention = CallingConvention.Cdecl)]
        internal static extern int PopEvent(TerminalHandle handle, int kind, BytesCallback callback, nint context);

        [DllImport(Library, EntryPoint = "mimpli_terminal_is_wrapped", CallingConvention = CallingConvention.Cdecl)]
        internal static extern int IsWrapped(TerminalHandle handle, int row, int scrollback);

        [DllImport(Library, EntryPoint = "mimpli_terminal_row", CallingConvention = CallingConvention.Cdecl)]
        internal static extern void Row(TerminalHandle handle, int row, int scrollback, CellCallback callback, nint context);

        [DllImport(Library, EntryPoint = "mimpli_terminal_metadata", CallingConvention = CallingConvention.Cdecl)]
        internal static extern void Metadata(TerminalHandle handle, int field, BytesCallback callback, nint context);

        [DllImport(Library, EntryPoint = "mimpli_terminal_text", CallingConvention = CallingConvention.Cdecl)]
        internal static extern void Text(TerminalHandle handle, int lines, BytesCallback callback, nint context);

        [DllImport(Library, EntryPoint = "mimpli_terminal_link", CallingConvention = CallingConvention.Cdecl)]
        internal static extern void Link(TerminalHandle handle, int row, int column, int scrollback,
            BytesCallback callback, nint context);

        [DllImport(Library, EntryPoint = "mimpli_terminal_link_text", CallingConvention = CallingConvention.Cdecl)]
        internal static extern int LinkText(TerminalHandle handle, int row, int column, int scrollback,
            BytesCallback callback, nint context);
    }
}
