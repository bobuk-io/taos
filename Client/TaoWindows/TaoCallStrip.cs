using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;

namespace TaoWindows;

/** "Shared during the call" on the call's card: one row of small tiles, the newest on the right. */
internal sealed partial class TaoCallStrip : Grid
{
    private const double Side = 56;
    private readonly MainPage _page;
    private readonly StackPanel _tiles = new() { Orientation = Orientation.Horizontal, Spacing = 6 };
    private readonly ScrollViewer _scroll;
    private IReadOnlyList<TaoCallArtifact> _shown = [];

    internal TaoCallStrip(MainPage page)
    {
        _page = page;
        ColumnSpacing = 8;
        ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        _scroll = new ScrollViewer
        {
            Content = _tiles,
            HorizontalScrollMode = ScrollMode.Auto, HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            VerticalScrollMode = ScrollMode.Disabled, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
        };
        // Once the new tiles are measured the row goes to its end.
        _tiles.SizeChanged += (_, _) => _scroll.ChangeView(_scroll.ScrollableWidth, null, null);
        SetColumn(_scroll, 1);
        Children.Add(new TextBlock { Text = TaoText.Get("call_shared"), FontSize = 11, Opacity = 0.8, Width = 72, TextWrapping = TextWrapping.Wrap, VerticalAlignment = VerticalAlignment.Center });
        Children.Add(_scroll);
        Visibility = Visibility.Collapsed;
    }

    internal void Refresh(IReadOnlyList<TaoCallArtifact> artifacts)
    {
        if (ReferenceEquals(artifacts, _shown)) return; // The clock of the card asks every second.
        _shown = artifacts;
        Visibility = artifacts.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        _tiles.Children.Clear();
        foreach (var artifact in artifacts)
        {
            foreach (var tile in artifact.Tiles) _tiles.Children.Add(Tile(artifact, tile));
            if (artifact.Hidden == 0) continue;
            var more = new HyperlinkButton { Content = TaoText.Get("call_shared_more", artifact.Hidden), VerticalAlignment = VerticalAlignment.Center };
            ToolTipService.SetToolTip(more, TaoText.Get("call_show_in_chat"));
            more.Click += async (_, _) => await _page.ShowInChatAsync(artifact.ContactId, artifact.MessageId);
            _tiles.Children.Add(more);
        }
        AutomationProperties.SetName(_tiles, TaoText.Get("call_shared_count", artifacts.Sum(artifact => artifact.Tiles.Count + artifact.Hidden)));
    }

    private Button Tile(TaoCallArtifact artifact, TaoCallTile tile)
    {
        var button = new Button { Height = Side, Padding = new Thickness(0), CornerRadius = new CornerRadius(8) };
        AutomationProperties.SetName(button, tile.Detail is null ? tile.Label : tile.Label + ", " + tile.Detail);
        ToolTipService.SetToolTip(button, tile.Label);
        button.Click += async (_, _) => await _page.OpenCallTileAsync(artifact, tile);
        button.ContextFlyout = _page.CallTileMenu(artifact, tile);
        if (tile.Kind is TaoCallTileKind.Image or TaoCallTileKind.RemoteImage)
        {
            button.Width = Side;
            button.Content = new FontIcon { Glyph = tile.Glyph, FontSize = 18 };
            ShowPicture(button, artifact, tile);
            return button;
        }
        button.Width = 120;
        button.HorizontalContentAlignment = HorizontalAlignment.Left;
        var words = new StackPanel { Margin = new Thickness(8, 0, 8, 0), Width = 100 };
        words.Children.Add(new FontIcon { Glyph = tile.Glyph, FontSize = 12, HorizontalAlignment = HorizontalAlignment.Left });
        words.Children.Add(new TextBlock { Text = tile.Label, FontSize = 12, TextTrimming = TextTrimming.CharacterEllipsis });
        if (tile.Detail is { } detail) words.Children.Add(new TextBlock { Text = detail, FontSize = 10, Opacity = 0.8, TextTrimming = TextTrimming.CharacterEllipsis });
        button.Content = words;
        return button;
    }

    private async void ShowPicture(Button button, TaoCallArtifact artifact, TaoCallTile tile)
    {
        if (await _page.CallTilePictureAsync(artifact, tile) is { } picture)
            button.Content = new Image { Source = picture, Width = Side, Height = Side, Stretch = Stretch.UniformToFill };
    }
}
