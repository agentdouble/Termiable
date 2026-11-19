using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace Mimpli.Windows.Terminal;

[Flags]
internal enum TerminalModes
{
    CursorVisible = 1, ApplicationCursor = 2, BracketedPaste = 4,
    SgrMouse = 8, AlternateScroll = 16, AlternateScreen = 32
}

internal readonly record struct TerminalState(int Columns, int Rows, int CursorColumn, int CursorRow,
    int History, int MouseTracking, TerminalModes Modes, int FirstDamage, int LastDamage);

[Flags]
internal enum CellFlags : uint { Bold = 1, Dim = 2, Inverse = 4, Underline = 8 }

internal readonly record struct TerminalCell(int Width, uint Foreground, uint Background, CellFlags Flags, string? Text);

internal sealed unsafe class TerminalEngine : IDisposable
{
    private readonly TerminalHandle handle;
    private readonly Native.BytesCallback readBytes;
    private readonly Native.CellCallback readCell;
    private byte[]? reply;
    private string? text;
    private TerminalCell[]? line;

    internal TerminalEngine(int columns, int rows, int history)
    {
        handle = Native.Create(columns, rows, history);
        readBytes = ReadBytes;
        readCell = ReadCell;
    }

    internal TerminalState State()
    {
        int* values = stackalloc int[9];
        Native.State(handle, values);
        return new(values[0], values[1], values[2], values[3], values[4],
            values[5], (TerminalModes)values[6], values[7], values[8]);
    }

    internal void Resize(int columns, int rows) => Native.Resize(handle, columns, rows);

    internal byte[]? Feed(ReadOnlySpan<byte> data)
    {
        reply = null;
        fixed (byte* bytes = data)
            Native.Feed(handle, bytes, data.Length, readBytes, 1);
        return reply;
    }

    internal TerminalCell[] Row(int row, int scrollback, int columns)
    {
        line = new TerminalCell[columns];
        Native.Row(handle, row, scrollback, readCell, 0);
        var result = line;
        line = null;
        return result;
    }

    internal string Metadata(int field)
    {
        text = null;
        Native.Metadata(handle, field, readBytes, 0);
        return text ?? "";
    }

    internal string Text(int lines)
    {
        text = null;
        Native.Text(handle, lines, readBytes, 0);
        return text ?? "";
    }

    internal string? Link(int row, int column, int scrollback)
    {
        text = null;
        Native.Link(handle, row, column, scrollback, readBytes, 0);
        return text;
    }

    internal (string Text, int Offset)? LinkText(int row, int column, int scrollback)
    {
        text = null;
        var offset = Native.LinkText(handle, row, column, scrollback, readBytes, 0);
        return offset >= 0 && text is { } line ? (line, offset) : null;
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

        [DllImport(Library, EntryPoint = "mimpli_terminal_feed", CallingConvention = CallingConvention.Cdecl)]
        internal static extern void Feed(TerminalHandle handle, byte* data, int length, BytesCallback callback, nint context);

        [DllImport(Library, EntryPoint = "mimpli_terminal_state", CallingConvention = CallingConvention.Cdecl)]
        internal static extern void State(TerminalHandle handle, int* values);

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
