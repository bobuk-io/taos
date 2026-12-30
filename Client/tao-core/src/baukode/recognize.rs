//! From a picture to the text of the figure in it (`Baukode/src/recognize.js`). No model: threshold,
//! outline, four lines, homography, colors measured on the figure itself, blurred templates. The
//! order of attempts and the thresholds are those of the reference; its README.md explains them.

use std::sync::OnceLock;
use std::time::{Duration, Instant};

use super::codec::{self, Format, MAX_SIDE, MIN_SIDE, Reference, Size};
use super::content::{self, Content};
use super::draw::{FIELD, FRAME, PALETTE, Part, part_at};
use super::picture::{Level, Picture};

type Point = [f64; 2];
type Quad = [Point; 4];
type Homography = [f64; 9];
type Color = [f32; 3];

/// What was read. `corners` are the outer corners of the black frame in the picture's pixels, the
/// figure's own top left one first, then clockwise as the figure is seen upright.
#[derive(Clone, Debug)]
pub struct Reading {
    pub content: Content,
    pub size: Size,
    pub corners: [[f64; 2]; 4],
    /// How many bytes of the codeword were read wrong, and how many are parity.
    pub corrected: usize,
    pub parity: usize,
}

fn distance(a: Point, b: Point) -> f64 {
    (a[0] - b[0]).hypot(a[1] - b[1])
}

fn brightest(c: Color) -> f32 {
    c[0].max(c[1]).max(c[2])
}

fn median(mut list: Vec<f64>) -> f64 {
    let middle = list.len() / 2;
    *list.select_nth_unstable_by(middle, f64::total_cmp).1
}

// --- homography ---

/// The projective map that takes four points to four points.
fn homography(from: &Quad, to: &Quad) -> Option<Homography> {
    let mut rows = [[0.0f64; 9]; 8];
    for i in 0..4 {
        let ([x, y], [u, v]) = (from[i], to[i]);
        rows[2 * i] = [x, y, 1.0, 0.0, 0.0, 0.0, -u * x, -u * y, u];
        rows[2 * i + 1] = [0.0, 0.0, 0.0, x, y, 1.0, -v * x, -v * y, v];
    }
    for c in 0..8 {
        let mut best = c;
        for r in c + 1..8 {
            if rows[r][c].abs() > rows[best][c].abs() {
                best = r;
            }
        }
        if rows[best][c].is_nan() || rows[best][c].abs() < 1e-10 {
            return None;
        }
        rows.swap(c, best);
        let pivot = rows[c];
        for (r, row) in rows.iter_mut().enumerate() {
            let f = row[c] / pivot[c];
            if r != c && f != 0.0 {
                for k in c..9 {
                    row[k] -= f * pivot[k];
                }
            }
        }
    }
    let mut out = [1.0; 9];
    for (i, row) in rows.iter().enumerate() {
        out[i] = row[8] / row[i];
    }
    Some(out)
}

#[inline]
fn project(h: &Homography, [u, v]: Point) -> Point {
    let w = h[6] * u + h[7] * v + h[8];
    [(h[0] * u + h[1] * v + h[2]) / w, (h[3] * u + h[4] * v + h[5]) / w]
}

/// The outer corners of the frame of a grid, in cells; `width` and `height` need not be whole.
fn frame_corners([width, height]: Point) -> Quad {
    [[-FRAME, -FRAME], [width + FRAME, -FRAME], [width + FRAME, height + FRAME], [-FRAME, height + FRAME]]
}
const UNIT: Quad = [[0.0, 0.0], [1.0, 0.0], [1.0, 1.0], [0.0, 1.0]];

// --- finding the frame ---

/// One threshold pass: window (a share of the picture's long side), factor of the mean, gap to
/// close, and what to outline: the dark frame, or the light field around it, which is the cleaner
/// of the two when the screen around the figure is dark.
struct Pass {
    window: usize,
    factor: f32,
    close: usize,
    light: bool,
}

const PASSES: [Pass; 8] = [
    Pass { window: 24, factor: 0.85, close: 0, light: false },
    Pass { window: 70, factor: 0.92, close: 0, light: false },
    Pass { window: 24, factor: 0.85, close: 0, light: true },
    Pass { window: 9, factor: 0.8, close: 0, light: false },
    Pass { window: 40, factor: 0.95, close: 0, light: false },
    Pass { window: 70, factor: 0.9, close: 1, light: false },
    Pass { window: 24, factor: 0.85, close: 3, light: false },
    Pass { window: 24, factor: 0.9, close: 5, light: false },
];

/// Sums of everything above and left, for the mean of any rectangle. A searched picture is at most
/// 2600 x 2600, which 32 bits hold.
struct Integral {
    line: usize,
    sums: Vec<u32>,
}

impl Integral {
    fn of(bright: &[u8], width: usize) -> Self {
        let line = width + 1;
        let mut sums = vec![0u32; line];
        sums.reserve(bright.len() / width * line);
        for pixels in bright.chunks_exact(width) {
            let above = sums.len() - line;
            let mut row = 0u32;
            sums.push(0);
            for (x, &value) in pixels.iter().enumerate() {
                row = row.wrapping_add(u32::from(value));
                sums.push(sums[above + x + 1].wrapping_add(row));
            }
        }
        Self { line, sums }
    }

    fn sum(&self, x0: usize, y0: usize, x1: usize, y1: usize) -> u32 {
        let at = |x: usize, y: usize| self.sums[y * self.line + x];
        at(x1, y1).wrapping_sub(at(x1, y0)).wrapping_sub(at(x0, y1)).wrapping_add(at(x0, y0))
    }
}

/// Whether each pixel is `dark`: below the mean around it.
fn threshold(bright: &[u8], width: usize, integral: &Integral, radius: usize, factor: f32) -> Vec<bool> {
    let height = bright.len() / width;
    let mut out = vec![false; bright.len()];
    for (y, (pixels, line)) in bright.chunks_exact(width).zip(out.chunks_exact_mut(width)).enumerate() {
        let (y0, y1) = (y.saturating_sub(radius), height.min(y + radius + 1));
        let is_dark = |value: u8, sum: u32, area: usize| (f32::from(value) + 2.0) * (area as f32) < sum as f32 * factor;
        let edge = |x: usize| {
            let (x0, x1) = (x.saturating_sub(radius), width.min(x + radius + 1));
            is_dark(pixels[x], integral.sum(x0, y0, x1, y1), (x1 - x0) * (y1 - y0))
        };
        // Away from the sides the window has one area.
        let full = 2 * radius + 1;
        let (left, right) = if width > full { (radius, width - radius) } else { (width, width) };
        for x in (0..left).chain(right..width) {
            line[x] = edge(x);
        }
        if left < right {
            let (upper, lower) = (&integral.sums[y0 * integral.line..][..=width], &integral.sums[y1 * integral.line..][..=width]);
            let area = full * (y1 - y0);
            let corners = upper.iter().zip(&upper[full..]).zip(lower.iter().zip(&lower[full..]));
            for ((out, &value), ((a, b), (c, d))) in line[left..right].iter_mut().zip(&pixels[left..right]).zip(corners) {
                *out = is_dark(value, d.wrapping_sub(*b).wrapping_sub(*c).wrapping_add(*a), area);
            }
        }
    }
    out
}

