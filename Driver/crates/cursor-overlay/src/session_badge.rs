// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Cua AI, Inc.

//! Renderer-owned Rick pill shown below an active agent cursor: a ring of six
//! dots and the label ("Rick · clicking Save") on a solid black capsule.
//!
//! The label is display metadata only. Cursor ownership continues to use the
//! private runtime key, so rendering it never weakens session isolation.

use crate::{
    badge_glyphs::{paint_badge_chip, BadgeChip, BadgeGlyph},
    theme::DISPLAY_SIZE,
    DeliveryModifier, TargetModifier,
};
use fontdue::layout::{CoordinateSystem, Layout, LayoutSettings, TextStyle};
use std::sync::{Once, OnceLock};
use tiny_skia::{Color, Paint, Path, PathBuilder, Pixmap, PixmapPaint, Rect, Stroke, Transform};

pub const MAX_SESSION_LABEL_CHARS: usize = 48;
pub const BADGE_MAX_WIDTH: f32 = 188.0;
pub const BADGE_HEIGHT: f32 = 28.0;
/// Where the pill's top-left corner sits from the cursor anchor, right and
/// down, scaled with the cursor artwork so it clears the arrow.
pub const BADGE_CURSOR_OFFSET: (f32, f32) = (DISPLAY_SIZE * 0.3, DISPLAY_SIZE * 0.4);
pub const BADGE_CHIP_SIZE: f32 = 18.0;
pub const BADGE_CHIP_GAP: f32 = 4.0;
pub const BADGE_CHIP_GROUP_GAP: f32 = 7.0;
/// Outer diameter of the six-dot Rick mark, and its gap to the label.
pub const BADGE_MARK_SIZE: f32 = 10.0;
pub const BADGE_MARK_GAP: f32 = 6.0;

const FONT_BYTES: &[u8] = include_bytes!("../assets/Inter.ttf");
const SYSTEM_FONT_PATH: &str = "/System/Library/Fonts/SFNS.ttf";
const FONT_SIZE: f32 = 11.5;
const HORIZONTAL_PADDING: f32 = 10.0;
const PILL_FILL: [u8; 3] = [11, 11, 12];
const MARK_DOTS: usize = 6;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct BadgeExtents {
    pub horizontal: f32,
    pub above: f32,
    pub below: f32,
}

#[derive(Debug, Clone, PartialEq)]
pub struct BadgeLabelLayout {
    pub text: String,
    pub origin: (f32, f32),
}

/// The six-dot Rick mark: `center` and `size` (outer diameter) in pixels,
/// turned by `angle` radians.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct BadgeMark {
    pub center: (f32, f32),
    pub size: f32,
    pub angle: f32,
}

#[derive(Debug, Clone, PartialEq)]
pub struct SessionBadgeLayout {
    pub rect: Rect,
    pub corner_radius: f32,
    pub mark: Option<BadgeMark>,
    pub label: Option<BadgeLabelLayout>,
    pub delivery_chip: Option<BadgeChip>,
    pub target_chip: Option<BadgeChip>,
    pub pill_alpha: f32,
    pub label_alpha: f32,
    pub chip_alpha: f32,
    pub scale: f32,
}

#[derive(Debug, Clone, Copy)]
pub struct SessionBadgeInput<'a> {
    pub label: Option<&'a str>,
    pub delivery: Option<DeliveryModifier>,
    pub target: Option<TargetModifier>,
    pub cursor: (f32, f32),
    pub backing_scale: f32,
    pub label_alpha: f32,
    pub chip_alpha: f32,
    pub clip: Option<(f32, f32)>,
    /// Turn of the Rick mark in radians; 0 keeps it still.
    pub mark_angle: f32,
}

pub const fn session_badge_extents() -> BadgeExtents {
    const GLOW_ALLOWANCE: f32 = 8.0;
    BadgeExtents {
        horizontal: BADGE_CURSOR_OFFSET.0 + BADGE_MAX_WIDTH + GLOW_ALLOWANCE,
        above: GLOW_ALLOWANCE,
        below: BADGE_CURSOR_OFFSET.1 + BADGE_HEIGHT + GLOW_ALLOWANCE,
    }
}

