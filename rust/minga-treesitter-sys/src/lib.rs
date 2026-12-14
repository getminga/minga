//! Safe RAII Rust wrappers and raw FFI bindings over Minga's vendored `tree-sitter` C runtime and 49 compiled-in grammars.

pub mod dynamic;
pub mod ffi;
pub mod languages;

use std::ffi::{CStr, c_char, c_void};
use std::fmt;
use std::hash::{Hash, Hasher};
use std::marker::PhantomData;
use std::mem::MaybeUninit;
use std::ops::Range as ByteRange;
use std::ptr::{self, NonNull};
use std::slice;
use std::str::Utf8Error;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use dynamic::DynamicHandle;
pub use dynamic::{DynamicLanguage, DynamicLoadError};
pub use languages::{BUILTIN_LANGUAGES, builtin_language};

/// Minimum language ABI version supported by this vendored `tree-sitter` runtime.
pub const MIN_COMPATIBLE_LANGUAGE_VERSION: u32 = ffi::TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION;

/// Maximum language ABI version supported by this vendored `tree-sitter` runtime.
pub const LANGUAGE_VERSION: u32 = ffi::TREE_SITTER_LANGUAGE_VERSION;

/// A position in a text document in terms of rows and byte columns.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub struct Point {
    pub row: u32,
    pub column: u32,
}

impl Point {
    /// Creates a new `Point`.
    #[must_use]
    pub const fn new(row: u32, column: u32) -> Self {
        Self { row, column }
    }
}

impl From<ffi::TSPoint> for Point {
    fn from(p: ffi::TSPoint) -> Self {
        Self {
            row: p.row,
            column: p.column,
        }
    }
}

impl From<Point> for ffi::TSPoint {
    fn from(p: Point) -> Self {
        Self {
            row: p.row,
            column: p.column,
        }
    }
}

/// A range of text in a document, with both byte offsets and `(row, column)` points.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub struct Range {
    pub start_point: Point,
    pub end_point: Point,
    pub start_byte: u32,
    pub end_byte: u32,
}

impl From<ffi::TSRange> for Range {
    fn from(r: ffi::TSRange) -> Self {
        Self {
            start_point: r.start_point.into(),
            end_point: r.end_point.into(),
            start_byte: r.start_byte,
            end_byte: r.end_byte,
        }
    }
}

impl From<Range> for ffi::TSRange {
    fn from(r: Range) -> Self {
        Self {
            start_point: r.start_point.into(),
            end_point: r.end_point.into(),
            start_byte: r.start_byte,
            end_byte: r.end_byte,
        }
    }
}

/// Description of an edit applied to source text so an existing [`Tree`] can be updated incrementally.
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct InputEdit {
    pub start_byte: u32,
    pub old_end_byte: u32,
    pub new_end_byte: u32,
    pub start_point: Point,
    pub old_end_point: Point,
    pub new_end_point: Point,
}

impl From<ffi::TSInputEdit> for InputEdit {
    fn from(e: ffi::TSInputEdit) -> Self {
        Self {
            start_byte: e.start_byte,
            old_end_byte: e.old_end_byte,
            new_end_byte: e.new_end_byte,
            start_point: e.start_point.into(),
            old_end_point: e.old_end_point.into(),
            new_end_point: e.new_end_point.into(),
        }
    }
}

impl From<InputEdit> for ffi::TSInputEdit {
    fn from(e: InputEdit) -> Self {
        Self {
            start_byte: e.start_byte,
            old_end_byte: e.old_end_byte,
            new_end_byte: e.new_end_byte,
            start_point: e.start_point.into(),
            old_end_point: e.old_end_point.into(),
            new_end_point: e.new_end_point.into(),
        }
    }
}

/// Source text encoding passed to custom parser input callbacks.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum InputEncoding {
    UTF8,
    UTF16LE,
    UTF16BE,
}

impl From<InputEncoding> for ffi::TSInputEncoding {
    fn from(enc: InputEncoding) -> Self {
        match enc {
            InputEncoding::UTF8 => Self::UTF8,
            InputEncoding::UTF16LE => Self::UTF16LE,
            InputEncoding::UTF16BE => Self::UTF16BE,
        }
    }
}

/// Category of a symbol in a [`Language`] grammar.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum SymbolType {
    Regular,
    Anonymous,
    Supertype,
    Auxiliary,
}

impl From<ffi::TSSymbolType> for SymbolType {
    fn from(st: ffi::TSSymbolType) -> Self {
        match st {
            ffi::TSSymbolType::Regular => Self::Regular,
            ffi::TSSymbolType::Anonymous => Self::Anonymous,
            ffi::TSSymbolType::Supertype => Self::Supertype,
            ffi::TSSymbolType::Auxiliary => Self::Auxiliary,
        }
    }
}

/// Repetition quantifier of a capture inside a query pattern.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Quantifier {
    Zero,
    ZeroOrOne,
    ZeroOrMore,
    One,
    OneOrMore,
}

impl From<ffi::TSQuantifier> for Quantifier {
    fn from(q: ffi::TSQuantifier) -> Self {
        match q {
            ffi::TSQuantifier::Zero => Self::Zero,
            ffi::TSQuantifier::ZeroOrOne => Self::ZeroOrOne,
            ffi::TSQuantifier::ZeroOrMore => Self::ZeroOrMore,
            ffi::TSQuantifier::One => Self::One,
            ffi::TSQuantifier::OneOrMore => Self::OneOrMore,
        }
    }
}

/// Semantic version metadata attached to a [`Language`], if present.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct LanguageMetadata {
    pub major_version: u8,
    pub minor_version: u8,
    pub patch_version: u8,
}

/// Progress information reported during a parse progress callback.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ParseState {
    pub current_byte_offset: u32,
    pub has_error: bool,
}

/// Progress information reported during a query cursor progress callback.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct QueryCursorState {
    pub current_byte_offset: u32,
}

/// Thread-safe atomic cancellation flag backed by `AtomicUsize` for cancelling parses or queries via progress callbacks.
#[repr(transparent)]
#[derive(Debug, Default)]
pub struct CancellationFlag {
    flag: AtomicUsize,
}

impl CancellationFlag {
    /// Creates a new non-cancelled flag.
    #[must_use]
    pub const fn new() -> Self {
        Self {
            flag: AtomicUsize::new(0),
        }
    }

    /// Marks the flag as cancelled so active parses or query walks stop on the next check.
    pub fn cancel(&self) {
        self.flag.store(1, Ordering::Release);
    }

    /// Clears the cancellation state so the flag can be reused.
    pub fn reset(&self) {
        self.flag.store(0, Ordering::Release);
    }

    /// Returns `true` if [`CancellationFlag::cancel`] has been called since creation or last [`CancellationFlag::reset`].
    #[inline]
    #[must_use]
    pub fn is_cancelled(&self) -> bool {
        self.flag.load(Ordering::Acquire) != 0
    }
}

/// Error returned when assigning an incompatible [`Language`] to a [`Parser`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LanguageError {
    pub version: u32,
    pub min_version: u32,
    pub max_version: u32,
}

impl fmt::Display for LanguageError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "incompatible language ABI version {} (expected {}..={})",
            self.version, self.min_version, self.max_version
        )
    }
}

impl std::error::Error for LanguageError {}

/// Error returned when [`Parser::set_included_ranges`] receives overlapping or unordered ranges.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct IncludedRangesError(pub usize);

impl fmt::Display for IncludedRangesError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "invalid included ranges starting around index {}",
            self.0
        )
    }
}

impl std::error::Error for IncludedRangesError {}

/// A handle to a compiled-in or dynamically loaded tree-sitter grammar.
///
/// Built-in languages carry no `Arc` allocation; dynamically loaded languages retain the underlying `dlopen` handle until the last `Language`, `Parser`, `Tree`, and `Query` referencing it are dropped.
#[derive(Clone)]
pub struct Language {
    ptr: NonNull<ffi::TSLanguage>,
    _dynamic: Option<Arc<DynamicHandle>>,
}

#[allow(unsafe_code)]
// SAFETY: `TSLanguage` tables are immutable read-only structures, and `DynamicHandle` is `Send + Sync`.
unsafe impl Send for Language {}
#[allow(unsafe_code)]
unsafe impl Sync for Language {}

impl PartialEq for Language {
    fn eq(&self, other: &Self) -> bool {
        self.ptr == other.ptr
    }
}

impl Eq for Language {}

impl Hash for Language {
    fn hash<H: Hasher>(&self, state: &mut H) {
        self.ptr.hash(state);
    }
}

impl fmt::Debug for Language {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Language")
            .field("name", &self.name())
            .field("abi_version", &self.abi_version())
            .field("ptr", &self.ptr)
            .finish()
    }
}

impl Language {
    #[allow(unsafe_code)]
    pub(crate) unsafe fn from_static_ptr(ptr: *const ffi::TSLanguage) -> Option<Self> {
        NonNull::new(ptr.cast_mut()).map(|ptr| Self {
            ptr,
            _dynamic: None,
        })
    }

    pub(crate) fn from_dynamic(ptr: NonNull<ffi::TSLanguage>, handle: Arc<DynamicHandle>) -> Self {
        Self {
            ptr,
            _dynamic: Some(handle),
        }
    }

    /// Returns the raw `TSLanguage` pointer for FFI interoperability.
    #[must_use]
    pub fn as_raw(&self) -> *const ffi::TSLanguage {
        self.ptr.as_ptr()
    }

    /// Returns the language ABI version (equivalent to [`Language::abi_version`]).
    #[must_use]
    pub fn version(&self) -> u32 {
        self.abi_version()
    }

