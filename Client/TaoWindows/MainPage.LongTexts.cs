using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Foundation;

namespace TaoWindows;

/** docs/client-ui.md §4.9.2: which long texts are open in this account, and where the list stands when one opens or folds. */
public sealed partial class MainPage
{
    private readonly TaoLongTextState _longTexts = new();

    private void OpenLongText(string messageId, bool open)
    {
        _longTexts.Set(messageId, open);
        foreach (var row in ShownMessages.Where(row => row.MessageId == messageId)) row.SetTextOpen(open);
    }

    private void MessageText_FoldToggled(object? sender, object args)
    {
        if (sender is not TaoFoldingText { DataContext: TaoMessageViewModel message } text) return;
        var open = !message.IsTextOpen;
        DependencyObject? parent = text;
        while (parent is not (null or ListView)) parent = VisualTreeHelper.GetParent(parent);
        if (parent is not ListView list || FindVisualChild<ScrollViewer>(list) is not { } viewer) { OpenLongText(message.MessageId, open); return; }

        double Top() => text.TransformToVisual(viewer).TransformPoint(new Point(0, 0)).Y;
        var top = Top();
        OpenLongText(message.MessageId, open);
        if (!open && top < 0) list.ScrollIntoView(message, ScrollIntoViewAlignment.Leading);
        else
        {
            // The first line stays where it was, also in a list that stood at its end.
            list.UpdateLayout();
            if (ReferenceEquals(text.DataContext, message) && text.IsLoaded && Top() - top is var moved && Math.Abs(moved) > 0.5)
                viewer.ChangeView(null, viewer.VerticalOffset + moved, null, disableAnimation: true);
        }
        if (ReferenceEquals(list, MessagesList)) UpdateJumpToLatestButton();
    }

    /** Asked of the store once it took a stream's part: a late or repeated one starts nothing again. */
    private async Task NoteStreamingAsync(string messageId)
    {
        var store = _localStore;
        var streaming = !await store.IsStreamDoneAsync(messageId);
        if (ReferenceEquals(store, _localStore)) _longTexts.SetStreaming(messageId, streaming);
    }

    /** A jump to a message (search, a quote, a pin) opens it first: what is looked for may be in the hidden part. */
    private void JumpTo(ListView list, TaoMessageViewModel message)
    {
        OpenLongText(message.MessageId, true);
        // A long text may be taller than the list: it is read from its beginning.
        list.ScrollIntoView(message, TaoLongText.Rows(message.Text, 80) > TaoLongText.MaxRows ? ScrollIntoViewAlignment.Leading : ScrollIntoViewAlignment.Default);
    }
}
