//! Match-item (`%` navigation), structural navigation, and syntax selection helpers.

use minga_parser_core::{
    MAX_NODE_TYPE_NAME_BYTES, MAX_PACKET_BYTES, NodeInfoPayload, Position, StructuralNavAction,
    TextRange,
};
use minga_treesitter_sys::{Node, Point, Tree};

use crate::budget::{Budget, BudgetStage};

const MAX_ANCESTOR_RANGES: usize = (MAX_PACKET_BYTES - 9) / 16;

/// Finds the structurally matching delimiter, keyword, quote, or HTML tag for `(row, col)`.
#[must_use]
pub fn find_matching_item(
    tree: &Tree,
    source: &[u8],
    language_name: Option<&str>,
    row: u32,
    col: u32,
) -> Option<Position> {
    let root = tree.root_node();
    let node = node_at_point(root, row, col)?;
    if has_comment_ancestor(node) {
        return None;
    }

    if let Some(matched) = match_string_boundary(node, source, row, col) {
        return Some(matched);
    }
    if let Some(matched) = match_html_tag(node) {
        return Some(result_for_node_start(matched));
    }

    if !has_string_ancestor_before_interpolation(node) {
        if let Some(matched) = match_bracket_token(node, source) {
            return Some(result_for_node_start(matched));
        }
        if let Some(matched) = match_keyword_token(node, source, language_name) {
            return Some(result_for_node_start(matched));
        }
    }

    None
}

/// Navigates from the deepest named node at `(row, col)` to a structural relative.
#[must_use]
pub fn structural_nav(
    tree: &Tree,
    row: u32,
    col: u32,
    action: StructuralNavAction,
) -> Option<NodeInfoPayload> {
    let root = tree.root_node();
    let node = named_node_at_point(root, row, col)?;
    let target = structural_nav_target(node, action)?;
    let start = target.start_position();
    let end = target.end_position();
    let kind_bytes = target.kind().as_bytes();
    let len = kind_bytes.len().min(MAX_NODE_TYPE_NAME_BYTES);

    Some(NodeInfoPayload {
        start_row: start.row,
        start_col: start.column,
        end_row: end.row,
        end_col: end.column,
        type_name: kind_bytes[..len].to_vec(),
    })
}

/// Collects named, non-root ranges tightest first, or no chain if stopped by a limit.
pub(crate) fn ancestor_chain(
    tree: &Tree,
    row: u32,
    col: u32,
    budget: &Budget,
) -> Option<Vec<TextRange>> {
    budget.set_stage(BudgetStage::AncestorChain);
    if budget.check() {
        return None;
    }
    let root = tree.root_node();
    let mut ranges = Vec::new();
    if let Some(target) = named_node_at_point(root, row, col) {
        // `Node::parent` searches from the root on each call. Descend once instead.
        let mut node = root;
        while node != target {
            if budget.check() {
                return None;
            }
            node = node.child_with_descendant(target)?;
            if node.is_named() {
                if ranges.len() == MAX_ANCESTOR_RANGES {
                    return None;
                }
                let start = node.start_position();
                let end = node.end_position();
                ranges.push(TextRange {
                    start_row: start.row,
                    start_col: start.column,
                    end_row: end.row,
                    end_col: end.column,
                });
            }
        }
    }
    ranges.reverse();
    if budget.check() { None } else { Some(ranges) }
}

