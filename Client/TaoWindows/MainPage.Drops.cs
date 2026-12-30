using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;
using Windows.Storage;

namespace TaoWindows;

/**
 * What is dragged onto a chat or a thread: files and pictures join the tray, text goes into the field. Nothing is sent by it.
 * TaoS is no share target on Windows: that takes a package identity, which a portable client has not (README).
 */
public sealed partial class MainPage
{
    private static bool Takes(DataPackageView data) =>
        data.Contains(StandardDataFormats.StorageItems) || data.Contains(StandardDataFormats.Bitmap)
        || data.Contains(StandardDataFormats.Text) || data.Contains(StandardDataFormats.WebLink);

    private static void OfferDrop(DragEventArgs args, bool canWrite)
    {
        if (!canWrite || !Takes(args.DataView)) return;
        args.AcceptedOperation = DataPackageOperation.Copy;
        args.Handled = true;
    }

    /** The view must be read while the drop is held open; after it the other application may take its data away. */
    private async Task TakeDropAsync(DragEventArgs args, TextBox box, ObservableCollection<TaoStagedAttachmentViewModel> tray)
    {
        if (_identity is null || !box.IsEnabled || !Takes(args.DataView)) return;
        args.Handled = true;
        var data = args.DataView;
        var deferral = args.GetDeferral();
        try
        {
            if (data.Contains(StandardDataFormats.StorageItems))
            {
                var files = (await data.GetStorageItemsAsync()).OfType<StorageFile>().ToList();
                if (files.Count > 0)
                {
                    await StageFilesAsync(files, tray);
                    return;
                }
            }
            if (data.Contains(StandardDataFormats.Bitmap) && !await TextWinsOverImageAsync(data))
            {
                await StageClipboardImageAsync(data, tray);
                return;
            }
            var text = data.Contains(StandardDataFormats.Text) ? await data.GetTextAsync()
                : data.Contains(StandardDataFormats.WebLink) ? (await data.GetWebLinkAsync()).AbsoluteUri : "";
            if (text.Length > 0) box.SelectedText = text;
        }
        catch (Exception exception) { ConnectionStatus.Text = TaoText.Get("drop_failed", exception.Message); }
        finally { deferral.Complete(); }
    }

    private void Composer_DragOver(object sender, DragEventArgs args) => OfferDrop(args, ComposerBox.IsEnabled);
    private async void Composer_Drop(object sender, DragEventArgs args) => await TakeDropAsync(args, ComposerBox, StagedAttachments);
    private void Thread_DragOver(object sender, DragEventArgs args) => OfferDrop(args, ThreadComposerBox.IsEnabled);
    private async void Thread_Drop(object sender, DragEventArgs args) => await TakeDropAsync(args, ThreadComposerBox, ThreadStagedAttachments);
}
