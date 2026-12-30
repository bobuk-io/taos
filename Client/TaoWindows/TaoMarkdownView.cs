using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Graphics.Imaging;

namespace TaoWindows;

/**
 * A message's text in a bubble, a thread or a thread's root (docs/client-ui.md §4.9 "Markdown"): selectable, with links that
 * go through one handler. It keeps what it has drawn: when the text grows, as a streamed answer does, only the pieces that
 * changed are made again, so nothing already on screen moves or loses its selection.
 */
public sealed partial class TaoMarkdownView : StackPanel
{
    internal const double FontSize = 14;
    private const int MaxImageSide = 560;
    private static readonly FontFamily Monospaced = new("Cascadia Mono, Consolas");

    public static readonly DependencyProperty TextProperty = DependencyProperty.Register(
        nameof(Text), typeof(string), typeof(TaoMarkdownView), new PropertyMetadata("", (view, _) => ((TaoMarkdownView)view).Refresh()));
    public static readonly DependencyProperty TextBrushProperty = DependencyProperty.Register(
        nameof(TextBrush), typeof(Brush), typeof(TaoMarkdownView), new PropertyMetadata(null, (view, _) => ((TaoMarkdownView)view).Recolor()));
    public static readonly DependencyProperty LinkBrushProperty = DependencyProperty.Register(
        nameof(LinkBrush), typeof(Brush), typeof(TaoMarkdownView), new PropertyMetadata(null, (view, _) => ((TaoMarkdownView)view).Recolor()));

    /** A link the person opened; the page decides what it may do (TaoLinkPolicy). */
    internal static event Action<string>? LinkOpened;
    /** The previews of the account on screen: a tapped remote picture is fetched through them, or null while they are off. */
    internal static TaoLinkPreviewCenter? Pictures { get; set; }
    /** A right click on text with nothing selected: the message's own menu, not the text box's. */
    public event EventHandler<object>? MenuRequested;

    /** One child of this panel and the blocks it draws; text pieces are one box, so a selection runs across paragraphs. */
    private sealed record Piece(UIElement Element, List<TaoMarkdownBlock> Blocks, bool IsText);

    private readonly List<Piece> _pieces = [];
    private TaoMarkdown _document = TaoMarkdown.Empty;
    private (Windows.UI.Color? Text, Windows.UI.Color? Link) _colors;

    public TaoMarkdownView() => Spacing = 6;

    public string Text { get => (string)GetValue(TextProperty); set => SetValue(TextProperty, value ?? ""); }
    /** Null: the theme's own text colour. */
    public Brush? TextBrush { get => (Brush?)GetValue(TextBrushProperty); set => SetValue(TextBrushProperty, value); }
    public Brush? LinkBrush { get => (Brush?)GetValue(LinkBrushProperty); set => SetValue(LinkBrushProperty, value); }

    /** A bubble gets a new brush with every update; only another colour is a change. */
    private void Recolor()
    {
        var colors = ((TextBrush as SolidColorBrush)?.Color, (LinkBrush as SolidColorBrush)?.Color);
        if (colors == _colors) return;
        _colors = colors;
        Children.Clear();
        _pieces.Clear();
        Draw();
    }

    private void Refresh()
    {
        try { _document = TaoMarkdown.Parse(Text ?? "", _document); }
        catch (Exception)
        {
            // Whatever a message holds, its words are shown.
            Children.Clear();
            _pieces.Clear();
            _document = TaoMarkdown.Empty;
            Children.Add(new TextBlock { Text = Text, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true });
            return;
        }
        if (_pieces.Count == 0) Children.Clear();
        Draw();
    }

