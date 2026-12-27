//! C ABI for Parsanol
//!
//! This module provides a stable C ABI for using parsanol from other languages
//! like Python, C++, or any language that can call C functions.
//!
//! # Overview
//!
//! The C ABI provides opaque handles to grammars and parsers, along with
//! functions for creating, using, and destroying them.
//!
//! # Example (C)
//!
//! ```c
//! #include <parsanol.h>
//!
//! int main() {
//!     // Create a grammar from JSON
//!     const char* json = "{\"root\": 0, \"atoms\": [{\"Str\": \"hello\"}]}";
//!     ParsanolGrammar* grammar = parsanol_grammar_new(json);
//!
//!     // Parse some input
//!     const char* input = "hello world";
//!     char* output = NULL;
//!     int result = parsanol_parse(grammar, input, &output);
//!
//!     if (result == 0 && output != NULL) {
//!         printf("Parse result: %s\n", output);
//!         parsanol_string_free(output);
//!     }
//!
//!     // Clean up
//!     parsanol_grammar_free(grammar);
//!     return 0;
//! }
//! ```
//!
//! # Thread Safety
//!
//! All functions in this module are thread-safe. Different threads can
//! safely use different grammars simultaneously.
//!
//! # Memory Management
//!
//! The caller is responsible for freeing all resources returned by the API:
//! - Use `parsanol_grammar_free()` to free grammars
//! - Use `parsanol_string_free()` to free strings
//! - Use `parsanol_result_free()` to free parse results
//! - Use `parsanol_parg_free()` to free the parg/mask JSON and bitmask
//!   buffers
//! - Use `parsanol_mask_free()` to free mask-emitter handles

use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int, c_ulong};
use std::ptr;

use crate::parg::export::ExportTarget;
use crate::portable::Grammar;

// ============================================================================
// Opaque Types
// ============================================================================

/// Opaque handle to a grammar
pub struct ParsanolGrammar {
    grammar: Grammar,
}

/// Opaque handle to a parse result
pub struct ParsanolResult {
    success: bool,
    end_pos: usize,
    error_message: Option<CString>,
    ast_json: Option<CString>,
}

// ============================================================================
// Error Codes
// ============================================================================

/// Success
pub const PARSANOL_OK: c_int = 0;
/// Null pointer passed
pub const PARSANOL_ERROR_NULL_POINTER: c_int = -1;
/// Invalid JSON
pub const PARSANOL_ERROR_INVALID_JSON: c_int = -2;
/// Parse failed
pub const PARSANOL_ERROR_PARSE_FAILED: c_int = -3;
/// Out of memory
pub const PARSANOL_ERROR_OUT_OF_MEMORY: c_int = -4;
/// Invalid grammar
pub const PARSANOL_ERROR_INVALID_GRAMMAR: c_int = -5;

// ============================================================================
// Grammar Functions
// ============================================================================

/// Create a new grammar from JSON
///
/// The JSON format is:
/// ```json
/// {
///     "root": 0,
///     "atoms": [
///         {"Str": {"pattern": "hello"}},
///         {"Re": {"pattern": "[0-9]+"}},
///         {"Sequence": {"atoms": [0, 1]}},
///         {"Alternative": {"atoms": [0, 1]}},
///         {"Repetition": {"atom": 0, "min": 0, "max": null}},
///         {"Named": {"name": "value", "atom": 0}},
///         {"Entity": {"atom": 0}},
///         {"Lookahead": {"atom": 0, "positive": true}},
///         {"Cut": null},
///         {"Ignore": {"atom": 0}},
///         {"Custom": {"id": 100}}
///     ]
/// }
/// ```
///
/// # Safety
///
/// - `json` must be a valid null-terminated C string
/// - The returned pointer must be freed with `parsanol_grammar_free`
#[no_mangle]
pub unsafe extern "C" fn parsanol_grammar_new(json: *const c_char) -> *mut ParsanolGrammar {
    if json.is_null() {
        return ptr::null_mut();
    }

    let json_str = match CStr::from_ptr(json).to_str() {
        Ok(s) => s,
        Err(_) => return ptr::null_mut(),
    };

    let grammar = match Grammar::from_json(json_str) {
        Ok(g) => g,
        Err(_) => return ptr::null_mut(),
    };

    let boxed = Box::new(ParsanolGrammar { grammar });
    Box::into_raw(boxed)
}

/// Create a new grammar from JSON and return an error code
///
/// This is similar to `parsanol_grammar_new` but provides error details.
///
/// # Safety
///
/// - `json` must be a valid null-terminated C string
/// - `grammar_out` must be a valid pointer to a `ParsanolGrammar*`
/// - The returned pointer in `grammar_out` must be freed with `parsanol_grammar_free`
#[no_mangle]
pub unsafe extern "C" fn parsanol_grammar_new_with_error(
    json: *const c_char,
    grammar_out: *mut *mut ParsanolGrammar,
) -> c_int {
    if json.is_null() || grammar_out.is_null() {
        return PARSANOL_ERROR_NULL_POINTER;
    }

    let json_str = match CStr::from_ptr(json).to_str() {
        Ok(s) => s,
        Err(_) => return PARSANOL_ERROR_INVALID_JSON,
    };

    let grammar = match Grammar::from_json(json_str) {
        Ok(g) => g,
        Err(_) => return PARSANOL_ERROR_INVALID_JSON,
    };

    let boxed = Box::new(ParsanolGrammar { grammar });
    *grammar_out = Box::into_raw(boxed);
    PARSANOL_OK
}

/// Free a grammar
///
/// # Safety
///
/// - `grammar` must be a valid pointer returned by `parsanol_grammar_new`
/// - The pointer must not be used after this call
#[no_mangle]
pub unsafe extern "C" fn parsanol_grammar_free(grammar: *mut ParsanolGrammar) {
    if !grammar.is_null() {
        let _ = Box::from_raw(grammar);
    }
}

/// Get the number of atoms in a grammar
///
/// # Safety
///
/// - `grammar` must be a valid pointer returned by `parsanol_grammar_new`
#[no_mangle]
pub unsafe extern "C" fn parsanol_grammar_atom_count(grammar: *const ParsanolGrammar) -> c_ulong {
    if grammar.is_null() {
        return 0;
    }

    let grammar = &*grammar;
    grammar.grammar.atoms.len() as c_ulong
}

/// Get the root atom index
///
/// # Safety
///
/// - `grammar` must be a valid pointer returned by `parsanol_grammar_new`
#[no_mangle]
pub unsafe extern "C" fn parsanol_grammar_root(grammar: *const ParsanolGrammar) -> c_ulong {
    if grammar.is_null() {
        return 0;
    }

    let grammar = &*grammar;
    grammar.grammar.root as c_ulong
}

// ============================================================================
// Parsing Functions
// ============================================================================

/// Parse input using a grammar
///
/// # Safety
///
/// - `grammar` must be a valid pointer returned by `parsanol_grammar_new`
/// - `input` must be a valid null-terminated C string
/// - `result_out` must be a valid pointer to a `ParsanolResult*`
/// - The returned pointer in `result_out` must be freed with `parsanol_result_free`
#[no_mangle]
pub unsafe extern "C" fn parsanol_parse(
    grammar: *const ParsanolGrammar,
    input: *const c_char,
    result_out: *mut *mut ParsanolResult,
) -> c_int {
    if grammar.is_null() || input.is_null() || result_out.is_null() {
        return PARSANOL_ERROR_NULL_POINTER;
    }

    let grammar_ref = &*grammar;
    let input_str = match CStr::from_ptr(input).to_str() {
        Ok(s) => s,
        Err(_) => return PARSANOL_ERROR_PARSE_FAILED,
    };

    let parse_result = grammar_ref.grammar.parse_with_pos(input_str);

    let result = match parse_result {
        Ok(ast_result) => {
            // Serialize AST to JSON
            let ast_json = serde_json::to_string(&ast_result.value).ok();
            let ast_cstring = ast_json.and_then(|j| CString::new(j).ok());

            ParsanolResult {
                success: true,
                end_pos: ast_result.end_pos,
                error_message: None,
                ast_json: ast_cstring,
            }
        }
        Err(e) => {
            let error_msg = format!("{}", e);
            let error_cstring = CString::new(error_msg).ok();

            ParsanolResult {
                success: false,
                end_pos: 0,
                error_message: error_cstring,
                ast_json: None,
            }
        }
    };

    let boxed = Box::new(result);
    *result_out = Box::into_raw(boxed);
    PARSANOL_OK
}

/// Parse input and return only success/failure
///
/// This is a simpler API for cases where you don't need the AST.
///
/// # Safety
///
/// - `grammar` must be a valid pointer returned by `parsanol_grammar_new`
/// - `input` must be a valid null-terminated C string
#[no_mangle]
pub unsafe extern "C" fn parsanol_parse_simple(
    grammar: *const ParsanolGrammar,
    input: *const c_char,
) -> c_int {
    if grammar.is_null() || input.is_null() {
        return PARSANOL_ERROR_NULL_POINTER;
    }

    let grammar_ref = &*grammar;
    let input_str = match CStr::from_ptr(input).to_str() {
        Ok(s) => s,
        Err(_) => return PARSANOL_ERROR_PARSE_FAILED,
    };

    match grammar_ref.grammar.parse(input_str) {
        Ok(_) => PARSANOL_OK,
        Err(_) => PARSANOL_ERROR_PARSE_FAILED,
    }
}

/// Parse input and return end position
///
/// Returns the position after the matched content, or -1 on failure.
///
/// # Safety
///
/// - `grammar` must be a valid pointer returned by `parsanol_grammar_new`
/// - `input` must be a valid null-terminated C string
#[no_mangle]
pub unsafe extern "C" fn parsanol_parse_end_pos(
    grammar: *const ParsanolGrammar,
    input: *const c_char,
) -> c_int {
    if grammar.is_null() || input.is_null() {
        return PARSANOL_ERROR_NULL_POINTER;
    }

    let grammar_ref = &*grammar;
    let input_str = match CStr::from_ptr(input).to_str() {
        Ok(s) => s,
        Err(_) => return PARSANOL_ERROR_PARSE_FAILED,
    };

    match grammar_ref.grammar.parse_with_pos(input_str) {
        Ok(result) => result.end_pos as c_int,
        Err(_) => PARSANOL_ERROR_PARSE_FAILED,
    }
}

