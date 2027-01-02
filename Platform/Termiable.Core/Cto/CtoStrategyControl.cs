using System.Text.Json;
using System.Text.Json.Nodes;
using Termiable.Core.Workspace;

namespace Termiable.Core.Cto;

/// <summary>
/// Shared implementation of <c>mimpli_cto_memory_read</c> and <c>mimpli_cto_memory_update</c>.
/// Used by both Linux and Windows control dispatchers for wire-parity with macOS.
/// </summary>
public static class CtoStrategyControl
{
    /// <summary>Project whose note is read or written. A disabled project is refused, like for workers.</summary>
    public static CtoScopeTarget ResolveTarget(WorkspaceState state, JsonElement args)
    {
        var targets = CtoProjectControl.BuildEnabledTargets(state);
        if (targets.Count == 0)
            throw new InvalidOperationException("Aucun projet n’est activé pour CTO. L’utilisateur peut en activer un dans la barre latérale de CTO.");
        if (Text(args, "target_id") is { } id)
            return targets.FirstOrDefault(target => target.Id == Guid.Parse(id))
                ?? throw new InvalidOperationException($"Ce projet n’est pas activé pour CTO : {id}");
        return targets.Count == 1
            ? targets[0]
            : throw new InvalidOperationException($"Précise le projet avec `target_id`. Projets possibles : {string.Join(", ", targets.Select(static target => target.EffectiveLabel))}");
    }

    /// <summary>Reads or writes the note. Touches the disk only: call it away from the interface thread.</summary>
    public static object Run(string tool, JsonElement args, CtoScopeTarget target, Guid tabId, CtoStrategyMemory memory)
    {
        var section = CtoStrategySections.Parse(Text(args, "section"));
        JsonObject result;
        if (tool == "mimpli_cto_memory_read")
        {
            var note = memory.Read(target);
            var maxChars = args.TryGetProperty("max_chars", out var limit) ? limit.GetInt32() : 4000;
            result = new JsonObject
            {
                ["path"] = note.Path,
                ["exists"] = note.Exists,
                ["sections"] = JsonSerializer.SerializeToNode(note.Sections(section, maxChars))
            };
            if (note.Updated is { } updated) result["updated"] = updated;
        }
        else
        {
            var edited = section ?? throw new InvalidOperationException("Missing section.");
            var (note, changed) = memory.Update(
                target, edited, Text(args, "content") ?? "", Text(args, "mode") == "replace", Text(args, "revision"));
            result = new JsonObject { ["path"] = note.Path, ["section"] = edited.ToWireName(), ["changed"] = changed };
            if (note.Revision(edited) is { } revision) result["revision"] = revision;
            if (changed) result["sync"] = memory.Sync?.IsAvailable == true ? "scheduled" : "unavailable";
        }
        result["tab_id"] = tabId.ToString("D");
        result["target_id"] = target.Id.ToString("D");
        result["project"] = target.EffectiveLabel;
        if (memory.Sync?.LastError is { } error) result["sync_error"] = error;
        return result;
    }

    private static string? Text(JsonElement args, string name) =>
        args.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.String ? value.GetString() : null;
}
