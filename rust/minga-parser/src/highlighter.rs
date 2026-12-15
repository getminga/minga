//! Tree-sitter highlighter, multi-layer injection engine, queries, and AST request handlers.

use std::cmp::Ordering;
use std::collections::HashMap;
use std::path::Path;
use std::rc::Rc;

use minga_parser_core::{
    DocumentSymbol, EditDeltaRef, FoldRange, InjectionRange, NodeInfoPayload, Position,
    StructuralNavAction, SymbolKind, TextRange, TextobjectDirection, TextobjectKind,
};
use minga_treesitter_sys::{
    BUILTIN_LANGUAGES, DynamicLanguage, InputEdit, Language, Node, Parser, Point, Query,
    QueryCursor, QueryMatch, QueryPredicateStep, Range, Tree, builtin_language,
};

use crate::budget::{Budget, BudgetStage};
use crate::line_spans::Span;
use crate::match_item;
use crate::predicates::PredicateTable;
use crate::query_loader::{self, QueryType};
use crate::textobject_queries::TextobjectQueries;
use crate::work::{Work, WorkQuery};

include!(concat!(env!("OUT_DIR"), "/language_aliases.rs"));

/// Maximum embedded injection depth below the document.
pub const MAX_INJECTION_DEPTH: u16 = 8;

/// Maximum injected layers built at depth 2 or deeper in one highlight pass.
pub const MAX_NESTED_LAYERS: usize = 10_000;

/// Budget check cadence across small hosts/layers.
const LAYERS_PER_BUDGET_CHECK: usize = 16;

/// Upper bound on a fence language label we canonicalize.
const MAX_LANG_LABEL_LEN: usize = 64;

/// Maximum dynamic grammar name length (`"tree_sitter_" + name` fits 255 bytes + NUL).
const MAX_DYNAMIC_NAME_LEN: usize = 243;

/// Number of supported textobject kinds (`TEXTOBJ_TYPE_COUNT`).
const TEXTOBJ_TYPE_COUNT: usize = 6;

const AROUND_TYPES: [&str; TEXTOBJ_TYPE_COUNT] = [
    "function.around",
    "class.around",
    "parameter.around",
    "block.around",
    "comment.around",
    "test.around",
];

/// Conceal span produced by `@conceal` captures with `#set! conceal "<text>"`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ConcealSpan {
    pub start_byte: u32,
    pub end_byte: u32,
    pub replacement: Vec<u8>,
}

/// Output of a highlight pass.
#[derive(Clone, Debug)]
pub struct HighlightResult {
    pub spans: Vec<Span>,
    pub capture_names: Vec<Vec<u8>>,
    pub conceal_spans: Vec<ConcealSpan>,
    pub injection_ranges: Vec<InjectionRange>,
}

/// Errors from parsing or highlighting.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HighlightError {
    NoLanguageSet,
    NoTree,
    NoQuery,
    ParseFailed,
    BudgetExceeded,
    QueryCompileFailed,
}

/// Errors from dynamic grammar loading (`load_grammar`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LoadGrammarError {
    NameTooLong,
    InvalidName,
    LanguageAlreadyRegistered,
    DynamicLoad(String),
}

/// Counts of kept vs freshly parsed injected layers in the last highlight.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct LayerWork {
    pub kept: u32,
    pub parsed: u32,
}

struct InjectionLayer {
    language: String,
    tree: Tree,
    bounds: Range,
    range_count: u32,
    edited: bool,
}

/// Retained injected-language trees for a single buffer (`#4487`).
#[derive(Default)]
pub struct InjectionLayers {
    layers: Vec<InjectionLayer>,
    pub last: LayerWork,
}

impl InjectionLayers {
    /// Applies one `InputEdit` to every retained injected tree and shifts its tracked bounds.
    pub fn apply_edit(&mut self, edit: &InputEdit) {
        for layer in &mut self.layers {
            if edit.start_byte <= layer.bounds.end_byte
                && edit.old_end_byte >= layer.bounds.start_byte
            {
                layer.edited = true;
            }
            layer.tree.edit(edit);
            edit_range(&mut layer.bounds, edit);
        }
    }

    /// Drops all retained injected trees.
    pub fn discard(&mut self) {
        self.layers.clear();
    }

    /// Returns the number of retained injected trees.
    #[must_use]
    pub fn count(&self) -> usize {
        self.layers.len()
    }

    /// Returns the number of retained injected trees whose root node contains a syntax error.
    #[must_use]
    pub fn error_count(&self) -> usize {
        self.layers
            .iter()
            .filter(|layer| layer.tree.root_node().has_error())
            .count()
    }

    /// Returns language names of retained layers (for testing).
    #[cfg(test)]
    pub(crate) fn layer_languages(&self) -> Vec<&str> {
        self.layers.iter().map(|l| l.language.as_str()).collect()
    }
}

struct PreviousLayer {
    language: String,
    tree: Option<Tree>,
    bounds: Range,
    range_count: u32,
    edited: bool,
}

struct PreviousLayers {
    layers: Vec<PreviousLayer>,
}

impl PreviousLayers {
    fn take(injections: Option<&mut InjectionLayers>) -> Self {
        let Some(inj) = injections else {
            return Self { layers: Vec::new() };
        };
        let old = std::mem::take(&mut inj.layers);
        inj.last = LayerWork::default();
        let layers = old
            .into_iter()
            .map(|l| PreviousLayer {
                language: l.language,
                tree: Some(l.tree),
                bounds: l.bounds,
                range_count: l.range_count,
                edited: l.edited,
            })
            .collect();
        Self { layers }
    }

    fn take_keepable(&mut self, language: &Language, name: &str, ranges: &[Range]) -> Option<Tree> {
        if ranges.is_empty() || self.layers.is_empty() {
            return None;
        }
        let first = ranges[0];
        let last = ranges[ranges.len() - 1];

        let mut low = 0usize;
        let mut high = self.layers.len();
        while low < high {
            let mid = low + (high - low) / 2;
            if self.layers[mid].bounds.start_byte < first.start_byte {
                low = mid + 1;
            } else {
                high = mid;
            }
        }

        let mut i = low;
        while i < self.layers.len() && self.layers[i].bounds.start_byte == first.start_byte {
            let layer = &mut self.layers[i];
            if !layer.edited
                && let Some(ref tree) = layer.tree
                && tree.language().as_raw() == language.as_raw()
                && layer.language == name
                && layer.range_count as usize == ranges.len()
                && layer.bounds.end_byte == last.end_byte
                && same_layer_ranges(tree, layer.bounds, ranges)
                && !tree.root_node().has_error()
            {
                return layer.tree.take();
            }
            i += 1;
        }
        None
    }
}

fn same_layer_ranges(tree: &Tree, bounds: Range, ranges: &[Range]) -> bool {
    if ranges.len() == 1 {
        return bounds == ranges[0];
    }
    let own = tree.included_ranges();
    own.as_slice() == ranges
}

fn edit_range(range: &mut Range, edit: &InputEdit) {
    if range.end_byte >= edit.old_end_byte {
        if range.end_byte != u32::MAX {
            range.end_byte = edit
                .new_end_byte
                .wrapping_add(range.end_byte - edit.old_end_byte);
            range.end_point = point_add(
                edit.new_end_point,
                point_sub(range.end_point, edit.old_end_point),
            );
            if range.end_byte < edit.new_end_byte {
                range.end_byte = u32::MAX;
                range.end_point = Point::new(u32::MAX, u32::MAX);
            }
        }
    } else if range.end_byte > edit.start_byte {
        range.end_byte = edit.start_byte;
        range.end_point = edit.start_point;
    }

    if range.start_byte >= edit.old_end_byte {
        range.start_byte = edit
            .new_end_byte
            .wrapping_add(range.start_byte - edit.old_end_byte);
        range.start_point = point_add(
            edit.new_end_point,
            point_sub(range.start_point, edit.old_end_point),
        );
        if range.start_byte < edit.new_end_byte {
            range.start_byte = u32::MAX;
            range.start_point = Point::new(u32::MAX, u32::MAX);
        }
    } else if range.start_byte > edit.start_byte {
        range.start_byte = edit.start_byte;
        range.start_point = edit.start_point;
    }
}

fn point_add(a: Point, b: Point) -> Point {
    if b.row > 0 {
        Point::new(a.row.wrapping_add(b.row), b.column)
    } else {
        Point::new(a.row, a.column.wrapping_add(b.column))
    }
}

fn point_sub(a: Point, b: Point) -> Point {
    if a.row > b.row {
        Point::new(a.row - b.row, a.column)
    } else {
        Point::new(0, a.column.wrapping_sub(b.column))
    }
}

#[derive(Clone)]
struct CachedHighlightQuery {
    query: Rc<Query>,
    predicates: Rc<PredicateTable>,
    conceal_capture_id: Option<u32>,
}

#[derive(Clone)]
struct CachedInjectionQuery {
    query: Rc<Query>,
    predicates: Rc<PredicateTable>,
}

#[derive(Clone)]
struct CachedSimpleQuery {
    query: Rc<Query>,
}

#[derive(Clone)]
struct CachedTagsQuery {
    query: Rc<Query>,
    predicates: Rc<PredicateTable>,
}

#[derive(Clone)]
struct CachedTextobjectQuery {
    queries: Rc<TextobjectQueries>,
}

