//! Inspect, validate, and downscale images on a bounded packet4 connection.

use std::io::{self, Cursor, Read, Write};
use std::process::ExitCode;

use image::codecs::gif::{GifDecoder, GifEncoder, Repeat};
use image::codecs::jpeg::{JpegDecoder, JpegEncoder};
use image::codecs::png::{CompressionType, FilterType as PngFilterType, PngDecoder, PngEncoder};
use image::codecs::webp::{WebPDecoder, WebPEncoder};
use image::imageops::{self, FilterType};
use image::metadata::Orientation;
use image::{
    AnimationDecoder, DynamicImage, ExtendedColorType, Frame, ImageDecoder, ImageEncoder,
    ImageError, ImageFormat, Limits, RgbImage,
};
use minga_helpers::{frame::encode_header, sys};

const MAX_RAW_INPUT_BYTES: usize = 25 * 1024 * 1024;
const MAX_DECODE_DIMENSION: u32 = 16_384;
const MAX_DECODE_PIXELS: u64 = 67_108_864;
const MAX_DECODE_ALLOC_BYTES: u64 = 300 * 1024 * 1024;
const MAX_ANIMATION_FRAMES: usize = 300;
const MAX_ANIMATION_TOTAL_PIXELS: u64 = 200_000_000;
const PROCESS_DEADLINE_SECONDS: u32 = 15;
const REQUEST_HEADER_BYTES: usize = 12;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TooLargeStage {
    Raw = 0,
    Prepared = 1,
}

#[derive(Debug, PartialEq, Eq)]
enum PrepareOutcome {
    Unchanged {
        width: u32,
        height: u32,
        media_type: &'static str,
    },
    Prepared {
        orig_width: u32,
        orig_height: u32,
        prep_width: u32,
        prep_height: u32,
        media_type: &'static str,
        bytes: Vec<u8>,
    },
    TooLarge {
        actual_size: u64,
        limit_size: u64,
        stage: TooLargeStage,
    },
    Bomb(String),
    Unsupported,
    Error(String),
}

fn main() -> ExitCode {
    if sys::arm_process_deadline(PROCESS_DEADLINE_SECONDS).is_err() {
        return ExitCode::FAILURE;
    }
    match handle_request(&mut io::stdin().lock(), &mut io::stdout().lock()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(_) => ExitCode::FAILURE,
    }
}

fn handle_request(input: &mut impl Read, output: &mut impl Write) -> io::Result<()> {
    let mut len_buf = [0u8; 4];
    input.read_exact(&mut len_buf)?;
    let frame_len = u32::from_be_bytes(len_buf) as usize;
    if frame_len <= REQUEST_HEADER_BYTES {
        return Err(io::ErrorKind::InvalidInput.into());
    }

    let mut header = [0u8; REQUEST_HEADER_BYTES];
    input.read_exact(&mut header)?;
    let requested_max_raw =
        u32::from_be_bytes([header[0], header[1], header[2], header[3]]) as usize;
    let max_output_bytes =
        u32::from_be_bytes([header[4], header[5], header[6], header[7]]) as usize;
    let max_long_edge = u32::from_be_bytes([header[8], header[9], header[10], header[11]]);

    let max_raw_bytes = requested_max_raw.min(MAX_RAW_INPUT_BYTES);
    let image_len = frame_len - REQUEST_HEADER_BYTES;
    if image_len > max_raw_bytes {
        return write_outcome(
            output,
            PrepareOutcome::TooLarge {
                actual_size: image_len as u64,
                limit_size: max_raw_bytes as u64,
                stage: TooLargeStage::Raw,
            },
        );
    }
    if max_output_bytes == 0 || max_long_edge == 0 {
        return write_outcome(
            output,
            PrepareOutcome::Error("invalid target bounds".to_string()),
        );
    }

    let mut bytes = vec![0u8; image_len];
    input.read_exact(&mut bytes)?;

    let outcome = prepare_image(&bytes, max_raw_bytes, max_output_bytes, max_long_edge);
    write_outcome(output, outcome)
}

fn write_outcome(output: &mut impl Write, outcome: PrepareOutcome) -> io::Result<()> {
    match outcome {
        PrepareOutcome::Unchanged {
            width,
            height,
            media_type,
        } => {
            let mt = media_type.as_bytes();
            let mt_len = u16::try_from(mt.len()).unwrap_or(u16::MAX);
            let mut payload = Vec::with_capacity(10 + mt.len());
            payload.extend_from_slice(&width.to_be_bytes());
            payload.extend_from_slice(&height.to_be_bytes());
            payload.extend_from_slice(&mt_len.to_be_bytes());
            payload.extend_from_slice(&mt[..usize::from(mt_len)]);
            reply(output, b'U', &payload)
        }
        PrepareOutcome::Prepared {
            orig_width,
            orig_height,
            prep_width,
            prep_height,
            media_type,
            bytes,
        } => {
            let mt = media_type.as_bytes();
            let mt_len = u16::try_from(mt.len()).unwrap_or(u16::MAX);
            let mut payload = Vec::with_capacity(18 + mt.len() + bytes.len());
            payload.extend_from_slice(&orig_width.to_be_bytes());
            payload.extend_from_slice(&orig_height.to_be_bytes());
            payload.extend_from_slice(&prep_width.to_be_bytes());
            payload.extend_from_slice(&prep_height.to_be_bytes());
            payload.extend_from_slice(&mt_len.to_be_bytes());
            payload.extend_from_slice(&mt[..usize::from(mt_len)]);
            payload.extend_from_slice(&bytes);
            reply(output, b'P', &payload)
        }
        PrepareOutcome::TooLarge {
            actual_size,
            limit_size,
            stage,
        } => {
            let mut payload = Vec::with_capacity(17);
            payload.extend_from_slice(&actual_size.to_be_bytes());
            payload.extend_from_slice(&limit_size.to_be_bytes());
            payload.push(stage as u8);
            reply(output, b'L', &payload)
        }
        PrepareOutcome::Bomb(reason) => reply(output, b'B', reason.as_bytes()),
        PrepareOutcome::Unsupported => reply(output, b'S', b""),
        PrepareOutcome::Error(reason) => reply(output, b'E', reason.as_bytes()),
    }
}

fn reply(output: &mut impl Write, tag: u8, bytes: &[u8]) -> io::Result<()> {
    output.write_all(&encode_header(tag, bytes.len()))?;
    output.write_all(bytes)?;
    output.flush()
}

fn prepare_image(
    bytes: &[u8],
    max_raw_bytes: usize,
    max_output_bytes: usize,
    max_long_edge: u32,
) -> PrepareOutcome {
    if bytes.len() > max_raw_bytes {
        return PrepareOutcome::TooLarge {
            actual_size: bytes.len() as u64,
            limit_size: max_raw_bytes as u64,
            stage: TooLargeStage::Raw,
        };
    }

    let format = match sniff_supported_format(bytes) {
        Some(fmt) => fmt,
        None => return PrepareOutcome::Unsupported,
    };

    let header = match inspect_header(bytes, format) {
        Ok(info) => info,
        Err(outcome) => return outcome,
    };

    let (visual_width, visual_height) =
        oriented_dimensions(header.width, header.height, header.orientation);
    let long_edge = visual_width.max(visual_height);

    if bytes.len() <= max_output_bytes && long_edge <= max_long_edge {
        return PrepareOutcome::Unchanged {
            width: visual_width,
            height: visual_height,
            media_type: media_type_for(format),
        };
    }

    if format == ImageFormat::Gif {
        return prepare_gif(
            bytes,
            header.width,
            header.height,
            max_output_bytes,
            max_long_edge,
        );
    }

    if format == ImageFormat::WebP && header.animated {
        return PrepareOutcome::Error(
            "animated WebP exceeds the size or dimension limit and cannot be re-encoded without losing animation".to_string(),
        );
    }

    prepare_static(bytes, format, &header, max_output_bytes, max_long_edge)
}

fn sniff_supported_format(bytes: &[u8]) -> Option<ImageFormat> {
    match image::guess_format(bytes) {
        Ok(fmt @ (ImageFormat::Png | ImageFormat::Jpeg | ImageFormat::Gif | ImageFormat::WebP)) => {
            Some(fmt)
        }
        _ => None,
    }
}

