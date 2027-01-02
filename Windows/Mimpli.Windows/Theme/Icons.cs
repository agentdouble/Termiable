using System.Globalization;
using System.Text;

namespace Mimpli.Windows;

/// <summary>Stroke icons on a 24 × 24 grid, drawn with <see cref="Ui.StrokeIcon"/>.</summary>
internal static class Icons
{
    internal const string Sidebar = "M 5,4.5 H 19 A 2.5,2.5 0 0 1 21.5,7 V 17 A 2.5,2.5 0 0 1 19,19.5 H 5 A 2.5,2.5 0 0 1 2.5,17 V 7 A 2.5,2.5 0 0 1 5,4.5 Z M 9.5,4.5 V 19.5 M 5,8 H 7 M 5,11 H 7 M 5,14 H 7";
    internal const string Plus = "M 12,5 V 19 M 5,12 H 19";
    internal const string Close = "M 6,6 L 18,18 M 18,6 L 6,18";
    internal const string Check = "M 4.5,12.5 L 9.5,17.5 L 19.5,7";
    internal const string ChevronDown = "M 6,9 L 12,15 L 18,9";
    internal const string ChevronRight = "M 9,6 L 15,12 L 9,18";
    internal const string More = "M 5,12 H 5.01 M 12,12 H 12.01 M 19,12 H 19.01";
    internal const string ArrowUp = "M 12,20 V 4.5 M 5.5,11 L 12,4.5 L 18.5,11";
    internal const string Pause = "M 8.5,6 V 18 M 15.5,6 V 18";
    internal const string Resume = "M 20,12 A 8,8 0 1 1 17.2,5.9 M 20.5,3.5 V 8 H 16";
    internal const string Kanban = "M 4.5,4 H 19.5 A 2,2 0 0 1 21.5,6 V 18 A 2,2 0 0 1 19.5,20 H 4.5 A 2,2 0 0 1 2.5,18 V 6 A 2,2 0 0 1 4.5,4 Z M 8.8,4 V 20 M 15.2,4 V 20";
    internal const string Monitor = "M 4.5,4 H 19.5 A 2,2 0 0 1 21.5,6 V 14.5 A 2,2 0 0 1 19.5,16.5 H 4.5 A 2,2 0 0 1 2.5,14.5 V 6 A 2,2 0 0 1 4.5,4 Z M 12,16.5 V 20 M 8,20 H 16";
    internal const string Server = "M 4,4.5 H 20 A 1.5,1.5 0 0 1 21.5,6 V 9.5 H 2.5 V 6 A 1.5,1.5 0 0 1 4,4.5 Z M 2.5,9.5 H 21.5 V 14.5 H 2.5 Z M 2.5,14.5 H 21.5 V 18 A 1.5,1.5 0 0 1 20,19.5 H 4 A 1.5,1.5 0 0 1 2.5,18 Z M 17.5,7 H 17.51 M 17.5,12 H 17.51 M 17.5,17 H 17.51";
    internal const string Terminal = "M 4.5,4 H 19.5 A 2,2 0 0 1 21.5,6 V 18 A 2,2 0 0 1 19.5,20 H 4.5 A 2,2 0 0 1 2.5,18 V 6 A 2,2 0 0 1 4.5,4 Z M 6.5,9 L 9.5,12 L 6.5,15 M 12.5,15 H 17";
    internal const string Folder = "M 2.5,18 V 6.5 A 2,2 0 0 1 4.5,4.5 H 9 L 11.5,7.5 H 19.5 A 2,2 0 0 1 21.5,9.5 V 18 A 2,2 0 0 1 19.5,20 H 4.5 A 2,2 0 0 1 2.5,18 Z";
    internal const string History = "M 3.5,12 A 8.5,8.5 0 1 0 6.2,5.8 M 3.2,3.8 V 8 H 7.4 M 12,7.5 V 12.3 L 15.2,14.2";
    internal const string Clock = "M 12,3.5 A 8.5,8.5 0 1 1 11.99,3.5 M 12,7.5 V 12.2 L 15.4,14.2";
    internal const string Lines = "M 3.5,5 H 20.5 M 3.5,9.7 H 15.5 M 3.5,14.4 H 20.5 M 3.5,19 H 15.5";
    internal const string Sliders = "M 3,6 H 13 M 17.5,6 H 21 M 17.5,6 A 2.2,2.2 0 1 1 17.49,5.9 M 3,12 H 6 M 10.5,12 H 21 M 10.5,12 A 2.2,2.2 0 1 1 10.49,11.9 M 3,18 H 13 M 17.5,18 H 21 M 17.5,18 A 2.2,2.2 0 1 1 17.49,17.9";
    internal const string Archive = "M 3,4.5 H 21 V 9 H 3 Z M 5,9 V 19.5 H 19 V 9 M 10,13 H 14";
    internal const string Branch = "M 6,8.5 V 15.5 M 6,8.5 A 2.5,2.5 0 1 1 6.01,8.5 M 6,20.5 A 2.5,2.5 0 1 1 6.01,20.5 M 18,8.5 A 2.5,2.5 0 1 1 18.01,8.5 M 18,8.5 C 18,13 12,12.5 6,14.5";
    internal const string Globe = "M 12,3 A 9,9 0 1 1 11.99,3 M 3,12 H 21 M 12,3 C 15.5,6 15.5,18 12,21 M 12,3 C 8.5,6 8.5,18 12,21";
    internal const string Diff = "M 7,4 V 12 M 3,8 H 11 M 13,17 H 21 M 19.5,3.5 L 4.5,20.5";
    internal const string Attach = "M 20,11.5 L 11.8,19.7 A 5,5 0 0 1 4.7,12.6 L 13,4.3 A 3.4,3.4 0 0 1 17.8,9.1 L 9.7,17.2 A 1.7,1.7 0 0 1 7.3,14.8 L 14.8,7.4";
    internal const string Microphone = "M 12,3 A 3,3 0 0 1 15,6 V 11.5 A 3,3 0 0 1 9,11.5 V 6 A 3,3 0 0 1 12,3 Z M 5.5,11.5 A 6.5,6.5 0 0 0 18.5,11.5 M 12,18 V 21 M 9,21 H 15";
    internal const string Target = "M 12,3 A 9,9 0 1 1 11.99,3 M 12,7.5 A 4.5,4.5 0 1 1 11.99,7.5 M 12,12 H 12.01";
    internal const string Trash = "M 4,6.5 H 20 M 9,6.5 V 4 H 15 V 6.5 M 6,6.5 L 7,20 H 17 L 18,6.5 M 10,10.5 V 16 M 14,10.5 V 16";
    internal const string Image = "M 4.5,4 H 19.5 A 2,2 0 0 1 21.5,6 V 18 A 2,2 0 0 1 19.5,20 H 4.5 A 2,2 0 0 1 2.5,18 V 6 A 2,2 0 0 1 4.5,4 Z M 8,10.2 A 1.4,1.4 0 1 1 8.01,10.2 M 3,17 L 9,12.5 L 13,15.5 L 16.5,12 L 21,16";
    internal const string Chat = "M 5,4 H 19 A 2.5,2.5 0 0 1 21.5,6.5 V 14.5 A 2.5,2.5 0 0 1 19,17 H 11 L 6.5,20.8 V 17 H 5 A 2.5,2.5 0 0 1 2.5,14.5 V 6.5 A 2.5,2.5 0 0 1 5,4 Z";

