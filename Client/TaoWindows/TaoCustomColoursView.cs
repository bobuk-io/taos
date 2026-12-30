using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Windows.System;

namespace TaoWindows;

/**
 * Settings' "Custom colours" group (docs/client-ui.md §2.10): the switch, the base theme, one look's seven colours with a
 * live preview. It edits a copy; Settings' Save stores it, as it does the theme.
 */
internal sealed class TaoCustomColoursView
{
    private sealed class Row
    {
        internal required TaoCustomColourRole Role { get; init; }
        internal required Border Changed { get; init; }
        internal required Border Chip { get; init; }
        internal required Border ChipSwatch { get; init; }
        internal required TextBlock ChipText { get; init; }
        internal required TextBox Hex { get; init; }
        internal required Border Swatch { get; init; }
        internal required ColorPicker Picker { get; init; }
    }

    private readonly TaoThemeCatalog _catalog = TaoThemeCatalog.Bundled;
    private readonly Func<TaoCustomColours> _fromCurrentTheme;
    private readonly ToggleSwitch _switch;
    private readonly StackPanel _editor = new() { Spacing = 8 };
    private readonly TextBlock _base = new() { TextWrapping = TextWrapping.Wrap };
    private readonly ComboBox _look;
    private readonly Border _preview = new() { CornerRadius = new CornerRadius(8), BorderThickness = new Thickness(1) };
    private readonly Button _reset = new();
    private readonly List<Row> _rows = [];
    private bool _refreshing;

    /** The palette as edited; null while custom colours were never turned on. */
    internal TaoCustomColours? Value { get; private set; }
    internal bool IsOn => Value is { IsOn: true };
    internal FrameworkElement View { get; }

    /** Raised when the custom colours go on or off, for the theme grid under this group. */
    internal event Action? Changed;

    internal TaoCustomColoursView(TaoCustomColours? saved, bool dark, Func<TaoCustomColours> fromCurrentTheme)
    {
        Value = saved;
        _fromCurrentTheme = fromCurrentTheme;
        _switch = new ToggleSwitch { Header = TaoText.Get("custom_use"), IsOn = saved is { IsOn: true } };
        _look = new ComboBox
        {
            Header = TaoText.Get("custom_editing"),
            ItemsSource = new List<string> { TaoText.Get("custom_light_look"), TaoText.Get("custom_dark_look") },
            SelectedIndex = dark ? 1 : 0,
            HorizontalAlignment = HorizontalAlignment.Stretch
        };

        var restart = new Button { Content = TaoText.Get("custom_other_theme"), Flyout = ThemeMenu() };
        ToolTipService.SetToolTip(restart, TaoText.Get("custom_other_theme_note"));
        _editor.Children.Add(new TextBlock { Text = TaoText.Get("custom_based_on"), FontSize = 14 });
        _editor.Children.Add(_base);
        _editor.Children.Add(restart);
        _editor.Children.Add(_look);
        _editor.Children.Add(_preview);
        foreach (var role in Enum.GetValues<TaoCustomColourRole>()) _editor.Children.Add(MakeRow(role));
        var sameAccent = new Button { Content = TaoText.Get("custom_same_accent") };
        sameAccent.Click += (_, _) =>
        {
            if (Value is { } value) Set(value.WithColour(!IsDark, TaoCustomColourRole.Primary, value.Look(IsDark).Primary));
        };
        _reset.Click += (_, _) =>
        {
            if (Value is { } value) Set(value.WithLook(IsDark, TaoCustomPalette.Of(value.BaseLook(_catalog, IsDark))));
        };
        _editor.Children.Add(sameAccent);
        _editor.Children.Add(_reset);
        _editor.Children.Add(Note(TaoText.Get("custom_rest_note")));

        var panel = new StackPanel { Spacing = 8 };
        panel.Children.Add(new TextBlock { Text = TaoText.Get("custom_title"), FontSize = 14 });
        panel.Children.Add(_switch);
        panel.Children.Add(Note(TaoText.Get("custom_use_note")));
        panel.Children.Add(_editor);
        View = panel;

        _switch.Toggled += (_, _) =>
        {
            if (_refreshing) return;
            if (_switch.IsOn) Set((Value ?? _fromCurrentTheme()) with { IsOn = true });
            else TurnOff();
        };
        _look.SelectionChanged += (_, _) => Refresh();
        Refresh();
    }

