namespace Termiable.Core.Identity;

/// <summary>
/// One place that decides which colour identifies a machine, so the rail, the sidebar,
/// the CTO workers and the agents list always agree.
/// </summary>
public static class MachineColors
{
    // SSH machines take the first palette entries, in connection order. WSL distributions start
    // further in, so the usual "one server, one distribution" setup gets two distinct colours.
    private const int WslOffset = 2;

    public static uint For(
        ThemePalette palette,
        Guid? connectionId,
        string? distribution,
        IReadOnlyList<Guid> connections,
        IReadOnlyList<string> distributions)
    {
        ArgumentNullException.ThrowIfNull(connections);
        ArgumentNullException.ThrowIfNull(distributions);

        if (connectionId is Guid id)
        {
            for (var i = 0; i < connections.Count; i++)
            {
                if (connections[i] == id)
                    return WorkspaceTheme.AccentForMachine(i).Color(palette.IsNight);
            }
            return WorkspaceTheme.AccentForMachine(id).Color(palette.IsNight);
        }

        if (!string.IsNullOrWhiteSpace(distribution))
        {
            var index = 0;
            for (var i = 0; i < distributions.Count; i++)
            {
                if (string.Equals(distributions[i], distribution, StringComparison.OrdinalIgnoreCase))
                {
                    index = i;
                    break;
                }
            }
            return WorkspaceTheme.AccentForMachine(WslOffset + index).Color(palette.IsNight);
        }

        return palette.Spark;
    }

    /// <summary>Opaque mix of two colours: 0 keeps <paramref name="from"/>, 1 gives <paramref name="to"/>.</summary>
    public static uint Blend(uint from, uint to, double amount)
    {
        var t = Math.Clamp(amount, 0.0, 1.0);
        uint Channel(int shift)
        {
            var a = (from >> shift) & 0xFF;
            var b = (to >> shift) & 0xFF;
            return (uint)Math.Round(a + ((double)b - a) * t) << shift;
        }
        return Channel(16) | Channel(8) | Channel(0);
    }
}
