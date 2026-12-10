//! The frozen QueryTTF comparison uses serialized `glyf` records, not rendered outlines.

use crate::api::font::FontError;
use sha2::{Digest, Sha256};
use std::{collections::HashMap, fmt::Write, mem::size_of, sync::Arc};

type FontResult<T> = Result<T, FontError>;

const MAX_INPUT: usize = 8 * 1024 * 1024;
const MAX_CMAP_WRITES: usize = 1 << 20;
const MAX_GLYPH_POINTS: usize = 1 << 14;
const MAX_POINTS: usize = 1 << 20;
const MAX_GLYPH_COMPONENTS: usize = 256;
const MAX_COMPONENTS: usize = 1 << 15;
const MAX_SIGNATURE_BYTES: usize = 12 * 1024 * 1024;

fn invalid(message: &str) -> FontError {
    FontError::InvalidFormat(message.into())
}

fn limit(message: &str) -> FontError {
    FontError::LimitExceeded(message.into())
}

fn charge(remaining: &mut usize, amount: usize, what: &str) -> FontResult<()> {
    *remaining = remaining.checked_sub(amount).ok_or_else(|| limit(what))?;
    Ok(())
}

struct Reader<'a> {
    bytes: &'a [u8],
    what: &'static str,
}

impl<'a> Reader<'a> {
    fn new(bytes: &'a [u8], what: &'static str) -> Self {
        Self { bytes, what }
    }

    fn take(&mut self, count: usize) -> FontResult<&'a [u8]> {
        let (value, rest) = self
            .bytes
            .split_at_checked(count)
            .ok_or_else(|| invalid(self.what))?;
        self.bytes = rest;
        Ok(value)
    }

    fn array<const N: usize>(&mut self) -> FontResult<[u8; N]> {
        self.take(N)?.try_into().map_err(|_| invalid(self.what))
    }

    fn u8(&mut self) -> FontResult<u8> {
        Ok(u8::from_be_bytes(self.array()?))
    }
    fn i8(&mut self) -> FontResult<i8> {
        Ok(i8::from_be_bytes(self.array()?))
    }
    fn u16(&mut self) -> FontResult<u16> {
        Ok(u16::from_be_bytes(self.array()?))
    }
    fn i16(&mut self) -> FontResult<i16> {
        Ok(i16::from_be_bytes(self.array()?))
    }
    fn i32(&mut self) -> FontResult<i32> {
        Ok(i32::from_be_bytes(self.array()?))
    }

    fn nonnegative_offset(&mut self) -> FontResult<usize> {
        usize::try_from(self.i32()?).map_err(|_| invalid(self.what))
    }
}

struct Tables<'a> {
    name: &'a [u8],
    head: &'a [u8],
    cmap: &'a [u8],
    loca: &'a [u8],
    maxp: &'a [u8],
    glyf: &'a [u8],
}

impl<'a> Tables<'a> {
    fn parse(bytes: &'a [u8]) -> FontResult<Self> {
        let mut directory = Reader::new(bytes, "sfnt directory");
        directory.take(4)?; // Version is read, not checked, by QueryTTF.
        let count = directory.u16()?;
        directory.take(6)?;
        let (mut name, mut head, mut cmap, mut loca, mut maxp, mut glyf) =
            (None, None, None, None, None, None);
        for _ in 0..count {
            let tag: [u8; 4] = directory.array()?;
            directory.take(4)?; // Checksum is not part of the comparison.
            let slot = match &tag {
                b"name" => &mut name,
                b"head" => &mut head,
                b"cmap" => &mut cmap,
                b"loca" => &mut loca,
                b"maxp" => &mut maxp,
                b"glyf" => &mut glyf,
                _ => {
                    // QueryTTF.java never dereferences other SFNT tables.
                    directory.take(8)?;
                    continue;
                }
            };
            let offset = directory.nonnegative_offset()?;
            let length = directory.nonnegative_offset()?;
            let end = offset
                .checked_add(length)
                .ok_or_else(|| invalid("sfnt table range"))?;
            let table = bytes
                .get(offset..end)
                .ok_or_else(|| invalid("sfnt table range"))?;
            *slot = Some(table); // The last directory record with this tag wins.
        }
        Ok(Self {
            name: name.ok_or_else(|| invalid("missing name table"))?,
            head: head.ok_or_else(|| invalid("missing head table"))?,
            cmap: cmap.ok_or_else(|| invalid("missing cmap table"))?,
            loca: loca.ok_or_else(|| invalid("missing loca table"))?,
            maxp: maxp.ok_or_else(|| invalid("missing maxp table"))?,
            glyf: glyf.ok_or_else(|| invalid("missing glyf table"))?,
        })
    }
}

pub(crate) struct ParsedFont {
    pub(crate) content_hash: String,
    glyphs: Vec<Option<Arc<str>>>,
    glyph_ids: HashMap<i32, i32>,
    reverse: HashMap<Arc<str>, i32>,
    signature_bytes: usize,
}

