using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;
using Windows.Graphics.Imaging;
using Windows.Storage;
using Windows.Storage.Streams;

namespace TaoWindows;

/** Copy and paste of photos and videos (docs/client.md). Windows has no clipboard format for video data: videos go as files. */
public sealed partial class MainPage
{
    private async void Composer_Paste(object sender, TextControlPasteEventArgs eventArgs) => await PasteAsync(eventArgs, ComposerBox, StagedAttachments);

    private async void ThreadComposer_Paste(object sender, TextControlPasteEventArgs eventArgs) => await PasteAsync(eventArgs, ThreadComposerBox, ThreadStagedAttachments);

    private async Task PasteAsync(TextControlPasteEventArgs eventArgs, TextBox box, ObservableCollection<TaoStagedAttachmentViewModel> tray)
    {
        if (_identity is null)
        {
            return;
        }

        var clipboard = Clipboard.GetContent();
        var hasFiles = clipboard.Contains(StandardDataFormats.StorageItems);
        var hasImage = clipboard.Contains(StandardDataFormats.Bitmap);
        if (!hasFiles && !hasImage)
        {
            return; // Ordinary text: the text box pastes it.
        }

        // What this paste is only shows in content that comes asynchronously, and the text box wants its answer now: it
        // gives up its own paste, and the text goes in below if text is what this turns out to be.
        eventArgs.Handled = true;
        try
        {
            if (hasFiles)
            {
                // Explorer's copy comes first: every image and video among the files, in order.
                var media = (await clipboard.GetStorageItemsAsync()).OfType<StorageFile>().Where(IsImageOrVideo).ToList();
                if (media.Count > 0)
                {
                    await StageFilesAsync(media, tray);
                    return;
                }
            }
            if (hasImage && !await TextWinsOverImageAsync(clipboard))
            {
                await StageClipboardImageAsync(clipboard, tray);
                return;
            }
            if (clipboard.Contains(StandardDataFormats.Text))
            {
                box.SelectedText = await clipboard.GetTextAsync();
            }
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("paste_failed", exception.Message);
        }
    }

    private static bool IsImageOrVideo(StorageFile file) =>
        file.ContentType.StartsWith("image/", StringComparison.OrdinalIgnoreCase) || TaoVideoFiles.IsVideo(file);

    private static async Task<bool> TextWinsOverImageAsync(DataPackageView clipboard)
    {
        var formats = clipboard.AvailableFormats.ToList();
        return TaoPasteRules.TextComesFirst(formats, StandardDataFormats.Text, StandardDataFormats.Bitmap)
            && TaoPasteRules.TextWinsOverImage(await clipboard.GetTextAsync());
    }

    /** The clipboard's picture as PNG: what Windows hands over is usually an uncompressed bitmap of the whole screen shot. */
    private async Task StageClipboardImageAsync(DataPackageView clipboard, ObservableCollection<TaoStagedAttachmentViewModel> tray)
    {
        if (tray.Count >= TaoAlbum.PerMessage)
        {
            ConnectionStatus.Text = TaoAlbum.LimitMessage;
            return;
        }
        var reference = await clipboard.GetBitmapAsync();
        using var source = await reference.OpenReadAsync();
        var decoder = await BitmapDecoder.CreateAsync(source);
        using var bitmap = await decoder.GetSoftwareBitmapAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied);
        using var output = new InMemoryRandomAccessStream();
        var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, output);
        encoder.SetSoftwareBitmap(bitmap);
        await encoder.FlushAsync();

        output.Seek(0);
        using var reader = new DataReader(output);
        await reader.LoadAsync((uint)output.Size);
        var bytes = new byte[reader.UnconsumedBufferLength];
        reader.ReadBytes(bytes);
        tray.Add(new TaoStagedAttachmentViewModel(new TaoMessageAttachmentPayload(
            "image",
            "clipboard-image.png",
            "image/png",
            TaoCore.EncodeBase64Url(bytes))));
        ConnectionStatus.Text = TaoText.Get("image_ready");
    }

    /** The message menu's Copy Image, Copy Video or Copy Album; null for a message without photos or videos. */
    private MenuFlyoutItem? CopyMediaMenuItem(TaoMessageViewModel message)
    {
        var media = message.Attachments.Where(attachment => attachment.IsImage || attachment.IsVideo).ToList();
        if (media.Count == 0)
        {
            return null;
        }

        var item = new MenuFlyoutItem
        {
            Text = media.Count > 1 ? TaoText.Get("copy_album") : media[0].IsVideo ? TaoText.Get("copy_video") : TaoText.Get("copy_image"),
            Icon = new SymbolIcon(Symbol.Copy)
        };
        item.Click += async (_, _) => await CopyMediaAsync(media);
        return item;
    }

    /** As files, in order, fetched from the broker first when they have to be; one photo goes as a picture as well. */
    private async Task CopyMediaAsync(IReadOnlyList<TaoMessageAttachmentViewModel> media)
    {
        try
        {
            var files = new List<StorageFile>();
            foreach (var attachment in media)
            {
                var filename = Path.GetFileName(attachment.Filename);
                var file = await (await TemporaryFolderAsync()).CreateFileAsync(
                    string.IsNullOrWhiteSpace(filename) ? "attachment.bin" : filename,
                    CreationCollisionOption.GenerateUniqueName);
                var bytes = await FetchAttachmentBytesAsync(attachment);
                try { await FileIO.WriteBytesAsync(file, bytes); }
                finally { Array.Clear(bytes); }
                files.Add(file);
            }

            var package = new DataPackage { RequestedOperation = DataPackageOperation.Copy };
            package.SetStorageItems(files);
            if (media is [{ IsImage: true }])
            {
                package.SetBitmap(RandomAccessStreamReference.CreateFromFile(files[0]));
            }
            Clipboard.SetContent(package);
        }
        catch (Exception exception)
        {
            ConnectionStatus.Text = TaoText.Get("file_open_failed", exception.Message);
        }
    }
}
