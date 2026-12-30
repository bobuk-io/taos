//! The C face of `baukode` for Windows: text and options as JSON in, a figure or a reading as JSON
//! out, pixels as plain bytes.

use std::{ffi::c_char, ptr, slice, time::Duration};

use serde::Deserialize;
use serde_json::{Value, json};

use crate::{
    baukode::{self, BaukodeError, Figure, Kind, Picture, PixelFormat, Size, Sizing, draw},
    ffi::{ffi_call, read_c_string, write_c_string},
};

/// `width` and `height` (exactly), or `aspect`, or none of them: the smallest square.
#[derive(Deserialize)]
struct WriteInput {
    text: String,
    #[serde(default)]
    width: Option<i64>,
    #[serde(default)]
    height: Option<i64>,
    #[serde(default)]
    aspect: Option<f64>,
    #[serde(default)]
    mark: Option<u8>,
}

/// The figure `input_json` asks for; the outer error is a mistake in the call, the inner one says why
/// there is no such figure.
unsafe fn write_figure(input_json: *const c_char) -> Result<Result<Figure<Kind>, BaukodeError>, String> {
    let input: WriteInput = serde_json::from_str(&unsafe { read_c_string(input_json)? }).map_err(|error| error.to_string())?;
    let side = |value: Option<i64>| value.and_then(|value| usize::try_from(value).ok()).unwrap_or(0);
    let sizing = match (input.width, input.height, input.aspect) {
        (None, None, None) => Sizing::Square,
        (None, None, Some(aspect)) => Sizing::Aspect(aspect),
        (width, height, _) => Sizing::Exact(Size { width: side(width), height: side(height) }),
    };
    Ok(baukode::encode(&input.text, sizing, input.mark.unwrap_or(0)))
}

fn failure_json(error: BaukodeError) -> Value {
    let needs = error.needs().map(|size| json!({ "width": size.width, "height": size.height }));
    json!({ "ok": false, "code": error.code(), "message": error.to_string(), "needs": needs })
}

fn figure_json(figure: &Figure<Kind>) -> Value {
    let cell = |(i, cell): (usize, &baukode::Cell)| {
        let (shape, corner) = match cell.shape {
            _ if cell.reference => ("reference", 0),
            0 => ("square", 0),
            1 => ("circle", 0),
            _ => ("triangle", draw::triangle_corner(cell.shape, i / figure.width, i % figure.width)),
        };
        json!({ "color": cell.color, "shape": shape, "corner": corner })
    };
    let cells: Vec<Value> = figure.cells.iter().enumerate().map(cell).collect();
    json!({ "ok": true, "width": figure.width, "height": figure.height, "kind": figure.kind.name(), "cells": cells })
}

fn pixel_format(number: i32) -> Result<PixelFormat, String> {
    match number {
        0 => Ok(PixelFormat::Rgba),
        1 => Ok(PixelFormat::Bgra),
        _ => Err("unknown pixel format".to_string()),
    }
}

fn coded(error: BaukodeError) -> String {
    format!("{}: {error}", error.code())
}

/// Releases pixels allocated by this library; `length` is the one it gave with them.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_core_bytes_free(bytes: *mut u8, length: usize) {
    if !bytes.is_null() {
        drop(unsafe { Box::from_raw(ptr::slice_from_raw_parts_mut(bytes, length)) });
    }
}

/// The colors (red, green, blue of black, blue, yellow, red, cream) and the proportions, in cells.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_baukode_style_json(output_json: *mut *mut c_char, error_out: *mut *mut c_char) -> i32 {
    ffi_call(error_out, || {
        let style = json!({
            "palette": draw::PALETTE, "frame": draw::FRAME, "field": draw::FIELD, "line": draw::LINE,
            "circle_radius": draw::CIRCLE, "dot_radius": draw::DOT,
        });
        unsafe { write_c_string(output_json, style.to_string()) }
    })
}

