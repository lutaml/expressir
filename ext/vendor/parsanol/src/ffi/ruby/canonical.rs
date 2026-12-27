//! The canonical gate and the reverse writer as extension doors (issue
//! #906, legs 2 and 3): the engine halves the Ruby lens calls instead of
//! porting either. A value map crosses as JSON text -- the bridge every
//! other door of this extension uses -- so the RFC 8785 form and the
//! rendered text are the engine's, never a Ruby reimplementation's:
//! `JSON.generate` keeps insertion order and spells floats its own way.
//!
//! Parsanol::Native._parg_canonical_json(value_json) -> the canonical text
//! Parsanol::Native._parg_canonical_sha256(value_json) -> lowercase hex
//! Parsanol::Native._parg_render_templates(values_json, templates_json) -> the text
//! Parsanol::Native._parg_canonical_available() -> true
//!
//! A refusal raises with the reason the C ABI leaves in its last error, so
//! the cross-runtime contract reads the same on every tier.

use magnus::{Error, Ruby};

/// The extension's refusal: the reason is the engine's own `Display` --
/// the text the C ABI leaves in its last error.
fn ruby_error(message: impl AsRef<str>) -> Error {
    Error::new(
        Ruby::get().unwrap().exception_arg_error(),
        message.as_ref().to_string(),
    )
}

/// The JSON-text argument of the canonical doors: one value tree.
fn value_argument(name: &str, json: &str) -> Result<serde_json::Value, String> {
    serde_json::from_str(json).map_err(|error| format!("{name} is not valid JSON: {error}"))
}

/// RFC 8785 (JCS) canonical JSON of a value tree, from JSON text: object
/// keys sorted by UTF-16 code unit at every depth, no whitespace, floats
/// in the ECMAScript spelling.
pub fn canonical_json(value_json: &str) -> Result<String, String> {
    value_argument("value", value_json).and_then(|value| {
        crate::parg::canonical::canonical_json(&value).map_err(|error| error.to_string())
    })
}

/// The lowercase hex sha256 of [`canonical_json`]: the canonical gate a
/// runtime checks its own value map against.
pub fn canonical_sha256(value_json: &str) -> Result<String, String> {
    value_argument("value", value_json).and_then(|value| {
        crate::parg::canonical::canonical_sha256(&value).map_err(|error| error.to_string())
    })
}

/// The reverse writer, from JSON text: a value map rendered through the
/// emission templates keyed by its attributes (`{"attribute": "{field} ..."}`),
/// in the map's own order.
pub fn render_templates(values_json: &str, templates_json: &str) -> Result<String, String> {
    crate::parg::writer::render_templates_json(values_json, templates_json)
        .map_err(|error| error.to_string())
}

/// Whether the extension carries these doors: true wherever this module is
/// compiled, so a call site probes the same name on every runtime.
pub fn canonical_available() -> bool {
    true
}

/// Verify a value map against the gate: the RFC 8785 canonical text.
pub fn parg_canonical_json(value_json: String) -> Result<String, Error> {
    canonical_json(&value_json).map_err(ruby_error)
}

/// The canonical gate: the lowercase hex sha256 of the canonical text.
pub fn parg_canonical_sha256(value_json: String) -> Result<String, Error> {
    canonical_sha256(&value_json).map_err(ruby_error)
}

/// Render a value map through its emission templates.
pub fn parg_render_templates(values_json: String, templates_json: String) -> Result<String, Error> {
    render_templates(&values_json, &templates_json).map_err(ruby_error)
}

/// Whether the doors above are compiled in.
pub fn parg_canonical_available() -> bool {
    canonical_available()
}
