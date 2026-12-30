//! Pixels as the platforms give them, checked before anything reads them, and the halved copies the
//! recognizer works on.

use std::borrow::Cow;

use super::BaukodeError;

/// Limits of a picture: 64 million pixels are 256 MB of RGBA. Scale larger photographs down first.
pub const MAX_PICTURE_SIDE: usize = 16_384;
pub const MAX_PICTURE_PIXELS: usize = 64_000_000;

/// The order of the four bytes of a pixel. The fourth is ignored: a picture with transparent places
/// is taken with the colors that stand there.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PixelFormat {
    Rgba,
    Bgra,
}

/// A picture that was checked: every row lies inside of `data`.
pub struct Picture<'a> {
    pub(super) width: usize,
    pub(super) height: usize,
    pub(super) stride: usize,
    pub(super) data: &'a [u8],
    pub(super) format: PixelFormat,
}

fn check_size(width: usize, height: usize) -> Result<(), BaukodeError> {
    let sides = 1..=MAX_PICTURE_SIDE;
    let fits = sides.contains(&width) && sides.contains(&height) && width * height <= MAX_PICTURE_PIXELS;
    if fits { Ok(()) } else { Err(BaukodeError::BadPicture) }
}

/// Whether `rows` rows of `row_bytes` bytes, `stride` bytes apart, lie in `length` bytes. The last
/// row needs nothing behind its last pixel: Android leaves the padding out there.
fn check_rows(length: usize, rows: usize, row_bytes: usize, stride: usize) -> Result<(), BaukodeError> {
    let needed = (rows - 1).checked_mul(stride).and_then(|sum| sum.checked_add(row_bytes));
    if stride >= row_bytes && needed.is_some_and(|needed| needed <= length) { Ok(()) } else { Err(BaukodeError::BadPicture) }
}

impl<'a> Picture<'a> {
    /// `stride`: bytes from one row to the next.
    pub fn new(data: &'a [u8], width: usize, height: usize, stride: usize, format: PixelFormat) -> Result<Self, BaukodeError> {
        check_size(width, height)?;
        check_rows(data.len(), height, width * 4, stride)?;
        Ok(Self { width, height, stride, data, format })
    }
}

/// One plane of a YUV_420_888 picture.
#[derive(Clone, Copy)]
pub struct Plane<'a> {
    pub data: &'a [u8],
    /// Bytes from one row to the next.
    pub row_stride: usize,
    /// Bytes from one sample to the next: 2 where U and V are interleaved.
    pub pixel_stride: usize,
}

impl Plane<'_> {
    fn check(&self, width: usize, height: usize) -> Result<(), BaukodeError> {
        if !(1..=16).contains(&self.pixel_stride) {
            return Err(BaukodeError::BadPicture);
        }
        check_rows(self.data.len(), height, (width - 1) * self.pixel_stride + 1, self.row_stride)
    }
}

/// RGBA without gaps from the planes of a camera picture (BT.601, full range, as Android's cameras
/// give it). U and V have half as many rows and columns, rounded up.
pub fn rgba_from_yuv(width: usize, height: usize, y: Plane, u: Plane, v: Plane) -> Result<Vec<u8>, BaukodeError> {
    check_size(width, height)?;
    y.check(width, height)?;
    u.check(width.div_ceil(2), height.div_ceil(2))?;
    v.check(width.div_ceil(2), height.div_ceil(2))?;
    let mut out = vec![255; width * height * 4];
    for (row, line) in out.chunks_exact_mut(width * 4).enumerate() {
        let luma = &y.data[row * y.row_stride..];
        let (us, vs) = (&u.data[row / 2 * u.row_stride..], &v.data[row / 2 * v.row_stride..]);
        for (pair, pixels) in line.chunks_mut(8).enumerate() {
            let cb = i32::from(us[pair * u.pixel_stride]) - 128;
            let cr = i32::from(vs[pair * v.pixel_stride]) - 128;
            // In 1/65536: 1.402, 0.344136, 0.714136, 1.772.
            let add = [91_881 * cr + 32_768, 32_768 - 22_554 * cb - 46_802 * cr, 116_130 * cb + 32_768];
            for (i, pixel) in pixels.as_chunks_mut::<4>().0.iter_mut().enumerate() {
                let light = i32::from(luma[(pair * 2 + i) * y.pixel_stride]) << 16;
                for (value, add) in pixel.iter_mut().zip(add) {
                    *value = ((light + add) >> 16).clamp(0, 255) as u8;
                }
            }
        }
    }
    Ok(out)
}