impl ParsedFont {
    pub(crate) fn parse(bytes: &[u8]) -> FontResult<Self> {
        if bytes.len() > MAX_INPUT {
            return Err(limit("font input bytes"));
        }
        let tables = Tables::parse(bytes)?;
        let mut name = Reader::new(tables.name, "name records");
        name.take(2)?;
        let count = usize::from(name.u16()?);
        name.take(2)?; // The frozen reader never dereferences the string offsets.
        name.take(count * 12)?;

        let mut head = Reader::new(tables.head, "head table");
        head.take(50)?;
        let short_loca = head.i16()? == 0;
        head.take(2)?;
        let mut maxp = Reader::new(tables.maxp, "maxp table");
        maxp.take(4)?;
        let glyph_count = usize::from(maxp.u16()?);
        maxp.take(2)?;
        let max_contours = i32::from(maxp.u16()?);
        maxp.take(22)?;

        let glyph_ids = read_cmap(tables.cmap)?;
        let mut loca = Reader::new(tables.loca, "loca table");
        let offset_size = if short_loca { 2 } else { 4 };
        let offsets = loca.bytes.len() / offset_size;
        if offsets <= glyph_count {
            return Err(invalid("loca has fewer than numGlyphs + 1 offsets"));
        }
        let read_offset = |loca: &mut Reader<'_>| {
            if short_loca {
                Ok(usize::from(loca.u16()?) * 2)
            } else {
                loca.nonnegative_offset()
            }
        };
        let mut start = read_offset(&mut loca)?;
        if start > tables.glyf.len() {
            return Err(invalid("loca offset outside glyf table"));
        }
        let mut glyphs = Vec::with_capacity(glyph_count);
        let mut budget = GlyphBudget::new();
        for _ in 0..glyph_count {
            let end = read_offset(&mut loca)?;
            let record = tables
                .glyf
                .get(start..end)
                .ok_or_else(|| invalid("loca glyph range"))?;
            let signature = read_glyph(record, max_contours, &mut budget)?;
            if let Some(signature) = signature {
                charge(
                    &mut budget.signature_bytes,
                    signature.len(),
                    "glyph signature bytes",
                )?;
                glyphs.push(Some(Arc::<str>::from(signature)));
            } else {
                glyphs.push(None);
            }
            start = end;
        }

        // Pick the largest code for each ID before hashing its signature, so many
        // cmap aliases of one glyph do not multiply the work of indexing its outline.
        let mut codes_by_id = vec![None; glyph_count];
        for (&unicode, &id) in &glyph_ids {
            if let Some(code) = usize::try_from(id)
                .ok()
                .and_then(|id| codes_by_id.get_mut(id))
            {
                *code = Some(code.map_or(unicode, |old: i32| old.max(unicode)));
            }
        }
        // Equal signatures likewise select the largest mapped Unicode. The frozen
        // reverse map instead lets Java HashMap encounter order decide collisions.
        let mut reverse = HashMap::new();
        for (signature, code) in glyphs.iter().zip(codes_by_id) {
            if let (Some(signature), Some(unicode)) = (signature, code) {
                reverse
                    .entry(Arc::clone(signature))
                    .and_modify(|old: &mut i32| *old = (*old).max(unicode))
                    .or_insert(unicode);
            }
        }
        Ok(Self {
            content_hash: Sha256::digest(bytes)
                .iter()
                .map(|byte| format!("{byte:02x}"))
                .collect(),
            glyphs,
            glyph_ids,
            reverse,
            signature_bytes: MAX_SIGNATURE_BYTES - budget.signature_bytes,
        })
    }

    pub(crate) fn estimated_bytes(&self) -> usize {
        // Include the stored strings only once; map/Arc allocations include an overhead estimate.
        size_of::<Self>()
            + self.content_hash.capacity()
            + self.signature_bytes
            + self.glyphs.capacity() * (size_of::<Option<Arc<str>>>() + 3 * size_of::<usize>())
            + self.glyph_ids.capacity() * (size_of::<(i32, i32)>() + 1) * 2
            + self.reverse.capacity() * (size_of::<(Arc<str>, i32)>() + 1) * 2
    }

    pub(crate) fn glyf_id_by_unicode(&self, unicode: i32) -> i32 {
        self.glyph_ids.get(&unicode).copied().unwrap_or_default()
    }

    pub(crate) fn glyf_by_unicode(&self, unicode: i32) -> Option<&str> {
        let id = usize::try_from(*self.glyph_ids.get(&unicode)?).ok()?;
        self.glyphs.get(id)?.as_deref()
    }

    pub(crate) fn glyf_by_id(&self, glyph_id: i32) -> FontResult<Option<&str>> {
        usize::try_from(glyph_id)
            .ok()
            .and_then(|id| self.glyphs.get(id))
            .map(Option::as_deref)
            .ok_or_else(|| FontError::OutOfRange(format!("glyph ID {glyph_id}")))
    }

    pub(crate) fn unicode_by_glyf(&self, glyph: Option<&str>) -> i32 {
        glyph
            .and_then(|signature| self.reverse.get(signature))
            .copied()
            .unwrap_or_default()
    }
}

