//! The uniffi face of `baukode` for Android: write a figure, draw it, read one from a picture or a
//! camera frame. Numbers are `i32`, which Kotlin takes as `Int`.

use std::time::Duration;

use crate::baukode::{self, BaukodeError, Kind, Picture, PixelFormat, Plane, Reading, Size, Sizing, draw};

/// Cells across and down.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Record)]
pub struct BaukodeSize {
    pub width: i32,
    pub height: i32,
}

impl From<Size> for BaukodeSize {
    fn from(size: Size) -> Self {
        Self { width: size.width as i32, height: size.height as i32 }
    }
}

/// Which size a figure gets: the smallest square when none is given.
#[derive(Clone, Copy, uniffi::Enum)]
pub enum BaukodeSizing {
    /// The smallest size of about this proportion, width / height.
    Aspect { ratio: f64 },
    /// Exactly this size, 7 to 24 cells a side.
    Exact { width: i32, height: i32 },
}

fn sizing(size: Option<BaukodeSizing>) -> Sizing {
    match size {
        None => Sizing::Square,
        Some(BaukodeSizing::Aspect { ratio }) => Sizing::Aspect(ratio),
        Some(BaukodeSizing::Exact { width, height }) => Sizing::Exact(Size { width: count(width), height: count(height) }),
    }
}

/// A negative number is as wrong as zero everywhere here.
fn count(value: i32) -> usize {
    usize::try_from(value).unwrap_or(0)
}

/// Why there is no figure, or why a picture cannot be looked at. A picture without a figure is no
/// error.
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error, uniffi::Error)]
pub enum BaukodeFailure {
    #[error("there is nothing to write")]
    Empty,
    #[error("the text has a zero character")]
    BadText,
    #[error("there is no such size or proportion")]
    BadSize,
    /// `needs` would do.
    #[error("the text does not fit into this size")]
    TooSmall { needs: BaukodeSize },
    /// Not into any size of this proportion; `needs` is a square that would do, if one does.
    #[error("the text does not fit into any figure of this proportion")]
    TooLong { needs: Option<BaukodeSize> },
    /// Width, height, strides and the number of bytes do not go together, or the picture is over
    /// 64 million pixels.
    #[error("the picture's size, strides and number of bytes do not go together, or it is too large")]
    BadPicture,
    /// A drawing is 16 to 4096 pixels.
    #[error("a drawing is 16 to 4096 pixels")]
    BadPixels,
}

impl From<BaukodeError> for BaukodeFailure {
    fn from(error: BaukodeError) -> Self {
        match error {
            BaukodeError::Empty => Self::Empty,
            BaukodeError::BadText => Self::BadText,
            BaukodeError::BadSize => Self::BadSize,
            BaukodeError::TooSmall { needs } => Self::TooSmall { needs: needs.into() },
            BaukodeError::TooLong { needs } => Self::TooLong { needs: needs.map(BaukodeSize::from) },
            BaukodeError::BadPicture => Self::BadPicture,
            BaukodeError::BadPixels => Self::BadPixels,
        }
    }
}

/// How the text was written; says nothing about who wrote it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum BaukodeKind {
    Contact,
    Invite,
    Transfer,
    Safety,
    Text,
}

