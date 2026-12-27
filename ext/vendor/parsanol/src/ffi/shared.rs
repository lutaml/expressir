//! Shared FFI utilities for cross-language bindings
//!
//! This module provides a unified implementation for flattening AST nodes
//! to flat arrays that can be passed across FFI boundaries (Ruby, WASM, etc.).
//!
//! # Format
//!
//! The flat array format uses u64 values:
//!
//! | Tag | Value | Description |
//! |-----|-------|-------------|
//! | 0x00 | - | nil |
//! | 0x01 | 0 or 1 | bool |
//! | 0x02 | value | int |
//! | 0x03 | IEEE bits | float |
//! | 0x04 | offset, length | string_ref |
//! | 0x05 | ...children... 0x06 | array |
//! | 0x07 | ...key-values... 0x08 | hash |
//! | 0x09 | len, data... | hash_key |
//! | 0x0A | len, data... | inline_string |
//! | 0x0B | len, data... | symbol |

use crate::parg::export_text::TextFormat;
use crate::portable::arena::AstArena;
use crate::portable::ast::AstNode;

/// Whether a node is an empty `[:maybe]` tagged array: an absent optional,
/// which contributes zero bytes to a sequence fold.
fn is_empty_maybe(node: &AstNode, arena: &AstArena) -> bool {
    if let AstNode::Array { pool_index, length } = node {
        if *length == 1 {
            let items = arena.get_array(*pool_index as usize, *length as usize);
            if let Some(AstNode::StringRef {
                pool_index: tag_idx,
            }) = items.first()
            {
                let (tag, _, _, _) = arena.get_string_parts(*tag_idx as usize);
                return tag == ":maybe";
            }
        }
    }
    false
}

/// * A `:sequence` whose children are InputRefs (plus Nil / absent-optional /
///   empty-string zero-length gaps) collapses to one InputRef spanning them.
/// * A `:repetition` whose children are ALL InputRefs collapses the same way
///   (Ruby joins all-string repetitions into one Slice).
/// * A ZERO-LENGTH repetition result (no children, or children folding to
///   nothing) delivers ruby's `flatten_repetition` shapes: under a Named
///   wrapper's DIRECT value the tagged empty array is KEPT (ruby `[]`);
///   anywhere else it folds to the plain empty string (ruby's join).
///   Empty `:maybe` tagged arrays keep their tags: downstream flattening
///   needs them for the named-vs-unnamed distinction ([]/nil/"").
pub fn collapse_ast(node: &AstNode, arena: &mut AstArena) -> AstNode {
    collapse_ast_named(node, arena, false)
}