fn node_at_point(root: Node<'_>, row: u32, col: u32) -> Option<Node<'_>> {
    let start = Point::new(row, col);
    let end = Point::new(row, col.saturating_add(1));
    root.descendant_for_point_range(start, end)
}

fn named_node_at_point(root: Node<'_>, row: u32, col: u32) -> Option<Node<'_>> {
    let start = Point::new(row, col);
    let end = Point::new(row, col.saturating_add(1));
    root.named_descendant_for_point_range(start, end)
}

fn structural_nav_target(node: Node<'_>, action: StructuralNavAction) -> Option<Node<'_>> {
    match action {
        StructuralNavAction::Parent => first_meaningful_named_parent(node),
        StructuralNavAction::FirstChild => node.named_child(0),
        StructuralNavAction::NextSibling => node.next_named_sibling(),
        StructuralNavAction::PrevSibling => node.prev_named_sibling(),
    }
}

fn first_meaningful_named_parent(node: Node<'_>) -> Option<Node<'_>> {
    let mut parent = node.parent();
    while let Some(p) = parent {
        if is_root_node(p) {
            return None;
        }
        if p.is_named() {
            return Some(p);
        }
        parent = p.parent();
    }
    None
}

fn is_root_node(node: Node<'_>) -> bool {
    node.parent().is_none()
}

fn node_text<'a>(source: &'a [u8], node: Node<'_>) -> &'a [u8] {
    let start = node.start_byte() as usize;
    let end = node.end_byte() as usize;
    if start > end || end > source.len() {
        return &[];
    }
    &source[start..end]
}

fn result_for_node_start(node: Node<'_>) -> Position {
    let point = node.start_position();
    Position {
        row: point.row,
        col: point.column,
    }
}

fn result_for_byte(source: &[u8], byte_offset: usize) -> Position {
    let point = point_for_byte(source, byte_offset);
    Position {
        row: point.row,
        col: point.column,
    }
}

fn point_for_byte(source: &[u8], byte_offset: usize) -> Point {
    let mut row = 0u32;
    let mut col = 0u32;
    let target = byte_offset.min(source.len());
    for &b in &source[..target] {
        if b == b'\n' {
            row += 1;
            col = 0;
        } else {
            col += 1;
        }
    }
    Point::new(row, col)
}

fn byte_for_point(source: &[u8], row: u32, col: u32) -> usize {
    let mut current_row = 0u32;
    let mut current_col = 0u32;
    for (i, &b) in source.iter().enumerate() {
        if current_row == row && current_col == col {
            return i;
        }
        if b == b'\n' {
            current_row += 1;
            current_col = 0;
        } else {
            current_col += 1;
        }
    }
    source.len()
}

fn has_comment_ancestor(node: Node<'_>) -> bool {
    let mut current = Some(node);
    while let Some(n) = current {
        if n.kind().contains("comment") {
            return true;
        }
        current = n.parent();
    }
    false
}

fn has_string_ancestor_before_interpolation(node: Node<'_>) -> bool {
    let mut current = Some(node);
    while let Some(n) = current {
        let typ = n.kind();
        if is_interpolation_type(typ) {
            return false;
        }
        if is_string_like_type(typ) {
            return true;
        }
        current = n.parent();
    }
    false
}

fn is_interpolation_type(typ: &str) -> bool {
    typ.contains("interpolation") || typ == "interpolated_expression"
}

fn is_string_like_type(typ: &str) -> bool {
    (typ.contains("string") && !typ.contains("content"))
        || typ.contains("heredoc")
        || typ == "char"
        || typ == "quoted_content"
}

fn match_string_boundary(node: Node<'_>, source: &[u8], row: u32, col: u32) -> Option<Position> {
    let string_node = nearest_string_like_node(node)?;
    let start = string_node.start_byte() as usize;
    let end = string_node.end_byte() as usize;
    if end <= start || end > source.len() {
        return None;
    }

    let text = &source[start..end];
    let delim_len = string_delimiter_len(text);
    if delim_len == 0 || text.len() < delim_len * 2 {
        return None;
    }

    let cursor_byte = byte_for_point(source, row, col);
    let close_start = end - delim_len;

    if cursor_byte >= start && cursor_byte < start + delim_len {
        return Some(result_for_byte(source, close_start));
    }
    if cursor_byte >= close_start && cursor_byte < end {
        return Some(result_for_byte(source, start));
    }
    None
}

fn nearest_string_like_node(node: Node<'_>) -> Option<Node<'_>> {
    let mut current = Some(node);
    while let Some(n) = current {
        let typ = n.kind();
        if is_interpolation_type(typ) {
            return None;
        }
        if is_string_content_type(typ) {
            current = n.parent();
            continue;
        }
        if is_string_like_type(typ) {
            return Some(n);
        }
        current = n.parent();
    }
    None
}

fn is_string_content_type(typ: &str) -> bool {
    typ.contains("fragment") || typ.contains("content") || typ.contains("escape")
}

fn string_delimiter_len(text: &[u8]) -> usize {
    if (text.starts_with(b"\"\"\"") && text.ends_with(b"\"\"\""))
        || (text.starts_with(b"'''") && text.ends_with(b"'''"))
    {
        return 3;
    }
    if (text.starts_with(b"\"") && text.ends_with(b"\""))
        || (text.starts_with(b"'") && text.ends_with(b"'"))
        || (text.starts_with(b"`") && text.ends_with(b"`"))
    {
        return 1;
    }
    0
}

fn match_bracket_token<'a>(node: Node<'a>, source: &[u8]) -> Option<Node<'a>> {
    let token = token_text(source, node);
    let pair = bracket_pair(token)?;
    match_sibling_token(node, pair.open, pair.close, pair.forward)
}

struct BracketPair {
    open: &'static str,
    close: &'static str,
    forward: bool,
}

fn bracket_pair(token: &[u8]) -> Option<BracketPair> {
    match token {
        b"(" => Some(BracketPair {
            open: "(",
            close: ")",
            forward: true,
        }),
        b")" => Some(BracketPair {
            open: "(",
            close: ")",
            forward: false,
        }),
        b"[" => Some(BracketPair {
            open: "[",
            close: "]",
            forward: true,
        }),
        b"]" => Some(BracketPair {
            open: "[",
            close: "]",
            forward: false,
        }),
        b"{" => Some(BracketPair {
            open: "{",
            close: "}",
            forward: true,
        }),
        b"}" => Some(BracketPair {
            open: "{",
            close: "}",
            forward: false,
        }),
        _ => None,
    }
}

fn match_sibling_token<'a>(
    node: Node<'a>,
    open: &str,
    close: &str,
    forward: bool,
) -> Option<Node<'a>> {
    let parent = node.parent()?;
    let count = parent.child_count();
    let idx = child_index(parent, node)?;
    let mut depth = 1i32;

    if forward {
        for i in (idx + 1)..count {
            let child = parent.child(i)?;
            let typ = child.kind();
            if typ == open {
                depth += 1;
            }
            if typ == close {
                depth -= 1;
                if depth == 0 {
                    return Some(child);
                }
            }
        }
    } else {
        for i in (0..idx).rev() {
            let child = parent.child(i)?;
            let typ = child.kind();
            if typ == close {
                depth += 1;
            }
            if typ == open {
                depth -= 1;
                if depth == 0 {
                    return Some(child);
                }
            }
        }
    }
    None
}

fn child_index(parent: Node<'_>, node: Node<'_>) -> Option<u32> {
    let count = parent.child_count();
    (0..count).find(|&i| parent.child(i) == Some(node))
}

fn token_text<'a>(source: &'a [u8], node: Node<'a>) -> &'a [u8] {
    let typ = node.kind();
    if !node.is_named() && typ.len() <= 8 {
        return typ.as_bytes();
    }
    let text = node_text(source, node);
    if text.len() <= 32 { text } else { &[] }
}

fn match_keyword_token<'a>(
    node: Node<'a>,
    source: &[u8],
    language_name: Option<&str>,
) -> Option<Node<'a>> {
    let allow_named_keywords = language_allows_named_match_keywords(language_name);
    if node.is_named() && !allow_named_keywords {
        return None;
    }

    let token = token_text(source, node);
    if !is_known_match_keyword(token) {
        return None;
    }

    if language_name == Some("elixir")
        && token == b"end"
        && let Some(head) = match_elixir_end_to_head(node, source)
    {
        return Some(head);
    }

    match_keyword_in_ancestors(node, source, token, allow_named_keywords)
}