const fn media_type_for(format: ImageFormat) -> &'static str {
    match format {
        ImageFormat::Png => "image/png",
        ImageFormat::Jpeg => "image/jpeg",
        ImageFormat::Gif => "image/gif",
        ImageFormat::WebP => "image/webp",
        _ => "application/octet-stream",
    }
}

fn strict_limits() -> Limits {
    let mut limits = Limits::default();
    limits.max_image_width = Some(MAX_DECODE_DIMENSION);
    limits.max_image_height = Some(MAX_DECODE_DIMENSION);
    limits.max_alloc = Some(MAX_DECODE_ALLOC_BYTES);
    limits
}

fn validate_dimensions(width: u32, height: u32, total_bytes: u64) -> Result<(), PrepareOutcome> {
    if width == 0 || height == 0 {
        return Err(PrepareOutcome::Error(
            "image has zero dimensions".to_string(),
        ));
    }
    if width > MAX_DECODE_DIMENSION || height > MAX_DECODE_DIMENSION {
        return Err(PrepareOutcome::Bomb(format!(
            "image dimensions exceed safe limits ({width}x{height})"
        )));
    }
    let pixels = u64::from(width).saturating_mul(u64::from(height));
    if pixels > MAX_DECODE_PIXELS || total_bytes > MAX_DECODE_ALLOC_BYTES {
        return Err(PrepareOutcome::Bomb(format!(
            "image pixel count exceeds safe limits ({width}x{height})"
        )));
    }
    Ok(())
}

#[derive(Debug, Clone, Copy)]
struct JpegScanLayout {
    is_progressive: bool,
    components: u8,
    scan_components: Option<u8>,
    max_h_samp: u8,
    max_v_samp: u8,
    component_samples: [(u8, u8); 4],
}

fn parse_jpeg_scan_layout(bytes: &[u8]) -> Option<JpegScanLayout> {
    if bytes.len() < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8 {
        return None;
    }

    let mut pos = 2usize;
    let mut layout: Option<JpegScanLayout> = None;

    while pos < bytes.len() {
        while pos < bytes.len() && bytes[pos] != 0xFF {
            pos += 1;
        }
        while pos < bytes.len() && bytes[pos] == 0xFF {
            pos += 1;
        }
        let marker = *bytes.get(pos)?;
        pos += 1;

        if marker == 0x00 || marker == 0x01 || (0xD0..=0xD9).contains(&marker) {
            if marker == 0xD9 {
                break;
            }
            continue;
        }

        let seg_len = usize::from(u16::from_be_bytes([*bytes.get(pos)?, *bytes.get(pos + 1)?]));
        if seg_len < 2 || pos.checked_add(seg_len)? > bytes.len() {
            return layout;
        }
        let seg_body = &bytes[pos + 2..pos + seg_len];

        let is_sof = matches!(marker, 0xC0..=0xCF if !matches!(marker, 0xC4 | 0xC8 | 0xCC));
        if is_sof && seg_body.len() >= 6 {
            let num_components = seg_body[5];
            if !(1..=4).contains(&num_components)
                || seg_body.len() < 6 + usize::from(num_components) * 3
            {
                return None;
            }
            let mut max_h = 1u8;
            let mut max_v = 1u8;
            let mut component_samples = [(1u8, 1u8); 4];
            for idx in 0..usize::from(num_components) {
                let samp = seg_body[6 + idx * 3 + 1];
                let h = (samp >> 4).clamp(1, 4);
                let v = (samp & 0x0F).clamp(1, 4);
                max_h = max_h.max(h);
                max_v = max_v.max(v);
                component_samples[idx] = (h, v);
            }
            layout = Some(JpegScanLayout {
                is_progressive: matches!(marker, 0xC2 | 0xC6 | 0xCA | 0xCE),
                components: num_components,
                scan_components: None,
                max_h_samp: max_h,
                max_v_samp: max_v,
                component_samples,
            });
        } else if marker == 0xDA && !seg_body.is_empty() {
            if let Some(ref mut info) = layout {
                info.scan_components = Some(seg_body[0]);
            }
            return layout;
        }

        pos += seg_len;
    }

    layout
}

fn estimate_jpeg_working_bytes(bytes: &[u8], width: u32, height: u32, output_bytes: u64) -> u64 {
    let input_copy = bytes.len() as u64;
    let w = u64::from(width);
    let h = u64::from(height);

    let Some(layout) = parse_jpeg_scan_layout(bytes) else {
        // Conservative fallback matching worst-case 4-component progressive coefficients.
        let pw = w.div_ceil(16).saturating_mul(16);
        let ph = h.div_ceil(16).saturating_mul(16);
        return pw
            .saturating_mul(ph)
            .saturating_mul(8)
            .saturating_add(input_copy);
    };

    let mcu_w = w.div_ceil(u64::from(layout.max_h_samp).saturating_mul(8));
    let mcu_h = h.div_ceil(u64::from(layout.max_v_samp).saturating_mul(8));
    let mcu_count = mcu_w.saturating_mul(mcu_h);

    if layout.is_progressive {
        let mut coeff_bytes = 0u64;
        for &(hs, vs) in &layout.component_samples[..usize::from(layout.components)] {
            let blocks = mcu_count
                .saturating_mul(u64::from(hs))
                .saturating_mul(u64::from(vs));
            let samples = blocks.saturating_mul(64);
            // i16 coefficient buffer (2 bytes/sample) + u64 nonzero block bitmask (8 bytes/block).
            coeff_bytes = coeff_bytes
                .saturating_add(samples.saturating_mul(2))
                .saturating_add(blocks.saturating_mul(8));
        }
        let mcu_row_scratch = mcu_w
            .saturating_mul(u64::from(layout.max_h_samp))
            .saturating_mul(u64::from(layout.max_v_samp))
            .saturating_mul(64)
            .saturating_mul(4);
        coeff_bytes
            .saturating_add(mcu_row_scratch)
            .saturating_add(input_copy)
    } else if layout
        .scan_components
        .is_some_and(|ns| ns != layout.components)
    {
        // Multi-scan planar baseline JPEG buffers full component planes before output conversion.
        let mut plane_bytes = 0u64;
        for &(hs, vs) in &layout.component_samples[..usize::from(layout.components)] {
            plane_bytes = plane_bytes.saturating_add(
                mcu_count
                    .saturating_mul(u64::from(hs))
                    .saturating_mul(u64::from(vs))
                    .saturating_mul(64),
            );
        }
        plane_bytes
            .saturating_add(output_bytes / 4)
            .saturating_add(input_copy)
    } else {
        let mcu_row_scratch = mcu_w
            .saturating_mul(u64::from(layout.max_h_samp))
            .saturating_mul(u64::from(layout.max_v_samp))
            .saturating_mul(64)
            .saturating_mul(4);
        mcu_row_scratch.saturating_add(input_copy)
    }
}

fn estimate_static_working_bytes(
    bytes: &[u8],
    format: ImageFormat,
    width: u32,
    height: u32,
    output_bytes: u64,
) -> u64 {
    match format {
        ImageFormat::Jpeg => estimate_jpeg_working_bytes(bytes, width, height, output_bytes),
        ImageFormat::Png => {
            // Interlaced (Adam7) PNG decoding buffers a full deinterlacing pass alongside output.
            let interlaced = bytes.len() >= 29 && &bytes[12..16] == b"IHDR" && bytes[28] == 1;
            if interlaced {
                output_bytes
            } else {
                u64::from(width).saturating_mul(16).saturating_add(131_072)
            }
        }
        ImageFormat::WebP => {
            // image-webp decodes into an internal RGBA/YUV frame buffer before writing output.
            u64::from(width)
                .saturating_mul(u64::from(height))
                .saturating_mul(4)
        }
        _ => 0,
    }
}

fn validate_static_decode_budget(
    bytes: &[u8],
    format: ImageFormat,
    width: u32,
    height: u32,
    output_bytes: u64,
) -> Result<u64, PrepareOutcome> {
    validate_dimensions(width, height, output_bytes)?;
    let working_bytes = estimate_static_working_bytes(bytes, format, width, height, output_bytes);
    let peak_bytes = output_bytes.saturating_add(working_bytes);
    if peak_bytes > MAX_DECODE_ALLOC_BYTES {
        return Err(PrepareOutcome::Bomb(format!(
            "image decoder working memory exceeds safe limits ({width}x{height})"
        )));
    }
    Ok(working_bytes)
}

