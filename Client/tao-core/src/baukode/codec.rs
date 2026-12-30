//! A kind and some bytes to the cells of a figure and back (`Baukode/src/codec.js`).

use std::fmt;
use std::sync::OnceLock;

use sha2::{Digest, Sha256};

use super::BaukodeError;

/// Color index of the cream reference cell; never a data color.
pub const CREAM: u8 = 4;
pub const VERSION: u8 = 1;
pub const MIN_SIDE: usize = 7;
pub const MAX_SIDE: usize = 24;
pub const MAX_BYTES: usize = 255;
pub const CHECK_BYTES: usize = 6;
/// Version and kind, and the check.
pub const HEAD_BYTES: usize = 1 + CHECK_BYTES;
/// Parity bytes that erasures may never use up: with none left every input is a codeword.
pub const RESERVED_PARITY: usize = 2;
/// How much of the codeword may be parity, in 48ths. The encoder takes the most that leaves room for
/// the content, the reader tries them all.
pub const LEVELS: [usize; 4] = [12, 16, 21, 27];
/// A size chosen by the encoder has at least this share (its place in `LEVELS`), if one does.
const AUTO_LEVEL: usize = 2;
/// The symbol of a cell that is left over: a red circle.
const FILLER: u8 = 13;
const CHECK_PREFIX: &[u8] = b"baukode/1:";
const MASK_PREFIX: &str = "baukode/mask";

/// Cells across and down.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Size {
    pub width: usize,
    pub height: usize,
}

impl fmt::Display for Size {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(out, "{} x {}", self.width, self.height)
    }
}

/// Which size a figure gets.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub enum Sizing {
    /// The smallest square that holds the text.
    #[default]
    Square,
    /// The smallest size of about this proportion, width / height.
    Aspect(f64),
    Exact(Size),
}

/// `color`: 0 black, 1 blue, 2 yellow, 3 red, 4 cream; `shape`: 0 square, 1 circle, 2 and 3 triangles.
/// A reference cell is a square with a dot.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Cell {
    pub color: u8,
    pub shape: u8,
    pub reference: bool,
}

#[derive(Clone, Debug)]
pub struct Figure<K> {
    pub width: usize,
    pub height: usize,
    pub kind: K,
    pub parity: usize,
    pub word: Vec<u8>,
    /// In reading order.
    pub cells: Vec<Cell>,
}

// --- sizes and layout ---

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Reference {
    pub cell: usize,
    pub color: u8,
}

#[derive(Debug)]
pub struct Format {
    pub width: usize,
    pub height: usize,
    pub refs: Vec<Reference>,
    /// The cells of each byte of the codeword, the one with the high four bits first.
    pub bytes: Vec<[usize; 2]>,
    pub total: usize,
    /// The cell that is left over, if one is.
    pub spare: Option<usize>,
    pub parities: [usize; 4],
}

impl Format {
    /// How many content bytes the size holds with at least the parity of `LEVELS[level]`.
    pub fn capacity(&self, level: usize) -> usize {
        self.total - self.parities[level] - HEAD_BYTES
    }

    pub fn size(&self) -> Size {
        Size { width: self.width, height: self.height }
    }
}

/// Reference cells: the corners, the middle, and one for each of `down` x `across` blocks of about
/// six cells: the block's middle moved one step towards the figure's middle, along the row where
/// block row + block column is even, along the column otherwise.
fn reference_cells(width: usize, height: usize) -> Vec<Reference> {
    let mut refs = Vec::new();
    let mut add = |row: usize, col: usize, color: u8| refs.push(Reference { cell: row * width + col, color });
    add(0, 0, 0);
    add(0, width - 1, 3);
    add(height - 1, width - 1, 1);
    add(height - 1, 0, 2);
    let (mid_row, mid_col) = (height / 2, width / 2);
    add(mid_row, mid_col, CREAM);
    let blocks = |side: usize| ((side + 3) / 6).max(2);
    // One step towards the middle of `count` blocks from block `i`.
    let step = |at: usize, i: usize, count: usize| match (2 * i + 1).cmp(&count) {
        std::cmp::Ordering::Less => at + 1,
        std::cmp::Ordering::Equal => at,
        std::cmp::Ordering::Greater => at - 1,
    };
    let (down, across) = (blocks(height), blocks(width));
    let mut color = 1;
    for i in 0..down {
        for j in 0..across {
            let mut row = (2 * i + 1) * height / (2 * down);
            let mut col = (2 * j + 1) * width / (2 * across);
            if (i + j) % 2 == 1 {
                row = step(row, i, down);
            } else {
                col = step(col, j, across);
            }
            if row.abs_diff(mid_row) <= 1 && col.abs_diff(mid_col) <= 1 {
                continue; // too near the middle cell
            }
            add(row, col, color);
            color = (color + 1) % 4;
        }
    }
    refs.sort_by_key(|reference| reference.cell);
    refs
}

