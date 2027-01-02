using System.Text;
using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Xunit;
using static Termiable.Core.Chatable.ChatableAgentKind;

namespace Termiable.Core.Tests;

/// <summary>Same rules as <c>ClaudeModelCatalogTests.swift</c>.</summary>
public sealed class ClaudeModelCatalogTests : IDisposable
{
    private const string Catalog = """
        {"version":"2","catalog":{"surface":"cc","config":{"id":"cc","models":[
          {"id":"claude-opus-5-6","name":"Opus 5.6","section":"main","thinking":{"type":"effort","effort_options":[{"id":"low"},{"id":"medium"},{"id":"high"},{"id":"xhigh"},{"id":"max"}]}},
          {"id":"claude-opus-4-6","name":"Opus 4.6","section":"overflow","thinking":{"type":"effort","effort_options":[{"id":"low"},{"id":"medium"},{"id":"high"},{"id":"max"}]}},
          {"id":"claude-haiku-4-5-20251001","name":"Haiku 4.5","section":"overflow","thinking":{"type":"none"}},
          {"id":"claude-sonnet-4-6","name":"Sonnet 4.6","section":"deprecated","disabled":true},
          {"id":"claude-locked-1","name":"Locked","section":"main","disabled":true}
        ]}}}
        """;

    private static readonly string[] ExactIds =
        ["claude-opus-5-6", "claude-opus-4-6", "claude-haiku-4-5-20251001", "claude-sonnet-4-6"];

    private readonly string home = Directory.CreateTempSubdirectory("claude-catalog-").FullName;

    public void Dispose() => Directory.Delete(home, recursive: true);

    private void Write(string name, string text, int ageInSeconds = 0)
    {
        var folder = Directory.CreateDirectory(Path.Combine(home, ".claude", "cache", "model-catalog")).FullName;
        var path = Path.Combine(folder, name);
        File.WriteAllText(path, text);
        File.SetLastWriteTimeUtc(path, DateTime.UtcNow.AddSeconds(-ageInSeconds));
    }

    private ChatableAgentConfigSnapshot Load() => ChatableAgentConfig.LoadLocalQuick(Claude, home);

    [Fact]
    public void CatalogListsExactModelsWithTheirEfforts()
    {
        var models = ClaudeModelCatalog.Parse(Encoding.UTF8.GetBytes(Catalog));
        Assert.Equal(ExactIds, models.Select(static model => model.Id));
        Assert.Equal(["Opus 5.6", "Opus 4.6", "Haiku 4.5", "Sonnet 4.6 (obsolète)"], models.Select(static model => model.Label));
        Assert.Equal(["low", "medium", "high", "max"], models[1].Efforts!);
        Assert.Empty(models[2].Efforts!);
        Assert.Null(models[3].Efforts);
        Assert.Empty(ClaudeModelCatalog.Parse("[]"u8.ToArray()));
    }

    [Fact]
    public void AliasesComeFirstThenTheNewestClaudeCodeCatalog()
    {
        var other = Catalog.Replace("claude-opus-5-6", "claude-ancien");
        Write("a-cc.json", other, ageInSeconds: 3600);
        Write("b-cc.json", Catalog, ageInSeconds: 60);
        Write("b-cc.badges.json", "{}");
        Write("b-ccd.json", other);
        Assert.Equal(["opus", "sonnet", "haiku", "fable", .. ExactIds], Load().AvailableModels.Select(static model => model.Id));
    }

    [Fact]
    public void KnownModelsStandInWithoutACatalog() =>
        Assert.Equal(
            ClaudeModelCatalog.Aliases.Concat(ClaudeModelCatalog.BuiltIn).Select(static model => model.Id),
            Load().AvailableModels.Select(static model => model.Id));

    [Fact]
    public void AnExactModelKeepsOnlyTheEffortsItAccepts()
    {
        Write("a-cc.json", Catalog);
        var snapshots = new Dictionary<ChatableAgentKind, ChatableAgentConfigSnapshot> { [Claude] = Load() };

        Assert.Equal(new CtoWorkerLaunch(Claude, "claude-opus-4-6", "max"), CtoAgentChoices.Validate(Claude, "claude-opus-4-6", "max", snapshots));
        Assert.Null(CtoAgentChoices.Validate(Claude, "claude-opus-4-6", "xhigh", snapshots).Effort);
        Assert.Null(CtoAgentChoices.Validate(Claude, "claude-haiku-4-5-20251001", "low", snapshots).Effort);
        Assert.Equal(new CtoWorkerLaunch(Claude, "claude-demain-9", "high"), CtoAgentChoices.Validate(Claude, "claude-demain-9", "high", snapshots));

        var settings = new CtoWorkerSettings { IsDynamic = true };
        settings.SetProfile(CtoTaskComplexity.Simple, Claude, "claude-demain-9", "high", Claude, snapshots);
        var simple = settings.ResolveProfiles(Claude, snapshots)[0];
        Assert.Equal(("claude-demain-9", "high"), (simple.Model, simple.Effort));
    }

    [Theory]
    [InlineData("  claude-demain-9 \n", "claude-demain-9")]
    [InlineData("claude-opus-5-6[1m]", "claude-opus-5-6[1m]")]
    [InlineData("-p", null)]
    [InlineData("deux mots", null)]
    [InlineData("a;b", null)]
    [InlineData("", null)]
    public void ATypedIdentifierNeverBecomesAnOption(string typed, string? expected) =>
        Assert.Equal(expected, ClaudeModelCatalog.Identifier(typed));
}
