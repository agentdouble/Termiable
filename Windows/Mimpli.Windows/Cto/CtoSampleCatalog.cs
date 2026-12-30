using Termiable.Core.Chatable;
using Termiable.Core.Cto;

namespace Mimpli.Windows.Cto;

/// <summary>Fixed model lists for the previews and self-tests, which must not depend on the accounts of the PC.</summary>
internal static class CtoSampleCatalog
{
    private static readonly string[] Efforts = ["low", "medium", "high", "xhigh", "max", "ultra"];

    internal static CtoAgentCatalog Create() => new(static (agent, _, _) => Task.FromResult(Snapshots[agent]));

    internal static IReadOnlyDictionary<ChatableAgentKind, ChatableAgentConfigSnapshot> Snapshots { get; } =
        CtoAgentChoices.Agents.ToDictionary(static agent => agent, Snapshot);

    private static ChatableAgentConfigSnapshot Snapshot(ChatableAgentKind agent)
    {
        var efforts = ChatableAgentConfig.DefaultEfforts(agent);
        return agent switch
        {
            ChatableAgentKind.Agy => new(agent, "Gemini Neon (XHigh)", "xhigh", ChatableAgentConfig.ParseAgyModelsOutput(
                string.Join('\n',
                    from family in new[] { ("gemini-4-neon", "Gemini Neon"), ("gemini-4-carbon", "Gemini Carbon"), ("claude-opus-5-5", "Claude Opus 5.5") }
                    from level in new[] { "Low", "Medium", "High", "XHigh" }
                    select $"{family.Item1}-{level.ToLowerInvariant()}\t{family.Item2} ({level})")), efforts),
            ChatableAgentKind.Claude => new(agent, null, null,
                [new("opus", "Opus"), new("sonnet", "Sonnet"), new("haiku", "Haiku")], efforts),
            _ => new(agent, "gpt-6.2-sol", "high",
                [new("gpt-6.3-astra", "GPT-6.3-Astra", Efforts), new("gpt-6.2-sol", "GPT-6.2-Sol", Efforts), new("gpt-6.1-terra", "GPT-6.1 Terra", Efforts), new("gpt-6-luna", "GPT-6-Luna", Efforts[..5])], efforts)
        };
    }
}