#[derive(Debug, Clone, Copy)]
struct HeaderInfo {
    width: u32,
    height: u32,
    orientation: Orientation,
    animated: bool,
    total_bytes: u64,
}

fn inspect_header(bytes: &[u8], format: ImageFormat) -> Result<HeaderInfo, PrepareOutcome> {
    let cursor = Cursor::new(bytes);
    match format {
        ImageFormat::Png => {
            let mut decoder =
                PngDecoder::with_limits(cursor, strict_limits()).map_err(map_image_error)?;
            let (width, height) = decoder.dimensions();
            let total_bytes = decoder.total_bytes();
            validate_static_decode_budget(bytes, format, width, height, total_bytes)?;
            let orientation = decoder.orientation().unwrap_or(Orientation::NoTransforms);
            Ok(HeaderInfo {
                width,
                height,
                orientation,
                animated: false,
                total_bytes,
            })
        }
        ImageFormat::Jpeg => {
            let mut decoder = JpegDecoder::new(cursor).map_err(map_image_error)?;
            decoder
                .set_limits(strict_limits())
                .map_err(map_image_error)?;
            let (width, height) = decoder.dimensions();
            let total_bytes = decoder.total_bytes();
            validate_static_decode_budget(bytes, format, width, height, total_bytes)?;
            let orientation = decoder.orientation().unwrap_or(Orientation::NoTransforms);
            Ok(HeaderInfo {
                width,
                height,
                orientation,
                animated: false,
                total_bytes,
            })
        }
        ImageFormat::Gif => {
            let mut decoder = GifDecoder::new(cursor).map_err(map_image_error)?;
            decoder
                .set_limits(strict_limits())
                .map_err(map_image_error)?;
            let (width, height) = decoder.dimensions();
            let total_bytes = decoder.total_bytes();
            validate_dimensions(width, height, total_bytes)?;
            Ok(HeaderInfo {
                width,
                height,
                orientation: Orientation::NoTransforms,
                animated: false,
                total_bytes,
            })
        }
        ImageFormat::WebP => {
            let mut decoder = WebPDecoder::new(cursor).map_err(map_image_error)?;
            decoder
                .set_limits(strict_limits())
                .map_err(map_image_error)?;
            let (width, height) = decoder.dimensions();
            let total_bytes = decoder.total_bytes();
            validate_static_decode_budget(bytes, format, width, height, total_bytes)?;
            let animated = decoder.has_animation();
            let orientation = decoder.orientation().unwrap_or(Orientation::NoTransforms);
            Ok(HeaderInfo {
                width,
                height,
                orientation,
                animated,
                total_bytes,
            })
        }
        _ => Err(PrepareOutcome::Unsupported),
    }
}

const fn orientation_requires_copy(orientation: Orientation) -> bool {
    matches!(
        orientation,
        Orientation::Rotate90
            | Orientation::Rotate270
            | Orientation::Rotate90FlipH
            | Orientation::Rotate270FlipH
    )
}

fn estimate_resize_working_bytes(
    src_width: u32,
    src_height: u32,
    dst_width: u32,
    dst_height: u32,
    dst_bytes_per_pixel: u64,
) -> u64 {
    if (src_width, src_height) == (dst_width, dst_height) {
        return 0;
    }
    // imageops::resize runs vertical_sample into an Rgba32FImage (16 bytes/pixel)
    // and then horizontal_sample into the destination buffer while both stay live.
    let intermediate_f32 = u64::from(src_width)
        .saturating_mul(u64::from(dst_height))
        .saturating_mul(16);
    let output_buf = u64::from(dst_width)
        .saturating_mul(u64::from(dst_height))
        .saturating_mul(dst_bytes_per_pixel.max(1));
    intermediate_f32.saturating_add(output_buf)
}

fn validate_transform_budget(
    input_len: u64,
    src_width: u32,
    src_height: u32,
    source_bytes: u64,
    orientation: Orientation,
    max_long_edge: u32,
    bytes_per_pixel: u64,
) -> Result<(), PrepareOutcome> {
    if orientation_requires_copy(orientation) {
        let orient_peak = source_bytes.saturating_mul(2).saturating_add(input_len);
        if orient_peak > MAX_DECODE_ALLOC_BYTES {
            return Err(PrepareOutcome::Bomb(format!(
                "image orientation transform exceeds safe memory limits ({src_width}x{src_height})"
            )));
        }
    }

    let (visual_width, visual_height) = oriented_dimensions(src_width, src_height, orientation);
    let (prep_width, prep_height) = target_dimensions(visual_width, visual_height, max_long_edge);
    let resize_working = estimate_resize_working_bytes(
        visual_width,
        visual_height,
        prep_width,
        prep_height,
        bytes_per_pixel,
    );
    if resize_working > 0 {
        let resize_peak = source_bytes
            .saturating_add(resize_working)
            .saturating_add(input_len);
        if resize_peak > MAX_DECODE_ALLOC_BYTES {
            return Err(PrepareOutcome::Bomb(format!(
                "image resize exceeds safe memory limits ({visual_width}x{visual_height} to {prep_width}x{prep_height})"
            )));
        }
    }

    Ok(())
}

fn oriented_dimensions(width: u32, height: u32, orientation: Orientation) -> (u32, u32) {
    match orientation {
        Orientation::Rotate90
        | Orientation::Rotate270
        | Orientation::Rotate90FlipH
        | Orientation::Rotate270FlipH => (height, width),
        _ => (width, height),
    }
}

fn target_dimensions(width: u32, height: u32, max_long_edge: u32) -> (u32, u32) {
    let long = width.max(height);
    if long <= max_long_edge {
        return (width, height);
    }
    let scale = f64::from(max_long_edge) / f64::from(long);
    let w = ((f64::from(width) * scale).round() as u32).clamp(1, max_long_edge);
    let h = ((f64::from(height) * scale).round() as u32).clamp(1, max_long_edge);
    (w, h)
}

fn prepare_static(
    bytes: &[u8],
    format: ImageFormat,
    header: &HeaderInfo,
    max_output_bytes: usize,
    max_long_edge: u32,
) -> PrepareOutcome {
    let header_pixels = u64::from(header.width).saturating_mul(u64::from(header.height));
    let header_bpp = header.total_bytes.checked_div(header_pixels).unwrap_or(4);
    if let Err(outcome) = validate_transform_budget(
        bytes.len() as u64,
        header.width,
        header.height,
        header.total_bytes,
        header.orientation,
        max_long_edge,
        header_bpp,
    ) {
        return outcome;
    }

    let (mut img, orientation) = match decode_static(bytes, format) {
        Ok(decoded) => decoded,
        Err(outcome) => return outcome,
    };

    if let Err(outcome) = validate_transform_budget(
        bytes.len() as u64,
        img.width(),
        img.height(),
        img.as_bytes().len() as u64,
        orientation,
        max_long_edge,
        u64::from(img.color().bytes_per_pixel()),
    ) {
        return outcome;
    }

    img.apply_orientation(orientation);
    let orig_width = img.width();
    let orig_height = img.height();

    let (prep_width, prep_height) = target_dimensions(orig_width, orig_height, max_long_edge);
    let resized = if (prep_width, prep_height) != (orig_width, orig_height) {
        img.resize_exact(prep_width, prep_height, FilterType::Lanczos3)
    } else {
        img
    };

    encode_static_with_budget(
        &resized,
        orig_width,
        orig_height,
        prep_width,
        prep_height,
        max_output_bytes,
    )
}