    /// Returns the language ABI version reported by `ts_language_abi_version`.
    #[must_use]
    pub fn abi_version(&self) -> u32 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_language_abi_version(self.ptr.as_ptr())
        }
    }

    /// Returns `true` if this language can be assigned to a [`Parser`].
    #[must_use]
    pub fn is_parseable(&self) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_language_is_parseable(self.ptr.as_ptr())
        }
    }

    /// Returns the number of distinct node types (symbols) in this grammar.
    #[must_use]
    pub fn symbol_count(&self) -> u32 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_language_symbol_count(self.ptr.as_ptr())
        }
    }

    /// Returns the number of valid parse states in this grammar.
    #[must_use]
    pub fn state_count(&self) -> u32 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_language_state_count(self.ptr.as_ptr())
        }
    }

    /// Returns the number of distinct field names in this grammar.
    #[must_use]
    pub fn field_count(&self) -> u32 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_language_field_count(self.ptr.as_ptr())
        }
    }

    /// Returns the node type name for `symbol`, or `None` if out of range or null.
    #[must_use]
    pub fn symbol_name(&self, symbol: u16) -> Option<&str> {
        if u32::from(symbol) >= self.symbol_count() {
            return None;
        }
        #[allow(unsafe_code)]
        let ptr = unsafe { ffi::ts_language_symbol_name(self.ptr.as_ptr(), symbol) };
        if ptr.is_null() {
            return None;
        }
        #[allow(unsafe_code)]
        let cstr = unsafe { CStr::from_ptr(ptr) };
        cstr.to_str().ok()
    }

    /// Looks up the numeric symbol id for `name` (distinguishing named vs anonymous symbols).
    #[must_use]
    pub fn symbol_for_name(&self, name: &str, is_named: bool) -> Option<u16> {
        let len = u32::try_from(name.len()).ok()?;
        #[allow(unsafe_code)]
        let id = unsafe {
            ffi::ts_language_symbol_for_name(
                self.ptr.as_ptr(),
                name.as_ptr().cast::<c_char>(),
                len,
                is_named,
            )
        };
        if id == 0 && name != "end" {
            None
        } else {
            Some(id)
        }
    }

    /// Returns the [`SymbolType`] of `symbol`.
    #[must_use]
    pub fn symbol_type(&self, symbol: u16) -> SymbolType {
        #[allow(unsafe_code)]
        let raw = unsafe { ffi::ts_language_symbol_type(self.ptr.as_ptr(), symbol) };
        raw.into()
    }

    /// Returns the field name for `field_id`, or `None` if invalid.
    #[must_use]
    pub fn field_name_for_id(&self, field_id: u16) -> Option<&str> {
        if field_id == 0 || u32::from(field_id) > self.field_count() {
            return None;
        }
        #[allow(unsafe_code)]
        let ptr = unsafe { ffi::ts_language_field_name_for_id(self.ptr.as_ptr(), field_id) };
        if ptr.is_null() {
            return None;
        }
        #[allow(unsafe_code)]
        let cstr = unsafe { CStr::from_ptr(ptr) };
        cstr.to_str().ok()
    }

    /// Looks up the numeric field id for `name`, or `None` if no such field exists.
    #[must_use]
    pub fn field_id_for_name(&self, name: &str) -> Option<u16> {
        let len = u32::try_from(name.len()).ok()?;
        #[allow(unsafe_code)]
        let id = unsafe {
            ffi::ts_language_field_id_for_name(
                self.ptr.as_ptr(),
                name.as_ptr().cast::<c_char>(),
                len,
            )
        };
        if id == 0 { None } else { Some(id) }
    }

    /// Returns the slice of all supertype symbol ids for this language.
    #[must_use]
    pub fn supertypes(&self) -> &[u16] {
        let mut len: u32 = 0;
        #[allow(unsafe_code)]
        let ptr = unsafe { ffi::ts_language_supertypes(self.ptr.as_ptr(), &raw mut len) };
        if ptr.is_null() || len == 0 {
            return &[];
        }
        #[allow(unsafe_code)]
        unsafe {
            slice::from_raw_parts(ptr, len as usize)
        }
    }

    /// Returns the slice of subtype symbol ids for `supertype`.
    #[must_use]
    pub fn subtypes(&self, supertype: u16) -> &[u16] {
        let mut len: u32 = 0;
        #[allow(unsafe_code)]
        let ptr = unsafe { ffi::ts_language_subtypes(self.ptr.as_ptr(), supertype, &raw mut len) };
        if ptr.is_null() || len == 0 {
            return &[];
        }
        #[allow(unsafe_code)]
        unsafe {
            slice::from_raw_parts(ptr, len as usize)
        }
    }

    /// Computes the next parse state from `state` upon shifting `symbol`.
    #[must_use]
    pub fn next_state(&self, state: u16, symbol: u16) -> u16 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_language_next_state(self.ptr.as_ptr(), state, symbol)
        }
    }

    /// Returns the grammar's self-reported name, or `None` in older ABI languages.
    #[must_use]
    pub fn name(&self) -> Option<&str> {
        #[allow(unsafe_code)]
        let ptr = unsafe { ffi::ts_language_name(self.ptr.as_ptr()) };
        if ptr.is_null() {
            return None;
        }
        #[allow(unsafe_code)]
        let cstr = unsafe { CStr::from_ptr(ptr) };
        cstr.to_str().ok()
    }

    /// Returns the semantic version metadata associated with this language, if present.
    #[must_use]
    pub fn metadata(&self) -> Option<LanguageMetadata> {
        #[allow(unsafe_code)]
        let ptr = unsafe { ffi::ts_language_metadata(self.ptr.as_ptr()) };
        if ptr.is_null() {
            return None;
        }
        #[allow(unsafe_code)]
        let meta = unsafe { *ptr };
        Some(LanguageMetadata {
            major_version: meta.major_version,
            minor_version: meta.minor_version,
            patch_version: meta.patch_version,
        })
    }
}

/// Stateful incremental parser producing syntax [`Tree`]s.
pub struct Parser {
    raw: NonNull<ffi::TSParser>,
    language: Option<Language>,
}

#[allow(unsafe_code)]
// SAFETY: `TSParser` is safe to move between threads when not shared concurrently (`!Sync`).
unsafe impl Send for Parser {}

impl Drop for Parser {
    fn drop(&mut self) {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_parser_delete(self.raw.as_ptr());
        }
    }
}

impl Default for Parser {
    fn default() -> Self {
        Self::new()
    }
}

impl fmt::Debug for Parser {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Parser")
            .field("language", &self.language)
            .finish()
    }
}

impl Parser {
    /// Creates a new parser with no language assigned.
    #[must_use]
    pub fn new() -> Self {
        #[allow(unsafe_code)]
        let raw =
            NonNull::new(unsafe { ffi::ts_parser_new() }).expect("ts_parser_new returned null");
        Self {
            raw,
            language: None,
        }
    }

    /// Assigns the grammar used for parsing.
    pub fn set_language(&mut self, language: &Language) -> Result<(), LanguageError> {
        self.language = None;
        #[allow(unsafe_code)]
        let ok = unsafe { ffi::ts_parser_set_language(self.raw.as_ptr(), language.as_raw()) };
        if ok {
            self.language = Some(language.clone());
            Ok(())
        } else {
            Err(LanguageError {
                version: language.abi_version(),
                min_version: MIN_COMPATIBLE_LANGUAGE_VERSION,
                max_version: LANGUAGE_VERSION,
            })
        }
    }

    /// Returns the currently assigned language, if any.
    #[must_use]
    pub fn language(&self) -> Option<&Language> {
        self.language.as_ref()
    }

    /// Restricts parsing to the specified ordered, non-overlapping ranges. Passing an empty slice restores full-document parsing.
    pub fn set_included_ranges(&mut self, ranges: &[Range]) -> Result<(), IncludedRangesError> {
        let count = u32::try_from(ranges.len()).unwrap_or(u32::MAX);
        let ptr = if ranges.is_empty() {
            ptr::null()
        } else {
            ranges.as_ptr().cast::<ffi::TSRange>()
        };
        #[allow(unsafe_code)]
        let ok = unsafe { ffi::ts_parser_set_included_ranges(self.raw.as_ptr(), ptr, count) };
        if ok {
            Ok(())
        } else {
            let bad_idx = ranges
                .windows(2)
                .position(|w| w[0].end_byte > w[1].start_byte)
                .map_or(0, |i| i + 1);
            Err(IncludedRangesError(bad_idx))
        }
    }

    /// Returns the currently configured included ranges.
    #[must_use]
    pub fn included_ranges(&self) -> Vec<Range> {
        let mut count: u32 = 0;
        #[allow(unsafe_code)]
        let ptr = unsafe { ffi::ts_parser_included_ranges(self.raw.as_ptr(), &raw mut count) };
        if ptr.is_null() || count == 0 {
            return Vec::new();
        }
        #[allow(unsafe_code)]
        let slice = unsafe { slice::from_raw_parts(ptr, count as usize) };
        slice.iter().copied().map(Range::from).collect()
    }