struct InjectionRegion {
    first: usize,
    len: usize,
    language: String,
    pattern: u16,
    combined: bool,
    depth: u16,
}

struct LayerSpec {
    language: String,
    first: usize,
    len: usize,
    self_injected: bool,
}

struct InjectedLanguage {
    name: String,
    language: Language,
    parser: Parser,
    query: Rc<Query>,
    remap: Vec<u16>,
    predicates: Rc<PredicateTable>,
    injection_query: Option<Rc<Query>>,
    injection_predicates: Option<Rc<PredicateTable>>,
    injects_only_itself: bool,
}

struct InjectionHost<'tree> {
    root: Node<'tree>,
    query: Rc<Query>,
    predicates: Rc<PredicateTable>,
    language: String,
    skip_language: Option<String>,
    first: usize,
    len: usize,
}

struct NextHostCandidate {
    layer_idx: usize,
    lang_idx: usize,
    skip_language: Option<String>,
    first: usize,
    len: usize,
}

/// Stateful tree-sitter highlighter shared across buffers in one parser worker.
pub struct Highlighter {
    parser: Parser,
    pub tree: Option<Tree>,
    query: Option<CachedHighlightQuery>,
    injection_query: Option<CachedInjectionQuery>,
    pub fold_query: Option<Rc<Query>>,
    indent_query: Option<Rc<Query>>,
    textobjects: Option<Rc<TextobjectQueries>>,
    tags_query: Option<CachedTagsQuery>,
    indent_attempted: bool,
    textobjects_attempted: bool,
    tags_attempted: bool,
    pub current_language: Option<Language>,
    pub current_language_name: Option<String>,
    languages: HashMap<String, Language>,
    _dynamic_languages: Vec<DynamicLanguage>,
    query_cache: HashMap<String, CachedHighlightQuery>,
    injection_query_cache: HashMap<String, CachedInjectionQuery>,
    fold_query_cache: HashMap<String, CachedSimpleQuery>,
    indent_query_cache: HashMap<String, CachedSimpleQuery>,
    textobject_query_cache: HashMap<String, CachedTextobjectQuery>,
    tags_query_cache: HashMap<String, CachedTagsQuery>,
    last_highlight_span_count: usize,
    last_highlight_conceal_count: usize,
    pub budget: Budget,
    pub nested_layer_limit: usize,
    pub work: Work,
}

impl Default for Highlighter {
    fn default() -> Self {
        Self::new()
    }
}

impl Highlighter {
    /// Creates a new highlighter with all 49 compiled-in grammars registered.
    #[must_use]
    pub fn new() -> Self {
        let mut languages = HashMap::with_capacity(BUILTIN_LANGUAGES.len());
        for &name in BUILTIN_LANGUAGES {
            if let Some(lang) = builtin_language(name) {
                languages.insert(name.to_owned(), lang);
            }
        }
        Self {
            parser: Parser::new(),
            tree: None,
            query: None,
            injection_query: None,
            fold_query: None,
            indent_query: None,
            textobjects: None,
            tags_query: None,
            indent_attempted: false,
            textobjects_attempted: false,
            tags_attempted: false,
            current_language: None,
            current_language_name: None,
            languages,
            _dynamic_languages: Vec::new(),
            query_cache: HashMap::new(),
            injection_query_cache: HashMap::new(),
            fold_query_cache: HashMap::new(),
            indent_query_cache: HashMap::new(),
            textobject_query_cache: HashMap::new(),
            tags_query_cache: HashMap::new(),
            last_highlight_span_count: 0,
            last_highlight_conceal_count: 0,
            budget: Budget::new(),
            nested_layer_limit: MAX_NESTED_LAYERS,
            work: Work::default(),
        }
    }

    /// Resets benchmark work counters.
    pub fn reset_work(&mut self) {
        self.work.reset();
    }

    /// Returns all registered canonical language names.
    pub fn registered_language_names(&self) -> impl Iterator<Item = &str> {
        self.languages.keys().map(String::as_str)
    }

    /// Returns whether `name` is registered.
    #[must_use]
    pub fn has_language(&self, name: &str) -> bool {
        self.languages.contains_key(name)
    }

    /// Returns a registered language handle by name.
    #[must_use]
    pub fn registered_language(&self, name: &str) -> Option<&Language> {
        self.languages.get(name)
    }

    /// Returns whether a highlight query is currently installed.
    #[must_use]
    pub fn has_highlight_query(&self) -> bool {
        self.query.is_some()
    }

    /// Returns whether an injection query is currently installed.
    #[must_use]
    pub fn has_injection_query(&self) -> bool {
        self.injection_query.is_some()
    }

    /// Returns whether a fold query is currently installed.
    #[must_use]
    pub fn has_fold_query(&self) -> bool {
        self.fold_query.is_some()
    }

    /// Returns whether an indent query is currently installed.
    #[must_use]
    pub fn has_indent_query(&self) -> bool {
        self.indent_query.is_some()
    }

    /// Returns whether textobject queries are currently installed.
    #[must_use]
    pub fn has_textobjects(&self) -> bool {
        self.textobjects.is_some()
    }

    /// Sets the active language by name, compiling its color queries on first use.
    pub fn set_language(&mut self, name: &str) -> bool {
        let Some((reg_name, lang)) = self.languages.get_key_value(name) else {
            return false;
        };
        let reg_name = reg_name.clone();
        let lang = lang.clone();

        if self.parser.set_language(&lang).is_err() {
            if let Some(prev) = &self.current_language {
                let _ = self.parser.set_language(prev);
            }
            return false;
        }

        self.current_language = Some(lang.clone());
        self.current_language_name = Some(reg_name.clone());
        self.tree = None;

        self.cache_color_queries(&reg_name, &lang);
        self.query = self.query_cache.get(&reg_name).cloned();
        self.injection_query = self.injection_query_cache.get(&reg_name).cloned();
        self.fold_query = self
            .fold_query_cache
            .get(&reg_name)
            .map(|c| Rc::clone(&c.query));

        self.indent_query = self
            .indent_query_cache
            .get(&reg_name)
            .map(|c| Rc::clone(&c.query));
        self.textobjects = self
            .textobject_query_cache
            .get(&reg_name)
            .map(|c| Rc::clone(&c.queries));
        self.tags_query = self.tags_query_cache.get(&reg_name).cloned();
        self.indent_attempted = false;
        self.textobjects_attempted = false;
        self.tags_attempted = false;

        true
    }

    /// Pre-compiles a registered language's color queries without switching the active language.
    pub fn prepare_language(&mut self, name: &str) -> bool {
        let Some((reg_name, lang)) = self.languages.get_key_value(name) else {
            return false;
        };
        let reg_name = reg_name.clone();
        let lang = lang.clone();
        self.cache_color_queries(&reg_name, &lang);
        true
    }

    fn cache_color_queries(&mut self, name: &str, lang: &Language) {
        if !self.query_cache.contains_key(name)
            && let Some(src) = query_loader::resolve(name, QueryType::Highlights)
            && let Ok(compiled) = Query::new(lang, &src)
        {
            let predicates = Rc::new(PredicateTable::from_query(&compiled));
            let conceal_capture_id = compiled.capture_index_for_name("conceal");
            self.query_cache.insert(
                name.to_owned(),
                CachedHighlightQuery {
                    query: Rc::new(compiled),
                    predicates,
                    conceal_capture_id,
                },
            );
        }

        if !self.injection_query_cache.contains_key(name)
            && let Some(src) = query_loader::resolve(name, QueryType::Injections)
            && let Ok(compiled) = Query::new(lang, &src)
        {
            let predicates = Rc::new(PredicateTable::from_query(&compiled));
            self.injection_query_cache.insert(
                name.to_owned(),
                CachedInjectionQuery {
                    query: Rc::new(compiled),
                    predicates,
                },
            );
        }

        if !self.fold_query_cache.contains_key(name)
            && let Some(src) = query_loader::resolve(name, QueryType::Folds)
            && let Ok(compiled) = Query::new(lang, &src)
        {
            self.fold_query_cache.insert(
                name.to_owned(),
                CachedSimpleQuery {
                    query: Rc::new(compiled),
                },
            );
        }
    }

    pub fn ensure_indent_query(&mut self) {
        if self.indent_query.is_some() || self.indent_attempted {
            return;
        }
        self.indent_attempted = true;
        let (Some(name), Some(lang)) = (&self.current_language_name, &self.current_language) else {
            return;
        };
        if let Some(cached) = self.indent_query_cache.get(name) {
            self.indent_query = Some(Rc::clone(&cached.query));
            return;
        }
        if let Some(src) = query_loader::resolve(name, QueryType::Indents)
            && let Ok(compiled) = Query::new(lang, &src)
        {
            let rc = Rc::new(compiled);
            self.indent_query = Some(Rc::clone(&rc));
            self.indent_query_cache
                .insert(name.clone(), CachedSimpleQuery { query: rc });
        }
    }

    pub fn ensure_textobjects(&mut self) {
        if self.textobjects.is_some() || self.textobjects_attempted {
            return;
        }
        self.textobjects_attempted = true;
        let (Some(name), Some(lang)) = (&self.current_language_name, &self.current_language) else {
            return;
        };
        if let Some(cached) = self.textobject_query_cache.get(name) {
            self.textobjects = Some(Rc::clone(&cached.queries));
            return;
        }
        if let Some(src) = query_loader::resolve(name, QueryType::Textobjects)
            && let Ok(compiled) = TextobjectQueries::compile(lang, &src)
        {
            let rc = Rc::new(compiled);
            self.textobjects = Some(Rc::clone(&rc));
            self.textobject_query_cache
                .insert(name.clone(), CachedTextobjectQuery { queries: rc });
        }
    }