fn parse_font(bytes: &[u8]) -> Option<fontdue::Font> {
    fontdue::Font::from_bytes(
        bytes,
        fontdue::FontSettings {
            scale: 40.0,
            ..Default::default()
        },
    )
    .ok()
}

static SYSTEM_FONT: OnceLock<fontdue::Font> = OnceLock::new();

/// Parse the macOS system font off the render thread. It is large, so the
/// pill paints with the bundled font until this finishes, then switches once.
/// A font without the pill's symbols is ignored.
fn load_system_font_in_background() {
    if !cfg!(all(target_os = "macos", not(test))) {
        return;
    }
    let _ = std::thread::Builder::new()
        .name("rick-pill-font".into())
        .spawn(|| {
            let font = std::fs::read(SYSTEM_FONT_PATH)
                .ok()
                .and_then(|bytes| parse_font(&bytes))
                .filter(|font| {
                    ['⌘', '·', '…']
                        .iter()
                        .all(|c| font.lookup_glyph_index(*c) != 0)
                });
            if let Some(font) = font {
                let _ = SYSTEM_FONT.set(font);
            }
        });
}

fn font() -> Option<&'static fontdue::Font> {
    static BUNDLED: OnceLock<Option<fontdue::Font>> = OnceLock::new();
    static LOADING: Once = Once::new();
    if let Some(system) = SYSTEM_FONT.get() {
        return Some(system);
    }
    LOADING.call_once(load_system_font_in_background);
    BUNDLED.get_or_init(|| parse_font(FONT_BYTES)).as_ref()
}

#[derive(Debug, Clone, Copy)]
struct TextBounds {
    min_x: f32,
    min_y: f32,
    width: f32,
    height: f32,
}

fn text_layout(font: &fontdue::Font, text: &str, font_size: f32) -> Layout {
    let mut layout = Layout::new(CoordinateSystem::PositiveYDown);
    layout.reset(&LayoutSettings::default());
    layout.append(&[font], &TextStyle::new(text, font_size, 0));
    layout
}

fn text_bounds(layout: &Layout) -> Option<TextBounds> {
    let glyphs = layout.glyphs();
    if glyphs.is_empty() {
        return None;
    }
    let min_x = glyphs
        .iter()
        .map(|glyph| glyph.x)
        .fold(f32::INFINITY, f32::min);
    let max_x = glyphs
        .iter()
        .map(|glyph| glyph.x + glyph.width as f32)
        .fold(f32::NEG_INFINITY, f32::max);
    let min_y = glyphs
        .iter()
        .map(|glyph| glyph.y)
        .fold(f32::INFINITY, f32::min);
    let max_y = glyphs
        .iter()
        .map(|glyph| glyph.y + glyph.height as f32)
        .fold(f32::NEG_INFINITY, f32::max);
    Some(TextBounds {
        min_x,
        min_y,
        width: max_x - min_x,
        height: max_y - min_y,
    })
}

fn ellipsize_to_width(
    font: &fontdue::Font,
    label: &str,
    font_size: f32,
    max_width: f32,
) -> Option<(String, TextBounds)> {
    let layout = text_layout(font, label, font_size);
    let bounds = text_bounds(&layout)?;
    if bounds.width <= max_width {
        return Some((label.to_owned(), bounds));
    }

    let mut characters = label.chars().collect::<Vec<_>>();
    if characters.last() == Some(&'…') {
        characters.pop();
    }
    while !characters.is_empty() {
        characters.pop();
        let candidate = format!("{}…", characters.iter().collect::<String>());
        let layout = text_layout(font, &candidate, font_size);
        let bounds = text_bounds(&layout)?;
        if bounds.width <= max_width {
            return Some((candidate, bounds));
        }
    }
    let layout = text_layout(font, "…", font_size);
    text_bounds(&layout).map(|bounds| ("…".to_owned(), bounds))
}

