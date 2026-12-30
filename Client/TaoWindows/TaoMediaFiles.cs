using System.Runtime.InteropServices.WindowsRuntime;
using Windows.Foundation;
using Windows.Graphics.Imaging;
using Windows.Media.Editing;
using Windows.Media.Effects;
using Windows.Media.MediaProperties;
using Windows.Media.Transcoding;
using Windows.Storage;
using Windows.Storage.FileProperties;
using Windows.Storage.Streams;

namespace TaoWindows;

/** Pictures the client makes itself: avatars (docs/client.md "Profile Publishing") and video posters. */
internal static class TaoMediaImages
{
    internal const uint AvatarSide = 512;

    /** An upright JPEG of at most <paramref name="maxSide"/> px, transparency over white, without the source's metadata. */
    internal static async Task<byte[]> EncodeJpegAsync(IRandomAccessStream source, uint maxSide)
    {
        var decoder = await BitmapDecoder.CreateAsync(source);
        using var bitmap = await decoder.GetSoftwareBitmapAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied,
            new BitmapTransform(), ExifOrientationMode.RespectExifOrientation, ColorManagementMode.ColorManageToSRgb);
        var width = (uint)bitmap.PixelWidth;
        var height = (uint)bitmap.PixelHeight;
        if (width == 0 || height == 0) throw new InvalidDataException(TaoText.Get("image_undecodable"));
        var pixels = new byte[checked(4 * width * height)];
        bitmap.CopyToBuffer(pixels.AsBuffer());
        for (var index = 0; index < pixels.Length; index += 4)
        {
            var transparency = (byte)(255 - pixels[index + 3]); // Premultiplied: colour + (1 - alpha) * white.
            pixels[index] += transparency;
            pixels[index + 1] += transparency;
            pixels[index + 2] += transparency;
            pixels[index + 3] = 255;
        }

        var scale = Math.Min(1.0, maxSide / (double)Math.Max(width, height));
        using var output = new InMemoryRandomAccessStream();
        var options = new BitmapPropertySet { ["ImageQuality"] = new BitmapTypedValue(0.82f, PropertyType.Single) };
        var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.JpegEncoderId, output, options);
        encoder.SetPixelData(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Ignore, width, height, 96, 96, pixels);
        encoder.BitmapTransform.ScaledWidth = Math.Max(1, (uint)Math.Round(width * scale));
        encoder.BitmapTransform.ScaledHeight = Math.Max(1, (uint)Math.Round(height * scale));
        encoder.BitmapTransform.InterpolationMode = BitmapInterpolationMode.Fant;
        await encoder.FlushAsync();
        return await ReadAllAsync(output);
    }

    internal static async Task<byte[]> EncodeJpegAsync(byte[] source, uint maxSide)
    {
        using var stream = await ToStreamAsync(source);
        return await EncodeJpegAsync(stream, maxSide);
    }

    /** The own avatar: always re-encoded, even when it is small, so it carries none of the camera's metadata. */
    internal static async Task<TaoMessageAttachmentPayload> OwnAvatarAsync(byte[] source) =>
        new("image", "avatar.jpg", "image/jpeg", TaoBlobCrypto.Encode(await EncodeJpegAsync(source, AvatarSide)));

    /** A contact's roster avatar at display scale; a JPEG that already fits is kept as it is. */
    internal static async Task<TaoMessageAttachmentPayload> ContactAvatarAsync(AccountAvatar avatar)
    {
        var bytes = TaoBlobCrypto.Decode(avatar.Data);
        if (avatar.MimeType == "image/jpeg")
        {
            using var stream = await ToStreamAsync(bytes);
            var decoder = await BitmapDecoder.CreateAsync(stream);
            if (decoder.PixelWidth <= AvatarSide && decoder.PixelHeight <= AvatarSide)
                return new TaoMessageAttachmentPayload("image", avatar.Filename, avatar.MimeType, avatar.Data);
        }
        return new TaoMessageAttachmentPayload("image", "avatar.jpg", "image/jpeg", TaoBlobCrypto.Encode(await EncodeJpegAsync(bytes, AvatarSide)));
    }

    internal static async Task<InMemoryRandomAccessStream> ToStreamAsync(byte[] bytes)
    {
        var stream = new InMemoryRandomAccessStream();
        using (var writer = new DataWriter(stream))
        {
            writer.WriteBytes(bytes);
            await writer.StoreAsync();
            await writer.FlushAsync();
            writer.DetachStream();
        }
        stream.Seek(0);
        return stream;
    }

    internal static async Task<byte[]> ReadAllAsync(IRandomAccessStream stream)
    {
        var bytes = new byte[checked((int)stream.Size)];
        using var reader = new DataReader(stream.GetInputStreamAt(0));
        await reader.LoadAsync((uint)bytes.Length);
        reader.ReadBytes(bytes);
        return bytes;
    }

    internal static async Task<byte[]> ReadAllAsync(StorageFile file)
    {
        var buffer = await FileIO.ReadBufferAsync(file);
        var bytes = new byte[buffer.Length];
        using (var reader = DataReader.FromBuffer(buffer)) reader.ReadBytes(bytes);
        return bytes;
    }
}