fn decode_static(
    bytes: &[u8],
    format: ImageFormat,
) -> Result<(DynamicImage, Orientation), PrepareOutcome> {
    let cursor = Cursor::new(bytes);
    let mut limits = strict_limits();
    match format {
        ImageFormat::Png => {
            let mut decoder =
                PngDecoder::with_limits(cursor, strict_limits()).map_err(map_image_error)?;
            validate_decoder_budget(bytes, format, &decoder, &mut limits)?;
            let orientation = decoder.orientation().unwrap_or(Orientation::NoTransforms);
            decoder.set_limits(limits).map_err(map_image_error)?;
            let img = DynamicImage::from_decoder(decoder).map_err(map_image_error)?;
            Ok((img, orientation))
        }
        ImageFormat::Jpeg => {
            let mut decoder = JpegDecoder::new(cursor).map_err(map_image_error)?;
            validate_decoder_budget(bytes, format, &decoder, &mut limits)?;
            let orientation = decoder.orientation().unwrap_or(Orientation::NoTransforms);
            decoder.set_limits(limits).map_err(map_image_error)?;
            let img = DynamicImage::from_decoder(decoder).map_err(map_image_error)?;
            Ok((img, orientation))
        }
        ImageFormat::WebP => {
            let mut decoder = WebPDecoder::new(cursor).map_err(map_image_error)?;
            validate_decoder_budget(bytes, format, &decoder, &mut limits)?;
            let orientation = decoder.orientation().unwrap_or(Orientation::NoTransforms);
            decoder.set_limits(limits).map_err(map_image_error)?;
            let img = DynamicImage::from_decoder(decoder).map_err(map_image_error)?;
            Ok((img, orientation))
        }
        _ => Err(PrepareOutcome::Unsupported),
    }
}

fn validate_decoder_budget<D: ImageDecoder>(
    bytes: &[u8],
    format: ImageFormat,
    decoder: &D,
    limits: &mut Limits,
) -> Result<(), PrepareOutcome> {
    let (w, h) = decoder.dimensions();
    let total = decoder.total_bytes();
    let working_bytes = validate_static_decode_budget(bytes, format, w, h, total)?;
    limits.reserve(working_bytes).map_err(map_image_error)
}

fn encode_static_with_budget(
    img: &DynamicImage,
    orig_width: u32,
    orig_height: u32,
    prep_width: u32,
    prep_height: u32,
    max_output_bytes: usize,
) -> PrepareOutcome {
    let compact = strip_opaque_alpha(img);
    let source = compact.as_ref().unwrap_or(img);

    let png_bytes = match encode_png(source) {
        Ok(buf) => buf,
        Err(err) => return PrepareOutcome::Error(err.to_string()),
    };
    if png_bytes.len() <= max_output_bytes {
        return PrepareOutcome::Prepared {
            orig_width,
            orig_height,
            prep_width,
            prep_height,
            media_type: "image/png",
            bytes: png_bytes,
        };
    }

    // Try lossless WebP next in case it preserves crisp UI pixels under the byte cap.
    if let Ok(webp_bytes) = encode_lossless_webp(source)
        && webp_bytes.len() <= max_output_bytes
    {
        return PrepareOutcome::Prepared {
            orig_width,
            orig_height,
            prep_width,
            prep_height,
            media_type: "image/webp",
            bytes: webp_bytes,
        };
    }

    let rgb = flatten_to_rgb8(source);
    let mut last_size = png_bytes.len();
    for quality in [85u8, 75u8] {
        match encode_jpeg(&rgb, quality) {
            Ok(jpg_bytes) => {
                last_size = jpg_bytes.len();
                if jpg_bytes.len() <= max_output_bytes {
                    return PrepareOutcome::Prepared {
                        orig_width,
                        orig_height,
                        prep_width,
                        prep_height,
                        media_type: "image/jpeg",
                        bytes: jpg_bytes,
                    };
                }
            }
            Err(err) => return PrepareOutcome::Error(err.to_string()),
        }
    }

    PrepareOutcome::TooLarge {
        actual_size: last_size as u64,
        limit_size: max_output_bytes as u64,
        stage: TooLargeStage::Prepared,
    }
}

/// Drops an all-255 alpha channel so opaque RGBA screenshots encode as smaller RGB PNGs and valid JPEGs.
fn strip_opaque_alpha(img: &DynamicImage) -> Option<DynamicImage> {
    if let DynamicImage::ImageRgba8(rgba) = img
        && rgba
            .as_raw()
            .as_chunks::<4>()
            .0
            .iter()
            .all(|px| px[3] == 255)
    {
        return Some(DynamicImage::ImageRgb8(img.to_rgb8()));
    }
    None
}

/// Composites transparent pixels onto a white background for JPEG fallback.
fn flatten_to_rgb8(img: &DynamicImage) -> RgbImage {
    match img {
        DynamicImage::ImageRgb8(rgb) => rgb.clone(),
        _ => {
            let rgba = img.to_rgba8();
            let (w, h) = rgba.dimensions();
            let mut out = RgbImage::new(w, h);
            for (src, dst) in rgba.pixels().zip(out.pixels_mut()) {
                let [r, g, b, a] = src.0;
                if a == 255 {
                    dst.0 = [r, g, b];
                } else {
                    let alpha = u16::from(a);
                    let inv = 255 - alpha;
                    dst.0 = [
                        ((u16::from(r) * alpha + 255 * inv) / 255) as u8,
                        ((u16::from(g) * alpha + 255 * inv) / 255) as u8,
                        ((u16::from(b) * alpha + 255 * inv) / 255) as u8,
                    ];
                }
            }
            out
        }
    }
}

fn encode_png(img: &DynamicImage) -> Result<Vec<u8>, ImageError> {
    let mut out = Vec::new();
    let encoder =
        PngEncoder::new_with_quality(&mut out, CompressionType::Default, PngFilterType::Adaptive);
    match img {
        DynamicImage::ImageLuma8(buf) => encoder.write_image(
            buf.as_raw(),
            buf.width(),
            buf.height(),
            ExtendedColorType::L8,
        )?,
        DynamicImage::ImageLumaA8(buf) => encoder.write_image(
            buf.as_raw(),
            buf.width(),
            buf.height(),
            ExtendedColorType::La8,
        )?,
        DynamicImage::ImageRgb8(buf) => encoder.write_image(
            buf.as_raw(),
            buf.width(),
            buf.height(),
            ExtendedColorType::Rgb8,
        )?,
        _ => {
            let rgba = img.to_rgba8();
            encoder.write_image(
                rgba.as_raw(),
                rgba.width(),
                rgba.height(),
                ExtendedColorType::Rgba8,
            )?;
        }
    }
    Ok(out)
}

fn encode_lossless_webp(img: &DynamicImage) -> Result<Vec<u8>, ImageError> {
    let mut out = Vec::new();
    let encoder = WebPEncoder::new_lossless(&mut out);
    match img {
        DynamicImage::ImageLuma8(buf) => encoder.encode(
            buf.as_raw(),
            buf.width(),
            buf.height(),
            ExtendedColorType::L8,
        )?,
        DynamicImage::ImageLumaA8(buf) => encoder.encode(
            buf.as_raw(),
            buf.width(),
            buf.height(),
            ExtendedColorType::La8,
        )?,
        DynamicImage::ImageRgb8(buf) => encoder.encode(
            buf.as_raw(),
            buf.width(),
            buf.height(),
            ExtendedColorType::Rgb8,
        )?,
        _ => {
            let rgba = img.to_rgba8();
            encoder.encode(
                rgba.as_raw(),
                rgba.width(),
                rgba.height(),
                ExtendedColorType::Rgba8,
            )?;
        }
    }
    Ok(out)
}

fn encode_jpeg(rgb: &RgbImage, quality: u8) -> Result<Vec<u8>, ImageError> {
    let mut out = Vec::new();
    let mut encoder = JpegEncoder::new_with_quality(&mut out, quality);
    encoder.encode_image(rgb)?;
    Ok(out)
}

fn skip_gif_sub_blocks(bytes: &[u8], pos: &mut usize) -> Option<()> {
    loop {
        let len = usize::from(*bytes.get(*pos)?);
        *pos += 1;
        if len == 0 {
            return Some(());
        }
        *pos = pos.checked_add(len)?;
        if *pos > bytes.len() {
            return None;
        }
    }
}

#[derive(Debug, Clone, Copy)]
struct GifHeaderInfo {
    repeat: Option<Repeat>,
    frame_count: usize,
}

