use std::collections::HashMap;

use windows::core::w;
use windows::Win32::Foundation::HWND;
use windows::Win32::Graphics::Direct2D::Common::{
    D2D1_ALPHA_MODE_PREMULTIPLIED, D2D1_COLOR_F, D2D1_PIXEL_FORMAT, D2D_RECT_F, D2D_SIZE_U,
};
use windows_numerics::Vector2;
use windows::Win32::Graphics::Direct2D::{
    D2D1CreateFactory, ID2D1Factory, ID2D1HwndRenderTarget, ID2D1SolidColorBrush,
    D2D1_DRAW_TEXT_OPTIONS_CLIP, D2D1_FACTORY_TYPE_SINGLE_THREADED,
    D2D1_HWND_RENDER_TARGET_PROPERTIES, D2D1_PRESENT_OPTIONS_NONE, D2D1_RENDER_TARGET_PROPERTIES,
    D2D1_RENDER_TARGET_TYPE_DEFAULT, D2D1_RENDER_TARGET_USAGE_NONE, D2D1_ROUNDED_RECT,
};
use windows::Win32::Graphics::DirectWrite::{
    DWriteCreateFactory, IDWriteFactory, IDWriteTextFormat, IDWriteTextLayout,
    DWRITE_FACTORY_TYPE_SHARED, DWRITE_FONT_STRETCH_NORMAL, DWRITE_FONT_STYLE_NORMAL,
    DWRITE_FONT_WEIGHT_NORMAL, DWRITE_FONT_WEIGHT_SEMI_BOLD, DWRITE_MEASURING_MODE_NATURAL,
    DWRITE_PARAGRAPH_ALIGNMENT_CENTER, DWRITE_PARAGRAPH_ALIGNMENT_NEAR,
    DWRITE_TEXT_ALIGNMENT_CENTER, DWRITE_TEXT_ALIGNMENT_LEADING, DWRITE_WORD_WRAPPING_NO_WRAP,
    DWRITE_WORD_WRAPPING_WRAP,
};
use windows::Win32::Graphics::Dxgi::Common::DXGI_FORMAT_B8G8R8A8_UNORM;

/// LRU cache for `IDWriteTextLayout` lines to keep 100 MB+ file scrolling fast.
pub struct TextLayoutCache {
    capacity: usize,
    tick: u64,
    entries: HashMap<(usize, u32, bool, u64), (u64, IDWriteTextLayout)>,
}

impl TextLayoutCache {
    pub fn new(capacity: usize) -> Self {
        Self {
            capacity: capacity.max(64),
            tick: 0,
            entries: HashMap::new(),
        }
    }

    pub fn clear(&mut self) {
        self.entries.clear();
    }

    #[allow(clippy::too_many_arguments)]
    pub fn get_or_create(
        &mut self,
        factory: &IDWriteFactory,
        fmt: &IDWriteTextFormat,
        line_idx: usize,
        text: &str,
        max_w: f32,
        zoom_key: u32,
        wrap: bool,
        text_hash: u64,
    ) -> Result<IDWriteTextLayout, String> {
        self.tick = self.tick.wrapping_add(1);
        let key = (line_idx, zoom_key, wrap, text_hash);
        if let Some((last_used, layout)) = self.entries.get_mut(&key) {
            *last_used = self.tick;
            return Ok(layout.clone());
        }

        if self.entries.len() >= self.capacity {
            if let Some(oldest_key) = self
                .entries
                .iter()
                .min_by_key(|(_, (t, _))| *t)
                .map(|(k, _)| *k)
            {
                self.entries.remove(&oldest_key);
            }
        }

        let wide: Vec<u16> = text.encode_utf16().collect();
        let layout = unsafe { factory.CreateTextLayout(&wide, fmt, max_w.max(32.0), 10000.0) }
            .map_err(|e| format!("CreateTextLayout failed: {e}"))?;
        self.entries.insert(key, (self.tick, layout.clone()));
        Ok(layout)
    }
}

