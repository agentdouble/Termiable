using Termiable.Core.Cto;
using Termiable.Linux.Native;
using Termiable.Linux.Ui;

namespace Termiable.Linux.Cto;

// Context load against the effective auto-compaction threshold, in the header.
// Mirrors `Sources/ChatableModule/ChatableView+CTOContextGauge.swift`.
internal sealed partial class LinuxCtoView
{
    private nint contextGaugeBtn;
    private CtoContextGauge? contextGauge;

    private nint BuildContextGauge()
    {
        contextGaugeBtn = GtkUi.Button("–", ShowContextMenu, null, "tl-btn-flat tl-small tl-mono");
        return contextGaugeBtn;
    }

    private void RefreshContextGauge()
    {
        var agent = workspace.Cto.AgentKind;
        var threshold = workspace.Cto.AutoCompactThresholdTokens;
        contextGauge = new CtoContextGauge(
            CtoContextCompaction.Evaluate(transcript.GetUsage(agent), agent, EffectiveModelHint(agent), threshold),
            threshold);

        var text = contextGauge.Text;
        LinuxNative.tl_gtk_widget_set_visible(contextGaugeBtn, text is null ? 0 : 1);
        LinuxNative.tl_gtk_button_set_label(contextGaugeBtn, text ?? "");
        LinuxNative.tl_gtk_widget_set_tooltip(contextGaugeBtn, string.Join("\n", contextGauge.Details));
        var tint = contextGauge.Level switch
        {
            CtoContextGaugeLevel.Critical => "tl-attention",
            CtoContextGaugeLevel.Warning => "tl-accent",
            _ => "tl-muted"
        };
        foreach (var css in new[] { "tl-muted", "tl-accent", "tl-attention" })
            LinuxNative.tl_gtk_widget_remove_css_class(contextGaugeBtn, css);
        LinuxNative.tl_gtk_widget_add_css_class(contextGaugeBtn, tint);
    }

    private void ShowContextMenu()
    {
        var items = new List<(string Label, Action? Handler, bool Enabled)>();
        foreach (var line in contextGauge?.Details ?? [])
            items.Add((line, null, false));
        items.Add(("---", null, false));
        var canCompact = !isCompactingContext &&
            (contextGauge?.Tokens is not null ||
             !string.IsNullOrWhiteSpace(workspace.Cto.GetConversationId(workspace.Cto.AgentKind)));
        items.Add(("Compacter maintenant", () => SubmitPrompt("/compact", []), canCompact));
        GtkUi.ShowMenu(contextGaugeBtn, items);
    }
}