    private void Draw()
    {
        var wanted = new List<List<TaoMarkdownBlock>>();
        foreach (var block in _document.Blocks)
        {
            if (IsText(block) && wanted.Count > 0 && IsText(wanted[^1][^1])) wanted[^1].Add(block);
            else wanted.Add([block]);
        }

        var index = 0;
        for (; index < wanted.Count && index < _pieces.Count; index++)
        {
            var piece = _pieces[index];
            var blocks = wanted[index];
            if (piece.Blocks.Count == blocks.Count && piece.Blocks.Zip(blocks).All(pair => pair.First.SameAs(pair.Second))) continue;
            if (piece.Blocks[0] is TaoMarkdownBlock.Code && blocks[0] is TaoMarkdownBlock.Code grown && CodeText(piece.Element) is { } code)
            {
                code.Text = grown.Text; // A block of code still being written.
                piece.Blocks[0] = grown;
                continue;
            }
            if (!piece.IsText || !IsText(blocks[0])) break;
            UpdateText((RichTextBlock)piece.Element, piece.Blocks, blocks);
        }
        while (_pieces.Count > index)
        {
            Children.RemoveAt(_pieces.Count - 1);
            _pieces.RemoveAt(_pieces.Count - 1);
        }
        for (; index < wanted.Count; index++)
        {
            var blocks = wanted[index];
            var element = IsText(blocks[0]) ? DrawText(blocks) : DrawBlock(blocks[0]);
            if (blocks[0] is TaoMarkdownBlock.ListItem && index > 0 && wanted[index - 1][0] is TaoMarkdownBlock.ListItem && element is FrameworkElement item)
                item.Margin = new Thickness(item.Margin.Left, -4, 0, 0); // One list's items stand close together.
            _pieces.Add(new(element, blocks, IsText(blocks[0])));
            Children.Add(element);
        }
    }

    private static bool IsText(TaoMarkdownBlock block) => block is TaoMarkdownBlock.Paragraph or TaoMarkdownBlock.Heading;

    // ---- text ----

