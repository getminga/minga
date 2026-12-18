//! Test-only readers for the shared fixtures: a small JSON parser and a base64 decoder, so the crate keeps no dependencies, not even dev-dependencies.
//!
//! It also holds the one reading of `test/fixtures/protocol_golden/`: how a fixture file loads (`load_fixtures`), where a fixture keeps its name, opcode and payload (`name_of`, `opcode_of`, `payload_of`), and what counts as a match between a decoded value and a fixture's expected JSON (`matches`, built on `Json::matches_int` and `Json::as_bytes`). Any test that reads those fixtures, in this crate or another, uses these rather than its own reading.

use std::path::PathBuf;

use crate::generated::golden::GoldenValue;

/// A parsed JSON value. Numbers keep their source text, because the fixtures only hold integers and the comparison wants them exact.
#[derive(Clone, Debug, PartialEq)]
pub enum Json {
    Null,
    Bool(bool),
    Number(String),
    String(String),
    Array(Vec<Json>),
    Object(Vec<(String, Json)>),
}

impl Json {
    pub fn get(&self, key: &str) -> Option<&Json> {
        match self {
            Json::Object(fields) => fields.iter().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            Json::String(s) => Some(s),
            _ => None,
        }
    }

    pub fn as_array(&self) -> Option<&[Json]> {
        match self {
            Json::Array(items) => Some(items),
            _ => None,
        }
    }

    pub fn as_u64(&self) -> Option<u64> {
        match self {
            Json::Number(text) => text.parse().ok(),
            _ => None,
        }
    }

    /// Whether this expected number matches an integer field held as a `u64`, the way the golden fixtures write one. An unsigned number matches its value. A number with a fraction or exponent matches a float field held as its IEEE 754 bits (`f64::to_bits`, or `f32::to_bits` widened). Any other negative number matches a signed field converted with `i64::from(v) as u64`.
    pub fn matches_int(&self, got: u64) -> bool {
        match self {
            Json::Number(text) => match self.as_u64() {
                Some(expected) => expected == got,
                None if text.contains(['.', 'e', 'E']) => text
                    .parse::<f64>()
                    .is_ok_and(|v| v.to_bits() == got || u64::from((v as f32).to_bits()) == got),
                None => text.parse::<i64>().is_ok_and(|v| v as u64 == got),
            },
            _ => false,
        }
    }

    /// The bytes an expected string or byte array holds: a JSON string's UTF-8 bytes, or the decoded `{"base64": ...}` the fixtures write for bytes that are not UTF-8 text and for fixed byte arrays.
    pub fn as_bytes(&self) -> Option<Vec<u8>> {
        match self {
            Json::String(text) => Some(text.as_bytes().to_vec()),
            Json::Object(_) => self
                .get("base64")
                .and_then(Json::as_str)
                .and_then(|encoded| base64_decode(encoded).ok()),
            _ => None,
        }
    }
}

/// The repository root, two levels above this crate.
pub fn repo_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..")
}

/// Compares a decoded value with a fixture's expected JSON. A JSON null and an empty list are the same, as in the Go test: an absent counted array is written either way. Integers compare by `Json::matches_int`, and bytes by `Json::as_bytes`.
pub fn matches(got: &GoldenValue, want: &Json) -> bool {
    match (got, want) {
        (GoldenValue::Int(n), Json::Number(_)) => want.matches_int(*n),
        (GoldenValue::Bytes(bytes), Json::String(_) | Json::Object(_)) => {
            want.as_bytes().as_deref() == Some(bytes.as_slice())
        }
        (GoldenValue::List(items), Json::Null) => items.is_empty(),
        (GoldenValue::List(items), Json::Array(wants)) => {
            items.len() == wants.len() && items.iter().zip(wants).all(|(g, w)| matches(g, w))
        }
        (GoldenValue::Map(fields), Json::Object(wants)) => {
            fields.len() == wants.len()
                && fields
                    .iter()
                    .all(|(key, value)| want.get(key).is_some_and(|w| matches(value, w)))
        }
        _ => false,
    }
}

