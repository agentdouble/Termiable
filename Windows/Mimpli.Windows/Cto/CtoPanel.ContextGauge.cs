using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Shell;
using Termiable.Core.Cto;

namespace Mimpli.Windows.Cto;

// Context load against the effective auto-compaction threshold, in the header.
// Mirrors `Sources/ChatableModule/ChatableView+CTOContextGauge.swift`.
internal sealed partial class CtoPanel
{
    private readonly TextBlock contextGaugeLabel = Ui.Label("", size: 11, muted: true, mono: true);
    private Button contextGaugeButton = null!;
    private CtoContextGauge? contextGauge;

    private Button BuildContextGauge()
    {
        contextGaugeButton = Ui.Pill(null, contextGaugeLabel, ShowContextMenu, "", chevron: false);
        contextGaugeButton.Margin = new Thickness(4, 0, 0, 0);
        AutomationProperties.SetName(contextGaugeButton, "Contexte du CTO");
        WindowChrome.SetIsHitTestVisibleInChrome(contextGaugeButton, true);
        return contextGaugeButton;
    }

    private void RefreshContextGauge()
    {
        var agent = workspace.Cto.AgentKind;
        var threshold = workspace.Cto.AutoCompactThresholdTokens;
        contextGauge = new CtoContextGauge(
            CtoContextCompaction.Evaluate(transcript.GetUsage(agent), agent, EffectiveModelHint(agent), threshold),
            threshold);

        var text = contextGauge.Text;
        contextGaugeButton.Visibility = text is null ? Visibility.Collapsed : Visibility.Visible;
        contextGaugeLabel.Text = text ?? "";
        contextGaugeLabel.SetResourceReference(TextBlock.ForegroundProperty, contextGauge.Level switch
        {
            CtoContextGaugeLevel.Critical => Ui.KeyAttention,
            CtoContextGaugeLevel.Warning => Ui.KeyAccent,
            _ => Ui.KeyMuted
        });
        contextGaugeButton.ToolTip = string.Join("\n", contextGauge.Details);
        AutomationProperties.SetHelpText(contextGaugeButton, string.Join(", ", contextGauge.Details));
    }

    private void ShowContextMenu()
    {
        var items = new List<object>();
        foreach (var line in contextGauge?.Details ?? [])
        {
            var info = Ui.Item(line, static () => { });
            info.IsEnabled = false;
            items.Add(info);
        }
        items.Add(new Separator());
        var compact = Ui.Item("Compacter maintenant", () => SendOrQueue("/compact"));
        compact.IsEnabled = !isCompactingContext &&
            (contextGauge?.Tokens is not null ||
             !string.IsNullOrWhiteSpace(workspace.Cto.GetConversationId(workspace.Cto.AgentKind)));
        items.Add(compact);
        Ui.Menu(contextGaugeButton, [.. items]);
    }
}