// ============================================================================
// Result Functions
// ============================================================================

/// Check if a parse result was successful
///
/// # Safety
///
/// - `result` must be a valid pointer returned by `parsanol_parse`
#[no_mangle]
pub unsafe extern "C" fn parsanol_result_success(result: *const ParsanolResult) -> c_int {
    if result.is_null() {
        return 0;
    }

    let result = &*result;
    if result.success {
        1
    } else {
        0
    }
}

/// Get the end position from a parse result
///
/// # Safety
///
/// - `result` must be a valid pointer returned by `parsanol_parse`
#[no_mangle]
pub unsafe extern "C" fn parsanol_result_end_pos(result: *const ParsanolResult) -> c_ulong {
    if result.is_null() {
        return 0;
    }

    let result = &*result;
    result.end_pos as c_ulong
}

/// Get the error message from a parse result
///
/// Returns NULL if the parse was successful or there is no error message.
///
/// # Safety
///
/// - `result` must be a valid pointer returned by `parsanol_parse`
/// - The returned string is valid until `parsanol_result_free` is called
#[no_mangle]
pub unsafe extern "C" fn parsanol_result_error(result: *const ParsanolResult) -> *const c_char {
    if result.is_null() {
        return ptr::null();
    }

    let result = &*result;
    match &result.error_message {
        Some(msg) => msg.as_ptr(),
        None => ptr::null(),
    }
}

/// Get the AST as JSON from a parse result
///
/// Returns NULL if the parse failed or there is no AST.
///
/// # Safety
///
/// - `result` must be a valid pointer returned by `parsanol_parse`
/// - The returned string is valid until `parsanol_result_free` is called
#[no_mangle]
pub unsafe extern "C" fn parsanol_result_ast_json(result: *const ParsanolResult) -> *const c_char {
    if result.is_null() {
        return ptr::null();
    }

    let result = &*result;
    match &result.ast_json {
        Some(json) => json.as_ptr(),
        None => ptr::null(),
    }
}

/// Free a parse result
///
/// # Safety
///
/// - `result` must be a valid pointer returned by `parsanol_parse`
/// - The pointer must not be used after this call
#[no_mangle]
pub unsafe extern "C" fn parsanol_result_free(result: *mut ParsanolResult) {
    if !result.is_null() {
        let _ = Box::from_raw(result);
    }
}

// ============================================================================
// String Functions
// ============================================================================

/// Free a string returned by the API
///
/// # Safety
///
/// - `s` must be a pointer returned by a parsanol function that returns a string
/// - The pointer must not be used after this call
#[no_mangle]
pub unsafe extern "C" fn parsanol_string_free(s: *mut c_char) {
    if !s.is_null() {
        let _ = CString::from_raw(s);
    }
}

// ============================================================================
// Version Functions
// ============================================================================

/// Get the library version
///
/// Returns a static string like "0.1.3".
///
/// # Safety
///
/// The returned string is static and must not be freed.
#[no_mangle]
pub extern "C" fn parsanol_version() -> *const c_char {
    static VERSION: &[u8] = concat!(env!("CARGO_PKG_VERSION"), "\0").as_bytes();
    VERSION.as_ptr() as *const c_char
}

// ============================================================================
// Tests
// ============================================================================

// ---------------------------------------------------------------------------
// Handle + batch API (for the Ruby `ffi`-gem tier and other runtimes that
// cannot load C-API extensions). Grammars register once and parse by handle;
// results cross the boundary in the shared flat-u64 batch format, decoded on
// the Ruby side by BatchDecoder. Pure portable code — no magnus.
// ---------------------------------------------------------------------------

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering as AtomicOrdering};
use std::sync::Mutex;

use crate::ffi::shared::{collapse_ast, flatten_ast_to_u64};
use crate::portable::{AstArena, PortableParser};

static C_NEXT_HANDLE: AtomicU64 = AtomicU64::new(1);
thread_local! { static C_LAST_ERROR: std::cell::RefCell<CString> = std::cell::RefCell::new(CString::default()); }

fn c_handle_map() -> &'static Mutex<HashMap<u64, Grammar>> {
    static MAP: std::sync::OnceLock<Mutex<HashMap<u64, Grammar>>> = std::sync::OnceLock::new();
    MAP.get_or_init(|| Mutex::new(HashMap::new()))
}

fn c_set_error(msg: &str) {
    // C strings expose only the prefix before an embedded NUL. Each caller
    // thread owns its buffer; parsing workers return errors to that caller.
    let end = msg.find('\0').unwrap_or(msg.len());
    let prefix = &msg[..end];
    C_LAST_ERROR.with(|slot| {
        let mut slot = slot.borrow_mut();
        // The common success path clears an already-empty slot: skip the
        // tiny CString allocation a per-step mask call would otherwise
        // pay (rs#988).
        if prefix.is_empty() && slot.as_bytes().is_empty() {
            return;
        }
        *slot = CString::new(prefix).expect("NUL prefix removed");
    });
}

/// Register a grammar JSON and get a handle (0 on failure).
///
/// # Safety
///
/// - `json` must be a valid null-terminated C string
#[no_mangle]
pub unsafe extern "C" fn parsanol_c_register(json: *const c_char) -> u64 {
    if json.is_null() {
        c_set_error("null grammar json");
        return 0;
    }
    let json_str = match CStr::from_ptr(json).to_str() {
        Ok(s) => s,
        Err(_) => {
            c_set_error("grammar json is not valid UTF-8");
            return 0;
        }
    };
    match Grammar::from_json(json_str) {
        Ok(grammar) => {
            let handle = C_NEXT_HANDLE.fetch_add(1, AtomicOrdering::Relaxed);
            if let Ok(mut map) = c_handle_map().lock() {
                map.insert(handle, grammar);
            }
            handle
        }
        Err(e) => {
            c_set_error(&format!("grammar json error: {e}"));
            0
        }
    }
}

/// Release a grammar registered with `parsanol_c_register`.
///
/// Safe to call with an unknown handle (no-op).
#[no_mangle]
pub extern "C" fn parsanol_c_release(handle: u64) {
    if let Ok(mut map) = c_handle_map().lock() {
        map.remove(&handle);
    }
}

/// Last error message for the current caller thread.
/// The borrowed pointer remains valid until this thread sets another error
/// or exits. Other caller threads cannot replace or invalidate its buffer.
///
/// The returned pointer stays valid until the next library call and must
/// not be freed.
#[no_mangle]
pub extern "C" fn parsanol_c_last_error() -> *const c_char {
    C_LAST_ERROR.with(|slot| slot.borrow().as_ptr())
}

/// Parse `input` (NUL-free UTF-8, NUL-terminated) with a registered handle
/// and write the flat-u64 batch encoding into `out`.
///
/// Returns:
/// - `> 0`: number of u64 cells written (parse succeeded)
/// - `0`: parse failed; see `parsanol_c_last_error` (empty on clean failure)
/// - `< 0`: `-needed` — `out` is too small; retry with `cap >= needed`
///
/// # Safety
///
/// - `handle` must come from `parsanol_c_register` and not be released
/// - `input` must be a valid null-terminated C string
/// - `out` must be valid for writes of `cap` u64 cells
#[no_mangle]
pub unsafe extern "C" fn parsanol_c_parse(
    handle: u64,
    input: *const c_char,
    out: *mut u64,
    cap: usize,
) -> isize {
    let input_str = if input.is_null() {
        ""
    } else {
        match CStr::from_ptr(input).to_str() {
            Ok(s) => s,
            Err(_) => {
                c_set_error("input is not valid UTF-8");
                return 0;
            }
        }
    };

    c_parse_input(handle, input_str, out, cap)
}

/// Binary-safe variant of [`parsanol_c_parse`]: reads exactly `len` bytes,
/// so inputs may contain interior NULs.
///
/// `input` must be valid for reads of `len` bytes (no terminator needed,
/// but one right after the region is fine).
///
/// # Safety
///
/// - `handle` must come from `parsanol_c_register` and not be released
/// - `input` must be valid for reads of `len` bytes
/// - `out` must be valid for writes of `cap` u64 cells
#[no_mangle]
pub unsafe extern "C" fn parsanol_c_parse_len(
    handle: u64,
    input: *const c_char,
    len: usize,
    out: *mut u64,
    cap: usize,
) -> isize {
    let input_str = if input.is_null() || len == 0 {
        ""
    } else {
        match std::str::from_utf8(std::slice::from_raw_parts(input.cast::<u8>(), len)) {
            Ok(s) => s,
            Err(_) => {
                c_set_error("input is not valid UTF-8");
                return 0;
            }
        }
    };

    c_parse_input(handle, input_str, out, cap)
}

/// Shared parse tail of `parsanol_c_parse`/`parsanol_c_parse_len`.
unsafe fn c_parse_input(handle: u64, input_str: &str, out: *mut u64, cap: usize) -> isize {
    use flatten_ast_to_u64;

    let grammar = {
        let map = match c_handle_map().lock() {
            Ok(m) => m,
            Err(_) => {
                c_set_error("internal: handle map poisoned");
                return 0;
            }
        };
        match map.get(&handle) {
            Some(g) => g.clone(),
            None => {
                c_set_error("unknown grammar handle");
                return 0;
            }
        }
    };

    let mut arena = AstArena::for_input(input_str.len());
    arena.set_input(input_str.to_string());
    let mut parser = PortableParser::new(&grammar, input_str, &mut arena);
    let ast = match parser.parse() {
        Ok(ast) => ast,
        Err(e) => {
            c_set_error(&format!("{e}"));
            return 0;
        }
    };

    // Same pipeline as the extension tier: collapse adjacent input refs
    // (semantically neutral, shrinks the flat encoding), then flatten
    // the RAW tagged tree — NOT to_parslet_compatible's pre-fold. The
    // Ruby-side AstTransformer must see the same tagged shapes on every
    // tier, or the backends build different trees for one grammar.
    let collapsed = collapse_ast(&ast, &mut arena);
    let mut flat: Vec<u64> = Vec::new();
    flatten_ast_to_u64(&collapsed, &arena, input_str, &mut flat);

    if flat.len() > cap {
        return -(flat.len() as isize);
    }
    if !flat.is_empty() {
        ptr::copy_nonoverlapping(flat.as_ptr(), out, flat.len());
    }
    c_set_error("");
    flat.len() as isize
}

