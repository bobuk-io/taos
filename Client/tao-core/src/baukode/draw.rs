//! The figure's geometry (`Baukode/src/draw.js`) and a drawing of it in pixels. The unit is one cell;
//! the grid's top left corner is (0, 0), a black frame lies around the grid, a cream field around the
//! frame.

use super::BaukodeError;
use super::codec::{Cell, Figure};

/// In the codec's color order: black, blue, yellow, red, cream.
pub const PALETTE: [[u8; 3]; 5] = [[0x0d, 0x0d, 0x0d], [0x1a, 0x4b, 0xb8], [0xe8, 0xb5, 0x16], [0xe0, 0x3a, 0x1e], [0xf0, 0xec, 0xe6]];
pub const FRAME: f64 = 0.25;
pub const FIELD: f64 = 0.75;
pub const MARGIN: f64 = FRAME + FIELD;
/// The width of the black outline of every cell and shape, centered on its edge.
pub const LINE: f64 = 1.0 / 27.0;
/// The radius of a circle.
pub const CIRCLE: f64 = 0.36;
/// The radius of the dot in the middle of every reference cell: cream, black on the cream one.
pub const DOT: f64 = 0.14;

/// The longer side of a drawing, in pixels.
pub const MIN_PIXELS: usize = 16;
pub const MAX_PIXELS: usize = 4096;

/// Corner of a triangle's right angle: 0 top left, 1 top right, 2 bottom right, 3 bottom left.
pub fn triangle_corner(shape: u8, row: usize, col: usize) -> u8 {
    ((row + col) % 2) as u8 + if shape == 3 { 2 } else { 0 }
}

/// Signed distance from the triangle's long side, positive inside.
fn triangle_depth(corner: u8, x: f64, y: f64) -> f64 {
    let d = match corner {
        0 => 1.0 - x - y,
        1 => x - y,
        2 => x + y - 1.0,
        _ => y - x,
    };
    d * std::f64::consts::FRAC_1_SQRT_2
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Part {
    Ink,
    Line,
    Ground,
}

/// What a cell shows at (x, y) in 0..1, and how far the nearest border of that part is at least.
fn part_and_clearance(shape: u8, reference: bool, corner: u8, x: f64, y: f64) -> (Part, f64) {
    let edge = x.min(y).min(1.0 - x).min(1.0 - y) - LINE / 2.0;
    if edge < 0.0 {
        return (Part::Line, -edge);
    }
    let from_middle = (x - 0.5).hypot(y - 0.5);
    if reference {
        let part = if from_middle < DOT { Part::Ground } else { Part::Ink };
        return (part, edge.min((from_middle - DOT).abs()));
    }
    let depth = match shape {
        0 => return (Part::Ink, edge),
        1 => CIRCLE - from_middle,
        _ => triangle_depth(corner, x, y),
    };
    let from_line = depth.abs() - LINE / 2.0;
    let part = if from_line < 0.0 {
        Part::Line
    } else if depth > 0.0 {
        Part::Ink
    } else {
        Part::Ground
    };
    (part, edge.min(from_line.abs()))
}

/// What a data cell shows at (x, y) in 0..1.
pub fn part_at(shape: u8, row: usize, col: usize, x: f64, y: f64) -> Part {
    part_and_clearance(shape, false, triangle_corner(shape, row, col), x, y).0
}

/// Palette index at a point of the figure (cream outside of it), and the distance within which it
/// does not change.
fn color_at(width: usize, height: usize, cells: &[Cell], u: f64, v: f64) -> (u8, f64) {
    // How far inside the grid, negative outside.
    let inside = u.min(v).min(width as f64 - u).min(height as f64 - v);
    if inside < -FRAME {
        return (4, -FRAME - inside);
    }
    if inside <= 0.0 {
        return (0, (inside + FRAME).min(LINE / 2.0 - inside)); // the cells' lines go on in the same black
    }
    let (col, row) = ((u as usize).min(width - 1), (v as usize).min(height - 1));
    let cell = cells[row * width + col];
    let corner = triangle_corner(cell.shape, row, col);
    let (part, clearance) = part_and_clearance(cell.shape, cell.reference, corner, u - col as f64, v - row as f64);
    let color = match part {
        Part::Line => 0,
        Part::Ink => cell.color,
        Part::Ground if cell.color == 4 => 0,
        Part::Ground => 4,
    };
    (color, clearance)
}

/// RGBA, opaque, rows without gaps.
#[derive(Clone, Debug)]
pub struct Raster {
    pub width: usize,
    pub height: usize,
    pub rgba: Vec<u8>,
}

/// Draws the whole figure with its cream field; `pixels` is the longer side. Edges are smoothed.
pub fn raster<K>(figure: &Figure<K>, pixels: usize) -> Result<Raster, BaukodeError> {
    if !(MIN_PIXELS..=MAX_PIXELS).contains(&pixels) {
        return Err(BaukodeError::BadPixels);
    }
    const FINE: usize = 8; // sample points across a pixel that an edge goes through
    let (wide, high) = (figure.width as f64 + 2.0 * MARGIN, figure.height as f64 + 2.0 * MARGIN);
    let unit = pixels as f64 / wide.max(high);
    let side = |cells: f64| ((cells * unit).round() as usize).max(1);
    let (width, height) = (side(wide), side(high));
    // The shorter side is a whole number of pixels: what that adds or takes is shared by both ends.
    let start = |pixels: usize, cells: f64| (cells - pixels as f64 / unit) / 2.0 - MARGIN;
    let (left, top) = (start(width, wide), start(height, high));
    let reach = std::f64::consts::FRAC_1_SQRT_2 / unit; // from a pixel's middle to its corner
    let look = |x: f64, y: f64| color_at(figure.width, figure.height, &figure.cells, left + x / unit, top + y / unit);

    let mut rgba = Vec::with_capacity(width * height * 4);
    for y in 0..height {
        for x in 0..width {
            let (color, clearance) = look(x as f64 + 0.5, y as f64 + 0.5);
            let mut rgb = PALETTE[color as usize];
            if clearance < reach {
                let mut sums = [0u32; 3];
                for i in 0..FINE * FINE {
                    let at = |i: usize| (i as f64 + 0.5) / FINE as f64;
                    let (color, _) = look(x as f64 + at(i % FINE), y as f64 + at(i / FINE));
                    for (sum, value) in sums.iter_mut().zip(PALETTE[color as usize]) {
                        *sum += u32::from(value);
                    }
                }
                let count = (FINE * FINE) as u32;
                rgb = sums.map(|sum| ((sum + count / 2) / count) as u8);
            }
            rgba.extend([rgb[0], rgb[1], rgb[2], 255]);
        }
    }
    Ok(Raster { width, height, rgba })
}