/// The data cells in the order of a walk along the rows, the first from left to right, the next from
/// right to left. Every two of them are a byte; one may be left over.
fn data_cells(width: usize, height: usize, refs: &[Reference]) -> Vec<usize> {
    let mut taken = vec![false; width * height];
    for reference in refs {
        taken[reference.cell] = true;
    }
    (0..height)
        .flat_map(|row| (0..width).map(move |i| row * width + if row % 2 == 1 { width - 1 - i } else { i }))
        .filter(|&cell| !taken[cell])
        .collect()
}

fn make_format(width: usize, height: usize) -> Option<Format> {
    let refs = reference_cells(width, height);
    let path = data_cells(width, height, &refs);
    let total = path.len() / 2;
    if total > MAX_BYTES {
        return None;
    }
    Some(Format {
        width,
        height,
        refs,
        bytes: path.as_chunks::<2>().0.to_vec(),
        total,
        spare: if path.len() % 2 == 1 { path.last().copied() } else { None },
        // Even numbers, rounded up.
        parities: LEVELS.map(|share| 2 * (total * share).div_ceil(96)),
    })
}

/// The layout of a size, or `None` when there is no such size.
pub fn format_of(width: usize, height: usize) -> Option<&'static Format> {
    const SIDES: usize = MAX_SIDE - MIN_SIDE + 1;
    static FORMATS: OnceLock<Vec<Option<Format>>> = OnceLock::new();
    if !(MIN_SIDE..=MAX_SIDE).contains(&width) || !(MIN_SIDE..=MAX_SIDE).contains(&height) {
        return None;
    }
    let formats = FORMATS.get_or_init(|| (0..SIDES * SIDES).map(|i| make_format(MIN_SIDE + i % SIDES, MIN_SIDE + i / SIDES)).collect());
    formats[(height - MIN_SIDE) * SIDES + width - MIN_SIDE].as_ref()
}

/// The sizes of about one proportion (width / height), from the smallest.
fn sizes_of(aspect: f64) -> Vec<&'static Format> {
    (MIN_SIDE..=MAX_SIDE)
        .filter_map(|side| {
            let ratio = if aspect >= 1.0 { aspect } else { 1.0 / aspect };
            let other = (side as f64 * ratio + 0.5).floor() as usize; // saturates
            if aspect >= 1.0 { format_of(other, side) } else { format_of(side, other) }
        })
        .collect()
}

/// The smallest size of a proportion that holds so many bytes with enough parity, or the largest if
/// it holds them at all.
fn smallest(count: usize, aspect: f64) -> Option<&'static Format> {
    let list = sizes_of(aspect);
    list.iter()
        .find(|format| format.capacity(AUTO_LEVEL) >= count)
        .or_else(|| list.last().filter(|format| format.capacity(0) >= count))
        .copied()
}

// --- GF(256), polynomial 0x11d, generator 2 ---

struct Tables {
    exp: [u8; 512],
    log: [u8; 256],
}

const GF: Tables = {
    let mut tables = Tables { exp: [0; 512], log: [0; 256] };
    let (mut i, mut x) = (0, 1u16);
    while i < 255 {
        tables.exp[i] = x as u8;
        tables.exp[i + 255] = x as u8;
        tables.log[x as usize] = i as u8;
        x <<= 1;
        if x & 0x100 != 0 {
            x ^= 0x11d;
        }
        i += 1;
    }
    tables
};
static EXP: [u8; 512] = GF.exp;
static LOG: [u8; 256] = GF.log;

fn mul(a: u8, b: u8) -> u8 {
    if a == 0 || b == 0 { 0 } else { EXP[LOG[a as usize] as usize + LOG[b as usize] as usize] }
}

/// Of a number that is not zero.
fn inv(a: u8) -> u8 {
    EXP[255 - LOG[a as usize] as usize]
}

/// Systematic Reed-Solomon: `message` followed by `parity` bytes.
pub(super) fn rs_encode(message: &[u8], parity: usize) -> Vec<u8> {
    // Generator with the roots 2^0 .. 2^(parity-1), highest power first.
    let mut generator = vec![1u8];
    for &root in &EXP[..parity] {
        let mut next = vec![0; generator.len() + 1];
        for (j, &g) in generator.iter().enumerate() {
            next[j] ^= g;
            next[j + 1] ^= mul(g, root);
        }
        generator = next;
    }
    let mut out = message.to_vec();
    out.resize(message.len() + parity, 0);
    for i in 0..message.len() {
        let factor = out[i];
        for (j, &g) in generator.iter().enumerate().skip(1) {
            out[i + j] ^= mul(g, factor);
        }
    }
    out[..message.len()].copy_from_slice(message);
    out
}

