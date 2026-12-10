//! Bounded TrueType outline queries for Book Source content de-obfuscation.

use flutter_rust_bridge::frb;

use crate::font::{self, ParsedFont};

/// A font could not be loaded, or a glyph lookup used an invalid ID.
#[derive(Debug, PartialEq, Eq)]
pub enum FontError {
    /// A required table or record is missing, truncated, or invalid.
    InvalidFormat(String),
    /// The input or its decoded representation exceeded a work or memory limit.
    LimitExceeded(String),
    /// A requested glyph ID is outside the font's glyph array.
    OutOfRange(String),
}

/// An immutable parsed font. Its owner controls caching and disposal.
#[frb(opaque)]
pub struct FontQuery {
    font: ParsedFont,
}

/// Parses one TrueType font on the bridge worker and fingerprints its original bytes.
pub fn font_parse(bytes: Vec<u8>) -> Result<FontQuery, FontError> {
    Ok(FontQuery {
        font: ParsedFont::parse(&bytes)?,
    })
}

/// Replaces Unicode scalars by comparing the frozen source and target glyph signatures.
pub fn font_replace(
    text: String,
    error_font: &FontQuery,
    correct_font: &FontQuery,
    filter: bool,
) -> String {
    font::replace_font(&text, &error_font.font, &correct_font.font, filter)
}

impl FontQuery {
    /// Lowercase hexadecimal SHA-256 of the input bytes.
    #[frb(sync)]
    pub fn content_hash(&self) -> String {
        self.font.content_hash.clone()
    }

    /// Approximate resident bytes to charge to a font cache.
    #[frb(sync)]
    pub fn estimated_bytes(&self) -> i64 {
        self.font.estimated_bytes() as i64
    }

    /// Raw cmap entry, or zero when the code does not appear in the cmap.
    #[frb(sync)]
    pub fn get_glyf_id_by_unicode(&self, unicode: i32) -> i32 {
        self.font.glyf_id_by_unicode(unicode)
    }

    /// Signature of the mapped glyph, if the mapping refers to an existing outline.
    #[frb(sync)]
    pub fn get_glyf_by_unicode(&self, unicode: i32) -> Option<String> {
        self.font.glyf_by_unicode(unicode).map(str::to_owned)
    }

    /// Signature of an in-range glyph, or `None` when that glyph has no outline.
    #[frb(sync)]
    pub fn get_glyf_by_id(&self, glyf_id: i32) -> Result<Option<String>, FontError> {
        self.font
            .glyf_by_id(glyf_id)
            .map(|value| value.map(str::to_owned))
    }

    /// Reverse signature lookup; zero is the frozen miss sentinel.
    #[frb(sync)]
    pub fn get_unicode_by_glyf(&self, glyph: Option<String>) -> i32 {
        self.font.unicode_by_glyf(glyph.as_deref())
    }

    /// Whether replacement always preserves this code point.
    #[frb(sync)]
    pub fn is_blank_unicode(&self, unicode: i32) -> bool {
        font::is_blank_unicode(unicode)
    }
}
