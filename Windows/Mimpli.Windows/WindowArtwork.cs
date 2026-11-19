using System.IO;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace Mimpli.Windows;

internal sealed class WindowArtwork : FrameworkElement
{
    private sealed record Scene(ImageBrush Sky, BitmapSource Bank, BitmapSource Wisp);
    private static readonly Dictionary<bool, Scene> Scenes = [];
    private bool dark = true;

    internal WindowArtwork()
    {
        IsHitTestVisible = false;
        ClipToBounds = true;
        RenderOptions.SetBitmapScalingMode(this, BitmapScalingMode.NearestNeighbor);
    }

    internal void SetNight(bool value)
    {
        dark = value;
        InvalidateVisual();
    }

    protected override void OnRender(DrawingContext context)
    {
        if (!Scenes.TryGetValue(dark, out var scene))
        {
            var mode = dark ? "Night" : "Day";
            var sky = Image("Sky" + mode);
            var brush = new ImageBrush(sky) { TileMode = TileMode.Tile, ViewportUnits = BrushMappingMode.Absolute,
                Viewport = new Rect(0, 0, 256, 256), Stretch = Stretch.Fill };
            brush.Freeze();
            scene = new Scene(brush, Image("Bank" + mode), Image("Wisp" + mode));
            Scenes[dark] = scene;
        }
        context.DrawRectangle(scene.Sky, null, new Rect(RenderSize));
        context.DrawImage(scene.Bank, new Rect(Snap(ActualWidth - 960), Snap(ActualHeight - 240), 960, 240));
        context.DrawImage(scene.Wisp, new Rect(Snap(ActualWidth - 640), 0, 640, 120));
    }

    private static double Snap(double number) => Math.Ceiling(number / 4) * 4;

    private static BitmapSource Image(string name)
    {
        using var file = File.OpenRead(Path.Combine(AppContext.BaseDirectory, "Artwork", name + ".png"));
        var image = new BitmapImage();
        image.BeginInit();
        image.CacheOption = BitmapCacheOption.OnLoad;
        image.StreamSource = file;
        image.EndInit();
        image.Freeze();
        return image;
    }
}
