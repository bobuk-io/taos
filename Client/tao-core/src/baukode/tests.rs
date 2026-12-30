//! What every port must agree with (`Baukode/shared`), and what only this one has: pixel formats,
//! the raster, and pictures that are garbage.

use std::fs::{self, File};
use std::io::BufReader;
use std::path::PathBuf;

use serde_json::Value;

use super::codec::{self, Format, MAX_SIDE, MIN_SIDE, format_of};
use super::content::{decode, pack, unpack, unpack_number};
use super::draw::MARGIN;
use super::*;

fn shared(path: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../Baukode/shared").join(path)
}

fn json(path: &str) -> Value {
    serde_json::from_slice(&fs::read(shared(path)).expect("the shared test data")).expect("JSON")
}

fn list(value: &Value) -> &Vec<Value> {
    value.as_array().expect("a list")
}

fn number(value: &Value) -> usize {
    value.as_u64().expect("a number") as usize
}

fn rows(value: &Value) -> String {
    list(value).iter().map(|row| row.as_str().expect("a row")).collect()
}

fn size_in(value: &Value) -> Option<Size> {
    value["width"].is_u64().then(|| Size { width: number(&value["width"]), height: number(&value["height"]) })
}

fn sizing(options: &Value) -> Sizing {
    match (size_in(options), options["aspect"].as_f64()) {
        (Some(size), _) => Sizing::Exact(size),
        (None, Some(aspect)) => Sizing::Aspect(aspect),
        (None, None) => Sizing::Square,
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

fn symbols(signs: &str) -> Vec<u8> {
    signs.chars().map(|sign| if "KBYRW".contains(sign) { 0 } else { sign.to_digit(16).expect("a hex digit") as u8 }).collect()
}

fn symbols_of(cells: &[Cell]) -> Vec<u8> {
    cells.iter().map(|cell| cell.color * 4 + cell.shape).collect()
}

fn formats() -> impl Iterator<Item = &'static Format> {
    (MIN_SIDE..=MAX_SIDE).flat_map(|width| (MIN_SIDE..=MAX_SIDE).filter_map(move |height| format_of(width, height)))
}

/// xorshift: the tests need variety, not quality.
struct Random(u64);

impl Random {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0.wrapping_mul(0x2545_f491_4f6c_dd1d) >> 16
    }

    fn below(&mut self, limit: usize) -> usize {
        self.next() as usize % limit
    }

    fn bytes(&mut self, count: usize) -> Vec<u8> {
        (0..count).map(|_| self.next() as u8).collect()
    }

    fn letters(&mut self, count: usize) -> String {
        (0..count).map(|_| char::from(b'A' + self.below(8) as u8)).collect()
    }
}

// --- the shared vectors ---

#[test]
fn sizes_and_layouts() {
    let vectors = json("baukode_vectors.json");
    let known: Vec<Vec<usize>> = list(&vectors["sizes"]).iter().map(|size| list(size).iter().map(number).collect()).collect();
    assert_eq!(known.len(), 321);
    let mut found = 0;
    for width in 0..40 {
        for height in 0..40 {
            let expected = known.iter().find(|size| size[..2] == [width, height]);
            let format = format_of(width, height);
            assert_eq!(format.is_some(), expected.is_some(), "{width} x {height}");
            if let (Some(format), Some(expected)) = (format, expected) {
                let [a, b, c, d] = format.parities;
                assert_eq!(expected[2..], [format.refs.len(), format.total, a, b, c, d]);
                found += 1;
            }
        }
    }
    assert_eq!(found, 321);
    for layout in list(&vectors["layouts"]) {
        let size = size_in(layout).expect("a size");
        let format = format_of(size.width, size.height).expect("a format");
        let signs = rows(&layout["rows"]);
        let pairs: Vec<[usize; 2]> = list(&layout["byte_cells"]).iter().map(|pair| [number(&pair[0]), number(&pair[1])]).collect();
        assert_eq!(format.bytes, pairs);
        let refs: Vec<(usize, char)> = signs.char_indices().filter(|(_, sign)| "KBYRW".contains(*sign)).collect();
        assert_eq!(format.refs.iter().map(|r| (r.cell, char::from(b"KBYRW"[r.color as usize]))).collect::<Vec<_>>(), refs);
        assert_eq!(format.spare, signs.find('o'));
    }
}