// ============================================================================
// PARG artifact C ABI (PN 2): parse an artifact entry, return the shaped tree
// as JSON, or the structured failure wire. Owned returns are freed with
// parsanol_parg_free.
// ============================================================================

enum Outcome {
    Shape(String),
    Failed {
        offset: usize,
        ranked: Vec<(usize, Vec<String>)>,
        diagnostic: crate::portable::diagnostic::ParseDiagnostic,
    },
}

fn execute(text: &str, input: &str, collect: bool) -> Result<Outcome, String> {
    crate::parg::suite::with_parser_stack(|| execute_inner(text, input, collect))?
}
fn execute_inner(text: &str, input: &str, collect: bool) -> Result<Outcome, String> {
    // Artifact-first: a full parsanol-tree/v2 envelope (checksum-verified)
    // parses through the artifact's default entry; a bare portable grammar
    // JSON keeps the historical behavior. One surface, both callers.
    let probe: serde_json::Value = serde_json::from_str(text).map_err(|e| e.to_string())?;
    if probe.get("entries").is_some() {
        let artifact = crate::parg::PargArtifact::from_json(text).map_err(|e| e.to_string())?;
        let entry = artifact
            .default_entry()
            .or_else(|| artifact.entry_names().first().copied())
            .ok_or_else(|| "envelope has no entries".to_string())?;
        return match artifact.parse_shape(entry, input) {
            Ok(value) => serde_json::to_string(&value)
                .map(Outcome::Shape)
                .map_err(|e| e.to_string()),
            Err(error @ crate::parg::PargError::ParseWire { .. }) => {
                let ranked = match &error {
                    crate::parg::PargError::ParseWire { ranked, .. } => ranked.clone(),
                    _ => Vec::new(),
                };
                let diagnostic = error
                    .diagnostic()
                    .expect("a ParseWire error carries a diagnostic");
                Ok(Outcome::Failed {
                    offset: diagnostic.offset,
                    ranked,
                    diagnostic,
                })
            }
            Err(e) => Err(e.to_string()),
        };
    }

    let grammar: Grammar = serde_json::from_value(probe.clone()).map_err(|e| e.to_string())?;
    let analysis = std::sync::Arc::new(crate::portable::parser_analysis::ParserAnalysis::compute(
        &grammar,
    ));
    let rule_names = rule_names_from_value(&probe, grammar.atoms.len());
    let prepared = PreparedPargGrammar {
        grammar: Box::new(grammar),
        analysis,
        rule_names,
    };
    parse_prepared_inner(&prepared, input, collect)
}

/// The bare-grammar parse. The one-shot `parsanol_parg_parse` and the
/// prepared handle both run this, so a prepared grammar returns exactly
/// what its grammar wire returns.
fn parse_prepared_inner(
    prepared: &PreparedPargGrammar,
    input: &str,
    collect: bool,
) -> Result<Outcome, String> {
    let mut arena = AstArena::for_input(input.len().max(1 << 12));
    let mut parser =
        PortableParser::with_analysis(&prepared.grammar, input, &mut arena, &prepared.analysis);
    if let Some(table) = &prepared.rule_names {
        parser.set_rule_names(table.clone());
    }
    if collect {
        // The failure-wire entry point only ever runs a failing parse:
        // one collecting derivation instead of the light pass plus the
        // cold label pass (#847).
        parser.set_deferred_failure_labels(false);
    }
    match parser.parse() {
        Ok(raw) => {
            let shaped =
                crate::portable::parslet_transform::to_parslet_compatible(&raw, &mut arena, input);
            let value = crate::parg::suite::ast_to_value(&shaped, &arena, input);
            serde_json::to_string(&value)
                .map(Outcome::Shape)
                .map_err(|e| e.to_string())
        }
        Err(error) if error.is_abort() => Err(crate::parg::PargError::runtime_abort(
            error,
            parser.call_depth_limit_hit(),
        )
        .to_string()),
        Err(error) => {
            let diagnostic = parser.structured_diagnostic(&error);
            let ranked = parser
                .failure_ranks()
                .iter()
                .map(|(p, labels)| (*p, labels.clone()))
                .collect();
            Ok(Outcome::Failed {
                offset: diagnostic.offset,
                ranked,
                diagnostic,
            })
        }
    }
}

fn run(
    grammar_json: *const c_char,
    input: *const c_char,
    collect: bool,
) -> Result<Outcome, String> {
    let grammar_json = unsafe { CStr::from_ptr(grammar_json) }
        .to_str()
        .map_err(|e| e.to_string())?;
    let input = unsafe { CStr::from_ptr(input) }
        .to_str()
        .map_err(|e| e.to_string())?;
    execute(grammar_json, input, collect)
}

/// A portable grammar decoded and analyzed once, for a caller that
/// parses many inputs against it. The one-shot `parsanol_parg_parse`
/// takes the grammar wire on every call, so the engine decoded and
/// analyzed the same grammar each time (a runtime passing an entry's
/// grammar paid that on every parse). Opaque to C.
pub struct PreparedPargGrammar {
    grammar: Box<Grammar>,
    analysis: std::sync::Arc<crate::portable::parser_analysis::ParserAnalysis>,
    rule_names: Option<std::sync::Arc<Vec<Option<String>>>>,
}

/// Read an optional `rule_names` object (rs#1010) from a grammar wire
/// value: keys are atom ids, values rule names.
fn rule_names_from_value(
    value: &serde_json::Value,
    atom_count: usize,
) -> Option<std::sync::Arc<Vec<Option<String>>>> {
    let map = value.get("rule_names")?.as_object()?;
    if map.is_empty() {
        return None;
    }
    let mut table = vec![None; atom_count];
    for (key, name) in map {
        let index: usize = key.parse().ok()?;
        let name = name.as_str()?.to_string();
        if index < table.len() {
            table[index] = Some(name);
        }
    }
    Some(std::sync::Arc::new(table))
}

impl PreparedPargGrammar {
    /// Decode a bare portable grammar (an artifact entry's `grammar`
    /// object). An artifact envelope is refused: it carries several
    /// entries and a checksum, and is not a grammar.
    fn decode(text: &str) -> Result<Self, String> {
        let value: serde_json::Value = serde_json::from_str(text).map_err(|e| e.to_string())?;
        if value.get("entries").is_some() {
            return Err("expected a portable grammar, got an artifact envelope".into());
        }
        let grammar: Grammar = serde_json::from_value(value.clone()).map_err(|e| e.to_string())?;
        let rule_names = rule_names_from_value(&value, grammar.atoms.len());
        let analysis = std::sync::Arc::new(
            crate::portable::parser_analysis::ParserAnalysis::compute(&grammar),
        );
        Ok(Self {
            grammar: Box::new(grammar),
            analysis,
            rule_names,
        })
    }

    /// An entry of a loaded PACKED artifact (format v2): the entry's
    /// grammar block decodes here, once, with the same construction as
    /// [`Self::decode`].
    fn from_artifact_entry(
        artifact: &crate::parg::PargArtifact,
        entry: &str,
    ) -> Result<Self, String> {
        let grammar = artifact.grammar(entry).map_err(|e| e.to_string())?;
        let rule_names = artifact.rule_name_table(entry);
        let analysis = std::sync::Arc::new(
            crate::portable::parser_analysis::ParserAnalysis::compute(&grammar),
        );
        Ok(Self {
            grammar: Box::new(grammar),
            analysis,
            rule_names,
        })
    }
}

fn to_c(string: String) -> *mut c_char {
    CString::new(string)
        .map(|s| s.into_raw())
        .unwrap_or_else(|_| std::ptr::null_mut())
}

/// The shaped-tree half of the result protocol: the JSON on success,
/// NULL on rejection and on error (which also sets last_error).
fn finish_shape(result: Result<Outcome, String>) -> *mut c_char {
    match result {
        Ok(Outcome::Shape(json)) => {
            c_set_error("");
            to_c(json)
        }
        Ok(_) => {
            c_set_error("");
            std::ptr::null_mut()
        }
        Err(error) => {
            c_set_error(&error);
            std::ptr::null_mut()
        }
    }
}

/// The failure-wire half of the result protocol: `{offset, ranked}` plus
/// the structured diagnostic fields (`code`, `line`, `column`,
/// `expected`, `rule_path`, `message`, `severity`) on rejection, NULL
/// on success and on error.
fn finish_wire(result: Result<Outcome, String>) -> *mut c_char {
    match result {
        Ok(Outcome::Failed {
            offset,
            ranked,
            diagnostic,
        }) => {
            c_set_error("");
            to_c(
                serde_json::json!({
                    "offset": offset,
                    "ranked": ranked,
                    "code": diagnostic.code,
                    "line": diagnostic.line,
                    "column": diagnostic.column,
                    "expected": diagnostic.expected,
                    "rule_path": diagnostic.rule_path,
                    "message": diagnostic.message,
                    "severity": diagnostic.severity,
                })
                .to_string(),
            )
        }
        Ok(_) => {
            c_set_error("");
            std::ptr::null_mut()
        }
        Err(error) => {
            c_set_error(&error);
            std::ptr::null_mut()
        }
    }
}

/// # Safety
/// Arguments must be valid C strings. Returns shaped-tree JSON (owned;
/// free with `parsanol_parg_free`) or NULL when parsing fails.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_parse(
    grammar_json: *const c_char,
    input: *const c_char,
) -> *mut c_char {
    finish_shape(run(grammar_json, input, false))
}

/// # Safety
/// Arguments must be valid C strings. Returns the failure-wire JSON
/// (owned; free with `parsanol_parg_free`) or NULL when parsing succeeds.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_error(
    grammar_json: *const c_char,
    input: *const c_char,
) -> *mut c_char {
    finish_wire(run(grammar_json, input, true))
}

