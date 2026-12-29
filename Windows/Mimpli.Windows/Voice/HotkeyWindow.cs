using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Interop;
using Termiable.Core.Voice;

namespace Mimpli.Windows.Voice;

/// <summary>
/// Receives shortcuts from any application. Windows only reports the combinations registered here:
/// nothing else that is typed elsewhere reaches Termiable.
/// </summary>
internal sealed class HotkeyWindow : IDisposable
{
    private const int HotkeyMessage = 0x0312;
    private const uint NoRepeat = 0x4000;
    /// <summary>A session without a desktop, such as SSH: nobody types there, so nobody owns the shortcut.</summary>
    private const int NoDesktop = 1459;
    private static readonly nint MessageOnly = -3;

    private readonly HwndSource source;
    private readonly Dictionary<int, Action> actions = [];

    internal HotkeyWindow()
    {
        source = new HwndSource(new HwndSourceParameters("Termiable shortcuts") { ParentWindow = MessageOnly, WindowStyle = 0 });
        source.AddHook(Receive);
    }

    /// <summary>False when Windows or another application already owns the combination.</summary>
    internal bool Register(int id, GlobalShortcut shortcut, Action pressed)
    {
        Unregister(id);
        if (!RegisterHotKey(source.Handle, id, (uint)shortcut.Modifiers | NoRepeat, (uint)shortcut.Key) &&
            Marshal.GetLastWin32Error() != NoDesktop)
        {
            return false;
        }
        actions[id] = pressed;
        return true;
    }

    internal void Unregister(int id)
    {
        if (actions.Remove(id))
            _ = UnregisterHotKey(source.Handle, id);
    }

    /// <summary>Goes through the same message as Windows does. For the self-tests.</summary>
    internal void SimulatePress(int id) => _ = PostMessage(source.Handle, HotkeyMessage, id, 0);

    private nint Receive(nint window, int message, nint id, nint data, ref bool handled)
    {
        if (message == HotkeyMessage && actions.TryGetValue((int)id, out var pressed))
        {
            handled = true;
            pressed();
        }
        return 0;
    }

    public void Dispose()
    {
        foreach (var id in actions.Keys.ToArray())
            Unregister(id);
        source.Dispose();
    }

    internal static bool IsDown(int key) => (GetAsyncKeyState(key) & 0x8000) != 0;

    /// <summary>The key and its modifiers are all still held.</summary>
    internal static bool IsHeld(GlobalShortcut shortcut) =>
        IsDown(shortcut.Key) &&
        (!shortcut.Modifiers.HasFlag(ShortcutModifiers.Control) || IsDown(0x11)) &&
        (!shortcut.Modifiers.HasFlag(ShortcutModifiers.Alt) || IsDown(0x12)) &&
        (!shortcut.Modifiers.HasFlag(ShortcutModifiers.Shift) || IsDown(0x10)) &&
        (!shortcut.Modifiers.HasFlag(ShortcutModifiers.Windows) || IsDown(0x5B) || IsDown(0x5C));

    /// <summary>What the key prints on this keyboard, or null.</summary>
    internal static string? Character(int key)
    {
        var character = (char)(MapVirtualKey((uint)key, 2) & 0x7FFF);
        return character > ' ' ? char.ToUpperInvariant(character).ToString() : null;
    }

    /// <summary>
    /// The character Ctrl+Alt writes with this key, or null: Ctrl+Alt is AltGr, so a shortcut on
    /// Ctrl+Alt+E would take « € » away from a French keyboard.
    /// </summary>
    internal static string? AltGrCharacter(GlobalShortcut shortcut)
    {
        const ShortcutModifiers altGr = ShortcutModifiers.Control | ShortcutModifiers.Alt;
        if ((shortcut.Modifiers & altGr) != altGr || shortcut.Modifiers.HasFlag(ShortcutModifiers.Windows))
            return null;
        var keys = new byte[256];
        keys[0x11] = keys[0x12] = 0x80;
        if (shortcut.Modifiers.HasFlag(ShortcutModifiers.Shift))
            keys[0x10] = 0x80;
        var text = new StringBuilder(8);
        // 4: leaves alone a dead key that waits for its letter.
        var length = ToUnicode((uint)shortcut.Key, MapVirtualKey((uint)shortcut.Key, 0), keys, text, text.Capacity, 4);
        return length != 0 && text.Length > 0 && !char.IsWhiteSpace(text[0]) && !char.IsControl(text[0]) ? text[0].ToString() : null;
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool RegisterHotKey(nint window, int id, uint modifiers, uint key);

    [DllImport("user32.dll", SetLastError = true)]
    private static extern bool UnregisterHotKey(nint window, int id);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern bool PostMessage(nint window, int message, nint first, nint second);

    [DllImport("user32.dll")]
    private static extern short GetAsyncKeyState(int key);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern uint MapVirtualKey(uint code, uint kind);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int ToUnicode(uint key, uint scan, byte[] keys, StringBuilder text, int capacity, uint flags);
}