fn read_cmap(bytes: &[u8]) -> FontResult<HashMap<i32, i32>> {
    let mut directory = Reader::new(bytes, "cmap directory");
    directory.take(2)?;
    let count = usize::from(directory.u16()?);
    let mut records = Reader::new(directory.take(count * 8)?, "cmap records");
    let mut visited = std::collections::HashSet::new();
    let mut remaining = MAX_CMAP_WRITES;
    let mut ids = HashMap::new();
    for _ in 0..count {
        records.take(4)?; // The frozen reader does not rank platform/encoding pairs.
        let offset = records.nonnegative_offset()?;
        if !visited.insert(offset) {
            continue;
        }
        let subtable = bytes
            .get(offset..)
            .ok_or_else(|| invalid("cmap subtable offset"))?;
        let mut reader = Reader::new(subtable, "cmap subtable header");
        let format = reader.u16()?;
        let length = usize::from(reader.u16()?);
        reader.take(2)?;
        match format {
            0 | 4 => {
                let payload = subtable
                    .get(6..length)
                    .ok_or_else(|| invalid("cmap subtable length"))?;
                if format == 0 {
                    charge(&mut remaining, payload.len(), "cmap expansion")?;
                    for (code, &id) in (0i32..).zip(payload) {
                        if id != 0 {
                            ids.insert(code, i32::from(id));
                        }
                    }
                } else {
                    read_cmap4(payload, &mut ids, &mut remaining)?;
                }
            }
            6 => {
                // Format 6 is bounded by the cmap table and entryCount; Java ignores length here.
                let first = u32::from(reader.u16()?);
                let count = u32::from(reader.u16()?);
                charge(&mut remaining, count as usize, "cmap expansion")?;
                for index in 0..count {
                    ids.insert((first + index) as i32, i32::from(reader.u16()?));
                }
            }
            _ => {} // Unhandled formats have no effect after the common six-byte read.
        }
    }
    Ok(ids)
}

fn read_cmap4(
    payload: &[u8],
    ids: &mut HashMap<i32, i32>,
    remaining: &mut usize,
) -> FontResult<()> {
    let mut reader = Reader::new(payload, "cmap format 4");
    let count = usize::from(reader.u16()? / 2);
    let column_bytes = count * 2;
    reader.take(6)?;
    let mut ends = Reader::new(reader.take(column_bytes)?, "cmap format 4 end codes");
    reader.take(2)?;
    let mut starts = Reader::new(reader.take(column_bytes)?, "cmap format 4 start codes");
    let mut deltas = Reader::new(reader.take(column_bytes)?, "cmap format 4 deltas");
    let mut offsets = Reader::new(reader.take(column_bytes)?, "cmap format 4 range offsets");
    let array = reader.bytes;
    let glyphs = array.len() / 2;
    for segment in 0..count {
        let start = i32::from(starts.u16()?);
        let end = i32::from(ends.u16()?);
        let delta = i32::from(deltas.i16()?);
        let offset = i32::from(offsets.u16()?);
        if start > end {
            charge(remaining, 1, "cmap expansion")?;
            continue;
        }
        charge(remaining, (end - start + 1) as usize, "cmap expansion")?;
        for code in start..=end {
            let id = if offset == 0 {
                (code + delta) & 0xffff
            } else {
                // All terms fit comfortably in i32 (u16 fields and <= 32767 segments).
                let index = offset / 2 + code - start + segment as i32 - count as i32;
                let index = usize::try_from(index)
                    .map_err(|_| invalid("negative cmap glyph array index"))?;
                if index >= glyphs {
                    continue;
                }
                let mut entry = Reader::new(
                    array
                        .get(index * 2..)
                        .ok_or_else(|| invalid("cmap glyph array"))?,
                    "cmap glyph array",
                );
                let id = i32::from(entry.u16()?) + delta;
                if id < 0 {
                    return Err(invalid("negative cmap glyph ID"));
                }
                id
            };
            if id != 0 {
                ids.insert(code, id);
            }
        }
    }
    Ok(())
}

struct GlyphBudget {
    points: usize,
    components: usize,
    signature_bytes: usize,
}

impl GlyphBudget {
    fn new() -> Self {
        Self {
            points: MAX_POINTS,
            components: MAX_COMPONENTS,
            signature_bytes: MAX_SIGNATURE_BYTES,
        }
    }
}