/// Marked pixels grown by `radius` (a square), so that small gaps close.
fn grow(marked: &[bool], width: usize, radius: usize) -> Vec<bool> {
    let add = |out: &mut [bool], src: &[bool]| out.iter_mut().zip(src).for_each(|(out, &src)| *out |= src);
    let mut wide = marked.to_vec();
    for (out, src) in wide.chunks_exact_mut(width).zip(marked.chunks_exact(width)) {
        for k in 1..=radius.min(width - 1) {
            add(&mut out[k..], src);
            add(out, &src[k..]);
        }
    }
    let mut out = wide.clone();
    for k in 1..=radius.min(marked.len() / width - 1) {
        add(&mut out[k * width..], &wide);
        add(&mut out, &wide[k * width..]);
    }
    out
}

fn invert(marked: &mut [bool]) {
    for value in marked {
        *value = !*value;
    }
}

/// A connected part of the marked pixels: its box, and its outer outline.
struct Component {
    x0: usize,
    y0: usize,
    w: usize,
    h: usize,
    outline: Vec<Point>,
}

/// Marked components large enough to be a frame, the largest first. The outline are the pixels that
/// touch the light reached from outside, not the ones around holes.
fn components(marked: &[bool], width: usize, min_side: usize) -> Vec<Component> {
    // A border of unmarked pixels spares the checks for the picture's ends.
    let (line, height) = (width + 2, marked.len() / width);
    const FREE: u32 = u32::MAX; // marked and not reached yet
    let mut labels = vec![0u32; line * (height + 2)];
    for (y, row) in marked.chunks_exact(width).enumerate() {
        for (label, &dark) in labels[(y + 1) * line + 1..].iter_mut().zip(row) {
            *label = if dark { FREE } else { 0 };
        }
    }
    let around = [1, line - 1, line, line + 1];
    let mut stack: Vec<usize> = Vec::new();
    let mut found = Vec::new();
    let mut label = 0;
    for start in 0..labels.len() {
        if labels[start] != FREE {
            continue;
        }
        label += 1;
        labels[start] = label;
        stack.push(start);
        let (mut x0, mut x1, mut y0, mut y1) = (usize::MAX, 0, usize::MAX, 0);
        while let Some(p) = stack.pop() {
            let (x, y) = (p % line - 1, p / line - 1);
            (x0, x1, y0, y1) = (x0.min(x), x1.max(x), y0.min(y), y1.max(y));
            for step in around {
                for q in [p + step, p - step] {
                    if labels[q] == FREE {
                        labels[q] = label;
                        stack.push(q);
                    }
                }
            }
        }
        let (w, h) = (x1 - x0 + 1, y1 - y0 + 1);
        if w.max(h) >= min_side && w.min(h) * 5 >= min_side * 2 {
            found.push((label, Component { x0, y0, w, h, outline: Vec::new() }));
        }
    }
    found.sort_by_key(|(_, part)| std::cmp::Reverse(part.w * part.h));
    found.truncate(24);
    found
        .into_iter()
        .map(|(label, mut part)| {
            part.outline = outline_of(&labels, line, label, &part, &mut stack);
            part
        })
        .collect()
}

fn outline_of(labels: &[u32], line: usize, label: u32, part: &Component, stack: &mut Vec<usize>) -> Vec<Point> {
    // Flood from a one pixel border around the box; `labels` has such a border around the picture.
    let (w, h) = (part.w + 2, part.h + 2);
    let mut seen = vec![false; w * h];
    let mut outline = Vec::new();
    stack.clear();
    stack.push(0);
    seen[0] = true;
    while let Some(p) = stack.pop() {
        let (x, y) = (p % w, p / w);
        let next = [(x + 1 < w, p + 1), (x > 0, p.wrapping_sub(1)), (y + 1 < h, p + w), (y > 0, p.wrapping_sub(w))];
        for (exists, q) in next {
            if !exists || seen[q] {
                continue;
            }
            seen[q] = true;
            let (x, y) = (part.x0 + q % w, part.y0 + q / w);
            if labels[y * line + x] == label {
                outline.push([x as f64 - 1.0, y as f64 - 1.0]);
            } else {
                stack.push(q);
            }
        }
    }
    outline
}

fn cross(o: Point, a: Point, b: Point) -> f64 {
    (a[0] - o[0]) * (b[1] - o[1]) - (a[1] - o[1]) * (b[0] - o[0])
}

fn convex_hull(points: &[Point]) -> Vec<Point> {
    let mut sorted = points.to_vec();
    sorted.sort_unstable_by(|a, b| a[0].total_cmp(&b[0]).then(a[1].total_cmp(&b[1])));
    let half = |list: &mut dyn Iterator<Item = &Point>| {
        let mut out: Vec<Point> = Vec::new();
        for &p in list {
            while out.len() > 1 && cross(out[out.len() - 2], out[out.len() - 1], p) <= 0.0 {
                out.pop();
            }
            out.push(p);
        }
        out.pop();
        out
    };
    let mut hull = half(&mut sorted.iter());
    hull.extend(half(&mut sorted.iter().rev()));
    hull
}

fn intersect(p: Point, d: Point, q: Point, e: Point) -> Option<Point> {
    let det = d[0] * e[1] - d[1] * e[0];
    if det.abs() < 1e-9 {
        return None;
    }
    let t = ((q[0] - p[0]) * e[1] - (q[1] - p[1]) * e[0]) / det;
    Some([p[0] + t * d[0], p[1] + t * d[1]])
}

/// The hull reduced to four corners: again and again drop the side whose removal, with its
/// neighbours prolonged until they meet, adds the least area. A corner hidden by a finger is a short
/// extra side, so it grows back.
fn hull_to_quad(mut poly: Vec<Point>) -> Option<Quad> {
    while poly.len() > 4 {
        let n = poly.len();
        let mut best: Option<(f64, usize, Point)> = None;
        for i in 0..n {
            let (a, b, c, d) = (poly[(i + n - 1) % n], poly[i], poly[(i + 1) % n], poly[(i + 2) % n]);
            let (u, w) = ([b[0] - a[0], b[1] - a[1]], [d[0] - c[0], d[1] - c[1]]);
            if u[0] * w[1] - u[1] * w[0] <= 1e-9 {
                continue;
            }
            let Some(p) = intersect(b, u, c, w) else { continue };
            let area = cross(b, p, c).abs() / 2.0;
            if best.is_none_or(|(least, ..)| area < least) {
                best = Some((area, i, p));
            }
        }
        let (_, i, p) = best?;
        poly[i] = p;
        poly.remove((i + 1) % n);
    }
    poly.try_into().ok()
}