/** Videos as they go out (docs/protocol.md "Video attachments" and "Video avatars"). */
internal static class TaoVideoFiles
{
    private const uint MaxAttachmentSide = 1280;
    private const uint PosterSide = 320;
    private const uint AvatarVideoSide = 480;
    private static readonly TimeSpan MaxAvatarLength = TimeSpan.FromSeconds(10);
    internal static readonly string[] Extensions = [".mp4", ".m4v", ".mov", ".wmv", ".avi", ".mkv", ".webm", ".3gp"];

    internal static bool IsVideo(StorageFile file) =>
        file.ContentType.StartsWith("video/", StringComparison.OrdinalIgnoreCase)
        || Extensions.Contains(file.FileType.ToLowerInvariant());

    /**
     * An MP4 with H.264/AAC of at most 1280 px (re-encoded when the source is bigger or another format),
     * with its poster, length and displayed size. There is no size limit: one over 64 MiB goes in parts
     * (docs/protocol.md "Big files in parts").
     */
    internal static async Task<TaoMessageAttachmentPayload> PrepareAttachmentAsync(StorageFile file, StorageFolder temporary,
        IProgress<double>? progress = null)
    {
        var source = await MediaEncodingProfile.CreateFromFileAsync(file);
        if (source.Video is not { Width: > 0, Height: > 0 } video) throw new InvalidDataException(TaoText.Get("video_no_track"));
        var isMp4 = file.FileType.ToLowerInvariant() is ".mp4" or ".m4v";
        var needsEncoding = !isMp4
            || !Is(source.Container?.Subtype, MediaEncodingSubtypes.Mpeg4)
            || !Is(video.Subtype, MediaEncodingSubtypes.H264)
            || HasAudio(source) && !Is(source.Audio.Subtype, MediaEncodingSubtypes.Aac)
            || Math.Max(video.Width, video.Height) > MaxAttachmentSide;
        StorageFile? encoded = null;
        try
        {
            var final = file;
            if (needsEncoding)
            {
                var length = (await file.Properties.GetVideoPropertiesAsync()).Duration;
                encoded = await CreateTemporaryAsync(temporary, "video");
                await TranscodeAsync(file, encoded, AttachmentProfile(source, length), new MediaTranscoder(), progress);
                final = encoded;
            }
            var details = await DetailsAsync(final);
            var bytes = await TaoMediaImages.ReadAllAsync(final);
            // Base64 runs on the thread pool, not the UI thread that staged the video.
            var data = await Task.Run(() => TaoBlobCrypto.Encode(bytes));
            var filename = needsEncoding ? Path.ChangeExtension(string.IsNullOrWhiteSpace(file.Name) ? "video" : file.Name, ".mp4") : file.Name;
            return new TaoMessageAttachmentPayload("video", filename, "video/mp4", data,
                DocumentType: "public.mpeg-4",
                Poster: await PosterAsync(final, details),
                DurationMs: details.Duration > TimeSpan.Zero ? (long)details.Duration.TotalMilliseconds : null,
                Width: details.Width, Height: details.Height);
        }
        finally { await DeleteQuietlyAsync(encoded); }
    }