    /// Resets any suspended parse state so the next parse begins from byte 0.
    pub fn reset(&mut self) {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_parser_reset(self.raw.as_ptr());
        }
    }

    /// Parses `text` (UTF-8 bytes), optionally reusing unchanged subtrees from an edited `old_tree`.
    #[inline]
    #[must_use]
    pub fn parse(&mut self, text: &[u8], old_tree: Option<&Tree>) -> Option<Tree> {
        let len = u32::try_from(text.len()).ok()?;
        let lang = self.language.clone()?;
        let old_ptr = old_tree.map_or(ptr::null(), |t| t.raw.as_ptr());
        #[allow(unsafe_code)]
        let raw = unsafe {
            ffi::ts_parser_parse_string(
                self.raw.as_ptr(),
                old_ptr,
                text.as_ptr().cast::<c_char>(),
                len,
            )
        };
        NonNull::new(raw).map(|raw| Tree {
            raw,
            language: lang,
        })
    }

    /// Convenience wrapper over [`Parser::parse`] for UTF-8 `&str` slices.
    #[inline]
    #[must_use]
    pub fn parse_str(&mut self, text: &str, old_tree: Option<&Tree>) -> Option<Tree> {
        self.parse(text.as_bytes(), old_tree)
    }

    /// Parses `text` while consulting `flag` periodically via `TSParseOptions::progress_callback`. Returns `None` if cancelled or if no language is set.
    #[must_use]
    pub fn parse_with_cancellation(
        &mut self,
        text: &[u8],
        old_tree: Option<&Tree>,
        flag: &CancellationFlag,
    ) -> Option<Tree> {
        self.parse_with_progress(text, old_tree, |_| flag.is_cancelled())
    }

    /// Parses `text` with a wall-clock timeout checked via `TSParseOptions::progress_callback`. Returns `None` if the deadline expires or if no language is set.
    #[must_use]
    pub fn parse_with_timeout(
        &mut self,
        text: &[u8],
        old_tree: Option<&Tree>,
        timeout: Duration,
    ) -> Option<Tree> {
        let deadline = Instant::now() + timeout;
        self.parse_with_progress(text, old_tree, |_| Instant::now() >= deadline)
    }

    /// Parses `text` while invoking `progress` on tree-sitter's parse checkpoints. Returning `true` from `progress` halts the parse and returns `None`.
    pub fn parse_with_progress<F>(
        &mut self,
        text: &[u8],
        old_tree: Option<&Tree>,
        mut progress: F,
    ) -> Option<Tree>
    where
        F: FnMut(&ParseState) -> bool,
    {
        self.parse_with_callback(
            InputEncoding::UTF8,
            |byte_offset, _| {
                let start = byte_offset as usize;
                if start >= text.len() {
                    &[]
                } else {
                    &text[start..]
                }
            },
            old_tree,
            Some(&mut progress),
        )
    }

    /// Parses input provided chunk-by-chunk by `read`, optionally checking a `progress` callback.
    pub fn parse_with_callback<'a, R, P>(
        &mut self,
        encoding: InputEncoding,
        mut read: R,
        old_tree: Option<&Tree>,
        mut progress: Option<&mut P>,
    ) -> Option<Tree>
    where
        R: FnMut(u32, Point) -> &'a [u8],
        P: FnMut(&ParseState) -> bool,
    {
        #[allow(unsafe_code)]
        unsafe extern "C" fn read_trampoline<'a, R: FnMut(u32, Point) -> &'a [u8]>(
            payload: *mut c_void,
            byte_index: u32,
            position: ffi::TSPoint,
            bytes_read: *mut u32,
        ) -> *const c_char {
            let callback = unsafe { &mut *payload.cast::<R>() };
            let slice = callback(byte_index, position.into());
            let len = u32::try_from(slice.len()).unwrap_or(u32::MAX);
            unsafe {
                *bytes_read = len;
            }
            if len == 0 {
                ptr::null()
            } else {
                slice.as_ptr().cast::<c_char>()
            }
        }

        #[allow(unsafe_code)]
        unsafe extern "C" fn progress_trampoline<P: FnMut(&ParseState) -> bool>(
            state: *mut ffi::TSParseState,
        ) -> bool {
            let raw_state = unsafe { &*state };
            let callback = unsafe { &mut *raw_state.payload.cast::<P>() };
            let parsed = ParseState {
                current_byte_offset: raw_state.current_byte_offset,
                has_error: raw_state.has_error,
            };
            callback(&parsed)
        }

        let lang = self.language.clone()?;
        let old_ptr = old_tree.map_or(ptr::null(), |t| t.raw.as_ptr());

        let input = ffi::TSInput {
            payload: (&raw mut read).cast::<c_void>(),
            read: Some(read_trampoline::<'a, R>),
            encoding: encoding.into(),
            decode: None,
        };

        #[allow(unsafe_code)]
        let raw = unsafe {
            match progress.as_mut() {
                Some(cb) => {
                    let options = ffi::TSParseOptions {
                        payload: ptr::from_mut::<P>(*cb).cast::<c_void>(),
                        progress_callback: Some(progress_trampoline::<P>),
                    };
                    ffi::ts_parser_parse_with_options(self.raw.as_ptr(), old_ptr, input, options)
                }
                None => ffi::ts_parser_parse(self.raw.as_ptr(), old_ptr, input),
            }
        };

        NonNull::new(raw).map(|raw| Tree {
            raw,
            language: lang,
        })
    }
}

/// An immutable-on-read syntax tree produced by [`Parser`], supporting O(log n) structural edits.
pub struct Tree {
    raw: NonNull<ffi::TSTree>,
    language: Language,
}

#[allow(unsafe_code)]
// SAFETY: A `TSTree` may be sent between threads, and `Clone` creates a shallow copy via `ts_tree_copy` for concurrent reads.
unsafe impl Send for Tree {}

impl Clone for Tree {
    fn clone(&self) -> Self {
        #[allow(unsafe_code)]
        let raw = NonNull::new(unsafe { ffi::ts_tree_copy(self.raw.as_ptr()) })
            .expect("ts_tree_copy returned null");
        Self {
            raw,
            language: self.language.clone(),
        }
    }
}

impl Drop for Tree {
    fn drop(&mut self) {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_tree_delete(self.raw.as_ptr());
        }
    }
}

impl fmt::Debug for Tree {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Tree")
            .field("language", &self.language)
            .field("root", &self.root_node())
            .finish()
    }
}

impl Tree {
    /// Returns the root [`Node`] of this syntax tree.
    #[inline]
    #[must_use]
    pub fn root_node(&self) -> Node<'_> {
        #[allow(unsafe_code)]
        let raw = unsafe { ffi::ts_tree_root_node(self.raw.as_ptr()) };
        Node {
            raw,
            _tree: PhantomData,
        }
    }

    /// Returns the root [`Node`] with all positions shifted forward by the given byte and point offsets.
    #[must_use]
    pub fn root_node_with_offset(&self, offset_bytes: u32, offset_extent: Point) -> Node<'_> {
        #[allow(unsafe_code)]
        let raw = unsafe {
            ffi::ts_tree_root_node_with_offset(
                self.raw.as_ptr(),
                offset_bytes,
                offset_extent.into(),
            )
        };
        Node {
            raw,
            _tree: PhantomData,
        }
    }

    /// Returns the [`Language`] that produced this tree.
    #[must_use]
    pub fn language(&self) -> &Language {
        &self.language
    }

    /// Returns the included ranges that were used to parse this tree.
    #[must_use]
    pub fn included_ranges(&self) -> Vec<Range> {
        let mut len: u32 = 0;
        #[allow(unsafe_code)]
        let ptr = unsafe { ffi::ts_tree_included_ranges(self.raw.as_ptr(), &raw mut len) };
        if ptr.is_null() {
            return Vec::new();
        }
        #[allow(unsafe_code)]
        let result = unsafe {
            let slice = slice::from_raw_parts(ptr, len as usize);
            let vec: Vec<Range> = slice.iter().copied().map(Range::from).collect();
            libc::free(ptr.cast::<c_void>());
            vec
        };
        result
    }

    /// Adjusts node byte offsets and points to match an edit made to the source text prior to incremental reparsing.
    #[inline]
    pub fn edit(&mut self, edit: &InputEdit) {
        let raw_edit: ffi::TSInputEdit = (*edit).into();
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_tree_edit(self.raw.as_ptr(), &raw const raw_edit);
        }
    }

    /// Compares `self` (an edited old tree) to `new_tree`, returning ranges whose syntactic structure changed.
    #[must_use]
    pub fn changed_ranges(&self, new_tree: &Tree) -> Vec<Range> {
        let mut len: u32 = 0;
        #[allow(unsafe_code)]
        let ptr = unsafe {
            ffi::ts_tree_get_changed_ranges(self.raw.as_ptr(), new_tree.raw.as_ptr(), &raw mut len)
        };
        if ptr.is_null() {
            return Vec::new();
        }
        #[allow(unsafe_code)]
        let result = unsafe {
            let slice = slice::from_raw_parts(ptr, len as usize);
            let vec: Vec<Range> = slice.iter().copied().map(Range::from).collect();
            libc::free(ptr.cast::<c_void>());
            vec
        };
        result
    }
}

/// A single node within a [`Tree`].
#[derive(Clone, Copy)]
pub struct Node<'tree> {
    raw: ffi::TSNode,
    _tree: PhantomData<&'tree Tree>,
}

impl PartialEq for Node<'_> {
    fn eq(&self, other: &Self) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_node_eq(self.raw, other.raw)
        }
    }
}

impl Eq for Node<'_> {}

impl fmt::Debug for Node<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Node")
            .field("kind", &self.kind())
            .field("start_byte", &self.start_byte())
            .field("end_byte", &self.end_byte())
            .finish()
    }
}

#[allow(unsafe_code)]
unsafe fn wrap_node<'tree>(raw: ffi::TSNode) -> Option<Node<'tree>> {
    if unsafe { ffi::ts_node_is_null(raw) } {
        None
    } else {
        Some(Node {
            raw,
            _tree: PhantomData,
        })
    }
}