impl From<Kind> for BaukodeKind {
    fn from(kind: Kind) -> Self {
        match kind {
            Kind::Contact => Self::Contact,
            Kind::Invite => Self::Invite,
            Kind::Transfer => Self::Transfer,
            Kind::Safety => Self::Safety,
            Kind::Text => Self::Text,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, uniffi::Enum)]
pub enum BaukodeShape {
    Square,
    Circle,
    Triangle,
    /// A full square with a dot in its middle: cream, black on the cream square.
    Reference,
}

#[derive(Clone, Copy, Debug, uniffi::Record)]
pub struct BaukodeCell {
    /// Its place in `BaukodeStyle.palette`.
    pub color: i32,
    pub shape: BaukodeShape,
    /// Where a triangle has its right angle: 0 top left, 1 top right, 2 bottom right, 3 bottom left;
    /// 0 for the other shapes.
    pub corner: i32,
}

/// What to draw: `width` x `height` cells in reading order.
#[derive(Clone, Debug, uniffi::Record)]
pub struct BaukodeFigure {
    pub width: i32,
    pub height: i32,
    pub kind: BaukodeKind,
    pub cells: Vec<BaukodeCell>,
}

/// The colors, and the proportions in cells. The whole drawing is (width + 2) x (height + 2) cells:
/// the grid, a black frame around it, a cream field around that. Shapes stand on cream; every cell
/// and shape has a black outline centered on its edge.
#[derive(Clone, Debug, uniffi::Record)]
pub struct BaukodeStyle {
    /// ARGB: black, blue, yellow, red, cream.
    pub palette: Vec<i32>,
    pub frame: f64,
    pub field: f64,
    pub line: f64,
    pub circle_radius: f64,
    pub dot_radius: f64,
}

/// RGBA without gaps, as `Bitmap.copyPixelsFromBuffer` takes it for `ARGB_8888`.
#[derive(Clone, uniffi::Record)]
pub struct BaukodeRaster {
    pub width: i32,
    pub height: i32,
    pub rgba: Vec<u8>,
}

#[derive(Clone, Copy, Debug, uniffi::Record)]
pub struct BaukodePoint {
    pub x: f64,
    pub y: f64,
}

/// What a picture says. **Untrusted input**, as the text of a QR is.
#[derive(Clone, Debug, uniffi::Record)]
pub struct BaukodeReading {
    pub kind: BaukodeKind,
    pub text: String,
    /// The `baukode_server_mark` of a contact's server; `None` unless it is a contact.
    pub mark: Option<u8>,
    pub size: BaukodeSize,
    /// The outer corners of the black frame in the picture's pixels: the figure's own top left one,
    /// then clockwise.
    pub corners: Vec<BaukodePoint>,
}

impl From<Reading> for BaukodeReading {
    fn from(reading: Reading) -> Self {
        Self {
            kind: reading.content.kind.into(),
            text: reading.content.text,
            mark: reading.content.mark,
            size: reading.size.into(),
            corners: reading.corners.map(|[x, y]| BaukodePoint { x, y }).to_vec(),
        }
    }
}

#[derive(Clone, Copy, uniffi::Enum)]
pub enum BaukodePixels {
    Rgba,
    Bgra,
}

/// One plane of a `YUV_420_888` picture, as `ImageProxy.PlaneProxy` gives it.
#[derive(uniffi::Record)]
pub struct BaukodePlane {
    pub data: Vec<u8>,
    pub row_stride: i32,
    pub pixel_stride: i32,
}

impl BaukodePlane {
    fn plane(&self) -> Plane<'_> {
        Plane { data: &self.data, row_stride: count(self.row_stride), pixel_stride: count(self.pixel_stride) }
    }
}

fn figure(text: &str, size: Option<BaukodeSizing>, mark: Option<u8>) -> Result<baukode::Figure<Kind>, BaukodeFailure> {
    Ok(baukode::encode(text, sizing(size), mark.unwrap_or(0))?)
}

fn read(picture: &Picture, budget_ms: Option<u32>) -> Option<BaukodeReading> {
    baukode::recognize(picture, budget_ms.map(|ms| Duration::from_millis(ms.into()))).map(BaukodeReading::from)
}

/// The figure of any text or link, for the app to draw. `mark` is kept by a contact link only.
#[uniffi::export(default(size = None, mark = None))]
pub fn baukode_write(text: String, size: Option<BaukodeSizing>, mark: Option<u8>) -> Result<BaukodeFigure, BaukodeFailure> {
    let figure = figure(&text, size, mark)?;
    let cell = |(i, cell): (usize, &baukode::Cell)| {
        let shape = match cell.shape {
            _ if cell.reference => BaukodeShape::Reference,
            0 => BaukodeShape::Square,
            1 => BaukodeShape::Circle,
            _ => BaukodeShape::Triangle,
        };
        let corner = if shape == BaukodeShape::Triangle { draw::triangle_corner(cell.shape, i / figure.width, i % figure.width) } else { 0 };
        BaukodeCell { color: cell.color.into(), shape, corner: corner.into() }
    };
    Ok(BaukodeFigure {
        width: figure.width as i32,
        height: figure.height as i32,
        kind: figure.kind.into(),
        cells: figure.cells.iter().enumerate().map(cell).collect(),
    })
}

/// The same figure as smooth, opaque pixels; `pixels` is the longer side with the cream field, 16
/// to 4096.
#[uniffi::export(default(size = None, mark = None))]
pub fn baukode_raster(text: String, pixels: i32, size: Option<BaukodeSizing>, mark: Option<u8>) -> Result<BaukodeRaster, BaukodeFailure> {
    let raster = baukode::raster(&figure(&text, size, mark)?, count(pixels))?;
    Ok(BaukodeRaster { width: raster.width as i32, height: raster.height as i32, rgba: raster.rgba })
}

