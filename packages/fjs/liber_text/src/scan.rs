//! One streaming pass over a local file: detect the encoding, index it, read it
//! back in bounded windows.
//!
//! Everything here is line-oriented because a local TXT's only structure is its
//! lines: chapter rules match lines, the sparse anchors sit at line starts, and
//! progress records a line index. Both passes recognise newlines in the raw
//! bytes and use one incremental `encoding_rs` decoder per pass. Indexing
//! decodes whole lines for chapter matching; window reads decode bounded
//! fragments and only retain the requested UTF-16 slice.

use std::fs::File;
use std::io::{BufReader, Read, Seek, SeekFrom};
use std::path::Path;

use encoding_rs::{Decoder, Encoding, UTF_8, UTF_16BE, UTF_16LE};
/// What went wrong while indexing or reading a file.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TextError {
    /// The file could not be read.
    Io(String),
    /// The encoding name is not one the Encoding Standard knows.
    UnknownEncoding(String),
    /// The file starts with a byte order mark for an encoding the engine does
    /// not decode (UTF-32). Byte order marks for UTF-8 and UTF-16 are handled.
    UnsupportedEncoding(String),
    /// A window was requested far from the anchor that was handed in, past the
    /// caller's scan limit; the anchors are stale.
    AnchorTooFar {
        /// Bytes scanned from the anchor before giving up.
        scanned_bytes: u64,
        /// The caller's limit.
        limit: u64,
    },
    /// A window was requested past the end of the file.
    OffsetOutOfRange {
        /// The requested code-unit offset.
        offset: u64,
        /// The file's code-unit length.
        code_unit_length: u64,
    },
}

impl std::fmt::Display for TextError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            TextError::Io(message) => write!(formatter, "读取文件失败：{message}"),
            TextError::UnknownEncoding(name) => write!(formatter, "未知编码：{name}"),
            TextError::UnsupportedEncoding(name) => write!(formatter, "不支持的编码：{name}"),
            TextError::AnchorTooFar {
                scanned_bytes,
                limit,
            } => write!(
                formatter,
                "索引锚点已过期：从锚点起已扫描 {scanned_bytes} 字节，超过 {limit} 字节上限"
            ),
            TextError::OffsetOutOfRange {
                offset,
                code_unit_length,
            } => write!(formatter, "偏移 {offset} 超出文件长度 {code_unit_length}"),
        }
    }
}

impl std::error::Error for TextError {}

type Result<T> = std::result::Result<T, TextError>;

fn io_error(error: std::io::Error) -> TextError {
    TextError::Io(error.to_string())
}

/// Bytes read for encoding detection. Large enough for `chardetng` to be
/// confident on a CJK novel, small enough to stay irrelevant next to the pass.
const SAMPLE_BYTES: usize = 64 * 1024;
/// When the sample is pure ASCII the file could still be any legacy encoding
/// further in, so the sample grows until something non-ASCII appears.
const ASCII_SAMPLE_BYTES: usize = 4 * 1024 * 1024;
/// Chunk size for the index pass.
const CHUNK_BYTES: usize = 256 * 1024;
/// Bounds the window's read-ahead and decoded scratch, even within one line.
const WINDOW_CHUNK_BYTES: usize = 64 * 1024;

/// The frozen reader's two enabled default TXT chapter rules
/// (`app/src/main/assets/defaultData/txtTocRule.json`, ids -1 and -2). They are
/// the default here rather than in Dart because Dart's `RegExp` has no
/// lookbehind, so the "目录(去空白)" rule cannot be expressed on the Dart side at
/// all. A caller that stores its own rule list passes `toc_rules`.
pub const DEFAULT_TOC_RULES: &[&str] = &[
    "(?<=[　\\s])(?:序章|楔子|正文(?!完|结)|终章|后记|尾声|番外|第\\s{0,4}[\\d〇零一二两三四五六七八九十百千万壹贰叁肆伍陆柒捌玖拾佰仟]+?\\s{0,4}(?:章|节(?!课)|卷|集(?![合和]))).{0,30}$",
    "^[ 　\\t]{0,4}(?:序章|楔子|正文(?!完|结)|终章|后记|尾声|番外|第\\s{0,4}[\\d〇零一二两三四五六七八九十百千万壹贰叁肆伍陆柒捌玖拾佰仟]+?\\s{0,4}(?:章|节(?!课)|卷|集(?![合和])|部(?![分赛游])|篇(?!张))).{0,30}$",
];

/// What was detected about a file's text encoding.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Detection {
    /// The Encoding Standard name (`UTF-8`, `GBK`, `Big5`, …).
    pub encoding: String,
    /// Whether the encoding came from a byte order mark.
    pub bom: bool,
}

/// A sparse anchor: one line start, in bytes, in code units, and in lines.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Anchor {
    /// Byte offset of the line start in the file.
    pub byte_offset: u64,
    /// UTF-16 code-unit offset of the same position in the decoded text.
    pub code_unit_offset: u64,
    /// Zero-based line index of the same position.
    pub line_index: u64,
}

/// A chapter boundary the TOC rules found.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Chapter {
    /// The matched text: the title the frozen reader stores (`matcher.group()`,
    /// i.e. without the whitespace a rule's lookbehind excludes).
    pub title: String,
    /// Byte offset of the line start where the chapter begins.
    pub byte_offset: u64,
    /// UTF-16 code-unit offset of the same position.
    pub code_unit_offset: u64,
    /// Zero-based line index of the same position.
    pub line_index: u64,
}

/// How to build the index and read windows back.
#[derive(Debug, Clone)]
pub struct IndexOptions {
    /// Byte distance before placing another anchor at the next line start.
    pub anchor_stride_bytes: u64,
    /// TOC rules, in the order the frozen reader applies them: the first rule
    /// that matches a line makes that line a chapter boundary. Empty means no
    /// chapter detection, and the caller treats the file as one implicit
    /// chapter (D4).
    pub toc_rules: Vec<String>,
    /// Byte budget for complete lines skipped before a window's target.
    pub max_scan_bytes: u64,
}

impl Default for IndexOptions {
    fn default() -> Self {
        IndexOptions {
            anchor_stride_bytes: 32 * 1024,
            toc_rules: DEFAULT_TOC_RULES
                .iter()
                .map(|rule| (*rule).to_string())
                .collect(),
            max_scan_bytes: 4 * 1024 * 1024,
        }
    }
}

/// The one-pass result: what the file is, how long it is in both units, and the
/// anchors and chapter boundaries the reader stores in `text_index`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Index {
    /// The detected encoding's name.
    pub encoding: String,
    /// The file's size in bytes.
    pub byte_length: u64,
    /// The file's length in UTF-16 code units — the unit progress is stored in.
    pub code_unit_length: u64,
    /// Line starts, sparse by [`IndexOptions::anchor_stride_bytes`]; the first
    /// anchor is always the first line.
    pub anchors: Vec<Anchor>,
    /// Chapter boundaries, empty when no rule matched.
    pub chapters: Vec<Chapter>,
    /// Rules that do not compile. The frozen reader ignores a rule it cannot
    /// compile and opens the book without it, so the pass does too; the caller
    /// can tell the reader about them.
    pub ignored_rules: Vec<String>,
}