#[test]
fn figures() {
    for v in list(&json("baukode_vectors.json")["figures"]) {
        let text = v["text"].as_str().expect("a text");
        let mark = v["options"]["mark"].as_u64().unwrap_or(0) as u8;
        let figure = encode(text, sizing(&v["options"]), mark).expect("a figure");
        let (kind, bytes) = pack(text, mark).expect("bytes");
        assert_eq!(Some(Size { width: figure.width, height: figure.height }), size_in(v), "{text}");
        assert_eq!((figure.parity, usize::from(kind)), (number(&v["parity"]), number(&v["kind_number"])));
        assert_eq!(figure.kind.name(), v["kind"]);
        assert_eq!(hex(&bytes), v["content"]);
        assert_eq!(hex(&figure.word), v["codeword"]);
        let sign = |cell: &Cell| match cell.reference {
            true => char::from(b"KBYRW"[cell.color as usize]),
            false => char::from_digit(u32::from(cell.color * 4 + cell.shape), 16).expect("a digit"),
        };
        let signs = rows(&v["rows"]);
        assert_eq!(figure.cells.iter().map(sign).collect::<String>(), signs);
        let got = decode(&symbols(&signs), None, format_of(figure.width, figure.height).expect("a format")).expect("content").content;
        assert_eq!((got.text.as_str(), got.kind), (text, figure.kind));
        assert_eq!(got.mark, (got.kind == Kind::Contact).then_some(mark));
    }
}

#[test]
fn refused_texts_damaged_grids_and_server_marks() {
    let vectors = json("baukode_vectors.json");
    for v in list(&vectors["refused"]) {
        let error = encode(v["text"].as_str().expect("a text"), sizing(&v["options"]), 0).expect_err("no figure");
        assert_eq!((error.code(), error.needs()), (v["code"].as_str().expect("a code"), size_in(&v["needs"])));
    }
    for v in list(&vectors["damaged"]) {
        let size = size_in(v).expect("a size");
        let confidence: Option<Vec<f32>> = (!v["confidence"].is_null())
            .then(|| rows(&v["confidence"]).chars().map(|digit| digit.to_digit(10).expect("a digit") as f32).collect());
        let got = decode(&symbols(&rows(&v["rows"])), confidence.as_deref(), format_of(size.width, size.height).expect("a format"));
        let got = got.map_or(Value::Null, |got| {
            serde_json::json!({
                "kind": got.content.kind.name(), "text": got.content.text, "mark": got.content.mark,
                "parity": got.parity, "corrected_bytes": got.corrected,
            })
        });
        assert_eq!(got, v["expect"], "{}", v["name"]);
    }
    for v in list(&vectors["marks"]) {
        assert_eq!(usize::from(server_mark(v["origin"].as_str().expect("an origin"))), number(&v["mark"]));
    }
}

/// RGBA and the picture's width and height.
fn open_picture(file: &str) -> (Vec<u8>, usize, usize) {
    let reader = BufReader::new(File::open(shared("baukode_pictures").join(file)).expect("a picture"));
    let (pixels, width, height) = if file.ends_with(".png") {
        let mut decoder = png::Decoder::new(reader);
        decoder.set_transformations(png::Transformations::normalize_to_color8());
        let mut reader = decoder.read_info().expect("a PNG");
        let mut pixels = vec![0; reader.output_buffer_size().expect("a size")];
        let info = reader.next_frame(&mut pixels).expect("a frame");
        pixels.truncate(info.buffer_size());
        (pixels, info.width as usize, info.height as usize)
    } else {
        let mut decoder = zune_jpeg::JpegDecoder::new(reader);
        let pixels = decoder.decode().expect("a JPEG");
        let (width, height) = decoder.dimensions().expect("a size");
        (pixels, width, height)
    };
    let channels = pixels.len() / (width * height);
    let rgba = pixels.chunks_exact(channels).flat_map(|p| if channels < 3 { [p[0], p[0], p[0], 255] } else { [p[0], p[1], p[2], 255] });
    (rgba.collect(), width, height)
}