impl<'tree> Node<'tree> {
    /// Returns the node's type name (including any grammar aliases).
    #[must_use]
    pub fn kind(&self) -> &'tree str {
        #[allow(unsafe_code)]
        let ptr = unsafe { ffi::ts_node_type(self.raw) };
        #[allow(unsafe_code)]
        let cstr = unsafe { CStr::from_ptr(ptr) };
        cstr.to_str().unwrap_or("")
    }

    /// Returns the node's numeric symbol id (including any grammar aliases).
    #[inline]
    #[must_use]
    pub fn symbol(&self) -> u16 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_node_symbol(self.raw)
        }
    }

    /// Returns the node's type name as it appears in the grammar, ignoring aliases.
    #[must_use]
    pub fn grammar_kind(&self) -> &'tree str {
        #[allow(unsafe_code)]
        let ptr = unsafe { ffi::ts_node_grammar_type(self.raw) };
        #[allow(unsafe_code)]
        let cstr = unsafe { CStr::from_ptr(ptr) };
        cstr.to_str().unwrap_or("")
    }

    /// Returns the node's numeric symbol id as it appears in the grammar, ignoring aliases.
    #[inline]
    #[must_use]
    pub fn grammar_symbol(&self) -> u16 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_node_grammar_symbol(self.raw)
        }
    }

    /// Returns the byte offset where this node starts.
    #[inline]
    #[must_use]
    pub fn start_byte(&self) -> u32 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_node_start_byte(self.raw)
        }
    }

    /// Returns the byte offset where this node ends.
    #[inline]
    #[must_use]
    pub fn end_byte(&self) -> u32 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_node_end_byte(self.raw)
        }
    }

    /// Returns the half-open byte range `start_byte..end_byte` as `usize`.
    #[inline]
    #[must_use]
    pub fn byte_range(&self) -> ByteRange<usize> {
        self.start_byte() as usize..self.end_byte() as usize
    }

    /// Returns the `(row, column)` position where this node starts.
    #[inline]
    #[must_use]
    pub fn start_position(&self) -> Point {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_node_start_point(self.raw).into()
        }
    }

    /// Returns the `(row, column)` position where this node ends.
    #[inline]
    #[must_use]
    pub fn end_position(&self) -> Point {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_node_end_point(self.raw).into()
        }
    }

    /// Returns the combined [`Range`] of this node.
    #[inline]
    #[must_use]
    pub fn range(&self) -> Range {
        Range {
            start_point: self.start_position(),
            end_point: self.end_position(),
            start_byte: self.start_byte(),
            end_byte: self.end_byte(),
        }
    }

    /// Extracts the UTF-8 source slice covered by this node from `source`.
    pub fn utf8_text<'a>(&self, source: &'a [u8]) -> Result<&'a str, Utf8Error> {
        let range = self.byte_range();
        let slice = source.get(range).unwrap_or(&[]);
        std::str::from_utf8(slice)
    }

    /// Returns an S-expression string representation of the subtree rooted at this node.
    #[must_use]
    pub fn to_sexp(&self) -> String {
        #[allow(unsafe_code)]
        let ptr = unsafe { ffi::ts_node_string(self.raw) };
        if ptr.is_null() {
            return String::new();
        }
        #[allow(unsafe_code)]
        let text = unsafe {
            let s = CStr::from_ptr(ptr).to_string_lossy().into_owned();
            libc::free(ptr.cast::<c_void>());
            s
        };
        text
    }

    /// Returns `true` if the node corresponds to a named grammar rule rather than an anonymous literal.
    #[inline]
    #[must_use]
    pub fn is_named(&self) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_node_is_named(self.raw)
        }
    }

    /// Returns `true` if the parser inserted this node during error recovery.
    #[inline]
    #[must_use]
    pub fn is_missing(&self) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_node_is_missing(self.raw)
        }
    }

    /// Returns `true` if this node is an extra node such as a comment.
    #[inline]
    #[must_use]
    pub fn is_extra(&self) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_node_is_extra(self.raw)
        }
    }

    /// Returns `true` if this node was modified by a [`Tree::edit`].
    #[must_use]
    pub fn has_changes(&self) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_node_has_changes(self.raw)
        }
    }

    /// Returns `true` if this node or any descendant is a syntax error.
    #[inline]
    #[must_use]
    pub fn has_error(&self) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_node_has_error(self.raw)
        }
    }

    /// Returns `true` if this node itself is an `ERROR` node.
    #[inline]
    #[must_use]
    pub fn is_error(&self) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_node_is_error(self.raw)
        }
    }

    /// Returns this node's parse state id.
    #[must_use]
    pub fn parse_state(&self) -> u16 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_node_parse_state(self.raw)
        }
    }

    /// Returns the parse state id after this node.
    #[must_use]
    pub fn next_parse_state(&self) -> u16 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_node_next_parse_state(self.raw)
        }
    }

    /// Returns the immediate parent of this node, or `None` for the root node.
    #[inline]
    #[must_use]
    pub fn parent(&self) -> Option<Self> {
        #[allow(unsafe_code)]
        unsafe {
            wrap_node(ffi::ts_node_parent(self.raw))
        }
    }

    /// Returns the immediate child of `self` that contains `descendant`.
    #[must_use]
    pub fn child_with_descendant(&self, descendant: Self) -> Option<Self> {
        #[allow(unsafe_code)]
        unsafe {
            wrap_node(ffi::ts_node_child_with_descendant(self.raw, descendant.raw))
        }
    }

    /// Returns the child at `child_index`, or `None` if out of bounds.
    #[inline]
    #[must_use]
    pub fn child(&self, child_index: u32) -> Option<Self> {
        #[allow(unsafe_code)]
        unsafe {
            wrap_node(ffi::ts_node_child(self.raw, child_index))
        }
    }

    /// Returns the field name of the child at `child_index`, if it has one.
    #[must_use]
    pub fn field_name_for_child(&self, child_index: u32) -> Option<&'tree str> {
        #[allow(unsafe_code)]
        let ptr = unsafe { ffi::ts_node_field_name_for_child(self.raw, child_index) };
        if ptr.is_null() {
            return None;
        }
        #[allow(unsafe_code)]
        let cstr = unsafe { CStr::from_ptr(ptr) };
        cstr.to_str().ok()
    }

    /// Returns the field name of the named child at `named_child_index`, if it has one.
    #[must_use]
    pub fn field_name_for_named_child(&self, named_child_index: u32) -> Option<&'tree str> {
        #[allow(unsafe_code)]
        let ptr = unsafe { ffi::ts_node_field_name_for_named_child(self.raw, named_child_index) };
        if ptr.is_null() {
            return None;
        }
        #[allow(unsafe_code)]
        let cstr = unsafe { CStr::from_ptr(ptr) };
        cstr.to_str().ok()
    }

    /// Returns the total number of children (named and anonymous).
    #[inline]
    #[must_use]
    pub fn child_count(&self) -> u32 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_node_child_count(self.raw)
        }
    }

    /// Returns the named child at `child_index`, or `None` if out of bounds.
    #[inline]
    #[must_use]
    pub fn named_child(&self, child_index: u32) -> Option<Self> {
        #[allow(unsafe_code)]
        unsafe {
            wrap_node(ffi::ts_node_named_child(self.raw, child_index))
        }
    }

    /// Returns the number of named children.
    #[inline]
    #[must_use]
    pub fn named_child_count(&self) -> u32 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_node_named_child_count(self.raw)
        }
    }

    /// Returns the first child with the given field name, if any.
    #[must_use]
    pub fn child_by_field_name(&self, name: &str) -> Option<Self> {
        let len = u32::try_from(name.len()).ok()?;
        #[allow(unsafe_code)]
        unsafe {
            wrap_node(ffi::ts_node_child_by_field_name(
                self.raw,
                name.as_ptr().cast::<c_char>(),
                len,
            ))
        }
    }

    /// Returns the first child with the given numeric field id, if any.
    #[inline]
    #[must_use]
    pub fn child_by_field_id(&self, field_id: u16) -> Option<Self> {
        #[allow(unsafe_code)]
        unsafe {
            wrap_node(ffi::ts_node_child_by_field_id(self.raw, field_id))
        }
    }

    /// Returns the next sibling node, if any.
    #[inline]
    #[must_use]
    pub fn next_sibling(&self) -> Option<Self> {
        #[allow(unsafe_code)]
        unsafe {
            wrap_node(ffi::ts_node_next_sibling(self.raw))
        }
    }

    /// Returns the previous sibling node, if any.
    #[inline]
    #[must_use]
    pub fn prev_sibling(&self) -> Option<Self> {
        #[allow(unsafe_code)]
        unsafe {
            wrap_node(ffi::ts_node_prev_sibling(self.raw))
        }
    }

    /// Returns the next named sibling node, if any.
    #[inline]
    #[must_use]
    pub fn next_named_sibling(&self) -> Option<Self> {
        #[allow(unsafe_code)]
        unsafe {
            wrap_node(ffi::ts_node_next_named_sibling(self.raw))
        }
    }

    /// Returns the previous named sibling node, if any.
    #[inline]
    #[must_use]
    pub fn prev_named_sibling(&self) -> Option<Self> {
        #[allow(unsafe_code)]
        unsafe {
            wrap_node(ffi::ts_node_prev_named_sibling(self.raw))
        }
    }

    /// Returns the first child containing or starting after `byte`.
    #[must_use]
    pub fn first_child_for_byte(&self, byte: u32) -> Option<Self> {
        #[allow(unsafe_code)]
        unsafe {
            wrap_node(ffi::ts_node_first_child_for_byte(self.raw, byte))
        }
    }

    /// Returns the first named child containing or starting after `byte`.
    #[must_use]
    pub fn first_named_child_for_byte(&self, byte: u32) -> Option<Self> {
        #[allow(unsafe_code)]
        unsafe {
            wrap_node(ffi::ts_node_first_named_child_for_byte(self.raw, byte))
        }
    }

    /// Returns the number of descendants of this node, including itself.
    #[must_use]
    pub fn descendant_count(&self) -> u32 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_node_descendant_count(self.raw)
        }
    }

    /// Returns the smallest node within `self` spanning `start..end` bytes.
    #[must_use]
    pub fn descendant_for_byte_range(&self, start: u32, end: u32) -> Option<Self> {
        #[allow(unsafe_code)]
        unsafe {
            wrap_node(ffi::ts_node_descendant_for_byte_range(self.raw, start, end))
        }
    }

    /// Returns the smallest node within `self` spanning `start..end` points.
    #[must_use]
    pub fn descendant_for_point_range(&self, start: Point, end: Point) -> Option<Self> {
        #[allow(unsafe_code)]
        unsafe {
            wrap_node(ffi::ts_node_descendant_for_point_range(
                self.raw,
                start.into(),
                end.into(),
            ))
        }
    }

    /// Returns the smallest named node within `self` spanning `start..end` bytes.
    #[must_use]
    pub fn named_descendant_for_byte_range(&self, start: u32, end: u32) -> Option<Self> {
        #[allow(unsafe_code)]
        unsafe {
            wrap_node(ffi::ts_node_named_descendant_for_byte_range(
                self.raw, start, end,
            ))
        }
    }

    /// Returns the smallest named node within `self` spanning `start..end` points.
    #[must_use]
    pub fn named_descendant_for_point_range(&self, start: Point, end: Point) -> Option<Self> {
        #[allow(unsafe_code)]
        unsafe {
            wrap_node(ffi::ts_node_named_descendant_for_point_range(
                self.raw,
                start.into(),
                end.into(),
            ))
        }
    }

    /// Creates a [`TreeCursor`] rooted at this node for efficient tree traversal.
    #[must_use]
    pub fn walk(&self) -> TreeCursor<'tree> {
        #[allow(unsafe_code)]
        let raw = unsafe { ffi::ts_tree_cursor_new(self.raw) };
        TreeCursor {
            raw,
            _tree: PhantomData,
        }
    }
}

/// Stateful cursor for walking a [`Tree`] without repeated parent lookups.
pub struct TreeCursor<'tree> {
    raw: ffi::TSTreeCursor,
    _tree: PhantomData<&'tree Tree>,
}

impl Clone for TreeCursor<'_> {
    fn clone(&self) -> Self {
        #[allow(unsafe_code)]
        let raw = unsafe { ffi::ts_tree_cursor_copy(&raw const self.raw) };
        Self {
            raw,
            _tree: PhantomData,
        }
    }
}

impl Drop for TreeCursor<'_> {
    fn drop(&mut self) {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_tree_cursor_delete(&raw mut self.raw);
        }
    }
}