/// A picture at full size or halved some times; `scale` is how many full-size pixels one of it is.
pub(super) struct Level<'a> {
    pub width: usize,
    pub height: usize,
    pub scale: f64,
    /// 1 / `scale`, exact: it is a power of two.
    inverse: f64,
    stride: usize,
    data: Cow<'a, [u8]>,
    /// Where red, green and blue are in a pixel.
    order: [usize; 3],
}

impl<'a> Level<'a> {
    pub fn full(picture: &Picture<'a>) -> Self {
        let order = match picture.format {
            PixelFormat::Rgba => [0, 1, 2],
            PixelFormat::Bgra => [2, 1, 0],
        };
        let Picture { width, height, stride, data, .. } = *picture;
        Self { width, height, scale: 1.0, inverse: 1.0, stride, data: Cow::Borrowed(data), order }
    }

    fn row(&self, y: usize) -> &[u8] {
        &self.data[y * self.stride..][..self.width * 4]
    }

    /// Half as wide and high.
    pub fn halve(&self) -> Level<'static> {
        let (width, height) = (self.width / 2, self.height / 2);
        let mut data = vec![0; width * height * 4];
        for (y, line) in data.chunks_exact_mut((width * 4).max(1)).enumerate() {
            let (upper, lower) = (self.row(2 * y).as_chunks::<8>().0, self.row(2 * y + 1).as_chunks::<8>().0);
            for ((out, a), b) in line.as_chunks_mut::<4>().0.iter_mut().zip(upper).zip(lower) {
                for ch in 0..3 {
                    out[ch] = ((u16::from(a[ch]) + u16::from(a[ch + 4]) + u16::from(b[ch]) + u16::from(b[ch + 4]) + 2) >> 2) as u8;
                }
            }
        }
        Level { width, height, scale: self.scale * 2.0, inverse: self.inverse / 2.0, stride: width * 4, data: Cow::Owned(data), order: self.order }
    }

    /// The color at a place in full-size pixels, between the pixels of this level. Needs two pixels
    /// each way.
    #[inline]
    pub fn sample(&self, x: f64, y: f64) -> [f32; 3] {
        let place = |v: f64, count: usize| {
            let at = (v + 0.5) * self.inverse - 0.5;
            let low = at as usize; // rounds down, and stops at the ends of the type
            if at < 0.0 {
                (0, 0.0)
            } else if low > count - 2 {
                (count - 2, 1.0)
            } else {
                (low, (at - low as f64) as f32)
            }
        };
        let ((x0, tx), (y0, ty)) = (place(x, self.width), place(y, self.height));
        let at = y0 * self.stride + x0 * 4;
        let (upper, lower) = (&self.data[at..at + 8], &self.data[at + self.stride..at + self.stride + 8]);
        let (a, b, c, d) = ((1.0 - tx) * (1.0 - ty), tx * (1.0 - ty), (1.0 - tx) * ty, tx * ty);
        let mix = |ch: usize| {
            a * f32::from(upper[ch]) + b * f32::from(upper[ch + 4]) + c * f32::from(lower[ch]) + d * f32::from(lower[ch + 4])
        };
        [mix(self.order[0]), mix(self.order[1]), mix(self.order[2])]
    }

    /// The brightest of the three channels: only black stays dark in it, so the frame stands out from
    /// the colored cells whatever they are.
    pub fn brightness(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(self.width * self.height);
        for y in 0..self.height {
            out.extend(self.row(y).as_chunks::<4>().0.iter().map(|p| p[0].max(p[1]).max(p[2])));
        }
        out
    }
}
