using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Data;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;
using Termiable.Core.Agents;
using Termiable.Core.Identity;

namespace Mimpli.Windows;

internal static class Ui
{
    internal const string KeySidebar = "Mistral.Sidebar";
    internal const string KeyCanvas = "Mistral.Canvas";
    internal const string KeySelected = "Mistral.Selected";
    internal const string KeyHover = "Mistral.Hover";
    internal const string KeyBorder = "Mistral.Border";
    internal const string KeyText = "Mistral.Text";
    internal const string KeyMuted = "Mistral.Muted";
    internal const string KeyAccent = "Mistral.Accent";
    internal const string KeySpark = "Mistral.Spark";
    internal const string KeyAttention = "Mistral.Attention";
    internal const string KeyCard = "Mistral.Card";
    internal const string KeyInput = "Mistral.Input";
    internal const string KeyOnAccent = "Mistral.OnAccent";

    internal static readonly FontFamily SansFont = new("Segoe UI Variable Text, Segoe UI");
    internal static readonly FontFamily MonoFont = new("Cascadia Mono, Consolas");

    internal static ThemePalette Theme { get; private set; } = ThemePalette.Night;

    internal static Style BorderedButtonStyle { get; private set; } = new(typeof(Button));
    internal static Style FlatButtonStyle { get; private set; } = new(typeof(Button));
    internal static Style PrimaryButtonStyle { get; private set; } = new(typeof(Button));
    internal static Style SelectedButtonStyle { get; private set; } = new(typeof(Button));
    internal static Style DangerButtonStyle { get; private set; } = new(typeof(Button));

    private static BitmapFrame? cachedWindowIcon;

