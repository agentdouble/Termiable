using System.Globalization;

namespace Termiable.Core.Cto;

public enum CtoContextGaugeLevel
{
    Normal,
    /// <summary>More than 75 % of the effective threshold.</summary>
    Warning,
    /// <summary>More than 90 % of the effective threshold.</summary>
    Critical
}

/// <summary>
/// What the CTO header shows about the active thread's context, built from the very evaluation that triggers
/// auto-compaction. Mirrors <c>Sources/ChatableModule/CTOContextGauge.swift</c>.
/// </summary>
public sealed record CtoContextGauge
{
    /// <summary><c>null</c> until the agent has reported a context load for this thread.</summary>
    public int? Tokens { get; }
    /// <summary>Effective trigger; <c>null</c> when auto-compaction is disabled.</summary>
    public int? Threshold { get; }
    public int ConfiguredThreshold { get; }
    public int? ContextWindow { get; }

    public CtoContextGauge(CtoCompactionEvaluation evaluation, int configuredThreshold)
    {
        Tokens = evaluation.ContextTokens > 0 ? evaluation.ContextTokens : null;
        Threshold = evaluation.EffectiveThreshold;
        ConfiguredThreshold = CtoContextCompaction.NormalizedThreshold(configuredThreshold);
        ContextWindow = evaluation.ContextWindow;
    }

    /// <summary><c>64k / 170k</c>, <c>– / 170k</c> before the first measure, <c>64k</c> when disabled.</summary>
    public string? Text =>
        Threshold is { } threshold
            ? $"{(Tokens is { } used ? ShortCount(used) : "–")} / {ShortCount(threshold)}"
            : Tokens is { } tokens ? ShortCount(tokens) : null;

    public double? Ratio => Tokens is { } tokens && Threshold is { } threshold ? tokens / (double)threshold : null;

    public CtoContextGaugeLevel Level => Ratio switch
    {
        > 0.9 => CtoContextGaugeLevel.Critical,
        > 0.75 => CtoContextGaugeLevel.Warning,
        _ => CtoContextGaugeLevel.Normal
    };

    /// <summary>Exact figures, for the tooltip and the menu.</summary>
    public IReadOnlyList<string> Details
    {
        get
        {
            var load = Tokens is { } tokens ? $"Contexte : {ExactCount(tokens)} tokens" : "Contexte : pas encore mesuré";
            if (Threshold is not { } threshold)
                return [load, "Compaction automatique désactivée"];
            var trigger = $"Compaction à {ExactCount(threshold)} tokens";
            if (threshold < ConfiguredThreshold && ContextWindow is { } window)
            {
                var percent = (int)Math.Round(CtoContextCompaction.ContextWindowSafetyRatio * 100);
                trigger += $" ({percent} % de {ShortCount(window)})";
            }
            return [load, trigger];
        }
    }

    /// <summary>Rounds down, so the gauge never reads as full before the compaction actually triggers.</summary>
    public static string ShortCount(int count)
    {
        if (count < 1_000) return count.ToString(CultureInfo.InvariantCulture);
        if (count < 1_000_000) return string.Create(CultureInfo.InvariantCulture, $"{count / 1_000}k");
        var tenths = count / 100_000;
        return tenths % 10 == 0
            ? string.Create(CultureInfo.InvariantCulture, $"{tenths / 10}M")
            : string.Create(CultureInfo.InvariantCulture, $"{tenths / 10}.{tenths % 10}M");
    }

    /// <summary>Digits grouped by a narrow no-break space, whatever the system locale.</summary>
    public static string ExactCount(int count)
    {
        var format = (NumberFormatInfo)CultureInfo.InvariantCulture.NumberFormat.Clone();
        format.NumberGroupSeparator = "\u202F";
        return count.ToString("N0", format);
    }
}
