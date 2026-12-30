using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;

namespace TaoWindows;

/** What a row gives its card: the link, where its preview comes from, and the bubble's colours. */
internal sealed record TaoPreviewRequest(string Url, TaoLinkPreviewCenter Center, Brush Text, Brush Accent, Action<string, bool> Open);

/**
 * docs/client-ui.md §4.9.1: the card of a link in a bubble. Nothing is asked for before the row is really on screen, a row
 * that leaves takes its request back, and there is no card until there is something to show.
 */
public sealed partial class TaoLinkPreviewCard : Grid
{
    public static readonly DependencyProperty RequestProperty = DependencyProperty.Register(
        nameof(Request), typeof(object), typeof(TaoLinkPreviewCard), new PropertyMetadata(null, (card, _) => ((TaoLinkPreviewCard)card).Restart()));

    /** A TaoPreviewRequest, or null for no card. */
    public object? Request { get => GetValue(RequestProperty); set => SetValue(RequestProperty, value); }

    private TaoPreviewRequest? _shown;
    private TaoLinkPreviewCenter? _listening;
    private CancellationTokenSource? _waiting;
    private bool _onScreen;

    public TaoLinkPreviewCard()
    {
        MinHeight = 1; // An empty element has no place in the viewport to tell of.
        Unloaded += (_, _) => { _onScreen = false; Leave(); };
        EffectiveViewportChanged += (_, args) =>
        {
            var visible = args.BringIntoViewDistanceY < Math.Max(1, ActualHeight) && args.EffectiveViewport is { Width: > 0, Height: > 0 };
            if (visible == _onScreen) return;
            _onScreen = visible;
            if (visible) Enter(); else Leave();
        };
    }

    private void Restart()
    {
        var request = Request as TaoPreviewRequest;
        if (request?.Url == _shown?.Url && ReferenceEquals(request?.Center, _shown?.Center)
            && Same(request?.Text, _shown?.Text) && Same(request?.Accent, _shown?.Accent)) { _shown = request; return; }
        var another = request?.Url != _shown?.Url || !ReferenceEquals(request?.Center, _shown?.Center);
        _shown = request;
        if (another) Leave();
        Draw();
        if (another && _onScreen) Enter();
    }

    private static bool Same(Brush? one, Brush? other) => (one as SolidColorBrush)?.Color == (other as SolidColorBrush)?.Color;

    private async void Enter()
    {
        if (_shown is not { } request || _waiting is not null) return;
        var waiting = _waiting = new CancellationTokenSource();
        _listening = request.Center;
        _listening.Changed += Preview_Changed;
        try
        {
            await Task.Delay(300, waiting.Token); // Rows that only fly past ask for nothing; neither does a link still being streamed.
            await request.Center.LoadAsync(request.Url, waiting.Token);
        }
        catch (OperationCanceledException) { }
        catch (Exception) { /* No card. */ }
    }

    private void Leave()
    {
        if (_listening is not null) _listening.Changed -= Preview_Changed;
        _listening = null;
        _waiting?.Cancel();
        _waiting = null;
    }

    private void Preview_Changed(string url) { if (url == _shown?.Url) Draw(); }

    private void Draw()
    {
        Children.Clear();
        ColumnDefinitions.Clear();
        if (_shown is not { } request || request.Center.Get(request.Url) is not { Showable: true } preview) return;
        ColumnSpacing = 8;
        MinWidth = 240;
        ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        Children.Add(new Border { Width = 3, CornerRadius = new CornerRadius(1.5), Background = request.Accent, Opacity = 0.7 });
        var card = preview.IsYouTube ? YouTube(request, preview) : Link(request, preview);
        SetColumn(card, 1);
        Children.Add(card);
    }