/// The fixtures in one file under `test/fixtures/protocol_golden/`, such as `beam_to_frontend.json`. Panics when the file is missing, is not a list, or is empty.
pub fn load_fixtures(file: &str) -> Vec<Json> {
    let path = repo_root().join("test/fixtures/protocol_golden").join(file);
    let text =
        std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("read {}: {e}", path.display()));
    let fixtures = parse_json(&text)
        .unwrap_or_else(|e| panic!("parse {}: {e}", path.display()))
        .as_array()
        .unwrap_or_else(|| panic!("{} is not a list of fixtures", path.display()))
        .to_vec();
    assert!(!fixtures.is_empty(), "{} is empty", path.display());
    fixtures
}

/// A fixture's name, or `?` when it has none.
pub fn name_of(fixture: &Json) -> String {
    fixture
        .get("name")
        .and_then(Json::as_str)
        .unwrap_or("?")
        .to_string()
}

/// A fixture's payload bytes, decoded from its base64 `payload`.
pub fn payload_of(fixture: &Json) -> Result<Vec<u8>, String> {
    base64_decode(
        fixture
            .get("payload")
            .and_then(Json::as_str)
            .ok_or("fixture has no payload")?,
    )
}

/// A fixture's opcode.
pub fn opcode_of(fixture: &Json) -> Result<u8, String> {
    fixture
        .get("opcode")
        .and_then(Json::as_u64)
        .and_then(|op| u8::try_from(op).ok())
        .ok_or_else(|| "fixture has no opcode".to_string())
}

pub fn parse_json(text: &str) -> Result<Json, String> {
    let mut parser = Parser {
        bytes: text.as_bytes(),
        pos: 0,
    };
    let value = parser.value()?;
    parser.skip_space();
    if parser.pos != parser.bytes.len() {
        return Err(format!("trailing JSON at byte {}", parser.pos));
    }
    Ok(value)
}