impl<'tree> TreeCursor<'tree> {
    /// Returns the [`Node`] at the cursor's current position.
    #[inline]
    #[must_use]
    pub fn node(&self) -> Node<'tree> {
        #[allow(unsafe_code)]
        let raw = unsafe { ffi::ts_tree_cursor_current_node(&raw const self.raw) };
        Node {
            raw,
            _tree: PhantomData,
        }
    }

    /// Returns the field id of the current node, or `None` if it has no field name.
    #[inline]
    #[must_use]
    pub fn field_id(&self) -> Option<u16> {
        #[allow(unsafe_code)]
        let id = unsafe { ffi::ts_tree_cursor_current_field_id(&raw const self.raw) };
        if id == 0 { None } else { Some(id) }
    }

    /// Returns the field name of the current node, if it has one.
    #[must_use]
    pub fn field_name(&self) -> Option<&'tree str> {
        #[allow(unsafe_code)]
        let ptr = unsafe { ffi::ts_tree_cursor_current_field_name(&raw const self.raw) };
        if ptr.is_null() {
            return None;
        }
        #[allow(unsafe_code)]
        let cstr = unsafe { CStr::from_ptr(ptr) };
        cstr.to_str().ok()
    }

    /// Moves to the first child of the current node, returning `false` if none exists.
    #[inline]
    pub fn goto_first_child(&mut self) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_tree_cursor_goto_first_child(&raw mut self.raw)
        }
    }

    /// Moves to the last child of the current node, returning `false` if none exists.
    pub fn goto_last_child(&mut self) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_tree_cursor_goto_last_child(&raw mut self.raw)
        }
    }

    /// Moves to the parent of the current node, returning `false` if already at the cursor root.
    #[inline]
    pub fn goto_parent(&mut self) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_tree_cursor_goto_parent(&raw mut self.raw)
        }
    }

    /// Moves to the next sibling of the current node, returning `false` if none exists.
    #[inline]
    pub fn goto_next_sibling(&mut self) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_tree_cursor_goto_next_sibling(&raw mut self.raw)
        }
    }

    /// Moves to the previous sibling of the current node, returning `false` if none exists.
    pub fn goto_previous_sibling(&mut self) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_tree_cursor_goto_previous_sibling(&raw mut self.raw)
        }
    }

    /// Moves to the `descendant_index`-th descendant relative to the cursor's root node.
    pub fn goto_descendant(&mut self, descendant_index: u32) {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_tree_cursor_goto_descendant(&raw mut self.raw, descendant_index);
        }
    }

    /// Returns the index of the current node among descendants of the cursor's root node.
    #[must_use]
    pub fn descendant_index(&self) -> u32 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_tree_cursor_current_descendant_index(&raw const self.raw)
        }
    }

    /// Returns the depth of the current node relative to the cursor's root node.
    #[inline]
    #[must_use]
    pub fn depth(&self) -> u32 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_tree_cursor_current_depth(&raw const self.raw)
        }
    }

    /// Moves to the first child containing or starting after `byte`, returning its child index.
    pub fn goto_first_child_for_byte(&mut self, byte: u32) -> Option<usize> {
        #[allow(unsafe_code)]
        let idx = unsafe { ffi::ts_tree_cursor_goto_first_child_for_byte(&raw mut self.raw, byte) };
        usize::try_from(idx).ok()
    }

    /// Moves to the first child containing or starting after `point`, returning its child index.
    pub fn goto_first_child_for_point(&mut self, point: Point) -> Option<usize> {
        #[allow(unsafe_code)]
        let idx = unsafe {
            ffi::ts_tree_cursor_goto_first_child_for_point(&raw mut self.raw, point.into())
        };
        usize::try_from(idx).ok()
    }

    /// Re-initializes the cursor at `node`.
    pub fn reset(&mut self, node: Node<'tree>) {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_tree_cursor_reset(&raw mut self.raw, node.raw);
        }
    }

    /// Copies the position and path of `other` into `self`.
    pub fn reset_to(&mut self, other: &Self) {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_tree_cursor_reset_to(&raw mut self.raw, &raw const other.raw);
        }
    }
}

/// Classification of a query compilation error.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum QueryErrorKind {
    Syntax,
    NodeType,
    Field,
    Capture,
    Structure,
    Language,
}

impl From<ffi::TSQueryError> for QueryErrorKind {
    fn from(err: ffi::TSQueryError) -> Self {
        match err {
            ffi::TSQueryError::None | ffi::TSQueryError::Syntax => Self::Syntax,
            ffi::TSQueryError::NodeType => Self::NodeType,
            ffi::TSQueryError::Field => Self::Field,
            ffi::TSQueryError::Capture => Self::Capture,
            ffi::TSQueryError::Structure => Self::Structure,
            ffi::TSQueryError::Language => Self::Language,
        }
    }
}

/// Error returned when [`Query::new`] fails to compile S-expression patterns.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct QueryError {
    pub row: usize,
    pub column: usize,
    pub offset: usize,
    pub kind: QueryErrorKind,
    pub message: String,
}

impl fmt::Display for QueryError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "query error ({:?}) at line {}, col {} (byte {}): {}",
            self.kind,
            self.row + 1,
            self.column + 1,
            self.offset,
            self.message
        )
    }
}

impl std::error::Error for QueryError {}

/// One step in a compiled query pattern's predicate array.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum QueryPredicateStep {
    Done,
    Capture(u32),
    String(u32),
}

impl From<ffi::TSQueryPredicateStep> for QueryPredicateStep {
    fn from(step: ffi::TSQueryPredicateStep) -> Self {
        match step.step_type {
            ffi::TSQueryPredicateStepType::Done => Self::Done,
            ffi::TSQueryPredicateStepType::Capture => Self::Capture(step.value_id),
            ffi::TSQueryPredicateStepType::String => Self::String(step.value_id),
        }
    }
}

/// Compiled S-expression query bound to a specific [`Language`].
pub struct Query {
    raw: NonNull<ffi::TSQuery>,
    language: Language,
}

#[allow(unsafe_code)]
// SAFETY: A compiled `TSQuery` is immutable when queried via `&Query` (`disable_*` takes `&mut self`).
unsafe impl Send for Query {}
#[allow(unsafe_code)]
unsafe impl Sync for Query {}

impl Clone for Query {
    fn clone(&self) -> Self {
        #[allow(unsafe_code)]
        let raw = NonNull::new(unsafe { ffi::ts_query_copy(self.raw.as_ptr()) })
            .expect("ts_query_copy returned null");
        Self {
            raw,
            language: self.language.clone(),
        }
    }
}

impl Drop for Query {
    fn drop(&mut self) {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_delete(self.raw.as_ptr());
        }
    }
}

impl fmt::Debug for Query {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("Query")
            .field("language", &self.language)
            .field("pattern_count", &self.pattern_count())
            .field("capture_count", &self.capture_count())
            .finish()
    }
}

impl Query {
    /// Compiles S-expression patterns in `source` against `language`.
    pub fn new(language: &Language, source: &str) -> Result<Self, QueryError> {
        let Ok(len) = u32::try_from(source.len()) else {
            return Err(QueryError {
                row: 0,
                column: 0,
                offset: 0,
                kind: QueryErrorKind::Syntax,
                message: "query source exceeds u32::MAX bytes".to_owned(),
            });
        };

        let mut error_offset: u32 = 0;
        let mut error_type = ffi::TSQueryError::None;
        #[allow(unsafe_code)]
        let ptr = unsafe {
            ffi::ts_query_new(
                language.as_raw(),
                source.as_ptr().cast::<c_char>(),
                len,
                &raw mut error_offset,
                &raw mut error_type,
            )
        };

        if let Some(raw) = NonNull::new(ptr) {
            return Ok(Self {
                raw,
                language: language.clone(),
            });
        }

        let offset = (error_offset as usize).min(source.len());
        let prefix = &source[..offset];
        let row = prefix.bytes().filter(|&b| b == b'\n').count();
        let line_start = prefix.rfind('\n').map_or(0, |i| i + 1);
        let column = offset.saturating_sub(line_start);
        let snippet = source[offset..].lines().next().unwrap_or("");
        let kind: QueryErrorKind = error_type.into();
        let message = format!("{kind:?} near `{snippet}`");

        Err(QueryError {
            row,
            column,
            offset,
            kind,
            message,
        })
    }

    /// Returns the [`Language`] this query was compiled against.
    #[must_use]
    pub fn language(&self) -> &Language {
        &self.language
    }