/// # Safety
/// `grammar_json` must be a non-NULL valid UTF-8 C string holding a
/// portable grammar (an artifact entry's `grammar` object). Returns an
/// owned prepared grammar, or NULL and sets last_error. Decode and
/// analysis happen here, once.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_grammar_prepare(
    grammar_json: *const c_char,
) -> *mut PreparedPargGrammar {
    let result = if grammar_json.is_null() {
        Err("grammar must be non-NULL".to_string())
    } else {
        CStr::from_ptr(grammar_json)
            .to_str()
            .map_err(|e| e.to_string())
            .and_then(PreparedPargGrammar::decode)
    };
    match result {
        Ok(prepared) => {
            c_set_error("");
            Box::into_raw(Box::new(prepared))
        }
        Err(error) => {
            c_set_error(&error);
            std::ptr::null_mut()
        }
    }
}

fn run_prepared(
    prepared: *const PreparedPargGrammar,
    input: *const c_char,
    collect: bool,
) -> Result<Outcome, String> {
    if prepared.is_null() || input.is_null() {
        return Err("prepared grammar and input must be non-NULL".into());
    }
    let input = unsafe { CStr::from_ptr(input) }
        .to_str()
        .map_err(|e| e.to_string())?;
    let prepared = unsafe { &*prepared };
    crate::parg::suite::with_parser_stack(|| parse_prepared_inner(prepared, input, collect))?
}

/// # Safety
/// `prepared` must come from `parsanol_parg_grammar_prepare` and stay
/// alive; `input` must be a valid C string. Same results and ownership
/// as `parsanol_parg_parse`.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_parse_prepared(
    prepared: *const PreparedPargGrammar,
    input: *const c_char,
) -> *mut c_char {
    finish_shape(run_prepared(prepared, input, false))
}

/// # Safety
/// `prepared` must come from `parsanol_parg_grammar_prepare` and stay
/// alive; `input` must be a valid C string. Same results and ownership
/// as `parsanol_parg_error`.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_error_prepared(
    prepared: *const PreparedPargGrammar,
    input: *const c_char,
) -> *mut c_char {
    finish_wire(run_prepared(prepared, input, true))
}

/// # Safety
/// Free a handle returned by `parsanol_parg_grammar_prepare` exactly
/// once, and never use it afterwards.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_grammar_free(prepared: *mut PreparedPargGrammar) {
    if !prepared.is_null() {
        drop(Box::from_raw(prepared));
    }
}

/// # Safety
/// `bytes` must point to `len` readable bytes of a packed artifact
/// (format v2). Returns an owned artifact handle -- the digest over the
/// bytes and the envelope checks ran here -- or NULL and sets the last
/// error.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_artifact_load(
    bytes: *const u8,
    len: usize,
) -> *mut crate::parg::PargArtifact {
    let result = if bytes.is_null() {
        Err("artifact bytes must be non-NULL".to_string())
    } else {
        crate::parg::PargArtifact::from_bytes(std::slice::from_raw_parts(bytes, len))
            .map_err(|e| e.to_string())
    };
    match result {
        Ok(artifact) => {
            c_set_error("");
            Box::into_raw(Box::new(artifact))
        }
        Err(error) => {
            c_set_error(&error);
            ptr::null_mut()
        }
    }
}

/// # Safety
/// Free a handle from `parsanol_parg_artifact_load` exactly once, and
/// never use it afterwards.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_artifact_free(artifact: *mut crate::parg::PargArtifact) {
    if !artifact.is_null() {
        drop(Box::from_raw(artifact));
    }
}

/// # Safety
/// `artifact` must come from `parsanol_parg_artifact_load` and stay
/// alive. Returns the envelope WITHOUT the entry grammar bodies as JSON
/// text (owned; free with `parsanol_parg_free`) -- the members a runtime
/// needs at construction -- or NULL and sets the last error.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_artifact_small_envelope_json(
    artifact: *const crate::parg::PargArtifact,
) -> *mut c_char {
    envelope_json(artifact, false)
}

/// # Safety
/// `artifact` must come from `parsanol_parg_artifact_load` and stay
/// alive. Returns the WHOLE envelope as JSON text (owned; free with
/// `parsanol_parg_free`) -- on a packed artifact every entry's grammar
/// body decodes here -- or NULL and sets the last error.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_artifact_envelope_json(
    artifact: *const crate::parg::PargArtifact,
) -> *mut c_char {
    envelope_json(artifact, true)
}

fn envelope_json(artifact: *const crate::parg::PargArtifact, whole: bool) -> *mut c_char {
    let result = if artifact.is_null() {
        Err("artifact must be non-NULL".to_string())
    } else {
        let artifact = unsafe { &*artifact };
        let value = if whole {
            artifact.envelope_value()
        } else {
            artifact.small_envelope()
        };
        serde_json::to_string(value).map_err(|e| e.to_string())
    };
    match result {
        Ok(json) => {
            c_set_error("");
            to_c(json)
        }
        Err(error) => {
            c_set_error(&error);
            ptr::null_mut()
        }
    }
}

/// # Safety
/// `artifact` must come from `parsanol_parg_artifact_load` and stay
/// alive; `entry` must be a valid C string. Returns an owned prepared
/// grammar for the prepared ABI above (`parsanol_parg_parse_prepared`,
/// `parsanol_parg_error_prepared`, `parsanol_parg_grammar_free`), or
/// NULL and sets the last error.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_artifact_prepare(
    artifact: *const crate::parg::PargArtifact,
    entry: *const c_char,
) -> *mut PreparedPargGrammar {
    let result = if artifact.is_null() || entry.is_null() {
        Err("artifact and entry must be non-NULL".to_string())
    } else {
        CStr::from_ptr(entry)
            .to_str()
            .map_err(|e| e.to_string())
            .and_then(|entry| PreparedPargGrammar::from_artifact_entry(&*artifact, entry))
    };
    match result {
        Ok(prepared) => {
            c_set_error("");
            Box::into_raw(Box::new(prepared))
        }
        Err(error) => {
            c_set_error(&error);
            ptr::null_mut()
        }
    }
}

/// # Safety
/// `artifact_json` must be a non-NULL valid UTF-8 C string holding a
/// JSON artifact; `out_len` must be non-NULL. The artifact is verified
/// with the JSON load's own tiers, then packed (format v2). Returns an
/// owned buffer of `*out_len` bytes (free with `parsanol_parg_pack_free`),
/// or NULL and sets the last error.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_pack(
    artifact_json: *const c_char,
    out_len: *mut usize,
) -> *mut u8 {
    let result = if artifact_json.is_null() || out_len.is_null() {
        Err("artifact_json and out_len must be non-NULL".to_string())
    } else {
        CStr::from_ptr(artifact_json)
            .to_str()
            .map_err(|e| e.to_string())
            .and_then(|text| crate::parg::PargArtifact::pack(text).map_err(|e| e.to_string()))
    };
    match result {
        Ok(bytes) => {
            c_set_error("");
            let mut bytes = bytes.into_boxed_slice();
            let pointer = bytes.as_mut_ptr();
            unsafe { *out_len = bytes.len() };
            std::mem::forget(bytes);
            pointer
        }
        Err(error) => {
            c_set_error(&error);
            unsafe { *out_len = 0 };
            ptr::null_mut()
        }
    }
}

/// # Safety
/// Free a buffer from `parsanol_parg_pack` exactly once, with the length
/// it reported.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_pack_free(bytes: *mut u8, len: usize) {
    if !bytes.is_null() {
        drop(Box::from_raw(ptr::slice_from_raw_parts_mut(bytes, len)));
    }
}

/// Parse a checksum-verified artifact entry with an explicit policy:
/// 0 = Strict (the existing default), 1 = Parslet. Returns an owned JSON
/// envelope `{ok:true,shape:...}` or `{ok:false,error:{offset,ranked}}`.
/// Runtime/artifact errors and unknown policies return NULL and set last_error.
/// No recovery captures are fabricated by this API.
///
/// # Safety
/// Artifact, entry and input must be non-NULL valid UTF-8 C strings.
/// Free a non-NULL result exactly once with `parsanol_parg_free`.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_parse_with_compatibility(
    artifact_json: *const c_char,
    entry: *const c_char,
    input: *const c_char,
    compatibility: u32,
) -> *mut c_char {
    parsanol_parg_parse_with_reporter(artifact_json, entry, input, compatibility, 0)
}

/// The envelope of a compatibility parse: `{ok:true,shape}` on
/// acceptance, `{ok:false,error}` on a rejection or a typed abort. The
/// one door both the envelope (`parsanol_parg_parse_with_reporter`) and
/// the loaded-artifact (`parsanol_parg_artifact_parse_with_compatibility`)
/// entries render, so the two cannot drift.
fn compatibility_envelope(
    artifact: &crate::parg::PargArtifact,
    entry: &str,
    input: &str,
    compatibility: crate::portable::parser::ParserCompatibility,
    reporter: crate::portable::parser::FailureReporter,
) -> Result<serde_json::Value, String> {
    match artifact.parse_shape_with_reporter(entry, input, compatibility, reporter) {
        Ok(shape) => Ok(serde_json::json!({"ok": true, "shape": shape})),
        Err(error @ crate::parg::PargError::ParseWire { .. }) => {
            let ranked = match &error {
                crate::parg::PargError::ParseWire { ranked, .. } => ranked.clone(),
                _ => Vec::new(),
            };
            let diagnostic = error
                .diagnostic()
                .expect("a ParseWire error carries a diagnostic");
            Ok(serde_json::json!({"ok": false, "error": {
                "offset": diagnostic.offset,
                "ranked": ranked,
                "code": diagnostic.code,
                "line": diagnostic.line,
                "column": diagnostic.column,
                "expected": diagnostic.expected,
                "rule_path": diagnostic.rule_path,
                "message": diagnostic.message,
                "severity": diagnostic.severity,
            }}))
        }
        Err(crate::parg::PargError::RecursionLimitExceeded { depth, max_depth }) => Ok(
            serde_json::json!({"ok": false, "error": {"category": "recursion_limit", "offset": null, "depth": depth, "max_depth": max_depth}}),
        ),
        Err(crate::parg::PargError::CallDepthLimitExceeded { depth, max_depth }) => Ok(
            serde_json::json!({"ok": false, "error": {"category": "call_depth_limit", "offset": null, "depth": depth, "max_depth": max_depth}}),
        ),
        Err(error) => Err(error.to_string()),
    }
}