/// [`collapse_ast`] with ruby's `named` flag: TRUE exactly at a Named
/// wrapper's DIRECT value (shallow — children recurse unnamed, matching
/// `CanFlatten#flatten`, which threads the flag only one level).
pub fn collapse_ast_named(node: &AstNode, arena: &mut AstArena, named: bool) -> AstNode {
    match node {
        AstNode::Array { pool_index, length } => {
            let items = arena.get_array(*pool_index as usize, *length as usize);
            // map to static strs so `tag` doesn't borrow the arena
            let tag_str: Option<&'static str> = match items.first() {
                Some(AstNode::StringRef {
                    pool_index: tag_idx,
                }) => {
                    let (t, _, _, _) = arena.get_string_parts(*tag_idx as usize);
                    match t {
                        ":sequence" => Some(":sequence"),
                        ":repetition" => Some(":repetition"),
                        ":maybe" => Some(":maybe"),
                        _ => None,
                    }
                }
                _ => None,
            };

            let Some(tag) = tag_str else {
                return node.clone();
            };

            // The EMPTY repetition (rs#574): ruby's flatten_repetition
            // returns [] at a Named wrapper's direct value, the plain
            // empty string (the zero-join) everywhere else.
            if tag == ":repetition" && items.len() == 1 {
                if named {
                    return node.clone();
                }
                return arena.intern_string("");
            }

            let mut collapsed: Vec<AstNode> = Vec::with_capacity(items.len());
            let mut all_input_ref = true;
            let mut all_zero_len_gaps = true;
            let mut has_input_ref = false;
            let mut has_empty_join = false;
            let mut contiguous = true;
            let mut start: u32 = 0;
            let mut last_end: Option<u32> = None;

            for child in items.iter().skip(1) {
                let c = collapse_ast_named(child, arena, false);
                match &c {
                    AstNode::InputRef { offset, length } => {
                        if *length > 0 {
                            has_input_ref = true;
                            match last_end {
                                None => start = *offset,
                                Some(e) => {
                                    if *offset != e {
                                        contiguous = false;
                                    }
                                }
                            }
                            last_end = Some(offset + length);
                        } else {
                            // Ruby joins "" members without disturbing
                            // the run (join_string_list).
                            has_empty_join = true;
                        }
                    }
                    AstNode::StringRef { pool_index } => {
                        let (s, _, _, _) = arena.get_string_parts(*pool_index as usize);
                        if s.is_empty() {
                            has_empty_join = true;
                        } else {
                            all_input_ref = false;
                            all_zero_len_gaps = false;
                        }
                    }
                    AstNode::Nil => {
                        all_input_ref = false;
                    }
                    other if is_empty_maybe(other, arena) => {
                        all_input_ref = false;
                    }
                    _ => {
                        all_input_ref = false;
                        all_zero_len_gaps = false;
                    }
                }
                collapsed.push(c);
            }

            // :sequence folds when every child contributes only input bytes
            // (InputRefs, Nil, empty strings, or absent optionals);
            // :repetition is stricter still: only InputRefs and the empty
            // join members (Ruby keeps an array for nil members).
            let foldable = if tag == ":repetition" {
                all_input_ref && (has_input_ref || has_empty_join)
            } else {
                tag == ":sequence" && has_input_ref && all_zero_len_gaps
            };

            if foldable && contiguous {
                let length = last_end.map(|e| e - start).unwrap_or(0);
                if length == 0 {
                    // Ruby's zero-join is a PLAIN empty string (no
                    // slice/position), named or not.
                    return arena.intern_string("");
                }
                return arena.input_ref(start as usize, length as usize);
            }

            let (pool_index, length) = arena.store_tagged_array(tag, &collapsed);
            AstNode::Array { pool_index, length }
        }
        AstNode::Hash { pool_index, length } => {
            let pairs = arena.get_hash_items(*pool_index as usize, *length as usize);
            let mut refs: Vec<(&str, AstNode)> = Vec::with_capacity(pairs.len());
            for (key, value) in &pairs {
                // A hash value is the Named wrapper's DIRECT value
                // (ruby CanFlatten's named=true, shallow).
                refs.push((key.as_str(), collapse_ast_named(value, arena, true)));
            }
            let (pool_index, length) = arena.store_hash(&refs);
            AstNode::Hash { pool_index, length }
        }
        _ => node.clone(),
    }
}

// Tag constants for flat array format
/// Tag for nil values
pub const TAG_NIL: u64 = 0x00;
/// Tag for boolean values (data: 0 or 1)
pub const TAG_BOOL: u64 = 0x01;
/// Tag for integer values (data: value)
pub const TAG_INT: u64 = 0x02;
/// Tag for float values (data: IEEE bits)
pub const TAG_FLOAT: u64 = 0x03;
/// Tag for string references from input (next 2 cells: offset, length)
pub const TAG_STRING: u64 = 0x04;
/// Tag marking the start of an array
pub const TAG_ARRAY_START: u64 = 0x05;
/// Tag marking the end of an array
pub const TAG_ARRAY_END: u64 = 0x06;
/// Tag marking the start of a hash
pub const TAG_HASH_START: u64 = 0x07;
/// Tag marking the end of a hash
pub const TAG_HASH_END: u64 = 0x08;
/// Tag for hash key (next 2 cells: offset, length)
pub const TAG_HASH_KEY: u64 = 0x09;
/// Tag for inline strings (next: len, then u64 chunks of string bytes)
pub const TAG_INLINE_STRING: u64 = 0x0A;
/// Tag for symbols (next: len, then u64 chunks of symbol bytes without leading ':')
pub const TAG_SYMBOL: u64 = 0x0B;
/// Tag for repetition marker (next: items as array) - preserves array structure
pub const TAG_REPETITION: u64 = 0x0C;
/// Tag for sequence marker (next: items as array) - preserves array structure
pub const TAG_SEQUENCE: u64 = 0x0D;

/// Write a symbol to the output buffer
///
/// Symbols are encoded as: TAG_SYMBOL, len, then u64 chunks of bytes
#[inline]
pub fn write_symbol(symbol_name: &str, output: &mut Vec<u64>) {
    let bytes = symbol_name.as_bytes();
    let len = bytes.len() as u64;
    output.push(TAG_SYMBOL);
    output.push(len);

    // Write symbol bytes as u64 chunks
    let chunks = bytes.len().div_ceil(8);
    for chunk_idx in 0..chunks {
        let mut chunk: u64 = 0;
        for byte_idx in 0..8 {
            let idx = chunk_idx * 8 + byte_idx;
            if idx < bytes.len() {
                chunk |= (bytes[idx] as u64) << (byte_idx * 8);
            }
        }
        output.push(chunk);
    }
}