fn language_allows_named_match_keywords(language_name: Option<&str>) -> bool {
    language_name == Some("elixir")
}

fn is_known_match_keyword(token: &[u8]) -> bool {
    matches!(
        token,
        b"do"
            | b"end"
            | b"fn"
            | b"def"
            | b"defp"
            | b"defmodule"
            | b"if"
            | b"unless"
            | b"begin"
            | b"case"
            | b"fi"
            | b"done"
            | b"esac"
            | b"else"
            | b"elif"
            | b"class"
            | b"module"
            | b"for"
            | b"while"
    )
}

fn match_keyword_in_ancestors<'a>(
    node: Node<'a>,
    source: &[u8],
    token: &[u8],
    allow_named_keywords: bool,
) -> Option<Node<'a>> {
    let mut parent = node.parent();
    while let Some(p) = parent {
        if let Some(matched) = match_keyword_in_node(p, source, node, token, allow_named_keywords) {
            return Some(matched);
        }
        parent = p.parent();
    }
    None
}

fn match_keyword_in_node<'a>(
    parent: Node<'a>,
    source: &[u8],
    original: Node<'a>,
    token: &[u8],
    allow_named_keywords: bool,
) -> Option<Node<'a>> {
    if token == b"if" {
        if let Some(m) = find_last_token(parent, source, original, matches_fi, allow_named_keywords)
        {
            return Some(m);
        }
        if let Some(m) =
            find_last_token(parent, source, original, matches_end, allow_named_keywords)
        {
            return Some(m);
        }
        if let Some(m) = find_last_token(
            parent,
            source,
            original,
            matches_python_else,
            allow_named_keywords,
        ) {
            return Some(m);
        }
    }
    if token == b"do" {
        if let Some(m) =
            find_last_token(parent, source, original, matches_done, allow_named_keywords)
        {
            return Some(m);
        }
        if let Some(m) =
            find_last_token(parent, source, original, matches_end, allow_named_keywords)
        {
            return Some(m);
        }
    }
    if token == b"case" {
        if let Some(m) =
            find_last_token(parent, source, original, matches_esac, allow_named_keywords)
        {
            return Some(m);
        }
        if let Some(m) =
            find_last_token(parent, source, original, matches_end, allow_named_keywords)
        {
            return Some(m);
        }
    }
    if token == b"end" {
        return find_first_token(
            parent,
            source,
            original,
            matches_end_open_keyword,
            allow_named_keywords,
        );
    }
    if token == b"fi" {
        return find_first_token(parent, source, original, matches_if, allow_named_keywords);
    }
    if token == b"done" {
        return find_first_token(parent, source, original, matches_do, allow_named_keywords);
    }
    if token == b"esac" {
        return find_first_token(parent, source, original, matches_case, allow_named_keywords);
    }
    if token == b"else" || token == b"elif" {
        return find_first_token(parent, source, original, matches_if, allow_named_keywords);
    }
    find_last_token(parent, source, original, matches_end, allow_named_keywords)
}