pub(super) fn syndromes(word: &[u8], parity: usize) -> Vec<u8> {
    EXP[..parity].iter().map(|&root| word.iter().fold(0, |sum, &byte| mul(sum, root) ^ byte)).collect()
}

pub(super) struct Fixed {
    pub word: Vec<u8>,
}

/// Corrects errors and erasures; 2 * errors + erasures <= parity. `synd` are the syndromes of
/// `received` for this parity.
pub(super) fn rs_decode(received: &[u8], parity: usize, erased: &[usize], synd: &[u8]) -> Option<Fixed> {
    let n = received.len();
    if erased.len() > parity || n > MAX_BYTES || synd.len() != parity {
        return None;
    }
    if synd.iter().all(|&s| s == 0) {
        return Some(Fixed { word: received.to_vec() });
    }

    // Polynomials below have the lowest power first. The locator starts with the erasures.
    let mut locator = vec![0u8; parity + 1];
    locator[0] = 1;
    for (k, &pos) in erased.iter().enumerate() {
        let x = EXP[n - 1 - pos];
        for j in (1..=k + 1).rev() {
            locator[j] ^= mul(locator[j - 1], x);
        }
    }
    // Berlekamp-Massey continued from the erasure locator.
    let mut prev = locator.clone();
    let mut length = erased.len();
    for step in erased.len()..parity {
        let delta = (0..=step).fold(0, |sum, j| sum ^ mul(locator[j], synd[step - j]));
        prev.rotate_right(1);
        prev[0] = 0;
        if delta == 0 {
            continue;
        }
        let next: Vec<u8> = locator.iter().zip(&prev).map(|(&l, &p)| l ^ mul(delta, p)).collect();
        if 2 * length <= step + erased.len() {
            length = step + 1 + erased.len() - length;
            let scale = inv(delta);
            for (p, &l) in prev.iter_mut().zip(&locator) {
                *p = mul(l, scale);
            }
        }
        locator = next;
    }
    let degree = locator.iter().rposition(|&l| l != 0).unwrap_or(0);
    if degree != length || degree < erased.len() || 2 * (degree - erased.len()) + erased.len() > parity {
        return None;
    }

    // Roots, then Forney with first root 2^0.
    let omega: Vec<u8> =
        (0..parity).map(|i| (0..=i.min(degree)).fold(0, |sum, j| sum ^ mul(locator[j], synd[i - j]))).collect();
    let evaluate = |poly: &[u8], x: u8| poly.iter().rev().fold(0, |sum, &c| mul(sum, x) ^ c);
    let mut word = received.to_vec();
    let mut roots = 0;
    for (pos, byte) in word.iter_mut().enumerate() {
        let power = n - 1 - pos;
        let xi = EXP[(255 - power) % 255];
        if evaluate(&locator[..=degree], xi) != 0 {
            continue;
        }
        roots += 1;
        let (mut den, mut step) = (0, 1);
        let xi2 = mul(xi, xi);
        for j in (1..=degree).step_by(2) {
            den ^= mul(locator[j], step);
            step = mul(step, xi2);
        }
        if den == 0 {
            return None;
        }
        *byte ^= mul(mul(evaluate(&omega, xi), inv(den)), EXP[power]);
    }
    (roots == degree && syndromes(&word, parity).iter().all(|&s| s == 0)).then_some(Fixed { word })
}

// --- the check and the mask ---

/// The first 6 bytes of SHA-256 of the prefix and everything before the check.
fn check_bytes(head: &[u8]) -> [u8; CHECK_BYTES] {
    let digest = Sha256::new().chain_update(CHECK_PREFIX).chain_update(head).finalize();
    std::array::from_fn(|i| digest[i])
}

/// Fixed whitening, so that no content looks empty.
fn mask() -> &'static [u8; 256] {
    static MASK: OnceLock<[u8; 256]> = OnceLock::new();
    MASK.get_or_init(|| {
        let mut mask = [0; 256];
        for (i, block) in mask.as_chunks_mut::<32>().0.iter_mut().enumerate() {
            block.copy_from_slice(&Sha256::digest(format!("{MASK_PREFIX}{i}").as_bytes()));
        }
        mask
    })
}

// --- figures ---

fn choose_format(count: usize, sizing: Sizing) -> Result<&'static Format, BaukodeError> {
    let size = match sizing {
        Sizing::Exact(size) => size,
        Sizing::Square | Sizing::Aspect(_) => {
            let wanted = if let Sizing::Aspect(aspect) = sizing { aspect } else { 1.0 };
            if wanted.is_nan() || wanted <= 0.0 || sizes_of(wanted).is_empty() {
                return Err(BaukodeError::BadSize);
            }
            return smallest(count, wanted).ok_or_else(|| BaukodeError::TooLong { needs: smallest(count, 1.0).map(Format::size) });
        }
    };
    let format = format_of(size.width, size.height).ok_or(BaukodeError::BadSize)?;
    if format.capacity(0) >= count {
        return Ok(format);
    }
    Err(match smallest(count, size.width as f64 / size.height as f64).or_else(|| smallest(count, 1.0)) {
        Some(next) => BaukodeError::TooSmall { needs: next.size() },
        None => BaukodeError::TooLong { needs: None },
    })
}

