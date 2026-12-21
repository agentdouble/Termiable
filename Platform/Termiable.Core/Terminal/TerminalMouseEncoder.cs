using System.Text;

namespace Termiable.Core.Terminal;

public static class TerminalMouseEncoder
{
    public static byte[]? EncodeMouseEvent(
        int mouseTrackingMode,
        bool sgrMouse,
        int buttonCode,
        int columnZeroBased,
        int rowZeroBased,
        bool release,
        bool motion,
        TerminalKeyModifiers modifiers)
    {
        if (mouseTrackingMode == 0) return null;
        if (motion)
        {
            if (mouseTrackingMode == 1000) return null;
            if (mouseTrackingMode == 1002 && buttonCode == 3) return null;
        }

        var cb = buttonCode + (motion ? 32 : 0)
            + (modifiers.HasFlag(TerminalKeyModifiers.Shift) ? 4 : 0)
            + (modifiers.HasFlag(TerminalKeyModifiers.Alt) ? 8 : 0)
            + (modifiers.HasFlag(TerminalKeyModifiers.Control) ? 16 : 0);

        var cx = Math.Clamp(columnZeroBased + 1, 1, 2048);
        var cy = Math.Clamp(rowZeroBased + 1, 1, 2048);

        if (sgrMouse)
        {
            var final = release ? 'm' : 'M';
            return Encoding.ASCII.GetBytes($"\u001b[<{cb};{cx};{cy}{final}");
        }

        if (cx > 223 || cy > 223) return null;
        var encodedButton = release ? 3 + (cb & 0x1C) : cb;
        return [0x1b, (byte)'[', (byte)'M', (byte)(32 + encodedButton), (byte)(32 + cx), (byte)(32 + cy)];
    }

    public static byte[]? EncodeWheel(
        int stepsUpOrDown,
        TerminalState state,
        int columnZeroBased,
        int rowZeroBased,
        TerminalKeyModifiers modifiers)
    {
        if (stepsUpOrDown == 0) return null;
        var count = Math.Min(Math.Abs(stepsUpOrDown), 64);
        var up = stepsUpOrDown > 0;

        if (state.MouseTracking != 0)
        {
            using var buffer = new System.IO.MemoryStream();
            var button = up ? 64 : 65;
            for (var i = 0; i < count; i++)
            {
                var pkt = EncodeMouseEvent(state.MouseTracking, state.Modes.HasFlag(TerminalModes.SgrMouse),
                    button, columnZeroBased, rowZeroBased, release: false, motion: false, modifiers);
                if (pkt is not null) buffer.Write(pkt);
            }
            return buffer.Length > 0 ? buffer.ToArray() : null;
        }

        if (state.Modes.HasFlag(TerminalModes.AlternateScreen) && state.Modes.HasFlag(TerminalModes.AlternateScroll))
        {
            var arrow = state.Modes.HasFlag(TerminalModes.ApplicationCursor)
                ? (up ? "\u001bOA" : "\u001bOB")
                : (up ? "\u001b[A" : "\u001b[B");
            var sb = new StringBuilder(arrow.Length * count);
            for (var i = 0; i < count; i++) sb.Append(arrow);
            return Encoding.ASCII.GetBytes(sb.ToString());
        }

        return null;
    }
}