pub struct SharedGraphics {
    pub d2d_factory: ID2D1Factory,
    pub dwrite_factory: IDWriteFactory,
    pub text_ui: IDWriteTextFormat,
    pub text_ui_bold: IDWriteTextFormat,
    pub text_center: IDWriteTextFormat,
}

impl SharedGraphics {
    pub fn new() -> Result<Self, String> {
        let d2d_factory: ID2D1Factory =
            unsafe { D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, None) }
                .map_err(|e| format!("D2D1CreateFactory failed: {e}"))?;
        let dwrite_factory: IDWriteFactory =
            unsafe { DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED) }
                .map_err(|e| format!("DWriteCreateFactory failed: {e}"))?;

        let text_ui = create_text_format(
            &dwrite_factory,
            w!("Segoe UI Variable Text"),
            12.5,
            DWRITE_FONT_WEIGHT_NORMAL,
            DWRITE_TEXT_ALIGNMENT_LEADING,
            DWRITE_PARAGRAPH_ALIGNMENT_CENTER,
            false,
        )?;
        let text_ui_bold = create_text_format(
            &dwrite_factory,
            w!("Segoe UI Variable Text"),
            12.5,
            DWRITE_FONT_WEIGHT_SEMI_BOLD,
            DWRITE_TEXT_ALIGNMENT_LEADING,
            DWRITE_PARAGRAPH_ALIGNMENT_CENTER,
            false,
        )?;
        let text_center = create_text_format(
            &dwrite_factory,
            w!("Segoe UI Variable Text"),
            12.5,
            DWRITE_FONT_WEIGHT_NORMAL,
            DWRITE_TEXT_ALIGNMENT_CENTER,
            DWRITE_PARAGRAPH_ALIGNMENT_CENTER,
            false,
        )?;

        Ok(Self {
            d2d_factory,
            dwrite_factory,
            text_ui,
            text_ui_bold,
            text_center,
        })
    }

    pub fn create_mono_format(&self, font_size: f32, wrap: bool) -> Result<IDWriteTextFormat, String> {
        create_text_format(
            &self.dwrite_factory,
            w!("Cascadia Mono"),
            font_size,
            DWRITE_FONT_WEIGHT_NORMAL,
            DWRITE_TEXT_ALIGNMENT_LEADING,
            DWRITE_PARAGRAPH_ALIGNMENT_NEAR,
            wrap,
        )
    }
}

fn create_text_format(
    factory: &IDWriteFactory,
    family: windows::core::PCWSTR,
    size: f32,
    weight: windows::Win32::Graphics::DirectWrite::DWRITE_FONT_WEIGHT,
    align: windows::Win32::Graphics::DirectWrite::DWRITE_TEXT_ALIGNMENT,
    p_align: windows::Win32::Graphics::DirectWrite::DWRITE_PARAGRAPH_ALIGNMENT,
    wrap: bool,
) -> Result<IDWriteTextFormat, String> {
    let fmt = unsafe {
        factory.CreateTextFormat(
            family,
            None,
            weight,
            DWRITE_FONT_STYLE_NORMAL,
            DWRITE_FONT_STRETCH_NORMAL,
            size,
            w!("en-US"),
        )
    }
    .map_err(|e| format!("CreateTextFormat failed: {e}"))?;
    unsafe {
        let _ = fmt.SetTextAlignment(align);
        let _ = fmt.SetParagraphAlignment(p_align);
        let _ = fmt.SetWordWrapping(if wrap {
            DWRITE_WORD_WRAPPING_WRAP
        } else {
            DWRITE_WORD_WRAPPING_NO_WRAP
        });
    }
    Ok(fmt)
}

pub struct WindowRenderTarget {
    pub rt: ID2D1HwndRenderTarget,
    brush: ID2D1SolidColorBrush,
}