/// A bounded read: the text starting at a requested offset.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Window {
    /// The decoded text, at most `max_code_units` units long.
    pub text: String,
    /// The code-unit offset the window starts at: the one that was asked for.
    pub code_unit_offset: u64,
    /// The code-unit offset of the line containing the window's first unit.
    pub line_code_unit_offset: u64,
    /// The byte offset of the raw line containing the window's first unit.
    pub byte_offset: u64,
    /// The line the window starts in.
    pub line_index: u64,
    /// Whether the window ends at the end of the file.
    pub at_end: bool,
}

/// A byte order mark for an encoding this engine cannot decode. `encoding_rs`
/// has no UTF-32 decoder at all, and a UTF-32 TXT is far rarer than the wrong
/// answer would be.
fn unsupported_bom(sample: &[u8]) -> Option<&'static str> {
    if sample.starts_with(&[0xFF, 0xFE, 0x00, 0x00]) {
        Some("UTF-32LE")
    } else if sample.starts_with(&[0x00, 0x00, 0xFE, 0xFF]) {
        Some("UTF-32BE")
    } else {
        None
    }
}

/// Reads up to `limit` bytes from the start of `file`.
fn read_sample(file: &mut impl Read, limit: usize) -> Result<Vec<u8>> {
    let mut sample = vec![0u8; limit];
    let mut filled = 0usize;
    while filled < limit {
        let read = file.read(&mut sample[filled..]).map_err(io_error)?;
        if read == 0 {
            break;
        }
        filled += read;
    }
    sample.truncate(filled);
    Ok(sample)
}

/// Detects the file's encoding: byte order mark first, then a UTF-8 validity
/// check on the sample, then `chardetng` — the detector Firefox uses, which is
/// what makes GBK, GB18030 and Big5 separable at all.
///
/// The frozen reader detects per file with ICU and remembers the answer in the
/// book record; this returns the same kind of answer and the caller is the one
/// that remembers it.
pub fn detect_encoding(path: &Path) -> Result<Detection> {
    detect_open_file(File::open(path).map_err(io_error)?)
}

/// Detects from an owned file, positioned explicitly at its beginning.
pub fn detect_open_file(mut file: File) -> Result<Detection> {
    detect_file(&mut file)
}

fn detect_file(file: &mut File) -> Result<Detection> {
    file.rewind().map_err(io_error)?;
    let mut sample = read_sample(file, SAMPLE_BYTES)?;
    if let Some(name) = unsupported_bom(&sample) {
        return Err(TextError::UnsupportedEncoding(name.to_string()));
    }
    if let Some((encoding, _)) = Encoding::for_bom(&sample) {
        return Ok(Detection {
            encoding: encoding.name().to_string(),
            bom: true,
        });
    }
    // A file that is ASCII so far can still turn into GBK later: a novel's first
    // pages are very often a table of contents written in ASCII digits.
    if sample.len() == SAMPLE_BYTES && sample.iter().all(u8::is_ascii) {
        file.seek(SeekFrom::Start(0)).map_err(io_error)?;
        sample = read_sample(file, ASCII_SAMPLE_BYTES)?;
    }
    if sample_is_utf8(&sample) {
        return Ok(Detection {
            encoding: UTF_8.name().to_string(),
            bom: false,
        });
    }
    // UTF-8 is not allowed as a guess: the sample was already tested for UTF-8
    // validity, and a legacy byte sequence that happens to be valid UTF-8 in
    // the sample is exactly the case that check rejects.
    let mut detector = chardetng::EncodingDetector::new(chardetng::Iso2022JpDetection::Allow);
    detector.feed(&sample, true);
    let encoding = detector.guess(None, chardetng::Utf8Detection::Deny);
    Ok(Detection {
        encoding: encoding.name().to_string(),
        bom: false,
    })
}

/// Whether a sample is UTF-8.
///
/// A sample cut in the middle of a character is still UTF-8: the read stops at a
/// byte count, not at a character boundary, and a 500 MB file whose first
/// 64 KiB happen to end inside a three-byte character must not fall through to
/// a legacy-encoding guess.
fn sample_is_utf8(sample: &[u8]) -> bool {
    match std::str::from_utf8(sample) {
        Ok(_) => true,
        Err(error) => error.error_len().is_none() && error.valid_up_to() + 3 >= sample.len(),
    }
}

/// Resolves an Encoding Standard name, as stored by the caller.
pub fn resolve_encoding(name: &str) -> Result<&'static Encoding> {
    Encoding::for_label(name.as_bytes()).ok_or_else(|| TextError::UnknownEncoding(name.to_string()))
}

/// Detects an in-memory buffer's encoding: [`detect_encoding`]'s order (byte
/// order mark, UTF-8 validity, `chardetng`) over bytes that never reach a file.
///
/// An HTTP response body is this kind of input: the frozen path hands it to ICU
/// (`EncodingDetect.getEncode`), and the product hands it to the same detector
/// the local-file path uses. The sample rules are the file path's: at most
/// [`SAMPLE_BYTES`], grown to [`ASCII_SAMPLE_BYTES`] only when that sample is
/// all ASCII, so a body that starts with digits but is GBK further in is still
/// separable. The whole buffer is capped at the grown sample, where the frozen
/// ICU detector sees every byte; the difference can only show on a body larger
/// than 4 MiB whose first 4 MiB do not settle the guess.
pub fn detect_bytes(bytes: &[u8]) -> Result<Detection> {
    let mut sample = &bytes[..bytes.len().min(SAMPLE_BYTES)];
    if let Some(name) = unsupported_bom(sample) {
        return Err(TextError::UnsupportedEncoding(name.to_string()));
    }
    if let Some((encoding, _)) = Encoding::for_bom(sample) {
        return Ok(Detection {
            encoding: encoding.name().to_string(),
            bom: true,
        });
    }
    if sample.len() == SAMPLE_BYTES && sample.iter().all(u8::is_ascii) {
        sample = &bytes[..bytes.len().min(ASCII_SAMPLE_BYTES)];
    }
    if sample_is_utf8(sample) {
        return Ok(Detection {
            encoding: UTF_8.name().to_string(),
            bom: false,
        });
    }
    let mut detector = chardetng::EncodingDetector::new(chardetng::Iso2022JpDetection::Allow);
    detector.feed(sample, true);
    let encoding = detector.guess(None, chardetng::Utf8Detection::Deny);
    Ok(Detection {
        encoding: encoding.name().to_string(),
        bom: false,
    })
}

