//! Baukode, the camera-readable code of shapes and colors that the apps show instead of a QR code.
//! A port of `Baukode/src` (its README.md has the format), module for module and with the same
//! names, so that a fix there is easy to repeat here:
//! [`codec`] sizes, layout, check and error correction; [`content`] what the bytes mean;
//! [`draw`] geometry and a picture; [`recognize`] from pixels to text; [`picture`] pixel formats.
//!
//! What was read is untrusted input: a Baukode holds any text, as a QR does.

pub mod codec;
pub mod content;
pub mod draw;
pub mod picture;
pub mod recognize;
#[cfg(test)]
mod tests;

pub use codec::{Cell, Figure, Size, Sizing};
pub use content::{Kind, encode, server_mark};
pub use draw::{Raster, raster};
pub use picture::{Picture, PixelFormat, Plane, rgba_from_yuv};
pub use recognize::{Reading, recognize};

/// Why there is no figure, or why a picture cannot be looked at.
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum BaukodeError {
    #[error("there is nothing to write")]
    Empty,
    #[error("the text has a zero character")]
    BadText,
    #[error("there is no such size or proportion")]
    BadSize,
    #[error("the text does not fit into this size, {needs} would do")]
    TooSmall { needs: Size },
    #[error("the text does not fit into any figure of this proportion")]
    TooLong { needs: Option<Size> },
    #[error("the picture's size, strides and number of bytes do not go together, or it is too large")]
    BadPicture,
    #[error("a drawing is {} to {} pixels", draw::MIN_PIXELS, draw::MAX_PIXELS)]
    BadPixels,
}

impl BaukodeError {
    /// The code of `BaukodeError` in the reference; the last two are of this port.
    pub fn code(&self) -> &'static str {
        match self {
            Self::Empty => "empty",
            Self::BadText => "bad-text",
            Self::BadSize => "bad-size",
            Self::TooSmall { .. } => "too-small",
            Self::TooLong { .. } => "too-long",
            Self::BadPicture => "bad-picture",
            Self::BadPixels => "bad-pixels",
        }
    }

    /// A size that would do.
    pub fn needs(&self) -> Option<Size> {
        match self {
            Self::TooSmall { needs } => Some(*needs),
            Self::TooLong { needs } => *needs,
            _ => None,
        }
    }
}