/// Quads from the strongest straight runs of an outline, for frames with something stuck to them.
/// Every outline pixel votes with the direction its light side faces, so a side of the frame never
/// pairs with the inside of another, and four sides must face outwards all around.
fn quads_from_lines(outline: &[Point], integral: &Integral, light: bool) -> Vec<Quad> {
    const TURNS: usize = 120;
    const STEP: f64 = 2.0 * std::f64::consts::PI / TURNS as f64;
    const ACROSS: f64 = 1.5; // pixels a bin
    const R: isize = 3;
    let (width, height) = (integral.line - 1, integral.sums.len() / integral.line - 1);
    let sign = if light { -1.0 } else { 1.0 };
    let mean = |x0: isize, y0: isize, x1: isize, y1: isize| {
        let (a, b) = (x0.max(0) as usize, y0.max(0) as usize);
        let (c, d) = ((x1.max(0) as usize).min(width), (y1.max(0) as usize).min(height));
        if c > a && d > b { f64::from(integral.sum(a, b, c, d)) / ((c - a) * (d - b)) as f64 } else { 0.0 }
    };
    let count = outline.len() as f64;
    let ox = outline.iter().map(|p| p[0]).sum::<f64>() / count;
    let oy = outline.iter().map(|p| p[1]).sum::<f64>() / count;
    let reach = outline.iter().map(|&p| distance(p, [ox, oy])).fold(0.0, f64::max);
    let bins = (2.0 * reach / ACROSS).ceil() as usize + 3;
    let turned: Vec<(f64, f64)> = (0..TURNS).map(|a| (a as f64 * STEP).sin_cos()).collect();
    let mut votes = vec![0u32; TURNS * bins];
    for &[px, py] in outline {
        let (x, y) = (px as isize, py as isize);
        let gx = mean(x + 1, y - R, x + 1 + R, y + R + 1) - mean(x - R, y - R, x, y + R + 1);
        let gy = mean(x - R, y + 1, x + R + 1, y + 1 + R) - mean(x - R, y - R, x + R + 1, y);
        if gx.abs() + gy.abs() < 4.0 {
            continue;
        }
        let facing = ((sign * gy).atan2(sign * gx) / STEP + 0.5).floor() as isize;
        for k in -3..=3 {
            let a = (facing + k).rem_euclid(TURNS as isize) as usize;
            let (sin, cos) = turned[a];
            let rho = (px - ox) * cos + (py - oy) * sin;
            let bin = ((rho + reach) / ACROSS).round() as usize;
            votes[a * bins + bin.min(bins - 1)] += 1;
        }
    }
    struct Line {
        turn: usize,
        at: f64,
        votes: f64,
    }
    let mut lines: Vec<Line> = Vec::new();
    for _ in 0..11 {
        let mut top = 0;
        for (i, &v) in votes.iter().enumerate() {
            if v > votes[top] {
                top = i;
            }
        }
        if votes[top] < 9 {
            break;
        }
        let (a, b) = (top / bins, top % bins);
        lines.push(Line { turn: a, at: b as f64 * ACROSS - reach, votes: f64::from(votes[top]) });
        for da in 0..9 {
            let row = (a + TURNS + da - 4) % TURNS * bins;
            votes[row + b.saturating_sub(3)..=row + (b + 3).min(bins - 1)].fill(0);
        }
    }
    lines.sort_by_key(|line| line.turn);
    let meet = |l: &Line, m: &Line| {
        let ((ls, lc), (ms, mc)) = (turned[l.turn], turned[m.turn]);
        let det = ms * lc - mc * ls;
        [ox + (l.at * ms - m.at * ls) / det, oy + (m.at * lc - l.at * mc) / det]
    };
    // 40 to 140 degrees between neighbours.
    let apart = |l: &Line, m: &Line| {
        let turns = (m.turn + TURNS - l.turn) % TURNS;
        turns * 9 >= TURNS && turns * 18 <= TURNS * 7
    };
    let mut quads: Vec<(f64, Quad)> = Vec::new();
    for (i, first) in lines.iter().enumerate() {
        for (j, second) in lines.iter().enumerate().skip(i + 1).filter(|(_, line)| apart(first, line)) {
            for (k, third) in lines.iter().enumerate().skip(j + 1).filter(|(_, line)| apart(second, line)) {
                for fourth in lines[k + 1..].iter().filter(|line| apart(third, line) && apart(line, first)) {
                    let quad = [meet(fourth, first), meet(first, second), meet(second, third), meet(third, fourth)];
                    if signed_area(&quad) <= 0.0 || !plausible(&quad, 24.0) {
                        continue;
                    }
                    // Votes against the length of the outline they should cover.
                    let around: f64 = side_lengths(&quad).iter().sum();
                    let sum = first.votes + second.votes + third.votes + fourth.votes;
                    quads.push((sum * (sum / around).min(1.0), quad));
                }
            }
        }
    }
    quads.sort_by(|p, q| q.0.total_cmp(&p.0));
    quads.into_iter().take(14).map(|(_, quad)| quad).collect()
}

fn signed_area(quad: &Quad) -> f64 {
    (0..4).map(|i| (quad[i], quad[(i + 1) % 4])).map(|(a, b)| a[0] * b[1] - a[1] * b[0]).sum::<f64>() / 2.0
}

fn clockwise(mut quad: Quad) -> Quad {
    if signed_area(&quad) < 0.0 {
        quad.reverse();
    }
    quad
}

fn side_lengths(quad: &Quad) -> [f64; 4] {
    std::array::from_fn(|i| distance(quad[i], quad[(i + 1) % 4]))
}

fn shortest(quad: &Quad) -> f64 {
    side_lengths(quad).into_iter().fold(f64::INFINITY, f64::min)
}

/// Convex and not too stretched for a figure seen at a slant.
fn plausible(quad: &Quad, min_side: f64) -> bool {
    let s = side_lengths(quad);
    let bent = (0..4).all(|i| cross(quad[i], quad[(i + 1) % 4], quad[(i + 2) % 4]) / (s[i] * s[(i + 1) % 4] + 1e-9) >= 0.25);
    let (least, most) = (shortest(quad), s.into_iter().fold(0.0, f64::max));
    bent && most.is_finite() && least >= min_side && most / least < 8.0
}

/// A width and height in cells for a frame whose long side has `count` cells, going by its looks.
fn guess_size(quad: &Quad, count: f64) -> Point {
    let s = side_lengths(quad);
    let (across, along) = (s[0] + s[2], s[1] + s[3]);
    if across > along { [count, (count * along / across).max(5.0)] } else { [(count * across / along).max(5.0), count] }
}

/// The point at the share `t` of a side of the grid, `off` cells outside of it.
fn beside_frame(side: usize, t: f64, off: f64, [width, height]: Point) -> Point {
    match side {
        0 => [t * width, -off],
        1 => [width + off, t * height],
        2 => [t * width, height + off],
        _ => [-off, t * height],
    }
}

/// The share of points along the four sides where the inside is darker than the outside.
fn frame_support(img: &Level, quad: &Quad, size: Point) -> f64 {
    let Some(h) = homography(&frame_corners(size), quad) else { return 0.0 };
    let at = |p: Point| {
        let [x, y] = project(&h, p);
        brightest(img.sample(x, y))
    };
    let (mut good, mut weakest) = (0, 18);
    for side in 0..4 {
        let here = (0..18)
            .filter(|&i| {
                let t = (f64::from(i) + 0.5) / 18.0;
                let inside = at(beside_frame(side, t, FRAME / 2.0, size));
                let outside = at(beside_frame(side, t, FRAME + FIELD * 0.45, size));
                outside - inside > 8.0 && inside < outside * 0.9
            })
            .count();
        good += here;
        weakest = weakest.min(here);
    }
    good as f64 / 72.0 - if (weakest as f64) / 18.0 < 0.12 { 0.25 } else { 0.0 }
}