    internal static SolidColorBrush Brush(uint rgb, double opacity = 1.0)
    {
        var alpha = (byte)Math.Clamp((int)Math.Round(opacity * 255.0), 0, 255);
        var brush = new SolidColorBrush(Color.FromArgb(alpha, (byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb));
        brush.Freeze();
        return brush;
    }

    internal static Color ColorOf(uint rgb, byte alpha = 255) =>
        Color.FromArgb(alpha, (byte)(rgb >> 16), (byte)(rgb >> 8), (byte)rgb);

    internal static ImageSource CreateAppWindowIcon()
    {
        if (cachedWindowIcon is not null)
            return cachedWindowIcon;
        var png = MonolithIconRenderer.RenderPng(256, AppChannel.Current == "prod");
        using var stream = new MemoryStream(png, writable: false);
        var decoder = new PngBitmapDecoder(stream, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
        var frame = decoder.Frames[0];
        frame.Freeze();
        cachedWindowIcon = frame;
        return frame;
    }

    internal static void InstallApplicationStyles(Application app)
    {
        ApplyTheme(ThemePalette.Night, app.Resources);

        BorderedButtonStyle = BuildButtonStyle(
            normalBgKey: KeyCard,
            normalBorderKey: KeyBorder,
            normalFgKey: KeyText,
            hoverBgKey: KeyHover,
            hoverBorderKey: KeyBorder,
            pressedBgKey: KeySelected);

        FlatButtonStyle = BuildButtonStyle(
            normalBgKey: null,
            normalBorderKey: null,
            normalFgKey: KeyText,
            hoverBgKey: KeyHover,
            hoverBorderKey: null,
            pressedBgKey: KeySelected);

        PrimaryButtonStyle = BuildButtonStyle(
            normalBgKey: KeyAccent,
            normalBorderKey: KeyAccent,
            normalFgKey: KeyOnAccent,
            hoverBgKey: KeySpark,
            hoverBorderKey: KeySpark,
            pressedBgKey: KeySpark,
            bold: true);

        SelectedButtonStyle = BuildButtonStyle(
            normalBgKey: KeySelected,
            normalBorderKey: KeyAccent,
            normalFgKey: KeyText,
            hoverBgKey: KeySelected,
            hoverBorderKey: KeyAccent,
            pressedBgKey: KeySelected,
            bold: true);

        DangerButtonStyle = BuildButtonStyle(
            normalBgKey: KeyCard,
            normalBorderKey: KeyAttention,
            normalFgKey: KeyAttention,
            hoverBgKey: KeyHover,
            hoverBorderKey: KeyAttention,
            pressedBgKey: KeySelected);

        app.Resources[typeof(Button)] = BorderedButtonStyle;
        app.Resources[typeof(TextBox)] = BuildTextBoxStyle();
        app.Resources[typeof(CheckBox)] = BuildCheckBoxStyle();
        app.Resources[typeof(ComboBoxItem)] = BuildComboBoxItemStyle();
        app.Resources[typeof(ComboBox)] = BuildComboBoxStyle();
        app.Resources[typeof(Separator)] = BuildSeparatorStyle();
        app.Resources[typeof(MenuItem)] = BuildMenuItemStyle();
        app.Resources[typeof(ContextMenu)] = BuildContextMenuStyle();
        app.Resources[typeof(Menu)] = BuildMenuBarStyle();
        app.Resources[typeof(TabItem)] = BuildTabItemStyle();
        app.Resources[typeof(TabControl)] = BuildTabControlStyle();
        app.Resources[typeof(ListBoxItem)] = BuildListBoxItemStyle();
        app.Resources[typeof(ListBox)] = BuildListBoxStyle();
        app.Resources[typeof(ToolTip)] = BuildToolTipStyle();
    }

    internal static void ApplyTheme(ThemePalette palette, ResourceDictionary? target = null)
    {
        Theme = palette;
        var resources = target ?? Application.Current?.Resources;
        if (resources is null)
            return;

        var sidebar = Brush(palette.Sidebar);
        var canvas = Brush(palette.Canvas);
        var selected = Brush(palette.Selected);
        var hover = Brush(palette.Hover);
        var border = Brush(palette.Border);
        var text = Brush(palette.Text);
        var muted = Brush(palette.Muted);
        var accent = Brush(palette.Accent);
        var spark = Brush(palette.Spark);
        var attention = Brush(palette.Attention);
        var card = Brush(palette.CardSurface);
        var input = Brush(palette.InputSurface);
        var onAccent = Brush(0xFAFAF4u);

        resources[KeySidebar] = sidebar;
        resources[KeyCanvas] = canvas;
        resources[KeySelected] = selected;
        resources[KeyHover] = hover;
        resources[KeyBorder] = border;
        resources[KeyText] = text;
        resources[KeyMuted] = muted;
        resources[KeyAccent] = accent;
        resources[KeySpark] = spark;
        resources[KeyAttention] = attention;
        resources[KeyCard] = card;
        resources[KeyInput] = input;
        resources[KeyOnAccent] = onAccent;

        resources[SystemColors.WindowBrushKey] = card;
        resources[SystemColors.WindowTextBrushKey] = text;
        resources[SystemColors.ControlBrushKey] = card;
        resources[SystemColors.ControlTextBrushKey] = text;
        resources[SystemColors.MenuBrushKey] = card;
        resources[SystemColors.MenuBarBrushKey] = sidebar;
        resources[SystemColors.MenuTextBrushKey] = text;
        resources[SystemColors.HighlightBrushKey] = selected;
        resources[SystemColors.HighlightTextBrushKey] = text;
        resources[SystemColors.InactiveSelectionHighlightBrushKey] = selected;
        resources[SystemColors.InactiveSelectionHighlightTextBrushKey] = text;
        resources[SystemColors.GrayTextBrushKey] = muted;
    }

    private static Style BuildButtonStyle(
        string? normalBgKey,
        string? normalBorderKey,
        string normalFgKey,
        string hoverBgKey,
        string? hoverBorderKey,
        string pressedBgKey,
        bool bold = false)
    {
        var style = new Style(typeof(Button));
        style.Setters.Add(new Setter(Control.FontFamilyProperty, SansFont));
        style.Setters.Add(new Setter(Control.FontSizeProperty, 12.5));
        style.Setters.Add(new Setter(Control.FontWeightProperty, bold ? FontWeights.SemiBold : FontWeights.Normal));
        style.Setters.Add(new Setter(Control.PaddingProperty, new Thickness(10, 5, 10, 5)));
        style.Setters.Add(new Setter(FrameworkElement.MinHeightProperty, 28.0));
        style.Setters.Add(new Setter(FrameworkElement.CursorProperty, Cursors.Hand));
        style.Setters.Add(new Setter(Control.ForegroundProperty, new DynamicResourceExtension(normalFgKey)));
        style.Setters.Add(new Setter(Control.BackgroundProperty,
            normalBgKey is not null ? new DynamicResourceExtension(normalBgKey) : Brushes.Transparent));
        style.Setters.Add(new Setter(Control.BorderBrushProperty,
            normalBorderKey is not null ? new DynamicResourceExtension(normalBorderKey) : Brushes.Transparent));
        style.Setters.Add(new Setter(Control.BorderThicknessProperty, new Thickness(1)));

        var template = new ControlTemplate(typeof(Button));
        var border = new FrameworkElementFactory(typeof(Border), " chrome");
        border.Name = "Chrome";
        border.SetValue(Border.CornerRadiusProperty, new CornerRadius(6));
        border.SetValue(Border.BackgroundProperty, new TemplateBindingExtension(Control.BackgroundProperty));
        border.SetValue(Border.BorderBrushProperty, new TemplateBindingExtension(Control.BorderBrushProperty));
        border.SetValue(Border.BorderThicknessProperty, new TemplateBindingExtension(Control.BorderThicknessProperty));
        border.SetValue(Border.PaddingProperty, new TemplateBindingExtension(Control.PaddingProperty));
        border.SetValue(UIElement.SnapsToDevicePixelsProperty, true);

        var presenter = new FrameworkElementFactory(typeof(ContentPresenter));
        presenter.SetValue(FrameworkElement.HorizontalAlignmentProperty, HorizontalAlignment.Center);
        presenter.SetValue(FrameworkElement.VerticalAlignmentProperty, VerticalAlignment.Center);
        presenter.SetValue(ContentPresenter.RecognizesAccessKeyProperty, true);
        border.AppendChild(presenter);
        template.VisualTree = border;

        var hoverTrigger = new Trigger { Property = UIElement.IsMouseOverProperty, Value = true };
        hoverTrigger.Setters.Add(new Setter(Border.BackgroundProperty, new DynamicResourceExtension(hoverBgKey), "Chrome"));
        if (hoverBorderKey is not null)
            hoverTrigger.Setters.Add(new Setter(Border.BorderBrushProperty, new DynamicResourceExtension(hoverBorderKey), "Chrome"));
        template.Triggers.Add(hoverTrigger);

        var pressTrigger = new Trigger { Property = ButtonBase.IsPressedProperty, Value = true };
        pressTrigger.Setters.Add(new Setter(Border.BackgroundProperty, new DynamicResourceExtension(pressedBgKey), "Chrome"));
        template.Triggers.Add(pressTrigger);

        var disabledTrigger = new Trigger { Property = UIElement.IsEnabledProperty, Value = false };
        disabledTrigger.Setters.Add(new Setter(UIElement.OpacityProperty, 0.45, "Chrome"));
        template.Triggers.Add(disabledTrigger);

        style.Setters.Add(new Setter(Control.TemplateProperty, template));
        return style;
    }

    private static Style BuildTextBoxStyle()
    {
        var style = new Style(typeof(TextBox));
        style.Setters.Add(new Setter(Control.FontFamilyProperty, SansFont));
        style.Setters.Add(new Setter(Control.FontSizeProperty, 12.5));
        style.Setters.Add(new Setter(Control.BackgroundProperty, new DynamicResourceExtension(KeyInput)));
        style.Setters.Add(new Setter(Control.ForegroundProperty, new DynamicResourceExtension(KeyText)));
        style.Setters.Add(new Setter(TextBoxBase.CaretBrushProperty, new DynamicResourceExtension(KeyAccent)));
        style.Setters.Add(new Setter(TextBoxBase.SelectionBrushProperty, new DynamicResourceExtension(KeyAccent)));
        style.Setters.Add(new Setter(TextBoxBase.SelectionOpacityProperty, 0.30));
        style.Setters.Add(new Setter(Control.BorderBrushProperty, new DynamicResourceExtension(KeyBorder)));
        style.Setters.Add(new Setter(Control.BorderThicknessProperty, new Thickness(1)));
        style.Setters.Add(new Setter(Control.PaddingProperty, new Thickness(8, 5, 8, 5)));
        style.Setters.Add(new Setter(Control.VerticalContentAlignmentProperty, VerticalAlignment.Center));

        var template = new ControlTemplate(typeof(TextBox));
        var border = new FrameworkElementFactory(typeof(Border));
        border.Name = "Chrome";
        border.SetValue(Border.CornerRadiusProperty, new CornerRadius(6));
        border.SetValue(Border.BackgroundProperty, new TemplateBindingExtension(Control.BackgroundProperty));
        border.SetValue(Border.BorderBrushProperty, new TemplateBindingExtension(Control.BorderBrushProperty));
        border.SetValue(Border.BorderThicknessProperty, new TemplateBindingExtension(Control.BorderThicknessProperty));
        border.SetValue(UIElement.SnapsToDevicePixelsProperty, true);

        var host = new FrameworkElementFactory(typeof(ScrollViewer));
        host.Name = "PART_ContentHost";
        host.SetValue(FrameworkElement.MarginProperty, new Thickness(0));
        border.AppendChild(host);
        template.VisualTree = border;

        var focusTrigger = new Trigger { Property = UIElement.IsKeyboardFocusWithinProperty, Value = true };
        focusTrigger.Setters.Add(new Setter(Border.BorderBrushProperty, new DynamicResourceExtension(KeyAccent), "Chrome"));
        template.Triggers.Add(focusTrigger);

        var disabledTrigger = new Trigger { Property = UIElement.IsEnabledProperty, Value = false };
        disabledTrigger.Setters.Add(new Setter(UIElement.OpacityProperty, 0.5, "Chrome"));
        template.Triggers.Add(disabledTrigger);

        style.Setters.Add(new Setter(Control.TemplateProperty, template));
        return style;
    }

    private static Style BuildCheckBoxStyle()
    {
        var style = new Style(typeof(CheckBox));
        style.Setters.Add(new Setter(Control.FontFamilyProperty, SansFont));
        style.Setters.Add(new Setter(Control.FontSizeProperty, 12.5));
        style.Setters.Add(new Setter(Control.ForegroundProperty, new DynamicResourceExtension(KeyText)));
        style.Setters.Add(new Setter(FrameworkElement.CursorProperty, Cursors.Hand));
        style.Setters.Add(new Setter(Control.VerticalContentAlignmentProperty, VerticalAlignment.Center));

        var template = new ControlTemplate(typeof(CheckBox));
        var panel = new FrameworkElementFactory(typeof(StackPanel));
        panel.SetValue(StackPanel.OrientationProperty, Orientation.Horizontal);
        panel.SetValue(FrameworkElement.VerticalAlignmentProperty, VerticalAlignment.Center);

        var box = new FrameworkElementFactory(typeof(Border));
        box.Name = "Box";
        box.SetValue(FrameworkElement.WidthProperty, 16.0);
        box.SetValue(FrameworkElement.HeightProperty, 16.0);
        box.SetValue(Border.CornerRadiusProperty, new CornerRadius(4));
        box.SetValue(Border.BackgroundProperty, new DynamicResourceExtension(KeyInput));
        box.SetValue(Border.BorderBrushProperty, new DynamicResourceExtension(KeyBorder));
        box.SetValue(Border.BorderThicknessProperty, new Thickness(1));
        box.SetValue(FrameworkElement.VerticalAlignmentProperty, VerticalAlignment.Center);

        var check = new FrameworkElementFactory(typeof(System.Windows.Shapes.Path));
        check.Name = "CheckMark";
        check.SetValue(System.Windows.Shapes.Path.DataProperty, Geometry.Parse("M 3,8 L 6.5,11.5 L 13,4.5"));
        check.SetValue(Shape.StrokeProperty, new DynamicResourceExtension(KeyOnAccent));
        check.SetValue(Shape.StrokeThicknessProperty, 1.8);
        check.SetValue(Shape.StrokeStartLineCapProperty, PenLineCap.Round);
        check.SetValue(Shape.StrokeEndLineCapProperty, PenLineCap.Round);
        check.SetValue(Shape.StrokeLineJoinProperty, PenLineJoin.Round);
        check.SetValue(UIElement.VisibilityProperty, Visibility.Collapsed);
        box.AppendChild(check);

        var content = new FrameworkElementFactory(typeof(ContentPresenter));
        content.SetValue(FrameworkElement.MarginProperty, new Thickness(7, 0, 0, 0));
        content.SetValue(FrameworkElement.VerticalAlignmentProperty, VerticalAlignment.Center);
        content.SetValue(ContentPresenter.RecognizesAccessKeyProperty, true);

        panel.AppendChild(box);
        panel.AppendChild(content);
        template.VisualTree = panel;

        var checkedTrigger = new Trigger { Property = ToggleButton.IsCheckedProperty, Value = true };
        checkedTrigger.Setters.Add(new Setter(Border.BackgroundProperty, new DynamicResourceExtension(KeyAccent), "Box"));
        checkedTrigger.Setters.Add(new Setter(Border.BorderBrushProperty, new DynamicResourceExtension(KeyAccent), "Box"));
        checkedTrigger.Setters.Add(new Setter(UIElement.VisibilityProperty, Visibility.Visible, "CheckMark"));
        template.Triggers.Add(checkedTrigger);

        var disabledTrigger = new Trigger { Property = UIElement.IsEnabledProperty, Value = false };
        disabledTrigger.Setters.Add(new Setter(UIElement.OpacityProperty, 0.45));
        template.Triggers.Add(disabledTrigger);

        style.Setters.Add(new Setter(Control.TemplateProperty, template));
        return style;
    }

    private static Style BuildComboBoxItemStyle()
    {
        var style = new Style(typeof(ComboBoxItem));
        style.Setters.Add(new Setter(Control.FontFamilyProperty, SansFont));
        style.Setters.Add(new Setter(Control.FontSizeProperty, 12.5));
        style.Setters.Add(new Setter(Control.ForegroundProperty, new DynamicResourceExtension(KeyText)));
        style.Setters.Add(new Setter(Control.PaddingProperty, new Thickness(9, 5, 9, 5)));
        style.Setters.Add(new Setter(FrameworkElement.CursorProperty, Cursors.Hand));

        var template = new ControlTemplate(typeof(ComboBoxItem));
        var border = new FrameworkElementFactory(typeof(Border));
        border.Name = "ItemBorder";
        border.SetValue(Border.CornerRadiusProperty, new CornerRadius(4));
        border.SetValue(Border.MarginProperty, new Thickness(2, 1, 2, 1));
        border.SetValue(Border.PaddingProperty, new TemplateBindingExtension(Control.PaddingProperty));
        border.SetValue(Border.BackgroundProperty, Brushes.Transparent);

        var presenter = new FrameworkElementFactory(typeof(ContentPresenter));
        presenter.SetValue(FrameworkElement.VerticalAlignmentProperty, VerticalAlignment.Center);
        border.AppendChild(presenter);
        template.VisualTree = border;

        var highlight = new Trigger { Property = ComboBoxItem.IsHighlightedProperty, Value = true };
        highlight.Setters.Add(new Setter(Border.BackgroundProperty, new DynamicResourceExtension(KeyHover), "ItemBorder"));
        template.Triggers.Add(highlight);

        var selected = new Trigger { Property = ListBoxItem.IsSelectedProperty, Value = true };
        selected.Setters.Add(new Setter(Border.BackgroundProperty, new DynamicResourceExtension(KeySelected), "ItemBorder"));
        template.Triggers.Add(selected);

        style.Setters.Add(new Setter(Control.TemplateProperty, template));
        return style;
    }

    private static Style BuildComboBoxStyle()
    {
        var style = new Style(typeof(ComboBox));
        style.Setters.Add(new Setter(Control.FontFamilyProperty, SansFont));
        style.Setters.Add(new Setter(Control.FontSizeProperty, 12.5));
        style.Setters.Add(new Setter(Control.ForegroundProperty, new DynamicResourceExtension(KeyText)));
        style.Setters.Add(new Setter(Control.BackgroundProperty, new DynamicResourceExtension(KeyInput)));
        style.Setters.Add(new Setter(Control.BorderBrushProperty, new DynamicResourceExtension(KeyBorder)));
        style.Setters.Add(new Setter(Control.BorderThicknessProperty, new Thickness(1)));
        style.Setters.Add(new Setter(Control.PaddingProperty, new Thickness(9, 4, 26, 4)));
        style.Setters.Add(new Setter(FrameworkElement.MinHeightProperty, 28.0));
        style.Setters.Add(new Setter(FrameworkElement.CursorProperty, Cursors.Hand));

        var toggleTemplate = new ControlTemplate(typeof(ToggleButton));
        var toggleBorder = new FrameworkElementFactory(typeof(Border));
        toggleBorder.Name = "ToggleChrome";
        toggleBorder.SetValue(Border.CornerRadiusProperty, new CornerRadius(6));
        toggleBorder.SetValue(Border.BackgroundProperty, new DynamicResourceExtension(KeyInput));
        toggleBorder.SetValue(Border.BorderBrushProperty, new DynamicResourceExtension(KeyBorder));
        toggleBorder.SetValue(Border.BorderThicknessProperty, new Thickness(1));

        var chevron = new FrameworkElementFactory(typeof(System.Windows.Shapes.Path));
        chevron.SetValue(System.Windows.Shapes.Path.DataProperty, Geometry.Parse("M 0,0 L 4,4 L 8,0"));
        chevron.SetValue(Shape.StrokeProperty, new DynamicResourceExtension(KeyMuted));
        chevron.SetValue(Shape.StrokeThicknessProperty, 1.4);
        chevron.SetValue(FrameworkElement.HorizontalAlignmentProperty, HorizontalAlignment.Right);
        chevron.SetValue(FrameworkElement.VerticalAlignmentProperty, VerticalAlignment.Center);
        chevron.SetValue(FrameworkElement.MarginProperty, new Thickness(0, 0, 9, 0));
        toggleBorder.AppendChild(chevron);
        toggleTemplate.VisualTree = toggleBorder;

        var toggleHover = new Trigger { Property = UIElement.IsMouseOverProperty, Value = true };
        toggleHover.Setters.Add(new Setter(Border.BackgroundProperty, new DynamicResourceExtension(KeyHover), "ToggleChrome"));
        toggleTemplate.Triggers.Add(toggleHover);

        var template = new ControlTemplate(typeof(ComboBox));
        var grid = new FrameworkElementFactory(typeof(Grid));

        var toggle = new FrameworkElementFactory(typeof(ToggleButton));
        toggle.Name = "ToggleButton";
        toggle.SetValue(Control.TemplateProperty, toggleTemplate);
        toggle.SetValue(UIElement.FocusableProperty, false);
        toggle.SetValue(ToggleButton.ClickModeProperty, ClickMode.Press);
        toggle.SetBinding(ToggleButton.IsCheckedProperty, new Binding("IsDropDownOpen")
        {
            Mode = BindingMode.TwoWay,
            RelativeSource = RelativeSource.TemplatedParent
        });
        grid.AppendChild(toggle);

        var contentSite = new FrameworkElementFactory(typeof(ContentPresenter));
        contentSite.Name = "ContentSite";
        contentSite.SetValue(UIElement.IsHitTestVisibleProperty, false);
        contentSite.SetValue(ContentPresenter.ContentProperty, new TemplateBindingExtension(ComboBox.SelectionBoxItemProperty));
        contentSite.SetValue(ContentPresenter.ContentTemplateProperty, new TemplateBindingExtension(ComboBox.SelectionBoxItemTemplateProperty));
        contentSite.SetValue(ContentPresenter.ContentStringFormatProperty, new TemplateBindingExtension(ComboBox.SelectionBoxItemStringFormatProperty));
        contentSite.SetValue(FrameworkElement.MarginProperty, new Thickness(10, 4, 26, 4));
        contentSite.SetValue(FrameworkElement.VerticalAlignmentProperty, VerticalAlignment.Center);
        contentSite.SetValue(FrameworkElement.HorizontalAlignmentProperty, HorizontalAlignment.Left);
        grid.AppendChild(contentSite);

        var editableBox = new FrameworkElementFactory(typeof(TextBox));
        editableBox.Name = "PART_EditableTextBox";
        editableBox.SetValue(Control.BackgroundProperty, Brushes.Transparent);
        editableBox.SetValue(Control.BorderThicknessProperty, new Thickness(0));
        editableBox.SetValue(Control.ForegroundProperty, new DynamicResourceExtension(KeyText));
        editableBox.SetValue(TextBoxBase.CaretBrushProperty, new DynamicResourceExtension(KeyAccent));
        editableBox.SetValue(FrameworkElement.MarginProperty, new Thickness(8, 3, 24, 3));
        editableBox.SetValue(FrameworkElement.VerticalAlignmentProperty, VerticalAlignment.Center);
        editableBox.SetValue(UIElement.VisibilityProperty, Visibility.Hidden);
        grid.AppendChild(editableBox);

        var popup = new FrameworkElementFactory(typeof(Popup));
        popup.Name = "Popup";
        popup.SetValue(Popup.PlacementProperty, PlacementMode.Bottom);
        popup.SetValue(Popup.AllowsTransparencyProperty, true);
        popup.SetValue(UIElement.FocusableProperty, false);
        popup.SetValue(Popup.PopupAnimationProperty, PopupAnimation.Fade);
        popup.SetBinding(Popup.IsOpenProperty, new Binding("IsDropDownOpen") { RelativeSource = RelativeSource.TemplatedParent });

        var dropBorder = new FrameworkElementFactory(typeof(Border));
        dropBorder.Name = "DropDownBorder";
        dropBorder.SetValue(Border.CornerRadiusProperty, new CornerRadius(6));
        dropBorder.SetValue(Border.BackgroundProperty, new DynamicResourceExtension(KeyCard));
        dropBorder.SetValue(Border.BorderBrushProperty, new DynamicResourceExtension(KeyBorder));
        dropBorder.SetValue(Border.BorderThicknessProperty, new Thickness(1));
        dropBorder.SetValue(Border.PaddingProperty, new Thickness(2));
        dropBorder.SetBinding(FrameworkElement.MinWidthProperty, new Binding("ActualWidth") { RelativeSource = RelativeSource.TemplatedParent });
        dropBorder.SetBinding(FrameworkElement.MaxHeightProperty, new Binding("MaxDropDownHeight") { RelativeSource = RelativeSource.TemplatedParent });

        var scroll = new FrameworkElementFactory(typeof(ScrollViewer));
        scroll.SetValue(FrameworkElement.MarginProperty, new Thickness(0, 2, 0, 2));
        scroll.SetValue(UIElement.SnapsToDevicePixelsProperty, true);

        var itemsPresenter = new FrameworkElementFactory(typeof(StackPanel));
        itemsPresenter.SetValue(Panel.IsItemsHostProperty, true);
        itemsPresenter.SetValue(KeyboardNavigation.DirectionalNavigationProperty, KeyboardNavigationMode.Contained);
        scroll.AppendChild(itemsPresenter);
        dropBorder.AppendChild(scroll);
        popup.AppendChild(dropBorder);
        grid.AppendChild(popup);

        template.VisualTree = grid;

        var editableTrigger = new Trigger { Property = ComboBox.IsEditableProperty, Value = true };
        editableTrigger.Setters.Add(new Setter(Control.IsTabStopProperty, false));
        editableTrigger.Setters.Add(new Setter(UIElement.VisibilityProperty, Visibility.Visible, "PART_EditableTextBox"));
        editableTrigger.Setters.Add(new Setter(UIElement.VisibilityProperty, Visibility.Hidden, "ContentSite"));
        template.Triggers.Add(editableTrigger);

        var disabledTrigger = new Trigger { Property = UIElement.IsEnabledProperty, Value = false };
        disabledTrigger.Setters.Add(new Setter(UIElement.OpacityProperty, 0.45));
        template.Triggers.Add(disabledTrigger);

        style.Setters.Add(new Setter(Control.TemplateProperty, template));
        return style;
    }

    private static Style BuildSeparatorStyle()
    {
        var style = new Style(typeof(Separator));
        var template = new ControlTemplate(typeof(Separator));
        var border = new FrameworkElementFactory(typeof(Border));
        border.SetValue(FrameworkElement.HeightProperty, 1.0);
        border.SetValue(FrameworkElement.MarginProperty, new Thickness(6, 4, 6, 4));
        border.SetValue(Border.BackgroundProperty, new DynamicResourceExtension(KeyBorder));
        template.VisualTree = border;
        style.Setters.Add(new Setter(Control.TemplateProperty, template));
        return style;
    }

    private static Style BuildContextMenuStyle()
    {
        var style = new Style(typeof(ContextMenu));
        style.Setters.Add(new Setter(Control.FontFamilyProperty, SansFont));
        style.Setters.Add(new Setter(Control.FontSizeProperty, 12.5));
        style.Setters.Add(new Setter(Control.ForegroundProperty, new DynamicResourceExtension(KeyText)));
        style.Setters.Add(new Setter(Control.BackgroundProperty, new DynamicResourceExtension(KeyCard)));
        style.Setters.Add(new Setter(Control.BorderBrushProperty, new DynamicResourceExtension(KeyBorder)));
        style.Setters.Add(new Setter(Control.BorderThicknessProperty, new Thickness(1)));

        var template = new ControlTemplate(typeof(ContextMenu));
        var border = new FrameworkElementFactory(typeof(Border));
        border.SetValue(Border.CornerRadiusProperty, new CornerRadius(6));
        border.SetValue(Border.BackgroundProperty, new DynamicResourceExtension(KeyCard));
        border.SetValue(Border.BorderBrushProperty, new DynamicResourceExtension(KeyBorder));
        border.SetValue(Border.BorderThicknessProperty, new Thickness(1));
        border.SetValue(Border.PaddingProperty, new Thickness(4));
        border.SetValue(UIElement.SnapsToDevicePixelsProperty, true);

        var host = new FrameworkElementFactory(typeof(StackPanel));
        host.SetValue(Panel.IsItemsHostProperty, true);
        host.SetValue(KeyboardNavigation.DirectionalNavigationProperty, KeyboardNavigationMode.Cycle);
        border.AppendChild(host);
        template.VisualTree = border;

        style.Setters.Add(new Setter(Control.TemplateProperty, template));
        return style;
    }

    private static Style BuildMenuBarStyle()
    {
        var style = new Style(typeof(Menu));
        style.Setters.Add(new Setter(Control.FontFamilyProperty, SansFont));
        style.Setters.Add(new Setter(Control.FontSizeProperty, 12.5));
        style.Setters.Add(new Setter(Control.BackgroundProperty, new DynamicResourceExtension(KeySidebar)));
        style.Setters.Add(new Setter(Control.ForegroundProperty, new DynamicResourceExtension(KeyText)));
        style.Setters.Add(new Setter(Control.BorderBrushProperty, new DynamicResourceExtension(KeyBorder)));
        style.Setters.Add(new Setter(Control.BorderThicknessProperty, new Thickness(0, 0, 0, 1)));
        return style;
    }

    private static Style BuildMenuItemStyle()
    {
        var style = new Style(typeof(MenuItem));
        style.Setters.Add(new Setter(Control.FontFamilyProperty, SansFont));
        style.Setters.Add(new Setter(Control.FontSizeProperty, 12.5));
        style.Setters.Add(new Setter(Control.ForegroundProperty, new DynamicResourceExtension(KeyText)));
        style.Setters.Add(new Setter(Control.BackgroundProperty, Brushes.Transparent));
        style.Setters.Add(new Setter(Control.PaddingProperty, new Thickness(8, 5, 10, 5)));

        // TopLevelHeader template (menu bar items like _File, _Terminal, _View)
        var topHeaderTrigger = new Trigger { Property = MenuItem.RoleProperty, Value = MenuItemRole.TopLevelHeader };
        topHeaderTrigger.Setters.Add(new Setter(Control.TemplateProperty, BuildTopLevelMenuTemplate()));
        style.Triggers.Add(topHeaderTrigger);

        // SubmenuHeader template (nested submenus like Couleur des cartes)
        var subHeaderTrigger = new Trigger { Property = MenuItem.RoleProperty, Value = MenuItemRole.SubmenuHeader };
        subHeaderTrigger.Setters.Add(new Setter(Control.TemplateProperty, BuildSubmenuItemTemplate(hasSubmenu: true)));
        style.Triggers.Add(subHeaderTrigger);

        // Default leaf MenuItem template
        style.Setters.Add(new Setter(Control.TemplateProperty, BuildSubmenuItemTemplate(hasSubmenu: false)));
        return style;
    }

    private static ControlTemplate BuildTopLevelMenuTemplate()
    {
        var template = new ControlTemplate(typeof(MenuItem));
        var grid = new FrameworkElementFactory(typeof(Grid));

        var border = new FrameworkElementFactory(typeof(Border));
        border.Name = "ItemBorder";
        border.SetValue(Border.CornerRadiusProperty, new CornerRadius(4));
        border.SetValue(Border.PaddingProperty, new Thickness(8, 3, 8, 3));
        border.SetValue(Border.BackgroundProperty, Brushes.Transparent);

        var header = new FrameworkElementFactory(typeof(ContentPresenter));
        header.SetValue(ContentPresenter.ContentSourceProperty, "Header");
        header.SetValue(ContentPresenter.RecognizesAccessKeyProperty, true);
        border.AppendChild(header);
        grid.AppendChild(border);

        var popup = new FrameworkElementFactory(typeof(Popup));
        popup.Name = "PART_Popup";
        popup.SetValue(Popup.PlacementProperty, PlacementMode.Bottom);
        popup.SetValue(Popup.AllowsTransparencyProperty, true);
        popup.SetValue(UIElement.FocusableProperty, false);
        popup.SetBinding(Popup.IsOpenProperty, new Binding("IsSubmenuOpen") { RelativeSource = RelativeSource.TemplatedParent });

        var popupBorder = new FrameworkElementFactory(typeof(Border));
        popupBorder.SetValue(Border.CornerRadiusProperty, new CornerRadius(6));
        popupBorder.SetValue(Border.BackgroundProperty, new DynamicResourceExtension(KeyCard));
        popupBorder.SetValue(Border.BorderBrushProperty, new DynamicResourceExtension(KeyBorder));
        popupBorder.SetValue(Border.BorderThicknessProperty, new Thickness(1));
        popupBorder.SetValue(Border.PaddingProperty, new Thickness(4));

        var itemsHost = new FrameworkElementFactory(typeof(StackPanel));
        itemsHost.SetValue(Panel.IsItemsHostProperty, true);
        itemsHost.SetValue(KeyboardNavigation.DirectionalNavigationProperty, KeyboardNavigationMode.Cycle);
        popupBorder.AppendChild(itemsHost);
        popup.AppendChild(popupBorder);
        grid.AppendChild(popup);

        template.VisualTree = grid;

        var highlight = new Trigger { Property = MenuItem.IsHighlightedProperty, Value = true };
        highlight.Setters.Add(new Setter(Border.BackgroundProperty, new DynamicResourceExtension(KeyHover), "ItemBorder"));
        template.Triggers.Add(highlight);

        var open = new Trigger { Property = MenuItem.IsSubmenuOpenProperty, Value = true };
        open.Setters.Add(new Setter(Border.BackgroundProperty, new DynamicResourceExtension(KeySelected), "ItemBorder"));
        template.Triggers.Add(open);

        return template;
    }

    private static ControlTemplate BuildSubmenuItemTemplate(bool hasSubmenu)
    {
        var template = new ControlTemplate(typeof(MenuItem));
        var outer = new FrameworkElementFactory(typeof(Grid));

        var border = new FrameworkElementFactory(typeof(Border));
        border.Name = "ItemBorder";
        border.SetValue(Border.CornerRadiusProperty, new CornerRadius(4));
        border.SetValue(Border.PaddingProperty, new Thickness(8, 5, 10, 5));
        border.SetValue(Border.BackgroundProperty, Brushes.Transparent);

        var row = new FrameworkElementFactory(typeof(Grid));
        var colIcon = new FrameworkElementFactory(typeof(ColumnDefinition));
        colIcon.SetValue(ColumnDefinition.WidthProperty, new GridLength(22));
        var colHeader = new FrameworkElementFactory(typeof(ColumnDefinition));
        colHeader.SetValue(ColumnDefinition.WidthProperty, new GridLength(1, GridUnitType.Star));
        var colGesture = new FrameworkElementFactory(typeof(ColumnDefinition));
        colGesture.SetValue(ColumnDefinition.WidthProperty, GridLength.Auto);
        row.AppendChild(colIcon);
        row.AppendChild(colHeader);
        row.AppendChild(colGesture);

        var checkMark = new FrameworkElementFactory(typeof(TextBlock));
        checkMark.Name = "CheckGlyph";
        checkMark.SetValue(TextBlock.TextProperty, "✓");
        checkMark.SetValue(TextBlock.FontWeightProperty, FontWeights.Bold);
        checkMark.SetValue(TextBlock.ForegroundProperty, new DynamicResourceExtension(KeyAccent));
        checkMark.SetValue(FrameworkElement.VerticalAlignmentProperty, VerticalAlignment.Center);
        checkMark.SetValue(UIElement.VisibilityProperty, Visibility.Collapsed);
        Grid.SetColumn(new UIElement(), 0);
        checkMark.SetValue(Grid.ColumnProperty, 0);
        row.AppendChild(checkMark);

        var iconHost = new FrameworkElementFactory(typeof(ContentPresenter));
        iconHost.Name = "IconHost";
        iconHost.SetValue(ContentPresenter.ContentSourceProperty, "Icon");
        iconHost.SetValue(FrameworkElement.VerticalAlignmentProperty, VerticalAlignment.Center);
        iconHost.SetValue(FrameworkElement.HorizontalAlignmentProperty, HorizontalAlignment.Left);
        iconHost.SetValue(Grid.ColumnProperty, 0);
        row.AppendChild(iconHost);

        var header = new FrameworkElementFactory(typeof(ContentPresenter));
        header.SetValue(ContentPresenter.ContentSourceProperty, "Header");
        header.SetValue(ContentPresenter.RecognizesAccessKeyProperty, true);
        header.SetValue(FrameworkElement.VerticalAlignmentProperty, VerticalAlignment.Center);
        header.SetValue(FrameworkElement.MarginProperty, new Thickness(0, 0, 16, 0));
        header.SetValue(Grid.ColumnProperty, 1);
        row.AppendChild(header);

        if (hasSubmenu)
        {
            var arrow = new FrameworkElementFactory(typeof(TextBlock));
            arrow.SetValue(TextBlock.TextProperty, "▸");
            arrow.SetValue(TextBlock.ForegroundProperty, new DynamicResourceExtension(KeyMuted));
            arrow.SetValue(FrameworkElement.VerticalAlignmentProperty, VerticalAlignment.Center);
            arrow.SetValue(Grid.ColumnProperty, 2);
            row.AppendChild(arrow);
        }
        else
        {
            var gesture = new FrameworkElementFactory(typeof(TextBlock));
            gesture.SetBinding(TextBlock.TextProperty, new Binding("InputGestureText") { RelativeSource = RelativeSource.TemplatedParent });
            gesture.SetValue(TextBlock.ForegroundProperty, new DynamicResourceExtension(KeyMuted));
            gesture.SetValue(TextBlock.FontSizeProperty, 11.5);
            gesture.SetValue(FrameworkElement.VerticalAlignmentProperty, VerticalAlignment.Center);
            gesture.SetValue(Grid.ColumnProperty, 2);
            row.AppendChild(gesture);
        }

        border.AppendChild(row);
        outer.AppendChild(border);

        if (hasSubmenu)
        {
            var popup = new FrameworkElementFactory(typeof(Popup));
            popup.Name = "PART_Popup";
            popup.SetValue(Popup.PlacementProperty, PlacementMode.Right);
            popup.SetValue(Popup.HorizontalOffsetProperty, -2.0);
            popup.SetValue(Popup.AllowsTransparencyProperty, true);
            popup.SetValue(UIElement.FocusableProperty, false);
            popup.SetBinding(Popup.IsOpenProperty, new Binding("IsSubmenuOpen") { RelativeSource = RelativeSource.TemplatedParent });

            var subBorder = new FrameworkElementFactory(typeof(Border));
            subBorder.SetValue(Border.CornerRadiusProperty, new CornerRadius(6));
            subBorder.SetValue(Border.BackgroundProperty, new DynamicResourceExtension(KeyCard));
            subBorder.SetValue(Border.BorderBrushProperty, new DynamicResourceExtension(KeyBorder));
            subBorder.SetValue(Border.BorderThicknessProperty, new Thickness(1));
            subBorder.SetValue(Border.PaddingProperty, new Thickness(4));

            var subHost = new FrameworkElementFactory(typeof(StackPanel));
            subHost.SetValue(Panel.IsItemsHostProperty, true);
            subHost.SetValue(KeyboardNavigation.DirectionalNavigationProperty, KeyboardNavigationMode.Cycle);
            subBorder.AppendChild(subHost);
            popup.AppendChild(subBorder);
            outer.AppendChild(popup);
        }

        template.VisualTree = outer;

        var checkedTrigger = new Trigger { Property = MenuItem.IsCheckedProperty, Value = true };
        checkedTrigger.Setters.Add(new Setter(UIElement.VisibilityProperty, Visibility.Visible, "CheckGlyph"));
        checkedTrigger.Setters.Add(new Setter(UIElement.VisibilityProperty, Visibility.Collapsed, "IconHost"));
        template.Triggers.Add(checkedTrigger);

        var highlight = new Trigger { Property = MenuItem.IsHighlightedProperty, Value = true };
        highlight.Setters.Add(new Setter(Border.BackgroundProperty, new DynamicResourceExtension(KeySelected), "ItemBorder"));
        template.Triggers.Add(highlight);

        var disabled = new Trigger { Property = UIElement.IsEnabledProperty, Value = false };
        disabled.Setters.Add(new Setter(UIElement.OpacityProperty, 0.42));
        template.Triggers.Add(disabled);

        return template;
    }

    private static Style BuildTabItemStyle()
    {
        var style = new Style(typeof(TabItem));
        style.Setters.Add(new Setter(Control.FontFamilyProperty, SansFont));
        style.Setters.Add(new Setter(Control.FontSizeProperty, 12.5));
        style.Setters.Add(new Setter(Control.ForegroundProperty, new DynamicResourceExtension(KeyMuted)));
        style.Setters.Add(new Setter(Control.PaddingProperty, new Thickness(12, 6, 12, 6)));
        style.Setters.Add(new Setter(FrameworkElement.CursorProperty, Cursors.Hand));

        var template = new ControlTemplate(typeof(TabItem));
        var border = new FrameworkElementFactory(typeof(Border));
        border.Name = "TabChrome";
        border.SetValue(Border.CornerRadiusProperty, new CornerRadius(6));
        border.SetValue(Border.MarginProperty, new Thickness(0, 0, 4, 0));
        border.SetValue(Border.PaddingProperty, new TemplateBindingExtension(Control.PaddingProperty));
        border.SetValue(Border.BackgroundProperty, Brushes.Transparent);
        border.SetValue(Border.BorderBrushProperty, Brushes.Transparent);
        border.SetValue(Border.BorderThicknessProperty, new Thickness(1));

        var presenter = new FrameworkElementFactory(typeof(ContentPresenter));
        presenter.SetValue(ContentPresenter.ContentSourceProperty, "Header");
        presenter.SetValue(FrameworkElement.HorizontalAlignmentProperty, HorizontalAlignment.Center);
        presenter.SetValue(FrameworkElement.VerticalAlignmentProperty, VerticalAlignment.Center);
        border.AppendChild(presenter);
        template.VisualTree = border;

        var hover = new Trigger { Property = UIElement.IsMouseOverProperty, Value = true };
        hover.Setters.Add(new Setter(Border.BackgroundProperty, new DynamicResourceExtension(KeyHover), "TabChrome"));
        hover.Setters.Add(new Setter(Control.ForegroundProperty, new DynamicResourceExtension(KeyText)));
        template.Triggers.Add(hover);

        var selected = new Trigger { Property = TabItem.IsSelectedProperty, Value = true };
        selected.Setters.Add(new Setter(Border.BackgroundProperty, new DynamicResourceExtension(KeySelected), "TabChrome"));
        selected.Setters.Add(new Setter(Border.BorderBrushProperty, new DynamicResourceExtension(KeyBorder), "TabChrome"));
        selected.Setters.Add(new Setter(Control.ForegroundProperty, new DynamicResourceExtension(KeyText)));
        selected.Setters.Add(new Setter(Control.FontWeightProperty, FontWeights.SemiBold));
        template.Triggers.Add(selected);

        style.Setters.Add(new Setter(Control.TemplateProperty, template));
        return style;
    }

    private static Style BuildTabControlStyle()
    {
        var style = new Style(typeof(TabControl));
        style.Setters.Add(new Setter(Control.BackgroundProperty, Brushes.Transparent));
        style.Setters.Add(new Setter(Control.BorderBrushProperty, new DynamicResourceExtension(KeyBorder)));
        style.Setters.Add(new Setter(Control.BorderThicknessProperty, new Thickness(0)));

        var template = new ControlTemplate(typeof(TabControl));
        var dock = new FrameworkElementFactory(typeof(DockPanel));

        var headerBorder = new FrameworkElementFactory(typeof(Border));
        headerBorder.SetValue(DockPanel.DockProperty, Dock.Top);
        headerBorder.SetValue(Border.BorderBrushProperty, new DynamicResourceExtension(KeyBorder));
        headerBorder.SetValue(Border.BorderThicknessProperty, new Thickness(0, 0, 0, 1));
        headerBorder.SetValue(Border.PaddingProperty, new Thickness(4, 4, 4, 4));
        headerBorder.SetValue(Border.BackgroundProperty, new DynamicResourceExtension(KeySidebar));

        var tabPanel = new FrameworkElementFactory(typeof(TabPanel));
        tabPanel.SetValue(Panel.IsItemsHostProperty, true);
        headerBorder.AppendChild(tabPanel);
        dock.AppendChild(headerBorder);

        var contentBorder = new FrameworkElementFactory(typeof(Border));
        contentBorder.SetValue(Border.BackgroundProperty, new TemplateBindingExtension(Control.BackgroundProperty));
        var contentHost = new FrameworkElementFactory(typeof(ContentPresenter));
        contentHost.Name = "PART_SelectedContentHost";
        contentHost.SetValue(ContentPresenter.ContentSourceProperty, "SelectedContent");
        contentBorder.AppendChild(contentHost);
        dock.AppendChild(contentBorder);

        template.VisualTree = dock;
        style.Setters.Add(new Setter(Control.TemplateProperty, template));
        return style;
    }

    private static Style BuildListBoxItemStyle()
    {
        var style = new Style(typeof(ListBoxItem));
        style.Setters.Add(new Setter(Control.FontFamilyProperty, SansFont));
        style.Setters.Add(new Setter(Control.FontSizeProperty, 12.5));
        style.Setters.Add(new Setter(Control.ForegroundProperty, new DynamicResourceExtension(KeyText)));
        style.Setters.Add(new Setter(Control.PaddingProperty, new Thickness(8, 5, 8, 5)));

        var template = new ControlTemplate(typeof(ListBoxItem));
        var border = new FrameworkElementFactory(typeof(Border));
        border.Name = "ItemBorder";
        border.SetValue(Border.CornerRadiusProperty, new CornerRadius(5));
        border.SetValue(Border.MarginProperty, new Thickness(2, 1, 2, 1));
        border.SetValue(Border.PaddingProperty, new TemplateBindingExtension(Control.PaddingProperty));
        border.SetValue(Border.BackgroundProperty, Brushes.Transparent);
        var presenter = new FrameworkElementFactory(typeof(ContentPresenter));
        border.AppendChild(presenter);
        template.VisualTree = border;

        var hover = new Trigger { Property = UIElement.IsMouseOverProperty, Value = true };
        hover.Setters.Add(new Setter(Border.BackgroundProperty, new DynamicResourceExtension(KeyHover), "ItemBorder"));
        template.Triggers.Add(hover);

        var selected = new Trigger { Property = ListBoxItem.IsSelectedProperty, Value = true };
        selected.Setters.Add(new Setter(Border.BackgroundProperty, new DynamicResourceExtension(KeySelected), "ItemBorder"));
        template.Triggers.Add(selected);

        style.Setters.Add(new Setter(Control.TemplateProperty, template));
        return style;
    }

    private static Style BuildListBoxStyle()
    {
        var style = new Style(typeof(ListBox));
        style.Setters.Add(new Setter(Control.BackgroundProperty, new DynamicResourceExtension(KeyInput)));
        style.Setters.Add(new Setter(Control.ForegroundProperty, new DynamicResourceExtension(KeyText)));
        style.Setters.Add(new Setter(Control.BorderBrushProperty, new DynamicResourceExtension(KeyBorder)));
        style.Setters.Add(new Setter(Control.BorderThicknessProperty, new Thickness(1)));

        var template = new ControlTemplate(typeof(ListBox));
        var border = new FrameworkElementFactory(typeof(Border));
        border.SetValue(Border.CornerRadiusProperty, new CornerRadius(6));
        border.SetValue(Border.BackgroundProperty, new TemplateBindingExtension(Control.BackgroundProperty));
        border.SetValue(Border.BorderBrushProperty, new TemplateBindingExtension(Control.BorderBrushProperty));
        border.SetValue(Border.BorderThicknessProperty, new TemplateBindingExtension(Control.BorderThicknessProperty));
        border.SetValue(Border.PaddingProperty, new Thickness(2));
        var scroll = new FrameworkElementFactory(typeof(ScrollViewer));
        scroll.SetValue(UIElement.FocusableProperty, false);
        var presenter = new FrameworkElementFactory(typeof(ItemsPresenter));
        scroll.AppendChild(presenter);
        border.AppendChild(scroll);
        template.VisualTree = border;

        style.Setters.Add(new Setter(Control.TemplateProperty, template));
        return style;
    }

    private static Style BuildToolTipStyle()
    {
        var style = new Style(typeof(ToolTip));
        style.Setters.Add(new Setter(Control.FontFamilyProperty, SansFont));
        style.Setters.Add(new Setter(Control.FontSizeProperty, 12.0));
        style.Setters.Add(new Setter(Control.ForegroundProperty, new DynamicResourceExtension(KeyText)));

        var template = new ControlTemplate(typeof(ToolTip));
        var border = new FrameworkElementFactory(typeof(Border));
        border.SetValue(Border.CornerRadiusProperty, new CornerRadius(6));
        border.SetValue(Border.BackgroundProperty, new DynamicResourceExtension(KeyCard));
        border.SetValue(Border.BorderBrushProperty, new DynamicResourceExtension(KeyBorder));
        border.SetValue(Border.BorderThicknessProperty, new Thickness(1));
        border.SetValue(Border.PaddingProperty, new Thickness(9, 5, 9, 5));
        var presenter = new FrameworkElementFactory(typeof(ContentPresenter));
        border.AppendChild(presenter);
        template.VisualTree = border;

        style.Setters.Add(new Setter(Control.TemplateProperty, template));
        return style;
    }

    // -------------------------------------------------------------------------
    // Component Helpers
    // -------------------------------------------------------------------------

    internal static Button Button(object content, Action click, string? tooltip = null) =>
        CreateStyledButton(content, click, BorderedButtonStyle, tooltip);

    internal static Button FlatButton(object content, Action click, string? tooltip = null) =>
        CreateStyledButton(content, click, FlatButtonStyle, tooltip);

    internal static Button PrimaryButton(object content, Action click, string? tooltip = null) =>
        CreateStyledButton(content, click, PrimaryButtonStyle, tooltip);

    internal static Button SelectedButton(object content, Action click, string? tooltip = null) =>
        CreateStyledButton(content, click, SelectedButtonStyle, tooltip);

    internal static Button DangerButton(object content, Action click, string? tooltip = null) =>
        CreateStyledButton(content, click, DangerButtonStyle, tooltip);

    internal static void SetButtonSelected(Button button, bool selected, bool flatWhenUnselected = true) =>
        button.Style = selected ? SelectedButtonStyle : (flatWhenUnselected ? FlatButtonStyle : BorderedButtonStyle);

    private static Button CreateStyledButton(object content, Action click, Style style, string? tooltip)
    {
        var button = new Button
        {
            Content = content,
            Style = style,
            Padding = new Thickness(10, 4, 10, 4),
            Margin = new Thickness(2),
            ToolTip = tooltip,
            MinHeight = 28
        };
        button.Click += (_, _) => click();
        return button;
    }

    internal static Border Card(UIElement child, Thickness? padding = null, Thickness? margin = null)
    {
        var border = new Border
        {
            CornerRadius = new CornerRadius(6),
            BorderThickness = new Thickness(1),
            Padding = padding ?? new Thickness(12),
            Margin = margin ?? new Thickness(0, 0, 0, 8),
            Child = child
        };
        border.SetResourceReference(Border.BackgroundProperty, KeyCard);
        border.SetResourceReference(Border.BorderBrushProperty, KeyBorder);
        return border;
    }

    internal static TextBlock Label(string text, double size = 12.5, bool muted = false, bool bold = false, bool mono = false)
    {
        var block = new TextBlock
        {
            Text = text,
            FontFamily = mono ? MonoFont : SansFont,
            FontSize = size,
            FontWeight = bold ? FontWeights.SemiBold : FontWeights.Normal,
            VerticalAlignment = VerticalAlignment.Center
        };
        block.SetResourceReference(TextBlock.ForegroundProperty, muted ? KeyMuted : KeyText);
        return block;
    }

    internal static Viewbox VectorIcon(string pathData, double size, Brush? fill = null, FillRule fillRule = FillRule.EvenOdd)
    {
        var geometry = Geometry.Parse(pathData);
        if (geometry is PathGeometry pg)
            pg.FillRule = fillRule;
        var path = new System.Windows.Shapes.Path
        {
            Data = geometry,
            Stretch = Stretch.Uniform
        };
        if (fill is not null)
            path.Fill = fill;
        else
            path.SetResourceReference(Shape.FillProperty, KeyText);

        return new Viewbox
        {
            Width = size,
            Height = size,
            Stretch = Stretch.Uniform,
            Child = path
        };
    }

    internal static Viewbox StrokeIcon(string pathData, double size, Brush? stroke = null, double thickness = 1.6)
    {
        var path = new System.Windows.Shapes.Path
        {
            Data = Geometry.Parse(pathData),
            StrokeThickness = thickness,
            StrokeStartLineCap = PenLineCap.Round,
            StrokeEndLineCap = PenLineCap.Round,
            StrokeLineJoin = PenLineJoin.Round
        };
        if (stroke is not null)
            path.Stroke = stroke;
        else
            path.SetResourceReference(Shape.StrokeProperty, KeyText);

        var canvas = new Grid { Width = 24, Height = 24 };
        canvas.Children.Add(path);
        return new Viewbox
        {
            Width = size,
            Height = size,
            Stretch = Stretch.Uniform,
            Child = canvas
        };
    }

    internal static Viewbox AgentIcon(SessionAgentKind agent, double size = 14, Brush? fill = null)
    {
        var rule = agent == SessionAgentKind.Claude ? FillRule.Nonzero : FillRule.EvenOdd;
        return VectorIcon(AgentVectorIcons.PathFor(agent.ToSlug()), size, fill, rule);
    }

    internal static Viewbox AgentIcon(string? agent, double size = 14, Brush? fill = null)
    {
        var isClaude = agent?.ToLowerInvariant() is "claude" or "claude-code";
        return VectorIcon(AgentVectorIcons.PathFor(agent), size, fill, isClaude ? FillRule.Nonzero : FillRule.EvenOdd);
    }

    internal static MenuItem Item(string text, Action click, string? gesture = null, UIElement? icon = null, bool? isChecked = null)
    {
        var item = new MenuItem
        {
            Header = text,
            InputGestureText = gesture ?? "",
            Icon = icon
        };
        if (isChecked.HasValue)
        {
            item.IsCheckable = false;
            item.IsChecked = isChecked.Value;
        }
        item.Click += (_, _) => click();
        return item;
    }

    internal static void Menu(FrameworkElement target, params object[] items)
    {
        var menu = new ContextMenu
        {
            PlacementTarget = target,
            Placement = PlacementMode.Bottom
        };
        foreach (var item in items)
            menu.Items.Add(item);
        target.ContextMenu = menu;
        menu.IsOpen = true;
    }

    internal static Window Dialog(Window? owner, string title, FrameworkElement content, int width = 460)
    {
        var win = new Window
        {
            Owner = owner,
            Title = title,
            Icon = CreateAppWindowIcon(),
            Width = width,
            SizeToContent = SizeToContent.Height,
            WindowStartupLocation = owner is not null ? WindowStartupLocation.CenterOwner : WindowStartupLocation.CenterScreen,
            ResizeMode = ResizeMode.NoResize,
            ShowInTaskbar = false,
            Content = content,
            FontFamily = SansFont,
            MaxHeight = Math.Max(420, SystemParameters.WorkArea.Height - 80)
        };
        win.SetResourceReference(Control.BackgroundProperty, KeyCanvas);
        win.SetResourceReference(Control.ForegroundProperty, KeyText);
        return win;
    }

    internal static Window ResizableDialog(Window? owner, string title, FrameworkElement content, int width = 760, int height = 640, int minWidth = 520, int minHeight = 420)
    {
        var win = new Window
        {
            Owner = owner,
            Title = title,
            Icon = CreateAppWindowIcon(),
            Width = width,
            Height = height,
            MinWidth = minWidth,
            MinHeight = minHeight,
            WindowStartupLocation = owner is not null ? WindowStartupLocation.CenterOwner : WindowStartupLocation.CenterScreen,
            ResizeMode = ResizeMode.CanResize,
            ShowInTaskbar = false,
            Content = content,
            FontFamily = SansFont
        };
        win.SetResourceReference(Control.BackgroundProperty, KeyCanvas);
        win.SetResourceReference(Control.ForegroundProperty, KeyText);
        return win;
    }

    internal static string? Ask(Window? owner, string title, string label, string value = "")
    {
        var panel = new StackPanel { Margin = new Thickness(16) };
        var text = new TextBox { Text = value, MinHeight = 30, Margin = new Thickness(0, 6, 0, 14) };
        panel.Children.Add(Label(label, muted: true));
        panel.Children.Add(text);
        var dialog = Dialog(owner, title, panel);
        AcceptCancel(panel, dialog, () => text.Text.Trim().Length > 0, "OK");
        dialog.Loaded += (_, _) =>
        {
            Keyboard.Focus(text);
            text.SelectAll();
        };
        return dialog.ShowDialog() == true ? text.Text.Trim() : null;
    }

    internal static string? AskMultiline(Window? owner, string title, string label, string value = "", string acceptLabel = "Envoyer")
    {
        var panel = new StackPanel { Margin = new Thickness(16) };
        var text = new TextBox
        {
            Text = value,
            AcceptsReturn = true,
            TextWrapping = TextWrapping.Wrap,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            VerticalContentAlignment = VerticalAlignment.Top,
            MinHeight = 110,
            MaxHeight = 260,
            Margin = new Thickness(0, 6, 0, 14)
        };
        panel.Children.Add(Label(label, muted: true));
        panel.Children.Add(text);
        var dialog = Dialog(owner, title, panel, width: 520);
        AcceptCancel(panel, dialog, () => text.Text.Trim().Length > 0, acceptLabel);
        dialog.Loaded += (_, _) =>
        {
            Keyboard.Focus(text);
            text.CaretIndex = text.Text.Length;
        };
        return dialog.ShowDialog() == true ? text.Text.Trim() : null;
    }

    internal static bool Confirm(Window? owner, string title, string message, string confirmLabel = "Confirm", bool destructive = false)
    {
        var panel = new StackPanel { Margin = new Thickness(16) };
        var body = Label(message, size: 13);
        body.TextWrapping = TextWrapping.Wrap;
        body.Margin = new Thickness(0, 0, 0, 16);
        panel.Children.Add(body);

        var dialog = Dialog(owner, title, panel, width: 440);
        var buttons = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            HorizontalAlignment = HorizontalAlignment.Right
        };
        var cancel = Button("Cancel", () => dialog.DialogResult = false);
        cancel.IsCancel = true;
        var ok = destructive
            ? DangerButton(confirmLabel, () => dialog.DialogResult = true)
            : PrimaryButton(confirmLabel, () => dialog.DialogResult = true);
        ok.IsDefault = true;
        buttons.Children.Add(cancel);
        buttons.Children.Add(ok);
        panel.Children.Add(buttons);
        return dialog.ShowDialog() == true;
    }

    internal static Button AcceptCancel(Panel parent, Window dialog, Func<bool> accept, string label)
    {
        var buttons = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            HorizontalAlignment = HorizontalAlignment.Right
        };
        var cancel = Button("Cancel", () => dialog.DialogResult = false);
        cancel.IsCancel = true;
        var ok = PrimaryButton(label, () =>
        {
            if (accept())
                dialog.DialogResult = true;
        });
        ok.IsDefault = true;
        buttons.Children.Add(cancel);
        buttons.Children.Add(ok);
        parent.Children.Add(buttons);
        return ok;
    }
}