/// Decodes an entire in-memory buffer with `encoding_name`, or with
/// [`detect_bytes`]'s answer when the caller has no name to give.
///
/// The named branch mirrors the frozen `String(bytes, Charset.forName(name))`:
/// no byte order mark handling, and a malformed sequence becomes U+FFFD the way
/// Java's decoder replaces it. The named branch is what the frozen response path
/// calls for a Content-Type or meta charset (`OkHttpUtils.kt:90-96`); an unknown
/// name is [`TextError::UnknownEncoding`], as `Charset.forName` there fails.
///
/// The unnamed branch is the frozen `EncodingDetect.getEncode` answer
/// (`EncodingDetect.kt:48-50`): detect, then decode. `encoding_rs`'s own
/// `decode` strips a byte order mark, which is what a detection that named one
/// implies.
pub fn decode_bytes(bytes: &[u8], encoding_name: Option<&str>) -> Result<String> {
    match encoding_name {
        Some(name) => {
            let encoding = resolve_encoding(name)?;
            let (text, _had_errors) = encoding.decode_without_bom_handling(bytes);
            Ok(text.into_owned())
        }
        None => {
            let detection = detect_bytes(bytes)?;
            let encoding = resolve_encoding(&detection.encoding)?;
            let (text, _used, _had_errors) = encoding.decode(bytes);
            Ok(text.into_owned())
        }
    }
}

/// Encodes `text` with `encoding_name`, the request-side half of the same
/// option: the frozen `URLEncoder.encode(value, charset)` and hutool
/// `queryEncoder.encode(params, charset)` (`AnalyzeUrl.kt:294-334`) turn the
/// declared charset into the bytes they percent-escape.
///
/// An unknown name is [`TextError::UnknownEncoding`], mirroring the
/// `UnsupportedCharsetException` that `Charset.forName` throws on the frozen
/// path. A character the encoding cannot represent is written as the HTML
/// numeric character reference `encoding_rs` produces, where Java's
/// `CharsetEncoder` writes `?`; a request option that names a legacy charset and
/// carries such a character is the only place the two disagree, and it is
/// recorded as a divergence in the differential contract.
pub fn encode_bytes(text: &str, encoding_name: &str) -> Result<Vec<u8>> {
    let encoding = resolve_encoding(encoding_name)?;
    let (bytes, _used, _had_errors) = encoding.encode(text);
    Ok(bytes.into_owned())
}

/// How the raw bytes are split into lines: UTF-16 newlines are two bytes wide
/// and byte-order dependent, everything else the engine decodes is
/// ASCII-compatible and splits on a single `\n`.
fn newline_pattern(encoding: &'static Encoding) -> &'static [u8] {
    if encoding == UTF_16LE {
        b"\n\0"
    } else if encoding == UTF_16BE {
        b"\0\n"
    } else {
        b"\n"
    }
}

/// A line's raw byte length and UTF-16 units borrowed from the index reader.
struct Line<'a> {
    byte_length: u64,
    units: &'a [u16],
}

/// The number of UTF-16 code units in a line.
fn code_units(units: &[u16]) -> u64 {
    units.len() as u64
}

/// Reads a file line by line through one incremental decoder.
///
/// The buffer keeps the bytes that are not consumed yet behind `start`; a line
/// is taken by moving that cursor, and refills compact the remainder and read a
/// new chunk. Draining the front of the buffer per line instead would move the
/// whole tail per line and cost the pass a factor of the line count.
struct LineReader {
    reader: BufReader<File>,
    decoder: Decoder,
    pattern: &'static [u8],
    buffer: Vec<u8>,
    /// The first byte in `buffer` that no line has consumed yet.
    start: usize,
    /// How far the search for a newline has already looked, in `buffer`
    /// coordinates.
    scanned: usize,
    eof: bool,
    position: u64,
    /// The decoded line, reused between lines.
    units: Vec<u16>,
    /// Space the decoder writes into before `units` is trimmed to what it wrote.
    scratch: Vec<u16>,
}

impl LineReader {
    /// Starts reading at `byte_offset`; the caller has already skipped any byte
    /// order mark, so offsets stay file offsets.
    fn new(file: File, encoding: &'static Encoding, byte_offset: u64) -> Result<LineReader> {
        let mut reader = LineReader {
            reader: BufReader::with_capacity(CHUNK_BYTES, file),
            decoder: encoding.new_decoder_without_bom_handling(),
            pattern: newline_pattern(encoding),
            buffer: Vec::new(),
            start: 0,
            scanned: 0,
            eof: false,
            position: byte_offset,
            units: Vec::new(),
            scratch: Vec::new(),
        };
        reader
            .reader
            .seek(SeekFrom::Start(byte_offset))
            .map_err(io_error)?;
        reader.refill()?;
        Ok(reader)
    }

    /// Reads one more chunk behind the unconsumed bytes, dropping the consumed
    /// prefix first so the buffer does not grow with the file.
    fn refill(&mut self) -> Result<()> {
        if self.eof {
            return Ok(());
        }
        if self.start > 0 {
            self.buffer.copy_within(self.start.., 0);
            self.buffer.truncate(self.buffer.len() - self.start);
            self.scanned = self.scanned.saturating_sub(self.start);
            self.start = 0;
        }
        let from = self.buffer.len();
        self.buffer.resize(from + CHUNK_BYTES, 0);
        let read = loop {
            match self.reader.read(&mut self.buffer[from..]) {
                Ok(read) => break read,
                Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(error) => return Err(io_error(error)),
            }
        };
        self.buffer.truncate(from + read);
        if read == 0 {
            self.eof = true;
        }
        Ok(())
    }

    /// The end offset of the next segment and whether it is the file's last one
    /// (an unterminated line at the end of the file).
    fn next_segment(&mut self) -> Result<Option<(usize, bool)>> {
        loop {
            // Never look behind the first unconsumed byte: a scan that returned
            // early on a line's newline leaves `scanned` behind `start`.
            let from = self.start.max(self.scanned);
            if let Some(found) = find_newline(&self.buffer, from, self.pattern) {
                return Ok(Some((found, false)));
            }
            self.scanned = self.buffer.len();
            if self.eof {
                return Ok(if self.buffer.len() == self.start {
                    None
                } else {
                    Some((self.buffer.len(), true))
                });
            }
            self.refill()?;
        }
    }

    /// The next line, or `None` at the end of the file.
    fn next_line(&mut self) -> Result<Option<Line<'_>>> {
        let Some((end, last)) = self.next_segment()? else {
            return Ok(None);
        };
        // The decoder consumes the segment exactly: it ends on a character
        // boundary, so nothing is carried over and the byte offsets stay exact.
        let segment = &self.buffer[self.start..end];
        // One input byte can produce at most one UTF-16 unit in every encoding
        // this engine reads, so this capacity always suffices. The scratch buffer
        // only ever grows to the longest line the file has, so a book with
        // paragraphs of a kilobyte never pays for a buffer it does not need.
        let needed = segment.len() + 8;
        if self.scratch.len() < needed {
            self.scratch.resize(needed, 0);
        }
        let (result, read, written, _) =
            self.decoder
                .decode_to_utf16(segment, &mut self.scratch[..needed], last);
        if read < segment.len() || result == encoding_rs::CoderResult::OutputFull {
            return Err(TextError::Io(format!(
                "解码器在第 {} 字节只读取了 {read} / {} 字节",
                self.position,
                segment.len()
            )));
        }
        self.units.clear();
        self.units.extend_from_slice(&self.scratch[..written]);
        let line = Line {
            byte_length: (end - self.start) as u64,
            units: &self.units,
        };
        self.start = end;
        self.position += line.byte_length;
        Ok(Some(line))
    }
}