/// The frame's corners when the outline is the outer edge of the field around it: from every side
/// inwards to the strongest fall from light to dark, and the median of 24 such depths.
fn frame_inside(img: &Level, field: &Quad) -> Option<Quad> {
    const DEPTHS: usize = 56;
    let depth = |k: usize| 0.12 * k as f64 / (DEPTHS - 1) as f64;
    let h = homography(&UNIT, field)?;
    let mut shift = [0.0; 4];
    for (side, shift) in shift.iter_mut().enumerate() {
        let mut found = Vec::new();
        for i in 0..24 {
            let t = 0.12 + 0.76 * (f64::from(i) + 0.5) / 24.0;
            let values: [f32; DEPTHS] = std::array::from_fn(|k| {
                let d = depth(k);
                let [x, y] = project(&h, [[t, d], [1.0 - d, t], [t, 1.0 - d], [d, t]][side]);
                brightest(img.sample(x, y))
            });
            let (mut at, mut fall) = (None, 8.0);
            for k in 6..DEPTHS - 2 {
                if values[k - 2] - values[k + 2] > fall {
                    (at, fall) = (Some(k), values[k - 2] - values[k + 2]);
                }
            }
            found.extend(at.map(depth));
        }
        if found.len() < 10 {
            return None;
        }
        *shift = median(found);
    }
    let [top, right, bottom, left] = shift;
    Some([[left, top], [1.0 - right, top], [1.0 - right, 1.0 - bottom], [left, 1.0 - bottom]].map(|p| project(&h, p)))
}

// --- how many cells ---

/// The outlines of the cells stand at regular places: (FRAME + i) / (count + 2 * FRAME) of the
/// frame's width. For every count from MIN_SIDE to MAX_SIDE: how far the picture's changes at those
/// places rise above the usual, in standard errors; the best first. `down`: along the columns, for
/// the height.
fn count_scores(img: &Level, h: &Homography, down: bool) -> Vec<(usize, f64)> {
    const ACROSS: usize = 288;
    const LINES: usize = 28;
    let mut change = [0.0f64; ACROSS];
    for line in 0..LINES {
        let t = 0.05 + 0.9 * (line as f64 + 0.5) / LINES as f64;
        let row: [Color; ACROSS] = std::array::from_fn(|i| {
            let s = (i as f64 + 0.5) / ACROSS as f64;
            let [x, y] = project(h, if down { [t, s] } else { [s, t] });
            img.sample(x, y)
        });
        // The change over two samples belongs to the one between them.
        for (sum, three) in change[1..].iter_mut().zip(row.windows(3)) {
            let differ: f32 = (0..3).map(|ch| (three[2][ch] - three[0][ch]).abs()).sum();
            *sum += f64::from(differ.min(90.0));
        }
    }
    let middle = &change[6..ACROSS - 6];
    let mean = middle.iter().sum::<f64>() / middle.len() as f64;
    let square = middle.iter().map(|v| v * v).sum::<f64>() / middle.len() as f64;
    let spread = (square - mean * mean).max(0.0).sqrt() + 1e-6;
    let mut scores: Vec<(usize, f64)> = (MIN_SIDE..=MAX_SIDE)
        .map(|count| {
            let sum: f64 = (1..count)
                .map(|i| {
                    let at = (FRAME + i as f64) / (count as f64 + 2.0 * FRAME) * ACROSS as f64 - 0.5;
                    let k = at as usize;
                    change[k] + (at - k as f64) * (change[k + 1] - change[k])
                })
                .sum();
            let places = (count - 1) as f64;
            (count, (sum / places - mean) / spread * places.sqrt())
        })
        .collect();
    scores.sort_by(|a, b| b.1.total_cmp(&a.1));
    scores
}

// --- corners to a fraction of a pixel ---

#[derive(Clone, Copy)]
struct Line {
    p: Point,
    d: Point,
}

impl Line {
    fn far(&self, q: Point) -> f64 {
        ((q[0] - self.p[0]) * self.d[1] - (q[1] - self.p[1]) * self.d[0]).abs()
    }
}

/// The line most of the points agree with to about `unit` pixels.
fn fit_line(points: &[Point], unit: f64) -> Option<Line> {
    // Start from the pair of points most others agree with, then least squares on those.
    let mut best: Option<(usize, Line)> = None;
    for (i, &a) in points.iter().enumerate() {
        for &b in points.iter().skip(i + 4).step_by(3) {
            let length = distance(a, b);
            if length < 1e-6 {
                continue;
            }
            let line = Line { p: a, d: [(b[0] - a[0]) / length, (b[1] - a[1]) / length] };
            let near = points.iter().filter(|&&p| line.far(p) < 0.75 * unit).count();
            if best.is_none_or(|(most, _)| near > most) {
                best = Some((near, line));
            }
        }
    }
    let (_, mut line) = best.filter(|&(near, _)| near >= 6)?;
    for _ in 0..2 {
        let near: Vec<Point> = points.iter().copied().filter(|&p| line.far(p) < 0.75 * unit).collect();
        if near.len() < 5 {
            return Some(line);
        }
        let count = near.len() as f64;
        let mx = near.iter().map(|p| p[0]).sum::<f64>() / count;
        let my = near.iter().map(|p| p[1]).sum::<f64>() / count;
        let (mut xx, mut xy, mut yy) = (0.0, 0.0, 0.0);
        for q in &near {
            let (a, b) = (q[0] - mx, q[1] - my);
            xx += a * a;
            xy += a * b;
            yy += b * b;
        }
        let (sin, cos) = (0.5 * (2.0 * xy).atan2(xx - yy)).sin_cos();
        line = Line { p: [mx, my], d: [cos, sin] };
    }
    Some(line)
}

/// Moves the sides of a frame of about `size` cells to its edge, looking `reach` cells to both sides.
fn refine(img: &Level, quad: &Quad, size: Point, reach: f64) -> Quad {
    let Some(h) = homography(&frame_corners(size), quad) else { return *quad };
    let cell = cell_size(quad, size);
    let steps = ((2.0 * reach * cell / img.scale).round() as usize).min(16) * 2 + 1;
    let steps = steps.max(9);
    let lines: [Line; 4] = std::array::from_fn(|side| {
        let mut points = Vec::new();
        for i in 0..36 {
            let place = |k: f64| {
                let off = FRAME + (k / (steps - 1) as f64 * 2.0 - 1.0) * reach;
                project(&h, beside_frame(side, (f64::from(i) + 0.5) / 36.0, off, size))
            };
            let mut values = [0.0f32; 33];
            for (k, value) in values[..steps].iter_mut().enumerate() {
                let [x, y] = place(k as f64);
                *value = brightest(img.sample(x, y));
            }
            // The strongest rise from dark (inside) to light (outside).
            let slope = |k: usize| if k < 1 || k > steps - 2 { 0.0 } else { values[k + 1] - values[k - 1] };
            let (mut at, mut rise) = (None, 7.0);
            for k in 1..steps - 1 {
                if slope(k) > rise {
                    (at, rise) = (Some(k), slope(k));
                }
            }
            let Some(at) = at else { continue };
            let (a, b, c) = (slope(at - 1), slope(at), slope(at + 1));
            let bend = a - 2.0 * b + c;
            let shift = if bend < 0.0 { (0.5 * (a - c) / bend).clamp(-0.5, 0.5) } else { 0.0 };
            points.push(place(at as f64 + f64::from(shift)));
        }
        let line = if points.len() >= 8 { fit_line(&points, (cell * 0.06).max(1.0)) } else { None };
        let (a, b) = (quad[side], quad[(side + 1) % 4]);
        line.unwrap_or(Line { p: a, d: [b[0] - a[0], b[1] - a[1]] })
    });
    let mut next = *quad;
    for (i, corner) in next.iter_mut().enumerate() {
        let (before, line) = (lines[(i + 3) % 4], lines[i]);
        let Some(point) = intersect(before.p, before.d, line.p, line.d) else { return *quad };
        *corner = point;
    }
    // A corner may not run away further than the search did.
    let ran = next.iter().zip(quad).any(|(&p, &q)| distance(p, q) > cell * reach * 4.0);
    if ran || !plausible(&next, 20.0) { *quad } else { next }
}