/// Convert an untrusted public session label into compact display text.
///
/// Controls are removed, all whitespace runs collapse to one ASCII space,
/// and the visible value is bounded by Unicode scalar count. Runtime keys and
/// transport identifiers must never be passed to this function.
pub fn sanitize_session_label(input: &str) -> Option<String> {
    let mut normalized = String::new();
    let mut pending_space = false;
    for character in input.chars() {
        if character.is_control() {
            continue;
        }
        if character.is_whitespace() {
            pending_space = !normalized.is_empty();
            continue;
        }
        if pending_space {
            normalized.push(' ');
            pending_space = false;
        }
        normalized.push(character);
    }

    let normalized = normalized.trim();
    if normalized.is_empty() {
        return None;
    }
    let mut chars = normalized.chars();
    let mut result: String = chars.by_ref().take(MAX_SESSION_LABEL_CHARS).collect();
    if chars.next().is_some() {
        result.pop();
        result.push('…');
    }
    Some(result)
}

/// Height of a capital letter above the baseline at `font_size`.
fn cap_height(font: &fontdue::Font, font_size: f32) -> f32 {
    let metrics = font.metrics('H', font_size);
    metrics.height as f32 + metrics.ymin as f32
}

fn rounded_rect(rect: Rect, radius: f32) -> Option<Path> {
    const K: f32 = 0.552_284_8;
    let x = rect.x();
    let y = rect.y();
    let width = rect.width();
    let height = rect.height();
    let radius = radius.min(width * 0.5).min(height * 0.5).max(0.0);
    let mut builder = PathBuilder::new();
    builder.move_to(x + radius, y);
    builder.line_to(x + width - radius, y);
    builder.cubic_to(
        x + width - radius + radius * K,
        y,
        x + width,
        y + radius - radius * K,
        x + width,
        y + radius,
    );
    builder.line_to(x + width, y + height - radius);
    builder.cubic_to(
        x + width,
        y + height - radius + radius * K,
        x + width - radius + radius * K,
        y + height,
        x + width - radius,
        y + height,
    );
    builder.line_to(x + radius, y + height);
    builder.cubic_to(
        x + radius - radius * K,
        y + height,
        x,
        y + height - radius + radius * K,
        x,
        y + height - radius,
    );
    builder.line_to(x, y + radius);
    builder.cubic_to(
        x,
        y + radius - radius * K,
        x + radius - radius * K,
        y,
        x + radius,
        y,
    );
    builder.close();
    builder.finish()
}

/// The pill's top-left corner: south-east of the anchor, flipped to its west
/// or north side where that would run past the clip, then kept inside it.
fn badge_origin(
    cursor: (f32, f32),
    size: (f32, f32),
    scale: f32,
    clip: Option<(f32, f32)>,
) -> (f32, f32) {
    let margin = 2.0 * scale;
    let place = |anchor: f32, offset: f32, extent: f32, limit: Option<f32>| {
        let after = anchor + offset * scale;
        let Some(limit) = limit else { return after };
        let start = if after + extent + margin > limit {
            anchor - offset * scale - extent
        } else {
            after
        };
        start.clamp(margin, (limit - extent - margin).max(margin))
    };
    (
        place(cursor.0, BADGE_CURSOR_OFFSET.0, size.0, clip.map(|c| c.0)),
        place(cursor.1, BADGE_CURSOR_OFFSET.1, size.1, clip.map(|c| c.1)),
    )
}