/// Flatten an AST node to a u64 array for FFI
///
/// This is the unified implementation used by all FFI bindings.
/// It converts an AST tree into a flat array that can be efficiently
/// passed across language boundaries.
///
/// # Arguments
///
/// * `node` - The AST node to flatten
/// * `arena` - The arena containing the AST data
/// * `_input` - The input string (unused, kept for API compatibility)
/// * `output` - The output vector to append flattened data to
///
/// # Example
///
/// ```rust,ignore
/// use parsanol::ffi::flatten_ast_to_u64;
///
/// let mut output = Vec::new();
/// flatten_ast_to_u64(&ast, &arena, &input, &mut output);
/// ```
#[allow(clippy::only_used_in_recursion)]
#[inline]
pub fn flatten_ast_to_u64(node: &AstNode, arena: &AstArena, _input: &str, output: &mut Vec<u64>) {
    match node {
        AstNode::Nil => {
            output.push(TAG_NIL);
        }
        AstNode::Bool(true) => {
            output.push(TAG_BOOL);
            output.push(1);
        }
        AstNode::Bool(false) => {
            output.push(TAG_BOOL);
            output.push(0);
        }
        AstNode::Int(n) => {
            output.push(TAG_INT);
            output.push(*n as u64);
        }
        AstNode::Float(f) => {
            output.push(TAG_FLOAT);
            output.push(f.to_bits());
        }
        AstNode::StringRef { pool_index } => {
            // StringRef points to interned strings in the arena's string pool
            // We need to write the actual string content inline
            let (s, _, _, _) = arena.get_string_parts(*pool_index as usize);
            let bytes = s.as_bytes();
            let len = bytes.len() as u64;

            // Check if this is a tag (starts with ':') - write as symbol
            if bytes.starts_with(b":") {
                // Write as symbol (without the leading ':')
                write_symbol(&s[1..], output);
            } else {
                // Regular inline string
                output.push(TAG_INLINE_STRING);
                output.push(len);

                // Write string bytes as u64 chunks (same format as hash keys)
                let chunks = bytes.len().div_ceil(8);
                for chunk_idx in 0..chunks {
                    let mut chunk: u64 = 0;
                    for byte_idx in 0..8 {
                        let idx = chunk_idx * 8 + byte_idx;
                        if idx < bytes.len() {
                            chunk |= (bytes[idx] as u64) << (byte_idx * 8);
                        }
                    }
                    output.push(chunk);
                }
            }
        }
        AstNode::InputRef { offset, length } => {
            output.push(TAG_STRING);
            output.push(*offset as u64);
            output.push(*length as u64);
        }
        AstNode::Array { pool_index, length } => {
            output.push(TAG_ARRAY_START);
            let items = arena.get_array(*pool_index as usize, *length as usize);
            for item in items {
                flatten_ast_to_u64(&item, arena, _input, output);
            }
            output.push(TAG_ARRAY_END);
        }
        AstNode::Hash { pool_index, length } => {
            output.push(TAG_HASH_START);
            let items = arena.get_hash_items(*pool_index as usize, *length as usize);
            for (key, value) in items {
                // Write hash key tag
                output.push(TAG_HASH_KEY);

                // Write key bytes as u64 chunks
                let key_bytes = key.as_bytes();
                let len = key_bytes.len() as u64;
                output.push(len);

                // Calculate number of u64 chunks needed (ceil(len / 8))
                let chunks = key_bytes.len().div_ceil(8);
                for chunk_idx in 0..chunks {
                    let mut chunk: u64 = 0;
                    for byte_idx in 0..8 {
                        let idx = chunk_idx * 8 + byte_idx;
                        if idx < key_bytes.len() {
                            chunk |= (key_bytes[idx] as u64) << (byte_idx * 8);
                        }
                    }
                    output.push(chunk);
                }

                // Write the value
                flatten_ast_to_u64(&value, arena, _input, output);
            }
            output.push(TAG_HASH_END);
        }
    }
}

/// Flatten an AST to a new `Vec<u64>`
///
/// Convenience function that creates a new vector and flattens the AST into it.
#[inline]
pub fn flatten_ast(node: &AstNode, arena: &AstArena, input: &str) -> Vec<u64> {
    let mut result = Vec::new();
    flatten_ast_to_u64(node, arena, input, &mut result);
    result
}