fn read(pixels: &[u8], width: usize, height: usize) -> Option<Reading> {
    recognize(&Picture::new(pixels, width, height, width * 4, PixelFormat::Rgba).expect("a picture"), None)
}

fn assert_corners(reading: &Reading, corners: [[f64; 2]; 4], most: f64) {
    for (got, want) in reading.corners.iter().zip(corners) {
        assert!((got[0] - want[0]).hypot(got[1] - want[1]) < most, "{:?} for {corners:?}", reading.corners);
    }
}

#[test]
fn shared_pictures() {
    let expected = json("baukode_pictures/expected.json");
    assert!(list(&expected).len() >= 28);
    std::thread::scope(|scope| {
        for v in list(&expected) {
            scope.spawn(move || {
                let file = v["file"].as_str().expect("a file");
                let (pixels, width, height) = open_picture(file);
                let got = read(&pixels, width, height);
                assert_eq!(got.as_ref().map(|got| got.content.text.as_str()), v["text"].as_str(), "{file}");
                if let Some(got) = got {
                    assert_eq!((got.content.kind.name(), Some(got.size)), (v["kind"].as_str().expect("a kind"), size_in(v)), "{file}");
                    assert_eq!(got.content.mark.map(usize::from), v["mark"].as_u64().map(|mark| mark as usize), "{file}");
                }
            });
        }
    });
}

// --- the codec beyond the vectors, after Baukode/test/codec.test.js ---

#[test]
fn every_origin_and_length_of_a_code_comes_back() {
    let mut random = Random(4);
    let long = format!("https://{}", "x".repeat(63));
    let origins = ["https://a.b", "https://chat.example.org:8443", "http://localhost:8080", "http://127.0.0.1", "http://[::1]:80", "https://under_score.example.org", &long];
    for origin in origins {
        let server: String = origin.replace(':', "%3A").replace('/', "%2F").replace('[', "%5B").replace(']', "%5D");
        for length in 1..=64 {
            let text = format!("taos://invite?server={server}&code={}", random.letters(length));
            let figure = encode(&text, Sizing::Square, 0).expect("a figure");
            assert_eq!(figure.kind, Kind::Invite, "{text}");
            let got = decode(&symbols_of(&figure.cells), None, format_of(figure.width, figure.height).expect("a format"));
            assert_eq!(got.expect("content").content.text, text);
        }
    }
}

#[test]
fn links_written_in_another_way_are_text() {
    let (id, secret) = ("1".repeat(43), format!("{}A", "x".repeat(42)));
    for text in [
        "taos://invite?server=https://chat.example.org&code=abc".to_string(),
        "taos://invite?code=abc&server=https%3A%2F%2Fchat.example.org".to_string(),
        "taos://invite?server=https%3a%2f%2fchat.example.org&code=abc".to_string(),
        "taos://invite?server=https%3A%2F%2Fchat.example.org%2F&code=abc".to_string(),
        "taos://invite?server=https%3A%2F%2Fchat.example.org%3A080&code=abc".to_string(),
        "taos://invite?server=https%3A%2F%2Fchat.example.org%3A70000&code=abc".to_string(),
        "taos://invite?server=https%3A%2F%2Fch%D0%B0t.example.org&code=abc".to_string(),
        "taos://invite?server=%&code=abc".to_string(),
        "taos://invite?server=https%3A%2F%2Fchat.example.org&code=abc&x=1".to_string(),
        "taos://contact-bundle/AbCdEfGhIjKlMnOp?server=x".to_string(),
        "taos://contact-bundle/AbCdEfGhIjKlMnЖ".to_string(),
        format!("taos://link-device?v=1&server=https%3A%2F%2Fa.b&t=ab&s={secret}&k={secret}"),
        // 43 characters whose last bits are not zeros, an account id with a zero in front, one above 32 bytes
        format!("taos://link-device?v=2&server=https%3A%2F%2Fa.b&t=ab&s={}B&k={secret}", "x".repeat(42)),
        format!("taos://safety-code/0{}/{id}/{}", &id[1..], "1".repeat(60)),
        format!("taos://safety-code/{}/{id}/{}", "z".repeat(43), "1".repeat(60)),
    ] {
        let figure = encode(&text, Sizing::Square, 0).expect("a figure");
        assert_eq!(figure.kind, Kind::Text, "{text}");
        let got = decode(&symbols_of(&figure.cells), None, format_of(figure.width, figure.height).expect("a format"));
        assert_eq!(got.expect("content").content.text, text);
    }
    let (kind, bytes) = pack(&format!("taos://link-device?v=2&server=https%3A%2F%2Fa.b&t=ab&s={secret}&k={secret}"), 0).expect("bytes");
    assert_eq!((kind, bytes.len()), (2, 1 + 3 + 1 + 1 + 64 + 1));
}

