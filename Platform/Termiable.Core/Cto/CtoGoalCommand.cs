namespace Termiable.Core.Cto;

/// <summary>
/// Reads <c>/goal</c> at the head of a message; every other message is left alone.
/// Mirrors <c>Sources/ChatableModule/CTOGoalMode.swift</c>.
/// </summary>
public readonly record struct CtoGoalCommand(bool IsGoal, string Body)
{
    private const string Head = "/goal";
    private const string CurrentGoal = "Applique le mode Goal à l’objectif courant.";

    /// <summary>What CTO is asked: the objective, or the one already under way.</summary>
    public string Request => IsGoal && Body.Length == 0 ? CurrentGoal : Body;

    public static CtoGoalCommand Parse(string? message)
    {
        var text = (message ?? "").Trim();
        if (!text.StartsWith(Head, StringComparison.OrdinalIgnoreCase))
            return new CtoGoalCommand(false, text);
        var rest = text[Head.Length..];
        return rest.Length == 0 || char.IsWhiteSpace(rest[0])
            ? new CtoGoalCommand(true, rest.Trim())
            : new CtoGoalCommand(false, text);
    }
}