    pub fn ensure_tags_query(&mut self) {
        if self.tags_query.is_some() || self.tags_attempted {
            return;
        }
        self.tags_attempted = true;
        let (Some(name), Some(lang)) = (&self.current_language_name, &self.current_language) else {
            return;
        };
        if let Some(cached) = self.tags_query_cache.get(name) {
            self.tags_query = Some(cached.clone());
            return;
        }
        if let Some(src) = query_loader::resolve(name, QueryType::Tags)
            && let Ok(compiled) = Query::new(lang, &src)
        {
            let predicates = Rc::new(PredicateTable::from_query(&compiled));
            let entry = CachedTagsQuery {
                query: Rc::new(compiled),
                predicates,
            };
            self.tags_query = Some(entry.clone());
            self.tags_query_cache.insert(name.clone(), entry);
        }
    }

    /// Compiles and caches a custom highlight query for the active language.
    pub fn set_highlight_query(&mut self, source: &str) -> Result<(), HighlightError> {
        let lang = self
            .current_language
            .as_ref()
            .ok_or(HighlightError::NoLanguageSet)?;
        let name = self
            .current_language_name
            .as_ref()
            .ok_or(HighlightError::NoLanguageSet)?;

        if let Some(cached) = self.query_cache.get(name) {
            self.query = Some(cached.clone());
            return Ok(());
        }

        let compiled = Query::new(lang, source).map_err(|_| HighlightError::QueryCompileFailed)?;
        let predicates = Rc::new(PredicateTable::from_query(&compiled));
        let conceal_capture_id = compiled.capture_index_for_name("conceal");
        let entry = CachedHighlightQuery {
            query: Rc::new(compiled),
            predicates,
            conceal_capture_id,
        };
        self.query_cache.insert(name.clone(), entry.clone());
        self.query = Some(entry);
        Ok(())
    }

    /// Compiles and caches a custom injection query for the active language.
    pub fn set_injection_query(&mut self, source: &str) -> Result<(), HighlightError> {
        let lang = self
            .current_language
            .as_ref()
            .ok_or(HighlightError::NoLanguageSet)?;
        let name = self
            .current_language_name
            .as_ref()
            .ok_or(HighlightError::NoLanguageSet)?;

        if let Some(cached) = self.injection_query_cache.get(name) {
            self.injection_query = Some(cached.clone());
            return Ok(());
        }

        let compiled = Query::new(lang, source).map_err(|_| HighlightError::QueryCompileFailed)?;
        let predicates = Rc::new(PredicateTable::from_query(&compiled));
        let entry = CachedInjectionQuery {
            query: Rc::new(compiled),
            predicates,
        };
        self.injection_query_cache
            .insert(name.clone(), entry.clone());
        self.injection_query = Some(entry);
        Ok(())
    }

    /// Compiles and caches a custom fold query for the active language.
    pub fn set_fold_query(&mut self, source: &str) -> Result<(), HighlightError> {
        let lang = self
            .current_language
            .as_ref()
            .ok_or(HighlightError::NoLanguageSet)?;
        let name = self
            .current_language_name
            .as_ref()
            .ok_or(HighlightError::NoLanguageSet)?;

        if let Some(cached) = self.fold_query_cache.get(name) {
            self.fold_query = Some(Rc::clone(&cached.query));
            return Ok(());
        }

        let compiled = Query::new(lang, source).map_err(|_| HighlightError::QueryCompileFailed)?;
        let rc = Rc::new(compiled);
        self.fold_query_cache.insert(
            name.clone(),
            CachedSimpleQuery {
                query: Rc::clone(&rc),
            },
        );
        self.fold_query = Some(rc);
        Ok(())
    }

    /// Compiles and caches a custom indent query for the active language.
    pub fn set_indent_query(&mut self, source: &str) -> Result<(), HighlightError> {
        let lang = self
            .current_language
            .as_ref()
            .ok_or(HighlightError::NoLanguageSet)?;
        let name = self
            .current_language_name
            .as_ref()
            .ok_or(HighlightError::NoLanguageSet)?;

        if let Some(cached) = self.indent_query_cache.get(name) {
            self.indent_query = Some(Rc::clone(&cached.query));
            return Ok(());
        }

        let compiled = Query::new(lang, source).map_err(|_| HighlightError::QueryCompileFailed)?;
        let rc = Rc::new(compiled);
        self.indent_query_cache.insert(
            name.clone(),
            CachedSimpleQuery {
                query: Rc::clone(&rc),
            },
        );
        self.indent_query = Some(rc);
        Ok(())
    }

    /// Compiles and caches a custom textobject query for the active language.
    pub fn set_textobject_query(&mut self, source: &str) -> Result<(), HighlightError> {
        let lang = self
            .current_language
            .as_ref()
            .ok_or(HighlightError::NoLanguageSet)?;
        let name = self
            .current_language_name
            .as_ref()
            .ok_or(HighlightError::NoLanguageSet)?;

        if let Some(cached) = self.textobject_query_cache.get(name) {
            self.textobjects = Some(Rc::clone(&cached.queries));
            return Ok(());
        }

        let compiled = TextobjectQueries::compile(lang, source)
            .map_err(|_| HighlightError::QueryCompileFailed)?;
        let rc = Rc::new(compiled);
        self.textobject_query_cache.insert(
            name.clone(),
            CachedTextobjectQuery {
                queries: Rc::clone(&rc),
            },
        );
        self.textobjects = Some(rc);
        Ok(())
    }

    /// Compiles and caches a custom tags query for the active language.
    pub fn set_tags_query(&mut self, source: &str) -> Result<(), HighlightError> {
        let lang = self
            .current_language
            .as_ref()
            .ok_or(HighlightError::NoLanguageSet)?;
        let name = self
            .current_language_name
            .as_ref()
            .ok_or(HighlightError::NoLanguageSet)?;

        if let Some(cached) = self.tags_query_cache.get(name) {
            self.tags_query = Some(cached.clone());
            return Ok(());
        }

        let compiled = Query::new(lang, source).map_err(|_| HighlightError::QueryCompileFailed)?;
        let predicates = Rc::new(PredicateTable::from_query(&compiled));
        let entry = CachedTagsQuery {
            query: Rc::new(compiled),
            predicates,
        };
        self.tags_query_cache.insert(name.clone(), entry.clone());
        self.tags_query = Some(entry);
        Ok(())
    }

    /// Loads a dynamic grammar from `lib_path` exporting `tree_sitter_<name>`.
    pub fn load_grammar(&mut self, name: &str, lib_path: &Path) -> Result<(), LoadGrammarError> {
        if name.is_empty() {
            return Err(LoadGrammarError::InvalidName);
        }
        if name.len() > MAX_DYNAMIC_NAME_LEN {
            return Err(LoadGrammarError::NameTooLong);
        }

        let dynamic = DynamicLanguage::load(name, lib_path)
            .map_err(|err| LoadGrammarError::DynamicLoad(err.to_string()))?;
        let language = dynamic.language();
        self.register_dynamic_language(name, language)?;
        self._dynamic_languages.push(dynamic);
        Ok(())
    }

    pub(crate) fn register_dynamic_language(
        &mut self,
        name: &str,
        language: Language,
    ) -> Result<(), LoadGrammarError> {
        if let Some(existing) = self.languages.get(name) {
            if existing.as_raw() == language.as_raw() {
                return Ok(());
            }
            return Err(LoadGrammarError::LanguageAlreadyRegistered);
        }
        self.languages.insert(name.to_owned(), language);
        Ok(())
    }

    fn parse_source_with(
        budget: &Budget,
        stage: BudgetStage,
        parser: &mut Parser,
        old_tree: Option<&Tree>,
        source: &[u8],
    ) -> Result<Tree, HighlightError> {
        if !budget.active() {
            return parser
                .parse(source, old_tree)
                .ok_or(HighlightError::ParseFailed);
        }
        budget.set_stage(stage);
        if let Some(tree) = parser.parse_with_progress(source, old_tree, |_| budget.check()) {
            return Ok(tree);
        }
        parser.reset();
        if budget.is_exceeded() {
            Err(HighlightError::BudgetExceeded)
        } else {
            Err(HighlightError::ParseFailed)
        }
    }

    fn parse_source(
        &self,
        stage: BudgetStage,
        parser: &mut Parser,
        old_tree: Option<&Tree>,
        source: &[u8],
    ) -> Result<Tree, HighlightError> {
        Self::parse_source_with(&self.budget, stage, parser, old_tree, source)
    }

    /// Parses `source` from scratch, discarding any retained injected trees.
    pub fn parse_full(
        &mut self,
        source: &[u8],
        injections: Option<&mut InjectionLayers>,
    ) -> Result<(), HighlightError> {
        if let Some(inj) = injections {
            inj.discard();
        }
        self.tree = None;
        let parsed = Self::parse_source_with(
            &self.budget,
            BudgetStage::Parse,
            &mut self.parser,
            None,
            source,
        )?;
        self.tree = Some(parsed);
        Ok(())
    }

