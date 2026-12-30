using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;
using Windows.UI.ViewManagement;

namespace TaoWindows;

/**
 * A bubble's text (docs/client-ui.md §4.9.2): a long one shows its first five lines, the last fading into the bubble, over
 * Show More. It decides while it is measured, when the bubble's real width is known, so a row has its height before it is drawn.
 */
public sealed partial class TaoFoldingText : StackPanel
{
    public static readonly DependencyProperty TextProperty = DependencyProperty.Register(
        nameof(Text), typeof(string), typeof(TaoFoldingText), new PropertyMetadata("", (view, _) => ((TaoFoldingText)view).Changed()));
    public static readonly DependencyProperty IsOpenProperty = DependencyProperty.Register(
        nameof(IsOpen), typeof(bool), typeof(TaoFoldingText), new PropertyMetadata(false, (view, _) => ((TaoFoldingText)view).Changed()));
    public static readonly DependencyProperty TextBrushProperty = DependencyProperty.Register(
        nameof(TextBrush), typeof(Brush), typeof(TaoFoldingText), new PropertyMetadata(null, (view, _) => ((TaoFoldingText)view).Recolor()));
    public static readonly DependencyProperty LinkBrushProperty = DependencyProperty.Register(
        nameof(LinkBrush), typeof(Brush), typeof(TaoFoldingText), new PropertyMetadata(null, (view, _) => ((TaoFoldingText)view).Recolor()));
    public static readonly DependencyProperty FillBrushProperty = DependencyProperty.Register(
        nameof(FillBrush), typeof(Brush), typeof(TaoFoldingText), new PropertyMetadata(null, (view, _) => ((TaoFoldingText)view).Recolor()));
    public static readonly DependencyProperty UnderBrushProperty = DependencyProperty.Register(
        nameof(UnderBrush), typeof(Brush), typeof(TaoFoldingText), new PropertyMetadata(null, (view, _) => ((TaoFoldingText)view).Recolor()));

    private static readonly UISettings Device = new();
    private static (double Scale, double FontSize, double LineHeight) _type;

    private readonly TaoMarkdownView _words = new() { VerticalAlignment = VerticalAlignment.Top };
    private readonly Border _fade = new() { VerticalAlignment = VerticalAlignment.Bottom, IsHitTestVisible = false };
    private readonly Grid _window = new();
    private readonly FontIcon _chevron = new() { FontSize = 10 };
    private readonly TextBlock _label = new() { FontSize = 12 };
    private readonly HyperlinkButton _toggle;
    private bool _changed = true;
    private double _width;
    private double _lineHeight;

    /** As on TaoMarkdownView: a right click on text with nothing selected. */
    public event EventHandler<object>? MenuRequested;
    /** Show More or Show Less; the page keeps what is open and where the list stands. */
    public event EventHandler<object>? FoldToggled;

    public TaoFoldingText()
    {
        _words.MenuRequested += (_, args) => MenuRequested?.Invoke(this, args);
        _window.Children.Add(_words);
        _window.Children.Add(_fade);
        var line = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        line.Children.Add(_chevron);
        line.Children.Add(_label);
        _toggle = new HyperlinkButton { Content = line, Padding = new Thickness(0, 4, 8, 4), Visibility = Visibility.Collapsed };
        _toggle.Click += (_, _) => Toggle();
        Children.Add(_window);
        Children.Add(_toggle);
    }

    public string Text { get => (string)GetValue(TextProperty); set => SetValue(TextProperty, value ?? ""); }
    public bool IsOpen { get => (bool)GetValue(IsOpenProperty); set => SetValue(IsOpenProperty, value); }
    /** Null: the theme's own text colour. */
    public Brush? TextBrush { get => (Brush?)GetValue(TextBrushProperty); set => SetValue(TextBrushProperty, value); }
    public Brush? LinkBrush { get => (Brush?)GetValue(LinkBrushProperty); set => SetValue(LinkBrushProperty, value); }
    /** The bubble's fill, which the last line fades into; UnderBrush is what shows through a translucent one. */
    public Brush? FillBrush { get => (Brush?)GetValue(FillBrushProperty); set => SetValue(FillBrushProperty, value); }
    public Brush? UnderBrush { get => (Brush?)GetValue(UnderBrushProperty); set => SetValue(UnderBrushProperty, value); }

    private bool IsLong { get; set; }
    private bool IsFolded => IsLong && !IsOpen;

    private void Toggle() => FoldToggled?.Invoke(this, this);

    private void Changed()
    {
        _changed = true;
        InvalidateMeasure();
    }