pub fn session_badge_layout(input: SessionBadgeInput<'_>) -> Option<SessionBadgeLayout> {
    let font = font()?;
    let scale = input.backing_scale.max(1.0);
    let label_alpha = input.label_alpha.clamp(0.0, 1.0);
    let chip_alpha = input.chip_alpha.clamp(0.0, 1.0);
    let show_label = input.label.is_some() && label_alpha > 0.001;
    let delivery = (chip_alpha > 0.001).then_some(input.delivery).flatten();
    let target = (chip_alpha > 0.001).then_some(input.target).flatten();
    let chip_count = usize::from(delivery.is_some()) + usize::from(target.is_some());
    if !show_label && chip_count == 0 {
        return None;
    }

    let font_size = FONT_SIZE * scale;
    let chip_width = match chip_count {
        0 => 0.0,
        1 => BADGE_CHIP_SIZE,
        _ => BADGE_CHIP_SIZE * 2.0 + BADGE_CHIP_GAP,
    } * scale;
    let mark_extent = if show_label {
        (BADGE_MARK_SIZE + BADGE_MARK_GAP) * scale
    } else {
        0.0
    };
    let fixed_width = HORIZONTAL_PADDING * 2.0 * scale
        + mark_extent
        + chip_width
        + if show_label && chip_count > 0 {
            BADGE_CHIP_GROUP_GAP * scale
        } else {
            0.0
        };
    let max_text_width = (BADGE_MAX_WIDTH * scale - fixed_width).max(0.0);
    let label_data = if show_label {
        input
            .label
            .and_then(|label| ellipsize_to_width(font, label, font_size, max_text_width))
    } else {
        None
    };
    let text_width = label_data.as_ref().map_or(0.0, |(_, bounds)| bounds.width);
    let minimum_width = if show_label {
        55.0 * scale
    } else {
        fixed_width
    };
    let badge_width = (fixed_width + text_width)
        .min(BADGE_MAX_WIDTH * scale)
        .max(minimum_width);
    let badge_height = BADGE_HEIGHT * scale;
    let (x, y) = badge_origin(
        input.cursor,
        (badge_width, badge_height),
        scale,
        input.clip,
    );
    let rect = Rect::from_xywh(x, y, badge_width, badge_height)?;
    let corner_radius = badge_height * 0.5;

    // Centre the label and chips as one group, so a short label in a
    // minimum-width pill is not left-aligned.
    let group_gap = if label_data.is_some() && chip_count > 0 {
        BADGE_CHIP_GROUP_GAP * scale
    } else {
        0.0
    };
    let content_width = mark_extent + text_width + group_gap + chip_width;
    let mut cursor_x = x + ((badge_width - content_width) * 0.5).max(HORIZONTAL_PADDING * scale);
    let mark = label_data.is_some().then_some(BadgeMark {
        center: (
            cursor_x + BADGE_MARK_SIZE * scale * 0.5,
            y + badge_height * 0.5,
        ),
        size: BADGE_MARK_SIZE * scale,
        angle: input.mark_angle,
    });
    if mark.is_some() {
        cursor_x += mark_extent;
    }
    // Vertically, names centre the font's cap height so every name shares
    // one baseline. Labels without lowercase (key combos such as ⌘A, whose
    // symbols reach below the baseline) centre their own ink instead. Both
    // snap to whole device pixels so the glyph rounding cannot shift them.
    let baseline = y + badge_height * 0.5 + cap_height(font, font_size) * 0.5;
    let ascent = font
        .horizontal_line_metrics(font_size)
        .map_or(font_size * 0.8, |metrics| metrics.ascent);
    let label = label_data.map(|(text, bounds)| {
        let origin_y = if text.chars().any(char::is_lowercase) {
            baseline - ascent
        } else {
            y + (badge_height - bounds.height) * 0.5 - bounds.min_y
        };
        let origin = (cursor_x - bounds.min_x, origin_y.round());
        cursor_x += bounds.width + BADGE_CHIP_GROUP_GAP * scale;
        BadgeLabelLayout { text, origin }
    });
    let chip_y = y + (badge_height - BADGE_CHIP_SIZE * scale) * 0.5;
    let delivery_chip = delivery.and_then(|delivery| {
        let rect = Rect::from_xywh(
            cursor_x,
            chip_y,
            BADGE_CHIP_SIZE * scale,
            BADGE_CHIP_SIZE * scale,
        )?;
        cursor_x += (BADGE_CHIP_SIZE + BADGE_CHIP_GAP) * scale;
        Some(BadgeChip {
            glyph: BadgeGlyph::from(delivery),
            rect,
            filled: true,
        })
    });
    let target_chip = target.and_then(|target| {
        let rect = Rect::from_xywh(
            cursor_x,
            chip_y,
            BADGE_CHIP_SIZE * scale,
            BADGE_CHIP_SIZE * scale,
        )?;
        Some(BadgeChip {
            glyph: BadgeGlyph::from(target),
            rect,
            filled: false,
        })
    });

    Some(SessionBadgeLayout {
        rect,
        corner_radius,
        mark,
        label,
        delivery_chip,
        target_chip,
        pill_alpha: label_alpha.max(chip_alpha),
        label_alpha,
        chip_alpha,
        scale,
    })
}

