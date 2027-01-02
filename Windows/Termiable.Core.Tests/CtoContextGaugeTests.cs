using Termiable.Core.Chatable;
using Termiable.Core.Cto;
using Xunit;

namespace Termiable.Core.Tests;

public class CtoContextGaugeTests
{
    private static CtoContextGauge Gauge(
        int tokens, ChatableAgentKind agent = ChatableAgentKind.Claude, int configured = 200_000)
    {
        var usage = tokens > 0 ? new ChatableUsageSummary(inputTokens: tokens, outputTokens: 900) : null;
        return new CtoContextGauge(CtoContextCompaction.Evaluate(usage, agent, null, configured), configured);
    }

    [Fact]
    public void ShowsLoadAgainstEffectiveThreshold()
    {
        Assert.Equal("64k / 170k", Gauge(64_213).Text);
        Assert.Equal("64k / 200k", Gauge(64_213, ChatableAgentKind.Agy).Text);
        Assert.Equal("– / 170k", Gauge(0).Text);
        Assert.Equal("64k", Gauge(64_213, configured: 0).Text);
        Assert.Null(Gauge(0, configured: 0).Text);
        foreach (var agent in Enum.GetValues<ChatableAgentKind>())
            Assert.NotNull(Gauge(0, agent).Text);
    }

    [Fact]
    public void NeverReadsFullBeforeTheTrigger()
    {
        Assert.Equal("169k / 170k", Gauge(169_999).Text);
        Assert.Equal("999k", CtoContextGauge.ShortCount(999_999));
        Assert.Equal("1M", CtoContextGauge.ShortCount(1_000_000));
        Assert.Equal("1.2M", CtoContextGauge.ShortCount(1_250_000));
    }

    [Theory]
    [InlineData(150_000, CtoContextGaugeLevel.Normal)]
    [InlineData(150_001, CtoContextGaugeLevel.Warning)]
    [InlineData(180_000, CtoContextGaugeLevel.Warning)]
    [InlineData(180_001, CtoContextGaugeLevel.Critical)]
    public void LevelChangesStrictlyAbove75And90Percent(int tokens, CtoContextGaugeLevel level) =>
        Assert.Equal(level, Gauge(tokens, ChatableAgentKind.Agy).Level);

    [Fact]
    public void DetailsExplainTheClampedThreshold()
    {
        Assert.Equal(
            ["Contexte : 64\u202F213 tokens", "Compaction à 170\u202F000 tokens (85 % de 200k)"],
            Gauge(64_213).Details);
        Assert.Equal("Compaction automatique désactivée", Gauge(0, configured: 0).Details[^1]);
    }
}