fn parse_gif_info(bytes: &[u8]) -> GifHeaderInfo {
    let mut info = GifHeaderInfo {
        repeat: None,
        frame_count: 0,
    };
    if bytes.len() < 13 || (&bytes[..6] != b"GIF87a" && &bytes[..6] != b"GIF89a") {
        return info;
    }
    let packed = bytes[10];
    let mut pos = 13usize;
    if packed & 0x80 != 0 {
        let gct_len = 3usize * (1usize << ((packed & 0x07) + 1));
        let Some(next) = pos.checked_add(gct_len) else {
            return info;
        };
        pos = next;
    }

    while pos < bytes.len() {
        let intro = bytes[pos];
        pos += 1;
        match intro {
            0x3B => return info,
            0x2C => {
                info.frame_count = info.frame_count.saturating_add(1);
                let Some(&lct_packed) = pos.checked_add(8).and_then(|idx| bytes.get(idx)) else {
                    return info;
                };
                let Some(next_pos) = pos.checked_add(9) else {
                    return info;
                };
                pos = next_pos;
                if lct_packed & 0x80 != 0 {
                    let lct_len = 3usize * (1usize << ((lct_packed & 0x07) + 1));
                    let Some(next) = pos.checked_add(lct_len) else {
                        return info;
                    };
                    pos = next;
                }
                // LZW minimum code size + image data sub-blocks.
                let Some(next) = pos.checked_add(1) else {
                    return info;
                };
                pos = next;
                if skip_gif_sub_blocks(bytes, &mut pos).is_none() {
                    return info;
                }
            }
            0x21 => {
                let Some(&label) = bytes.get(pos) else {
                    return info;
                };
                pos += 1;
                if label == 0xFF {
                    let Some(&app_len_byte) = bytes.get(pos) else {
                        return info;
                    };
                    let app_len = usize::from(app_len_byte);
                    pos += 1;
                    let Some(app_end) = pos.checked_add(app_len) else {
                        return info;
                    };
                    let Some(app_id) = bytes.get(pos..app_end) else {
                        return info;
                    };
                    pos = app_end;
                    if (app_id == b"NETSCAPE2.0" || app_id == b"ANIMEXTS1.0")
                        && info.repeat.is_none()
                    {
                        let Some(&sub_len_byte) = bytes.get(pos) else {
                            return info;
                        };
                        let sub_len = usize::from(sub_len_byte);
                        pos += 1;
                        if sub_len >= 3 {
                            let Some(sub_end) = pos.checked_add(sub_len) else {
                                return info;
                            };
                            let Some(sub) = bytes.get(pos..sub_end) else {
                                return info;
                            };
                            if sub[0] == 0x01 {
                                let count = u16::from_le_bytes([sub[1], sub[2]]);
                                info.repeat = Some(if count == 0 {
                                    Repeat::Infinite
                                } else {
                                    Repeat::Finite(count)
                                });
                            }
                        }
                        let Some(next) = pos.checked_add(sub_len) else {
                            return info;
                        };
                        pos = next;
                        if skip_gif_sub_blocks(bytes, &mut pos).is_none() {
                            return info;
                        }
                    } else if skip_gif_sub_blocks(bytes, &mut pos).is_none() {
                        return info;
                    }
                } else if skip_gif_sub_blocks(bytes, &mut pos).is_none() {
                    return info;
                }
            }
            _ => return info,
        }
    }
    info
}

#[cfg(test)]
fn parse_gif_repeat(bytes: &[u8]) -> Option<Repeat> {
    parse_gif_info(bytes).repeat
}

struct LimitedWriter {
    buf: Vec<u8>,
    limit: usize,
    exceeded: bool,
    attempted: u64,
}

impl LimitedWriter {
    fn new(limit: usize) -> Self {
        Self {
            buf: Vec::new(),
            limit,
            exceeded: false,
            attempted: 0,
        }
    }
}