// --- templates: what a cell looks like at several sharpnesses ---

/// Sample points across a cell.
const GRID: usize = 9;
const POINTS: usize = GRID * GRID;
const BLURS: [f64; 5] = [0.03, 0.055, 0.09, 0.16, 0.25];

/// Where the i-th sample point across a cell is.
fn at(i: usize) -> f64 {
    0.1 + 0.8 * i as f64 / (GRID - 1) as f64
}

/// At each sample point the shares of ink and of black line; the rest is ground.
struct Look {
    ink: [f32; POINTS],
    line: [f32; POINTS],
}

struct Template {
    /// By flip * 4 + shape.
    bank: Vec<Look>,
    /// Points near the edge see the neighbours; the blurrier, the less they count.
    weight: [f32; POINTS],
}

fn templates() -> &'static [Template] {
    static TEMPLATES: OnceLock<Vec<Template>> = OnceLock::new();
    TEMPLATES.get_or_init(|| BLURS.iter().map(|&sigma| make_template(sigma)).collect())
}

fn make_template(sigma: f64) -> Template {
    const FINE: usize = 40;
    const PAD: usize = 20;
    const WIDE: usize = FINE + 2 * PAD;
    let radius = ((sigma * FINE as f64 * 2.5).ceil() as usize).min(PAD - 1);
    // A sample point lies between two fine pixels, half a pixel from both.
    let kernel: Vec<f64> = (0..2 * radius)
        .map(|k| (-(k as f64 + 0.5 - radius as f64).powi(2) / (2.0 * (sigma * FINE as f64).powi(2))).exp())
        .collect();
    let sum: f64 = kernel.iter().sum();
    let first = |i: usize| (PAD as f64 + at(i) * FINE as f64 - 0.5 + 1e-6).floor() as usize + 1 - radius;
    let blurred = |part: Part, parts: &[Part]| -> [f32; POINTS] {
        std::array::from_fn(|point| {
            let (x0, y0) = (first(point % GRID), first(point / GRID));
            let mut share = 0.0;
            for (dy, ky) in kernel.iter().enumerate() {
                let row = &parts[(y0 + dy) * WIDE + x0..][..kernel.len()];
                let hit: f64 = kernel.iter().zip(row).filter(|(_, p)| **p == part).map(|(kx, _)| kx).sum();
                share += ky * hit;
            }
            (share / (sum * sum)) as f32
        })
    };
    let mut bank = Vec::new();
    for flip in 0..2 {
        for shape in 0..4 {
            let parts: Vec<Part> = (0..WIDE * WIDE)
                .map(|i| {
                    let (x, y) = (i % WIDE, i / WIDE);
                    // Outside of the cell the neighbour is unknown: take the cell's own edge.
                    let place = |v: usize| (v.saturating_sub(PAD).min(FINE - 1) as f64 + 0.5) / FINE as f64;
                    let (u, v) = (place(x), place(y));
                    let near = PAD - 1..=PAD + FINE;
                    match part_at(shape, 0, flip, u, v) {
                        Part::Line if !near.contains(&x) || !near.contains(&y) => {
                            part_at(shape, 0, flip, u.clamp(0.03, 0.97), v.clamp(0.03, 0.97))
                        }
                        part => part,
                    }
                })
                .collect();
            bank.push(Look { ink: blurred(Part::Ink, &parts), line: blurred(Part::Line, &parts) });
        }
    }
    let raw: [f64; POINTS] = std::array::from_fn(|i| {
        let (x, y) = (at(i % GRID), at(i / GRID));
        let edge = x.min(y).min(1.0 - x).min(1.0 - y);
        1.0 - (-((edge + 0.02) / (sigma + 0.05)).powi(2)).exp()
    });
    let total: f64 = raw.iter().sum();
    Template { bank, weight: raw.map(|w| (w / total) as f32) }
}

// --- reading the grid ---

/// The mean misfit of the reference cells: the worst before the frame is refined and after, and one
/// so good that no other size is looked at.
const LOOK_COST: f32 = 0.3;
const REF_COST: f32 = 0.24;
const SURE_COST: f32 = 0.06;
/// How many counts of cells are considered each way and how many pairs of them; what the scores of a
/// pair must come to (cells have 4 even when badly blurred, usually over 10), and how far a pair may
/// be behind the best.
const COUNTS: usize = 3;
const PAIRS: usize = 5;
const LEAST_SCORE: f64 = 2.5;
const SCORE_GAP: f64 = 4.0;

fn color_distance(a: Color, b: Color) -> f32 {
    ((a[0] - b[0]).powi(2) + (a[1] - b[1]).powi(2) + (a[2] - b[2]).powi(2)).sqrt()
}

/// How bright cream is at each place: a plane per channel through the cream field around the frame,
/// without the points that something covers.
struct Cream {
    planes: [[f64; 3]; 3],
    size: Point,
}

struct Spot {
    u: f64,
    v: f64,
    rgb: Color,
}

fn value_of(p: &[f64; 3], u: f64, v: f64) -> f64 {
    p[0] + p[1] * u + p[2] * v
}

impl Cream {
    fn measure(img: &Level, h: &Homography, size: Point) -> Option<Self> {
        let mut spots = Vec::new();
        for i in 0..20 {
            for side in 0..4 {
                let [u, v] = beside_frame(side, (f64::from(i) + 0.5) / 20.0 * 1.1 - 0.05, 0.62, size);
                let [x, y] = project(h, [u, v]);
                let (right, bottom) = ((img.width - 1) as f64 * img.scale, (img.height - 1) as f64 * img.scale);
                if !(0.0..=right).contains(&x) || !(0.0..=bottom).contains(&y) {
                    continue;
                }
                spots.push(Spot { u: u / size[0] - 0.5, v: v / size[1] - 0.5, rgb: img.sample(x, y) });
            }
        }
        if spots.len() < 12 {
            return None;
        }
        let start: [f64; 3] = std::array::from_fn(|ch| median(spots.iter().map(|s| f64::from(s.rgb[ch])).collect()));
        let mut planes = start.map(|v| [v, 0.0, 0.0]);
        let mut keep: Vec<bool> =
            spots.iter().map(|s| (0..3).all(|ch| (f64::from(s.rgb[ch]) - start[ch]).abs() < 0.45 * start[ch] + 6.0)).collect();
        for _ in 0..4 {
            if keep.iter().filter(|&&k| k).count() < 10 {
                break;
            }
            planes = std::array::from_fn(|ch| plane(spots.iter().zip(&keep).filter(|(_, k)| **k).map(|(s, _)| s), ch));
            let off: Vec<f64> = spots
                .iter()
                .map(|s| (0..3).map(|ch| (f64::from(s.rgb[ch]) - value_of(&planes[ch], s.u, s.v)).abs()).fold(0.0, f64::max))
                .collect();
            let limit = (2.5 * median(off.clone())).max(5.0);
            keep = off.iter().map(|&off| off < limit).collect();
        }
        Some(Self { planes, size })
    }