fn match_elixir_end_to_head<'a>(node: Node<'a>, source: &[u8]) -> Option<Node<'a>> {
    let block = node.parent()?;
    if block.kind() != "do_block" {
        return None;
    }
    let owner = block.parent()?;
    find_first_token(owner, source, block, matches_elixir_block_head, true)
}

type TokenMatcher = fn(&[u8]) -> bool;

fn find_first_token<'a>(
    node: Node<'a>,
    source: &[u8],
    skip: Node<'a>,
    matcher: TokenMatcher,
    allow_named_keywords: bool,
) -> Option<Node<'a>> {
    if node != skip && token_node_matches(node, source, matcher, allow_named_keywords) {
        return Some(node);
    }
    let count = node.child_count();
    for i in 0..count {
        let child = node.child(i)?;
        if child == skip {
            continue;
        }
        if let Some(matched) = find_first_token(child, source, skip, matcher, allow_named_keywords)
        {
            return Some(matched);
        }
    }
    None
}

fn find_last_token<'a>(
    node: Node<'a>,
    source: &[u8],
    skip: Node<'a>,
    matcher: TokenMatcher,
    allow_named_keywords: bool,
) -> Option<Node<'a>> {
    let mut result =
        if node != skip && token_node_matches(node, source, matcher, allow_named_keywords) {
            Some(node)
        } else {
            None
        };
    let count = node.child_count();
    for i in 0..count {
        let Some(child) = node.child(i) else {
            continue;
        };
        if child == skip {
            continue;
        }
        if let Some(matched) = find_last_token(child, source, skip, matcher, allow_named_keywords) {
            result = Some(matched);
        }
    }
    result
}

fn token_node_matches(
    node: Node<'_>,
    source: &[u8],
    matcher: TokenMatcher,
    allow_named_keywords: bool,
) -> bool {
    if node.is_named() && !allow_named_keywords {
        return false;
    }
    matcher(token_text(source, node))
}

fn matches_end(token: &[u8]) -> bool {
    token == b"end"
}
fn matches_done(token: &[u8]) -> bool {
    token == b"done"
}
fn matches_fi(token: &[u8]) -> bool {
    token == b"fi"
}
fn matches_esac(token: &[u8]) -> bool {
    token == b"esac"
}
fn matches_if(token: &[u8]) -> bool {
    token == b"if"
}
fn matches_do(token: &[u8]) -> bool {
    token == b"do"
}
fn matches_case(token: &[u8]) -> bool {
    token == b"case"
}
fn matches_python_else(token: &[u8]) -> bool {
    matches!(token, b"else" | b"elif")
}

fn matches_elixir_block_head(token: &[u8]) -> bool {
    matches!(
        token,
        b"def" | b"defp" | b"defmodule" | b"fn" | b"if" | b"unless" | b"case" | b"for" | b"while"
    )
}

fn matches_end_open_keyword(token: &[u8]) -> bool {
    matches_elixir_block_head(token) || matches!(token, b"do" | b"begin" | b"class" | b"module")
}

fn match_html_tag(node: Node<'_>) -> Option<Node<'_>> {
    if node.kind() != "tag_name" {
        return None;
    }
    let tag = nearest_tag_node(node)?;
    let tag_type = tag.kind();
    if tag_type == "self_closing_tag" {
        return None;
    }

    let element = tag.parent()?;
    let want_end = tag_type == "start_tag";
    for i in 0..element.child_count() {
        let child = element.child(i)?;
        let typ = child.kind();
        if want_end && typ == "end_tag" {
            return tag_name_child(child).or(Some(child));
        }
        if !want_end && typ == "start_tag" {
            return tag_name_child(child).or(Some(child));
        }
    }
    None
}

fn nearest_tag_node(node: Node<'_>) -> Option<Node<'_>> {
    let mut current = Some(node);
    while let Some(n) = current {
        let typ = n.kind();
        if matches!(typ, "start_tag" | "end_tag" | "self_closing_tag") {
            return Some(n);
        }
        if typ == "element" {
            return None;
        }
        current = n.parent();
    }
    None
}

fn tag_name_child(tag: Node<'_>) -> Option<Node<'_>> {
    for i in 0..tag.child_count() {
        let child = tag.child(i)?;
        if child.kind() == "tag_name" {
            return Some(child);
        }
    }
    None
}