    // Three agents around one task: an inverted triangle of rings linked by dotted lines.
    internal const string Cto =
        "M 5,9 A 2.6,2.6 0 1 1 5.01,9 M 19,9 A 2.6,2.6 0 1 1 19.01,9 M 12,20.6 A 2.6,2.6 0 1 1 12.01,20.6 " +
        "M 10,6.4 H 10.01 M 14,6.4 H 14.01 M 7.6,11.3 H 7.61 M 9.3,14 H 9.31 M 16.4,11.3 H 16.41 M 14.7,14 H 14.71";

    // Caption glyphs, drawn in a 24 grid at 1 px so they match the Windows 11 buttons.
    internal const string Minimize = "M 3,12 H 21";
    internal const string Maximize = "M 5.5,3 H 18.5 A 2.5,2.5 0 0 1 21,5.5 V 18.5 A 2.5,2.5 0 0 1 18.5,21 H 5.5 A 2.5,2.5 0 0 1 3,18.5 V 5.5 A 2.5,2.5 0 0 1 5.5,3 Z";
    internal const string Restore = "M 5,7.5 H 14 A 2.5,2.5 0 0 1 16.5,10 V 19 A 2.5,2.5 0 0 1 14,21.5 H 5 A 2.5,2.5 0 0 1 2.5,19 V 10 A 2.5,2.5 0 0 1 5,7.5 Z M 7.5,4.2 C 8,3 9,2.5 10,2.5 H 18 A 3.5,3.5 0 0 1 21.5,6 V 14 C 21.5,15.2 21,16.2 19.8,16.6";
    internal const string CaptionClose = "M 3,3 L 21,21 M 21,3 L 3,21";

    internal static readonly string Gear = BuildGear(teeth: 8);

    private static string BuildGear(int teeth)
    {
        var path = new StringBuilder("M 12,9 A 3,3 0 1 1 11.99,9 ");
        var step = 2 * Math.PI / teeth;
        void Point(char command, double angle, double radius) =>
            path.Append(CultureInfo.InvariantCulture,
                $"{command} {12 + radius * Math.Sin(angle):0.###},{12 - radius * Math.Cos(angle):0.###} ");

        for (var i = 0; i < teeth; i++)
        {
            var center = i * step;
            Point(i == 0 ? 'M' : 'L', center - step * 0.30, 7.4);
            Point('L', center - step * 0.17, 9.6);
            Point('L', center + step * 0.17, 9.6);
            Point('L', center + step * 0.30, 7.4);
        }
        return path.Append('Z').ToString();
    }
}