    /// Returns the number of patterns in the query.
    #[must_use]
    pub fn pattern_count(&self) -> u32 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_pattern_count(self.raw.as_ptr())
        }
    }

    /// Returns the number of distinct capture names in the query.
    #[must_use]
    pub fn capture_count(&self) -> u32 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_capture_count(self.raw.as_ptr())
        }
    }

    /// Returns the number of string literals in the query.
    #[must_use]
    pub fn string_count(&self) -> u32 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_string_count(self.raw.as_ptr())
        }
    }

    /// Returns the capture name for `index`, or `None` if out of bounds.
    #[must_use]
    pub fn capture_name(&self, index: u32) -> Option<&str> {
        if index >= self.capture_count() {
            return None;
        }
        let mut len: u32 = 0;
        #[allow(unsafe_code)]
        let ptr =
            unsafe { ffi::ts_query_capture_name_for_id(self.raw.as_ptr(), index, &raw mut len) };
        if ptr.is_null() {
            return None;
        }
        #[allow(unsafe_code)]
        let bytes = unsafe { slice::from_raw_parts(ptr.cast::<u8>(), len as usize) };
        std::str::from_utf8(bytes).ok()
    }

    /// Finds the numeric capture id for `name`, if present in the query.
    #[must_use]
    pub fn capture_index_for_name(&self, name: &str) -> Option<u32> {
        (0..self.capture_count()).find(|&idx| self.capture_name(idx) == Some(name))
    }

    /// Returns the string literal for `index`, or `None` if out of bounds.
    #[must_use]
    pub fn string_value(&self, index: u32) -> Option<&str> {
        if index >= self.string_count() {
            return None;
        }
        let mut len: u32 = 0;
        #[allow(unsafe_code)]
        let ptr =
            unsafe { ffi::ts_query_string_value_for_id(self.raw.as_ptr(), index, &raw mut len) };
        if ptr.is_null() {
            return None;
        }
        #[allow(unsafe_code)]
        let bytes = unsafe { slice::from_raw_parts(ptr.cast::<u8>(), len as usize) };
        std::str::from_utf8(bytes).ok()
    }

    /// Returns the starting byte offset of `pattern_index` in the query source.
    #[must_use]
    pub fn start_byte_for_pattern(&self, pattern_index: u32) -> u32 {
        assert!(
            pattern_index < self.pattern_count(),
            "pattern index out of bounds"
        );
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_start_byte_for_pattern(self.raw.as_ptr(), pattern_index)
        }
    }

    /// Returns the ending byte offset of `pattern_index` in the query source.
    #[must_use]
    pub fn end_byte_for_pattern(&self, pattern_index: u32) -> u32 {
        assert!(
            pattern_index < self.pattern_count(),
            "pattern index out of bounds"
        );
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_end_byte_for_pattern(self.raw.as_ptr(), pattern_index)
        }
    }

    /// Returns the predicate steps attached to `pattern_index`.
    pub fn predicates_for_pattern(
        &self,
        pattern_index: u32,
    ) -> impl Iterator<Item = QueryPredicateStep> + '_ {
        assert!(
            pattern_index < self.pattern_count(),
            "pattern index out of bounds"
        );
        let mut count: u32 = 0;
        #[allow(unsafe_code)]
        let ptr = unsafe {
            ffi::ts_query_predicates_for_pattern(self.raw.as_ptr(), pattern_index, &raw mut count)
        };
        let slice = if ptr.is_null() || count == 0 {
            &[]
        } else {
            #[allow(unsafe_code)]
            unsafe {
                slice::from_raw_parts(ptr, count as usize)
            }
        };
        slice.iter().copied().map(QueryPredicateStep::from)
    }

    /// Returns `true` if `pattern_index` has a single root node.
    #[must_use]
    pub fn is_pattern_rooted(&self, pattern_index: u32) -> bool {
        assert!(
            pattern_index < self.pattern_count(),
            "pattern index out of bounds"
        );
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_is_pattern_rooted(self.raw.as_ptr(), pattern_index)
        }
    }

    /// Returns `true` if `pattern_index` is non-local.
    #[must_use]
    pub fn is_pattern_non_local(&self, pattern_index: u32) -> bool {
        assert!(
            pattern_index < self.pattern_count(),
            "pattern index out of bounds"
        );
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_is_pattern_non_local(self.raw.as_ptr(), pattern_index)
        }
    }

    /// Returns `true` if a pattern is guaranteed to match once `byte_offset` in the query source is reached.
    #[must_use]
    pub fn is_pattern_guaranteed_at_step(&self, byte_offset: u32) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_is_pattern_guaranteed_at_step(self.raw.as_ptr(), byte_offset)
        }
    }

    /// Returns the quantifier for `capture_index` within `pattern_index`.
    #[must_use]
    pub fn capture_quantifier_for_id(&self, pattern_index: u32, capture_index: u32) -> Quantifier {
        assert!(
            pattern_index < self.pattern_count(),
            "pattern index out of bounds"
        );
        assert!(
            capture_index < self.capture_count(),
            "capture index out of bounds"
        );
        #[allow(unsafe_code)]
        let raw = unsafe {
            ffi::ts_query_capture_quantifier_for_id(self.raw.as_ptr(), pattern_index, capture_index)
        };
        raw.into()
    }

    /// Permanently disables `name` in this query so it is no longer recorded in matches.
    pub fn disable_capture(&mut self, name: &str) {
        if let Ok(len) = u32::try_from(name.len()) {
            #[allow(unsafe_code)]
            unsafe {
                ffi::ts_query_disable_capture(
                    self.raw.as_ptr(),
                    name.as_ptr().cast::<c_char>(),
                    len,
                );
            }
        }
    }

    /// Permanently disables `pattern_index` in this query so it never matches.
    pub fn disable_pattern(&mut self, pattern_index: u32) {
        assert!(
            pattern_index < self.pattern_count(),
            "pattern index out of bounds"
        );
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_disable_pattern(self.raw.as_ptr(), pattern_index);
        }
    }
}

/// A captured node and its capture index from a [`QueryMatch`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct QueryCapture<'tree> {
    pub node: Node<'tree>,
    pub index: u32,
}

/// A single pattern match yielded by [`QueryMatches`] or [`QueryCaptures`].
#[derive(Debug, Clone, Copy)]
pub struct QueryMatch<'cursor, 'tree> {
    pub id: u32,
    pub pattern_index: u16,
    captures: &'cursor [ffi::TSQueryCapture],
    _tree: PhantomData<Node<'tree>>,
}

impl<'cursor, 'tree> QueryMatch<'cursor, 'tree> {
    /// Returns the number of captures in this match.
    #[inline]
    #[must_use]
    pub fn capture_count(&self) -> usize {
        self.captures.len()
    }

    /// Returns the capture at `index`, or `None` if out of bounds.
    #[inline]
    #[must_use]
    pub fn capture(&self, index: usize) -> Option<QueryCapture<'tree>> {
        self.captures.get(index).map(|c| QueryCapture {
            node: Node {
                raw: c.node,
                _tree: PhantomData,
            },
            index: c.index,
        })
    }

    /// Iterates over all captures in this match.
    #[inline]
    pub fn captures(&self) -> impl Iterator<Item = QueryCapture<'tree>> + 'cursor {
        self.captures.iter().map(|c| QueryCapture {
            node: Node {
                raw: c.node,
                _tree: PhantomData,
            },
            index: c.index,
        })
    }
}

struct ErasedCursorCallback<'a>(Box<dyn FnMut(&QueryCursorState) -> bool + 'a>);

/// Keeps `TSQueryCursorOptions` and its callback box at stable heap addresses while `TSQueryCursor` holds a pointer to them.
struct CursorOptionsGuard<'a> {
    options: Box<ffi::TSQueryCursorOptions>,
    _callback: Box<ErasedCursorCallback<'a>>,
}

impl<'a> CursorOptionsGuard<'a> {
    fn new<F>(callback: F) -> Self
    where
        F: FnMut(&QueryCursorState) -> bool + 'a,
    {
        #[allow(unsafe_code)]
        unsafe extern "C" fn progress_trampoline(state: *mut ffi::TSQueryCursorState) -> bool {
            let raw_state = unsafe { &*state };
            let cb = unsafe { &mut *raw_state.payload.cast::<ErasedCursorCallback<'_>>() };
            let cursor_state = QueryCursorState {
                current_byte_offset: raw_state.current_byte_offset,
            };
            (cb.0)(&cursor_state)
        }

        let mut callback_box = Box::new(ErasedCursorCallback(Box::new(callback)));
        let payload =
            ptr::from_mut::<ErasedCursorCallback<'a>>(&mut *callback_box).cast::<c_void>();
        let options = Box::new(ffi::TSQueryCursorOptions {
            payload,
            progress_callback: Some(progress_trampoline),
        });
        Self {
            options,
            _callback: callback_box,
        }
    }

    fn as_ptr(&self) -> *const ffi::TSQueryCursorOptions {
        ptr::from_ref::<ffi::TSQueryCursorOptions>(&*self.options)
    }
}

/// Reusable cursor for executing compiled [`Query`] objects over syntax tree nodes.
pub struct QueryCursor {
    raw: NonNull<ffi::TSQueryCursor>,
}

#[allow(unsafe_code)]
// SAFETY: `TSQueryCursor` owns its state and is not shared concurrently (`!Sync`).
unsafe impl Send for QueryCursor {}

impl Drop for QueryCursor {
    fn drop(&mut self) {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_cursor_delete(self.raw.as_ptr());
        }
    }
}

impl Default for QueryCursor {
    fn default() -> Self {
        Self::new()
    }
}

impl fmt::Debug for QueryCursor {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("QueryCursor")
            .field("match_limit", &self.match_limit())
            .field("did_exceed_match_limit", &self.did_exceed_match_limit())
            .finish()
    }
}

fn assert_matching_language(query: &Query, node: Node<'_>) {
    #[allow(unsafe_code)]
    let node_lang = unsafe { ffi::ts_node_language(node.raw) };
    assert_eq!(
        node_lang,
        query.language().as_raw(),
        "query language does not match syntax tree language"
    );
}

impl QueryCursor {
    /// Creates a new reusable query cursor.
    #[must_use]
    pub fn new() -> Self {
        #[allow(unsafe_code)]
        let raw = NonNull::new(unsafe { ffi::ts_query_cursor_new() })
            .expect("ts_query_cursor_new returned null");
        Self { raw }
    }

