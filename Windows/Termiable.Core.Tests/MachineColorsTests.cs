using Termiable.Core.Identity;
using Xunit;

namespace Termiable.Core.Tests;

public sealed class MachineColorsTests
{
    private static readonly Guid First = Guid.NewGuid();
    private static readonly Guid Second = Guid.NewGuid();

    private static uint For(ThemePalette palette, Guid? connection = null, string? distribution = null) =>
        MachineColors.For(palette, connection, distribution, [First, Second], ["Ubuntu", "Debian"]);

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void For_GivesEachMachineItsOwnColor(bool night)
    {
        var palette = night ? ThemePalette.Night : ThemePalette.Day;
        uint[] colors = [For(palette), For(palette, First), For(palette, Second), For(palette, distribution: "Ubuntu")];

        Assert.Equal(palette.Spark, colors[0]);
        Assert.Equal(colors.Length, colors.Distinct().Count());
    }

    [Fact]
    public void For_IsStableForUnknownMachinesAndIgnoresDistributionCase()
    {
        var palette = ThemePalette.Night;
        var unknown = Guid.NewGuid();

        Assert.Equal(For(palette, unknown), For(palette, unknown));
        Assert.Equal(For(palette, distribution: "Ubuntu"), For(palette, distribution: "ubuntu"));
        Assert.Equal(For(palette), For(palette, distribution: " "));
    }

    [Fact]
    public void Blend_MixesChannelsIndependentlyAndClampsTheAmount()
    {
        Assert.Equal(0x102030u, MachineColors.Blend(0x102030, 0xFFFFFF, 0));
        Assert.Equal(0xFFFFFFu, MachineColors.Blend(0x102030, 0xFFFFFF, 2));
        Assert.Equal(0x800080u, MachineColors.Blend(0x0000FF, 0xFF0000, 0.5));
    }
}
