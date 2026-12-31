using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.System;
using Windows.UI.Core;

namespace TaoWindows;

/**
 * docs/client-ui.md §4.10 "Keys": ↑ in an empty message field edits the last sent message. PreviewKeyDown, because a TextBox
 * takes the arrow keys before KeyDown is raised.
 */
public sealed partial class MainPage
{
    private bool _editingLast;

    private async void ComposerBox_PreviewKeyDown(object sender, KeyRoutedEventArgs args) =>
        await EditLastAsync(args, ComposerBox, Messages, StagedAttachments.Count > 0 || _pendingReply is not null);

    private async void ThreadComposerBox_PreviewKeyDown(object sender, KeyRoutedEventArgs args) =>
        await EditLastAsync(args, ThreadComposerBox, ThreadMessages, ThreadStagedAttachments.Count > 0 || _pendingThreadReply is not null);

    private async void ThreadWindowBox_PreviewKeyDown(object sender, KeyRoutedEventArgs args)
    {
        if (_threadView is { } view) await EditLastAsync(args, view.Box, view.Rows, view.Staged.Count > 0 || view.Reply is not null);
    }

    /** With anything in the field, its tray or its quote bar the key only moves the caret, as it always did. */
    private async Task EditLastAsync(KeyRoutedEventArgs args, TextBox box, IReadOnlyList<TaoMessageViewModel> rows, bool holdsMore)
    {
        if (args.Key != VirtualKey.Up || args.KeyStatus.WasKeyDown || _editingLast || holdsMore || box.Text.Length > 0 || IsModifierPressed()) return;
        if (TaoEditLast.Pick(rows, row => row.CanEdit, row => row.IsUnsentText) is not { } message) return;
        args.Handled = true;
        _editingLast = true;
        try { await GuardAsync(() => RunMessageActionAsync(new TaoMessageAction("edit", message.ContactId, message.MessageId, null))); }
        finally { _editingLast = false; }
        box.Focus(FocusState.Programmatic);
    }

    private static bool IsModifierPressed() =>
        new[] { VirtualKey.Shift, VirtualKey.Control, VirtualKey.Menu }.Any(key =>
            InputKeyboardSource.GetKeyStateForCurrentThread(key).HasFlag(CoreVirtualKeyStates.Down));
}