    /**
     * A picked video as an avatar: the centre square of its first ten seconds as a silent 480×480 H.264 MP4
     * of at most 4 MiB, and its first frame as the still.
     */
    internal static async Task<(TaoMessageAttachmentPayload Still, byte[] Video)> PrepareAvatarAsync(StorageFile file, StorageFolder temporary)
    {
        StorageFile? upright = null;
        var output = await CreateTemporaryAsync(temporary, "avatar");
        try
        {
            var source = file;
            var video = (await MediaEncodingProfile.CreateFromFileAsync(file)).Video;
            if (video is not { Width: > 0, Height: > 0 }) throw new InvalidDataException(TaoText.Get("video_no_track"));
            if ((await file.Properties.GetVideoPropertiesAsync()).Orientation != VideoOrientation.Normal)
            {
                // The crop effect ignores a turned source; the transcoder writes turned frames upright first.
                upright = await CreateTemporaryAsync(temporary, "avatar-upright");
                var (width, height) = Fit(video.Width, video.Height, 720);
                var uprightProfile = MediaEncodingProfile.CreateMp4(VideoEncodingQuality.HD720p);
                uprightProfile.Video.Width = width;
                uprightProfile.Video.Height = height;
                uprightProfile.Audio = null;
                await TranscodeAsync(file, upright, uprightProfile, new MediaTranscoder { TrimStopTime = MaxAvatarLength }, null);
                source = upright;
                video = (await MediaEncodingProfile.CreateFromFileAsync(upright)).Video;
            }

            var side = Math.Min(video.Width, video.Height);
            var square = new VideoTransformEffectDefinition
            {
                CropRectangle = new Rect((video.Width - side) / 2, (video.Height - side) / 2, side, side)
            };
            var transcoder = new MediaTranscoder { TrimStopTime = MaxAvatarLength };
            transcoder.AddVideoEffect(square.ActivatableClassId, true, square.Properties);
            var profile = MediaEncodingProfile.CreateMp4(VideoEncodingQuality.Vga);
            profile.Video.Width = AvatarVideoSide;
            profile.Video.Height = AvatarVideoSide;
            profile.Video.Bitrate = 900_000;
            profile.Audio = null;
            await TranscodeAsync(source, output, profile, transcoder, null);

            var bytes = await TaoMediaImages.ReadAllAsync(output);
            if (bytes.Length is 0 or > TaoAvatarVideo.MaxBytes) throw new InvalidDataException(TaoText.Get("avatar_video_large"));
            using var frame = await FirstFrameAsync(output, AvatarVideoSide, AvatarVideoSide);
            var still = await TaoMediaImages.EncodeJpegAsync(frame, TaoMediaImages.AvatarSide);
            return (new TaoMessageAttachmentPayload("image", "avatar.jpg", "image/jpeg", TaoBlobCrypto.Encode(still)), bytes);
        }
        finally
        {
            await DeleteQuietlyAsync(output);
            await DeleteQuietlyAsync(upright);
        }
    }

    /** The message profile: H.264/AAC at most 1280 px, about 0.1 bit per pixel, less for a long video so it fits the file limit. */
    private static MediaEncodingProfile AttachmentProfile(MediaEncodingProfile sourceProfile, TimeSpan length)
    {
        var video = sourceProfile.Video;
        var (width, height) = Fit(video.Width, video.Height, MaxAttachmentSide);
        var target = MediaEncodingProfile.CreateMp4(VideoEncodingQuality.HD720p);
        target.Video.Width = width;
        target.Video.Height = height;
        var framesPerSecond = 30.0;
        if (video.FrameRate is { Numerator: > 0, Denominator: > 0 } rate && rate.Numerator / (double)rate.Denominator <= 60)
        {
            target.Video.FrameRate.Numerator = rate.Numerator;
            target.Video.FrameRate.Denominator = rate.Denominator;
            framesPerSecond = rate.Numerator / (double)rate.Denominator;
        }
        var budget = length > TimeSpan.Zero ? 60.0 * 1024 * 1024 * 8 / length.TotalSeconds - (HasAudio(sourceProfile) ? 128_000 : 0) : double.MaxValue;
        target.Video.Bitrate = (uint)Math.Clamp(Math.Min(budget, width * height * framesPerSecond * 0.1), 300_000, 2_500_000);
        var audio = sourceProfile.Audio;
        target.Audio = HasAudio(sourceProfile)
            ? AudioEncodingProperties.CreateAac(audio.SampleRate == 48_000 ? 48_000u : 44_100u, Math.Clamp(audio.ChannelCount, 1u, 2u), 128_000)
            : null;
        return target;
    }