    /// Returns `true` if the last execution dropped any in-progress matches due to the match limit.
    #[must_use]
    pub fn did_exceed_match_limit(&self) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_cursor_did_exceed_match_limit(self.raw.as_ptr())
        }
    }

    /// Returns the maximum number of concurrent in-progress matches permitted by this cursor.
    #[must_use]
    pub fn match_limit(&self) -> u32 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_cursor_match_limit(self.raw.as_ptr())
        }
    }

    /// Sets the maximum number of concurrent in-progress matches permitted by this cursor.
    pub fn set_match_limit(&mut self, limit: u32) {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_cursor_set_match_limit(self.raw.as_ptr(), limit);
        }
    }

    /// Restricts query matches to those intersecting `range`. Passing `0..0` clears the byte bound.
    pub fn set_byte_range(&mut self, range: ByteRange<u32>) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_cursor_set_byte_range(self.raw.as_ptr(), range.start, range.end)
        }
    }

    /// Restricts query matches to those intersecting `start..end` points.
    pub fn set_point_range(&mut self, start: Point, end: Point) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_cursor_set_point_range(self.raw.as_ptr(), start.into(), end.into())
        }
    }

    /// Restricts query matches to those whose nodes are fully contained within `range`.
    pub fn set_containing_byte_range(&mut self, range: ByteRange<u32>) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_cursor_set_containing_byte_range(
                self.raw.as_ptr(),
                range.start,
                range.end,
            )
        }
    }

    /// Restricts query matches to those whose nodes are fully contained within `start..end` points.
    pub fn set_containing_point_range(&mut self, start: Point, end: Point) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_cursor_set_containing_point_range(
                self.raw.as_ptr(),
                start.into(),
                end.into(),
            )
        }
    }

    /// Limits the depth below `node` at which pattern roots may start matching (`None` removes the limit).
    pub fn set_max_start_depth(&mut self, max_start_depth: Option<u32>) {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_cursor_set_max_start_depth(
                self.raw.as_ptr(),
                max_start_depth.unwrap_or(u32::MAX),
            );
        }
    }

    /// Executes `query` on `node` and yields matches in match-completion order.
    #[inline]
    pub fn matches<'cursor, 'query, 'tree>(
        &'cursor mut self,
        query: &'query Query,
        node: Node<'tree>,
    ) -> QueryMatches<'cursor, 'query, 'tree> {
        assert_matching_language(query, node);
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_cursor_exec(self.raw.as_ptr(), query.raw.as_ptr(), node.raw);
        }
        QueryMatches {
            cursor: self,
            _query: query,
            _tree: PhantomData,
            _guard: None,
        }
    }

    /// Executes `query` on `node` with a progress callback checked periodically during the walk.
    pub fn matches_with_progress<'cursor, 'query, 'tree, F>(
        &'cursor mut self,
        query: &'query Query,
        node: Node<'tree>,
        progress: F,
    ) -> QueryMatches<'cursor, 'query, 'tree>
    where
        F: FnMut(&QueryCursorState) -> bool + 'cursor,
    {
        assert_matching_language(query, node);
        let guard = CursorOptionsGuard::new(progress);
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_cursor_exec_with_options(
                self.raw.as_ptr(),
                query.raw.as_ptr(),
                node.raw,
                guard.as_ptr(),
            );
        }
        QueryMatches {
            cursor: self,
            _query: query,
            _tree: PhantomData,
            _guard: Some(guard),
        }
    }

    /// Executes `query` on `node`, stopping cleanly when `flag` becomes cancelled.
    pub fn matches_with_cancellation<'cursor, 'query, 'tree>(
        &'cursor mut self,
        query: &'query Query,
        node: Node<'tree>,
        flag: &'cursor CancellationFlag,
    ) -> QueryMatches<'cursor, 'query, 'tree> {
        self.matches_with_progress(query, node, move |_| flag.is_cancelled())
    }

    /// Executes `query` on `node` and yields captures in document order.
    #[inline]
    pub fn captures<'cursor, 'query, 'tree>(
        &'cursor mut self,
        query: &'query Query,
        node: Node<'tree>,
    ) -> QueryCaptures<'cursor, 'query, 'tree> {
        assert_matching_language(query, node);
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_cursor_exec(self.raw.as_ptr(), query.raw.as_ptr(), node.raw);
        }
        QueryCaptures {
            cursor: self,
            _query: query,
            _tree: PhantomData,
            _guard: None,
        }
    }

    /// Executes `query` on `node` and yields captures in document order with a periodic progress callback.
    pub fn captures_with_progress<'cursor, 'query, 'tree, F>(
        &'cursor mut self,
        query: &'query Query,
        node: Node<'tree>,
        progress: F,
    ) -> QueryCaptures<'cursor, 'query, 'tree>
    where
        F: FnMut(&QueryCursorState) -> bool + 'cursor,
    {
        assert_matching_language(query, node);
        let guard = CursorOptionsGuard::new(progress);
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_cursor_exec_with_options(
                self.raw.as_ptr(),
                query.raw.as_ptr(),
                node.raw,
                guard.as_ptr(),
            );
        }
        QueryCaptures {
            cursor: self,
            _query: query,
            _tree: PhantomData,
            _guard: Some(guard),
        }
    }

    /// Executes `query` on `node` and yields captures in document order, stopping when `flag` is cancelled.
    pub fn captures_with_cancellation<'cursor, 'query, 'tree>(
        &'cursor mut self,
        query: &'query Query,
        node: Node<'tree>,
        flag: &'cursor CancellationFlag,
    ) -> QueryCaptures<'cursor, 'query, 'tree> {
        self.captures_with_progress(query, node, move |_| flag.is_cancelled())
    }
}

/// Lending cursor stream yielding [`QueryMatch`] results.
pub struct QueryMatches<'cursor, 'query, 'tree> {
    cursor: &'cursor mut QueryCursor,
    _query: &'query Query,
    _tree: PhantomData<Node<'tree>>,
    _guard: Option<CursorOptionsGuard<'cursor>>,
}

impl<'cursor, 'query, 'tree> QueryMatches<'cursor, 'query, 'tree> {
    /// Advances to the next match, borrowing its capture slice until the next call.
    #[inline]
    pub fn next_match(&mut self) -> Option<QueryMatch<'_, 'tree>> {
        let mut raw_match = MaybeUninit::<ffi::TSQueryMatch>::uninit();
        #[allow(unsafe_code)]
        let has_next = unsafe {
            ffi::ts_query_cursor_next_match(self.cursor.raw.as_ptr(), raw_match.as_mut_ptr())
        };
        if !has_next {
            return None;
        }
        #[allow(unsafe_code)]
        let raw_match = unsafe { raw_match.assume_init() };
        let captures = if raw_match.captures.is_null() || raw_match.capture_count == 0 {
            &[]
        } else {
            #[allow(unsafe_code)]
            unsafe {
                slice::from_raw_parts(raw_match.captures, raw_match.capture_count as usize)
            }
        };
        Some(QueryMatch {
            id: raw_match.id,
            pattern_index: raw_match.pattern_index,
            captures,
            _tree: PhantomData,
        })
    }

    /// Removes an in-progress match by `match_id` from future results.
    pub fn remove_match(&mut self, match_id: u32) {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_cursor_remove_match(self.cursor.raw.as_ptr(), match_id);
        }
    }
}

/// Lending cursor stream yielding `(QueryMatch, capture_index)` pairs in document order.
pub struct QueryCaptures<'cursor, 'query, 'tree> {
    cursor: &'cursor mut QueryCursor,
    _query: &'query Query,
    _tree: PhantomData<Node<'tree>>,
    _guard: Option<CursorOptionsGuard<'cursor>>,
}

impl<'cursor, 'query, 'tree> QueryCaptures<'cursor, 'query, 'tree> {
    /// Advances to the next capture, returning its parent match and the capture's index within `match.captures()`.
    #[inline]
    pub fn next_capture(&mut self) -> Option<(QueryMatch<'_, 'tree>, usize)> {
        let mut raw_match = MaybeUninit::<ffi::TSQueryMatch>::uninit();
        let mut capture_index: u32 = 0;
        #[allow(unsafe_code)]
        let has_next = unsafe {
            ffi::ts_query_cursor_next_capture(
                self.cursor.raw.as_ptr(),
                raw_match.as_mut_ptr(),
                &raw mut capture_index,
            )
        };
        if !has_next {
            return None;
        }
        #[allow(unsafe_code)]
        let raw_match = unsafe { raw_match.assume_init() };
        let captures = if raw_match.captures.is_null() || raw_match.capture_count == 0 {
            &[]
        } else {
            #[allow(unsafe_code)]
            unsafe {
                slice::from_raw_parts(raw_match.captures, raw_match.capture_count as usize)
            }
        };
        let query_match = QueryMatch {
            id: raw_match.id,
            pattern_index: raw_match.pattern_index,
            captures,
            _tree: PhantomData,
        };
        Some((query_match, capture_index as usize))
    }

    /// Removes an in-progress match by `match_id` from future results.
    pub fn remove_match(&mut self, match_id: u32) {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_query_cursor_remove_match(self.cursor.raw.as_ptr(), match_id);
        }
    }
}

/// Iterator over valid lookahead symbols in a given parse state of a [`Language`].
pub struct LookaheadIterator {
    raw: NonNull<ffi::TSLookaheadIterator>,
    language: Language,
}

#[allow(unsafe_code)]
// SAFETY: `TSLookaheadIterator` owns its state and holds a reference to immutable `TSLanguage`.
unsafe impl Send for LookaheadIterator {}

impl Drop for LookaheadIterator {
    fn drop(&mut self) {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_lookahead_iterator_delete(self.raw.as_ptr());
        }
    }
}

impl LookaheadIterator {
    /// Creates a new lookahead iterator for `language` at `state`, returning `None` if `state` is invalid.
    #[must_use]
    pub fn new(language: &Language, state: u16) -> Option<Self> {
        #[allow(unsafe_code)]
        let ptr = unsafe { ffi::ts_lookahead_iterator_new(language.as_raw(), state) };
        NonNull::new(ptr).map(|raw| Self {
            raw,
            language: language.clone(),
        })
    }

    /// Resets the iterator to inspect `state` in the current language.
    pub fn reset_state(&mut self, state: u16) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_lookahead_iterator_reset_state(self.raw.as_ptr(), state)
        }
    }

    /// Resets the iterator to inspect `state` in `language`.
    pub fn reset(&mut self, language: &Language, state: u16) -> bool {
        #[allow(unsafe_code)]
        let ok = unsafe {
            ffi::ts_lookahead_iterator_reset(self.raw.as_ptr(), language.as_raw(), state)
        };
        if ok {
            self.language = language.clone();
        }
        ok
    }

    /// Returns the language currently inspected by this iterator.
    #[must_use]
    pub fn language(&self) -> &Language {
        &self.language
    }

    /// Advances to the next valid symbol, returning `false` when exhausted.
    pub fn advance(&mut self) -> bool {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_lookahead_iterator_next(self.raw.as_ptr())
        }
    }

    /// Returns the current lookahead symbol id (meaningful after [`LookaheadIterator::advance`] returns `true`).
    #[must_use]
    pub fn current_symbol(&self) -> u16 {
        #[allow(unsafe_code)]
        unsafe {
            ffi::ts_lookahead_iterator_current_symbol(self.raw.as_ptr())
        }
    }

    /// Returns the current lookahead symbol name, or `None` if not positioned on a valid symbol.
    #[must_use]
    pub fn current_symbol_name(&self) -> Option<&str> {
        #[allow(unsafe_code)]
        let ptr = unsafe { ffi::ts_lookahead_iterator_current_symbol_name(self.raw.as_ptr()) };
        if ptr.is_null() {
            return None;
        }
        #[allow(unsafe_code)]
        let cstr = unsafe { CStr::from_ptr(ptr) };
        cstr.to_str().ok()
    }
}

#[cfg(test)]
mod abi_tests {
    use super::*;
    use std::mem::{align_of, offset_of, size_of};

    #[repr(C)]
    struct MingaTsAbiLayout {
        sizeof_state_id: usize,
        sizeof_symbol: usize,
        sizeof_field_id: usize,

        sizeof_input_encoding: usize,
        sizeof_symbol_type: usize,
        sizeof_log_type: usize,
        sizeof_quantifier: usize,
        sizeof_predicate_step_type: usize,
        sizeof_query_error: usize,

        sizeof_point: usize,
        offset_point_row: usize,
        offset_point_column: usize,

        sizeof_range: usize,
        offset_range_start_point: usize,
        offset_range_end_point: usize,
        offset_range_start_byte: usize,
        offset_range_end_byte: usize,

        sizeof_input: usize,
        offset_input_payload: usize,
        offset_input_read: usize,
        offset_input_encoding: usize,
        offset_input_decode: usize,

        sizeof_parse_state: usize,
        offset_parse_state_payload: usize,
        offset_parse_state_current_byte_offset: usize,
        offset_parse_state_has_error: usize,

