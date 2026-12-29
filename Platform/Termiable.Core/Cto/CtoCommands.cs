using System.Text;
using Termiable.Core.Chatable;

namespace Termiable.Core.Cto;

/// <summary>
/// The <c>@project</c> and <c>/command</c> completions of the CTO composer, and what the commands ask for.
/// Mirrors <c>Sources/ChatableModule/ChatableAutocomplete.swift</c>.
/// </summary>
public static class CtoCommands
{
    public const int Limit = 10;

    public static IReadOnlyList<ChatableSlashCommand> BuiltIn { get; } =
    [
        new("/goal", "Poursuivre jusqu’à validation complète des critères", "target", ChatableSlashActionKind.Goal),
        new("/compact", "Résumer et compacter le contexte", "", ChatableSlashActionKind.Compact),
        new("/plan", "Demander un plan avant d’implémenter", "", ChatableSlashActionKind.Plan),
        new("/new", "Nouvelle discussion", "", ChatableSlashActionKind.NewConversation),
        new("/clear", "Effacer et recommencer", "", ChatableSlashActionKind.NewConversation),
        new("/history", "Reprendre une conversation précédente", "", ChatableSlashActionKind.OpenHistory),
        new("/model", "Changer de modèle", "", ChatableSlashActionKind.OpenModelPicker),
        new("/effort", "Changer l’effort de raisonnement", "", ChatableSlashActionKind.OpenEffortPicker),
        new("/terminal", "Reprendre dans un terminal", "", ChatableSlashActionKind.OpenTerminal),
        new("/help", "Afficher les commandes", "", ChatableSlashActionKind.Help)
    ];

    /// <summary>The commands of CTO, then the skills found where it runs.</summary>
    public static IReadOnlyList<ChatableSlashCommand> With(IEnumerable<ChatableSlashCommand> discovered)
    {
        var taken = BuiltIn.Select(static command => command.Command).ToHashSet(StringComparer.OrdinalIgnoreCase);
        return
        [
            .. BuiltIn,
            .. discovered.Where(command => command.Action == ChatableSlashActionKind.Skill && taken.Add(command.Command))
        ];
    }

    /// <summary>True when the command acts on the window at once, instead of shaping the message.</summary>
    public static bool IsImmediate(ChatableSlashActionKind action) => action
        is ChatableSlashActionKind.NewConversation
        or ChatableSlashActionKind.OpenHistory
        or ChatableSlashActionKind.OpenModelPicker
        or ChatableSlashActionKind.OpenEffortPicker
        or ChatableSlashActionKind.OpenTerminal
        or ChatableSlashActionKind.Help;

    /// <summary>The immediate command a message consists of, typed by hand.</summary>
    public static ChatableSlashCommand? ImmediateIn(string message) => BuiltIn.FirstOrDefault(command =>
        IsImmediate(command.Action) && command.Command.Equals(message.Trim(), StringComparison.OrdinalIgnoreCase));

    /// <summary>
    /// The word being typed before the caret, when it starts with <c>/</c> or holds a mention.
    /// An address (<c>a@b</c>), <c>@@</c> and a path (<c>/home/dev</c>) are not completions.
    /// </summary>
    public static ChatableAutocompleteTrigger? Detect(string text, int caret)
    {
        caret = Math.Clamp(caret, 0, text.Length);
        var start = caret;
        while (start > 0 && !char.IsWhiteSpace(text[start - 1]))
            start--;
        var word = text[start..caret];
        if (word.Length == 0)
            return null;
        if (word[0] == '/' && !word.AsSpan(1).Contains('/'))
            return new ChatableAutocompleteTrigger(ChatableTriggerKind.Slash, word[1..], start, word.Length);

        var at = word.LastIndexOf('@');
        if (at < 0 || at > 0 && (word[at - 1] is '_' or '@' || !char.IsPunctuation(word[at - 1])))
            return null;
        return new ChatableAutocompleteTrigger(ChatableTriggerKind.Project, word[(at + 1)..], start + at, word.Length - at);
    }

    /// <summary>
    /// The commands proposed for <paramref name="trigger"/>. After other words, only names that start with what is typed:
    /// Enter must still send a sentence that mentions <c>/etc</c>.
    /// </summary>
    public static IReadOnlyList<ChatableSlashCommand> Filter(
        IReadOnlyList<ChatableSlashCommand> commands, ChatableAutocompleteTrigger trigger, string text) =>
        text.AsSpan(0, trigger.StartOffset).IsWhiteSpace()
            ? ChatableAutocomplete.FilterSlashCommands(commands, trigger.Query, Limit)
            : commands.Where(command => command.Command.AsSpan(1).StartsWith(trigger.Query, StringComparison.OrdinalIgnoreCase)).Take(Limit).ToArray();

    /// <summary>Replaces the word being typed by <paramref name="token"/> and one space.</summary>
    public static (string Text, int Caret) Insert(string text, ChatableAutocompleteTrigger trigger, string token)
    {
        var after = text[(trigger.StartOffset + trigger.Length)..];
        var before = text[..trigger.StartOffset] + token + " ";
        return (before + (after.StartsWith(' ') ? after[1..] : after), before.Length);
    }

    /// <summary>Takes the word being typed out of the message.</summary>
    public static (string Text, int Caret) Remove(string text, ChatableAutocompleteTrigger trigger)
    {
        var before = text[..trigger.StartOffset].TrimEnd(' ');
        var after = text[(trigger.StartOffset + trigger.Length)..].TrimStart(' ');
        if (before.Length > 0 && after.Length > 0 && !char.IsWhiteSpace(before[^1]) && !char.IsWhiteSpace(after[0]))
            before += " ";
        return (before + after, before.Length);
    }

    /// <summary>Puts a command that shapes the message where it takes effect: at its head.</summary>
    public static (string Text, int Caret) Prefix(string text, ChatableAutocompleteTrigger trigger, string command)
    {
        var (rest, caret) = Remove(text, trigger);
        return ($"{command} {rest}", command.Length + 1 + caret);
    }

    /// <summary>What the agent is asked for a message that starts with a command.</summary>
    public static string Expand(CtoGoalCommand goal, IReadOnlyList<ChatableSlashCommand> commands) =>
        ChatableAutocomplete.ExpandSlashPrompt(goal.Request, commands, isRemoteSsh: false);

    /// <summary>The answer to <c>/help</c>.</summary>
    public static string Help()
    {
        var help = new StringBuilder("**Commandes de CTO**\n\n| Commande | Effet |\n| --- | --- |\n");
        foreach (var command in BuiltIn)
            help.Append("| `").Append(command.Command).Append("` | ").Append(command.Subtitle).Append(" |\n");
        return help.Append("| `@projet` | Mentionner un projet activé |\n\nLes skills installés s’utilisent aussi avec `/` suivi de leur nom.").ToString();
    }
}