    private RichTextBlock NewTextBox()
    {
        var box = new RichTextBlock { FontSize = FontSize, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
        if (TextBrush is { } brush) box.Foreground = brush;
        box.ContextMenuOpening += (_, args) =>
        {
            if (!string.IsNullOrEmpty(box.SelectedText)) return; // The text's own Copy, for what is selected.
            args.Handled = true;
            MenuRequested?.Invoke(this, box);
        };
        return box;
    }

    private RichTextBlock DrawText(IReadOnlyList<TaoMarkdownBlock> blocks)
    {
        var box = NewTextBox();
        foreach (var block in blocks) box.Blocks.Add(DrawParagraph(block, first: box.Blocks.Count == 0));
        return box;
    }

    private void UpdateText(RichTextBlock box, List<TaoMarkdownBlock> drawn, List<TaoMarkdownBlock> wanted)
    {
        var same = 0;
        while (same < drawn.Count && same < wanted.Count && drawn[same].SameAs(wanted[same])) same++;
        while (box.Blocks.Count > same) box.Blocks.RemoveAt(box.Blocks.Count - 1);
        for (var index = same; index < wanted.Count; index++) box.Blocks.Add(DrawParagraph(wanted[index], first: index == 0));
        drawn.Clear();
        drawn.AddRange(wanted);
    }

    private Paragraph DrawParagraph(TaoMarkdownBlock block, bool first)
    {
        var paragraph = new Paragraph { Margin = new Thickness(0, first ? 0 : 6, 0, 0) };
        if (block is TaoMarkdownBlock.Heading heading)
        {
            paragraph.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
            paragraph.FontSize = heading.Level switch { 1 => FontSize * 1.3, 2 => FontSize * 1.12, _ => FontSize };
            AddRuns(paragraph.Inlines, heading.Runs, paragraph.FontSize);
        }
        else AddRuns(paragraph.Inlines, ((TaoMarkdownBlock.Paragraph)block).Runs, FontSize);
        return paragraph;
    }

    private RichTextBlock DrawLine(IReadOnlyList<TaoTextRun> runs, bool bold = false)
    {
        var box = NewTextBox();
        var paragraph = new Paragraph();
        if (bold) paragraph.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
        AddRuns(paragraph.Inlines, runs, FontSize);
        box.Blocks.Add(paragraph);
        return box;
    }

    private void AddRuns(InlineCollection inlines, IReadOnlyList<TaoTextRun> runs, double size)
    {
        Hyperlink? link = null;
        string? address = null;
        foreach (var run in runs)
        {
            var text = new Run { Text = run.Text };
            if (run.Style.HasFlag(TaoTextStyle.Bold)) text.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
            if (run.Style.HasFlag(TaoTextStyle.Italic)) text.FontStyle = Windows.UI.Text.FontStyle.Italic;
            if (run.Style.HasFlag(TaoTextStyle.Strike)) text.TextDecorations = Windows.UI.Text.TextDecorations.Strikethrough;
            if (run.Style.HasFlag(TaoTextStyle.Code)) { text.FontFamily = Monospaced; text.FontSize = size * 0.94; }
            if (run.Link is null) { link = null; address = null; inlines.Add(text); continue; }
            if (link is null || address != run.Link)
            {
                address = run.Link;
                link = NewLink(run.Link);
                inlines.Add(link);
            }
            link.Inlines.Add(text);
        }
    }

    private Hyperlink NewLink(string address)
    {
        var link = new Hyperlink();
        if (LinkBrush is { } brush) link.Foreground = brush;
        // The words of a link are its author's; where it goes is said before it is opened.
        ToolTipService.SetToolTip(link, address);
        link.Click += (_, _) => LinkOpened?.Invoke(address);
        return link;
    }

    // ---- everything else ----

    private UIElement DrawBlock(TaoMarkdownBlock block) => block switch
    {
        TaoMarkdownBlock.ListItem item => DrawListItem(item),
        TaoMarkdownBlock.Quote quote => DrawQuote(quote),
        TaoMarkdownBlock.Code code => DrawCode(code.Text),
        TaoMarkdownBlock.Table table => DrawTable(table),
        TaoMarkdownBlock.Image image => DrawImage(image.Picture),
        TaoMarkdownBlock.Rule => new Border { Height = 1, Background = Tint(0x40), HorizontalAlignment = HorizontalAlignment.Stretch },
        _ => DrawText([block]),
    };

    private Grid DrawListItem(TaoMarkdownBlock.ListItem item)
    {
        var row = new Grid { Margin = new Thickness(item.Depth * 14, 0, 0, 0) };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto, MinWidth = 18 });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        var marker = new TextBlock { Text = item.Marker, FontSize = FontSize, Margin = new Thickness(0, 0, 6, 0) };
        if (TextBrush is { } brush) marker.Foreground = brush;
        var words = DrawLine(item.Runs);
        Grid.SetColumn(words, 1);
        row.Children.Add(marker);
        row.Children.Add(words);
        return row;
    }

    private Border DrawQuote(TaoMarkdownBlock.Quote quote)
    {
        var inside = new StackPanel { Spacing = 4 };
        foreach (var block in quote.Blocks) inside.Children.Add(IsText(block) ? DrawText([block]) : DrawBlock(block));
        return new Border { BorderBrush = Tint(0x99, LinkBrush), BorderThickness = new Thickness(3, 0, 0, 0), Padding = new Thickness(10, 0, 0, 0), Child = inside };
    }

    private Border DrawCode(string code)
    {
        var text = new TextBlock
        {
            Text = code,
            FontFamily = Monospaced,
            FontSize = 13,
            TextWrapping = TextWrapping.NoWrap,
            IsTextSelectionEnabled = true,
        };
        if (TextBrush is { } brush) text.Foreground = brush;
        return new Border { CornerRadius = new CornerRadius(8), Background = Tint(0x14), Child = Sideways(text, new Thickness(12, 8, 12, 8)) };
    }

    private static TextBlock? CodeText(UIElement drawn) =>
        drawn is Border { Child: ScrollViewer { Content: Grid { Children.Count: > 0 } body } } ? body.Children[0] as TextBlock : null;

    private ScrollViewer DrawTable(TaoMarkdownBlock.Table table)
    {
        var grid = new Grid();
        for (var column = 0; column < table.Rows[0].Count; column++) grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        for (var row = 0; row < table.Rows.Count; row++)
        {
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            for (var column = 0; column < table.Rows[row].Count; column++)
            {
                var words = DrawLine(table.Rows[row][column], bold: row == 0);
                words.MaxWidth = 240;
                var cell = new Border { Padding = new Thickness(8, 5, 8, 5), Child = words };
                if (row == 0) cell.Background = Tint(0x14);
                Grid.SetRow(cell, row);
                Grid.SetColumn(cell, column);
                grid.Children.Add(cell);
            }
        }
        return Sideways(grid, default);
    }

    /** Scrolls sideways inside the bubble; the wheel still scrolls the chat, which a sideways scroller would otherwise keep. */
    private static ScrollViewer Sideways(FrameworkElement content, Thickness padding)
    {
        var body = new Grid { Padding = padding, Background = new SolidColorBrush(Microsoft.UI.Colors.Transparent) };
        body.Children.Add(content);
        var scroller = new ScrollViewer
        {
            HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollMode = ScrollMode.Auto,
            VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
            VerticalScrollMode = ScrollMode.Disabled,
            Content = body,
        };
        body.PointerWheelChanged += (_, args) =>
        {
            var wheel = args.GetCurrentPoint(body).Properties;
            if (wheel.IsHorizontalMouseWheel || args.KeyModifiers.HasFlag(Windows.System.VirtualKeyModifiers.Shift)) return;
            for (var parent = VisualTreeHelper.GetParent(scroller); parent is not null; parent = VisualTreeHelper.GetParent(parent))
            {
                if (parent is not ScrollViewer chat) continue;
                chat.ChangeView(null, chat.VerticalOffset - wheel.MouseWheelDelta, null);
                args.Handled = true;
                return;
            }
        };
        return scroller;
    }

    /** docs/client.md "Inline images": only a picture written into the message is drawn; a remote one waits for a click. */
    private UIElement DrawImage(TaoMarkdownImage picture)
    {
        if (picture.RemoteHost is { } host)
        {
            var show = new Button
            {
                Content = new TextBlock { Text = TaoText.Get("image_show_remote", host), FontSize = 12, TextWrapping = TextWrapping.Wrap },
                Padding = new Thickness(10, 6, 10, 6),
            };
            ToolTipService.SetToolTip(show, picture.Address);
            var place = new Border { CornerRadius = new CornerRadius(12), HorizontalAlignment = HorizontalAlignment.Left, Child = show };
            if (Pictures?.TappedPicture(picture.Address) is { } held) _ = LoadAsync(place, picture, () => held);
            show.Click += async (_, _) =>
            {
                // With link previews off this PC fetches nothing itself: the browser opens the address.
                if (Pictures is not { Allowed: true } pictures) { LinkOpened?.Invoke(picture.Address); return; }
                show.IsEnabled = false;
                byte[]? bytes = null;
                try { bytes = await pictures.TapPictureAsync(picture.Address); }
                catch (Exception) { /* Said in its place. */ }
                await LoadAsync(place, picture, () => bytes);
            };
            return place;
        }
        var holder = new Border { CornerRadius = new CornerRadius(12), HorizontalAlignment = HorizontalAlignment.Left };
        _ = LoadAsync(holder, picture, picture.Bytes);
        return holder;
    }

    private async Task LoadAsync(Border holder, TaoMarkdownImage picture, Func<byte[]?> read)
    {
        try
        {
            var bytes = await Task.Run(read) ?? throw new FormatException();
            using var stream = await TaoMediaImages.ToStreamAsync(bytes);
            var decoder = await BitmapDecoder.CreateAsync(stream);
            var bitmap = new BitmapImage();
            if (decoder.PixelWidth > MaxImageSide * 2) bitmap.DecodePixelWidth = MaxImageSide * 2;
            stream.Seek(0);
            await bitmap.SetSourceAsync(stream);
            var image = new Image
            {
                Source = bitmap,
                Stretch = Stretch.Uniform,
                MaxWidth = Math.Min(MaxImageSide, decoder.OrientedPixelWidth),
                MaxHeight = Math.Min(MaxImageSide, decoder.OrientedPixelHeight),
            };
            AutomationProperties.SetName(image, picture.AltText.Length > 0 ? picture.AltText : TaoText.Get("notif_photo"));
            holder.Child = image;
        }
        catch (Exception)
        {
            var missing = new TextBlock { Text = TaoText.Get("image_unavailable"), FontSize = 12, Opacity = 0.8 };
            if (TextBrush is { } brush) missing.Foreground = brush;
            holder.Child = missing;
        }
    }

    /** The bubble's text colour, faint: a background that reads on a light and a dark bubble alike. */
    private Brush Tint(byte alpha, Brush? of = null)
    {
        if ((of ?? TextBrush) is SolidColorBrush { Color: var color }) return new SolidColorBrush(Windows.UI.Color.FromArgb(alpha, color.R, color.G, color.B));
        return new SolidColorBrush(Windows.UI.Color.FromArgb(alpha, 0x80, 0x80, 0x80));
    }
}