/// The end offset of the first newline at or after `from`, or `None`.
///
/// A one-byte newline is found eight bytes at a time with the usual
/// has-a-zero-byte trick, because this scan reads every byte of the file and a
/// byte-at-a-time comparison costs more than the decode it feeds. A two-byte
/// newline (UTF-16) is found unit by unit, which is what those files are rare
/// enough to afford.
fn find_newline(buffer: &[u8], from: usize, pattern: &'static [u8]) -> Option<usize> {
    if pattern.len() == 1 {
        const LO: u64 = 0x0101_0101_0101_0101;
        const HI: u64 = 0x8080_8080_8080_8080;
        let byte = u64::from(pattern[0]) * LO;
        let mut at = from;
        while at + 8 <= buffer.len() {
            let word = u64::from_ne_bytes(buffer[at..at + 8].try_into().expect("8 字节"));
            let matches = word ^ byte;
            if (matches.wrapping_sub(LO) & !matches & HI) != 0 {
                // At least one byte matched: find which one.
                for offset in 0..8 {
                    if buffer[at + offset] == pattern[0] {
                        return Some(at + offset + 1);
                    }
                }
            }
            at += 8;
        }
        while at < buffer.len() {
            if buffer[at] == pattern[0] {
                return Some(at + 1);
            }
            at += 1;
        }
        return None;
    }
    let mut at = from - (from % pattern.len());
    while at + pattern.len() <= buffer.len() {
        if &buffer[at..at + pattern.len()] == pattern {
            return Some(at + pattern.len());
        }
        at += pattern.len();
    }
    None
}

/// The line without its terminator, for rule matching.
fn without_terminator(units: &[u16]) -> &[u16] {
    let mut end = units.len();
    while end > 0 && (units[end - 1] == u16::from(b'\n') || units[end - 1] == u16::from(b'\r')) {
        end -= 1;
    }
    &units[..end]
}

/// Whether a line could match one of the crate's own default rules.
///
/// Every alternative in both default rules begins with one of these characters
/// (see [`DEFAULT_TOC_RULES`]), so a line without any of them cannot match. This
/// is what keeps the backtracking regex engine off the paragraphs that make up
/// almost every line of a book: matching every line of a 500 MB text with those
/// rules costs about seven seconds against the half second the pre-filtered
/// ones do. A caller that supplies its own rules gets every line matched,
/// because nothing can be assumed about a rule this crate did not write.
fn could_match_default_rules(units: &[u16]) -> bool {
    /// The high byte of each trigger character: 序 U+5E8F, 楔 U+6954, 正 U+6B63,
    /// 终 U+7EC8, 后 U+540E, 尾 U+5C3E, 番 U+756A, 第 U+7B2C. A unit whose high
    /// byte is not one of them cannot be a trigger, and the table is small enough
    /// to stay in L1 while the scan runs over the whole book.
    const TRIGGER_HIGH: [bool; 256] = {
        let mut table = [false; 256];
        table[0x54] = true;
        table[0x5C] = true;
        table[0x5E] = true;
        table[0x69] = true;
        table[0x6B] = true;
        table[0x75] = true;
        table[0x7B] = true;
        table[0x7E] = true;
        table
    };
    units.iter().any(|unit| {
        TRIGGER_HIGH[usize::from(unit >> 8)]
            && matches!(
                *unit,
                0x5E8F | 0x6954 | 0x6B63 | 0x7EC8 | 0x540E | 0x5C3E | 0x756A | 0x7B2C
            )
    })
}

/// The chapter title a line carries, if any: the matched text, as the frozen
/// reader's `matcher.group()` returns it.
fn match_rule(rules: &[fancy_regex::Regex], line: &[u16]) -> Option<String> {
    if rules.is_empty() {
        return None;
    }
    let text = String::from_utf16_lossy(line);
    for rule in rules {
        match rule.find(&text) {
            Ok(Some(found)) => return Some(found.as_str().to_string()),
            Ok(None) => continue,
            // A match error means a backtracking limit, not a match.
            Err(_) => continue,
        }
    }
    None
}

/// Builds the index in one pass: anchors at line starts and chapter boundaries.
///
/// The full indexing pass reads every line and can buffer an entire physical
/// line for chapter matching. The index retains the anchors and chapter boundaries.
pub fn index_file(path: &Path, options: &IndexOptions) -> Result<Index> {
    index_open_file(File::open(path).map_err(io_error)?, options)
}

/// Indexes one owned file using the same detection and chapter rules as paths.
pub fn index_open_file(mut file: File, options: &IndexOptions) -> Result<Index> {
    let detection = detect_file(&mut file)?;
    let encoding = resolve_encoding(&detection.encoding)?;
    file.rewind().map_err(io_error)?;
    let mut skip = 0u64;
    if detection.bom {
        let bom = read_sample(&mut file, 4)?;
        skip = Encoding::for_bom(&bom)
            .map(|(_, length)| length as u64)
            .unwrap_or(0);
        file.seek(SeekFrom::Start(skip)).map_err(io_error)?;
    }
    let mut reader = LineReader::new(file, encoding, skip)?;
    let (rules, ignored_rules) = compile_rules(&options.toc_rules);
    // A caller that passes exactly the crate's defaults gets the cheap
    // pre-filter; a caller with its own rules gets every line matched.
    let prefilter = options.toc_rules
        == DEFAULT_TOC_RULES
            .iter()
            .map(|rule| (*rule).to_string())
            .collect::<Vec<String>>();
    let mut anchors = vec![Anchor {
        byte_offset: skip,
        code_unit_offset: 0,
        line_index: 0,
    }];
    let mut chapters = Vec::new();
    let mut byte_offset = skip;
    let mut code_unit_offset = 0u64;
    let mut line_index = 0u64;
    while let Some(line) = reader.next_line()? {
        if byte_offset - anchors.last().expect("锚点数组以首行开始").byte_offset
            >= options.anchor_stride_bytes
        {
            anchors.push(Anchor {
                byte_offset,
                code_unit_offset,
                line_index,
            });
        }
        let rule_line = without_terminator(line.units);
        if (!prefilter || could_match_default_rules(rule_line))
            && let Some(title) = match_rule(&rules, rule_line)
        {
            chapters.push(Chapter {
                title,
                byte_offset,
                code_unit_offset,
                line_index,
            });
        }
        byte_offset += line.byte_length;
        code_unit_offset += code_units(line.units);
        line_index += 1;
    }
    Ok(Index {
        encoding: detection.encoding,
        byte_length: byte_offset,
        code_unit_length: code_unit_offset,
        anchors,
        chapters,
        ignored_rules,
    })
}