/// The figure of a text, for the app to draw. A text that has none is an answer (`"ok": false`), not
/// an error.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_baukode_write_json(
    input_json: *const c_char,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        let output = match unsafe { write_figure(input_json)? } {
            Ok(figure) => figure_json(&figure),
            Err(error) => failure_json(error),
        };
        unsafe { write_c_string(output_json, output.to_string()) }
    })
}

/// The same figure as smooth, opaque pixels without gaps between the rows; `pixels` is the longer
/// side, `format` 0 for RGBA and 1 for BGRA. Free the bytes with `tao_core_bytes_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_baukode_raster(
    input_json: *const c_char,
    pixels: i32,
    format: i32,
    bytes_out: *mut *mut u8,
    length_out: *mut usize,
    width_out: *mut i32,
    height_out: *mut i32,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        if bytes_out.is_null() || length_out.is_null() || width_out.is_null() || height_out.is_null() {
            return Err("output pointer is null".to_string());
        }
        let format = pixel_format(format)?;
        let figure = unsafe { write_figure(input_json)? }.map_err(coded)?;
        let mut raster = baukode::raster(&figure, usize::try_from(pixels).unwrap_or(0)).map_err(coded)?;
        if format == PixelFormat::Bgra {
            raster.rgba.as_chunks_mut::<4>().0.iter_mut().for_each(|pixel| pixel.swap(0, 2));
        }
        let bytes = Box::leak(raster.rgba.into_boxed_slice());
        unsafe {
            *length_out = bytes.len();
            *bytes_out = bytes.as_mut_ptr();
            *width_out = raster.width as i32;
            *height_out = raster.height as i32;
        }
        Ok(())
    })
}

/// Reads the figure in a picture of `length` bytes, at any turn; the pixels stay the caller's.
/// `output_json` becomes null when there is none. `budget_ms`: when to give up, 0 for never.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_baukode_read_json(
    pixels: *const u8,
    length: usize,
    width: i32,
    height: i32,
    row_stride: i32,
    format: i32,
    budget_ms: u32,
    output_json: *mut *mut c_char,
    error_out: *mut *mut c_char,
) -> i32 {
    ffi_call(error_out, || {
        if pixels.is_null() || output_json.is_null() {
            return Err("pixel or output pointer is null".to_string());
        }
        unsafe { *output_json = ptr::null_mut() };
        if length > isize::MAX as usize {
            return Err(coded(BaukodeError::BadPicture));
        }
        let pixels = unsafe { slice::from_raw_parts(pixels, length) };
        let [width, height, row_stride] = [width, height, row_stride].map(|value| usize::try_from(value).unwrap_or(0));
        let picture = Picture::new(pixels, width, height, row_stride, pixel_format(format)?).map_err(coded)?;
        let budget = (budget_ms > 0).then(|| Duration::from_millis(budget_ms.into()));
        let Some(reading) = baukode::recognize(&picture, budget) else { return Ok(()) };
        let output = json!({
            "kind": reading.content.kind.name(), "text": reading.content.text, "mark": reading.content.mark,
            "width": reading.size.width, "height": reading.size.height, "corners": reading.corners,
        });
        unsafe { write_c_string(output_json, output.to_string()) }
    })
}

/// The byte a contact code carries for its server's origin, 0 to 255.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn tao_baukode_server_mark(origin: *const c_char, result_out: *mut i32, error_out: *mut *mut c_char) -> i32 {
    ffi_call(error_out, || {
        if result_out.is_null() {
            return Err("result pointer is null".to_string());
        }
        let mark = baukode::server_mark(&unsafe { read_c_string(origin)? });
        unsafe { *result_out = mark.into() };
        Ok(())
    })
}

#[cfg(test)]
mod tests {
    use std::ffi::{CStr, CString};

    use super::*;
    use crate::ffi::tao_core_string_free;

    fn take(value: *mut c_char) -> Option<String> {
        if value.is_null() {
            return None;
        }
        let text = unsafe { CStr::from_ptr(value) }.to_str().expect("UTF-8").to_string();
        unsafe { tao_core_string_free(value) };
        Some(text)
    }