/// Parse and flatten in one step
///
/// Parses input with the given grammar and returns a flattened array.
/// This is the primary entry point for batch FFI operations.
///
/// Note: This does NOT apply transformation. For transformed output, use
/// `parse_and_transform_flat()` instead.
pub fn parse_to_flat(
    grammar_json: &str,
    input: &str,
) -> Result<Vec<u64>, crate::portable::ast::ParseError> {
    use crate::portable::grammar::Grammar;
    use crate::portable::parser::PortableParser;

    let grammar: Grammar = serde_json::from_str(grammar_json).map_err(|e| {
        crate::portable::ast::ParseError::InvalidGrammar {
            reason: e.to_string(),
        }
    })?;

    let mut arena = AstArena::new();
    arena.set_input(input.to_string());
    let mut parser = PortableParser::new(&grammar, input, &mut arena);

    let ast = parser.parse()?;

    Ok(flatten_ast(&ast, &arena, input))
}

/// Parse, transform, and flatten in one step
///
/// This is the recommended entry point for batch FFI operations when
/// transformation is needed (e.g., for Parslet-compatible output).
///
/// This function:
/// 1. Parses input with grammar
/// 2. Transforms AST to Parslet-compatible format using `to_parslet_compatible()`
/// 3. Flattens the transformed AST to batch format
///
/// The Ruby side can then decode the batch format without additional transformation.
pub fn parse_and_transform_flat(
    grammar_json: &str,
    input: &str,
) -> Result<Vec<u64>, crate::portable::ast::ParseError> {
    use crate::portable::grammar::Grammar;
    use crate::portable::parser::PortableParser;
    use crate::portable::parslet_transform::to_parslet_compatible;

    let grammar: Grammar = serde_json::from_str(grammar_json).map_err(|e| {
        crate::portable::ast::ParseError::InvalidGrammar {
            reason: e.to_string(),
        }
    })?;

    let mut arena = AstArena::new();
    arena.set_input(input.to_string());
    let mut parser = PortableParser::new(&grammar, input, &mut arena);

    // 1. Parse
    let raw_ast = parser.parse()?;

    // 2. Transform to Parslet-compatible format
    // Note: to_parslet_compatible takes &mut arena because it may store new nodes
    let transformed = to_parslet_compatible(&raw_ast, &mut arena, input);

    // 3. Flatten transformed AST to batch format
    Ok(flatten_ast(&transformed, &arena, input))
}

// ============================================================================
// Bindings-shape decoding: one decoder behind the wasm `applyBindings`
// export and the C ABI's `parsanol_parg_apply_bindings` (issue #906),
// so every tier accepts the same shapes and refuses the same too-deep
// ones.
// ============================================================================

/// Bound JSON container nesting before using serde's recursive Value
/// decoder. This scans structural bytes only; serde remains the JSON
/// syntax authority. The explicit budget replaces serde's implicit
/// 127-container budget for the shape bridge, allowing parser-produced
/// depth-64 trees to round-trip.
pub(crate) const MAX_SHAPE_JSON_DEPTH: usize = 512;

/// The failure of a bindings-shape decode: the structural depth budget
/// or serde's syntax error. Each FFI layer maps this to its own wire.
#[derive(Debug)]
pub(crate) enum ShapeDecodeError {
    /// The shape exceeds [`MAX_SHAPE_JSON_DEPTH`] containers; `depth`
    /// is the observed maximum.
    DepthLimit {
        /// Observed container depth.
        depth: usize,
    },
    /// The text is not valid JSON; the message is serde's.
    Invalid(String),
}

/// Scan structural bytes for the container budget. Quoted and escaped
/// delimiters are ignored; serde remains the JSON syntax authority.
fn check_shape_json_depth(input: &str) -> Result<(), usize> {
    let (mut depth, mut quoted, mut escaped) = (0usize, false, false);
    for byte in input.bytes() {
        if quoted {
            if escaped {
                escaped = false;
            } else if byte == b'\\' {
                escaped = true;
            } else if byte == b'"' {
                quoted = false;
            }
        } else {
            match byte {
                b'"' => quoted = true,
                b'[' | b'{' => {
                    depth += 1;
                    if depth > MAX_SHAPE_JSON_DEPTH {
                        return Err(depth);
                    }
                }
                b']' | b'}' => depth = depth.saturating_sub(1),
                _ => {}
            }
        }
    }
    Ok(())
}