    protected override Size MeasureOverride(Size availableSize)
    {
        var (_, fontSize, lineHeight) = BodyType();
        if (_changed || _width != availableSize.Width || _lineHeight != lineHeight)
        {
            _changed = false;
            _width = availableSize.Width;
            _lineHeight = lineHeight;
            Fold(TaoLongText.Columns(availableSize.Width, fontSize), lineHeight);
        }
        return base.MeasureOverride(availableSize);
    }

    private void Fold(int columns, double lineHeight)
    {
        IsLong = TaoLongText.IsLong(Text, columns);
        var height = lineHeight * TaoLongText.FoldedLines;
        _words.Text = IsFolded ? TaoLongText.Beginning(Text, columns) : Text;
        _window.MaxHeight = IsFolded ? height : double.PositiveInfinity;
        _window.Clip = IsFolded ? new RectangleGeometry { Rect = new Rect(0, 0, 100_000, height) } : null;
        _fade.Height = lineHeight;
        _fade.Visibility = IsFolded ? Visibility.Visible : Visibility.Collapsed;
        _toggle.Visibility = IsLong ? Visibility.Visible : Visibility.Collapsed;
        _chevron.Glyph = IsOpen ? "\uE70E" : "\uE70D";
        _label.Text = TaoText.Get(IsOpen ? "long_text_less" : "long_text_more");
        AutomationProperties.SetName(_toggle, _label.Text);
    }

    /** The body text's size and line height, with the text size chosen in Windows' accessibility settings. */
    private static (double Scale, double FontSize, double LineHeight) BodyType()
    {
        var scale = Device.TextScaleFactor;
        if (_type.Scale == scale) return _type;
        static double Height(bool scaled)
        {
            var line = new TextBlock { Text = "0", FontSize = TaoMarkdownView.FontSize, IsTextScaleFactorEnabled = scaled };
            line.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
            return line.DesiredSize.Height;
        }
        var height = Height(scaled: true);
        return _type = (scale, TaoMarkdownView.FontSize * height / Height(scaled: false), height);
    }

    private void Recolor()
    {
        _words.TextBrush = TextBrush;
        _words.LinkBrush = LinkBrush;
        if (LinkBrush is { } link) _chevron.Foreground = _label.Foreground = link;
        if (FillBrush is not SolidColorBrush { Color: var fill }) { _fade.Background = null; return; }
        if (fill.A < 255 && UnderBrush is SolidColorBrush { Color: var under })
        {
            byte Mix(byte over, byte below) => (byte)((over * fill.A + below * (255 - fill.A)) / 255);
            fill = Windows.UI.Color.FromArgb(255, Mix(fill.R, under.R), Mix(fill.G, under.G), Mix(fill.B, under.B));
        }
        var fade = new LinearGradientBrush { StartPoint = new Point(0, 0), EndPoint = new Point(0, 1) };
        // From the same colour, clear: a "transparent" of another one would show as a haze.
        fade.GradientStops.Add(new GradientStop { Color = Windows.UI.Color.FromArgb(0, fill.R, fill.G, fill.B), Offset = 0 });
        fade.GradientStops.Add(new GradientStop { Color = fill, Offset = 1 });
        _fade.Background = fade;
    }

    protected override AutomationPeer OnCreateAutomationPeer() => new Peer(this);

    /** A screen reader is given the whole of a long text, folded or not, and opens or folds it. */
    private sealed partial class Peer(TaoFoldingText text) : FrameworkElementAutomationPeer(text), IExpandCollapseProvider
    {
        private TaoFoldingText View => (TaoFoldingText)Owner;

        protected override string GetClassNameCore() => nameof(TaoFoldingText);
        protected override string GetNameCore() => View.IsLong ? View.Text : base.GetNameCore();
        protected override AutomationControlType GetAutomationControlTypeCore() => View.IsFolded ? AutomationControlType.Text : AutomationControlType.Group;
        protected override bool IsControlElementCore() => View.IsLong;
        protected override bool IsContentElementCore() => View.IsLong;
        protected override object? GetPatternCore(PatternInterface patternInterface) =>
            patternInterface == PatternInterface.ExpandCollapse && View.IsLong ? this : base.GetPatternCore(patternInterface);

        /** Folded: the links in view and Show More, without the beginning of the text a second time. */
        protected override IList<AutomationPeer> GetChildrenCore()
        {
            var children = base.GetChildrenCore() ?? [];
            if (!View.IsFolded) return children;
            return children.SelectMany(child => child is FrameworkElementAutomationPeer { Owner: RichTextBlock or TextBlock } ? child.GetChildren() ?? [] : [child]).ToList();
        }

        public ExpandCollapseState ExpandCollapseState => View.IsOpen ? ExpandCollapseState.Expanded : ExpandCollapseState.Collapsed;
        public void Expand() { if (View.IsFolded) View.Toggle(); }
        public void Collapse() { if (View.IsLong && View.IsOpen) View.Toggle(); }
    }
}