    private static Button Press(UIElement content, string name, Action act)
    {
        var button = new Button
        {
            Content = content, Padding = new Thickness(0), BorderThickness = new Thickness(0), Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent),
            HorizontalAlignment = HorizontalAlignment.Stretch, HorizontalContentAlignment = HorizontalAlignment.Stretch,
        };
        AutomationProperties.SetName(button, name);
        button.Click += (_, _) => act();
        return button;
    }

    private static FrameworkElement Link(TaoPreviewRequest request, TaoLinkPreview preview)
    {
        var host = TaoLinkCandidate.DisplayHost(preview.Url);
        var words = new StackPanel { Spacing = 2 };
        words.Children.Add(Line(host, 12, request.Accent, 1, bold: true));
        if (preview.Title is { } title) words.Children.Add(Line(title, 14, request.Text, 2, bold: true));
        if (preview.Description is { } description) words.Children.Add(Line(description, 12, request.Text, 3, opacity: 0.75));
        FrameworkElement content = words;
        if (preview.Image is { } image)
        {
            if (preview.WideImage)
            {
                var stack = new StackPanel { Spacing = 4 };
                stack.Children.Add(Picture(image, double.NaN, Math.Min(180, 440.0 * preview.ImageHeight / preview.ImageWidth)));
                stack.Children.Add(words);
                content = stack;
            }
            else
            {
                var row = new Grid { ColumnSpacing = 8 };
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                row.Children.Add(words);
                var thumbnail = Picture(image, 56, 56);
                thumbnail.VerticalAlignment = VerticalAlignment.Top;
                SetColumn(thumbnail, 1);
                row.Children.Add(thumbnail);
                content = row;
            }
        }
        return Press(content, preview.Title is { } named ? TaoText.Get("link_preview_a11y", named, host) : host, () => request.Open(request.Url, false));
    }

    private static FrameworkElement YouTube(TaoPreviewRequest request, TaoLinkPreview preview)
    {
        var domain = preview.Author is { } author ? "YouTube · " + author : "YouTube";
        var panel = new StackPanel { Spacing = 4 };
        if (!preview.Unavailable)
        {
            var tile = new Grid { Height = 214, CornerRadius = new CornerRadius(8), Background = new SolidColorBrush(Windows.UI.Color.FromArgb(255, 31, 31, 31)) };
            if (preview.Image is { } image) tile.Children.Add(Picture(image, double.NaN, double.NaN));
            tile.Children.Add(new Border
            {
                Width = 46, Height = 46, CornerRadius = new CornerRadius(23), Background = Shade(), HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center,
                Child = new FontIcon { Glyph = "\uE768", FontSize = 18, Foreground = new SolidColorBrush(Microsoft.UI.Colors.White) },
            });
            if (TaoYouTubeLink.Parse(preview.Url)?.StartLabel is { } start)
                tile.Children.Add(new Border
                {
                    Margin = new Thickness(6), Padding = new Thickness(6, 2, 6, 2), CornerRadius = new CornerRadius(8), Background = Shade(),
                    HorizontalAlignment = HorizontalAlignment.Left, VerticalAlignment = VerticalAlignment.Bottom,
                    Child = new TextBlock { Text = start, FontSize = 11, Foreground = new SolidColorBrush(Microsoft.UI.Colors.White) },
                });
            panel.Children.Add(Press(tile, TaoText.Get("youtube_a11y", preview.Title ?? domain), () => request.Open(request.Url, true)));
        }
        panel.Children.Add(Line(domain, 12, request.Accent, 1, bold: true));
        if (preview.Unavailable) panel.Children.Add(Line(TaoText.Get("youtube_unavailable"), 14, request.Text, 2, bold: true));
        else if (preview.Title is { } title) panel.Children.Add(Press(Line(title, 14, request.Text, 2, bold: true), title, () => request.Open(request.Url, false)));
        return panel;
    }

    private static SolidColorBrush Shade() => new(Windows.UI.Color.FromArgb(160, 0, 0, 0));

    private static TextBlock Line(string text, double size, Brush brush, int lines, bool bold = false, double opacity = 1) => new()
    {
        Text = text, FontSize = size, Foreground = brush, MaxLines = lines, Opacity = opacity, TextWrapping = TextWrapping.Wrap, TextTrimming = TextTrimming.CharacterEllipsis,
        FontWeight = bold ? Microsoft.UI.Text.FontWeights.SemiBold : Microsoft.UI.Text.FontWeights.Normal,
    };

    internal static Border Picture(byte[] jpeg, double width, double height)
    {
        var image = new Image { Stretch = Stretch.UniformToFill, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
        _ = LoadAsync(image, jpeg);
        return new Border { Width = width, Height = height, CornerRadius = new CornerRadius(8), Child = image };
    }

    private static async Task LoadAsync(Image image, byte[] jpeg)
    {
        try
        {
            using var stream = await TaoMediaImages.ToStreamAsync(jpeg);
            var bitmap = new BitmapImage();
            await bitmap.SetSourceAsync(stream);
            image.Source = bitmap;
        }
        catch (Exception) { /* The card stands without it. */ }
    }
}