/// Decode a bindings shape from JSON text with the explicit structural
/// budget ([`MAX_SHAPE_JSON_DEPTH`]) and serde's recursion limit lifted
/// underneath it (safe only after the explicit budget above; keep the
/// default serde guard on all unrelated JSON/artifact/model decoders).
pub(crate) fn decode_binding_shape(input: &str) -> Result<serde_json::Value, ShapeDecodeError> {
    if let Err(depth) = check_shape_json_depth(input) {
        return Err(ShapeDecodeError::DepthLimit { depth });
    }
    let mut decoder = serde_json::Deserializer::from_str(input);
    decoder.disable_recursion_limit();
    let shape = <serde_json::Value as serde::Deserialize>::deserialize(&mut decoder)
        .map_err(|error| ShapeDecodeError::Invalid(format!("Invalid shape JSON: {error}")))?;
    decoder
        .end()
        .map_err(|error| ShapeDecodeError::Invalid(format!("Invalid shape JSON: {error}")))?;
    Ok(shape)
}

// ============================================================================
// Normative text export (parsanol-rs#902): one JSON-text core behind the C
// ABI's `parsanol_parg_export_text`, the wasm `exportText` export and the
// Ruby extension's `_parg_export_text`, so every tier renders the same bytes
// and refuses in one voice.
// ============================================================================

/// The dialect's wire name: `"abnf"` (RFC 5234 with RFC 7405 strings) or
/// `"ebnf"` (the W3C XML notation).
fn text_format(name: &str) -> Result<TextFormat, String> {
    match name {
        "abnf" => Ok(TextFormat::Abnf),
        "ebnf" => Ok(TextFormat::Ebnf),
        other => Err(format!(
            "unknown text format {other:?} (supported: abnf, ebnf)"
        )),
    }
}

/// Render an artifact envelope, given as JSON text, as normative grammar
/// text. A pure function of the envelope AS GIVEN: the door verifies no
/// checksum (the loaders do), so a hand-built or foreign-baked envelope
/// renders too.
pub(crate) fn export_text_json(envelope_json: &str, format: &str) -> Result<String, String> {
    let envelope: serde_json::Value = serde_json::from_str(envelope_json)
        .map_err(|error| format!("envelope is not valid JSON: {error}"))?;
    let format = text_format(format)?;
    crate::parg::export_text::export_text_envelope(&envelope, format).map_err(|error| error.message)
}

#[cfg(test)]
mod shape_depth_tests {
    use super::*;

    #[test]
    fn structural_budget_ignores_quoted_and_escaped_delimiters() {
        assert_eq!(
            check_shape_json_depth(&format!("{}0{}", "[".repeat(512), "]".repeat(512))),
            Ok(())
        );
        assert_eq!(
            check_shape_json_depth(&format!("{}0{}", "[".repeat(513), "]".repeat(513))),
            Err(513)
        );
        assert_eq!(check_shape_json_depth(r#"{"text":"[\"{{]"}"#), Ok(()));
        assert_eq!(check_shape_json_depth("[[]] [[],[]]"), Ok(()));
    }

    #[test]
    fn decode_binding_shape_round_trips_and_reports_the_budget() {
        let shape = decode_binding_shape(r#"{"year": {"value": "1997"}}"#).expect("decodes");
        assert_eq!(shape["year"]["value"], "1997");
        match decode_binding_shape(&format!("{}0{}", "[".repeat(513), "]".repeat(513))) {
            Err(ShapeDecodeError::DepthLimit { depth }) => assert_eq!(depth, 513),
            other => panic!("expected the depth budget, got {other:?}"),
        }
        assert!(matches!(
            decode_binding_shape("{not json"),
            Err(ShapeDecodeError::Invalid(_))
        ));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_flatten_nil() {
        let arena = AstArena::new();
        let mut output = Vec::new();
        flatten_ast_to_u64(&AstNode::Nil, &arena, "", &mut output);
        assert_eq!(output, vec![TAG_NIL]);
    }

    #[test]
    fn test_flatten_bool() {
        let arena = AstArena::new();

        let mut output = Vec::new();
        flatten_ast_to_u64(&AstNode::Bool(true), &arena, "", &mut output);
        assert_eq!(output, vec![TAG_BOOL, 1]);

        let mut output = Vec::new();
        flatten_ast_to_u64(&AstNode::Bool(false), &arena, "", &mut output);
        assert_eq!(output, vec![TAG_BOOL, 0]);
    }

    #[test]
    fn test_flatten_int() {
        let arena = AstArena::new();
        let mut output = Vec::new();
        flatten_ast_to_u64(&AstNode::Int(42), &arena, "", &mut output);
        assert_eq!(output, vec![TAG_INT, 42]);
    }

    #[test]
    fn test_flatten_float() {
        let arena = AstArena::new();
        let mut output = Vec::new();
        flatten_ast_to_u64(&AstNode::Float(1.5), &arena, "", &mut output);
        assert_eq!(output[0], TAG_FLOAT);
        // Check the bits
        let bits = output[1];
        assert_eq!(f64::from_bits(bits), 1.5);
    }
}
