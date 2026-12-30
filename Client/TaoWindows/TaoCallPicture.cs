using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.Graphics.Imaging;

namespace TaoWindows;

/** The frames of one camera, drawn into every view that is on the screen. Without a view nothing is copied. */
internal sealed class TaoCallPicture : ITaoCallPictureSink
{
    private readonly List<View> _views = [];
    private (int Width, int Height)? _size;

    public (int Width, int Height)? Size { get { lock (_views) return _size; } }
    public Action? SizeChanged { get; set; }

    public object CreateView()
    {
        var view = new View();
        view.Image.Loaded += (_, _) => { lock (_views) if (!_views.Contains(view)) _views.Add(view); };
        view.Image.Unloaded += (_, _) => { lock (_views) _views.Remove(view); };
        return view.Image;
    }

    public void Show(IntPtr pixels, int width, int height, int quarterTurns)
    {
        var size = (quarterTurns & 1) == 1 ? (height, width) : (width, height);
        View[] views;
        bool changed;
        lock (_views)
        {
            changed = _size != size;
            _size = size;
            views = _views.ToArray();
        }
        if (changed) SizeChanged?.Invoke();
        if (views.Length == 0) return;
        var copy = new int[checked(width * height)];
        Marshal.Copy(pixels, copy, 0, copy.Length);
        var upright = TaoCallPixels.Upright(copy, width, height, quarterTurns);
        var bytes = new byte[copy.Length * 4];
        Buffer.BlockCopy(upright.Pixels, 0, bytes, 0, bytes.Length);
        foreach (var view in views) view.Draw(bytes, upright.Width, upright.Height);
    }

    private sealed class View
    {
        private readonly SoftwareBitmapSource _source = new();
        private int _busy;

        internal View() => Image = new Image { Source = _source, Stretch = Stretch.Uniform };

        internal Image Image { get; }

        /** On any thread; a frame that comes while the last one is still being drawn is left out. */
        internal void Draw(byte[] pixels, int width, int height)
        {
            if (Interlocked.Exchange(ref _busy, 1) != 0) return;
            SoftwareBitmap? bitmap = null;
            try
            {
                bitmap = SoftwareBitmap.CreateCopyFromBuffer(pixels.AsBuffer(), BitmapPixelFormat.Bgra8, width, height, BitmapAlphaMode.Ignore);
                var drawn = bitmap;
                if (Image.DispatcherQueue.TryEnqueue(async () =>
                {
                    try { await _source.SetBitmapAsync(drawn); }
                    catch (Exception) { /* The view is going away. */ }
                    finally { drawn.Dispose(); Interlocked.Exchange(ref _busy, 0); }
                })) return;
            }
            catch (Exception) { /* One frame. */ }
            bitmap?.Dispose();
            Interlocked.Exchange(ref _busy, 0);
        }
    }
}