fn read_glyph(
    record: &[u8],
    max_contours: i32,
    budget: &mut GlyphBudget,
) -> FontResult<Option<String>> {
    if record.is_empty() {
        return Ok(None);
    }
    let mut reader = Reader::new(record, "glyph record");
    let contours = i32::from(reader.i16()?);
    if contours > max_contours {
        return Ok(None);
    }
    reader.take(8)?;
    if contours == 0 {
        return Ok(None);
    }
    let signature = if contours > 0 {
        read_simple(&mut reader, contours as usize, budget)?
    } else {
        read_compound(&mut reader, budget)?
    };
    Ok(Some(signature))
}

fn read_simple(
    reader: &mut Reader<'_>,
    contours: usize,
    budget: &mut GlyphBudget,
) -> FontResult<String> {
    let endpoint_bytes = contours
        .checked_sub(1)
        .ok_or_else(|| invalid("simple glyph contours"))?
        * 2;
    reader.take(endpoint_bytes)?;
    let point_count = usize::from(reader.u16()?) + 1;
    let instructions = usize::from(reader.u16()?);
    reader.take(instructions)?;
    if point_count > MAX_GLYPH_POINTS {
        return Err(limit("points per glyph"));
    }
    charge(&mut budget.points, point_count, "total glyph points")?;
    let mut flags = Vec::with_capacity(point_count);
    while flags.len() < point_count {
        let flag = reader.u8()?;
        let repeats = if flag & 8 == 0 {
            1
        } else {
            usize::from(reader.u8()?) + 1
        };
        let new_len = flags.len() + repeats;
        if new_len > point_count {
            return Err(invalid("glyph flag repeat exceeds point count"));
        }
        flags.resize(new_len, flag);
    }
    let xs: Vec<_> = flags
        .iter()
        .map(|&flag| read_delta(reader, flag, 0x02, 0x10))
        .collect::<FontResult<_>>()?;
    let mut signature = String::new();
    for (flag, x) in flags.into_iter().zip(xs) {
        let y = read_delta(reader, flag, 0x04, 0x20)?;
        if !signature.is_empty() {
            signature.push('|');
        }
        write!(signature, "{x},{y}").map_err(|_| invalid("simple glyph signature"))?;
    }
    Ok(signature)
}

fn read_delta(
    reader: &mut Reader<'_>,
    flag: u8,
    byte_bit: u8,
    same_or_positive_bit: u8,
) -> FontResult<i16> {
    if flag & byte_bit != 0 {
        let value = i16::from(reader.u8()?);
        Ok(if flag & same_or_positive_bit != 0 {
            value
        } else {
            -value
        })
    } else if flag & same_or_positive_bit != 0 {
        Ok(0)
    } else {
        reader.i16()
    }
}

fn read_compound(reader: &mut Reader<'_>, budget: &mut GlyphBudget) -> FontResult<String> {
    let mut signature = String::from("[");
    let mut remaining = MAX_GLYPH_COMPONENTS;
    loop {
        charge(&mut remaining, 1, "components per glyph")?;
        charge(&mut budget.components, 1, "total glyph components")?;
        let flags = reader.u16()?;
        let glyph = reader.u16()?;
        let (a, b) = match flags & 3 {
            0 => (i32::from(reader.u8()?), i32::from(reader.u8()?)),
            1 => (i32::from(reader.u16()?), i32::from(reader.u16()?)),
            2 => (i32::from(reader.i8()?), i32::from(reader.i8()?)),
            _ => (i32::from(reader.i16()?), i32::from(reader.i16()?)),
        };
        let (x, m01, m10, y) = match flags & 0xc8 {
            0x08 => {
                let scale = reader.u16()?;
                (scale, 0, 0, scale)
            }
            0x40 => (reader.u16()?, 0, 0, reader.u16()?),
            0x80 => (reader.u16()?, reader.u16()?, reader.u16()?, reader.u16()?),
            _ => (0, 0, 0, 0),
        };
        write!(signature, "{{flags:{flags},glyphIndex:{glyph},arg1:{a},arg2:{b},xScale:{},scale01:{},scale10:{},yScale:{}}}",
            java_scale(x), java_scale(m01), java_scale(m10), java_scale(y))
            .map_err(|_| invalid("compound glyph signature"))?;
        if flags & 0x20 == 0 {
            break;
        }
        signature.push(',');
    }
    signature.push(']');
    Ok(signature)
}

fn java_scale(word: u16) -> String {
    let value = f32::from(word) / 16384.0;
    // Java switches to scientific notation below 0.001 and breaks decimal
    // ties toward even. Rust's shortest display gives the digit count, but
    // rounds shortest ties upward. Explicit precision rounds ties to even.
    let fractional_digits = |decimal: &str| {
        decimal
            .split_once('.')
            .map_or(1, |(_, fraction)| fraction.len())
    };
    if (1..=16).contains(&word) {
        let shortest = format!("{value:E}");
        let mantissa = shortest
            .split_once('E')
            .map_or(shortest.as_str(), |(mantissa, _)| mantissa);
        let precision = fractional_digits(mantissa);
        format!("{value:.precision$E}")
    } else {
        let precision = fractional_digits(&value.to_string());
        format!("{value:.precision$}")
    }
}

