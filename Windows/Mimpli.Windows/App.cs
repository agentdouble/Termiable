using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Windows;
using Termiable.Core.Identity;
using Termiable.Core.Workspace;

namespace Mimpli.Windows;

internal static class App
{
    [STAThread]
    private static int Main(string[] arguments)
    {
        if (arguments.Length >= 1 && arguments[0] == "--verify-terminal-render")
            return Terminal.TerminalSelfTest.Run();

        if (arguments.Length >= 1 && arguments[0] == "--verify-cto-conversation")
            return Cto.CtoSelfTest.Run();

        if (arguments.Length >= 2 && arguments[0] == Voice.StandInVoice.Command)
            return Voice.StandInVoice.Run(arguments[1]);

        if (arguments.Length >= 2 && arguments[0] == "--capture-preview")
            return WindowPreviews.Capture(arguments[1]);

        var directory = arguments.Length >= 2 && arguments[0] == "--data"
            ? Path.GetFullPath(arguments[1])
            : WorkspaceStore.DefaultDirectory;
        var identity = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(directory.ToUpperInvariant())));
        using var instance = new Mutex(true, "Local\\Mimpli-" + identity, out var first);
        if (!first) return 0;
        try
        {
            var app = new Application { ShutdownMode = ShutdownMode.OnMainWindowClose };
            Ui.InstallApplicationStyles(app);
            var store = new WorkspaceStore(directory);
            return app.Run(new MainWindow(store));
        }
        catch (Exception error)
        {
            MessageBox.Show(error.GetBaseException().Message, AppChannel.Title, MessageBoxButton.OK, MessageBoxImage.Error);
            return 1;
        }
    }
}
