using System.Globalization;
using System.Text;
using Termiable.Core.Execution;

namespace Termiable.Core.Cto;

/// <summary>A project CTO works on, as proposed after <c>@</c>. <c>Machine</c> is null on this computer.</summary>
public sealed record CtoProjectMention(string Name, string Label, string? Machine, ExecutionLocation Location)
{
    public const int Limit = 10;

    /// <summary>What the message keeps: <c>@name</c>, quoted when the name holds a space.</summary>
    public string Token => Name.Any(char.IsWhiteSpace) ? $"@\"{Name}\"" : $"@{Name}";

    public static CtoProjectMention For(CtoScopeTarget target)
    {
        var known = target.HostKind == HostKind.Wsl ? target.Distribution : target.MachineName;
        var machine = target.HostKind == HostKind.Local
            ? null
            : string.IsNullOrWhiteSpace(known) ? "Distant" : known.Trim();
        var label = target.EffectiveLabel;
        var name = machine is not null && label.StartsWith(machine + ":", StringComparison.Ordinal) && label.Length > machine.Length + 1
            ? label[(machine.Length + 1)..]
            : label;
        return new CtoProjectMention(name, label, machine, target.Location);
    }

    /// <summary>The projects that answer to <paramref name="query"/>, closest name first, whatever its case and accents.</summary>
    public static IReadOnlyList<CtoProjectMention> Filter(IEnumerable<CtoProjectMention> projects, string? query, int limit = Limit)
    {
        var wanted = Plain(query);
        if (wanted.Length == 0)
            return projects.Take(limit).ToArray();
        return projects
            .Select(project => (Project: project, Rank: RankOf(project, wanted)))
            .Where(static entry => entry.Rank is not null)
            .OrderBy(static entry => entry.Rank)
            .ThenBy(static entry => entry.Project.Name.Length)
            .ThenBy(static entry => entry.Project.Name, StringComparer.CurrentCultureIgnoreCase)
            .Take(limit)
            .Select(static entry => entry.Project)
            .ToArray();
    }

    private static int? RankOf(CtoProjectMention project, string wanted)
    {
        var name = Plain(project.Name);
        if (name == wanted) return 0;
        if (name.StartsWith(wanted, StringComparison.Ordinal)) return 1;
        if (name.Contains(wanted, StringComparison.Ordinal)) return 2;
        string[] places = [Plain(project.Label), Plain(project.Machine)];
        if (places.Any(place => place.StartsWith(wanted, StringComparison.Ordinal))) return 3;
        return places.Append(Plain(project.Location.Directory)).Any(place => place.Contains(wanted, StringComparison.Ordinal)) ? 4 : null;
    }

    private static string Plain(string? text) => string.Concat((text ?? "").Trim()
        .Normalize(NormalizationForm.FormD)
        .Where(static ch => CharUnicodeInfo.GetUnicodeCategory(ch) != UnicodeCategory.NonSpacingMark))
        .Normalize(NormalizationForm.FormC)
        .ToLowerInvariant();
}