pub(crate) fn is_blank_unicode(unicode: i32) -> bool {
    matches!(
        unicode,
        0x0009
            | 0x0020
            | 0x00a0
            | 0x2002
            | 0x2003
            | 0x2007
            | 0x200a
            | 0x200b
            | 0x200c
            | 0x200d
            | 0x202f
            | 0x205f
    )
}

pub(crate) fn replace_font(
    text: &str,
    error: &ParsedFont,
    correct: &ParsedFont,
    filter: bool,
) -> String {
    let mut output = String::with_capacity(text.len());
    let mut replacements_by_id = HashMap::new();
    for character in text.chars() {
        let code = character as i32;
        if is_blank_unicode(code) {
            output.push(character);
            continue;
        }
        let id = error.glyf_id_by_unicode(code);
        let glyph = if id == 0 {
            None
        } else {
            usize::try_from(id)
                .ok()
                .and_then(|id| error.glyphs.get(id))
                .and_then(Option::as_deref)
        };
        let Some(signature) = glyph else {
            if !filter {
                output.push(character);
            }
            continue;
        };
        // Hash each used outline at most once, even in a long and repetitive chapter.
        let replacement = replacements_by_id.entry(id).or_insert_with(|| {
            let code = correct.unicode_by_glyf(Some(signature));
            if code == 0 {
                None
            } else {
                char::from_u32(code as u32)
            }
        });
        output.push(replacement.unwrap_or(character));
    }
    output
}

#[cfg(test)]
mod tests {
    use super::*;

    fn words(values: &[u16]) -> Vec<u8> {
        values.iter().flat_map(|n| n.to_be_bytes()).collect()
    }

    fn sfnt(tables: &[(&[u8; 4], Vec<u8>)]) -> Vec<u8> {
        let mut dir = words(&[1, 0, tables.len() as u16, 0, 0, 0]);
        let mut payload = Vec::new();
        for (tag, data) in tables {
            let offset = 12 + 16 * tables.len() + payload.len();
            dir.extend_from_slice(*tag);
            dir.extend_from_slice(&[0; 4]);
            dir.extend_from_slice(&(offset as u32).to_be_bytes());
            dir.extend_from_slice(&(data.len() as u32).to_be_bytes());
            payload.extend_from_slice(data);
        }
        dir.extend(payload);
        dir
    }

    fn cmap6(first: u16, ids: &[u16]) -> Vec<u8> {
        let mut subtable = words(&[6, (10 + ids.len() * 2) as u16, 0, first, ids.len() as u16]);
        subtable.extend(words(ids));
        subtable
    }

    fn cmap(subtables: &[Vec<u8>], record_order: &[usize]) -> Vec<u8> {
        let mut records = words(&[0, record_order.len() as u16]);
        let mut payload = Vec::new();
        let offsets: Vec<_> = subtables
            .iter()
            .map(|subtable| {
                let offset = 4 + 8 * record_order.len() + payload.len();
                payload.extend_from_slice(subtable);
                offset
            })
            .collect();
        for &table in record_order {
            records.extend(words(&[99, 99])); // Even an unpreferred platform participates.
            records.extend((offsets[table] as u32).to_be_bytes());
        }
        records.extend(payload);
        records
    }

    fn tables(
        cmap: Vec<u8>,
        glyphs: &[Vec<u8>],
        long_loca: bool,
    ) -> Vec<(&'static [u8; 4], Vec<u8>)> {
        let mut maxp = vec![0; 32];
        maxp[4..6].copy_from_slice(&(glyphs.len() as u16).to_be_bytes());
        maxp[8..10].copy_from_slice(&3u16.to_be_bytes());
        let mut head = vec![0; 54];
        head[50..52].copy_from_slice(&u16::from(long_loca).to_be_bytes());
        let mut loca = Vec::new();
        let mut glyf = Vec::new();
        for glyph in glyphs
            .iter()
            .map(Vec::as_slice)
            .chain(std::iter::once(&[][..]))
        {
            if long_loca {
                loca.extend((glyf.len() as u32).to_be_bytes());
            } else {
                loca.extend(((glyf.len() / 2) as u16).to_be_bytes());
            }
            glyf.extend_from_slice(glyph);
            if glyf.len() % 2 != 0 {
                glyf.push(0);
            }
        }
        vec![
            (b"name", words(&[0, 0, 6])),
            (b"head", head),
            (b"cmap", cmap),
            (b"loca", loca),
            (b"maxp", maxp),
            (b"glyf", glyf),
        ]
    }

    fn point(x: u8) -> Vec<u8> {
        let mut record = words(&[1, 0, 0, 0, 0, 0, 0]);
        record.extend([0x33, x]);
        record
    }

