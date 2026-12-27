//! The packed artifact (format v2) doors of the Ruby extension.
//!
//! The extension is the Ruby runtime's engine tier, so a packed artifact
//! is loaded here, in-engine: the load verifies the sha256 over the
//! bytes and decodes only the small envelope. An entry's body (`grammar`,
//! `resync`) decodes the first time that entry is asked for; the whole
//! tree assembles only on an explicit whole-envelope read. The handles
//! live in a plain-data registry, like the grammar handles in
//! `parser.rs`, so the surface stays Ractor-safe: no Ruby object crosses
//! it.
//!
//! Parsanol::Native._parg_pack(json) -> the packed bytes
//! Parsanol::Native._parg_artifact_load(bytes) -> handle (the digest)
//! Parsanol::Native._parg_artifact_small_envelope_json(handle)
//! Parsanol::Native._parg_artifact_entry_body_json(handle, entry)
//! Parsanol::Native._parg_artifact_envelope_json(handle)
//! Parsanol::Native._parg_artifact_release(handle) -> true when removed

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

use magnus::{Error, RString, Ruby};

use crate::parg::PargArtifact;

static ARTIFACTS: OnceLock<Mutex<HashMap<u64, PargArtifact>>> = OnceLock::new();
static NEXT_ARTIFACT: AtomicU64 = AtomicU64::new(1);

fn artifacts() -> &'static Mutex<HashMap<u64, PargArtifact>> {
    ARTIFACTS.get_or_init(|| Mutex::new(HashMap::new()))
}

fn ruby_error(message: impl AsRef<str>) -> Error {
    Error::new(
        Ruby::get().unwrap().exception_arg_error(),
        message.as_ref().to_string(),
    )
}

fn insert_artifact(data: &[u8]) -> Result<u64, String> {
    let artifact = PargArtifact::from_bytes(data).map_err(|error| error.to_string())?;
    let handle = NEXT_ARTIFACT.fetch_add(1, Ordering::Relaxed);
    artifacts().lock().unwrap().insert(handle, artifact);
    Ok(handle)
}

/// Run `f` over the artifact behind `handle`. No Ruby code runs under the
/// registry lock.
fn with_artifact<T>(
    handle: u64,
    f: impl FnOnce(&PargArtifact) -> Result<T, String>,
) -> Result<T, String> {
    let map = artifacts().lock().unwrap();
    match map.get(&handle) {
        Some(artifact) => f(artifact),
        None => Err(format!("unknown artifact handle {handle}")),
    }
}

/// Verify a JSON artifact with the engine's own load, then pack it.
pub fn parg_pack(json: String) -> Result<RString, Error> {
    let bytes = PargArtifact::pack(&json).map_err(|error| ruby_error(error.to_string()))?;
    Ok(Ruby::get().unwrap().str_from_slice(&bytes))
}

/// Load a packed artifact: the digest over the bytes and the envelope
/// checks. Returns the handle.
pub fn parg_artifact_load(bytes: RString) -> Result<u64, Error> {
    // The engine calls no Ruby code while the borrow is live.
    let data = unsafe { bytes.as_slice() }.to_vec();
    insert_artifact(&data).map_err(ruby_error)
}

/// The envelope a load decodes: the scalars, the entries' roots and
/// bindings, the preprocess, tables and tests -- no grammar bodies.
pub fn parg_artifact_small_envelope_json(handle: u64) -> Result<String, Error> {
    with_artifact(handle, |artifact| {
        serde_json::to_string(artifact.small_envelope()).map_err(|error| error.to_string())
    })
    .map_err(ruby_error)
}

/// One entry's body members (`grammar`, `resync`) as a JSON object; a
/// packed artifact decodes that entry's block here, once.
pub fn parg_artifact_entry_body_json(handle: u64, entry: String) -> Result<String, Error> {
    with_artifact(handle, |artifact| Ok(artifact.entry_body_json(&entry))).map_err(ruby_error)
}

/// One entry's portable grammar wire as JSON text; nil when absent.
pub fn parg_artifact_entry_grammar_json(
    handle: u64,
    entry: String,
) -> Result<Option<String>, Error> {
    with_artifact(handle, |artifact| Ok(artifact.entry_grammar_json(&entry))).map_err(ruby_error)
}

/// The whole envelope: on a packed artifact every grammar body decodes
/// here.
pub fn parg_artifact_envelope_json(handle: u64) -> Result<String, Error> {
    with_artifact(handle, |artifact| {
        serde_json::to_string(artifact.envelope_value()).map_err(|error| error.to_string())
    })
    .map_err(ruby_error)
}

/// Release a handle. True when one was removed.
pub fn parg_artifact_release(handle: u64) -> bool {
    artifacts().lock().unwrap().remove(&handle).is_some()
}