struct Parser<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl Parser<'_> {
    fn skip_space(&mut self) {
        while self.pos < self.bytes.len()
            && matches!(self.bytes[self.pos], b' ' | b'\n' | b'\r' | b'\t')
        {
            self.pos += 1;
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn expect(&mut self, byte: u8) -> Result<(), String> {
        if self.peek() == Some(byte) {
            self.pos += 1;
            Ok(())
        } else {
            Err(format!("expected {:?} at byte {}", byte as char, self.pos))
        }
    }

    fn literal(&mut self, word: &str, value: Json) -> Result<Json, String> {
        if self.bytes[self.pos..].starts_with(word.as_bytes()) {
            self.pos += word.len();
            Ok(value)
        } else {
            Err(format!("bad literal at byte {}", self.pos))
        }
    }

    fn value(&mut self) -> Result<Json, String> {
        self.skip_space();
        match self.peek() {
            Some(b'{') => self.object(),
            Some(b'[') => self.array(),
            Some(b'"') => self.string().map(Json::String),
            Some(b't') => self.literal("true", Json::Bool(true)),
            Some(b'f') => self.literal("false", Json::Bool(false)),
            Some(b'n') => self.literal("null", Json::Null),
            Some(b'-' | b'0'..=b'9') => {
                let start = self.pos;
                while matches!(
                    self.peek(),
                    Some(b'-' | b'+' | b'.' | b'e' | b'E' | b'0'..=b'9')
                ) {
                    self.pos += 1;
                }
                Ok(Json::Number(
                    String::from_utf8_lossy(&self.bytes[start..self.pos]).into_owned(),
                ))
            }
            _ => Err(format!("unexpected JSON at byte {}", self.pos)),
        }
    }

    fn object(&mut self) -> Result<Json, String> {
        self.expect(b'{')?;
        let mut fields = Vec::new();
        self.skip_space();
        if self.peek() == Some(b'}') {
            self.pos += 1;
            return Ok(Json::Object(fields));
        }
        loop {
            self.skip_space();
            let key = self.string()?;
            self.skip_space();
            self.expect(b':')?;
            let value = self.value()?;
            fields.push((key, value));
            self.skip_space();
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b'}') => {
                    self.pos += 1;
                    return Ok(Json::Object(fields));
                }
                _ => return Err(format!("expected , or }} at byte {}", self.pos)),
            }
        }
    }

    fn array(&mut self) -> Result<Json, String> {
        self.expect(b'[')?;
        let mut items = Vec::new();
        self.skip_space();
        if self.peek() == Some(b']') {
            self.pos += 1;
            return Ok(Json::Array(items));
        }
        loop {
            items.push(self.value()?);
            self.skip_space();
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b']') => {
                    self.pos += 1;
                    return Ok(Json::Array(items));
                }
                _ => return Err(format!("expected , or ] at byte {}", self.pos)),
            }
        }
    }

    fn hex4(&mut self) -> Result<u32, String> {
        let digits = self
            .bytes
            .get(self.pos..self.pos + 4)
            .ok_or("short \\u escape")?;
        let text = std::str::from_utf8(digits).map_err(|e| e.to_string())?;
        self.pos += 4;
        u32::from_str_radix(text, 16).map_err(|e| e.to_string())
    }

    fn string(&mut self) -> Result<String, String> {
        self.expect(b'"')?;
        let mut out: Vec<u8> = Vec::new();
        loop {
            let byte = self.peek().ok_or("unterminated string")?;
            self.pos += 1;
            match byte {
                b'"' => return String::from_utf8(out).map_err(|e| e.to_string()),
                b'\\' => {
                    let escape = self.peek().ok_or("unterminated escape")?;
                    self.pos += 1;
                    let ch = match escape {
                        b'"' => '"',
                        b'\\' => '\\',
                        b'/' => '/',
                        b'b' => '\u{8}',
                        b'f' => '\u{c}',
                        b'n' => '\n',
                        b'r' => '\r',
                        b't' => '\t',
                        b'u' => {
                            let first = self.hex4()?;
                            let code = if (0xD800..0xDC00).contains(&first) {
                                self.expect(b'\\')?;
                                self.expect(b'u')?;
                                let second = self.hex4()?;
                                0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)
                            } else {
                                first
                            };
                            char::from_u32(code).ok_or("bad \\u escape")?
                        }
                        other => return Err(format!("bad escape {:?}", other as char)),
                    };
                    let mut buf = [0; 4];
                    out.extend_from_slice(ch.encode_utf8(&mut buf).as_bytes());
                }
                other => out.push(other),
            }
        }
    }
}

pub fn base64_decode(text: &str) -> Result<Vec<u8>, String> {
    let mut out = Vec::new();
    let mut buffer: u32 = 0;
    let mut bits = 0;
    for byte in text.bytes() {
        let value = match byte {
            b'A'..=b'Z' => byte - b'A',
            b'a'..=b'z' => byte - b'a' + 26,
            b'0'..=b'9' => byte - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            b'=' => break,
            _ => return Err(format!("bad base64 byte {byte}")),
        };
        buffer = (buffer << 6) | u32::from(value);
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((buffer >> bits) as u8);
            buffer &= (1 << bits) - 1;
        }
    }
    Ok(out)
}

#[test]
fn parses_the_json_the_fixtures_use() {
    let value = parse_json(r#"{"a": [1, "é😀", null, true], "b": {}}"#).unwrap();
    assert_eq!(
        value.get("a").unwrap().as_array().unwrap()[1].as_str(),
        Some("é😀")
    );
    assert_eq!(base64_decode("AAEC/w==").unwrap(), vec![0, 1, 2, 255]);
}