    fn cmap4(segments: &[(u16, u16, i16, u16)], glyphs: &[u16]) -> Vec<u8> {
        let mut data = words(&[
            4,
            (16 + segments.len() * 8 + glyphs.len() * 2) as u16,
            0,
            (segments.len() * 2) as u16,
            0,
            0,
            0,
        ]);
        data.extend(segments.iter().flat_map(|segment| segment.1.to_be_bytes()));
        data.extend(words(&[0]));
        data.extend(segments.iter().flat_map(|segment| segment.0.to_be_bytes()));
        data.extend(segments.iter().flat_map(|segment| segment.2.to_be_bytes()));
        data.extend(segments.iter().flat_map(|segment| segment.3.to_be_bytes()));
        data.extend(words(glyphs));
        data
    }

    #[test]
    fn cmap_overlays_supported_subtables_once_and_uses_frozen_arithmetic() {
        let mut format0 = words(&[0, 10, 0]);
        format0.extend([1, 0, 2, 1]);
        let format4 = cmap4(
            &[(1, 1, -2, 0), (4, 5, 2, 6), (0xffff, 0xffff, 2, 0)],
            &[0, 0, 65535],
        );
        let map = cmap(
            &[
                format0,
                format4,
                cmap6(2, &[0]),
                cmap6(0xffff, &[1, 2]),
                words(&[12, 0, 0]),
            ],
            &[0, 1, 2, 0, 3, 4],
        );
        let font = ParsedFont::parse(&sfnt(&tables(map, &[point(1), point(2), point(3)], true)))
            .expect("overlaid cmap");
        for (unicode, id) in [
            (0, 1),
            (1, 65535),
            (2, 0),
            (3, 1),
            (4, 2),
            (5, 65537),
            (0xffff, 1),
            (0x10000, 2),
            (0x10001, 0),
        ] {
            assert_eq!(font.glyf_id_by_unicode(unicode), id, "code {unicode:#x}");
        }
        assert_eq!(font.glyf_by_unicode(2), Some("1,0")); // Format 6 explicitly records ID 0.
        assert_eq!(font.glyf_by_unicode(5), None); // The ID survives without an outline.
        assert_eq!(font.unicode_by_glyf(Some("2,0")), 0xffff); // Deterministic collision winner.
        assert_eq!(font.unicode_by_glyf(None), 0);
        assert_eq!(font.unicode_by_glyf(Some("missing")), 0);
        let map = cmap(&[cmap4(&[(0xffff, 0xffff, 2, 0)], &[])], &[0]);
        let font =
            ParsedFont::parse(&sfnt(&tables(map, &[vec![], point(3)], false))).expect("FFFF");
        assert_eq!(font.glyf_id_by_unicode(0xffff), 1);
    }