    /// Applies `edits` to the retained outer and injected trees and incrementally reparses.
    pub fn parse_incremental<'a, I>(
        &mut self,
        edits: I,
        new_source: &[u8],
        mut injections: Option<&mut InjectionLayers>,
    ) -> Result<(), HighlightError>
    where
        I: IntoIterator<Item = EditDeltaRef<'a>>,
    {
        let Some(mut old_tree) = self.tree.take() else {
            return self.parse_full(new_source, injections);
        };

        for edit in edits {
            let input_edit = InputEdit {
                start_byte: edit.start_byte,
                old_end_byte: edit.old_end_byte,
                new_end_byte: edit.new_end_byte,
                start_point: Point::new(edit.start_row, edit.start_col),
                old_end_point: Point::new(edit.old_end_row, edit.old_end_col),
                new_end_point: Point::new(edit.new_end_row, edit.new_end_col),
            };
            old_tree.edit(&input_edit);
            if let Some(inj) = injections.as_deref_mut() {
                inj.apply_edit(&input_edit);
            }
        }

        match Self::parse_source_with(
            &self.budget,
            BudgetStage::Parse,
            &mut self.parser,
            Some(&old_tree),
            new_source,
        ) {
            Ok(new_tree) => {
                self.tree = Some(new_tree);
                Ok(())
            }
            Err(HighlightError::BudgetExceeded) => {
                self.tree = Some(old_tree);
                Err(HighlightError::BudgetExceeded)
            }
            Err(_) => self.parse_full(new_source, injections),
        }
    }

    /// Runs the active highlight query without injections.
    pub fn highlight(&mut self, source: &[u8]) -> Result<HighlightResult, HighlightError> {
        let tree = self.tree.as_ref().ok_or(HighlightError::NoTree)?;
        let cached = self.query.as_ref().ok_or(HighlightError::NoQuery)?;

        let root = tree.root_node();
        let mut cursor = QueryCursor::new();
        self.work.count_cursor(WorkQuery::Highlights);

        let mut spans = Vec::with_capacity(self.last_highlight_span_count);
        let mut conceals = Vec::with_capacity(self.last_highlight_conceal_count);

        collect_outer_highlight_matches(
            &self.budget,
            &mut self.work,
            &mut cursor,
            cached,
            root,
            source,
            &mut spans,
            &mut conceals,
        );

        if self.budget.is_exceeded() {
            return Err(HighlightError::BudgetExceeded);
        }

        sort_spans(&mut spans);
        self.last_highlight_span_count = spans.len();
        self.last_highlight_conceal_count = conceals.len();

        let cap_count = cached.query.capture_count();
        let mut capture_names = Vec::with_capacity(cap_count as usize);
        for i in 0..cap_count {
            capture_names.push(
                cached
                    .query
                    .capture_name(i)
                    .unwrap_or("")
                    .as_bytes()
                    .to_vec(),
            );
        }

        Ok(HighlightResult {
            spans,
            capture_names,
            conceal_spans: conceals,
            injection_ranges: Vec::new(),
        })
    }

    /// Runs highlighting with multi-depth language injections, reusing untouched injected trees.
    pub fn highlight_with_injections(
        &mut self,
        source: &[u8],
        injections: Option<&mut InjectionLayers>,
    ) -> Result<HighlightResult, HighlightError> {
        if self.injection_query.is_none() {
            if let Some(inj) = injections {
                inj.discard();
                inj.last = LayerWork::default();
            }
            return self.highlight(source);
        }

        let outer_hl = self.query.clone().ok_or(HighlightError::NoQuery)?;
        let outer_inj = self.injection_query.clone().expect("checked is_some above");
        let outer_lang_name = self
            .current_language_name
            .clone()
            .ok_or(HighlightError::NoLanguageSet)?;
        let tree = self.tree.take().ok_or(HighlightError::NoTree)?;

        let result = self.highlight_with_injections_inner(
            &tree,
            &outer_hl,
            &outer_inj,
            &outer_lang_name,
            source,
            injections,
        );
        self.tree = Some(tree);
        result
    }

    fn highlight_with_injections_inner(
        &mut self,
        tree: &Tree,
        outer_hl: &CachedHighlightQuery,
        outer_inj: &CachedInjectionQuery,
        outer_lang_name: &str,
        source: &[u8],
        mut injections: Option<&mut InjectionLayers>,
    ) -> Result<HighlightResult, HighlightError> {
        let mut previous = PreviousLayers::take(injections.as_deref_mut());
        let root = tree.root_node();

        // Phase 1: Outer highlight.
        let mut cursor = QueryCursor::new();
        self.work.count_cursor(WorkQuery::Highlights);

        let mut spans = Vec::with_capacity(self.last_highlight_span_count);
        let mut conceals = Vec::with_capacity(self.last_highlight_conceal_count);

        collect_outer_highlight_matches(
            &self.budget,
            &mut self.work,
            &mut cursor,
            outer_hl,
            root,
            source,
            &mut spans,
            &mut conceals,
        );

        if self.budget.is_exceeded() {
            return Err(HighlightError::BudgetExceeded);
        }

        let outer_cap_count = outer_hl.query.capture_count();
        let mut name_list: Vec<Vec<u8>> = Vec::with_capacity(outer_cap_count as usize + 16);
        for i in 0..outer_cap_count {
            name_list.push(
                outer_hl
                    .query
                    .capture_name(i)
                    .unwrap_or("")
                    .as_bytes()
                    .to_vec(),
            );
        }

        // Phase 2: Injected layers, one depth at a time.
        let mut regions: Vec<InjectionRegion> = Vec::new();
        let mut region_ranges: Vec<Range> = Vec::new();
        let mut layer_ranges: Vec<Range> = Vec::new();
        let mut specs: Vec<LayerSpec> = Vec::new();

        let mut inj_cursor = QueryCursor::new();
        let mut hl_cursor = QueryCursor::new();
        let mut injected_languages: Vec<InjectedLanguage> = Vec::new();

        let mut depth_layers: [Vec<InjectionLayer>; MAX_INJECTION_DEPTH as usize] =
            Default::default();
        let mut host_candidates: Vec<NextHostCandidate> = Vec::new();
        let mut layer_work = LayerWork::default();
        let mut layers_started = 0usize;
        let mut nested_found = 0usize;

        let mut depth: u16 = 1;
        while depth <= MAX_INJECTION_DEPTH {
            specs.clear();

            if depth == 1 {
                let doc_host = InjectionHost {
                    root,
                    query: Rc::clone(&outer_inj.query),
                    predicates: Rc::clone(&outer_inj.predicates),
                    language: outer_lang_name.to_owned(),
                    skip_language: None,
                    first: 0,
                    len: 0,
                };
                if self.budget.active() {
                    self.budget.set_stage(BudgetStage::Injections);
                    if self.budget.check() {
                        return Err(HighlightError::BudgetExceeded);
                    }
                }
                let first_region = regions.len();
                self.collect_injection_regions(
                    &mut inj_cursor,
                    &doc_host,
                    None,
                    source,
                    depth,
                    &mut regions,
                    &mut region_ranges,
                )?;
                let first_spec = specs.len();
                build_layer_specs(
                    &regions[first_region..],
                    &region_ranges,
                    &mut layer_ranges,
                    &mut specs,
                );
                for spec in &mut specs[first_spec..] {
                    spec.self_injected = spec.language == doc_host.language;
                }
            } else {
                if host_candidates.is_empty() {
                    break;
                }
                let prev_depth_idx = (depth - 2) as usize;
                let prev_layers = &depth_layers[prev_depth_idx];
                for (host_index, cand) in host_candidates.iter().enumerate() {
                    if host_index.is_multiple_of(LAYERS_PER_BUDGET_CHECK) && self.budget.active() {
                        self.budget.set_stage(BudgetStage::Injections);
                        if self.budget.check() {
                            return Err(HighlightError::BudgetExceeded);
                        }
                    }
                    if nested_found >= self.nested_layer_limit {
                        break;
                    }
                    let lang = &injected_languages[cand.lang_idx];
                    let Some(ref inj_query) = lang.injection_query else {
                        continue;
                    };
                    let Some(ref inj_preds) = lang.injection_predicates else {
                        continue;
                    };
                    let host = InjectionHost {
                        root: prev_layers[cand.layer_idx].tree.root_node(),
                        query: Rc::clone(inj_query),
                        predicates: Rc::clone(inj_preds),
                        language: lang.name.clone(),
                        skip_language: cand.skip_language.clone(),
                        first: cand.first,
                        len: cand.len,
                    };
                    let host_ranges = if host.len == 0 {
                        None
                    } else {
                        Some(&layer_ranges[host.first..host.first + host.len])
                    };
                    let first_region = regions.len();
                    self.collect_injection_regions(
                        &mut inj_cursor,
                        &host,
                        host_ranges,
                        source,
                        depth,
                        &mut regions,
                        &mut region_ranges,
                    )?;
                    let first_spec = specs.len();
                    build_layer_specs(
                        &regions[first_region..],
                        &region_ranges,
                        &mut layer_ranges,
                        &mut specs,
                    );
                    for spec in &mut specs[first_spec..] {
                        spec.self_injected = spec.language == host.language;
                    }
                    nested_found += specs.len() - first_spec;
                }
                host_candidates.clear();
            }

            if specs.is_empty() {
                break;
            }

            self.resolve_injected_languages(&specs, &mut name_list, &mut injected_languages);

            let cur_depth_idx = (depth - 1) as usize;
            let cur_layers = &mut depth_layers[cur_depth_idx];

            for spec in &specs {
                if layers_started.is_multiple_of(LAYERS_PER_BUDGET_CHECK) && self.budget.active() {
                    self.budget.set_stage(BudgetStage::InjectedLayers);
                    if self.budget.check() {
                        return Err(HighlightError::BudgetExceeded);
                    }
                }
                layers_started += 1;

                let Some(lang_idx) = injected_languages
                    .iter()
                    .position(|l| l.name == spec.language)
                else {
                    continue;
                };
                let ranges = &layer_ranges[spec.first..spec.first + spec.len];
                if ranges.is_empty() {
                    continue;
                }

                let parse_started = Work::start_timer();
                let (kept, layer_tree) = if let Some(kept_tree) = previous.take_keepable(
                    &injected_languages[lang_idx].language,
                    &spec.language,
                    ranges,
                ) {
                    (true, kept_tree)
                } else {
                    let parser = &mut injected_languages[lang_idx].parser;
                    if parser.set_included_ranges(ranges).is_err() {
                        continue;
                    }
                    match self.parse_source(BudgetStage::InjectedParse, parser, None, source) {
                        Ok(t) => (false, t),
                        Err(HighlightError::BudgetExceeded) => {
                            return Err(HighlightError::BudgetExceeded);
                        }
                        Err(_) => continue,
                    }
                };

                let parse_ns = parse_started.map_or(0, |t| t.elapsed().as_nanos() as u64);
                let lang_work_slot = self.work.record_injected_layer(
                    &injected_languages[lang_idx].name,
                    ranges.len(),
                    kept,
                    parse_ns,
                );

                if kept {
                    layer_work.kept += 1;
                } else {
                    layer_work.parsed += 1;
                }

                highlight_layer(
                    &self.budget,
                    &mut self.work,
                    &mut hl_cursor,
                    &injected_languages[lang_idx],
                    &layer_tree,
                    ranges,
                    depth,
                    source,
                    &mut spans,
                    lang_work_slot,
                )?;

                let layer_idx = cur_layers.len();
                let bounds = Range {
                    start_point: ranges[0].start_point,
                    end_point: ranges[ranges.len() - 1].end_point,
                    start_byte: ranges[0].start_byte,
                    end_byte: ranges[ranges.len() - 1].end_byte,
                };
                let can_host_next = depth < MAX_INJECTION_DEPTH
                    && !(spec.self_injected && injected_languages[lang_idx].injects_only_itself)
                    && injected_languages[lang_idx].injection_query.is_some();

                cur_layers.push(InjectionLayer {
                    language: spec.language.clone(),
                    tree: layer_tree,
                    bounds,
                    range_count: ranges.len() as u32,
                    edited: false,
                });

                if can_host_next {
                    host_candidates.push(NextHostCandidate {
                        layer_idx,
                        lang_idx,
                        skip_language: if spec.self_injected {
                            Some(spec.language.clone())
                        } else {
                            None
                        },
                        first: spec.first,
                        len: spec.len,
                    });
                }
            }

            depth += 1;
        }

        if self.budget.is_exceeded() {
            return Err(HighlightError::BudgetExceeded);
        }
        self.work.add_injection_regions(regions.len());

        // Injection regions for language-at-position queries (innermost first).
        regions.sort_by_key(|a| std::cmp::Reverse(a.depth));
        let injection_ranges = regions
            .iter()
            .map(|reg| InjectionRange {
                start_byte: region_ranges[reg.first].start_byte,
                end_byte: region_ranges[reg.first + reg.len - 1].end_byte,
                language: reg.language.as_bytes().to_vec(),
            })
            .collect();

        // Phase 3: Sort and return.
        sort_spans(&mut spans);
        self.last_highlight_span_count = spans.len();
        self.last_highlight_conceal_count = conceals.len();

        if let Some(inj) = injections {
            let total_layers: usize = depth_layers.iter().map(Vec::len).sum();
            let mut flattened = Vec::with_capacity(total_layers);
            for bucket in &mut depth_layers {
                flattened.append(bucket);
            }
            flattened.sort_by_key(|a| a.bounds.start_byte);
            inj.layers = flattened;
            inj.last = layer_work;
        }

        Ok(HighlightResult {
            spans,
            capture_names: name_list,
            conceal_spans: conceals,
            injection_ranges,
        })
    }

    #[allow(clippy::too_many_arguments)]
    fn collect_injection_regions(
        &mut self,
        cursor: &mut QueryCursor,
        host: &InjectionHost<'_>,
        host_ranges: Option<&[Range]>,
        source: &[u8],
        depth: u16,
        regions: &mut Vec<InjectionRegion>,
        region_ranges: &mut Vec<Range>,
    ) -> Result<(), HighlightError> {
        let Some(content_id) = host.query.capture_index_for_name("injection.content") else {
            return Ok(());
        };
        let lang_cap_id = host.query.capture_index_for_name("injection.language");

        self.work.count_cursor(WorkQuery::Injections);
        let mut node_ranges: Vec<Range> = Vec::new();
        let budget = &self.budget;

        let mut handle_match = |query_match: QueryMatch<'_, '_>| {
            self.work
                .count_match(WorkQuery::Injections, query_match.capture_count());
            if !host.predicates.evaluate(&query_match, source) {
                return;
            }
            node_ranges.clear();
            let mut lang_from_capture: Option<&str> = None;
            for cap in query_match.captures() {
                if cap.index == content_id {
                    node_ranges.push(cap.node.range());
                } else if Some(cap.index) == lang_cap_id {
                    let start = cap.node.start_byte() as usize;
                    let end = cap.node.end_byte() as usize;
                    if end > start
                        && end <= source.len()
                        && let Ok(text) = std::str::from_utf8(&source[start..end])
                    {
                        lang_from_capture = Some(text);
                    }
                }
            }
            if node_ranges.is_empty() {
                return;
            }

            let pattern_idx = u32::from(query_match.pattern_index);
            let raw_lang_name = lang_from_capture
                .or_else(|| get_injection_language_predicate(&host.query, pattern_idx));
            let Some(raw_lang) = raw_lang_name else {
                return;
            };

            let mut lang_buf = [0u8; MAX_LANG_LABEL_LEN];
            let Some(canonical) = canonical_lang_name_lower(raw_lang, &mut lang_buf) else {
                return;
            };

            let Some((reg_name, _)) = self.languages.get_key_value(canonical) else {
                return;
            };
            if host.skip_language.as_deref() == Some(reg_name.as_str()) {
                return;
            }

            node_ranges.sort_by_key(|r| r.start_byte);
            let first = region_ranges.len();
            let dedent = injection_flag(&host.query, pattern_idx, "injection.dedent");
            append_region_ranges(region_ranges, source, &node_ranges, dedent, host_ranges);
            let len = region_ranges.len() - first;
            if len == 0 {
                return;
            }

            regions.push(InjectionRegion {
                first,
                len,
                language: reg_name.clone(),
                pattern: query_match.pattern_index,
                combined: injection_flag(&host.query, pattern_idx, "injection.combined"),
                depth,
            });
        };

        if budget.active() {
            budget.set_stage(BudgetStage::Injections);
            let mut matches =
                cursor.matches_with_progress(&host.query, host.root, |_| budget.check());
            while let Some(m) = matches.next_match() {
                handle_match(m);
            }
        } else {
            let mut matches = cursor.matches(&host.query, host.root);
            while let Some(m) = matches.next_match() {
                handle_match(m);
            }
        }

        if self.budget.is_exceeded() {
            return Err(HighlightError::BudgetExceeded);
        }
        Ok(())
    }

    fn resolve_injected_languages(
        &mut self,
        specs: &[LayerSpec],
        name_list: &mut Vec<Vec<u8>>,
        languages: &mut Vec<InjectedLanguage>,
    ) {
        let mut names: Vec<&str> = Vec::new();
        for spec in specs {
            if languages.iter().any(|l| l.name == spec.language) {
                continue;
            }
            if !names.contains(&spec.language.as_str()) {
                names.push(&spec.language);
            }
        }
        names.sort_unstable();

        for lang_name in names {
            let Some(lang) = self.languages.get(lang_name).cloned() else {
                continue;
            };
            let Some(hl_cached) = self.injected_highlight_query(lang_name, &lang) else {
                continue;
            };

            let inj_cap_count = hl_cached.query.capture_count();
            let mut remap = Vec::with_capacity(inj_cap_count as usize);
            for i in 0..inj_cap_count {
                let cap_bytes = hl_cached.query.capture_name(i).unwrap_or("").as_bytes();
                if let Some(pos) = name_list
                    .iter()
                    .position(|existing| existing.as_slice() == cap_bytes)
                {
                    remap.push(pos as u16);
                } else {
                    remap.push(name_list.len() as u16);
                    name_list.push(cap_bytes.to_vec());
                }
            }

            let inj_cached = self.injected_injection_query(lang_name, &lang);
            let mut parser = Parser::new();
            if parser.set_language(&lang).is_err() {
                continue;
            }

            let (injection_query, injection_predicates, injects_only_itself) = match inj_cached {
                Some(c) => {
                    let self_only = injects_only(&c.query, lang_name);
                    (Some(c.query), Some(c.predicates), self_only)
                }
                None => (None, None, false),
            };

            languages.push(InjectedLanguage {
                name: lang_name.to_owned(),
                language: lang,
                parser,
                query: hl_cached.query,
                remap,
                predicates: hl_cached.predicates,
                injection_query,
                injection_predicates,
                injects_only_itself,
            });
        }
    }

    fn injected_highlight_query(
        &mut self,
        lang_name: &str,
        lang: &Language,
    ) -> Option<CachedHighlightQuery> {
        if let Some(cached) = self.query_cache.get(lang_name) {
            return Some(cached.clone());
        }
        let src = query_loader::resolve(lang_name, QueryType::Highlights)?;
        let compiled = Query::new(lang, &src).ok()?;
        let predicates = Rc::new(PredicateTable::from_query(&compiled));
        let conceal_capture_id = compiled.capture_index_for_name("conceal");
        let entry = CachedHighlightQuery {
            query: Rc::new(compiled),
            predicates,
            conceal_capture_id,
        };
        self.query_cache.insert(lang_name.to_owned(), entry.clone());
        Some(entry)
    }

    fn injected_injection_query(
        &mut self,
        lang_name: &str,
        lang: &Language,
    ) -> Option<CachedInjectionQuery> {
        if let Some(cached) = self.injection_query_cache.get(lang_name) {
            return Some(cached.clone());
        }
        let src = query_loader::resolve(lang_name, QueryType::Injections)?;
        let compiled = Query::new(lang, &src).ok()?;
        let predicates = Rc::new(PredicateTable::from_query(&compiled));
        let entry = CachedInjectionQuery {
            query: Rc::new(compiled),
            predicates,
        };
        self.injection_query_cache
            .insert(lang_name.to_owned(), entry.clone());
        Some(entry)
    }

    /// Runs the fold query against the active tree.
    pub fn run_fold_query(&mut self) -> Result<Option<Vec<FoldRange>>, HighlightError> {
        let Some(ref fq) = self.fold_query else {
            return Ok(None);
        };
        let Some(ref tree) = self.tree else {
            return Ok(None);
        };

        let root = tree.root_node();
        let mut cursor = QueryCursor::new();
        self.work.count_cursor(WorkQuery::Folds);

        let mut ranges = Vec::new();
        let budget = &self.budget;

        if budget.active() {
            budget.set_stage(BudgetStage::Folds);
            let mut matches = cursor.matches_with_progress(fq, root, |_| budget.check());
            while let Some(m) = matches.next_match() {
                self.work.count_match(WorkQuery::Folds, m.capture_count());
                for cap in m.captures() {
                    let start_line = cap.node.start_position().row;
                    let end_line = cap.node.end_position().row;
                    if end_line > start_line {
                        ranges.push(FoldRange {
                            start_line,
                            end_line,
                        });
                    }
                }
            }
        } else {
            let mut matches = cursor.matches(fq, root);
            while let Some(m) = matches.next_match() {
                self.work.count_match(WorkQuery::Folds, m.capture_count());
                for cap in m.captures() {
                    let start_line = cap.node.start_position().row;
                    let end_line = cap.node.end_position().row;
                    if end_line > start_line {
                        ranges.push(FoldRange {
                            start_line,
                            end_line,
                        });
                    }
                }
            }
        }

        if self.budget.is_exceeded() {
            return Err(HighlightError::BudgetExceeded);
        }

        if ranges.is_empty() {
            Ok(None)
        } else {
            Ok(Some(ranges))
        }
    }

    /// Computes the indent delta for `line` (0-indexed) using the language's indent query.
    pub fn compute_indent(&mut self, line: u32) -> i32 {
        self.ensure_indent_query();
        let Some(ref iq) = self.indent_query else {
            return 0;
        };
        let Some(ref tree) = self.tree else {
            return 0;
        };

        let indent_id = iq.capture_index_for_name("indent");
        let outdent_id = iq.capture_index_for_name("outdent");
        if indent_id.is_none() && outdent_id.is_none() {
            return 0;
        }

        let root = tree.root_node();
        let mut cursor = QueryCursor::new();
        let context_start = line.saturating_sub(1);
        cursor.set_point_range(
            Point::new(context_start, 0),
            Point::new(line.saturating_add(1), 0),
        );

        let mut indent_count = 0i32;
        let budget = &self.budget;

        let mut accumulate = |m: QueryMatch<'_, '_>| {
            for cap in m.captures() {
                let node_start = cap.node.start_position().row;
                let node_end = cap.node.end_position().row;
                if Some(cap.index) == indent_id && node_start < line && node_end >= line {
                    indent_count += 1;
                }
                if Some(cap.index) == outdent_id && node_start == line {
                    indent_count -= 1;
                }
            }
        };

        if budget.active() {
            budget.set_stage(BudgetStage::Indent);
            let mut matches = cursor.matches_with_progress(iq, root, |_| budget.check());
            while let Some(m) = matches.next_match() {
                accumulate(m);
            }
        } else {
            let mut matches = cursor.matches(iq, root);
            while let Some(m) = matches.next_match() {
                accumulate(m);
            }
        }

        indent_count
    }

    /// Finds the smallest text object matching `capture_name` containing `(row, col)`.
    pub fn find_textobject(
        &mut self,
        source: &[u8],
        row: u32,
        col: u32,
        capture_name: &str,
    ) -> Option<TextRange> {
        self.ensure_textobjects();
        let queries = self.textobjects.as_ref()?;
        let tq = &queries.selection;
        let tree = self.tree.as_ref()?;
        let tid = tq.capture_index_for_name(capture_name)?;

        let root = tree.root_node();
        let mut cursor = QueryCursor::new();

        let mut best: Option<TextRange> = None;
        let mut best_size = u64::MAX;
        let budget = &self.budget;

        let mut inspect_match = |m: QueryMatch<'_, '_>| {
            if !queries.predicates.evaluate(&m, source) {
                return;
            }
            for cap in m.captures() {
                if cap.index != tid {
                    continue;
                }
                let start = cap.node.start_position();
                let end = cap.node.end_position();
                let cursor_after_start =
                    row > start.row || (row == start.row && col >= start.column);
                let cursor_before_end = row < end.row || (row == end.row && col <= end.column);
                if cursor_after_start && cursor_before_end {
                    let size = u64::from(cap.node.end_byte().saturating_sub(cap.node.start_byte()));
                    if size < best_size {
                        best = Some(TextRange {
                            start_row: start.row,
                            start_col: start.column,
                            end_row: end.row,
                            end_col: end.column,
                        });
                        best_size = size;
                    }
                }
            }
        };

        if budget.active() {
            budget.set_stage(BudgetStage::Textobjects);
            let mut matches = cursor.matches_with_progress(tq, root, |_| budget.check());
            while let Some(m) = matches.next_match() {
                inspect_match(m);
            }
        } else {
            let mut matches = cursor.matches(tq, root);
            while let Some(m) = matches.next_match() {
                inspect_match(m);
            }
        }

        best
    }

    /// Finds the start position of the `count`-th textobject target of `kind` in `direction`.
    pub fn find_textobject_target(
        &mut self,
        source: &[u8],
        kind: TextobjectKind,
        direction: TextobjectDirection,
        row: u32,
        col: u32,
        count: u16,
    ) -> Option<Position> {
        if count == 0 {
            return None;
        }
        if direction == TextobjectDirection::Prev && row == 0 && col == 0 {
            return None;
        }
        self.ensure_textobjects();
        let queries = self.textobjects.as_ref()?;
        let tree = self.tree.as_ref()?;
        let tq = queries.positions_query();
        let target_capture_name = AROUND_TYPES[kind.to_wire() as usize];
        let tid = tq.capture_index_for_name(target_capture_name)?;

        let root = tree.root_node();
        let mut cursor = QueryCursor::new();
        let point = Point::new(row, col);
        match direction {
            TextobjectDirection::Next => {
                cursor.set_point_range(point, Point::new(u32::MAX, u32::MAX));
            }
            TextobjectDirection::Prev => {
                cursor.set_point_range(Point::new(0, 0), point);
            }
        }
        self.work.count_cursor(WorkQuery::TextobjectPositions);

        let mut positions: Vec<Position> = Vec::new();
        let budget = &self.budget;

        let mut collect = |m: QueryMatch<'_, '_>| {
            self.work
                .count_match(WorkQuery::TextobjectPositions, m.capture_count());
            if !queries.predicates.evaluate(&m, source) {
                return;
            }
            for cap in m.captures() {
                if cap.index != tid {
                    continue;
                }
                let start = cap.node.start_position();
                positions.push(Position {
                    row: start.row,
                    col: start.column,
                });
            }
        };

        if budget.active() {
            budget.set_stage(BudgetStage::Textobjects);
            let mut matches = cursor.matches_with_progress(tq, root, |_| budget.check());
            while let Some(m) = matches.next_match() {
                collect(m);
            }
        } else {
            let mut matches = cursor.matches(tq, root);
            while let Some(m) = matches.next_match() {
                collect(m);
            }
        }

        positions.sort_unstable_by(|a, b| a.row.cmp(&b.row).then_with(|| a.col.cmp(&b.col)));
        positions.dedup();
        select_textobject_target(&positions, direction, row, col, count)
    }

    /// Collects document symbols from `@definition.*` captures in the tags query.
    pub fn collect_symbols(&mut self, source: &[u8]) -> Vec<DocumentSymbol> {
        self.ensure_tags_query();
        let Some(ref cached) = self.tags_query else {
            return Vec::new();
        };
        let Some(ref tree) = self.tree else {
            return Vec::new();
        };

        let tq = &cached.query;
        let predicates = &cached.predicates;
        let cap_count = tq.capture_count().min(128);
        let mut name_capture_id: Option<u32> = None;
        let mut cap_to_kind: [Option<SymbolKind>; 128] = [None; 128];
        let mut has_definition = false;

        for i in 0..cap_count {
            let Some(cap_name) = tq.capture_name(i) else {
                continue;
            };
            if cap_name == "name" {
                name_capture_id = Some(i);
            } else if let Some(kind) = symbol_kind_for_capture(cap_name) {
                cap_to_kind[i as usize] = Some(kind);
                has_definition = true;
            }
        }

        let Some(name_id) = name_capture_id else {
            return Vec::new();
        };
        if !has_definition {
            return Vec::new();
        }

        let root = tree.root_node();
        let mut cursor = QueryCursor::new();
        self.work.count_cursor(WorkQuery::Symbols);

        let mut symbols: Vec<DocumentSymbol> = Vec::new();
        let budget = &self.budget;

        let mut collect = |m: QueryMatch<'_, '_>| {
            self.work.count_match(WorkQuery::Symbols, m.capture_count());
            if !predicates.evaluate(&m, source) {
                return;
            }
            let Some(name_cap) = m.captures().find(|c| c.index == name_id) else {
                return;
            };
            let name_start = name_cap.node.start_byte() as usize;
            let name_end = name_cap.node.end_byte() as usize;
            if name_end <= name_start || name_end > source.len() {
                return;
            }
            let symbol_name = &source[name_start..name_end];

            for cap in m.captures() {
                let Some(Some(kind)) = cap_to_kind.get(cap.index as usize) else {
                    continue;
                };
                let start = cap.node.start_position();
                let end = cap.node.end_position();
                symbols.push(DocumentSymbol {
                    kind: *kind,
                    name: symbol_name.to_vec(),
                    start_row: start.row,
                    start_col: start.column,
                    end_row: end.row,
                    end_col: end.column,
                });
            }
        };

        if budget.active() {
            budget.set_stage(BudgetStage::Symbols);
            let mut matches = cursor.matches_with_progress(tq, root, |_| budget.check());
            while let Some(m) = matches.next_match() {
                collect(m);
            }
        } else {
            let mut matches = cursor.matches(tq, root);
            while let Some(m) = matches.next_match() {
                collect(m);
            }
        }

        symbols.sort_unstable_by(|a, b| {
            a.start_row
                .cmp(&b.start_row)
                .then_with(|| a.start_col.cmp(&b.start_col))
                .then_with(|| a.name.cmp(&b.name))
        });

        symbols
    }

    /// Finds the matching bracket, keyword, string delimiter, or HTML tag at `(row, col)`.
    #[must_use]
    pub fn find_matching_item(&self, source: &[u8], row: u32, col: u32) -> Option<Position> {
        let tree = self.tree.as_ref()?;
        match_item::find_matching_item(
            tree,
            source,
            self.current_language_name.as_deref(),
            row,
            col,
        )
    }

    /// Navigates from the deepest named node at `(row, col)` to a structural relative.
    #[must_use]
    pub fn structural_nav(
        &self,
        row: u32,
        col: u32,
        action: StructuralNavAction,
    ) -> Option<NodeInfoPayload> {
        let tree = self.tree.as_ref()?;
        match_item::structural_nav(tree, row, col, action)
    }

    /// Returns the innermost language at `byte_offset` given a buffer's sorted injection ranges.
    #[must_use]
    pub fn language_at<'a>(
        &'a self,
        injection_ranges: &'a [InjectionRange],
        byte_offset: u32,
    ) -> Option<&'a [u8]> {
        for range in injection_ranges {
            if byte_offset >= range.start_byte && byte_offset < range.end_byte {
                return Some(&range.language);
            }
        }
        self.current_language_name.as_deref().map(str::as_bytes)
    }
}