#[test]
fn odd_sizes_asked_for_are_refused() {
    let zero = Size { width: 0, height: usize::MAX };
    for sizing in [Sizing::Aspect(f64::NAN), Sizing::Aspect(f64::INFINITY), Sizing::Aspect(-1.0), Sizing::Aspect(0.0), Sizing::Aspect(1e-300), Sizing::Exact(zero)] {
        assert_eq!(encode("a", sizing, 0).expect_err("no figure"), BaukodeError::BadSize, "{sizing:?}");
    }
}

/// Changes one or both cells of a byte of the codeword.
fn damage(random: &mut Random, symbols: &mut [u8], [high, low]: [usize; 2]) {
    let which = random.below(3);
    if which != 1 {
        symbols[high] = (symbols[high] + 1 + random.below(15) as u8) % 16;
    }
    if which != 0 {
        symbols[low] = (symbols[low] + 1 + random.below(15) as u8) % 16;
    }
}

#[test]
fn damage_up_to_the_limit_is_corrected_and_beyond_it_never_misread() {
    let mut random = Random(8);
    for format in formats() {
        let text = random.letters(format.capacity(0));
        let figure = encode(&text, Sizing::Exact(format.size()), 0).expect("a figure");
        let mut order: Vec<usize> = (0..format.total).collect();
        for i in 0..order.len() {
            let j = i + random.below(order.len() - i);
            order.swap(i, j);
        }
        for (count, known) in [(figure.parity / 2, false), (figure.parity - codec::RESERVED_PARITY, true), (format.total, true)] {
            let mut symbols = symbols_of(&figure.cells);
            let mut confidence = vec![5.0; symbols.len()];
            for &byte in &order[..count] {
                damage(&mut random, &mut symbols, format.bytes[byte]);
                confidence[format.bytes[byte][0]] = random.below(100) as f32 / 100.0;
            }
            let got = decode(&symbols, known.then_some(&confidence), format);
            if count == format.total {
                assert!(got.is_none());
            } else {
                let got = got.expect("content");
                assert_eq!((got.content.text.as_str(), got.corrected), (text.as_str(), count), "{}", format.size());
            }
        }
    }
}

#[test]
fn content_that_is_not_what_the_encoder_writes_is_refused() {
    assert_eq!(unpack(4, b"a").expect("content").text, "a");
    assert_eq!(unpack(4, b"a\0\0").expect("content").text, "a");
    assert_eq!(unpack_number(&[0; 32], b"0123456789"), "0");
    let bad: [(u8, &[u8]); 9] =
        [(6, b"a"), (15, b"a"), (4, b""), (4, b"\xff"), (4, b"a\0b"), (4, b"hello"), (5, &[0xfc, 0x10, 0]), (1, &[0, 0x81, 0]), (0, b"abc")];
    for (kind, bytes) in bad {
        assert_eq!(unpack(kind, bytes), None, "{kind} {bytes:?}");
    }
    let mut random = Random(11);
    for i in 0..20_000 {
        let count = random.below(120);
        unpack((i % 16) as u8, &random.bytes(count));
    }
}

// --- the raster ---