    #[test]
    fn simple_glyph_uses_repeated_flags_signed_deltas_and_empty_slots() {
        let mut simple = words(&[1, 0, 0, 0, 0, 4, 1]);
        simple.extend([0xaa, 0x3f, 1, 0x06, 0x30, 0x01, 3, 4, 5]);
        simple.extend((-32768i16).to_be_bytes());
        simple.extend([7, 8, 9]);
        simple.extend(32767i16.to_be_bytes());
        let glyphs = [vec![], simple, words(&[0, 0, 0, 0, 0]), words(&[4])];
        for long_loca in [false, true] {
            let data = sfnt(&tables(
                cmap(&[cmap6(65, &[1, 2, 3])], &[0]),
                &glyphs,
                long_loca,
            ));
            let font = ParsedFont::parse(&data).expect("simple glyphs");
            let signature = "3,7|4,8|-5,-9|0,0|-32768,32767";
            assert_eq!(font.glyf_by_id(1), Ok(Some(signature)));
            assert_eq!(font.glyf_by_unicode(65), Some(signature));
            for id in [0, 2, 3] {
                assert_eq!(font.glyf_by_id(id), Ok(None));
            }
            for id in [-1, 4] {
                assert!(matches!(font.glyf_by_id(id), Err(FontError::OutOfRange(_))));
            }
            assert_eq!(font.content_hash.len(), 64);
            assert!(
                font.content_hash
                    .bytes()
                    .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c))
            );
            assert!(font.estimated_bytes() > signature.len());
        }
    }

    #[test]
    fn compound_glyph_keeps_raw_arguments_scales_and_java_decimal_ties() {
        let mut compound = words(&[0xffff, 0, 0, 0, 0, 0x20, 1]);
        compound.extend([255, 2]);
        compound.extend(words(&[0x29, 10, 65535, 32768, 1, 0x62, 550]));
        compound.extend([255, 128]);
        compound.extend(words(&[
            16, 17, 0x83, 0, 0xffff, 0x8000, 16384, 8192, 4, 65535,
        ]));
        // The first component refers to the glyph itself; the second refers outside the font.
        let font = ParsedFont::parse(&sfnt(&tables(
            cmap(&[cmap6(88, &[1])], &[0]),
            &[vec![], compound],
            false,
        )))
        .expect("raw component records");
        let signature = concat!(
            "[",
            "{flags:32,glyphIndex:1,arg1:255,arg2:2,xScale:0.0,scale01:0.0,scale10:0.0,yScale:0.0},",
            "{flags:41,glyphIndex:10,arg1:65535,arg2:32768,xScale:6.1035156E-5,scale01:0.0,scale10:0.0,yScale:6.1035156E-5},",
            "{flags:98,glyphIndex:550,arg1:-1,arg2:-128,xScale:9.765625E-4,scale01:0.0,scale10:0.0,yScale:0.0010375977},",
            "{flags:131,glyphIndex:0,arg1:-1,arg2:-32768,xScale:1.0,scale01:0.5,scale10:2.4414062E-4,yScale:3.999939}]"
        );
        assert_eq!(font.glyf_by_id(1), Ok(Some(signature)));
        assert_eq!(font.unicode_by_glyf(Some(signature)), 88);
    }

    fn single_cmap() -> Vec<u8> {
        cmap(&[cmap6(65, &[1])], &[0])
    }

    #[test]
    fn malformed_fonts_fail_before_producing_a_handle() {
        let fixture = || tables(single_cmap(), &[vec![], point(1)], false);
        let assert_invalid = |bytes: &[u8], expected: &str| {
            assert!(
                matches!(ParsedFont::parse(bytes), Err(FontError::InvalidFormat(message))
                if message.contains(expected)),
                "expected '{expected}'"
            );
        };
        assert_invalid(&[], "sfnt directory");
        let mut truncated = sfnt(&fixture());
        truncated.pop();
        assert_invalid(&truncated, "sfnt table range");
        for (tag, name) in [
            (b"name", "name"),
            (b"head", "head"),
            (b"cmap", "cmap"),
            (b"loca", "loca"),
            (b"maxp", "maxp"),
            (b"glyf", "glyf"),
        ] {
            let mut missing = fixture();
            missing.retain(|(key, _)| *key != tag);
            assert_invalid(&sfnt(&missing), &format!("missing {name}"));
        }
        let mut data = fixture();
        data[0].1 = words(&[0, 1, 18]);
        assert_invalid(&sfnt(&data), "name records");
        let mut data = fixture();
        data[3].1 = words(&[1, 0, 8]);
        assert_invalid(&sfnt(&data), "loca glyph range");
        let mut data = fixture();
        data[3].1 = words(&[0, 0, 100]);
        assert_invalid(&sfnt(&data), "loca glyph range");
        let mut data = fixture();
        data[3].1.truncate(4);
        assert_invalid(&sfnt(&data), "numGlyphs + 1");
        let mut data = tables(single_cmap(), &[vec![], point(1)], true);
        data[3].1[..4].copy_from_slice(&(-1i32).to_be_bytes());
        assert_invalid(&sfnt(&data), "loca table");
        let mut data = fixture();
        data[4].1.pop();
        assert_invalid(&sfnt(&data), "maxp table");
        let mut broken = point(1);
        broken[14] |= 8;
        // The unmapped glyph is still visited, and the repeat runs past its one point.
        let data = tables(single_cmap(), &[vec![], point(1), broken], false);
        assert_invalid(&sfnt(&data), "flag repeat");

        for (offset, error) in [
            (1, "negative cmap glyph array index"),
            (2, "negative cmap glyph ID"),
        ] {
            let map = cmap(&[cmap4(&[(65, 65, -1, offset)], &[0])], &[0]);
            assert_invalid(&sfnt(&tables(map, &[vec![]], false)), error);
        }
        let mut compound = words(&[0xffff, 0, 0, 0, 0, 0x20, 1]);
        compound.extend([0, 0]);
        let data = tables(single_cmap(), &[vec![], compound], false);
        assert_invalid(&sfnt(&data), "glyph record");
    }

    #[test]
    fn cmap4_charges_for_inspecting_an_empty_segment() {
        let subtable = cmap4(&[(66, 65, 0, 0)], &[]);
        let mut ids = HashMap::new();
        let result = read_cmap4(&subtable[6..], &mut ids, &mut 0);
        assert!(matches!(result, Err(FontError::LimitExceeded(_))));
    }

    #[test]
    fn trailing_loca_padding_past_num_glyphs_is_ignored() {
        let mut data = tables(single_cmap(), &[vec![], point(7)], false);
        // Many real TTF writers 4-byte-align short `loca` with trailing zero bytes.
        data[3].1.extend_from_slice(&[0, 0]);
        let font = ParsedFont::parse(&sfnt(&data)).expect("padded loca");
        assert_eq!(font.glyf_by_unicode('A' as i32), Some("7,0"));
    }

    #[test]
    fn unread_sfnt_tables_with_invalid_ranges_are_ignored() {
        let mut base = tables(single_cmap(), &[vec![], point(9)], false);
        base.push((b"DSIG", vec![0xaa, 0xbb]));
        let mut bytes = sfnt(&base);
        // Corrupt the unread DSIG directory entry's offset/length to point out of bounds.
        let dsig_entry_offset = 12 + 6 * 16;
        assert_eq!(&bytes[dsig_entry_offset..dsig_entry_offset + 4], b"DSIG");
        bytes[dsig_entry_offset + 8..dsig_entry_offset + 12]
            .copy_from_slice(&0x7fff_0000u32.to_be_bytes());
        bytes[dsig_entry_offset + 12..dsig_entry_offset + 16]
            .copy_from_slice(&0x0001_0000u32.to_be_bytes());
        let font = ParsedFont::parse(&bytes).expect("unread DSIG table ignored");
        assert_eq!(font.glyf_by_unicode('A' as i32), Some("9,0"));
    }

    #[test]
    fn small_records_cannot_bypass_cmap_or_glyph_work_limits() {
        let expansive = cmap(&[cmap4(&[(0, 0xffff, 1, 0); 17], &[])], &[0]);
        assert!(
            matches!(ParsedFont::parse(&sfnt(&tables(expansive, &[vec![]], false))),
            Err(FontError::LimitExceeded(message)) if message == "cmap expansion")
        );

        let dense_glyph = |points: u16| {
            let mut simple = words(&[1, 0, 0, 0, 0, points - 1, 0]);
            assert_eq!(points % 256, 0);
            for _ in 0..points / 256 {
                simple.extend([0x38, 255]);
            }
            simple
        };
        let single = tables(single_cmap(), &[vec![], dense_glyph(16384 + 256)], false);
        assert!(matches!(ParsedFont::parse(&sfnt(&single)),
            Err(FontError::LimitExceeded(message)) if message == "points per glyph"));
        let many = tables(single_cmap(), &vec![dense_glyph(16384); 65], false);
        assert!(matches!(ParsedFont::parse(&sfnt(&many)),
            Err(FontError::LimitExceeded(message)) if message == "total glyph points"));

        let chain = |components: usize| {
            let mut record = words(&[0xffff, 0, 0, 0, 0]);
            for _ in 1..components {
                record.extend(words(&[0x20, 1, 0]));
            }
            record.extend(words(&[0, 1, 0]));
            record
        };
        let single = tables(single_cmap(), &[vec![], chain(257)], false);
        assert!(matches!(ParsedFont::parse(&sfnt(&single)),
            Err(FontError::LimitExceeded(message)) if message == "components per glyph"));
        let many = tables(single_cmap(), &vec![chain(256); 129], true);
        assert!(matches!(ParsedFont::parse(&sfnt(&many)),
            Err(FontError::LimitExceeded(message)) if message == "total glyph components"));
        let mut wide_points = words(&[1, 0, 0, 0, 0, 16383, 0]);
        wide_points.resize(wide_points.len() + 16384, 1); // All deltas are signed 16-bit.
        wide_points.extend(words(&vec![0x8000; 16384 * 2]));
        let many = tables(single_cmap(), &vec![wide_points; 60], true);
        assert!(matches!(ParsedFont::parse(&sfnt(&many)),
            Err(FontError::LimitExceeded(message)) if message == "glyph signature bytes"));
    }

    #[test]
    fn font_pair_recovers_text_without_dropping_unmatched_outlines() {
        let error_map = cmap(
            &[cmap6('A' as u16, &[1, 2]), cmap6(0xffff, &[0, 0, 3])],
            &[0, 1],
        );
        let correct_map = cmap(&[cmap6('甲' as u16, &[1]), cmap6(0xffff, &[0, 3])], &[0, 1]);
        let error = ParsedFont::parse(&sfnt(&tables(
            error_map,
            &[vec![], point(5), point(10), point(15)],
            false,
        )))
        .expect("error font");
        let correct = ParsedFont::parse(&sfnt(&tables(
            correct_map,
            &[vec![], point(5), point(25), point(15)],
            true,
        )))
        .expect("correct font");
        let blanks =
            "\t \u{a0}\u{2002}\u{2003}\u{2007}\u{200a}\u{200b}\u{200c}\u{200d}\u{202f}\u{205f}";
        let text = format!("A?B\n\u{3000}\u{10001}{blanks}");
        assert_eq!(
            replace_font(&text, &error, &correct, false),
            format!("甲?B\n\u{3000}\u{10000}{blanks}")
        );
        assert_eq!(
            replace_font(&text, &error, &correct, true),
            format!("甲B\u{10000}{blanks}")
        );
        assert_eq!(replace_font("", &error, &correct, true), "");
    }
}