/// Parse with explicit compatibility (0 = Strict, 1 = Parslet) and failure
/// reporter (0 = existing default, 1 = Deepest). Deepest retains speculative
/// reporter-visible failures without changing acceptance or memo ordering.
/// Ownership, envelope shape and error handling match
/// `parsanol_parg_parse_with_compatibility`; unknown values return NULL.
///
/// # Safety
/// Artifact, entry and input must be non-NULL valid UTF-8 C strings.
/// Free a non-NULL result exactly once with `parsanol_parg_free`.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_parse_with_reporter(
    artifact_json: *const c_char,
    entry: *const c_char,
    input: *const c_char,
    compatibility: u32,
    reporter: u32,
) -> *mut c_char {
    let result = (|| -> Result<serde_json::Value, String> {
        use crate::portable::parser::{FailureReporter, ParserCompatibility};
        if artifact_json.is_null() || entry.is_null() || input.is_null() {
            return Err("artifact, entry and input must be non-NULL".into());
        }
        let policy = match compatibility {
            0 => ParserCompatibility::Strict,
            1 => ParserCompatibility::Parslet,
            _ => return Err("unknown parsing compatibility policy".into()),
        };
        let reporter = match reporter {
            0 => FailureReporter::Default,
            1 => FailureReporter::Deepest,
            _ => return Err("unknown failure reporter".into()),
        };
        let text = CStr::from_ptr(artifact_json)
            .to_str()
            .map_err(|e| e.to_string())?;
        let entry = CStr::from_ptr(entry).to_str().map_err(|e| e.to_string())?;
        let input = CStr::from_ptr(input).to_str().map_err(|e| e.to_string())?;
        let artifact = crate::parg::PargArtifact::from_json(text).map_err(|e| e.to_string())?;
        compatibility_envelope(&artifact, entry, input, policy, reporter)
    })();
    match result {
        Ok(value) => {
            c_set_error("");
            to_c(value.to_string())
        }
        Err(error) => {
            c_set_error(&error);
            std::ptr::null_mut()
        }
    }
}

/// The compatibility door of a LOADED packed artifact (the
/// `parsanol_parg_artifact_load` handle): the prepared-artifact path of
/// `parsanol_parg_parse_with_compatibility`. The artifact's checksum ran at
/// load, so a caller that parses many inputs pays no re-verification per
/// call — the same economy `parsanol_parg_artifact_parse_and_bind` gives the
/// bindings ABI.
///
/// `compatibility` names the policy: `"strict"` (the default, and what NULL
/// selects) or `"parslet"`. The envelope is byte-identical to
/// `parsanol_parg_parse_with_compatibility`'s for the same policy
/// (`{ok:true,shape}` on acceptance, `{ok:false,error}` on a rejection or a
/// typed abort); an unknown policy, an artifact/entry error or a runtime
/// error returns NULL and sets the last error.
///
/// # Safety
/// `artifact` must come from `parsanol_parg_artifact_load` and stay
/// alive; `input` must be a valid UTF-8 C string (`entry` may be NULL for
/// the artifact's default entry, `compatibility` may be NULL for the
/// default policy). Free a non-NULL result exactly once with
/// `parsanol_parg_free`.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_artifact_parse_with_compatibility(
    artifact: *const crate::parg::PargArtifact,
    entry: *const c_char,
    input: *const c_char,
    compatibility: *const c_char,
) -> *mut c_char {
    let result = (|| -> Result<String, String> {
        use crate::portable::parser::{FailureReporter, ParserCompatibility};
        if artifact.is_null() || input.is_null() {
            return Err("artifact and input must be non-NULL".into());
        }
        let policy = if compatibility.is_null() {
            ParserCompatibility::Strict
        } else {
            match CStr::from_ptr(compatibility)
                .to_str()
                .map_err(|e| e.to_string())?
            {
                "strict" => ParserCompatibility::Strict,
                "parslet" => ParserCompatibility::Parslet,
                _ => return Err("unknown parsing compatibility policy".into()),
            }
        };
        let entry = if entry.is_null() {
            None
        } else {
            Some(CStr::from_ptr(entry).to_str().map_err(|e| e.to_string())?)
        };
        let input = CStr::from_ptr(input).to_str().map_err(|e| e.to_string())?;
        let resolved = resolve_entry(&*artifact, entry)?;
        let value = compatibility_envelope(
            &*artifact,
            &resolved,
            input,
            policy,
            FailureReporter::Default,
        )?;
        Ok(value.to_string())
    })();
    finish_string(result)
}

/// # Safety
/// Frees a pointer returned by `parsanol_parg_parse` / `parsanol_parg_error`.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(CString::from_raw(ptr));
    }
}

/// Lower a checksum-verified PARG artifact to a constrained-decoder
/// grammar form: target `"xgrammar"` (EBNF `name ::= body`) or
/// `"llguidance"` (Lark `name: body`, `start:` prologue). `recovery`
/// (non-zero) lowers each declared resync pattern as an escape
/// alternative at the repetition spine. Rust is the authoritative
/// lowering; Python inherits it through this surface. Returns the
/// owned grammar text (free with `parsanol_parg_free`) or NULL with
/// last_error set — an unsupported construct or a recursive grammar
/// is named, never silently dropped.
///
/// # Safety
/// artifact_json and target must be non-NULL valid UTF-8 C strings.
/// Free a non-NULL result exactly once with `parsanol_parg_free`.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_export(
    artifact_json: *const c_char,
    target: *const c_char,
    recovery: c_int,
) -> *mut c_char {
    let result = (|| -> Result<String, String> {
        if artifact_json.is_null() || target.is_null() {
            return Err("artifact and target must be non-NULL".into());
        }
        let text = CStr::from_ptr(artifact_json)
            .to_str()
            .map_err(|e| e.to_string())?;
        let target = CStr::from_ptr(target).to_str().map_err(|e| e.to_string())?;
        let target = match target {
            "xgrammar" => ExportTarget::Xgrammar,
            "llguidance" => ExportTarget::Llguidance,
            other => {
                return Err(format!(
                    "unknown export target {other:?} (supported: xgrammar, llguidance)"
                ))
            }
        };
        let artifact = crate::parg::PargArtifact::from_json(text).map_err(|e| e.to_string())?;
        artifact
            .export(target, recovery != 0)
            .map_err(|e| e.message)
    })();
    match result {
        Ok(text) => {
            c_set_error("");
            to_c(text)
        }
        Err(error) => {
            c_set_error(&error);
            std::ptr::null_mut()
        }
    }
}

/// Emit a render variant against a bound attribute map (rs#459 slice
/// 2 — the graduated generation path). `model_json` is the bound map
/// as JSON text (what `parsanol_parg_parse` returns). Rust is the
/// authoritative lowering; Python inherits it through this surface.
/// Returns the owned string (free with `parsanol_parg_free`) or NULL
/// with last_error set.
///
/// # Safety
/// artifact_json, variant and model_json must be non-NULL valid UTF-8
/// C strings. Free a non-NULL result exactly once with
/// `parsanol_parg_free`.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_generate(
    artifact_json: *const c_char,
    variant: *const c_char,
    model_json: *const c_char,
) -> *mut c_char {
    let result = (|| -> Result<String, String> {
        if artifact_json.is_null() || variant.is_null() || model_json.is_null() {
            return Err("artifact, variant and model must be non-NULL".into());
        }
        let text = CStr::from_ptr(artifact_json)
            .to_str()
            .map_err(|e| e.to_string())?;
        let variant = CStr::from_ptr(variant)
            .to_str()
            .map_err(|e| e.to_string())?;
        let model: serde_json::Value = serde_json::from_str(
            CStr::from_ptr(model_json)
                .to_str()
                .map_err(|e| e.to_string())?,
        )
        .map_err(|e| format!("model is not valid JSON: {e}"))?;
        let artifact = crate::parg::PargArtifact::from_json(text).map_err(|e| e.to_string())?;
        artifact
            .generate(variant, &model)
            .map_err(|e| e.to_string())
    })();
    match result {
        Ok(text) => {
            c_set_error("");
            to_c(text)
        }
        Err(error) => {
            c_set_error(&error);
            std::ptr::null_mut()
        }
    }
}

fn run_recovering(
    envelope_json: *const c_char,
    entry: *const c_char,
    input: *const c_char,
) -> Result<String, String> {
    let envelope_json = unsafe { CStr::from_ptr(envelope_json) }
        .to_str()
        .map_err(|e| e.to_string())?;
    // A null entry selects the artifact's default entry.
    let entry = if entry.is_null() {
        None
    } else {
        Some(
            unsafe { CStr::from_ptr(entry) }
                .to_str()
                .map_err(|e| e.to_string())?,
        )
    };
    let input = unsafe { CStr::from_ptr(input) }
        .to_str()
        .map_err(|e| e.to_string())?;

    // The envelope is checksum-verified here, exactly like every other
    // loader — the caller passes the artifact file's bytes unchanged.
    let artifact = load_artifact(envelope_json)?;
    recovering_envelope(&artifact, entry, input)
}

/// The recovery envelope of one parse: `{ok, shape}` on success and the
/// best-effort `{ok:false, partial, error, resyncs, captures,
/// consumed_upto}` wire on failure. The one door both the envelope
/// (`parsanol_parg_parse_recovering`) and the loaded-artifact
/// (`parsanol_parg_artifact_parse_recovering`) entries render, so the two
/// cannot drift.
fn recovering_envelope(
    artifact: &crate::parg::PargArtifact,
    entry: Option<&str>,
    input: &str,
) -> Result<String, String> {
    let resolved = resolve_entry(artifact, entry)?;
    let value = artifact
        .parse_shape_recovering(&resolved, input)
        .map_err(|e| e.to_string())?;
    serde_json::to_string(&value).map_err(|e| e.to_string())
}