/// The frame's outer corners in a raster.
fn frame_in(raster: &Raster, size: Size) -> [[f64; 2]; 4] {
    let unit = raster.width.max(raster.height) as f64 / (size.width.max(size.height) as f64 + 2.0 * MARGIN);
    let off = draw::FIELD * unit - 0.5;
    let (right, bottom) = (raster.width as f64 - 1.0 - off, raster.height as f64 - 1.0 - off);
    [[off, off], [right, off], [right, bottom], [off, bottom]]
}

#[test]
fn a_raster_of_every_size_is_read_back() {
    let threads = 6;
    std::thread::scope(|scope| {
        for thread in 0..threads {
            scope.spawn(move || {
                let mut random = Random(100 + thread as u64);
                for (i, format) in formats().enumerate().skip(thread).step_by(threads) {
                    let text = random.letters(format.capacity(0));
                    let figure = encode(&text, Sizing::Exact(format.size()), 0).expect("a figure");
                    let raster = raster(&figure, 300 + i % 7 * 50).expect("a raster");
                    let got = read(&raster.rgba, raster.width, raster.height).unwrap_or_else(|| panic!("{} is not read", format.size()));
                    assert_eq!((&got.content.text, got.size, got.corrected), (&text, format.size(), 0));
                    assert_corners(&got, frame_in(&raster, format.size()), 1.5);
                }
            });
        }
    });
}

#[test]
fn a_raster_has_the_size_asked_for_and_the_palette() {
    let figure = encode("Less is more.", Sizing::Aspect(1.6), 0).expect("a figure");
    for pixels in [draw::MIN_PIXELS, 101, 640] {
        let raster = raster(&figure, pixels).expect("a raster");
        assert_eq!(raster.width, pixels);
        assert_eq!(raster.rgba.len(), raster.width * raster.height * 4);
        assert!(raster.rgba.as_chunks::<4>().0.iter().all(|p| p[3] == 255));
    }
    for pixels in [0, draw::MIN_PIXELS - 1, draw::MAX_PIXELS + 1, usize::MAX] {
        assert_eq!(raster(&figure, pixels).expect_err("no raster"), BaukodeError::BadPixels);
    }
    // The middle of a full square has its color, the frame is black.
    let raster = raster(&figure, 100 * (figure.width + 2)).expect("a raster");
    let at = |x: usize, y: usize| &raster.rgba[(y * raster.width + x) * 4..][..3];
    assert_eq!((at(0, 0), at(87, 87)), (&draw::PALETTE[4][..], &draw::PALETTE[0][..]));
    let square = figure.cells.iter().position(|cell| cell.shape == 0 && !cell.reference && cell.color == 3).expect("a red square");
    assert_eq!(at(150 + square % figure.width * 100, 150 + square / figure.width * 100), draw::PALETTE[3]);
}

// --- pixel formats ---

#[test]
fn every_pixel_format_turn_and_padding_reads_the_same() {
    let text = "https://example.org/a?b=c";
    let figure = encode(text, Sizing::Aspect(1.6), 0).expect("a figure");
    let drawn = raster(&figure, 401).expect("a raster");
    let (w, h) = (drawn.width, drawn.height);
    let frame = frame_in(&drawn, Size { width: figure.width, height: figure.height });
    let pixel = |x: usize, y: usize| &drawn.rgba[(y * w + x) * 4..][..4];
    for turn in 0..4 {
        let (width, height) = if turn % 2 == 0 { (w, h) } else { (h, w) };
        let stride = width * 4 + 12;
        let mut bgra = vec![0u8; stride * (height - 1) + width * 4];
        for y in 0..height {
            for x in 0..width {
                let p = match turn {
                    0 => pixel(x, y),
                    1 => pixel(y, h - 1 - x),
                    2 => pixel(w - 1 - x, h - 1 - y),
                    _ => pixel(w - 1 - y, x),
                };
                bgra[y * stride + x * 4..][..4].copy_from_slice(&[p[2], p[1], p[0], 0]);
            }
        }
        let picture = Picture::new(&bgra, width, height, stride, PixelFormat::Bgra).expect("a picture");
        let got = recognize(&picture, None).expect("a reading");
        assert_eq!((got.content.text.as_str(), got.size.width), (text, figure.width));
        let (right, bottom) = (w as f64 - 1.0, h as f64 - 1.0);
        let turned = frame.map(|[x, y]| [[x, y], [bottom - y, x], [right - x, bottom - y], [y, right - x]][turn]);
        assert_corners(&got, turned, 1.5);
    }
}