fn solid(rgb: [u8; 3], alpha: f32) -> Paint<'static> {
    Paint {
        shader: tiny_skia::Shader::SolidColor(Color::from_rgba8(
            rgb[0],
            rgb[1],
            rgb[2],
            (alpha.clamp(0.0, 1.0) * 255.0).round() as u8,
        )),
        anti_alias: true,
        ..Default::default()
    }
}

fn paint_mark(pixmap: &mut Pixmap, mark: BadgeMark, opacity: f32) {
    let dot_radius = mark.size * 0.12;
    let ring_radius = mark.size * 0.5 - dot_radius;
    let paint = solid([255, 255, 255], 0.95 * opacity);
    for index in 0..MARK_DOTS {
        let angle = mark.angle + index as f32 * std::f32::consts::TAU / MARK_DOTS as f32;
        let (sin, cos) = angle.sin_cos();
        let Some(dot) = PathBuilder::from_circle(
            mark.center.0 + ring_radius * sin,
            mark.center.1 - ring_radius * cos,
            dot_radius,
        ) else {
            continue;
        };
        pixmap.fill_path(
            &dot,
            &paint,
            tiny_skia::FillRule::Winding,
            Transform::identity(),
            None,
        );
    }
}

/// Paint the badge below the cursor without rotating it with cursor heading.
pub fn paint_session_badge(pixmap: &mut Pixmap, layout: &SessionBadgeLayout, alpha_scale: f32) {
    let Some(font) = font() else {
        return;
    };
    let scale = layout.scale;
    let opacity = (alpha_scale * layout.pill_alpha).clamp(0.0, 1.0);
    if opacity <= 0.0 {
        return;
    }
    let Some(path) = rounded_rect(layout.rect, layout.corner_radius) else {
        return;
    };

    pixmap.fill_path(
        &path,
        &solid(PILL_FILL, 0.96 * opacity),
        tiny_skia::FillRule::Winding,
        Transform::identity(),
        None,
    );
    pixmap.stroke_path(
        &path,
        &solid([255, 255, 255], 0.9 * opacity),
        &Stroke {
            width: scale,
            ..Default::default()
        },
        Transform::identity(),
        None,
    );

    if let Some(mark) = layout.mark {
        paint_mark(
            pixmap,
            mark,
            (alpha_scale * layout.label_alpha).clamp(0.0, 1.0),
        );
    }
    if let Some(label) = &layout.label {
        let label_opacity = (alpha_scale * layout.label_alpha).clamp(0.0, 1.0);
        let text = text_layout(font, &label.text, FONT_SIZE * scale);
        for glyph in text.glyphs() {
            let (metrics, bitmap) = font.rasterize_config(glyph.key);
            if metrics.width == 0 || metrics.height == 0 {
                continue;
            }
            let Some(mut glyph_pixmap) = Pixmap::new(metrics.width as u32, metrics.height as u32)
            else {
                continue;
            };
            for (pixel, coverage) in glyph_pixmap
                .data_mut()
                .chunks_exact_mut(4)
                .zip(bitmap.iter().copied())
            {
                let alpha = ((coverage as f32) * label_opacity) as u8;
                pixel.copy_from_slice(&[alpha, alpha, alpha, alpha]);
            }
            pixmap.draw_pixmap(
                (label.origin.0 + glyph.x).round() as i32,
                (label.origin.1 + glyph.y).round() as i32,
                glyph_pixmap.as_ref(),
                &PixmapPaint::default(),
                Transform::identity(),
                None,
            );
        }
    }
    let chip_opacity = (alpha_scale * layout.chip_alpha).clamp(0.0, 1.0);
    if let Some(chip) = layout.delivery_chip {
        paint_badge_chip(pixmap, chip, chip_opacity);
    }
    if let Some(chip) = layout.target_chip {
        paint_badge_chip(pixmap, chip, chip_opacity);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sanitizes_public_labels() {
        assert_eq!(
            sanitize_session_label("  Research\n\t run \u{0007} "),
            Some("Research run".to_owned())
        );
        assert_eq!(sanitize_session_label("\n\t"), None);
        let long = sanitize_session_label(
            "abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz",
        )
        .unwrap();
        assert_eq!(long.chars().count(), MAX_SESSION_LABEL_CHARS);
        assert!(long.ends_with('…'));
    }

    fn rick_input(
        scale: f32,
        width: u32,
        height: u32,
        mark_angle: f32,
    ) -> SessionBadgeInput<'static> {
        SessionBadgeInput {
            label: Some("Rick · clicking Save"),
            delivery: None,
            target: None,
            cursor: (120.0 * scale, 60.0 * scale),
            backing_scale: scale,
            label_alpha: 1.0,
            chip_alpha: 0.0,
            clip: Some((width as f32, height as f32)),
            mark_angle,
        }
    }

    #[test]
    fn the_pill_is_solid_black_and_white_with_no_colour_and_zero_alpha_paints_nothing() {
        for scale in [1.0, 2.0] {
            let (width, height) = ((240.0 * scale) as u32, (160.0 * scale) as u32);
            let layout = session_badge_layout(rick_input(scale, width, height, 0.0)).unwrap();
            let mut shown = Pixmap::new(width, height).unwrap();
            let mut hidden = Pixmap::new(width, height).unwrap();
            paint_session_badge(&mut shown, &layout, 1.0);
            paint_session_badge(&mut hidden, &layout, 0.0);
            assert!(
                hidden.data().chunks_exact(4).all(|pixel| pixel[3] == 0),
                "{scale}x"
            );
            assert!(
                shown.data().chunks_exact(4).any(|pixel| pixel[3] > 0),
                "{scale}x"
            );
            for pixel in shown.data().chunks_exact(4) {
                let spread = pixel[..3].iter().max().unwrap() - pixel[..3].iter().min().unwrap();
                assert!(spread <= 1, "colour {pixel:?} at {scale}x");
            }
            // Just inside the capsule's left end: the solid black fill.
            let rect = layout.rect;
            let fill = shown
                .pixel(
                    (rect.x() + 3.0 * scale) as u32,
                    (rect.y() + rect.height() * 0.5) as u32,
                )
                .unwrap();
            assert!(
                fill.alpha() >= 240 && fill.red() <= 16,
                "{fill:?} at {scale}x"
            );
        }
    }

    #[test]
    fn the_pill_sits_south_east_of_the_cursor_and_flips_at_the_edges() {
        for scale in [1.0, 2.0] {
            let (width, height) = ((300.0 * scale) as u32, (200.0 * scale) as u32);
            let (clip_w, clip_h) = (width as f32, height as f32);
            let layout_at = |x: f32, y: f32| {
                let mut input = rick_input(scale, width, height, 0.0);
                input.cursor = (x * scale, y * scale);
                session_badge_layout(input).unwrap().rect
            };
            let (off_x, off_y) = (
                BADGE_CURSOR_OFFSET.0 * scale,
                BADGE_CURSOR_OFFSET.1 * scale,
            );

            let rect = layout_at(60.0, 40.0);
            assert_eq!((rect.x(), rect.y()), (60.0 * scale + off_x, 40.0 * scale + off_y));

            let right = layout_at(290.0, 40.0);
            assert!(right.right() <= 290.0 * scale - off_x, "{scale}x flips west");
            assert_eq!(right.y(), 40.0 * scale + off_y, "{scale}x keeps its row");

            let bottom = layout_at(60.0, 190.0);
            assert!(bottom.bottom() <= 190.0 * scale - off_y, "{scale}x flips north");
            assert_eq!(bottom.x(), 60.0 * scale + off_x, "{scale}x keeps its column");

            let corner = layout_at(299.0, 199.0);
            for rect in [right, bottom, corner] {
                assert!(rect.left() >= 0.0 && rect.top() >= 0.0, "{scale}x");
                assert!(rect.right() <= clip_w && rect.bottom() <= clip_h, "{scale}x");
            }
        }
    }

    #[test]
    fn the_mark_is_six_dots_that_turn_with_the_angle() {
        let scale = 2.0;
        let (width, height) = (480, 320);
        let paint_at = |angle: f32| {
            let layout = session_badge_layout(rick_input(scale, width, height, angle)).unwrap();
            let mut pixmap = Pixmap::new(width, height).unwrap();
            paint_session_badge(&mut pixmap, &layout, 1.0);
            (layout.mark.unwrap(), pixmap)
        };
        let (mark, still) = paint_at(0.0);
        let (_, turned) = paint_at(0.3);
        assert_ne!(still.data(), turned.data());
        // Six dots: a full sixth turn lands every dot on another's spot.
        let (_, sixth) = paint_at(std::f32::consts::TAU / MARK_DOTS as f32);
        let differing = still
            .data()
            .iter()
            .zip(sixth.data())
            .filter(|(a, b)| a.abs_diff(**b) > 3)
            .count();
        assert_eq!(differing, 0);
        assert_eq!(mark.size, BADGE_MARK_SIZE * scale);
    }

    #[test]
    fn modifier_only_badge_is_compact_and_keeps_delivery_before_target() {
        let layout = session_badge_layout(SessionBadgeInput {
            label: None,
            delivery: Some(DeliveryModifier::Background),
            target: Some(TargetModifier::Pixel),
            cursor: (120.0, 60.0),
            backing_scale: 1.0,
            label_alpha: 0.0,
            chip_alpha: 1.0,
            clip: None,
            mark_angle: 0.0,
        })
        .unwrap();
        assert!(layout.label.is_none());
        assert!(layout.rect.width() < 80.0);
        let delivery = layout.delivery_chip.unwrap();
        let target = layout.target_chip.unwrap();
        assert!(delivery.filled);
        assert!(!target.filled);
        assert!(delivery.rect.x() < target.rect.x());
    }

    #[test]
    fn the_mark_leads_at_the_padding_and_the_label_follows_it() {
        let layout = session_badge_layout(rick_input(1.0, 400, 300, 0.0)).unwrap();
        let mark = layout.mark.unwrap();
        let label = layout.label.unwrap();
        assert!(
            (mark.center.0 - mark.size * 0.5 - (layout.rect.x() + HORIZONTAL_PADDING)).abs() < 1.5
        );
        assert!(label.origin.0 >= mark.center.0 + mark.size * 0.5 + BADGE_MARK_GAP - 1.5);
        assert!((mark.center.1 - (layout.rect.y() + layout.rect.height() * 0.5)).abs() < 0.01);
    }

    #[test]
    fn a_pill_without_a_label_has_no_mark() {
        let mut input = rick_input(1.0, 400, 300, 0.0);
        input.label = None;
        input.delivery = Some(DeliveryModifier::Foreground);
        input.chip_alpha = 1.0;
        assert!(session_badge_layout(input).unwrap().mark.is_none());
    }

    /// Painted ink box of a badge label, `(left, top, right, bottom)` in
    /// device pixels, using the same rounding as `paint_session_badge`.
    fn label_ink(layout: &SessionBadgeLayout) -> (f32, f32, f32, f32) {
        let font = font().unwrap();
        let label = layout.label.as_ref().unwrap();
        let text = text_layout(font, &label.text, FONT_SIZE * layout.scale);
        let (mut l, mut t, mut r, mut b) = (f32::MAX, f32::MAX, f32::MIN, f32::MIN);
        for glyph in text.glyphs() {
            if glyph.width == 0 || glyph.height == 0 {
                continue;
            }
            let x = (label.origin.0 + glyph.x).round();
            let y = (label.origin.1 + glyph.y).round();
            l = l.min(x);
            t = t.min(y);
            r = r.max(x + glyph.width as f32);
            b = b.max(y + glyph.height as f32);
        }
        (l, t, r, b)
    }

    #[test]
    fn every_badge_kind_centres_its_content_at_every_scale() {
        // Labels whose ink spans exactly the cap height are vertically
        // centred; every label and chip group is horizontally centred.
        let cases: &[(&str, bool, bool)] = &[
            ("⌘A", false, true),
            ("⌘C", false, true),
            ("⇧⌘Z", false, true),
            ("⌃⌥⇧⌘K", false, true),
            ("CTRL+C", false, true),
            ("Ctrl+C", false, false),
            ("research", false, false),
            ("writer", false, false),
            ("foreground", true, false),
            ("⌘V", true, true),
            ("A very long public session label", false, false),
        ];
        for scale in [1.0f32, 2.0, 3.0] {
            for &(text, foreground, caps) in cases {
                let layout = session_badge_layout(SessionBadgeInput {
                    label: Some(text),
                    delivery: foreground.then_some(DeliveryModifier::Foreground),
                    target: None,
                    cursor: (400.0 * scale, 60.0 * scale),
                    backing_scale: scale,
                    label_alpha: 1.0,
                    chip_alpha: 1.0,
                    clip: None,
                    mark_angle: 0.0,
                })
                .unwrap();
                let rect = layout.rect;
                let (l, t, r, b) = label_ink(&layout);
                let right_edge = layout
                    .delivery_chip
                    .map_or(r, |chip| chip.rect.x() + chip.rect.width());
                let left = layout
                    .mark
                    .map_or(l, |mark| mark.center.0 - mark.size * 0.5);
                let left_gap = left - rect.x();
                let right_gap = rect.x() + rect.width() - right_edge;
                let tolerance = 1.0 * scale.max(1.0) + 0.01;
                assert!(
                    (left_gap - right_gap).abs() <= tolerance,
                    "{text} @{scale}x horizontal: left {left_gap} right {right_gap}"
                );
                if caps {
                    let top_gap = t - rect.y();
                    let bottom_gap = rect.y() + rect.height() - b;
                    assert!(
                        (top_gap - bottom_gap).abs() <= tolerance,
                        "{text} @{scale}x vertical: top {top_gap} bottom {bottom_gap}"
                    );
                }
                if let Some(chip) = layout.delivery_chip {
                    let chip_mid = chip.rect.y() + chip.rect.height() * 0.5;
                    assert!((chip_mid - (rect.y() + rect.height() * 0.5)).abs() < 0.01);
                }
            }
        }
    }

    #[test]
    fn labels_share_one_baseline() {
        for scale in [1.0f32, 2.0] {
            let origin_y = |text: &str| {
                session_badge_layout(SessionBadgeInput {
                    label: Some(text),
                    delivery: None,
                    target: None,
                    cursor: (200.0, 60.0),
                    backing_scale: scale,
                    label_alpha: 1.0,
                    chip_alpha: 0.0,
                    clip: None,
                    mark_angle: 0.0,
                })
                .unwrap()
                .label
                .unwrap()
                .origin
                .1
            };
            assert_eq!(origin_y("research"), origin_y("Typing"));
            assert_eq!(origin_y("research"), origin_y("writer"));
            assert_eq!(origin_y("research"), origin_y("Ctrl+C"));
        }
    }

    #[test]
    fn badge_font_has_the_mac_modifier_symbols() {
        let font = font().expect("badge font");
        for symbol in ['⌘', '⇧', '⌥', '⌃', '·', '…'] {
            assert_ne!(font.lookup_glyph_index(symbol), 0, "{symbol}");
        }
    }

    #[test]
    fn long_label_stays_inside_the_bounded_badge() {
        let layout = session_badge_layout(SessionBadgeInput {
            label: Some("A very long public session label"),
            delivery: Some(DeliveryModifier::Foreground),
            target: Some(TargetModifier::Desktop),
            cursor: (120.0, 60.0),
            backing_scale: 1.0,
            label_alpha: 1.0,
            chip_alpha: 1.0,
            clip: None,
            mark_angle: 0.0,
        })
        .unwrap();
        assert!(layout.rect.width() <= BADGE_MAX_WIDTH);
        assert!(layout.label.unwrap().text.ends_with('…'));
    }

    #[test]
    fn the_macos_system_font_parses_with_the_pill_symbols_when_installed() {
        let Ok(bytes) = std::fs::read(SYSTEM_FONT_PATH) else {
            return;
        };
        let font = parse_font(&bytes).expect("system font parses");
        for symbol in ['⌘', '⇧', '⌥', '⌃', '·', '…'] {
            assert_ne!(font.lookup_glyph_index(symbol), 0, "{symbol}");
        }
    }
}