        sizeof_parse_options: usize,
        offset_parse_options_payload: usize,
        offset_parse_options_progress_callback: usize,

        sizeof_logger: usize,
        offset_logger_payload: usize,
        offset_logger_log: usize,

        sizeof_input_edit: usize,
        offset_input_edit_start_byte: usize,
        offset_input_edit_old_end_byte: usize,
        offset_input_edit_new_end_byte: usize,
        offset_input_edit_start_point: usize,
        offset_input_edit_old_end_point: usize,
        offset_input_edit_new_end_point: usize,

        sizeof_node: usize,
        offset_node_context: usize,
        offset_node_id: usize,
        offset_node_tree: usize,

        sizeof_tree_cursor: usize,
        offset_tree_cursor_tree: usize,
        offset_tree_cursor_id: usize,
        offset_tree_cursor_context: usize,

        sizeof_query_capture: usize,
        offset_query_capture_node: usize,
        offset_query_capture_index: usize,

        sizeof_query_match: usize,
        offset_query_match_id: usize,
        offset_query_match_pattern_index: usize,
        offset_query_match_capture_count: usize,
        offset_query_match_captures: usize,

        sizeof_query_predicate_step: usize,
        offset_query_predicate_step_type: usize,
        offset_query_predicate_step_value_id: usize,

        sizeof_query_cursor_state: usize,
        offset_query_cursor_state_payload: usize,
        offset_query_cursor_state_current_byte_offset: usize,

        sizeof_query_cursor_options: usize,
        offset_query_cursor_options_payload: usize,
        offset_query_cursor_options_progress_callback: usize,

        sizeof_language_metadata: usize,
        offset_language_metadata_major_version: usize,
        offset_language_metadata_minor_version: usize,
        offset_language_metadata_patch_version: usize,
    }

    #[allow(unsafe_code)]
    unsafe extern "C" {
        fn minga_ts_abi_layout(out: *mut MingaTsAbiLayout);
    }

    #[test]
    fn ffi_abi_matches_vendored_api_h() {
        let mut c = MaybeUninit::<MingaTsAbiLayout>::uninit();
        #[allow(unsafe_code)]
        let c = unsafe {
            minga_ts_abi_layout(c.as_mut_ptr());
            c.assume_init()
        };

        assert_eq!(size_of::<ffi::TSStateId>(), c.sizeof_state_id);
        assert_eq!(size_of::<ffi::TSSymbol>(), c.sizeof_symbol);
        assert_eq!(size_of::<ffi::TSFieldId>(), c.sizeof_field_id);

        assert_eq!(size_of::<ffi::TSInputEncoding>(), c.sizeof_input_encoding);
        assert_eq!(size_of::<ffi::TSSymbolType>(), c.sizeof_symbol_type);
        assert_eq!(size_of::<ffi::TSLogType>(), c.sizeof_log_type);
        assert_eq!(size_of::<ffi::TSQuantifier>(), c.sizeof_quantifier);
        assert_eq!(
            size_of::<ffi::TSQueryPredicateStepType>(),
            c.sizeof_predicate_step_type
        );
        assert_eq!(size_of::<ffi::TSQueryError>(), c.sizeof_query_error);

        assert_eq!(size_of::<ffi::TSPoint>(), c.sizeof_point);
        assert_eq!(offset_of!(ffi::TSPoint, row), c.offset_point_row);
        assert_eq!(offset_of!(ffi::TSPoint, column), c.offset_point_column);
        assert_eq!(size_of::<Point>(), size_of::<ffi::TSPoint>());
        assert_eq!(align_of::<Point>(), align_of::<ffi::TSPoint>());

        assert_eq!(size_of::<ffi::TSRange>(), c.sizeof_range);
        assert_eq!(
            offset_of!(ffi::TSRange, start_point),
            c.offset_range_start_point
        );
        assert_eq!(
            offset_of!(ffi::TSRange, end_point),
            c.offset_range_end_point
        );
        assert_eq!(
            offset_of!(ffi::TSRange, start_byte),
            c.offset_range_start_byte
        );
        assert_eq!(offset_of!(ffi::TSRange, end_byte), c.offset_range_end_byte);
        assert_eq!(size_of::<Range>(), size_of::<ffi::TSRange>());
        assert_eq!(align_of::<Range>(), align_of::<ffi::TSRange>());

        assert_eq!(size_of::<ffi::TSInput>(), c.sizeof_input);
        assert_eq!(offset_of!(ffi::TSInput, payload), c.offset_input_payload);
        assert_eq!(offset_of!(ffi::TSInput, read), c.offset_input_read);
        assert_eq!(offset_of!(ffi::TSInput, encoding), c.offset_input_encoding);
        assert_eq!(offset_of!(ffi::TSInput, decode), c.offset_input_decode);

        assert_eq!(size_of::<ffi::TSParseState>(), c.sizeof_parse_state);
        assert_eq!(
            offset_of!(ffi::TSParseState, payload),
            c.offset_parse_state_payload
        );
        assert_eq!(
            offset_of!(ffi::TSParseState, current_byte_offset),
            c.offset_parse_state_current_byte_offset
        );
        assert_eq!(
            offset_of!(ffi::TSParseState, has_error),
            c.offset_parse_state_has_error
        );

        assert_eq!(size_of::<ffi::TSParseOptions>(), c.sizeof_parse_options);
        assert_eq!(
            offset_of!(ffi::TSParseOptions, payload),
            c.offset_parse_options_payload
        );
        assert_eq!(
            offset_of!(ffi::TSParseOptions, progress_callback),
            c.offset_parse_options_progress_callback
        );

        assert_eq!(size_of::<ffi::TSLogger>(), c.sizeof_logger);
        assert_eq!(offset_of!(ffi::TSLogger, payload), c.offset_logger_payload);
        assert_eq!(offset_of!(ffi::TSLogger, log), c.offset_logger_log);

        assert_eq!(size_of::<ffi::TSInputEdit>(), c.sizeof_input_edit);
        assert_eq!(
            offset_of!(ffi::TSInputEdit, start_byte),
            c.offset_input_edit_start_byte
        );
        assert_eq!(
            offset_of!(ffi::TSInputEdit, old_end_byte),
            c.offset_input_edit_old_end_byte
        );
        assert_eq!(
            offset_of!(ffi::TSInputEdit, new_end_byte),
            c.offset_input_edit_new_end_byte
        );
        assert_eq!(
            offset_of!(ffi::TSInputEdit, start_point),
            c.offset_input_edit_start_point
        );
        assert_eq!(
            offset_of!(ffi::TSInputEdit, old_end_point),
            c.offset_input_edit_old_end_point
        );
        assert_eq!(
            offset_of!(ffi::TSInputEdit, new_end_point),
            c.offset_input_edit_new_end_point
        );
        assert_eq!(size_of::<InputEdit>(), size_of::<ffi::TSInputEdit>());
        assert_eq!(align_of::<InputEdit>(), align_of::<ffi::TSInputEdit>());

        assert_eq!(size_of::<ffi::TSNode>(), c.sizeof_node);
        assert_eq!(offset_of!(ffi::TSNode, context), c.offset_node_context);
        assert_eq!(offset_of!(ffi::TSNode, id), c.offset_node_id);
        assert_eq!(offset_of!(ffi::TSNode, tree), c.offset_node_tree);

        assert_eq!(size_of::<ffi::TSTreeCursor>(), c.sizeof_tree_cursor);
        assert_eq!(
            offset_of!(ffi::TSTreeCursor, tree),
            c.offset_tree_cursor_tree
        );
        assert_eq!(offset_of!(ffi::TSTreeCursor, id), c.offset_tree_cursor_id);
        assert_eq!(
            offset_of!(ffi::TSTreeCursor, context),
            c.offset_tree_cursor_context
        );

        assert_eq!(size_of::<ffi::TSQueryCapture>(), c.sizeof_query_capture);
        assert_eq!(
            offset_of!(ffi::TSQueryCapture, node),
            c.offset_query_capture_node
        );
        assert_eq!(
            offset_of!(ffi::TSQueryCapture, index),
            c.offset_query_capture_index
        );

        assert_eq!(size_of::<ffi::TSQueryMatch>(), c.sizeof_query_match);
        assert_eq!(offset_of!(ffi::TSQueryMatch, id), c.offset_query_match_id);
        assert_eq!(
            offset_of!(ffi::TSQueryMatch, pattern_index),
            c.offset_query_match_pattern_index
        );
        assert_eq!(
            offset_of!(ffi::TSQueryMatch, capture_count),
            c.offset_query_match_capture_count
        );
        assert_eq!(
            offset_of!(ffi::TSQueryMatch, captures),
            c.offset_query_match_captures
        );

        assert_eq!(
            size_of::<ffi::TSQueryPredicateStep>(),
            c.sizeof_query_predicate_step
        );
        assert_eq!(
            offset_of!(ffi::TSQueryPredicateStep, step_type),
            c.offset_query_predicate_step_type
        );
        assert_eq!(
            offset_of!(ffi::TSQueryPredicateStep, value_id),
            c.offset_query_predicate_step_value_id
        );

        assert_eq!(
            size_of::<ffi::TSQueryCursorState>(),
            c.sizeof_query_cursor_state
        );
        assert_eq!(
            offset_of!(ffi::TSQueryCursorState, payload),
            c.offset_query_cursor_state_payload
        );
        assert_eq!(
            offset_of!(ffi::TSQueryCursorState, current_byte_offset),
            c.offset_query_cursor_state_current_byte_offset
        );

        assert_eq!(
            size_of::<ffi::TSQueryCursorOptions>(),
            c.sizeof_query_cursor_options
        );
        assert_eq!(
            offset_of!(ffi::TSQueryCursorOptions, payload),
            c.offset_query_cursor_options_payload
        );
        assert_eq!(
            offset_of!(ffi::TSQueryCursorOptions, progress_callback),
            c.offset_query_cursor_options_progress_callback
        );

        assert_eq!(
            size_of::<ffi::TSLanguageMetadata>(),
            c.sizeof_language_metadata
        );
        assert_eq!(
            offset_of!(ffi::TSLanguageMetadata, major_version),
            c.offset_language_metadata_major_version
        );
        assert_eq!(
            offset_of!(ffi::TSLanguageMetadata, minor_version),
            c.offset_language_metadata_minor_version
        );
        assert_eq!(
            offset_of!(ffi::TSLanguageMetadata, patch_version),
            c.offset_language_metadata_patch_version
        );
    }
}