/// # Safety
/// Arguments must be valid C strings (`entry` may be NULL for the artifact's
/// default entry). Returns the recovery envelope JSON — `{ok, shape}` on
/// success; `{ok:false, partial, error, resyncs, captures, consumed_upto}`
/// on failure, byte-identical to the wasm `parseShapeRecovering` wire.
/// Owned; free with `parsanol_parg_free`. The envelope JSON is
/// checksum-verified before parsing.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_parse_recovering(
    envelope_json: *const c_char,
    entry: *const c_char,
    input: *const c_char,
) -> *mut c_char {
    match run_recovering(envelope_json, entry, input) {
        Ok(json) => {
            c_set_error("");
            to_c(json)
        }
        Err(error) => {
            c_set_error(&error);
            std::ptr::null_mut()
        }
    }
}

/// The recovery door of a LOADED packed artifact (the
/// `parsanol_parg_artifact_load` handle): the prepared-artifact path of
/// `parsanol_parg_parse_recovering`. The artifact's checksum ran at load, so
/// a caller that recovers many inputs pays no re-verification per call.
///
/// The envelope is byte-identical to `parsanol_parg_parse_recovering`'s —
/// `{ok:true,shape}` on acceptance, the best-effort partial/error wire on a
/// rejection (recovery never fails hard on bad input) — and an artifact or
/// entry error returns NULL and sets the last error.
///
/// # Safety
/// `artifact` must come from `parsanol_parg_artifact_load` and stay
/// alive; `input` must be a valid UTF-8 C string (`entry` may be NULL for
/// the artifact's default entry). Free a non-NULL result exactly once with
/// `parsanol_parg_free`.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_artifact_parse_recovering(
    artifact: *const crate::parg::PargArtifact,
    entry: *const c_char,
    input: *const c_char,
) -> *mut c_char {
    let result = (|| -> Result<String, String> {
        if artifact.is_null() || input.is_null() {
            return Err("artifact and input must be non-NULL".into());
        }
        let entry = if entry.is_null() {
            None
        } else {
            Some(CStr::from_ptr(entry).to_str().map_err(|e| e.to_string())?)
        };
        let input = CStr::from_ptr(input).to_str().map_err(|e| e.to_string())?;
        recovering_envelope(&*artifact, entry, input)
    })();
    finish_string(result)
}

// ============================================================================
// Bindings ABI (issue #906, leg 1): a parse that carries the entry's bound
// attribute map across the boundary. The bound map crosses as owned JSON
// text — the same wire the shaped tree uses (parsanol_parg_parse) and the
// same map the wasm `parseAndBind`/`applyBindings` exports render — so a
// runtime turns a parse into its attribute model without a port of the
// bindings runtime. Owned returns are freed with parsanol_parg_free; a
// rejection or error returns NULL and sets `parsanol_c_last_error`.
// ============================================================================

/// The entry a caller named, or the artifact's default: the shared
/// resolution behind the envelope calls and the loaded-artifact doors
/// (NULL entry = default).
fn resolve_entry(
    artifact: &crate::parg::PargArtifact,
    entry: Option<&str>,
) -> Result<String, String> {
    match entry {
        Some(name) => Ok(name.to_string()),
        None => artifact
            .default_entry()
            .or_else(|| artifact.entry_names().first().copied())
            .map(|name| name.to_string())
            .ok_or_else(|| "envelope has no entries".to_string()),
    }
}

/// The owned-JSON-text tail of the bindings calls: the payload on
/// success (with a clean last_error), NULL and the message on failure.
fn finish_string(result: Result<String, String>) -> *mut c_char {
    match result {
        Ok(text) => {
            c_set_error("");
            to_c(text)
        }
        Err(error) => {
            c_set_error(&error);
            std::ptr::null_mut()
        }
    }
}

/// The checksum-verified envelope load of the bindings calls.
fn load_artifact(envelope_json: &str) -> Result<crate::parg::PargArtifact, String> {
    crate::parg::PargArtifact::from_json(envelope_json).map_err(|e| e.to_string())
}

fn parse_and_bind_run(
    envelope_json: *const c_char,
    entry: *const c_char,
    input: *const c_char,
) -> Result<String, String> {
    if envelope_json.is_null() || input.is_null() {
        return Err("envelope and input must be non-NULL".into());
    }
    let envelope = unsafe { CStr::from_ptr(envelope_json) }
        .to_str()
        .map_err(|e| e.to_string())?;
    let entry = if entry.is_null() {
        None
    } else {
        Some(
            unsafe { CStr::from_ptr(entry) }
                .to_str()
                .map_err(|e| e.to_string())?,
        )
    };
    let input = unsafe { CStr::from_ptr(input) }
        .to_str()
        .map_err(|e| e.to_string())?;
    let artifact = load_artifact(envelope)?;
    let resolved = resolve_entry(&artifact, entry)?;
    let bound = artifact
        .parse_and_bind(&resolved, input)
        .map_err(|e| e.to_string())?;
    serde_json::to_string(&bound).map_err(|e| e.to_string())
}

fn apply_bindings_run(
    envelope_json: *const c_char,
    entry: *const c_char,
    shape_json: *const c_char,
) -> Result<String, String> {
    if envelope_json.is_null() || shape_json.is_null() {
        return Err("envelope and shape must be non-NULL".into());
    }
    let envelope = unsafe { CStr::from_ptr(envelope_json) }
        .to_str()
        .map_err(|e| e.to_string())?;
    let entry = if entry.is_null() {
        None
    } else {
        Some(
            unsafe { CStr::from_ptr(entry) }
                .to_str()
                .map_err(|e| e.to_string())?,
        )
    };
    let shape_json = unsafe { CStr::from_ptr(shape_json) }
        .to_str()
        .map_err(|e| e.to_string())?;
    let artifact = load_artifact(envelope)?;
    let resolved = resolve_entry(&artifact, entry)?;
    let shape =
        crate::ffi::shared::decode_binding_shape(shape_json).map_err(|error| match error {
            crate::ffi::shared::ShapeDecodeError::DepthLimit { depth } => format!(
                "binding shape exceeds the JSON container depth budget (depth {depth} > {})",
                crate::ffi::shared::MAX_SHAPE_JSON_DEPTH
            ),
            crate::ffi::shared::ShapeDecodeError::Invalid(message) => message,
        })?;
    let bound = artifact
        .apply_bindings(&resolved, &shape)
        .map_err(|e| e.to_string())?;
    serde_json::to_string(&bound).map_err(|e| e.to_string())
}

/// Parse `input` against a checksum-verified artifact envelope and apply
/// the entry's bindings: the bound attribute map as owned JSON text
/// (free with `parsanol_parg_free`). `entry` may be NULL for the
/// artifact's default entry. A rejected input or an artifact/entry
/// error returns NULL and sets the last error — a rejection renders the
/// failure wire's diagnosis (the offset/line/column/expected set).
///
/// # Safety
/// `envelope_json` and `input` must be valid UTF-8 C strings (`entry`
/// may be NULL). Free a non-NULL result exactly once with
/// `parsanol_parg_free`.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_parse_and_bind(
    envelope_json: *const c_char,
    entry: *const c_char,
    input: *const c_char,
) -> *mut c_char {
    finish_string(parse_and_bind_run(envelope_json, entry, input))
}

/// Apply an entry's bindings to an ALREADY parsed parsanol-shape tree —
/// the shape JSON `parsanol_parg_parse` returned. The bound attribute
/// map as owned JSON text (free with `parsanol_parg_free`). `entry` may
/// be NULL for the artifact's default entry. The shape may be deep: the
/// decoder carries the same explicit structural budget (512 containers)
/// as the wasm `applyBindings` export.
///
/// # Safety
/// `envelope_json` and `shape_json` must be valid UTF-8 C strings
/// (`entry` may be NULL). Free a non-NULL result exactly once with
/// `parsanol_parg_free`.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_apply_bindings(
    envelope_json: *const c_char,
    entry: *const c_char,
    shape_json: *const c_char,
) -> *mut c_char {
    finish_string(apply_bindings_run(envelope_json, entry, shape_json))
}

/// The parse-and-bind of a LOADED packed artifact (the
/// `parsanol_parg_artifact_load` handle): the prepared-artifact path of
/// the bindings ABI — an entry's grammar decodes once, on the first
/// parse, and the artifact's checksum ran at load. Same wire, ownership
/// and error protocol as `parsanol_parg_parse_and_bind`.
///
/// # Safety
/// `artifact` must come from `parsanol_parg_artifact_load` and stay
/// alive; `input` must be a valid UTF-8 C string (`entry` may be NULL).
/// Free a non-NULL result exactly once with `parsanol_parg_free`.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_artifact_parse_and_bind(
    artifact: *const crate::parg::PargArtifact,
    entry: *const c_char,
    input: *const c_char,
) -> *mut c_char {
    let result = (|| -> Result<String, String> {
        if artifact.is_null() || input.is_null() {
            return Err("artifact and input must be non-NULL".into());
        }
        let entry = if entry.is_null() {
            None
        } else {
            Some(CStr::from_ptr(entry).to_str().map_err(|e| e.to_string())?)
        };
        let input = CStr::from_ptr(input).to_str().map_err(|e| e.to_string())?;
        let resolved = resolve_entry(&*artifact, entry)?;
        let bound = (*artifact)
            .parse_and_bind(&resolved, input)
            .map_err(|e| e.to_string())?;
        serde_json::to_string(&bound).map_err(|e| e.to_string())
    })();
    finish_string(result)
}

// ============================================================================
// Canonical gate and reverse writer ABI (issue #906, legs 2 and 3): the
// engine halves a runtime calls instead of porting either. A value map
// crosses as JSON text in both directions, so the gate is one call
// (`parsanol_parg_canonical_json` / `parsanol_parg_canonical_sha256` carry
// RFC 8785 + sha256) and the writer is one call
// (`parsanol_parg_render_templates` renders a value map through the
// emission templates keyed by its attributes). Same ownership and error
// protocol as the bindings ABI above.
// ============================================================================