    fn write(input: &str) -> Value {
        let input = CString::new(input).expect("no zero");
        let (mut output, mut error) = (ptr::null_mut(), ptr::null_mut());
        assert_eq!(unsafe { tao_baukode_write_json(input.as_ptr(), &mut output, &mut error) }, 0);
        serde_json::from_str(&take(output).expect("an answer")).expect("JSON")
    }

    #[test]
    fn a_figure_goes_through_the_c_abi_and_back() {
        let input = r#"{"text":"https://example.org","aspect":1.6}"#;
        let figure = write(input);
        assert_eq!((figure["ok"].as_bool(), figure["kind"].as_str()), (Some(true), Some("text")));
        let cells = figure["cells"].as_array().expect("cells");
        assert_eq!(cells.len() as u64, figure["width"].as_u64().unwrap() * figure["height"].as_u64().unwrap());
        assert_eq!(cells[0], json!({ "color": 0, "shape": "reference", "corner": 0 }));

        let input = CString::new(input).expect("no zero");
        for format in [0, 1] {
            let (mut bytes, mut length, mut width, mut height) = (ptr::null_mut(), 0, 0, 0);
            let (mut output, mut error) = (ptr::null_mut(), ptr::null_mut());
            let status = unsafe {
                tao_baukode_raster(input.as_ptr(), 420, format, &mut bytes, &mut length, &mut width, &mut height, &mut error)
            };
            assert_eq!((status, width, length), (0, 420, (width * height * 4) as usize));
            let status = unsafe { tao_baukode_read_json(bytes, length, width, height, width * 4, format, 0, &mut output, &mut error) };
            unsafe { tao_core_bytes_free(bytes, length) };
            assert_eq!(status, 0);
            let got: Value = serde_json::from_str(&take(output).expect("a reading")).expect("JSON");
            assert_eq!((got["text"].as_str(), &got["mark"], &got["width"]), (Some("https://example.org"), &Value::Null, &figure["width"]));
            assert_eq!(got["corners"].as_array().map(Vec::len), Some(4));
        }
    }

    #[test]
    fn refusals_are_answers_and_mistakes_are_errors() {
        let small = write(&format!(r#"{{"text":"{}","width":9,"height":9}}"#, "Ж".repeat(20)));
        assert_eq!((small["code"].as_str(), &small["needs"]), (Some("too-small"), &json!({ "width": 14, "height": 14 })));
        assert_eq!(write(r#"{"text":"a\u0000b"}"#)["code"], "bad-text");
        assert_eq!(write(r#"{"text":"a","width":9}"#)["code"], "bad-size");
        assert_eq!(write(r#"{"text":"a","width":-9,"height":9}"#)["code"], "bad-size");

        let (mut output, mut error) = (ptr::null_mut(), ptr::null_mut());
        let pixels = [0u8; 64];
        let mut look = |pixels: *const u8, length: usize, width: i32, stride: i32, format: i32| {
            let status = unsafe { tao_baukode_read_json(pixels, length, width, 4, stride, format, 100, &mut output, &mut error) };
            assert!(output.is_null());
            (status, take(std::mem::replace(&mut error, ptr::null_mut())).unwrap_or_default())
        };
        assert_eq!(look(pixels.as_ptr(), 64, 4, 16, 0), (0, String::new()));
        assert!(look(pixels.as_ptr(), 63, 4, 16, 0).1.starts_with("bad-picture"));
        assert!(look(pixels.as_ptr(), 64, -4, 16, 1).1.starts_with("bad-picture"));
        assert_eq!(look(pixels.as_ptr(), 64, 4, 16, 2).0, 1);
        assert_eq!(look(ptr::null(), 64, 4, 16, 0).0, 1);

        let origin = CString::new("https://chat.example.org").expect("no zero");
        let mut mark = 0;
        assert_eq!(unsafe { tao_baukode_server_mark(origin.as_ptr(), &mut mark, &mut error) }, 0);
        assert_eq!(mark, 250);
    }
}