/// Reads a window of at most `max_code_units` starting exactly at
/// `code_unit_offset`.
///
/// The reader seeks to `anchor` (a `text_index` row), or starts at the beginning
/// of the text if it is `None`. It decodes forward from there, so a deep offset
/// within a long line still requires scanning that line's prefix. If complete
/// lines skipped before the target exceed `max_scan_bytes`, it returns
/// [`TextError::AnchorTooFar`].
pub fn read_window(
    path: &Path,
    encoding_name: &str,
    anchor: Option<Anchor>,
    code_unit_offset: u64,
    max_code_units: usize,
    max_scan_bytes: u64,
) -> Result<Window> {
    resolve_encoding(encoding_name)?;
    read_window_file(
        File::open(path).map_err(io_error)?,
        encoding_name,
        anchor,
        code_unit_offset,
        max_code_units,
        max_scan_bytes,
    )
}

/// Reads a window from an owned, seekable file.
pub fn read_window_file(
    file: File,
    encoding_name: &str,
    anchor: Option<Anchor>,
    code_unit_offset: u64,
    max_code_units: usize,
    max_scan_bytes: u64,
) -> Result<Window> {
    read_window_file_worker(
        file,
        encoding_name,
        anchor,
        code_unit_offset,
        max_code_units,
        max_scan_bytes,
    )
}

fn read_window_file_worker(
    file: impl Read + Seek,
    encoding_name: &str,
    anchor: Option<Anchor>,
    code_unit_offset: u64,
    max_code_units: usize,
    max_scan_bytes: u64,
) -> Result<Window> {
    let mut window = Vec::new();
    let (start, read) = read_range_file_worker(
        file,
        encoding_name,
        anchor,
        code_unit_offset,
        max_code_units,
        max_scan_bytes,
        |units| {
            window.extend_from_slice(units);
            true
        },
    )?;
    #[cfg(test)]
    tests::record_window_buffers(
        WINDOW_CHUNK_BYTES,
        (WINDOW_CHUNK_BYTES + 8 + window.capacity()) * size_of::<u16>(),
    );
    Ok(Window {
        text: String::from_utf16_lossy(&window),
        code_unit_offset,
        line_code_unit_offset: start.code_unit_offset,
        byte_offset: start.byte_offset,
        line_index: start.line_index,
        at_end: read < max_code_units,
    })
}

/// The scanned separator, in UTF-16 units, including a terminating LF.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SeparatorSpan {
    pub length: usize,
    pub ends_with_lf: bool,
}

#[derive(Clone, Copy)]
pub struct SeparatorScanOptions<'a> {
    pub trim_chars: &'a str,
    pub stop_at_lf: bool,
    pub max_scan_bytes: u64,
}

/// Checks a raw separator range in one forward decode, without retaining text.
/// With `stop_at_lf` the first complete line suffices. A short read without a
/// terminator is not proof that the requested range is all separators.
pub fn scan_separator_range(
    path: &Path,
    fd: Option<i32>,
    encoding_name: &str,
    anchor: Option<Anchor>,
    code_unit_offset: u64,
    length: usize,
    options: SeparatorScanOptions<'_>,
) -> Result<Option<SeparatorSpan>> {
    let file = match fd {
        Some(fd) => duplicate_descriptor(fd)?,
        None => File::open(path).map_err(io_error)?,
    };
    scan_separator_range_file_worker(
        file,
        encoding_name,
        anchor,
        code_unit_offset,
        length,
        options,
    )
}

fn scan_separator_range_file_worker(
    file: impl Read + Seek,
    encoding_name: &str,
    anchor: Option<Anchor>,
    code_unit_offset: u64,
    length: usize,
    options: SeparatorScanOptions<'_>,
) -> Result<Option<SeparatorSpan>> {
    let mut trim_units: Vec<u16> = options.trim_chars.encode_utf16().collect();
    trim_units.sort_unstable();
    let mut only_separators = true;
    let mut checked = 0;
    let mut ends_with_lf = false;
    let (_, read) = read_range_file_worker(
        file,
        encoding_name,
        anchor,
        code_unit_offset,
        length,
        options.max_scan_bytes,
        |units| {
            for &unit in units {
                if trim_units.binary_search(&unit).is_err() {
                    only_separators = false;
                    return false;
                }
                checked += 1;
                ends_with_lf = unit == 10;
                if options.stop_at_lf && ends_with_lf {
                    return false;
                }
            }
            true
        },
    )?;
    Ok(
        (only_separators && (read == length || (options.stop_at_lf && ends_with_lf))).then_some(
            SeparatorSpan {
                length: checked,
                ends_with_lf,
            },
        ),
    )
}

/// Calls consume on decoded fragments until the range fills, EOF, or a stop.
fn read_range_file_worker(
    mut file: impl Read + Seek,
    encoding_name: &str,
    anchor: Option<Anchor>,
    code_unit_offset: u64,
    max_code_units: usize,
    max_scan_bytes: u64,
    mut consume: impl FnMut(&[u16]) -> bool,
) -> Result<(Anchor, usize)> {
    let encoding = resolve_encoding(encoding_name)?;
    file.rewind().map_err(io_error)?;
    let skip = if anchor.is_some() {
        0
    } else {
        let bom = read_sample(&mut file, 4)?;
        Encoding::for_bom(&bom)
            .map(|(_, length)| length as u64)
            .unwrap_or(0)
    };
    let start = anchor.unwrap_or(Anchor {
        byte_offset: skip,
        code_unit_offset: 0,
        line_index: 0,
    });
    if code_unit_offset < start.code_unit_offset {
        return Err(TextError::OffsetOutOfRange {
            offset: code_unit_offset,
            code_unit_length: start.code_unit_offset,
        });
    }
    file.seek(SeekFrom::Start(start.byte_offset))
        .map_err(io_error)?;
    let pattern = newline_pattern(encoding);
    let newline_width = pattern.len();
    let mut decoder = encoding.new_decoder_without_bom_handling();
    let mut input = vec![0; WINDOW_CHUNK_BYTES].into_boxed_slice();
    // As in the index pass, one unit per byte plus room for pending decoder state.
    let mut scratch = vec![0; WINDOW_CHUNK_BYTES + 8].into_boxed_slice();
    let (mut input_start, mut input_end) = (0, 0);
    let mut eof = false;
    let mut byte_position = start.byte_offset;
    let mut line_byte_offset = start.byte_offset;
    let mut line_code_unit_offset = start.code_unit_offset;
    let mut line_index = start.line_index;
    let mut code_unit_position = start.code_unit_offset;
    let mut consumed = 0;
    let mut range_start = None;
    while !eof {
        // Keep a trailing half-unit from an odd UTF-16 read so the raw LF
        // search always starts aligned relative to the anchor (or BOM).
        while input_end - input_start < newline_width && !eof {
            input.copy_within(input_start..input_end, 0);
            input_end -= input_start;
            input_start = 0;
            match file.read(&mut input[input_end..]) {
                Ok(0) => eof = true,
                Ok(read) => input_end += read,
                Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(error) => return Err(io_error(error)),
            }
        }
        if eof && input_start == input_end && byte_position == line_byte_offset {
            break; // No unterminated line to finish (and no extra empty line).
        }
        let newline = find_newline(&input[..input_end], input_start, pattern);
        let fragment_end = newline.unwrap_or(if eof {
            input_end
        } else {
            input_end - input_end % newline_width
        });
        let fragment = &input[input_start..fragment_end];
        let (result, read, written, _) = decoder.decode_to_utf16(fragment, &mut scratch, eof);
        if read != fragment.len() || result == encoding_rs::CoderResult::OutputFull {
            return Err(TextError::Io(format!(
                "解码器在第 {byte_position} 字节只读取了 {read} / {} 字节",
                fragment.len()
            )));
        }
        input_start = fragment_end;
        byte_position += read as u64;
        let mut units = &scratch[..written];
        if range_start.is_none() {
            let skip = (code_unit_offset - code_unit_position).min(code_units(units)) as usize;
            code_unit_position += skip as u64;
            units = &units[skip..];
            if !units.is_empty() {
                range_start = Some(Anchor {
                    byte_offset: line_byte_offset,
                    code_unit_offset: line_code_unit_offset,
                    line_index,
                });
            }
        }
        if range_start.is_some() {
            let take = units.len().min(max_code_units - consumed);
            consumed += take;
            if !consume(&units[..take]) || consumed == max_code_units {
                break; // Exact fill does not probe EOF, including a zero-length window.
            }
        }
        if newline.is_some() || eof {
            if range_start.is_none() {
                // Charge complete skipped lines only, not bytes in the target line.
                let scanned_bytes = byte_position - start.byte_offset;
                if scanned_bytes > max_scan_bytes {
                    return Err(TextError::AnchorTooFar {
                        scanned_bytes,
                        limit: max_scan_bytes,
                    });
                }
                line_code_unit_offset = code_unit_position;
                line_index += 1;
            }
            line_byte_offset = byte_position;
        }
    }
    #[cfg(test)]
    tests::record_window_buffers(input.len(), scratch.len() * size_of::<u16>());
    let start = range_start.ok_or(TextError::OffsetOutOfRange {
        offset: code_unit_offset,
        code_unit_length: code_unit_position,
    })?;
    Ok((start, consumed))
}