    fn at(&self, u: f64, v: f64) -> Color {
        self.planes.map(|p| value_of(&p, u / self.size[0] - 0.5, v / self.size[1] - 0.5).max(8.0) as f32)
    }
}

fn plane<'a>(spots: impl Iterator<Item = &'a Spot>, ch: usize) -> [f64; 3] {
    // Normal equations with a slight pull of the slopes to zero.
    let (mut s1, mut su, mut sv, mut suu, mut suv, mut svv) = (0.0, 0.0, 0.0, 0.3, 0.0, 0.3);
    let (mut b0, mut b1, mut b2) = (0.0, 0.0, 0.0);
    for &Spot { u, v, rgb } in spots {
        let z = f64::from(rgb[ch]);
        s1 += 1.0;
        su += u;
        sv += v;
        suu += u * u;
        suv += u * v;
        svv += v * v;
        b0 += z;
        b1 += z * u;
        b2 += z * v;
    }
    let det = s1 * (suu * svv - suv * suv) - su * (su * svv - suv * sv) + sv * (su * suv - suu * sv);
    [
        (b0 * (suu * svv - suv * suv) - su * (b1 * svv - suv * b2) + sv * (b1 * suv - suu * b2)) / det,
        (s1 * (b1 * svv - suv * b2) - b0 * (su * svv - suv * sv) + sv * (su * b2 - b1 * sv)) / det,
        (s1 * (suu * b2 - b1 * suv) - su * (su * b2 - b1 * sv) + b0 * (su * suv - suu * sv)) / det,
    ]
}

/// The samples of one cell divided by cream at that place: 1 is cream, near 0 is black.
type Patch = [Color; POINTS];

fn sample_cell(img: &Level, h: &Homography, width: usize, cream: &Cream, cell: usize) -> Patch {
    let (row, col) = ((cell / width) as f64, (cell % width) as f64);
    let white = cream.at(col + 0.5, row + 0.5).map(|v| 1.0 / v);
    std::array::from_fn(|i| {
        let [x, y] = project(h, [col + at(i % GRID), row + at(i / GRID)]);
        let c = img.sample(x, y);
        [c[0] * white[0], c[1] * white[1], c[2] * white[2]]
    })
}

/// Median color of a full square, without its middle dot and its edges.
fn square_color(patch: &Patch) -> Color {
    static PLAIN_POINTS: OnceLock<Vec<usize>> = OnceLock::new();
    let points = PLAIN_POINTS.get_or_init(|| {
        (0..POINTS)
            .filter(|i| {
                let (x, y) = (at(i % GRID), at(i / GRID));
                x.min(y).min(1.0 - x).min(1.0 - y) >= 0.15 && (x - 0.5).hypot(y - 0.5) >= 0.22
            })
            .collect()
    });
    std::array::from_fn(|ch| {
        let mut values = [0.0f32; POINTS];
        let values = &mut values[..points.len()];
        for (value, &i) in values.iter_mut().zip(points) {
            *value = patch[i][ch];
        }
        *values.select_nth_unstable_by(points.len() / 2, f32::total_cmp).1
    })
}

/// What each color should look like here, given how dark black is.
fn expected(black: Color) -> [Color; 5] {
    let nominal = |color: usize, ch: usize| f32::from(PALETTE[color][ch]) / f32::from(PALETTE[4][ch]);
    std::array::from_fn(|color| {
        std::array::from_fn(|ch| {
            let dark = nominal(0, ch);
            black[ch] + (nominal(color, ch) - dark) / (1.0 - dark) * (1.0 - black[ch])
        })
    })
}

/// Distance between colors where a common grey offset counts for less than half.
fn hazeless(rgb: Color, want: Color) -> f32 {
    let sum = |c: Color| c[0] + c[1] + c[2];
    let o = (0.6 * (sum(rgb) - sum(want)) / 3.0).clamp(0.0, 0.35);
    color_distance(rgb, want.map(|v| v + o))
}

/// How badly the reference cells fit, 0 is best, and the colors they show; `None` when nothing is black.
fn fit_refs(seen: &[(u8, Color)]) -> Option<(f32, [Color; 5])> {
    let mut best: Option<(f32, [Color; 5])> = None;
    for &(_, black) in seen.iter().filter(|(color, rgb)| *color == 0 && brightest(*rgb) <= 0.93) {
        let want = expected(black);
        let cost = seen.iter().map(|&(color, rgb)| hazeless(rgb, want[color as usize]).min(0.35)).sum();
        if best.is_none_or(|(least, _)| cost < least) {
            best = Some((cost, want));
        }
    }
    let (cost, mut colors) = best?;
    for (color, want) in colors.iter_mut().enumerate() {
        let mut mine: Vec<Color> =
            seen.iter().filter(|(c, rgb)| *c as usize == color && color_distance(*rgb, *want) < 0.33).map(|s| s.1).collect();
        // Of several, those near the one that looks most like it should.
        mine.sort_by(|a, b| color_distance(*a, *want).total_cmp(&color_distance(*b, *want)));
        let Some(&nearest) = mine.first() else { continue };
        mine.retain(|&rgb| color_distance(rgb, nearest) <= 0.15);
        *want = std::array::from_fn(|ch| mine.iter().map(|rgb| rgb[ch]).sum::<f32>() / mine.len() as f32);
    }
    Some((cost / seen.len() as f32, colors))
}

/// The middle of a cell and its four corners: the places a haze must cover to be one.
const ZONES: usize = 5;
const HAZE: f32 = 0.7;
const NEIGHBOURS: f32 = 0.5;

fn zone_of(i: usize) -> usize {
    let (x, y) = (at(i % GRID) - 0.5, at(i / GRID) - 0.5);
    if x.hypot(y) < 0.22 { 0 } else { 1 + usize::from(x > 0.0) + if y > 0.0 { 2 } else { 0 } }
}

/// Per symbol, `color * 4 + shape`.
type Costs = [f32; 16];

/// What the 16 symbols look like at every sample point under the colors of this picture, for one
/// flip and sharpness: the part of `compare` that is the same for all cells.
struct Model {
    points: Vec<([Costs; 3], f32, usize)>, // per channel, weight, zone
    zone_sizes: [f32; ZONES],
}

impl Model {
    fn new(template: &Template, flip: usize, colors: &[Color; 5]) -> Self {
        let mut zone_sizes = [0.0; ZONES];
        let points = (0..POINTS)
            .map(|i| {
                let looks = std::array::from_fn(|ch| {
                    std::array::from_fn(|symbol| {
                        let look = &template.bank[flip * 4 + symbol % 4];
                        let (ink, line) = (look.ink[i], look.line[i]);
                        (1.0 - ink - line) * colors[4][ch] + line * colors[0][ch] + ink * colors[symbol / 4][ch]
                    })
                });
                zone_sizes[zone_of(i)] += 1.0;
                (looks, template.weight[i], zone_of(i))
            })
            .collect();
        Self { points, zone_sizes }
    }

