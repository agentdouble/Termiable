using System.Diagnostics;
using Termiable.Core.Cto;
using Termiable.Core.Execution;
using Termiable.Core.Identity;
using Termiable.Linux.Native;

namespace Termiable.Linux.Cto;

/// <summary>
/// Delivers configurable CTO desktop notifications on Linux via freedesktop <c>notify-send</c>
/// (with optional sound via <c>pw-play</c>/<c>paplay</c>/<c>aplay</c>) while honoring
/// <see cref="CtoNotificationPreferences"/> and deduplication in <see cref="CtoNotificationTracker"/>.
/// </summary>
internal sealed class LinuxCtoNotificationService
{
    private readonly CtoNotificationTracker tracker;

    public static bool IsNotifySendAvailable => Executable.TryFind("notify-send") is not null;

    public LinuxCtoNotificationService(
        Func<CtoNotificationPreferences> preferencesProvider,
        nint windowHandle)
    {
        tracker = new CtoNotificationTracker(
            preferencesProvider,
            deliver: DeliverSystemNotification,
            isAppActiveProvider: () => windowHandle != 0 && LinuxNative.tl_gtk_window_is_active(windowHandle) != 0);
    }

    public bool NotifyCtoMessage(Guid tabId, Guid messageId, string? markdownText, string? tabTitle = null) =>
        tracker.NotifyCtoMessage(tabId, messageId, markdownText, tabTitle);

    public bool NotifyWorkerFinished(Guid tabId, CtoWorkerRecord worker) =>
        tracker.NotifyWorkerFinished(tabId, worker);

    public bool SendTestNotification(bool playSound)
    {
        if (!IsNotifySendAvailable)
            return false;

        DeliverSystemNotification(new CtoNotificationPayload(
            Identifier: $"cto-test:{Guid.NewGuid():N}",
            DedupeKey: $"cto-test:{Guid.NewGuid():N}",
            Title: AppChannel.DisplayName,
            Subtitle: "CTO",
            Body: "Les notifications CTO sont actives sur cette machine Linux.",
            PlaySound: playSound,
            IsError: false,
            TabId: Guid.Empty,
            WorkerId: null));
        return true;
    }

    private static void DeliverSystemNotification(CtoNotificationPayload payload)
    {
        var notifySend = Executable.TryFind("notify-send");
        if (notifySend is null)
            return;

        _ = Task.Run(() =>
        {
            try
            {
                var summary = string.IsNullOrWhiteSpace(payload.Subtitle)
                    ? payload.Title
                    : $"{payload.Title} · {payload.Subtitle}";

                var psi = new ProcessStartInfo(notifySend)
                {
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true
                };
                psi.ArgumentList.Add("--app-name");
                psi.ArgumentList.Add(AppChannel.DisplayName);
                psi.ArgumentList.Add("--urgency");
                psi.ArgumentList.Add(payload.IsError ? "critical" : "normal");
                psi.ArgumentList.Add("--hint");
                psi.ArgumentList.Add("int:transient:1");
                psi.ArgumentList.Add("--");
                psi.ArgumentList.Add(summary);
                psi.ArgumentList.Add(payload.Body);

                using var proc = Process.Start(psi);
                proc?.WaitForExit(3000);
            }
            catch
            {
                // Best-effort notification delivery.
            }

            if (payload.PlaySound)
                TryPlayNotificationSound();
        });
    }

    private static void TryPlayNotificationSound()
    {
        string[] soundFiles =
        [
            "/usr/share/sounds/freedesktop/stereo/message-new-instant.oga",
            "/usr/share/sounds/freedesktop/stereo/complete.oga",
            "/usr/share/sounds/freedesktop/stereo/bell.oga",
            "/usr/share/sounds/gnome/default/alerts/drip.ogg"
        ];
        var soundFile = soundFiles.FirstOrDefault(File.Exists);
        if (soundFile is null)
            return;

        var player = Executable.TryFind("pw-play")
            ?? Executable.TryFind("paplay")
            ?? Executable.TryFind("canberra-gtk-play");
        if (player is null)
            return;

        try
        {
            var psi = new ProcessStartInfo(player)
            {
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            if (Path.GetFileName(player) == "canberra-gtk-play")
            {
                psi.ArgumentList.Add("--id=message-new-instant");
            }
            else
            {
                psi.ArgumentList.Add(soundFile);
            }
            using var proc = Process.Start(psi);
            proc?.WaitForExit(2000);
        }
        catch { }
    }
}