    private bool IsDark => _look.SelectedIndex == 1;

    /** The look on screen changed with the appearance chosen above. */
    internal void ShowLook(bool dark) => _look.SelectedIndex = dark ? 1 : 0;

    /** Choosing a theme turns custom colours off; the palette stays for the switch. */
    internal void TurnOff()
    {
        if (Value is { IsOn: true } value) Set(value with { IsOn = false });
    }

    private void Set(TaoCustomColours value)
    {
        var wasOn = IsOn;
        Value = value;
        Refresh();
        if (IsOn != wasOn) Changed?.Invoke();
    }

    private static TextBlock Note(string text) => new() { Text = text, FontSize = 12, Opacity = 0.72, TextWrapping = TextWrapping.Wrap };

    /** Every theme with each of its dark variants: picking one starts both looks over from it. */
    private MenuFlyout ThemeMenu()
    {
        var menu = new MenuFlyout();
        foreach (var theme in _catalog.Themes)
        {
            var darkIds = theme.Dark.Count == 0 ? new List<string?> { null } : theme.Dark.Select(variant => (string?)variant.Id).ToList();
            foreach (var darkId in darkIds)
            {
                var item = new MenuFlyoutItem { Text = TaoCustomColours.BaseLabel(theme, darkId) };
                item.Click += (_, _) => Set(TaoCustomColours.From(theme, darkId));
                menu.Items.Add(item);
            }
        }
        return menu;
    }