/// The JSON-text argument of the canonical-gate calls: a non-NULL UTF-8
/// C string decoding to one value tree.
fn value_argument(name: &str, json: *const c_char) -> Result<serde_json::Value, String> {
    if json.is_null() {
        return Err(format!("{name} must be non-NULL"));
    }
    let text = unsafe { CStr::from_ptr(json) }
        .to_str()
        .map_err(|error| error.to_string())?;
    serde_json::from_str(text).map_err(|error| format!("{name} is not valid JSON: {error}"))
}

/// The RFC 8785 (JCS) canonical JSON of a value tree: object keys sorted
/// by UTF-16 code unit at every depth, no whitespace, floats in the
/// ECMAScript spelling. This is the cross-runtime canonical form — every
/// runtime's canonicalizer reproduces these bytes for the same value map
/// — and it is NOT the artifact checksum's canonicalization.
///
/// # Safety
/// `value_json` must be a valid UTF-8 C string holding one JSON value.
/// Free a non-NULL result exactly once with `parsanol_parg_free`.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_canonical_json(value_json: *const c_char) -> *mut c_char {
    finish_string(value_argument("value", value_json).and_then(|value| {
        crate::parg::canonical::canonical_json(&value).map_err(|error| error.to_string())
    }))
}

/// The lowercase hex sha256 of [`parsanol_parg_canonical_json`]: the
/// canonical gate a runtime checks its own value map against.
///
/// # Safety
/// `value_json` must be a valid UTF-8 C string holding one JSON value.
/// Free a non-NULL result exactly once with `parsanol_parg_free`.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_canonical_sha256(value_json: *const c_char) -> *mut c_char {
    finish_string(value_argument("value", value_json).and_then(|value| {
        crate::parg::canonical::canonical_sha256(&value).map_err(|error| error.to_string())
    }))
}

fn render_templates_run(
    values_json: *const c_char,
    templates_json: *const c_char,
) -> Result<String, String> {
    if values_json.is_null() || templates_json.is_null() {
        return Err("values and templates must be non-NULL".into());
    }
    let values = unsafe { CStr::from_ptr(values_json) }
        .to_str()
        .map_err(|error| error.to_string())?;
    let templates = unsafe { CStr::from_ptr(templates_json) }
        .to_str()
        .map_err(|error| error.to_string())?;
    crate::parg::writer::render_templates_json(values, templates).map_err(|error| error.to_string())
}

/// The reverse writer: render a value map (`values_json`) through the
/// emission templates keyed by its attributes (`templates_json`, the
/// object `{"attribute": "{field} ..."}`), in the map's own order — the
/// text a writer emits for a model, and the half of GetPut a runtime
/// checks by parsing the result again. A value with no template, or a
/// template naming a field the captures do not carry, returns NULL and
/// sets the last error: the writer never drops a value silently.
///
/// # Safety
/// `values_json` and `templates_json` must be valid UTF-8 C strings.
/// Free a non-NULL result exactly once with `parsanol_parg_free`.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_render_templates(
    values_json: *const c_char,
    templates_json: *const c_char,
) -> *mut c_char {
    finish_string(render_templates_run(values_json, templates_json))
}

// ============================================================================
// Normative text export ABI (parsanol-rs#902): a sealed artifact rendered as
// the grammar document published beside it. Same ownership and error
// protocol as the canonical-gate ABI above.
// ============================================================================

fn export_text_run(envelope_json: *const c_char, format: *const c_char) -> Result<String, String> {
    if envelope_json.is_null() || format.is_null() {
        return Err("envelope and format must be non-NULL".into());
    }
    let envelope = unsafe { CStr::from_ptr(envelope_json) }
        .to_str()
        .map_err(|error| error.to_string())?;
    let format = unsafe { CStr::from_ptr(format) }
        .to_str()
        .map_err(|error| error.to_string())?;
    crate::ffi::shared::export_text_json(envelope, format)
}

/// The normative text export: `envelope_json` (an artifact envelope) rendered
/// in `format` — `"abnf"` (RFC 5234 with RFC 7405 `%i`/`%s` strings) or
/// `"ebnf"` (the W3C XML notation). A pure function of the envelope: the same
/// artifact bytes render byte-identical text, the `##` doc comments and the
/// artifact-checksum header included. The envelope renders as given — this
/// door verifies no checksum (the loaders do). Returns the owned text (free
/// with `parsanol_parg_free`) or NULL with last_error set: an unknown format,
/// or a construct no dialect spells, is named — never silently dropped.
///
/// # Safety
/// envelope_json and format must be non-NULL valid UTF-8 C strings.
/// Free a non-NULL result exactly once with `parsanol_parg_free`.
#[no_mangle]
pub unsafe extern "C" fn parsanol_parg_export_text(
    envelope_json: *const c_char,
    format: *const c_char,
) -> *mut c_char {
    finish_string(export_text_run(envelope_json, format))
}

// ============================================================================
// Constrained-decoding mask ABI (rs#530, additive): a TokenOracle/MaskEmitter
// handle per artifact entry + tokenizer vocabulary. `parsanol_mask_step`
// returns the next-step token bitmask in the llguidance wire format (bit i of
// word i/32, little-endian u32 words) — byte-identical to
// `TokenBitmask::to_wire`. Owned masks are freed with the existing
// `parsanol_parg_free`; handles with `parsanol_mask_free`.
// ============================================================================

/// Opaque handle to a constrained-decoding mask emitter (rs#530). Build
/// with `parsanol_mask_open`, step with `parsanol_mask_step`, release
/// with `parsanol_mask_free`. Usable from any thread: the session
/// oracle (which owns the artifact) sits behind a mutex, so concurrent
/// steps serialize — the runtimes call from one decode thread. The
/// oracle is STATEFUL (rs#743): the session memo cache is built once
/// here and shared across every candidate parse of every step, so a
/// mask no longer rebuilds the vocabulary and re-runs the recovery
/// pipeline per token.
pub struct ParsanolMask {
    oracle: std::sync::Mutex<crate::constrain::SessionOracle>,
}

/// Decode the vocabulary wire: `[{"id": u64, "text": str}, ...]`, ids unique.
fn c_parse_vocab(text: &str) -> Result<Vec<crate::constrain::Token>, String> {
    use crate::constrain::Token;
    let value: serde_json::Value =
        serde_json::from_str(text).map_err(|e| format!("vocabulary json error: {e}"))?;
    let items = value
        .as_array()
        .ok_or_else(|| "vocabulary json must be an array".to_string())?;
    if items.is_empty() {
        return Err("vocabulary json must be a non-empty array".into());
    }
    let mut vocab: Vec<Token> = Vec::with_capacity(items.len());
    for (index, item) in items.iter().enumerate() {
        let id = item
            .get("id")
            .and_then(serde_json::Value::as_u64)
            .ok_or_else(|| format!("vocabulary[{index}] lacks a u64 \"id\""))?;
        let text = item
            .get("text")
            .and_then(serde_json::Value::as_str)
            .ok_or_else(|| format!("vocabulary[{index}] lacks a string \"text\""))?;
        vocab.push(Token {
            id,
            text: text.to_string(),
        });
    }
    vocab.sort_by_key(|t| t.id);
    if vocab.windows(2).any(|pair| pair[0].id == pair[1].id) {
        return Err("vocabulary json has duplicate token ids".into());
    }
    Ok(vocab)
}

/// Open a mask-emitter handle over a checksum-verified artifact entry and
/// a tokenizer vocabulary. `entry` may be NULL for the artifact's default
/// entry. `vocab_json` may be NULL to derive the vocabulary from the
/// artifact's terminal vocabulary (ids 1..n by sorted terminal order);
/// otherwise it is `[{"id": u64, "text": str}, ...]`. Returns NULL with
/// `parsanol_c_last_error` set on any failure (bad JSON, checksum
/// rejection, unknown entry, bad vocabulary). Free with
/// `parsanol_mask_free`.
///
/// # Safety
/// artifact_json (and entry/vocab_json when non-NULL) must be valid
/// UTF-8 NUL-terminated C strings.
#[no_mangle]
pub unsafe extern "C" fn parsanol_mask_open(
    artifact_json: *const c_char,
    entry: *const c_char,
    vocab_json: *const c_char,
) -> *mut ParsanolMask {
    let result = (|| -> Result<ParsanolMask, String> {
        if artifact_json.is_null() {
            return Err("artifact must be non-NULL".into());
        }
        let text = CStr::from_ptr(artifact_json)
            .to_str()
            .map_err(|_| "artifact is not valid UTF-8".to_string())?;
        let artifact = crate::parg::PargArtifact::from_json(text).map_err(|e| e.to_string())?;
        let entry = if entry.is_null() {
            artifact
                .default_entry()
                .or_else(|| artifact.entry_names().first().copied())
                .ok_or_else(|| "envelope has no entries".to_string())?
                .to_string()
        } else {
            let name = CStr::from_ptr(entry)
                .to_str()
                .map_err(|_| "entry is not valid UTF-8".to_string())?;
            if !artifact.entry_names().contains(&name) {
                return Err(format!("unknown entry {name:?}"));
            }
            name.to_string()
        };
        let vocab = if vocab_json.is_null() {
            artifact
                .terminal_vocabulary()
                .into_iter()
                .enumerate()
                .map(|(index, text)| crate::constrain::Token {
                    id: (index + 1) as u64,
                    text,
                })
                .collect()
        } else {
            let vocab = CStr::from_ptr(vocab_json)
                .to_str()
                .map_err(|_| "vocabulary is not valid UTF-8".to_string())?;
            c_parse_vocab(vocab)?
        };
        let oracle = crate::constrain::SessionOracle::new(artifact, &entry, vocab)
            .map_err(|e| e.to_string())?;
        Ok(ParsanolMask {
            oracle: std::sync::Mutex::new(oracle),
        })
    })();
    match result {
        Ok(mask) => {
            c_set_error("");
            Box::into_raw(Box::new(mask))
        }
        Err(error) => {
            c_set_error(&error);
            std::ptr::null_mut()
        }
    }
}