/// Compiles the TOC rules, dropping the ones that do not compile: the frozen
/// reader ignores a rule it cannot compile (`toPattern` returns null on a
/// `PatternSyntaxException`) and opens the book without it.
fn compile_rules(rules: &[String]) -> (Vec<fancy_regex::Regex>, Vec<String>) {
    let mut compiled = Vec::with_capacity(rules.len());
    let mut ignored = Vec::new();
    for rule in rules {
        match fancy_regex::Regex::new(rule) {
            Ok(regex) => compiled.push(regex),
            Err(_) => ignored.push(rule.clone()),
        }
    }
    (compiled, ignored)
}

/// The frozen reader applies each rule with `Matcher.find()` on the decoded
/// block; the default rules are whole-line patterns, so a line is a chapter
/// boundary when a rule matches inside it and the matched text is the title.
#[cfg(test)]
fn match_rule_text(rules: &[fancy_regex::Regex], line: &str) -> Option<String> {
    match_rule(rules, &line.encode_utf16().collect::<Vec<u16>>())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;
    use std::fs;
    use std::path::PathBuf;

    struct Scratch(PathBuf);

    impl Scratch {
        fn new(name: &str) -> Self {
            let path = std::env::temp_dir()
                .join(format!("liber-text-window-{}-{name}", std::process::id()));
            fs::create_dir(&path).unwrap();
            Self(path)
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            fs::remove_dir_all(&self.0).unwrap();
        }
    }

    struct CountingFile<'a> {
        file: File,
        bytes_read: &'a mut usize,
        read_limit: usize,
    }

    impl Read for CountingFile<'_> {
        fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
            let len = buf.len().min(self.read_limit);
            let read = self.file.read(&mut buf[..len])?;
            *self.bytes_read += read;
            Ok(read)
        }
    }

    impl Seek for CountingFile<'_> {
        fn seek(&mut self, pos: SeekFrom) -> std::io::Result<u64> {
            self.file.seek(pos)
        }
    }

    // Per-call high-water capacities, excluding the file/index fixture.
    thread_local! {
        static WINDOW_BUFFER_PEAKS: Cell<(usize, usize)> = const { Cell::new((0, 0)) };
    }

    pub(super) fn record_window_buffers(raw_bytes: usize, decoded_bytes: usize) {
        WINDOW_BUFFER_PEAKS.with(|peaks| {
            let (raw, decoded) = peaks.get();
            peaks.set((raw.max(raw_bytes), decoded.max(decoded_bytes)));
        });
    }

    #[test]
    fn scan_separator_range_decodes_one_long_line_once_with_bounded_buffers() {
        let scratch = Scratch::new("separators");
        let path = scratch.0.join("book");
        let length = 1024 * 1024;
        let mut text = b"heading\r\n".to_vec();
        let start = text.len();
        text.extend_from_slice("\t\u{3000}".as_bytes());
        text.resize(text.len() + length - 2, b' ');
        fs::write(&path, &text).unwrap();
        let anchor = Anchor {
            byte_offset: start as u64,
            code_unit_offset: start as u64,
            line_index: 1,
        };
        let scan = |length, bytes_read: &mut usize, trim_chars, stop_at_lf| {
            scan_separator_range_file_worker(
                CountingFile {
                    file: File::open(&path).unwrap(),
                    bytes_read,
                    read_limit: 4095,
                },
                "UTF-8",
                Some(anchor),
                start as u64,
                length,
                SeparatorScanOptions {
                    trim_chars,
                    stop_at_lf,
                    max_scan_bytes: 1,
                },
            )
            .unwrap()
        };
        let shape_trim = " \t\r\n\u{3000}";
        let line_trim = " \t\r\n\u{3000}\u{a0}";
        let mut bytes_read = 0;
        WINDOW_BUFFER_PEAKS.set((0, 0));
        assert_eq!(
            scan(length, &mut bytes_read, shape_trim, false),
            Some(SeparatorSpan {
                length,
                ends_with_lf: false,
            })
        );
        assert_eq!(bytes_read, text.len() - start);
        let expected_buffers = (
            WINDOW_CHUNK_BYTES,
            (WINDOW_CHUNK_BYTES + 8) * size_of::<u16>(),
        );
        assert_eq!(WINDOW_BUFFER_PEAKS.get(), expected_buffers);
        assert_eq!(scan(length + 1, &mut 0, shape_trim, false), None);
        assert_eq!(scan(length + 1, &mut 0, shape_trim, true), None);

        text.splice(start..start + 1, "\u{a0}".bytes());
        text.extend_from_slice(b"\r\nvisible");
        fs::write(&path, &text).unwrap();
        let mut bytes_read = 0;
        assert_eq!(scan(length, &mut bytes_read, shape_trim, false), None);
        assert_eq!(bytes_read, 4095);
        assert_eq!(scan(length + 9, &mut 0, line_trim, false), None);
        let mut bytes_read = 0;
        WINDOW_BUFFER_PEAKS.set((0, 0));
        assert_eq!(
            scan(length + 9, &mut bytes_read, line_trim, true),
            Some(SeparatorSpan {
                length: length + 2,
                ends_with_lf: true,
            })
        );
        assert_eq!(bytes_read, text.len() - start);
        assert_eq!(WINDOW_BUFFER_PEAKS.get(), expected_buffers);
    }

    #[test]
    fn read_window_file_bounds_reads_and_storage_on_oversized_headings() {
        let scratch = Scratch::new("heading");
        let path = scratch.0.join("book");
        let options = IndexOptions {
            toc_rules: vec!["第1章 标题$".into()],
            ..IndexOptions::default()
        };
        let mut over_budget = Vec::new();
        for mib in [1, 8] {
            let ascii_bytes = mib * 1024 * 1024;
            let mut heading = vec![b'a'; ascii_bytes];
            heading.extend_from_slice(" 第1章 标题".as_bytes());
            fs::write(&path, &heading).unwrap();
            let index = index_file(&path, &options).unwrap();
            assert_eq!(index.encoding, "UTF-8");
            assert_eq!(index.byte_length, heading.len() as u64);
            assert_eq!(
                index.anchors,
                [Anchor {
                    byte_offset: 0,
                    code_unit_offset: 0,
                    line_index: 0
                }]
            );
            assert_eq!(
                index.chapters,
                [Chapter {
                    title: "第1章 标题".into(),
                    byte_offset: 0,
                    code_unit_offset: 0,
                    line_index: 0,
                }]
            );
            let deep = ascii_bytes as u64 * 3 / 4;
            for (offset, len, early) in [
                (0, 33, true),
                (4095, 4098, true),
                (deep, 33, false),
                (deep + 33, 33, false),
                (deep - 33, 33, false),
            ] {
                let mut bytes_read = 0;
                WINDOW_BUFFER_PEAKS.set((0, 0));
                let window = read_window_file_worker(
                    CountingFile {
                        file: File::open(&path).unwrap(),
                        bytes_read: &mut bytes_read,
                        read_limit: usize::MAX,
                    },
                    &index.encoding,
                    Some(index.anchors[0]),
                    offset,
                    len,
                    1,
                )
                .unwrap();
                assert_eq!(
                    window,
                    Window {
                        text: "a".repeat(len),
                        code_unit_offset: offset,
                        line_code_unit_offset: 0,
                        byte_offset: 0,
                        line_index: 0,
                        at_end: false,
                    }
                );
                let (raw, decoded) = WINDOW_BUFFER_PEAKS.get();
                let decoded = decoded + window.text.capacity();
                let row = format!(
                    "{mib} MiB, ({offset}, {len}): read={bytes_read}, raw={raw}, decoded+text={decoded}"
                );
                eprintln!("{row}");
                let read_limit = if early {
                    2 * CHUNK_BYTES
                } else {
                    offset as usize + len + CHUNK_BYTES
                };
                if bytes_read > read_limit
                    || raw > 2 * CHUNK_BYTES
                    || decoded > 4 * CHUNK_BYTES + 64 * 1024
                {
                    over_budget.push(row);
                }
            }
        }
        assert!(
            over_budget.is_empty(),
            "oversized window work:\n{}",
            over_budget.join("\n")
        );
    }

    // A one-byte Read splits multibyte sequences and CRLF regardless of the
    // reader's input capacity. Lines describe the expected raw starts and text.
    fn check_one_byte_reads(encoding: &str, bytes: &[u8], lines: &[(u64, &str)]) {
        let scratch = Scratch::new(encoding);
        let path = scratch.0.join("book");
        fs::write(&path, bytes).unwrap();
        let text: Vec<_> = lines
            .iter()
            .flat_map(|(_, line)| line.encode_utf16())
            .collect();
        let mut offset = 0;
        for (line_index, &(byte_offset, line)) in lines.iter().enumerate() {
            let line_code_unit_offset = offset as u64;
            for _ in line.encode_utf16() {
                for anchor in [
                    None,
                    Some(Anchor {
                        byte_offset: lines[0].0,
                        code_unit_offset: 0,
                        line_index: 0,
                    }),
                ] {
                    let remaining = text.len() - offset;
                    for len in [0, 1, 2, remaining, remaining + 1] {
                        let actual = read_window_file_worker(
                            CountingFile {
                                file: File::open(&path).unwrap(),
                                bytes_read: &mut 0,
                                read_limit: 1,
                            },
                            encoding,
                            anchor,
                            offset as u64,
                            len,
                            bytes.len() as u64,
                        );
                        assert_eq!(
                            actual,
                            Ok(Window {
                                text: String::from_utf16_lossy(
                                    &text[offset..offset + len.min(remaining)]
                                ),
                                code_unit_offset: offset as u64,
                                line_code_unit_offset,
                                byte_offset,
                                line_index: line_index as u64,
                                at_end: len > remaining,
                            }),
                            "{encoding}, offset {offset}, len {len}, anchor {anchor:?}"
                        );
                    }
                }
                offset += 1;
            }
        }
        for offset in [text.len() as u64, text.len() as u64 + 1] {
            assert_eq!(
                read_window_file_worker(
                    CountingFile {
                        file: File::open(&path).unwrap(),
                        bytes_read: &mut 0,
                        read_limit: 1
                    },
                    encoding,
                    None,
                    offset,
                    0,
                    u64::MAX,
                ),
                Err(TextError::OffsetOutOfRange {
                    offset,
                    code_unit_length: text.len() as u64
                }),
            );
        }
    }

    #[test]
    fn read_window_file_keeps_utf8_and_gbk_text_and_offsets_across_reads() {
        let first = "A📚\u{fffd}\r\n";
        let mut utf8 = b"\xef\xbb\xbf".to_vec();
        utf8.extend_from_slice(first.as_bytes());
        utf8.extend_from_slice(b"B\rC\xe2\x82");
        check_one_byte_reads(
            "UTF-8",
            &utf8,
            &[(3, first), (3 + first.len() as u64, "B\rC�")],
        );

        let mut gbk = encode_bytes("A甲\r\n乙", "GBK").unwrap();
        gbk.push(0x81);
        check_one_byte_reads("GBK", &gbk, &[(0, "A甲\r\n"), (5, "乙�")]);
    }

    #[test]
    fn read_window_file_keeps_utf16_pairs_and_raw_newline_alignment_across_odd_reads() {
        // Adjacent raw bytes look like LF at the wrong alignment in both byte orders.
        let first = "A\u{4100}\u{0a0a}\u{4100}📚\r\n";
        for (encoding, little_endian) in [("UTF-16LE", true), ("UTF-16BE", false)] {
            let mut bytes = Vec::new();
            for unit in "\u{feff}"
                .encode_utf16()
                .chain(first.encode_utf16())
                .chain("B\rC".encode_utf16())
            {
                bytes.extend(if little_endian {
                    unit.to_le_bytes()
                } else {
                    unit.to_be_bytes()
                });
            }
            bytes.push(0x34); // Malformed final half-unit.
            check_one_byte_reads(
                encoding,
                &bytes,
                &[
                    (2, first),
                    (2 + 2 * first.encode_utf16().count() as u64, "B\rC�"),
                ],
            );
        }
    }

    #[test]
    fn read_window_file_keeps_decoder_state_across_reads_and_raw_lines() {
        // Enter ISO-2022-JP Roman mode once and stay in it on the second line.
        check_one_byte_reads("ISO-2022-JP", b"\x1b(J\\\n~\x1b", &[(0, "¥\n"), (5, "‾�")]);
        // Raw line endings still exist when the decoder yields no units.
        check_one_byte_reads("replacement", b"a\nb\n", &[(0, "�"), (2, "")]);
    }

    #[test]
    fn read_window_file_scan_limit_counts_only_prior_completed_lines() {
        let scratch = Scratch::new("scan-limit");
        let path = scratch.0.join("book");
        let mut bytes = vec![b'a'; 4 * CHUNK_BYTES];
        bytes.extend_from_slice(b"\r\n");
        let line_bytes = bytes.len() as u64;
        bytes.extend_from_slice("乙\n".as_bytes());
        fs::write(&path, bytes).unwrap();
        let read = |offset, limit| {
            read_window_file_worker(File::open(&path).unwrap(), "UTF-8", None, offset, 2, limit)
        };
        assert_eq!(
            read(line_bytes - 1, 1),
            Ok(Window {
                text: "\n乙".into(),
                code_unit_offset: line_bytes - 1,
                line_code_unit_offset: 0,
                byte_offset: 0,
                line_index: 0,
                at_end: false,
            })
        );
        for limit in [1, line_bytes - 1] {
            assert_eq!(
                read(line_bytes, limit),
                Err(TextError::AnchorTooFar {
                    scanned_bytes: line_bytes,
                    limit
                })
            );
        }
        assert_eq!(
            read(line_bytes, line_bytes),
            Ok(Window {
                text: "乙\n".into(),
                code_unit_offset: line_bytes,
                line_code_unit_offset: line_bytes,
                byte_offset: line_bytes,
                line_index: 1,
                at_end: false,
            })
        );
        assert_eq!(
            read(line_bytes + 2, line_bytes),
            Err(TextError::AnchorTooFar {
                scanned_bytes: line_bytes + 4,
                limit: line_bytes,
            })
        );
    }

    fn units(text: &str) -> Vec<u16> {
        text.encode_utf16().collect()
    }

    fn lossy(units: &[u16]) -> String {
        String::from_utf16_lossy(units)
    }

    #[test]
    fn terminators_are_stripped_for_matching() {
        assert_eq!(
            lossy(without_terminator(&units("第一章 起点\r\n"))),
            "第一章 起点"
        );
        assert_eq!(lossy(without_terminator(&units("第二章\n"))), "第二章");
        assert_eq!(lossy(without_terminator(&units("正文"))), "正文");
        assert_eq!(without_terminator(&[]), &[] as &[u16]);
    }

    /// The pre-filter is conservative: every line the default rules match must
    /// pass it, or a chapter would vanish from the index.
    #[test]
    fn the_default_rule_prefilter_keeps_every_matching_line() {
        let (rules, _) = compile_rules(&IndexOptions::default().toc_rules);
        let lines = [
            "第一章 假装第一章前面有空白但我不要",
            "　　第一章 假装第一章前面有空白但我不要",
            "　　序章 序章也算一章",
            "　　楔子",
            "　　正文 故事开始了",
            "　　正文完",
            "　　终章 结束",
            "　　后记",
            "　　尾声",
            "　　番外 其一",
            "　　第三章",
            "　　第二卷 上",
            "　　第一部 起",
            "　　第五篇 风",
            "他走进了第一章的大门",
            "",
            "　　",
        ];
        for line in lines {
            let line = units(line);
            if match_rule(&rules, &line).is_some() {
                assert!(
                    could_match_default_rules(&line),
                    "预过滤丢掉了本应匹配的行：{}",
                    lossy(&line)
                );
            }
        }
    }

    #[test]
    fn default_rules_match_the_frozen_examples() {
        let (rules, ignored) = compile_rules(&IndexOptions::default().toc_rules);
        assert!(ignored.is_empty());
        assert_eq!(
            match_rule_text(&rules, "第一章 假装第一章前面有空白但我不要").as_deref(),
            Some("第一章 假装第一章前面有空白但我不要"),
        );
        // The lookbehind rule strips the leading whitespace from the title;
        // Dart's RegExp cannot express this, which is why the pass lives here.
        assert_eq!(
            match_rule_text(&rules, "　　第一章 假装第一章前面有空白但我不要").as_deref(),
            Some("第一章 假装第一章前面有空白但我不要"),
        );
        assert_eq!(match_rule_text(&rules, "他走进了第一章的大门"), None);
        assert_eq!(match_rule_text(&rules, ""), None);
    }

    #[test]
    fn a_rule_that_does_not_compile_is_ignored() {
        let (rules, ignored) = compile_rules(&["(unclosed".to_string()]);
        assert!(rules.is_empty());
        assert_eq!(ignored, vec!["(unclosed".to_string()]);
    }
}