    /// Squared difference of a cell from each of the 16 symbols, with haze forgiven and without.
    fn compare(&self, patch: &Patch) -> (Costs, Costs) {
        let mut plain = [0.0f32; 16];
        let mut offset = [[0.0f32; 16]; ZONES];
        for (seen, (looks, weight, zone)) in patch.iter().zip(&self.points) {
            let offset = &mut offset[*zone];
            for s in 0..16 {
                let (dr, dg, db) = (seen[0] - looks[0][s], seen[1] - looks[1][s], seen[2] - looks[2][s]);
                let d = dr * dr + dg * dg + db * db;
                plain[s] += weight * if d < 0.25 { d } else { 0.25 };
                offset[s] += dr + dg + db;
            }
        }
        // Haze from a reflection adds grey everywhere in a cell: what all its parts share costs less.
        let costs = std::array::from_fn(|s| {
            let mut o = 0.2f32;
            for (sums, size) in offset.iter().zip(self.zone_sizes) {
                o = o.min(sums[s] / (3.0 * size));
            }
            let o = o.max(0.0);
            ((1.0 - HAZE) * plain[s]).max(plain[s] - HAZE * 3.0 * o * o)
        });
        (costs, plain)
    }
}

/// The grid as it was read; `cost` is the misfit of the cells that were looked at.
struct Read {
    symbols: Vec<u8>,
    confidence: Vec<f32>,
    residual: Vec<f32>,
    cost: f32,
}

/// The mark of a cell that is no reference in `ref_colors`.
const NO_REF: u8 = u8::MAX;

/// Reads every `every`-th cell; only with 1 is there a confidence.
fn classify(patches: &[Patch], width: usize, ref_colors: &[u8], colors: &[Color; 5], template: &Template, every: usize) -> Read {
    let count = patches.len();
    let height = count / width;
    let models = [Model::new(template, 0, colors), Model::new(template, 1, colors)];
    let mut read = Read { symbols: vec![0; count], confidence: vec![0.0; count], residual: vec![0.0; count], cost: 0.0 };
    let mut lead = vec![0.0f32; count];
    for cell in (0..count).step_by(every) {
        if ref_colors[cell] != NO_REF {
            // A reference cell that does not look like itself says that something covers this place.
            let off = color_distance(square_color(&patches[cell]), colors[ref_colors[cell] as usize]);
            lead[cell] = (0.02 / (off * off + 0.004)).ln();
            continue;
        }
        let (costs, plain) = models[(cell / width + cell % width) % 2].compare(&patches[cell]);
        let (mut best, mut second) = if costs[1] < costs[0] { (1, 0) } else { (0, 1) };
        for s in 2..16 {
            if costs[s] < costs[best] {
                (best, second) = (s, best);
            } else if costs[s] < costs[second] {
                second = s;
            }
        }
        read.symbols[cell] = best as u8;
        read.residual[cell] = plain[best];
        // The lead over the runner-up against the misfit that is left.
        lead[cell] = ((costs[second] - costs[best] + 1e-5) / (plain[best] + 0.004)).ln();
        read.cost += costs[best].min(0.05);
    }
    if every > 1 {
        return read;
    }
    // What hides one cell usually hides its neighbours: they have a say.
    for (cell, confidence) in read.confidence.iter_mut().enumerate() {
        let (row, col) = (cell / width, cell % width);
        let near = [
            (col + 1 < width).then(|| cell + 1),
            (row + 1 < height).then(|| cell + width),
            (col > 0).then(|| cell - 1),
            (row > 0).then(|| cell - width),
        ];
        let (mut around, mut count) = (0.0, 0.0);
        for q in near.into_iter().flatten() {
            around += lead[q].min(2.0);
            count += 1.0;
        }
        *confidence = (lead[cell] + NEIGHBOURS * around / count).exp();
    }
    read
}

/// Colors measured again on the cells that are surely read: follows tints the references miss.
fn relearn(patches: &[Patch], width: usize, ref_colors: &[u8], colors: &[Color; 5], read: &Read, template: &Template) -> [Color; 5] {
    let mut sums = [[0.0f64; 4]; 5];
    for (cell, patch) in patches.iter().enumerate() {
        if ref_colors[cell] != NO_REF || read.confidence[cell] < 1.5 || read.residual[cell] > 0.03 {
            continue;
        }
        let (color, shape) = (usize::from(read.symbols[cell] >> 2), usize::from(read.symbols[cell] & 3));
        let look = &template.bank[(cell / width + cell % width) % 2 * 4 + shape];
        for (i, rgb) in patch.iter().enumerate() {
            let which = if look.ink[i] > 0.93 {
                color
            } else if 1.0 - look.ink[i] - look.line[i] > 0.93 {
                4
            } else {
                continue;
            };
            for ch in 0..3 {
                sums[which][ch] += f64::from(rgb[ch]);
            }
            sums[which][3] += 1.0;
        }
    }
    std::array::from_fn(|i| {
        let [.., count] = sums[i];
        if count < 60.0 { colors[i] } else { std::array::from_fn(|ch| 0.25 * colors[i][ch] + (0.75 * sums[i][ch] / count) as f32) }
    })
}

fn cell_size(quad: &Quad, [width, height]: Point) -> f64 {
    (signed_area(quad).abs() / ((width + 2.0 * FRAME) * (height + 2.0 * FRAME))).sqrt()
}

fn cells_of(format: &Format) -> Point {
    [format.width as f64, format.height as f64]
}

/// `corners` as the frame of a figure of one size, judged by its reference cells.
struct Looked {
    cost: f32,
    colors: [Color; 5],
    h: Homography,
    cream: Cream,
    corners: Quad,
    format: &'static Format,
}

fn look_at_refs(img: &Level, corners: Quad, format: &'static Format) -> Option<Looked> {
    let h = homography(&frame_corners(cells_of(format)), &corners)?;
    let cream = Cream::measure(img, &h, cells_of(format))?;
    let see = |&Reference { cell, color }| (color, square_color(&sample_cell(img, &h, format.width, &cream, cell)));
    let (cost, colors) = fit_refs(&format.refs.iter().map(see).collect::<Vec<_>>())?;
    Some(Looked { cost, colors, h, cream, corners, format })
}

/// The halved pictures and what was tried so far.
struct Search<'a> {
    levels: Vec<Level<'a>>,
    tried: Vec<Quad>,
}