impl Write for LimitedWriter {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        let next = self.buf.len().saturating_add(data.len());
        if next > self.limit {
            self.exceeded = true;
            self.attempted = next as u64;
            return Err(io::Error::new(
                io::ErrorKind::WriteZero,
                "output limit exceeded",
            ));
        }
        self.buf.extend_from_slice(data);
        Ok(data.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

fn prepare_gif(
    bytes: &[u8],
    orig_width: u32,
    orig_height: u32,
    max_output_bytes: usize,
    max_long_edge: u32,
) -> PrepareOutcome {
    let gif_info = parse_gif_info(bytes);
    let repeat_setting = gif_info.repeat;
    let limits = strict_limits();
    let mut decoder = match GifDecoder::new(Cursor::new(bytes)) {
        Ok(dec) => dec,
        Err(err) => return map_image_error(err),
    };
    let (w, h) = decoder.dimensions();
    let canvas_bytes = decoder.total_bytes();
    if let Err(outcome) = validate_dimensions(w, h, canvas_bytes) {
        return outcome;
    }
    if let Err(err) = decoder.set_limits(limits) {
        return map_image_error(err);
    }

    if gif_info.frame_count <= 1 {
        // Single-frame GIF: avoid multi-frame compositor allocation when there is only 1 frame,
        // and reject before decoding if resizing would exceed the 300 MiB working-memory budget.
        let single_peak = canvas_bytes
            .saturating_mul(2)
            .saturating_add(bytes.len() as u64);
        if single_peak > MAX_DECODE_ALLOC_BYTES {
            return PrepareOutcome::Bomb(format!(
                "image decoder working memory exceeds safe limits ({orig_width}x{orig_height})"
            ));
        }
        if let Err(outcome) = validate_transform_budget(
            bytes.len() as u64,
            orig_width,
            orig_height,
            canvas_bytes,
            Orientation::NoTransforms,
            max_long_edge,
            4,
        ) {
            return outcome;
        }
        let img = match DynamicImage::from_decoder(decoder) {
            Ok(img) => img,
            Err(err) => return map_image_error(err),
        };
        let (prep_width, prep_height) = target_dimensions(orig_width, orig_height, max_long_edge);
        let resized = if (prep_width, prep_height) != (orig_width, orig_height) {
            img.resize_exact(prep_width, prep_height, FilterType::Lanczos3)
        } else {
            img
        };
        return encode_static_with_budget(
            &resized,
            orig_width,
            orig_height,
            prep_width,
            prep_height,
            max_output_bytes,
        );
    }

    // Multi-frame GIF: GifFrameIterator holds a persistent canvas (non_disposed_frame = canvas_bytes)
    // plus active frame decode/compositing buffers (up to 2 * canvas_bytes) during each next().
    let compositor_working_bytes = canvas_bytes
        .saturating_mul(2)
        .saturating_add(bytes.len() as u64);
    let mut frames = Vec::new();
    let mut total_pixels: u64 = 0;
    let mut retained_bytes: u64 = 0;
    let mut frames_iter = decoder.into_frames();
    loop {
        if frames.len() >= MAX_ANIMATION_FRAMES {
            return PrepareOutcome::Bomb(format!(
                "animated GIF exceeds safe frame limit ({MAX_ANIMATION_FRAMES} frames)"
            ));
        }
        let pre_decode_peak = retained_bytes
            .saturating_add(compositor_working_bytes)
            .saturating_add(canvas_bytes);
        if pre_decode_peak > MAX_DECODE_ALLOC_BYTES {
            return PrepareOutcome::Bomb(
                "animated GIF exceeds safe pixel or memory budget".to_string(),
            );
        }
        let Some(frame_res) = frames_iter.next() else {
            break;
        };
        let frame = match frame_res {
            Ok(f) => f,
            Err(err) => return map_image_error(err),
        };
        let buf = frame.buffer();
        let frame_pixels = u64::from(buf.width()).saturating_mul(u64::from(buf.height()));
        total_pixels = total_pixels.saturating_add(frame_pixels);
        retained_bytes = retained_bytes.saturating_add(frame_pixels.saturating_mul(4));
        if total_pixels > MAX_ANIMATION_TOTAL_PIXELS {
            return PrepareOutcome::Bomb(
                "animated GIF exceeds safe pixel or memory budget".to_string(),
            );
        }
        frames.push(frame);
    }
    // Release GifFrameIterator's compositing canvas before single- or multi-frame resizing.
    drop(frames_iter);

    if frames.is_empty() {
        return PrepareOutcome::Error("GIF contains no frames".to_string());
    }

    if frames.len() == 1 {
        let single = frames.pop().expect("checked non-empty");
        let img = DynamicImage::ImageRgba8(single.into_buffer());
        if let Err(outcome) = validate_transform_budget(
            bytes.len() as u64,
            img.width(),
            img.height(),
            img.as_bytes().len() as u64,
            Orientation::NoTransforms,
            max_long_edge,
            4,
        ) {
            return outcome;
        }
        let (prep_width, prep_height) = target_dimensions(orig_width, orig_height, max_long_edge);
        let resized = if (prep_width, prep_height) != (orig_width, orig_height) {
            img.resize_exact(prep_width, prep_height, FilterType::Lanczos3)
        } else {
            img
        };
        return encode_static_with_budget(
            &resized,
            orig_width,
            orig_height,
            prep_width,
            prep_height,
            max_output_bytes,
        );
    }

    let (prep_width, prep_height) = target_dimensions(orig_width, orig_height, max_long_edge);
    let mut out = LimitedWriter::new(max_output_bytes);
    let encode_err = {
        let mut encoder = GifEncoder::new_with_speed(&mut out, 10);
        let mut err_msg: Option<String> = None;
        if let Some(repeat) = repeat_setting
            && let Err(err) = encoder.set_repeat(repeat)
        {
            err_msg = Some(err.to_string());
        }
        if err_msg.is_none() {
            for frame in frames {
                let delay = frame.delay();
                let buf = frame.into_buffer();
                let resize_working = estimate_resize_working_bytes(
                    buf.width(),
                    buf.height(),
                    prep_width,
                    prep_height,
                    4,
                );
                let resize_peak = retained_bytes
                    .saturating_add(resize_working)
                    .saturating_add(max_output_bytes as u64)
                    .saturating_add(bytes.len() as u64);
                if resize_working > 0 && resize_peak > MAX_DECODE_ALLOC_BYTES {
                    return PrepareOutcome::Bomb(
                        "animated GIF resize exceeds safe memory budget".to_string(),
                    );
                }
                let resized_buf = if (prep_width, prep_height) != (buf.width(), buf.height()) {
                    imageops::resize(&buf, prep_width, prep_height, FilterType::Lanczos3)
                } else {
                    buf
                };
                let resized_frame = Frame::from_parts(resized_buf, 0, 0, delay);
                if let Err(err) = encoder.encode_frame(resized_frame) {
                    err_msg = Some(err.to_string());
                    break;
                }
            }
        }
        err_msg
    };

    if out.exceeded {
        return PrepareOutcome::TooLarge {
            actual_size: out.attempted.max(max_output_bytes as u64 + 1),
            limit_size: max_output_bytes as u64,
            stage: TooLargeStage::Prepared,
        };
    }

    if let Some(err) = encode_err {
        return PrepareOutcome::Error(err);
    }

    PrepareOutcome::Prepared {
        orig_width,
        orig_height,
        prep_width,
        prep_height,
        media_type: "image/gif",
        bytes: out.buf,
    }
}

fn map_image_error(err: ImageError) -> PrepareOutcome {
    match err {
        ImageError::Limits(_) => {
            PrepareOutcome::Bomb("image exceeds safe dimension or memory limits".to_string())
        }
        ImageError::Unsupported(_) => PrepareOutcome::Unsupported,
        other => PrepareOutcome::Error(other.to_string()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::{Delay, Rgb, Rgba, RgbaImage};
    use std::io::Cursor;

    const DEFAULT_RAW_CAP: usize = 25 * 1024 * 1024;
    const DEFAULT_OUT_CAP: usize = 7 * 512 * 1024;
    const DEFAULT_LONG_EDGE: u32 = 1568;

    fn make_solid_png(width: u32, height: u32) -> Vec<u8> {
        let mut img = RgbImage::new(width, height);
        for (x, y, px) in img.enumerate_pixels_mut() {
            let block_x = x / 64;
            let block_y = y / 64;
            let r = ((block_x * 37 + block_y * 19) % 256) as u8;
            let g = ((block_x * 53 + block_y * 29) % 256) as u8;
            let b = ((block_x * 71 + block_y * 43) % 256) as u8;
            *px = Rgb([r, g, b]);
        }
        let mut out = Vec::new();
        let encoder = PngEncoder::new(&mut out);
        encoder
            .write_image(img.as_raw(), width, height, ExtendedColorType::Rgb8)
            .expect("encode png");
        out
    }

    fn make_noisy_png(width: u32, height: u32) -> Vec<u8> {
        let mut img = RgbImage::new(width, height);
        let mut state: u32 = 0x1234_5678;
        for (x, y, px) in img.enumerate_pixels_mut() {
            state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            let jitter = ((state >> 28) as i16) - 8;
            let base_r = ((x * 255) / width.max(1)) as i16;
            let base_g = ((y * 255) / height.max(1)) as i16;
            let base_b = (((x + y) * 127) / (width + height).max(1)) as i16;
            *px = Rgb([
                (base_r + jitter).clamp(0, 255) as u8,
                (base_g + jitter).clamp(0, 255) as u8,
                (base_b - jitter).clamp(0, 255) as u8,
            ]);
        }
        let mut out = Vec::new();
        let encoder = PngEncoder::new(&mut out);
        encoder
            .write_image(img.as_raw(), width, height, ExtendedColorType::Rgb8)
            .expect("encode noisy png");
        out
    }

    fn make_jpeg(width: u32, height: u32, quality: u8) -> Vec<u8> {
        let img = RgbImage::from_fn(width, height, |x, y| {
            Rgb([(x % 255) as u8, (y % 255) as u8, ((x + y) % 255) as u8])
        });
        encode_jpeg(&img, quality).expect("encode jpeg")
    }

    fn make_webp(width: u32, height: u32) -> Vec<u8> {
        let img = DynamicImage::ImageRgb8(RgbImage::from_pixel(width, height, Rgb([12, 34, 56])));
        encode_lossless_webp(&img).expect("encode webp")
    }

    fn make_animated_gif(width: u32, height: u32, frame_count: usize) -> Vec<u8> {
        let mut out = Vec::new();
        {
            let mut encoder = GifEncoder::new_with_speed(&mut out, 10);
            encoder.set_repeat(Repeat::Infinite).expect("set repeat");
            for i in 0..frame_count {
                let color = ((i * 50) % 255) as u8;
                let buf = RgbaImage::from_pixel(width, height, Rgba([color, 100, 200, 255]));
                let frame = Frame::from_parts(buf, 0, 0, Delay::from_numer_denom_ms(120, 1));
                encoder.encode_frame(frame).expect("encode gif frame");
            }
        }
        out
    }

    #[test]
    fn small_supported_images_pass_through_unchanged() {
        let png = make_solid_png(120, 80);
        let jpeg = make_jpeg(200, 100, 85);
        let gif = make_animated_gif(64, 64, 1);
        let webp = make_webp(100, 50);

        for (bytes, expected_mt, expected_w, expected_h) in [
            (png, "image/png", 120, 80),
            (jpeg, "image/jpeg", 200, 100),
            (gif, "image/gif", 64, 64),
            (webp, "image/webp", 100, 50),
        ] {
            let outcome =
                prepare_image(&bytes, DEFAULT_RAW_CAP, DEFAULT_OUT_CAP, DEFAULT_LONG_EDGE);
            assert_eq!(
                outcome,
                PrepareOutcome::Unchanged {
                    width: expected_w,
                    height: expected_h,
                    media_type: expected_mt,
                }
            );
        }
    }

    #[test]
    fn downscales_5120x2880_retina_png_preserving_aspect_ratio_and_keeping_png() {
        let raw = make_solid_png(5120, 2880);
        let outcome = prepare_image(&raw, DEFAULT_RAW_CAP, DEFAULT_OUT_CAP, DEFAULT_LONG_EDGE);

        match outcome {
            PrepareOutcome::Prepared {
                orig_width,
                orig_height,
                prep_width,
                prep_height,
                media_type,
                bytes,
            } => {
                assert_eq!((orig_width, orig_height), (5120, 2880));
                assert_eq!((prep_width, prep_height), (1568, 882));
                assert_eq!(media_type, "image/png");
                assert!(bytes.len() <= DEFAULT_OUT_CAP);
                let decoded = image::load_from_memory(&bytes).expect("decode prepared png");
                assert_eq!((decoded.width(), decoded.height()), (1568, 882));
            }
            other => panic!("expected Prepared PNG, got {other:?}"),
        }
    }

    #[test]
    fn never_upscales_small_images_when_reencoding_for_byte_budget() {
        let noisy = make_noisy_png(400, 300);
        assert!(noisy.len() > 100_000);

        let outcome = prepare_image(&noisy, DEFAULT_RAW_CAP, 50_000, DEFAULT_LONG_EDGE);
        match outcome {
            PrepareOutcome::Prepared {
                orig_width,
                orig_height,
                prep_width,
                prep_height,
                bytes,
                ..
            } => {
                assert_eq!((orig_width, orig_height), (400, 300));
                assert_eq!((prep_width, prep_height), (400, 300));
                assert!(bytes.len() <= 50_000);
            }
            other => panic!("expected Prepared image at 400x300, got {other:?}"),
        }
    }

    #[test]
    fn falls_back_to_jpeg_when_resized_png_still_exceeds_byte_budget() {
        let noisy = make_noisy_png(800, 600);
        assert!(noisy.len() > 200_000);

        // 50 KB cap: resized 500x375 PNG and lossless WebP both exceed 50 KB, while JPEG fits.
        let outcome = prepare_image(&noisy, DEFAULT_RAW_CAP, 50_000, 500);
        match outcome {
            PrepareOutcome::Prepared {
                orig_width,
                orig_height,
                prep_width,
                prep_height,
                media_type,
                bytes,
            } => {
                assert_eq!((orig_width, orig_height), (800, 600));
                assert_eq!((prep_width, prep_height), (500, 375));
                assert_eq!(media_type, "image/jpeg");
                assert!(bytes.len() <= 50_000);
                let decoded = image::load_from_memory(&bytes).expect("decode fallback jpeg");
                assert_eq!((decoded.width(), decoded.height()), (500, 375));
            }
            other => panic!("expected JPEG fallback, got {other:?}"),
        }
    }

    #[test]
    fn refuses_when_even_q75_jpeg_exceeds_budget() {
        let noisy = make_noisy_png(400, 300);
        let outcome = prepare_image(&noisy, DEFAULT_RAW_CAP, 200, DEFAULT_LONG_EDGE);
        assert!(matches!(
            outcome,
            PrepareOutcome::TooLarge {
                stage: TooLargeStage::Prepared,
                limit_size: 200,
                ..
            }
        ));
    }

    #[test]
    fn animated_gif_stays_untouched_within_budget_and_resizes_all_frames_when_over_dimension() {
        let small_anim = make_animated_gif(64, 48, 3);
        assert_eq!(
            prepare_image(
                &small_anim,
                DEFAULT_RAW_CAP,
                DEFAULT_OUT_CAP,
                DEFAULT_LONG_EDGE
            ),
            PrepareOutcome::Unchanged {
                width: 64,
                height: 48,
                media_type: "image/gif",
            }
        );

        let large_anim = make_animated_gif(200, 100, 3);
        match prepare_image(&large_anim, DEFAULT_RAW_CAP, DEFAULT_OUT_CAP, 100) {
            PrepareOutcome::Prepared {
                orig_width,
                orig_height,
                prep_width,
                prep_height,
                media_type,
                bytes,
            } => {
                assert_eq!((orig_width, orig_height), (200, 100));
                assert_eq!((prep_width, prep_height), (100, 50));
                assert_eq!(media_type, "image/gif");

                let decoder = GifDecoder::new(Cursor::new(bytes)).expect("decode resized gif");
                assert_eq!(decoder.dimensions(), (100, 50));
                let frames: Vec<_> = decoder
                    .into_frames()
                    .collect_frames()
                    .expect("collect resized frames");
                assert_eq!(frames.len(), 3);
            }
            other => panic!("expected animated Prepared GIF, got {other:?}"),
        }
    }

    fn make_animated_gif_with_repeat(
        width: u32,
        height: u32,
        frame_count: usize,
        repeat: Option<Repeat>,
    ) -> Vec<u8> {
        let mut out = Vec::new();
        {
            let mut encoder = GifEncoder::new_with_speed(&mut out, 10);
            if let Some(r) = repeat {
                encoder.set_repeat(r).expect("set repeat");
            }
            for i in 0..frame_count {
                let color = Rgba([((i * 70) % 255) as u8, 120, 200, 255]);
                let buf = RgbaImage::from_pixel(width, height, color);
                encoder
                    .encode_frame(Frame::from_parts(
                        buf,
                        0,
                        0,
                        Delay::from_numer_denom_ms(100, 1),
                    ))
                    .expect("encode frame");
            }
        }
        out
    }

    #[test]
    fn animated_gif_preserves_play_once_infinite_and_finite_loop_counts() {
        // Play-once GIF (no NETSCAPE2.0 extension) must remain play-once after resize.
        let play_once = make_animated_gif_with_repeat(200, 100, 3, None);
        assert!(parse_gif_repeat(&play_once).is_none());
        match prepare_image(&play_once, DEFAULT_RAW_CAP, DEFAULT_OUT_CAP, 100) {
            PrepareOutcome::Prepared { bytes, .. } => {
                assert!(parse_gif_repeat(&bytes).is_none());
            }
            other => panic!("expected Prepared play-once GIF, got {other:?}"),
        }

        // Infinite repeat GIF stays infinite.
        let infinite = make_animated_gif_with_repeat(200, 100, 3, Some(Repeat::Infinite));
        assert!(matches!(
            parse_gif_repeat(&infinite),
            Some(Repeat::Infinite)
        ));
        match prepare_image(&infinite, DEFAULT_RAW_CAP, DEFAULT_OUT_CAP, 100) {
            PrepareOutcome::Prepared { bytes, .. } => {
                assert!(matches!(parse_gif_repeat(&bytes), Some(Repeat::Infinite)));
            }
            other => panic!("expected Prepared infinite GIF, got {other:?}"),
        }

        // Finite repeat count stays finite with the same count.
        let finite = make_animated_gif_with_repeat(200, 100, 3, Some(Repeat::Finite(4)));
        assert!(matches!(parse_gif_repeat(&finite), Some(Repeat::Finite(4))));
        match prepare_image(&finite, DEFAULT_RAW_CAP, DEFAULT_OUT_CAP, 100) {
            PrepareOutcome::Prepared { bytes, .. } => {
                assert!(matches!(parse_gif_repeat(&bytes), Some(Repeat::Finite(4))));
            }
            other => panic!("expected Prepared finite GIF, got {other:?}"),
        }
    }

    #[test]
    fn animated_gif_counts_retained_rgba_frames_against_allocation_budget() {
        // 85 frames of 1000x1000 = 85M pixels (< 200M pixel limit), but ~340 MiB RGBA (> 300 MiB allocation budget).
        // Pass max_long_edge=500 so prepare_image enters prepare_gif instead of pass-through Unchanged.
        let big_anim = make_animated_gif_with_repeat(1000, 1000, 85, None);
        assert!(matches!(
            prepare_image(&big_anim, DEFAULT_RAW_CAP, DEFAULT_OUT_CAP, 500),
            PrepareOutcome::Bomb(_)
        ));
    }

    #[test]
    fn rejects_decompression_bomb_and_oversized_raw_input() {
        // Craft a valid PNG signature + IHDR claiming 100_000 x 100_000 pixels.
        let mut bomb = make_solid_png(16, 16);
        let width_bytes = 100_000u32.to_be_bytes();
        let height_bytes = 100_000u32.to_be_bytes();
        bomb[16..20].copy_from_slice(&width_bytes);
        bomb[20..24].copy_from_slice(&height_bytes);
        // Fix IHDR CRC (bytes 12..29) so PngDecoder accepts the header and hits dimension limit.
        let crc = crc32(&bomb[12..29]).to_be_bytes();
        bomb[29..33].copy_from_slice(&crc);

        assert!(matches!(
            prepare_image(&bomb, DEFAULT_RAW_CAP, DEFAULT_OUT_CAP, DEFAULT_LONG_EDGE),
            PrepareOutcome::Bomb(_)
        ));
        assert!(matches!(
            PngDecoder::with_limits(Cursor::new(&bomb), strict_limits()),
            Err(ImageError::Limits(_))
        ));
        assert!(matches!(
            decode_static(&bomb, ImageFormat::Png),
            Err(PrepareOutcome::Bomb(_))
        ));

        let raw = make_solid_png(32, 32);
        assert_eq!(
            prepare_image(&raw, raw.len() - 1, DEFAULT_OUT_CAP, DEFAULT_LONG_EDGE),
            PrepareOutcome::TooLarge {
                actual_size: raw.len() as u64,
                limit_size: (raw.len() - 1) as u64,
                stage: TooLargeStage::Raw,
            }
        );

        let bmp = b"BM\x00\x00\x00\x00";
        assert_eq!(
            prepare_image(bmp, DEFAULT_RAW_CAP, DEFAULT_OUT_CAP, DEFAULT_LONG_EDGE),
            PrepareOutcome::Unsupported
        );
    }

    #[test]
    fn packet4_roundtrip_prepares_image() {
        let png = make_solid_png(400, 200);
        let frame_len = (REQUEST_HEADER_BYTES + png.len()) as u32;
        let mut req = Vec::new();
        req.extend_from_slice(&frame_len.to_be_bytes());
        req.extend_from_slice(&(DEFAULT_RAW_CAP as u32).to_be_bytes());
        req.extend_from_slice(&(DEFAULT_OUT_CAP as u32).to_be_bytes());
        req.extend_from_slice(&200u32.to_be_bytes());
        req.extend_from_slice(&png);

        let mut out = Vec::new();
        handle_request(&mut Cursor::new(req), &mut out).expect("handle request");

        let reply_len = u32::from_be_bytes([out[0], out[1], out[2], out[3]]) as usize;
        assert_eq!(reply_len + 4, out.len());
        assert_eq!(out[4], b'P');
        let orig_w = u32::from_be_bytes([out[5], out[6], out[7], out[8]]);
        let orig_h = u32::from_be_bytes([out[9], out[10], out[11], out[12]]);
        let prep_w = u32::from_be_bytes([out[13], out[14], out[15], out[16]]);
        let prep_h = u32::from_be_bytes([out[17], out[18], out[19], out[20]]);
        assert_eq!((orig_w, orig_h), (400, 200));
        assert_eq!((prep_w, prep_h), (200, 100));
    }

    #[test]
    fn progressive_jpeg_working_memory_enforces_300mib_budget_before_decode() {
        // Encode a small valid baseline JPEG, then switch its SOF0 (0xFF 0xC0) to SOF2
        // (progressive, 0xFF 0xC2) and bump dimensions to 6500x6500.
        // Output RGB is 6500*6500*3 = 126.75 MB (< 300 MiB), pixels = 42.25M (< 67M),
        // but zune-jpeg's progressive i16 coefficient + bitmask buffers add ~270 MB (> 300 MiB).
        let img = DynamicImage::ImageRgb8(RgbImage::from_pixel(16, 16, Rgb([10, 20, 30])));
        let mut jpeg = Vec::new();
        JpegEncoder::new_with_quality(&mut jpeg, 85)
            .encode_image(&img)
            .expect("encode base jpeg");

        let sof_pos = jpeg
            .windows(2)
            .position(|w| w == [0xFF, 0xC0])
            .expect("SOF0 marker");
        jpeg[sof_pos + 1] = 0xC2;
        jpeg[sof_pos + 5..sof_pos + 7].copy_from_slice(&6500u16.to_be_bytes());
        jpeg[sof_pos + 7..sof_pos + 9].copy_from_slice(&6500u16.to_be_bytes());

        assert!(matches!(
            prepare_image(&jpeg, DEFAULT_RAW_CAP, DEFAULT_OUT_CAP, DEFAULT_LONG_EDGE),
            PrepareOutcome::Bomb(_)
        ));
        assert!(matches!(
            decode_static(&jpeg, ImageFormat::Jpeg),
            Err(PrepareOutcome::Bomb(_))
        ));

        // 4000x3000 progressive 4:4:4 stays well within the 300 MiB working-memory budget.
        jpeg[sof_pos + 5..sof_pos + 7].copy_from_slice(&3000u16.to_be_bytes());
        jpeg[sof_pos + 7..sof_pos + 9].copy_from_slice(&4000u16.to_be_bytes());
        let output_4k = 4000u64 * 3000 * 3;
        assert!(
            validate_static_decode_budget(&jpeg, ImageFormat::Jpeg, 4000, 3000, output_4k).is_ok()
        );
    }

    #[test]
    fn animated_gif_working_and_compositor_budget_enforced_before_decode() {
        // Craft a 2-frame 16x16 GIF and patch its canvas and frame dimensions to 5500x5500.
        // Total animation pixels = 60.5M (< 200M) and single canvas = 121 MiB (< 300 MiB),
        // but retaining + compositor + active scratch buffers before decode exceed 300 MiB.
        let mut anim = make_animated_gif_with_repeat(16, 16, 2, None);
        anim[6..8].copy_from_slice(&5500u16.to_le_bytes());
        anim[8..10].copy_from_slice(&5500u16.to_le_bytes());

        assert!(matches!(
            prepare_image(&anim, DEFAULT_RAW_CAP, DEFAULT_OUT_CAP, DEFAULT_LONG_EDGE),
            PrepareOutcome::Bomb(_)
        ));
    }

    #[test]
    fn resize_and_orientation_budgets_enforced_before_decode_and_transform() {
        // A valid under-25 MiB 8192x8192 RGBA PNG passes decode-only admission (~256 MiB)
        // but Lanczos3 allocates a 196 MiB Rgba32FImage intermediate (peak > 450 MiB).
        let huge =
            DynamicImage::ImageRgba8(RgbaImage::from_pixel(8192, 8192, Rgba([1, 2, 3, 255])));
        let mut huge_png = Vec::new();
        PngEncoder::new_with_quality(
            &mut huge_png,
            CompressionType::Best,
            image::codecs::png::FilterType::Sub,
        )
        .write_image(huge.as_bytes(), 8192, 8192, ExtendedColorType::Rgba8)
        .expect("encode 8192x8192 rgba png");
        assert!(huge_png.len() < DEFAULT_RAW_CAP);
        assert!(matches!(
            prepare_image(
                &huge_png,
                DEFAULT_RAW_CAP,
                DEFAULT_OUT_CAP,
                DEFAULT_LONG_EDGE
            ),
            PrepareOutcome::Bomb(_)
        ));

        // Rotating a 7000x7000 RGBA image keeps source and rotated buffers live (~392 MB > 300 MiB).
        assert!(matches!(
            validate_transform_budget(
                1_000_000,
                7000,
                7000,
                7000 * 7000 * 4,
                Orientation::Rotate90,
                DEFAULT_LONG_EDGE,
                4,
            ),
            Err(PrepareOutcome::Bomb(_))
        ));

        // Single-frame 8192x8192 GIF uses the same resizer and is rejected before decode.
        let mut single_gif = make_animated_gif_with_repeat(16, 16, 1, None);
        single_gif[6..8].copy_from_slice(&8192u16.to_le_bytes());
        single_gif[8..10].copy_from_slice(&8192u16.to_le_bytes());
        assert!(matches!(
            prepare_image(
                &single_gif,
                DEFAULT_RAW_CAP,
                DEFAULT_OUT_CAP,
                DEFAULT_LONG_EDGE
            ),
            PrepareOutcome::Bomb(_)
        ));

        // A 5120x2880 Retina RGBA screenshot stays well inside the 300 MiB transform budget.
        assert!(
            validate_transform_budget(
                10 * 1024 * 1024,
                5120,
                2880,
                5120 * 2880 * 4,
                Orientation::NoTransforms,
                DEFAULT_LONG_EDGE,
                4,
            )
            .is_ok()
        );
    }

    #[test]
    fn gif_limited_writer_stops_buffering_past_output_cap() {
        let mut writer = LimitedWriter::new(16);
        assert!(writer.write_all(&[1u8; 10]).is_ok());
        assert_eq!(writer.buf.len(), 10);
        assert!(!writer.exceeded);

        let err = writer
            .write(&[2u8; 10])
            .expect_err("must stop once past limit");
        assert_eq!(err.kind(), io::ErrorKind::WriteZero);
        assert!(writer.exceeded);
        assert_eq!(writer.attempted, 20);
        assert_eq!(writer.buf.len(), 10);

        let anim = make_animated_gif_with_repeat(32, 32, 3, Some(Repeat::Infinite));
        assert!(matches!(
            prepare_image(&anim, DEFAULT_RAW_CAP, 16, 16),
            PrepareOutcome::TooLarge {
                stage: TooLargeStage::Prepared,
                limit_size: 16,
                ..
            }
        ));
    }

    fn crc32(data: &[u8]) -> u32 {
        let mut crc: u32 = 0xFFFF_FFFF;
        for &byte in data {
            crc ^= u32::from(byte);
            for _ in 0..8 {
                let mask = (crc & 1).wrapping_neg();
                crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
            }
        }
        !crc
    }
}