/// Duplicates a caller-owned descriptor and proves seekability before any read.
/// The caller must keep its lease alive until this operation returns. A duplicate
/// shares the original's file position: concurrent seeks on that lease are unsafe.
#[cfg(unix)]
pub fn duplicate_descriptor(fd: i32) -> Result<File> {
    use std::os::fd::FromRawFd;
    unsafe extern "C" {
        fn dup(fd: std::ffi::c_int) -> std::ffi::c_int;
    }
    if fd < 0 {
        return Err(TextError::Io("invalid negative file descriptor".into()));
    }
    // dup validates closed descriptors in the OS, without creating a BorrowedFd
    // whose validity precondition an untrusted integer cannot establish.
    let duplicate = unsafe { dup(fd) };
    if duplicate < 0 {
        return Err(io_error(std::io::Error::last_os_error()));
    }
    // SAFETY: a successful dup returns a fresh descriptor owned by this call.
    let mut file = unsafe { File::from_raw_fd(duplicate) };
    file.rewind().map_err(io_error)?;
    Ok(file)
}

#[cfg(not(unix))]
pub fn duplicate_descriptor(_fd: i32) -> Result<File> {
    Err(TextError::Io(
        "file descriptor transport is unsupported on this platform".into(),
    ))
}

pub fn detect_encoding_fd(fd: i32) -> Result<Detection> {
    detect_open_file(duplicate_descriptor(fd)?)
}

pub fn index_fd(fd: i32, options: &IndexOptions) -> Result<Index> {
    index_open_file(duplicate_descriptor(fd)?, options)
}

pub fn read_window_fd(
    fd: i32,
    encoding_name: &str,
    anchor: Option<Anchor>,
    code_unit_offset: u64,
    max_code_units: usize,
    max_scan_bytes: u64,
) -> Result<Window> {
    read_window_file(
        duplicate_descriptor(fd)?,
        encoding_name,
        anchor,
        code_unit_offset,
        max_code_units,
        max_scan_bytes,
    )
}
