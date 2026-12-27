//! The normative text export as an extension door (parsanol-rs#902): the
//! engine renders an artifact envelope as RFC 5234 ABNF or W3C EBNF, so the
//! gem publishes the grammar document beside the artifact without a Ruby
//! port of the renderer. The envelope crosses as JSON text -- the bridge
//! every other door of this extension uses -- and the renderer is the one
//! the C ABI and the wasm `exportText` export call, so every tier renders
//! the same bytes and refuses in one voice.
//!
//! Parsanol::Native._parg_export_text(envelope_json, format) -> the text
//!
//! A refusal raises with the reason the C ABI leaves in its last error.

use magnus::{Error, Ruby};

/// The extension's refusal: the reason is the engine's own `Display` --
/// the text the C ABI leaves in its last error.
fn ruby_error(message: impl AsRef<str>) -> Error {
    Error::new(
        Ruby::get().unwrap().exception_arg_error(),
        message.as_ref().to_string(),
    )
}

/// The normative grammar text of an artifact envelope, from JSON text:
/// `format` is `"abnf"` (RFC 5234 with RFC 7405 strings) or `"ebnf"` (the
/// W3C XML notation).
pub fn export_text(envelope_json: &str, format: &str) -> Result<String, String> {
    crate::ffi::shared::export_text_json(envelope_json, format)
}

/// The normative ABNF/EBNF text of an artifact envelope.
pub fn parg_export_text(envelope_json: String, format: String) -> Result<String, Error> {
    export_text(&envelope_json, &format).map_err(ruby_error)
}