/// The next-step bitmask at `text` (the consumed text so far): the
/// llguidance wire exactly as `TokenBitmask::to_wire` emits it —
/// `ceil(vocab_size / 32)` little-endian u32 words, bit i of word i/32 =
/// token i allowed. Writes the buffer pointer and its byte length
/// (the wire length, without the terminator) through `out_mask` /
/// `out_len`. An empty or drained mask is a valid all-zero buffer.
///
/// The buffer is a true CString allocation (NUL-terminated) but packed
/// bit words legitimately contain interior NUL bytes: always read
/// exactly `*out_len` bytes and never treat the pointer as a C string.
/// Free it exactly once with `parsanol_parg_free`.
///
/// # Safety
/// - `mask` must come from `parsanol_mask_open` and not be freed
/// - `text` must be valid for reads of `len` bytes (NULL or 0 = the
///   empty prefix)
/// - `out_mask`/`out_len` must be valid writable pointers
#[no_mangle]
pub unsafe extern "C" fn parsanol_mask_step(
    mask: *const ParsanolMask,
    text: *const c_char,
    len: usize,
    out_mask: *mut *mut c_char,
    out_len: *mut usize,
) -> c_int {
    if mask.is_null() || out_mask.is_null() || out_len.is_null() {
        c_set_error("null mask handle or out pointer");
        return PARSANOL_ERROR_NULL_POINTER;
    }
    let prefix = if text.is_null() || len == 0 {
        ""
    } else {
        match std::str::from_utf8(std::slice::from_raw_parts(text.cast::<u8>(), len)) {
            Ok(s) => s,
            Err(_) => {
                c_set_error("prefix text is not valid UTF-8");
                return PARSANOL_ERROR_PARSE_FAILED;
            }
        }
    };
    let handle = &*mask;
    // The session oracle serializes across threads (the mutex); a
    // poisoned lock means a step panicked mid-parse — report the
    // failure rather than reuse a possibly-inconsistent cache.
    let mut oracle = match handle.oracle.lock() {
        Ok(guard) => guard,
        Err(poisoned) => poisoned.into_inner(),
    };
    let mut buffer = oracle.mask_for_wire(prefix);
    *out_len = buffer.len();
    buffer.push(0); // the NUL terminator the shared free fn expects
    *out_mask = CString::from_vec_unchecked(buffer).into_raw();
    c_set_error("");
    PARSANOL_OK
}

/// Release a mask handle from `parsanol_mask_open`. Safe with NULL
/// (no-op). The handle is not the mask buffers: those belong to the
/// caller after `parsanol_mask_step` and free with `parsanol_parg_free`.
///
/// # Safety
/// `mask` must be a pointer returned by `parsanol_mask_open` that has
/// not been freed already.
#[no_mangle]
pub unsafe extern "C" fn parsanol_mask_free(mask: *mut ParsanolMask) {
    if !mask.is_null() {
        drop(Box::from_raw(mask));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;

    #[test]
    fn test_version() {
        let version = parsanol_version();
        let version_str = unsafe { CStr::from_ptr(version) }.to_str().unwrap();
        assert!(!version_str.is_empty());
    }

    /// A minimal checksum-valid envelope around one Str grammar.
    fn minimal_envelope() -> String {
        let envelope = serde_json::json!({
            "shape": "parsanol-tree/v2",
            "grammar": "Demo",
            "version": "1.0.0",
            "default_entry": "main",
            "entries": {
                "main": {
                    "root": "main",
                    "grammar": {"root": 0, "atoms": [{"Str": {"pattern": "ab"}}]}
                }
            }
        });
        let checksum = crate::parg::checksum_hex(&envelope).expect("checksum");
        let mut payload = envelope;
        payload["checksum"] = serde_json::Value::String(checksum);
        payload.to_string()
    }

    #[test]
    fn test_parg_parse_recovering_roundtrip() {
        let envelope = CString::new(minimal_envelope()).unwrap();
        let entry = CString::new("main").unwrap();

        let input = CString::new("ab").unwrap();
        let ok = unsafe {
            parsanol_parg_parse_recovering(envelope.as_ptr(), entry.as_ptr(), input.as_ptr())
        };
        assert!(!ok.is_null());
        let ok_str = unsafe { CStr::from_ptr(ok) }.to_string_lossy().into_owned();
        assert!(ok_str.contains(r#""ok":true"#), "ok wire: {ok_str}");
        unsafe { parsanol_parg_free(ok) };

        // A NULL entry selects the default entry.
        let ok_default = unsafe {
            parsanol_parg_parse_recovering(envelope.as_ptr(), std::ptr::null(), input.as_ptr())
        };
        assert!(!ok_default.is_null());
        unsafe { parsanol_parg_free(ok_default) };

        let bad = CString::new("zz").unwrap();
        let failed = unsafe {
            parsanol_parg_parse_recovering(envelope.as_ptr(), entry.as_ptr(), bad.as_ptr())
        };
        assert!(!failed.is_null(), "recovery never fails hard");
        let failed_str = unsafe { CStr::from_ptr(failed) }
            .to_string_lossy()
            .into_owned();
        assert!(failed_str.contains(r#""ok":false"#), "wire: {failed_str}");
        unsafe { parsanol_parg_free(failed) };

        // A tampered envelope is rejected by the checksum gate.
        let tampered =
            CString::new(minimal_envelope().replace("parsanol-tree/v2", "parsanol-tree/v3"))
                .unwrap();
        assert!(unsafe {
            parsanol_parg_parse_recovering(tampered.as_ptr(), entry.as_ptr(), input.as_ptr())
        }
        .is_null());
    }

    #[test]
    fn test_grammar_new_and_free() {
        let json =
            CString::new(r#"{"root": 0, "atoms": [{"Str": {"pattern": "hello"}}]}"#).unwrap();
        let grammar = unsafe { parsanol_grammar_new(json.as_ptr()) };
        assert!(!grammar.is_null());
        unsafe { parsanol_grammar_free(grammar) };
    }

    #[test]
    fn test_grammar_new_null() {
        let grammar = unsafe { parsanol_grammar_new(ptr::null()) };
        assert!(grammar.is_null());
    }

    #[test]
    fn test_parse_simple() {
        let json =
            CString::new(r#"{"root": 0, "atoms": [{"Str": {"pattern": "hello"}}]}"#).unwrap();
        let grammar = unsafe { parsanol_grammar_new(json.as_ptr()) };
        assert!(!grammar.is_null());

        // Parse succeeds only if the entire input is consumed
        let input = CString::new("hello").unwrap();
        let result = unsafe { parsanol_parse_simple(grammar, input.as_ptr()) };
        assert_eq!(result, PARSANOL_OK);

        // This fails because " world" is not consumed
        let partial_input = CString::new("hello world").unwrap();
        let result = unsafe { parsanol_parse_simple(grammar, partial_input.as_ptr()) };
        assert_eq!(result, PARSANOL_ERROR_PARSE_FAILED);

        let bad_input = CString::new("goodbye").unwrap();
        let result = unsafe { parsanol_parse_simple(grammar, bad_input.as_ptr()) };
        assert_eq!(result, PARSANOL_ERROR_PARSE_FAILED);

        unsafe { parsanol_grammar_free(grammar) };
    }

    #[test]
    fn test_c_parse_len_handles_interior_nul() {
        let json =
            CString::new(r#"{"root": 0, "atoms": [{"Str": {"pattern": "a\u0000b"}}]}"#).unwrap();
        let handle = unsafe { parsanol_c_register(json.as_ptr()) };
        assert_ne!(handle, 0);

        // "a\0b" with an explicit terminator: the length API must see all
        // three bytes, while the NUL-terminated API truncates at "a".
        let mut buf: [u8; 4] = *b"a\0b\0";
        let input = buf.as_mut_ptr().cast::<c_char>();

        let mut out = [0u64; 64];
        let n = unsafe { parsanol_c_parse_len(handle, input, 3, out.as_mut_ptr(), out.len()) };
        assert!(
            n > 0,
            "len-parse of interior-NUL input failed: {:?}",
            unsafe { CStr::from_ptr(parsanol_c_last_error()) }
                .to_str()
                .unwrap()
        );

        let n_old = unsafe { parsanol_c_parse(handle, input, out.as_mut_ptr(), out.len()) };
        assert_eq!(n_old, 0, "NUL-terminated parse should see only \"a\"");

        parsanol_c_release(handle);
    }

    #[test]
    fn test_parse_with_result() {
        let json =
            CString::new(r#"{"root": 0, "atoms": [{"Str": {"pattern": "hello"}}]}"#).unwrap();
        let grammar = unsafe { parsanol_grammar_new(json.as_ptr()) };
        assert!(!grammar.is_null());

        let input = CString::new("hello world").unwrap();
        let mut result_ptr: *mut ParsanolResult = ptr::null_mut();

        let rc = unsafe { parsanol_parse(grammar, input.as_ptr(), &mut result_ptr) };
        assert_eq!(rc, PARSANOL_OK);
        assert!(!result_ptr.is_null());

        let success = unsafe { parsanol_result_success(result_ptr) };
        assert_eq!(success, 1);

        let end_pos = unsafe { parsanol_result_end_pos(result_ptr) };
        assert_eq!(end_pos, 5);

        let ast_json = unsafe { parsanol_result_ast_json(result_ptr) };
        assert!(!ast_json.is_null());

        unsafe { parsanol_result_free(result_ptr) };
        unsafe { parsanol_grammar_free(grammar) };
    }

    #[test]
    fn test_grammar_atom_count() {
        let json = CString::new(r#"{"root": 0, "atoms": [{"Str": {"pattern": "hello"}}, {"Re": {"pattern": "[0-9]+"}}]}"#).unwrap();
        let grammar = unsafe { parsanol_grammar_new(json.as_ptr()) };
        assert!(!grammar.is_null());

        // After optimize(), unreferenced atoms are compacted away.
        // With root=0, only the Str at index 0 is reachable; Re at index 1 is dropped.
        let count = unsafe { parsanol_grammar_atom_count(grammar) };
        assert_eq!(count, 1);

        unsafe { parsanol_grammar_free(grammar) };
    }
}