    private Grid MakeRow(TaoCustomColourRole role)
    {
        var name = TaoText.Get(role switch
        {
            TaoCustomColourRole.Background => "custom_background",
            TaoCustomColourRole.Card => "custom_card",
            TaoCustomColourRole.Surface => "custom_surface",
            TaoCustomColourRole.Border => "custom_border",
            TaoCustomColourRole.Text => "custom_text",
            TaoCustomColourRole.Subtext => "custom_subtext",
            _ => "custom_accent"
        });
        var changed = new Border { Width = 6, Height = 6, CornerRadius = new CornerRadius(3), VerticalAlignment = VerticalAlignment.Center, Background = new SolidColorBrush(Microsoft.UI.Colors.Orange) };
        ToolTipService.SetToolTip(changed, TaoText.Get("custom_changed"));
        var label = new TextBlock { Text = name, VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis };
        var chipSwatch = new Border { Width = 10, Height = 10, CornerRadius = new CornerRadius(2), BorderThickness = new Thickness(0.5), BorderBrush = new SolidColorBrush(Microsoft.UI.Colors.Gray), VerticalAlignment = VerticalAlignment.Center };
        var chipText = new TextBlock { FontSize = 12, VerticalAlignment = VerticalAlignment.Center };
        var chipContent = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
        chipContent.Children.Add(chipSwatch);
        chipContent.Children.Add(chipText);
        var chip = new Border { CornerRadius = new CornerRadius(8), Padding = new Thickness(7, 1, 7, 1), VerticalAlignment = VerticalAlignment.Center, Child = chipContent };
        var hex = new TextBox { Width = 96, MaxLength = 7, FontFamily = new FontFamily("Consolas"), VerticalAlignment = VerticalAlignment.Center };
        AutomationProperties.SetName(hex, name);
        var picker = new ColorPicker { IsAlphaEnabled = false, IsMoreButtonVisible = false };
        var swatch = new Border { Width = 28, Height = 18, CornerRadius = new CornerRadius(3), BorderThickness = new Thickness(1), BorderBrush = new SolidColorBrush(Microsoft.UI.Colors.Gray) };
        var well = new Button { Content = swatch, Padding = new Thickness(6, 5, 6, 5), Flyout = new Flyout { Content = picker } };
        AutomationProperties.SetName(well, name);

        var row = new Row { Role = role, Changed = changed, Chip = chip, ChipSwatch = chipSwatch, ChipText = chipText, Hex = hex, Swatch = swatch, Picker = picker };
        _rows.Add(row);
        picker.ColorChanged += (_, change) =>
        {
            if (!_refreshing) SetColour(role, new TaoRgb(change.NewColor.R, change.NewColor.G, change.NewColor.B));
        };
        hex.LostFocus += (_, _) => ApplyHex(row);
        hex.KeyDown += (_, key) =>
        {
            if (key.Key != VirtualKey.Enter) return;
            key.Handled = true;
            ApplyHex(row);
        };

        var grid = new Grid { ColumnSpacing = 8 };
        foreach (var width in new[] { new GridLength(6), new GridLength(1, GridUnitType.Star), GridLength.Auto, GridLength.Auto, GridLength.Auto })
        {
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = width });
        }
        FrameworkElement[] cells = [changed, label, chip, hex, well];
        for (var column = 0; column < cells.Length; column++)
        {
            Grid.SetColumn(cells[column], column);
            grid.Children.Add(cells[column]);
        }
        return grid;
    }

    private void SetColour(TaoCustomColourRole role, TaoRgb colour)
    {
        if (Value is { } value && value.Look(IsDark).Get(role) != colour) Set(value.WithColour(IsDark, role, colour));
    }

    /** A whole #rrggbb applies; anything else goes back to the colour. */
    private void ApplyHex(Row row)
    {
        if (_refreshing || Value is not { } value) return;
        if (TaoRgb.TryParse(row.Hex.Text, out var colour)) SetColour(row.Role, colour);
        else row.Hex.Text = value.Look(IsDark).Get(row.Role).Hex;
    }

    private void Refresh()
    {
        if (_refreshing) return;
        _refreshing = true;
        try
        {
            _switch.IsOn = IsOn;
            _editor.Visibility = IsOn ? Visibility.Visible : Visibility.Collapsed;
            if (Value is not { } value) return;
            var dark = IsDark;
            var look = value.Look(dark);
            var basis = TaoCustomPalette.Of(value.BaseLook(_catalog, dark));
            var palette = value.Palette(_catalog, dark);
            var theme = _catalog.Find(value.BaseId);
            _base.Text = TaoCustomColours.BaseLabel(theme, value.BaseDarkId);
            _reset.Content = TaoText.Get("custom_reset", theme.Name);
            foreach (var row in _rows)
            {
                var colour = look.Get(row.Role);
                row.Changed.Opacity = colour == basis.Get(row.Role) ? 0 : 1;
                row.Hex.Text = colour.Hex;
                row.Swatch.Background = Brush(colour.Argb());
                row.Picker.Color = MainPage.ToColor(colour.Argb());
                ShowCheck(row, TaoCustomColourCheck.Of(row.Role, palette, dark));
            }
            ShowPreview(TaoThemeTokens.FromPalette(palette, dark));
        }
        finally { _refreshing = false; }
    }

    /** "4.8", or amber "2.1 → 4.6" with a swatch of what the app draws instead. */
    private static void ShowCheck(Row row, TaoCustomColourCheck? check)
    {
        row.Chip.Visibility = check is null ? Visibility.Collapsed : Visibility.Visible;
        if (check is null) return;
        var ratio = TaoCustomColourCheck.RatioText(check.Ratio);
        string help;
        if (check.Adjusted is { } drawn)
        {
            var adjusted = TaoCustomColourCheck.RatioText(check.AdjustedRatio);
            row.ChipSwatch.Visibility = Visibility.Visible;
            row.ChipSwatch.Background = Brush(drawn.Argb());
            row.ChipText.Text = $"{ratio} → {adjusted}";
            row.ChipText.Foreground = Brush(0xFF6B4600u);
            row.Chip.Background = Brush(0xFFFFE7B3u);
            help = TaoText.Get("custom_contrast_adjusted", ratio, adjusted);
        }
        else
        {
            row.ChipSwatch.Visibility = Visibility.Collapsed;
            row.ChipText.Text = ratio;
            row.ChipText.ClearValue(TextBlock.ForegroundProperty);
            row.Chip.Background = Brush(0x24808080u);
            help = TaoText.Get("custom_contrast", ratio);
        }
        ToolTipService.SetToolTip(row.Chip, help);
        AutomationProperties.SetName(row.ChipText, help);
    }

    private static SolidColorBrush Brush(uint argb) => new(MainPage.ToColor(argb));

    /** A small chat drawn through §2.10's derivation: the header, both bubbles, a link and the composer. */
    private void ShowPreview(TaoThemeTokens tokens)
    {
        var name = new TextBlock { Text = TaoText.Get("custom_sample_name"), FontWeight = FontWeights.SemiBold, Foreground = Brush(tokens.IncomingText) };
        var typing = new TextBlock { Text = TaoText.Get("custom_sample_typing"), FontSize = 11, Foreground = Brush(tokens.IncomingSecondary) };
        var names = new StackPanel();
        names.Children.Add(name);
        names.Children.Add(typing);
        var badge = Pill("3", tokens.OnAccent, tokens.AccentFill);
        badge.HorizontalAlignment = HorizontalAlignment.Right;
        badge.VerticalAlignment = VerticalAlignment.Center;
        var headerGrid = new Grid();
        headerGrid.Children.Add(names);
        headerGrid.Children.Add(badge);
        var header = new Border { Padding = new Thickness(12, 8, 12, 8), Background = Brush(tokens.IncomingBubble), BorderBrush = Brush(tokens.Border), BorderThickness = new Thickness(0, 0, 0, 1), Child = headerGrid };

        var day = Pill(TaoText.Get("custom_sample_day"), tokens.OnSoftAccent, tokens.SoftAccent);
        day.HorizontalAlignment = HorizontalAlignment.Center;
        var address = new TextBlock { Foreground = Brush(tokens.IncomingText), TextWrapping = TextWrapping.Wrap };
        address.Inlines.Add(new Run { Text = TaoText.Get("custom_sample_address") + " " });
        address.Inlines.Add(new Run { Text = "maps.example/park", Foreground = Brush(tokens.AccentText), TextDecorations = Windows.UI.Text.TextDecorations.Underline });
        var chat = new StackPanel { Spacing = 6, Margin = new Thickness(12) };
        chat.Children.Add(day);
        chat.Children.Add(Bubble(new TextBlock { Text = TaoText.Get("custom_sample_incoming"), Foreground = Brush(tokens.IncomingText), TextWrapping = TextWrapping.Wrap }, tokens, incoming: true));
        chat.Children.Add(Bubble(new TextBlock { Text = TaoText.Get("custom_sample_outgoing"), Foreground = Brush(tokens.OutgoingText), TextWrapping = TextWrapping.Wrap }, tokens, incoming: false));
        chat.Children.Add(Bubble(address, tokens, incoming: true));

        var composer = new Border
        {
            Margin = new Thickness(12, 0, 12, 12), Padding = new Thickness(12, 6, 12, 6), CornerRadius = new CornerRadius(14), Background = Brush(tokens.Surface),
            Child = new TextBlock { Text = TaoText.Get("custom_sample_composer"), Foreground = Brush(tokens.IncomingSecondary) }
        };
        var content = new StackPanel();
        content.Children.Add(header);
        content.Children.Add(chat);
        content.Children.Add(composer);
        _preview.Background = Brush(tokens.ChatBackground);
        _preview.BorderBrush = Brush(tokens.Border);
        _preview.Child = content;
    }

    private static Border Pill(string text, uint foreground, uint background) => new()
    {
        CornerRadius = new CornerRadius(9), Padding = new Thickness(8, 1, 8, 2), Background = Brush(background),
        Child = new TextBlock { Text = text, FontSize = 11, Foreground = Brush(foreground) }
    };

    private static Border Bubble(TextBlock text, TaoThemeTokens tokens, bool incoming) => new()
    {
        CornerRadius = new CornerRadius(12), Padding = new Thickness(11, 7, 11, 7), Child = text,
        Margin = incoming ? new Thickness(0, 0, 24, 0) : new Thickness(24, 0, 0, 0),
        HorizontalAlignment = incoming ? HorizontalAlignment.Left : HorizontalAlignment.Right,
        Background = Brush(incoming ? tokens.IncomingBubble : tokens.OutgoingBubble),
        BorderBrush = Brush(incoming ? tokens.IncomingStroke : tokens.OutgoingStroke), BorderThickness = new Thickness(1)
    };
}
