using System.IO;
using Termiable.Core.Chatable;
using Termiable.Core.Execution;

namespace Termiable.Core.Cto;

/// <summary>The conversation with CTO and the ones put away before it, kept apart from those of the project tabs.</summary>
public sealed class CtoConversations(ChatableStore store, CtoState cto)
{
    private const int TitleLength = 70;

    private readonly ExecutionLocation archive = new(HostKind.Local, Path.Combine(store.HistoryRootDirectory, "CTO"));

    /// <summary>The earlier conversations, latest first, without the one on screen.</summary>
    public IReadOnlyList<ChatableArchivedConversation> Earlier(ChatableTranscriptDocument current) =>
        store.LoadHistory(archive).Where(conversation => conversation.Id != current.ThreadId).ToArray();

    public ChatableTranscriptDocument StartNew(ChatableTranscriptDocument current)
    {
        PutAway(current);
        cto.ConversationIds = [];
        cto.ConversationDistributions = [];
        return Show(new ChatableTranscriptDocument());
    }

    /// <summary>Goes back to a conversation, with the agent that held it.</summary>
    public ChatableTranscriptDocument Resume(ChatableArchivedConversation earlier, ChatableTranscriptDocument current)
    {
        PutAway(current);
        cto.AgentKind = earlier.Agent;
        cto.ConversationIds = new Dictionary<string, string>(earlier.ConversationIds, StringComparer.Ordinal);
        cto.ConversationDistributions = new Dictionary<string, string>(earlier.ConversationDistributions ?? [], StringComparer.Ordinal);
        return Show(new ChatableTranscriptDocument { ThreadId = earlier.Id, Messages = [.. earlier.Messages] });
    }

    private ChatableTranscriptDocument Show(ChatableTranscriptDocument transcript)
    {
        store.SaveTranscript(cto.TabId, transcript);
        return transcript;
    }

    private void PutAway(ChatableTranscriptDocument transcript)
    {
        if (transcript.Messages.FirstOrDefault(static message => message.Role == ChatableMessageRole.User) is not { } first)
            return;
        var title = string.Join(' ', first.Text.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
        store.ArchiveConversation(archive, new ChatableArchivedConversation
        {
            Id = transcript.ThreadId,
            Directory = cto.OrchestratorLocation.Directory,
            Title = title.Length > TitleLength ? title[..(TitleLength - 1)] + "…" : title,
            Agent = cto.AgentKind,
            ConversationIds = new Dictionary<string, string>(cto.ConversationIds, StringComparer.Ordinal),
            ConversationDistributions = new Dictionary<string, string>(cto.ConversationDistributions, StringComparer.Ordinal),
            // An answer interrupted before its first word says nothing.
            Messages = [.. transcript.Messages.Where(static message => message.Text.Length > 0 || !string.IsNullOrEmpty(message.Error))],
            UpdatedAt = DateTimeOffset.UtcNow
        });
    }
}