pub fn encode_bytes(kind: u8, bytes: &[u8], sizing: Sizing) -> Result<Figure<u8>, BaukodeError> {
    let format = choose_format(bytes.len(), sizing)?;
    // The most parity that leaves room; `choose_format` saw that the least does.
    let level = (0..LEVELS.len()).rev().find(|&level| format.capacity(level) >= bytes.len()).unwrap_or(0);
    let parity = format.parities[level];
    let mut message = vec![0; format.total - parity];
    let end = message.len() - CHECK_BYTES;
    message[0] = (VERSION << 4) | kind;
    message[1..=bytes.len()].copy_from_slice(bytes);
    let check = check_bytes(&message[..end]);
    message[end..].copy_from_slice(&check);
    let word = rs_encode(&message, parity);
    Ok(Figure { width: format.width, height: format.height, kind, parity, cells: cells_from_word(&word, format), word })
}

fn cells_from_word(word: &[u8], format: &Format) -> Vec<Cell> {
    let mut cells = vec![Cell::default(); format.width * format.height];
    let data = |symbol: u8| Cell { color: symbol >> 2, shape: symbol & 3, reference: false };
    for reference in &format.refs {
        cells[reference.cell] = Cell { color: reference.color, shape: 0, reference: true };
    }
    for ((&[high, low], &byte), &white) in format.bytes.iter().zip(word).zip(mask()) {
        cells[high] = data((byte ^ white) >> 4);
        cells[low] = data((byte ^ white) & 15);
    }
    if let Some(spare) = format.spare {
        cells[spare] = data(FILLER);
    }
    cells
}

#[derive(Debug)]
pub struct Decoded<T> {
    pub content: T,
    pub parity: usize,
    /// How many bytes of the codeword were read wrong.
    pub corrected: usize,
}

/// `symbols`: per cell, color * 4 + shape (reference cells and the spare one ignored). `confidence`:
/// per cell, any scale, higher is surer; without it only errors are corrected. `accept(kind, bytes)`:
/// what the content (with the zeros after it) means, or `None` to refuse. Tries growing numbers of
/// erasures up to all parity but `RESERVED_PARITY`, least sure bytes first, with every share of
/// parity; takes only what passes the check.
pub fn decode_bytes<T>(
    symbols: &[u8],
    confidence: Option<&[f32]>,
    format: &Format,
    accept: impl Fn(u8, &[u8]) -> Option<T>,
) -> Option<Decoded<T>> {
    let count = format.width * format.height;
    if symbols.len() != count || confidence.is_some_and(|c| c.len() != count) {
        return None;
    }
    let word: Vec<u8> =
        format.bytes.iter().zip(mask()).map(|(&[high, low], &white)| ((symbols[high] << 4) | (symbols[low] & 15)) ^ white).collect();
    let mut order: Vec<usize> = Vec::new();
    if let Some(confidence) = confidence {
        let sure: Vec<f32> = format.bytes.iter().map(|&[high, low]| confidence[high].min(confidence[low])).collect();
        order = (0..format.total).collect();
        order.sort_by(|&a, &b| sure[a].total_cmp(&sure[b])); // stable: equal ones by number
    }
    // All roots of a smaller parity are roots of a larger one, so one row of syndromes serves all.
    let all = syndromes(&word, format.parities[LEVELS.len() - 1]);
    for round in 0.. {
        let mut more = false;
        for parity in format.parities {
            let step = (2 * (parity >> 4)).max(2);
            let most = if confidence.is_some() { parity - RESERVED_PARITY } else { 0 };
            if round > 0 && (round - 1) * step >= most {
                continue;
            }
            more = true;
            let erased = &order[..most.min(round * step)];
            let Some(fixed) = rs_decode(&word, parity, erased, &all[..parity]) else { continue };
            let Some(content) = open(&fixed.word[..format.total - parity], &accept) else { continue };
            let corrected = fixed.word.iter().zip(&word).filter(|(a, b)| a != b).count();
            return Some(Decoded { content, parity, corrected });
        }
        if !more {
            break;
        }
    }
    None
}

fn open<T>(message: &[u8], accept: impl Fn(u8, &[u8]) -> Option<T>) -> Option<T> {
    let (head, check) = message.split_at(message.len() - CHECK_BYTES);
    if check != check_bytes(head) || head[0] >> 4 != VERSION {
        return None;
    }
    accept(head[0] & 15, &head[1..])
}