    /** The transcoder also writes a turned source's frames upright, swapping the profile's width and height. */
    private static async Task TranscodeAsync(StorageFile source, StorageFile destination, MediaEncodingProfile profile,
        MediaTranscoder transcoder, IProgress<double>? progress)
    {
        transcoder.HardwareAccelerationEnabled = true;
        var prepared = await transcoder.PrepareFileTranscodeAsync(source, destination, profile);
        if (!prepared.CanTranscode) throw new InvalidDataException(TaoText.Get("video_unconvertible", prepared.FailureReason));
        var operation = prepared.TranscodeAsync();
        if (progress is not null) operation.Progress = (_, percent) => progress.Report(percent);
        await operation;
    }

    private sealed record VideoDetails(TimeSpan Duration, long Width, long Height);

    /** The size as displayed: encoded frames turned by the file's orientation. */
    private static async Task<VideoDetails> DetailsAsync(StorageFile file)
    {
        var properties = await file.Properties.GetVideoPropertiesAsync();
        var video = (await MediaEncodingProfile.CreateFromFileAsync(file)).Video;
        var turned = properties.Orientation is VideoOrientation.Rotate90 or VideoOrientation.Rotate270;
        return new VideoDetails(properties.Duration, turned ? video.Height : video.Width, turned ? video.Width : video.Height);
    }

    /** The first frame as a JPEG of at most 320 px; a missing poster only means a dark tile on the other side. */
    private static async Task<TaoAttachmentPoster?> PosterAsync(StorageFile file, VideoDetails details)
    {
        try
        {
            var (width, height) = Fit((uint)details.Width, (uint)details.Height, PosterSide * 2);
            using var frame = await FirstFrameAsync(file, width, height);
            return new TaoAttachmentPoster("image/jpeg", TaoBlobCrypto.Encode(await TaoMediaImages.EncodeJpegAsync(frame, PosterSide)));
        }
        catch (Exception) { /* Fall back to the shell's thumbnail. */ }
        try
        {
            using var thumbnail = await file.GetThumbnailAsync(ThumbnailMode.SingleItem, PosterSide, ThumbnailOptions.ResizeThumbnail);
            return thumbnail is null ? null : new TaoAttachmentPoster("image/jpeg", TaoBlobCrypto.Encode(await TaoMediaImages.EncodeJpegAsync(thumbnail, PosterSide)));
        }
        catch (Exception) { return null; }
    }

    /** The first frame, at a displayed size: the composition already turns it by the file's orientation. */
    private static async Task<IRandomAccessStream> FirstFrameAsync(StorageFile file, uint width, uint height)
    {
        var composition = new MediaComposition();
        composition.Clips.Add(await MediaClip.CreateFromFileAsync(file));
        return await composition.GetThumbnailAsync(TimeSpan.Zero, (int)width, (int)height, VideoFramePrecision.NearestFrame);
    }

    /** A fresh name each time: Windows caches a path's video properties, and a reused name reads the last file's size. */
    private static Task<StorageFile> CreateTemporaryAsync(StorageFolder temporary, string name) =>
        temporary.CreateFileAsync($"{name}-{Guid.NewGuid():N}.mp4", CreationCollisionOption.FailIfExists).AsTask();

    private static (uint Width, uint Height) Fit(uint width, uint height, uint maxSide)
    {
        var scale = Math.Min(1.0, maxSide / (double)Math.Max(width, height));
        static uint Even(double value) => Math.Max(2, (uint)Math.Round(value / 2) * 2);
        return (Even(width * scale), Even(height * scale));
    }

    private static bool HasAudio(MediaEncodingProfile profile) => profile.Audio is { Subtype.Length: > 0 };

    private static bool Is(string? subtype, string expected) => string.Equals(subtype, expected, StringComparison.OrdinalIgnoreCase);

    private static async Task DeleteQuietlyAsync(StorageFile? file)
    {
        if (file is null) return;
        try { await file.DeleteAsync(StorageDeleteOption.PermanentDelete); }
        catch (Exception) { /* A temporary file still in use is cleaned up with the temporary folder. */ }
    }
}