#[test]
fn camera_planes_become_the_same_colors() {
    let text = "taos://contact-bundle/AAECAwQFBgcICQoL";
    let drawn = raster(&encode(text, Sizing::Square, 250).expect("a figure"), 355).expect("a raster");
    let (width, height) = (drawn.width, drawn.height);
    let half = width.div_ceil(2);
    let yuv = |x: usize, y: usize| {
        let p = &drawn.rgba[(y.min(height - 1) * width + x.min(width - 1)) * 4..];
        let [r, g, b] = [0, 1, 2].map(|ch| f64::from(p[ch]));
        let light = 0.299 * r + 0.587 * g + 0.114 * b;
        [light, (b - light) / 1.772 + 128.0, (r - light) / 1.402 + 128.0].map(|v| v.round() as u8)
    };
    // The planes as cameras give them: padded rows, U and V in one another, nothing behind the last sample.
    let (y_stride, uv_stride) = (width + 9, half * 2 + 6);
    let mut luma = vec![0; y_stride * (height - 1) + width];
    let mut chroma = vec![0; uv_stride * (half - 1) + half * 2];
    for y in 0..height {
        for x in 0..width {
            luma[y * y_stride + x] = yuv(x, y)[0];
            chroma[y / 2 * uv_stride + x / 2 * 2..][..2].copy_from_slice(&yuv(x & !1, y & !1)[1..]);
        }
    }
    let plane = |data, row_stride, pixel_stride| Plane { data, row_stride, pixel_stride };
    let (u, v) = (&chroma[..chroma.len() - 1], &chroma[1..]);
    let rgba = rgba_from_yuv(width, height, plane(&luma, y_stride, 1), plane(u, uv_stride, 2), plane(v, uv_stride, 2)).expect("RGBA");
    let far = |i: usize| rgba[i].abs_diff(drawn.rgba[i]);
    let middle = (height / 2 * width + width / 2) * 4;
    assert!((0..3).all(|ch| far(ch) <= 2 && far(middle + ch) <= 2), "the field and the middle cell keep their colors");
    let got = read(&rgba, width, height).expect("a reading").content;
    assert_eq!((got.text.as_str(), got.mark), (text, Some(250)));

    let odd = |data: &'static [u8], row_stride| Plane { data, row_stride, pixel_stride: 1 };
    let red = rgba_from_yuv(3, 1, odd(&[76, 76, 76], 3), odd(&[85, 85], 2), odd(&[255, 255], 2)).expect("RGBA");
    assert!(red.as_chunks::<4>().0.iter().all(|p| p[0] >= 253 && p[1] <= 1 && p[2] <= 1), "{red:?}");
    for (y, u, v) in [(odd(&[0; 2], 3), odd(&[0; 2], 2), odd(&[0; 2], 2)), (odd(&[0; 3], 3), odd(&[0; 1], 2), odd(&[0; 2], 2)), (odd(&[0; 3], 2), odd(&[0; 2], 2), odd(&[0; 2], 2))] {
        assert_eq!(rgba_from_yuv(3, 1, y, u, v).expect_err("no picture"), BaukodeError::BadPicture);
    }
}

#[test]
fn sizes_and_strides_that_do_not_fit_are_refused() {
    let data = vec![0; 4000];
    for (width, height, stride) in [
        (0, 10, 40), (10, 0, 40), (10, 10, 39), (10, 101, 40), (11, 100, 40), (10, 100, 41), (10, 2, usize::MAX), (10, 3, usize::MAX / 2 + 1),
        (usize::MAX, 1, usize::MAX), (usize::MAX / 4 + 2, 1, 4), (16_385, 1, 65_540), (16_000, 16_000, 64_000),
    ] {
        assert!(Picture::new(&data, width, height, stride, PixelFormat::Rgba).is_err(), "{width} x {height}, {stride}");
    }
    assert!(Picture::new(&data, 10, 100, 40, PixelFormat::Rgba).is_ok());
}