#[uniffi::export]
pub fn baukode_style() -> BaukodeStyle {
    BaukodeStyle {
        palette: draw::PALETTE.map(|[r, g, b]| i32::from_be_bytes([255, r, g, b])).to_vec(),
        frame: draw::FRAME,
        field: draw::FIELD,
        line: draw::LINE,
        circle_radius: draw::CIRCLE,
        dot_radius: draw::DOT,
    }
}

/// One byte that says which server a contact code belongs to: a hint, one other server in 256 has
/// the same.
#[uniffi::export]
pub fn baukode_server_mark(origin: String) -> u8 {
    baukode::server_mark(&origin)
}

/// Reads the figure in a picture, at any turn; `None` when there is none. `row_stride`: bytes from
/// one row to the next. `budget_ms`: when to give up, `None` for never: a picture without a figure
/// takes the longest.
#[uniffi::export(default(budget_ms = None))]
pub fn baukode_read(
    pixels: Vec<u8>,
    width: i32,
    height: i32,
    row_stride: i32,
    format: BaukodePixels,
    budget_ms: Option<u32>,
) -> Result<Option<BaukodeReading>, BaukodeFailure> {
    let format = match format {
        BaukodePixels::Rgba => PixelFormat::Rgba,
        BaukodePixels::Bgra => PixelFormat::Bgra,
    };
    let picture = Picture::new(&pixels, count(width), count(height), count(row_stride), format)?;
    Ok(read(&picture, budget_ms))
}

/// [`baukode_read`] for the three planes of a camera's `YUV_420_888` frame.
#[uniffi::export(default(budget_ms = None))]
pub fn baukode_read_yuv(
    width: i32,
    height: i32,
    y: BaukodePlane,
    u: BaukodePlane,
    v: BaukodePlane,
    budget_ms: Option<u32>,
) -> Result<Option<BaukodeReading>, BaukodeFailure> {
    let (width, height) = (count(width), count(height));
    let rgba = baukode::rgba_from_yuv(width, height, y.plane(), u.plane(), v.plane())?;
    Ok(read(&Picture::new(&rgba, width, height, width * 4, PixelFormat::Rgba)?, budget_ms))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_figure_is_written_drawn_and_read() {
        let text = "taos://contact-bundle/AAECAwQFBgcICQoL".to_string();
        let mark = baukode_server_mark("https://chat.example.org".to_string());
        let figure = baukode_write(text.clone(), None, Some(mark)).expect("a figure");
        assert_eq!((figure.width, figure.height, figure.kind, figure.cells.len()), (9, 9, BaukodeKind::Contact, 81));
        assert_eq!((figure.cells[0].color, figure.cells[0].shape), (0, BaukodeShape::Reference));
        for (i, cell) in figure.cells.iter().enumerate() {
            let odd = (i / 9 + i % 9) as i32 % 2;
            assert!(if cell.shape == BaukodeShape::Triangle { cell.corner % 2 == odd } else { cell.corner == 0 });
        }
        let raster = baukode_raster(text.clone(), 330, None, Some(mark)).expect("a raster");
        let got = baukode_read(raster.rgba, raster.width, raster.height, raster.width * 4, BaukodePixels::Rgba, None)
            .expect("a picture")
            .expect("a reading");
        assert_eq!((got.text, got.mark, got.size, got.corners.len()), (text, Some(mark), BaukodeSize { width: 9, height: 9 }, 4));
        assert_eq!(baukode_style().palette[1] as u32, 0xff1a_4bb8);
    }

    #[test]
    fn what_cannot_be_done_says_why() {
        let long = "Ж".repeat(20);
        let small = Some(BaukodeSizing::Exact { width: 9, height: 9 });
        let needs = BaukodeSize { width: 14, height: 14 };
        assert_eq!(baukode_write(long, small, None).expect_err("no figure"), BaukodeFailure::TooSmall { needs });
        let negative = Some(BaukodeSizing::Exact { width: -9, height: 9 });
        assert_eq!(baukode_write("a".to_string(), negative, None).expect_err("no figure"), BaukodeFailure::BadSize);
        assert_eq!(baukode_raster("a".to_string(), -1, None, None).err(), Some(BaukodeFailure::BadPixels));
        let plane = || BaukodePlane { data: vec![0; 64], row_stride: 8, pixel_stride: 1 };
        assert!(baukode_read_yuv(8, 8, plane(), plane(), plane(), Some(100)).expect("a picture").is_none());
        assert_eq!(baukode_read_yuv(-8, 8, plane(), plane(), plane(), None).err(), Some(BaukodeFailure::BadPicture));
        assert_eq!(baukode_read(vec![0; 64], 4, 4, -16, BaukodePixels::Bgra, None).err(), Some(BaukodeFailure::BadPicture));
    }
}