impl Search<'_> {
    /// The smallest of the halved pictures in which something of `size` pixels still has `least`.
    fn level_for(&self, size: f64, least: f64) -> &Level<'_> {
        self.levels.iter().rfind(|level| size / level.scale >= least).unwrap_or(&self.levels[0])
    }

    /// The sizes and turns a frame may have, the likeliest first, and the likeliest numbers of cells
    /// along its top and its side. The counts of cells come from their outlines, the reference cells
    /// decide. A figure on its side has its height along the frame's top.
    fn guesses(&self, quad: &Quad) -> (Vec<Looked>, Option<Point>) {
        let Some(h) = homography(&UNIT, quad) else { return (Vec::new(), None) };
        let img = self.level_for(shortest(quad), 170.0);
        let (across, along) = (count_scores(img, &h, false), count_scores(img, &h, true));
        let mut pairs: Vec<(usize, usize, f64)> =
            across[..COUNTS].iter().flat_map(|a| along[..COUNTS].iter().map(move |b| (a.0, b.0, a.1 + b.1))).collect();
        pairs.sort_by(|p, q| q.2.total_cmp(&p.2));
        let best = pairs[0];
        let mut list: Vec<Looked> = Vec::new();
        for &(a, b, score) in &pairs[..PAIRS] {
            if score < LEAST_SCORE || score < best.2 - SCORE_GAP {
                break;
            }
            let level = self.level_for(cell_size(quad, [a as f64, b as f64]), 14.0);
            for turn in 0..4 {
                let format = if turn % 2 == 1 { codec::format_of(b, a) } else { codec::format_of(a, b) };
                let mut corners = *quad;
                corners.rotate_left(turn);
                list.extend(format.and_then(|format| look_at_refs(level, corners, format)).filter(|looked| looked.cost < LOOK_COST));
            }
            if list.iter().any(|looked| looked.cost < SURE_COST) {
                break;
            }
        }
        list.sort_by(|p, q| p.cost.total_cmp(&q.cost));
        // The right one fits far better than the others; those are only tried when it is a close call.
        if let Some(limit) = list.first().map(|first| 1.5 * first.cost + 0.02) {
            list.retain(|looked| looked.cost <= limit);
            list.truncate(3);
        }
        (list, (best.2 >= LEAST_SCORE).then_some([best.0 as f64, best.1 as f64]))
    }

    /// Reads the grid of one guess.
    fn read_grid(&self, guess: &Looked) -> Option<Reading> {
        let (format, size) = (guess.format, cells_of(guess.format));
        let img = self.level_for(cell_size(&guess.corners, size), 14.0);
        let corners = refine(img, &guess.corners, size, 0.3);
        let corners = refine(img, &corners, size, 0.14);
        let looked = look_at_refs(img, corners, format).filter(|looked| looked.cost <= REF_COST)?;
        let count = format.width * format.height;
        let patches: Vec<Patch> = (0..count).map(|cell| sample_cell(img, &looked.h, format.width, &looked.cream, cell)).collect();
        let mut ref_colors = vec![NO_REF; count];
        for reference in &format.refs {
            ref_colors[reference.cell] = reference.color;
        }
        let mut colors = looked.colors;
        // A fifth of the cells is enough to judge the sharpness of a large figure.
        let every = if count <= 100 {
            1
        } else if format.width.is_multiple_of(5) {
            7
        } else {
            5
        };
        let see = |colors: &[Color; 5], template: &Template, every: usize| classify(&patches, format.width, &ref_colors, colors, template, every);
        let mut best = &templates()[0];
        let mut least = f32::INFINITY;
        for template in templates() {
            let cost = see(&colors, template, every).cost;
            if cost < least {
                (best, least) = (template, cost);
            }
        }
        let mut read = see(&colors, best, 1);
        for round in 0..3 {
            if round > 0 {
                colors = relearn(&patches, format.width, &ref_colors, &colors, &read, best);
                read = see(&colors, best, 1);
            }
            if let Some(got) = content::decode(&read.symbols, Some(&read.confidence), format) {
                return Some(Reading { content: got.content, size: format.size(), corners, corrected: got.corrected, parity: got.parity });
            }
        }
        None
    }

    /// One outline as the frame's outer edge, or as the outer edge of the field around it.
    fn try_quad(&mut self, outline: &Quad, light: bool) -> Option<Reading> {
        let full = &self.levels[0];
        let mut quad = if light { frame_inside(full, outline)? } else { *outline };
        let near = 0.03 * signed_area(&quad).abs().sqrt();
        if self.tried.iter().any(|t| t.iter().all(|&p| quad.iter().any(|&q| distance(p, q) < near))) {
            return None;
        }
        // The frame's thickness is not known yet: a few numbers of cells stand for all.
        let (mut support, mut size) = (0.0, [0.0; 2]);
        for count in [10.0, 15.0, 21.0] {
            let guess = guess_size(&quad, count);
            let here = frame_support(full, &quad, guess);
            if here > support {
                (support, size) = (here, guess);
            }
        }
        if support < 0.35 {
            return None;
        }
        if support < 0.6 {
            // Perhaps the right frame, only not quite in place.
            quad = refine(full, &quad, size, 0.35);
            if frame_support(full, &quad, size) < 0.6 {
                return None;
            }
        }
        self.tried.push(quad);
        for pass in 0..2 {
            let (list, seen) = self.guesses(&quad);
            if let Some(reading) = list.iter().find_map(|guess| self.read_grid(guess)) {
                return Some(reading);
            }
            let Some(seen) = seen.filter(|_| pass == 0) else { break };
            // A corner that was half a cell off spoils the count of a long side: move the sides, count again.
            let cell = cell_size(&quad, seen);
            let moved = refine(self.level_for(cell, 14.0), &quad, seen, 0.35);
            if moved.iter().zip(&quad).all(|(&p, &q)| distance(p, q) < 0.15 * cell) {
                break;
            }
            quad = moved;
        }
        None
    }

    /// An outline may be the frame's or the field's, whatever was being looked for.
    fn try_outline(&mut self, quad: &Quad, light: bool) -> Option<Reading> {
        self.try_quad(quad, light).or_else(|| self.try_quad(quad, !light))
    }
}

/// Reads the figure in a picture, at any turn. `budget`: after how long to give up; a picture that
/// cannot be read takes the longest, so a live camera needs one. It is looked at between attempts:
/// the last one is finished.
pub fn recognize(picture: &Picture, budget: Option<Duration>) -> Option<Reading> {
    const LEAST: usize = 16; // the short side of the smallest outline
    let started = Instant::now();
    let late = || budget.is_some_and(|budget| started.elapsed() > budget);
    if picture.width.min(picture.height) < LEAST {
        return None;
    }
    let mut levels = vec![Level::full(picture)];
    while let Some(last) = levels.last().filter(|last| last.width.max(last.height) > 200 && last.width.min(last.height) >= 4) {
        let half = last.halve();
        levels.push(half);
    }
    // Look for the frame in a picture of up to 800 px first, then in larger ones.
    let side = |level: &Level| level.width.max(level.height);
    let mut order: Vec<usize> = levels.iter().position(|level| side(level) <= 800).into_iter().collect();
    order.extend((0..levels.len()).rev().filter(|&i| (801..=2600).contains(&side(&levels[i]))));
    let mut search = Search { levels, tried: Vec::new() };

    for i in order {
        let level = &search.levels[i];
        let (width, height, scale) = (level.width, level.height, level.scale);
        let bright = level.brightness();
        let integral = Integral::of(&bright, width);
        let long = width.max(height);
        let up = |quad: Quad| quad.map(|p| p.map(|v| (v + 0.5) * scale - 0.5));
        let mut leftovers = Vec::new();
        for pass in &PASSES {
            let radius = (long as f64 / pass.window as f64).round() as usize;
            let mut marked = threshold(&bright, width, &integral, radius, pass.factor);
            if pass.light {
                invert(&mut marked);
            }
            if pass.close > 0 {
                marked = grow(&marked, width, pass.close);
                invert(&mut marked);
                marked = grow(&marked, width, pass.close);
                invert(&mut marked);
            }
            for part in components(&marked, width, 40) {
                if late() {
                    return None;
                }
                if part.w + 2 >= width && part.h + 2 >= height {
                    continue;
                }
                if let Some(quad) = hull_to_quad(convex_hull(&part.outline)).filter(|quad| plausible(quad, 24.0)) {
                    let reading = search.try_outline(&up(clockwise(quad)), pass.light);
                    if reading.is_some() {
                        return reading;
                    }
                }
                leftovers.push((part.outline, pass.light));
            }
        }
        for (outline, light) in leftovers {
            for quad in quads_from_lines(&outline, &integral, light) {
                let reading = search.try_outline(&up(quad), light);
                if reading.is_some() {
                    return reading;
                }
                if late() {
                    return None;
                }
            }
        }
    }
    None
}
