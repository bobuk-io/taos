using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace TaoWindows;

/** The thread window's content: what is shown and what is being written; what is done with it is the page's (MainPage.ThreadWindow.cs). */
public sealed partial class TaoThreadView : UserControl
{
    public TaoThreadView()
    {
        InitializeComponent();
        Replies.ItemsSource = Rows;
        Tray.ItemsSource = Staged;
    }

    internal string ContactId { get; init; } = "";
    /** Any id of the root at first, its stored one once it was read. */
    internal string RootId { get; set; } = "";
    /** All the ids the root goes by. */
    internal HashSet<string> RootIds { get; } = new(StringComparer.Ordinal);
    /** The chat's version the rows were read at. */
    internal long? Version { get; set; }

    internal ObservableCollection<TaoMessageViewModel> Rows { get; } = [];
    internal ObservableCollection<TaoStagedAttachmentViewModel> Staged { get; } = [];
    internal List<(string Token, string AccountId)> Mentions { get; } = [];
    internal TaoReplyTo? Reply { get; private set; }

    internal Grid Area => Surface;
    internal ListView List => Replies;
    internal ItemsControl TrayItems => Tray;
    internal TextBox Box => Composer;
    internal Button SendButton => Send;
    internal string Status { set => StatusLine.Text = value; }

    /** The quote bar was closed. */
    internal event Action? QuoteCancelled;

    internal void ShowRoot(string text)
    {
        if (RootMessage.Text != text) RootMessage.Text = text;
    }

    internal void SetReply(TaoReplyTo? reply, string author = "", string line = "")
    {
        Reply = reply;
        QuoteAuthor.Text = author;
        QuoteText.Text = line;
        QuoteBar.Visibility = reply is null ? Visibility.Collapsed : Visibility.Visible;
    }

    private void CancelQuote_Click(object sender, RoutedEventArgs args)
    {
        SetReply(null);
        QuoteCancelled?.Invoke();
    }
}