impl WindowRenderTarget {
    pub fn new(
        graphics: &SharedGraphics,
        hwnd: HWND,
        width_px: u32,
        height_px: u32,
        dpi: u32,
    ) -> Result<Self, String> {
        let rt_props = D2D1_RENDER_TARGET_PROPERTIES {
            r#type: D2D1_RENDER_TARGET_TYPE_DEFAULT,
            pixelFormat: D2D1_PIXEL_FORMAT {
                format: DXGI_FORMAT_B8G8R8A8_UNORM,
                alphaMode: D2D1_ALPHA_MODE_PREMULTIPLIED,
            },
            dpiX: dpi as f32,
            dpiY: dpi as f32,
            usage: D2D1_RENDER_TARGET_USAGE_NONE,
            ..Default::default()
        };
        let hwnd_props = D2D1_HWND_RENDER_TARGET_PROPERTIES {
            hwnd,
            pixelSize: D2D_SIZE_U {
                width: width_px.max(1),
                height: height_px.max(1),
            },
            presentOptions: D2D1_PRESENT_OPTIONS_NONE,
        };
        let rt = unsafe { graphics.d2d_factory.CreateHwndRenderTarget(&rt_props, &hwnd_props) }
            .map_err(|e| format!("CreateHwndRenderTarget failed: {e}"))?;
        let brush = unsafe {
            rt.CreateSolidColorBrush(
                &D2D1_COLOR_F {
                    r: 1.0,
                    g: 1.0,
                    b: 1.0,
                    a: 1.0,
                },
                None,
            )
        }
        .map_err(|e| format!("CreateSolidColorBrush failed: {e}"))?;
        Ok(Self { rt, brush })
    }

    pub fn resize(&self, width_px: u32, height_px: u32, dpi: u32) {
        unsafe {
            self.rt.SetDpi(dpi as f32, dpi as f32);
            let _ = self.rt.Resize(&D2D_SIZE_U {
                width: width_px.max(1),
                height: height_px.max(1),
            });
        }
    }

    pub fn fill_rect(&self, rect: D2D_RECT_F, color: D2D1_COLOR_F) {
        unsafe {
            self.brush.SetColor(&color);
            self.rt.FillRectangle(&rect, &self.brush);
        }
    }

    pub fn fill_rounded_rect(&self, rect: D2D_RECT_F, radius: f32, color: D2D1_COLOR_F) {
        let rr = D2D1_ROUNDED_RECT {
            rect,
            radiusX: radius,
            radiusY: radius,
        };
        unsafe {
            self.brush.SetColor(&color);
            self.rt.FillRoundedRectangle(&rr, &self.brush);
        }
    }

    pub fn draw_rounded_rect(&self, rect: D2D_RECT_F, radius: f32, color: D2D1_COLOR_F, stroke: f32) {
        let rr = D2D1_ROUNDED_RECT {
            rect,
            radiusX: radius,
            radiusY: radius,
        };
        unsafe {
            self.brush.SetColor(&color);
            self.rt.DrawRoundedRectangle(&rr, &self.brush, stroke, None);
        }
    }

    pub fn draw_line(&self, p0: Vector2, p1: Vector2, color: D2D1_COLOR_F, stroke: f32) {
        unsafe {
            self.brush.SetColor(&color);
            self.rt.DrawLine(p0, p1, &self.brush, stroke, None);
        }
    }

    pub fn draw_text(
        &self,
        text: &str,
        rect: D2D_RECT_F,
        fmt: &IDWriteTextFormat,
        color: D2D1_COLOR_F,
    ) {
        let wide: Vec<u16> = text.encode_utf16().collect();
        unsafe {
            self.brush.SetColor(&color);
            self.rt.DrawText(
                &wide,
                fmt,
                &rect,
                &self.brush,
                D2D1_DRAW_TEXT_OPTIONS_CLIP,
                DWRITE_MEASURING_MODE_NATURAL,
            );
        }
    }

    pub fn draw_layout(&self, origin: Vector2, layout: &IDWriteTextLayout, color: D2D1_COLOR_F) {
        unsafe {
            self.brush.SetColor(&color);
            self.rt.DrawTextLayout(origin, layout, &self.brush, D2D1_DRAW_TEXT_OPTIONS_CLIP);
        }
    }
}