// --- pictures from strangers ---

#[test]
fn garbage_is_never_read_and_never_panics() {
    let mut random = Random(77);
    let sides = [1, 2, 3, 7, 15, 16, 17, 31, 40, 63, 99, 201, 333];
    for i in 0..150 {
        let (width, height) = (sides[random.below(sides.len())], sides[random.below(sides.len())]);
        let stride = width * 4 + random.below(9);
        let mut data = random.bytes(stride * height);
        match i % 5 {
            1 => data.iter_mut().for_each(|v| *v = if *v > 127 { 255 } else { 0 }),
            2 => data.fill(random.below(256) as u8),
            // Blocks and stripes make outlines, which noise does not.
            3 => {
                let (a, b) = (1 + random.below(60), 1 + random.below(60));
                data.iter_mut().enumerate().for_each(|(at, v)| *v = if (at % stride / 4 / a + at / stride / b) % 2 == 0 { 230 } else { 20 });
            }
            4 => {
                let (x, y, w, h) = (random.below(width), random.below(height), 1 + random.below(width), 1 + random.below(height));
                data.iter_mut().enumerate().for_each(|(at, v)| {
                    let (col, row) = (at % stride / 4, at / stride);
                    let inside = (x..x + w).contains(&col) && (y..y + h).contains(&row);
                    *v = if inside { *v / 16 } else { 200 + *v / 8 };
                });
            }
            _ => {}
        }
        let picture = Picture::new(&data, width, height, stride, PixelFormat::Rgba).expect("a picture");
        assert!(recognize(&picture, Some(std::time::Duration::from_millis(300))).is_none());
    }
    // Long and thin: the short side runs out while the long one is halved.
    for (width, height) in [(16_384, 16), (16, 16_384), (5_000, 17), (16_384, 1)] {
        let data = random.bytes(width * height * 4);
        assert!(read(&data, width, height).is_none());
    }
}

#[test]
fn a_figure_cut_covered_or_noisy_is_read_right_or_not_at_all() {
    let mut random = Random(5);
    let text = "https://example.org";
    let drawn = raster(&encode(text, Sizing::Square, 0).expect("a figure"), 260).expect("a raster");
    let mut read_ones = 0;
    for _ in 0..40 {
        let mut data = drawn.rgba.clone();
        let (x, y) = (random.below(drawn.width), random.below(drawn.height));
        let (w, h) = (random.below(120), random.below(120));
        for row in y..(y + h).min(drawn.height) {
            for value in &mut data[(row * drawn.width + x) * 4..][..w.min(drawn.width - x) * 4] {
                *value = random.next() as u8;
            }
        }
        let from = random.below(30); // rows cut off above
        let picture = Picture::new(&data[from * drawn.width * 4..], drawn.width, drawn.height - from, drawn.width * 4, PixelFormat::Rgba);
        if let Some(got) = recognize(&picture.expect("a picture"), Some(std::time::Duration::from_secs(1))) {
            assert_eq!(got.content.text, text);
            read_ones += 1;
        }
    }
    assert!(read_ones >= 15, "{read_ones} of 40");
}

#[test]
fn a_budget_ends_the_search() {
    // Frames within frames: many outlines, nothing to read.
    let (width, height) = (1280, 720);
    let data: Vec<u8> = (0..width * height)
        .flat_map(|i| {
            let (x, y) = (i % width % 160, i / width % 144);
            let edge = x.min(y).min(159 - x).min(143 - y);
            [if (8..12).contains(&edge) || (30..34).contains(&edge) { 10 } else { 220 }; 4]
        })
        .collect();
    let picture = Picture::new(&data, width, height, width * 4, PixelFormat::Rgba).expect("a picture");
    let started = std::time::Instant::now();
    assert!(recognize(&picture, Some(std::time::Duration::from_millis(50))).is_none());
    assert!(started.elapsed().as_millis() < 1500, "{:?}", started.elapsed());
}