#[allow(clippy::too_many_arguments)]
fn collect_outer_highlight_matches(
    budget: &Budget,
    work: &mut Work,
    cursor: &mut QueryCursor,
    cached: &CachedHighlightQuery,
    root: Node<'_>,
    source: &[u8],
    spans: &mut Vec<Span>,
    conceals: &mut Vec<ConcealSpan>,
) {
    let mut handle = |m: QueryMatch<'_, '_>| {
        work.count_match(WorkQuery::Highlights, m.capture_count());
        if !cached.predicates.evaluate(&m, source) {
            return;
        }
        let conceal_rep = if cached.predicates.has_conceal_replacements {
            cached
                .predicates
                .get_conceal_replacement(u32::from(m.pattern_index))
        } else {
            None
        };
        for cap in m.captures() {
            let start = cap.node.start_byte();
            let end = cap.node.end_byte();
            let is_conceal = cached.conceal_capture_id == Some(cap.index);
            if is_conceal && let Some(rep) = conceal_rep {
                conceals.push(ConcealSpan {
                    start_byte: start,
                    end_byte: end,
                    replacement: rep.as_bytes().to_vec(),
                });
            } else {
                spans.push(Span {
                    start_byte: start,
                    end_byte: end,
                    capture_id: cap.index as u16,
                    pattern_index: m.pattern_index,
                    layer: 0,
                });
            }
        }
    };

    if budget.active() {
        budget.set_stage(BudgetStage::Highlights);
        let mut matches = cursor.matches_with_progress(&cached.query, root, |_| budget.check());
        while let Some(m) = matches.next_match() {
            handle(m);
        }
    } else {
        let mut matches = cursor.matches(&cached.query, root);
        while let Some(m) = matches.next_match() {
            handle(m);
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn highlight_layer(
    budget: &Budget,
    work: &mut Work,
    cursor: &mut QueryCursor,
    language: &InjectedLanguage,
    tree: &Tree,
    ranges: &[Range],
    depth: u16,
    source: &[u8],
    spans: &mut Vec<Span>,
    lang_work_slot: Option<usize>,
) -> Result<(), HighlightError> {
    let query_started = Work::start_timer();
    work.count_cursor(WorkQuery::InjectedHighlights);
    let root = tree.root_node();

    let mut handle = |m: QueryMatch<'_, '_>| {
        work.count_match(WorkQuery::InjectedHighlights, m.capture_count());
        if !language.predicates.evaluate(&m, source) {
            return;
        }
        for cap in m.captures() {
            append_layer_span(
                spans,
                ranges,
                Span {
                    start_byte: cap.node.start_byte(),
                    end_byte: cap.node.end_byte(),
                    capture_id: language.remap[cap.index as usize],
                    pattern_index: m.pattern_index,
                    layer: depth,
                },
            );
        }
    };

    if budget.active() {
        budget.set_stage(BudgetStage::InjectedHighlights);
        let mut matches = cursor.matches_with_progress(&language.query, root, |_| budget.check());
        while let Some(m) = matches.next_match() {
            handle(m);
        }
    } else {
        let mut matches = cursor.matches(&language.query, root);
        while let Some(m) = matches.next_match() {
            handle(m);
        }
    }

    if let Some(started) = query_started {
        work.record_injected_query_time(lang_work_slot, started.elapsed().as_nanos() as u64);
    }

    if budget.is_exceeded() {
        Err(HighlightError::BudgetExceeded)
    } else {
        Ok(())
    }
}

fn append_layer_span(spans: &mut Vec<Span>, ranges: &[Range], span: Span) {
    let mut i = first_range_ending_after(ranges, span.start_byte);
    while i < ranges.len() && ranges[i].start_byte < span.end_byte {
        let mut part = span;
        part.start_byte = span.start_byte.max(ranges[i].start_byte);
        part.end_byte = span.end_byte.min(ranges[i].end_byte);
        if part.end_byte > part.start_byte {
            spans.push(part);
        }
        i += 1;
    }
}

fn first_range_ending_after(ranges: &[Range], byte: u32) -> usize {
    let mut low = 0usize;
    let mut high = ranges.len();
    while low < high {
        let mid = low + (high - low) / 2;
        if ranges[mid].end_byte <= byte {
            low = mid + 1;
        } else {
            high = mid;
        }
    }
    low
}

fn clip_range(range: Range, limits: &[Range], out: &mut Vec<Range>, first: usize) {
    let mut i = first_range_ending_after(limits, range.start_byte);
    while i < limits.len() && limits[i].start_byte < range.end_byte {
        let limit = limits[i];
        let mut part = range;
        if limit.start_byte > part.start_byte {
            part.start_byte = limit.start_byte;
            part.start_point = limit.start_point;
        }
        if limit.end_byte < part.end_byte {
            part.end_byte = limit.end_byte;
            part.end_point = limit.end_point;
        }
        if part.end_byte > part.start_byte {
            append_non_overlapping(out, first, part);
        }
        i += 1;
    }
}

fn append_non_overlapping(out: &mut Vec<Range>, first: usize, range: Range) {
    if range.end_byte <= range.start_byte {
        return;
    }
    if out.len() > first && range.start_byte < out[out.len() - 1].end_byte {
        return;
    }
    out.push(range);
}

fn append_region_ranges(
    out: &mut Vec<Range>,
    source: &[u8],
    nodes: &[Range],
    dedent: bool,
    host_ranges: Option<&[Range]>,
) {
    let first = out.len();
    let indent = if dedent {
        closing_indent(source, nodes[nodes.len() - 1])
    } else {
        0
    };

    for &whole in nodes {
        if indent == 0 || (whole.end_byte as usize) > source.len() {
            match host_ranges {
                Some(limits) => clip_range(whole, limits, out, first),
                None => append_non_overlapping(out, first, whole),
            }
            continue;
        }

        let mut start = whole.start_byte;
        let mut point = whole.start_point;
        if start == 0 || source[start as usize - 1] == b'\n' {
            let skip = leading_blanks(source, start, whole.end_byte, indent);
            start += skip;
            point.column += skip;
        }
        let mut at = start as usize;
        let end = whole.end_byte as usize;
        while let Some(rel) = source[at..end].iter().position(|&b| b == b'\n') {
            let newline = at + rel;
            let part = Range {
                start_point: point,
                end_point: Point::new(point.row + 1, 0),
                start_byte: start,
                end_byte: (newline + 1) as u32,
            };
            match host_ranges {
                Some(limits) => clip_range(part, limits, out, first),
                None => append_non_overlapping(out, first, part),
            }
            let line = newline + 1;
            let skip = leading_blanks(source, line as u32, whole.end_byte, indent);
            start = line as u32 + skip;
            point = Point::new(point.row + 1, skip);
            at = start as usize;
        }
        let tail = Range {
            start_point: point,
            end_point: whole.end_point,
            start_byte: start,
            end_byte: whole.end_byte,
        };
        match host_ranges {
            Some(limits) => clip_range(tail, limits, out, first),
            None => append_non_overlapping(out, first, tail),
        }
    }
}

fn closing_indent(source: &[u8], last: Range) -> u32 {
    let start = last.start_byte as usize;
    let end = last.end_byte as usize;
    if end > source.len() || end <= start {
        return 0;
    }
    let Some(rel_nl) = source[start..end].iter().rposition(|&b| b == b'\n') else {
        return 0;
    };
    let tail = &source[start + rel_nl + 1..end];
    if tail.iter().all(|&b| b == b' ' || b == b'\t') {
        tail.len() as u32
    } else {
        0
    }
}

fn leading_blanks(source: &[u8], start: u32, end: u32, limit: u32) -> u32 {
    let mut count = 0u32;
    while count < limit
        && start + count < end
        && matches!(source[(start + count) as usize], b' ' | b'\t')
    {
        count += 1;
    }
    count
}

fn build_layer_specs(
    regions: &[InjectionRegion],
    region_ranges: &[Range],
    ranges: &mut Vec<Range>,
    specs: &mut Vec<LayerSpec>,
) {
    if regions.is_empty() {
        return;
    }
    let mut order: Vec<usize> = (0..regions.len()).collect();
    order.sort_by(|&a, &b| {
        let ra = &regions[a];
        let rb = &regions[b];
        let a_start = region_ranges[ra.first].start_byte;
        let b_start = region_ranges[rb.first].start_byte;
        let a_end = region_ranges[ra.first + ra.len - 1].end_byte;
        let b_end = region_ranges[rb.first + rb.len - 1].end_byte;
        a_start
            .cmp(&b_start)
            .then_with(|| b_end.cmp(&a_end))
            .then_with(|| ra.language.cmp(&rb.language))
    });

    struct Group {
        language: String,
        pattern: u16,
        ranges: Vec<Range>,
    }

    let mut groups: Vec<Group> = Vec::new();
    let first_spec = specs.len();
    let mut last_single: Option<&InjectionRegion> = None;

    for index in order {
        let region = &regions[index];
        let own = &region_ranges[region.first..region.first + region.len];
        if region.combined {
            if let Some(group) = groups
                .iter_mut()
                .find(|g| g.pattern == region.pattern && g.language == region.language)
            {
                group.ranges.extend_from_slice(own);
            } else {
                groups.push(Group {
                    language: region.language.clone(),
                    pattern: region.pattern,
                    ranges: own.to_vec(),
                });
            }
            continue;
        }
        if let Some(prev) = last_single
            && prev.language == region.language
            && region_ranges[prev.first..prev.first + prev.len] == *own
        {
            continue;
        }
        last_single = Some(region);
        let first = ranges.len();
        ranges.extend_from_slice(own);
        specs.push(LayerSpec {
            language: region.language.clone(),
            first,
            len: region.len,
            self_injected: false,
        });
    }

    for mut group in groups {
        group.ranges.sort_by(|a, b| {
            a.start_byte
                .cmp(&b.start_byte)
                .then_with(|| b.end_byte.cmp(&a.end_byte))
        });
        let first = ranges.len();
        let mut end = 0u32;
        for range in group.ranges {
            if ranges.len() > first && range.start_byte < end {
                continue;
            }
            end = range.end_byte;
            ranges.push(range);
        }
        let len = ranges.len() - first;
        specs.push(LayerSpec {
            language: group.language,
            first,
            len,
            self_injected: false,
        });
    }

    specs[first_spec..].sort_by(|a, b| ranges[a.first].start_byte.cmp(&ranges[b.first].start_byte));
}

fn injects_only(query: &Query, language: &str) -> bool {
    if query.capture_index_for_name("injection.language").is_some() {
        return false;
    }
    let mut buf = [0u8; MAX_LANG_LABEL_LEN];
    for pattern in 0..query.pattern_count() {
        let Some(raw) = get_injection_language_predicate(query, pattern) else {
            return false;
        };
        let Some(canonical) = canonical_lang_name_lower(raw, &mut buf) else {
            return false;
        };
        if canonical != language {
            return false;
        }
    }
    true
}

fn injection_flag(query: &Query, pattern_index: u32, key: &str) -> bool {
    let steps: Vec<QueryPredicateStep> = query.predicates_for_pattern(pattern_index).collect();
    for pair in steps.windows(2) {
        if let [
            QueryPredicateStep::String(n_id),
            QueryPredicateStep::String(k_id),
        ] = pair
            && query.string_value(*n_id) == Some("set!")
            && query.string_value(*k_id) == Some(key)
        {
            return true;
        }
    }
    false
}

fn get_injection_language_predicate(query: &Query, pattern_index: u32) -> Option<&str> {
    let steps: Vec<QueryPredicateStep> = query.predicates_for_pattern(pattern_index).collect();
    for triple in steps.windows(3) {
        if let [
            QueryPredicateStep::String(n_id),
            QueryPredicateStep::String(k_id),
            QueryPredicateStep::String(v_id),
        ] = triple
            && query.string_value(*n_id) == Some("set!")
            && query.string_value(*k_id) == Some("injection.language")
        {
            return query.string_value(*v_id);
        }
    }
    None
}

/// Resolves an injection language label (lowercasing ASCII first) via `language_aliases`.
pub(crate) fn canonical_lang_name_lower<'a>(
    raw: &str,
    buf: &'a mut [u8; MAX_LANG_LABEL_LEN],
) -> Option<&'a str> {
    let bytes = raw.as_bytes();
    if bytes.len() > buf.len() {
        return None;
    }
    buf[..bytes.len()].copy_from_slice(bytes);
    buf[..bytes.len()].make_ascii_lowercase();
    let lowered = std::str::from_utf8(&buf[..bytes.len()]).ok()?;
    for &(from, to) in ALIASES {
        if lowered == from {
            return Some(to);
        }
    }
    Some(lowered)
}

#[cfg(test)]
pub(crate) fn canonical_lang_name(name: &str) -> &str {
    for &(from, to) in ALIASES {
        if name == from {
            return to;
        }
    }
    name
}

fn sort_spans(spans: &mut [Span]) {
    if spans
        .windows(2)
        .all(|w| span_ord(&w[0], &w[1]) != Ordering::Greater)
    {
        return;
    }
    spans.sort_by(span_ord);
}

#[inline]
fn span_ord(a: &Span, b: &Span) -> Ordering {
    a.start_byte
        .cmp(&b.start_byte)
        .then_with(|| b.layer.cmp(&a.layer))
        .then_with(|| b.pattern_index.cmp(&a.pattern_index))
        .then_with(|| a.end_byte.cmp(&b.end_byte))
}

fn symbol_kind_for_capture(capture_name: &str) -> Option<SymbolKind> {
    let suffix = capture_name.strip_prefix("definition.")?;
    match suffix {
        "function" | "macro" => Some(SymbolKind::Function),
        "module" | "class" => Some(SymbolKind::Module),
        "method" => Some(SymbolKind::Method),
        "interface" | "protocol" => Some(SymbolKind::Interface),
        "test" => Some(SymbolKind::Test),
        _ => None,
    }
}

fn select_textobject_target(
    entries: &[Position],
    direction: TextobjectDirection,
    row: u32,
    col: u32,
    count: u16,
) -> Option<Position> {
    if count == 0 || entries.is_empty() {
        return None;
    }
    let steps = usize::from(count - 1);
    let idx = match direction {
        TextobjectDirection::Next => {
            let first_after = entries
                .iter()
                .position(|p| p.row > row || (p.row == row && p.col > col))?;
            (first_after + steps).min(entries.len() - 1)
        }
        TextobjectDirection::Prev => {
            let before_count = entries
                .iter()
                .take_while(|p| p.row < row || (p.row == row && p.col < col))
                .count();
            if before_count == 0 {
                return None;
            }
            let last_before = before_count - 1;
            last_before - steps.min(last_before)
        }
    };
    Some(entries[idx])
}
