using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;

namespace Mimpli.Windows;

/// <summary>A closed list of named values: showing another list or another value never counts as a choice.</summary>
internal sealed class ChoiceBox : ComboBox
{
    internal sealed record Choice(string Label, string? Value)
    {
        public override string ToString() => Label;
    }

    private bool showing;
    private Action? whenClosed;

    /// <summary>The user picked this value.</summary>
    internal event Action<string?>? Chosen;

    internal ChoiceBox(string name)
    {
        // An implicit style only reaches the exact type it is written for.
        SetResourceReference(StyleProperty, typeof(ComboBox));
        AutomationProperties.SetName(this, name);
        HorizontalAlignment = HorizontalAlignment.Stretch;
        SelectionChanged += (_, _) =>
        {
            if (!showing && SelectedItem is Choice choice)
                Chosen?.Invoke(choice.Value);
        };
        DropDownClosed += (_, _) =>
        {
            var update = whenClosed;
            whenClosed = null;
            update?.Invoke();
        };
    }

    internal IReadOnlyList<Choice> Choices { get; private set; } = [];

    internal string? Value => (SelectedItem as Choice)?.Value;

    internal void Show(IReadOnlyList<Choice> choices, string? value)
    {
        var changed = !Choices.SequenceEqual(choices);
        if (changed && IsDropDownOpen)
        {
            // Do not move the list under the pointer.
            whenClosed = () => Show(choices, value);
            return;
        }
        whenClosed = null;
        showing = true;
        try
        {
            if (changed)
            {
                Choices = choices;
                Items.Clear();
                foreach (var choice in choices)
                    Items.Add(choice);
            }
            SelectedItem = choices.FirstOrDefault(choice => string.Equals(choice.Value, value, StringComparison.OrdinalIgnoreCase))
                           ?? choices.FirstOrDefault();
        }
        finally
        {
            showing = false;
        }
    }
}
