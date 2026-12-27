//! Compile-time-only envelope metadata (rs#1009).
//!
//! Four top-level envelope members are build-time diagnostics and
//! authoring material, never read while parsing: [`METADATA_FIELDS`] —
//! `lint` (order-dependence warnings), `source` (the embedded PARG
//! text), `docs` (rule doc comments) and `tests` (the inline test
//! list). On a large grammar the lint payload alone can outweigh the
//! runtime grammar several times over; every consumer that JSON-parsed
//! the whole envelope paid for it at load.
//!
//! This module gives the runtime load path two ways out:
//!
//! - **Skip at load.** `SkippingEnvelope` deserializes the envelope
//!   into a `serde_json::Value` without building trees for those four
//!   members: their text is kept verbatim (`SkippedMetadata`, one raw
//!   JSON slice each) and decoded only if a metadata accessor, the
//!   whole-envelope door, or an explicit materialization asks. A load
//!   that never reads them never decodes them.
//! - **Strip the artifact.** [`strip_runtime`] removes the fields from
//!   an envelope and re-derives the canonical `checksum` over what
//!   remains — the runtime artifact the sidecar contract describes
//!   (parsanol-ruby#640, parsanol-ruby#650 `lint: :omit`). The emitted
//!   JSON text is re-sealed with the byte tier (the same zero-hole
//!   protocol as the Ruby compiler's `Compiler.seal_json`), so the
//!   stripped runtime artifact loads on the fast sealed path; the
//!   in-memory [`crate::parg::PargArtifact::metadata_stripped_envelope`] carries the
//!   canonical checksum alone. `semantics_hash` (and `source_hash`, the
//!   bindings pairing pin) stay: stripping is a representation change,
//!   not a grammar change. [`lint_sidecar_json`] emits the companion
//!   `parg.lint-meta` sidecar (`<artifact>.meta.json`) bound to the
//!   stripped artifact's checksum, byte-compatible with the Ruby
//!   compiler's `Compiler.lint_meta_json`.
//!
//! The checksum contract is unchanged. A sealed (byte-tier verified)
//! artifact's digest already proves the exact bytes; that is what lets
//! the loader skip the metadata tree. An unsealed artifact's canonical
//! checksum covers the whole payload including metadata, so the loader
//! keeps the full-tree parse for it — as it does for a stripped
//! artifact, whose checksum covers only the runtime payload.

use std::fmt;
use std::sync::{Arc, OnceLock};

use serde::de::{MapAccess, Visitor};
use serde::Deserialize;
use serde_json::value::RawValue;
use serde_json::{Map, Value};
use sha2::{Digest, Sha256};

use super::{checksum_hex, PargError, SCHEMA_VERSION};

/// The top-level envelope members that are compile-time-only: never on
/// the runtime parse path.
pub const METADATA_FIELDS: [&str; 4] = ["lint", "source", "docs", "tests"];

/// The `kind` stamped into the lint sidecar (`<artifact>.meta.json`).
pub const LINT_META_KIND: &str = "parg.lint-meta";

/// Whether a top-level envelope member is compile-time-only metadata.
pub fn is_metadata_field(field: &str) -> bool {
    METADATA_FIELDS.contains(&field)
}

/// Compile-time metadata fields skipped during a JSON load, kept as
/// raw JSON text and decoded a field at a time on first read.
#[derive(Debug)]
pub(crate) struct SkippedMetadata {
    /// The top-level member order of the original envelope, so the
    /// whole tree reassembles in the order the JSON had it.
    order: Vec<String>,
    fields: Vec<SkippedField>,
}

#[derive(Debug)]
struct SkippedField {
    name: String,
    raw: Box<RawValue>,
    parsed: OnceLock<Value>,
}

impl SkippedField {
    fn value(&self) -> &Value {
        self.parsed
            .get_or_init(|| serde_json::from_str::<Value>(self.raw.get()).unwrap_or(Value::Null))
    }
}

impl SkippedMetadata {
    /// One skipped field, decoded on its first read.
    pub(crate) fn field(&self, name: &str) -> Option<&Value> {
        self.fields
            .iter()
            .find(|field| field.name == name)
            .map(SkippedField::value)
    }

    /// The whole envelope with the skipped fields put back at their
    /// original top-level positions.
    pub(crate) fn assemble_into(&self, runtime: &Value) -> Value {
        let Some(map) = runtime.as_object() else {
            return runtime.clone();
        };
        let mut whole = Map::with_capacity(self.order.len());
        for name in &self.order {
            if let Some(field) = self.fields.iter().find(|field| &field.name == name) {
                whole.insert(name.clone(), field.value().clone());
            } else if let Some(value) = map.get(name) {
                whole.insert(name.clone(), value.clone());
            }
        }
        // Defensive: any member the recorded order did not name.
        for (key, value) in map {
            if !whole.contains_key(key) {
                whole.insert(key.clone(), value.clone());
            }
        }
        Value::Object(whole)
    }
}

/// A JSON envelope parsed with the compile-time metadata fields skipped.
pub(crate) struct SkippingEnvelope {
    /// Every non-metadata top-level member as a tree.
    pub(crate) envelope: Value,
    /// The skipped metadata fields as raw JSON text; `None` when the
    /// artifact carries no metadata (nothing was skipped).
    pub(crate) metadata: Option<Arc<SkippedMetadata>>,
}

impl<'de> Deserialize<'de> for SkippingEnvelope {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: serde::Deserializer<'de>,
    {
        deserializer.deserialize_map(EnvelopeVisitor)
    }
}

struct EnvelopeVisitor;

impl<'de> Visitor<'de> for EnvelopeVisitor {
    type Value = SkippingEnvelope;

    fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("a PARG artifact envelope object")
    }

    fn visit_map<A>(self, mut access: A) -> Result<Self::Value, A::Error>
    where
        A: MapAccess<'de>,
    {
        let mut map = Map::new();
        let mut order: Vec<String> = Vec::new();
        let mut fields: Vec<SkippedField> = Vec::new();
        while let Some(key) = access.next_key::<String>()? {
            if is_metadata_field(&key) {
                // RawValue keeps the value's JSON text without building
                // the Value tree (no per-string/per-object allocations):
                // the metadata is scanned for syntax, not decoded.
                let raw: Box<RawValue> = access.next_value()?;
                if !order.contains(&key) {
                    order.push(key.clone());
                }
                if let Some(existing) = fields.iter_mut().find(|field| field.name == key) {
                    // Duplicate keys: last wins, like serde_json's map.
                    existing.raw = raw;
                    existing.parsed = OnceLock::new();
                } else {
                    fields.push(SkippedField {
                        name: key,
                        raw,
                        parsed: OnceLock::new(),
                    });
                }
            } else {
                let value: Value = access.next_value()?;
                if !order.contains(&key) {
                    order.push(key.clone());
                }
                map.insert(key, value);
            }
        }
        let metadata = if fields.is_empty() {
            None
        } else {
            Some(Arc::new(SkippedMetadata { order, fields }))
        };
        Ok(SkippingEnvelope {
            envelope: Value::Object(map),
            metadata,
        })
    }
}

/// Remove the compile-time metadata fields from an envelope (a full
/// envelope or a runtime one) and re-derive the canonical `checksum`
/// over what remains. The byte-exact `byte_checksum` is dropped — the
/// original text it attested no longer exists — and `semantics_hash`
/// is kept as the grammar's behavior fingerprint.
pub fn strip_runtime(envelope: &Value) -> Result<Value, PargError> {
    let Some(map) = envelope.as_object() else {
        return Err(PargError::InvalidEnvelope("top-level object"));
    };
    let had_checksum = map.contains_key("checksum");
    let mut stripped = map.clone();
    for field in METADATA_FIELDS {
        stripped.remove(field);
    }
    stripped.remove("byte_checksum");
    if had_checksum {
        let mut payload = stripped.clone();
        payload.remove("checksum");
        let checksum = checksum_hex(&Value::Object(payload))?;
        stripped.insert("checksum".to_string(), Value::String(checksum));
    }
    Ok(Value::Object(stripped))
}

/// Seal a stripped runtime envelope with the byte tier
/// (parsanol-ruby#443): the 64-zero placeholder is written at
/// `byte_checksum`, the trailing-newline text is hashed, and the stored
/// digest replaces the placeholder — the same protocol as the Ruby
/// compiler's `Compiler.seal_json` (parsanol-ruby#650).
fn seal_stripped_text(envelope: &Value) -> Result<String, PargError> {
    let mut sealed = envelope.clone();
    let Some(object) = sealed.as_object_mut() else {
        return Err(PargError::InvalidEnvelope("top-level object"));
    };
    object.insert("byte_checksum".to_string(), Value::String("0".repeat(64)));
    let zero_text = format!(
        "{}\n",
        serde_json::to_string(&sealed).map_err(PargError::Json)?
    );
    let digest = Sha256::digest(zero_text.as_bytes());
    let mut hex = String::with_capacity(digest.len() * 2);
    for byte in digest {
        use std::fmt::Write as _;
        let _ = write!(hex, "{byte:02x}");
    }
    if let Some(object) = sealed.as_object_mut() {
        object.insert(
            "byte_checksum".to_string(),
            Value::String(format!("sha256:{hex}")),
        );
    }
    let mut text = serde_json::to_string(&sealed).map_err(PargError::Json)?;
    text.push('\n');
    Ok(text)
}

/// The `parg.lint-meta` sidecar JSON (sorted keys, trailing newline)
/// binding the lint payload to the stripped runtime artifact's checksum
/// — byte-compatible with the Ruby compiler's `Compiler.lint_meta_json`
/// (parsanol-ruby#650). `None` when the artifact carried no `lint`.
pub fn lint_sidecar_json(runtime_envelope: &Value, lint: Option<&Value>) -> Option<String> {
    let lint = lint?;
    let checksum = runtime_envelope.get("checksum")?.as_str()?;
    // Sorted top-level keys, matching the Ruby sidecar's
    // `JSON.generate(canonicalize(payload))`.
    let mut payload = Map::new();
    payload.insert(
        "artifact_checksum".to_string(),
        Value::String(checksum.to_string()),
    );
    payload.insert(
        "kind".to_string(),
        Value::String(LINT_META_KIND.to_string()),
    );
    payload.insert("lint".to_string(), lint.clone());
    payload.insert(
        "schema_version".to_string(),
        Value::String(SCHEMA_VERSION.to_string()),
    );
    let mut text = serde_json::to_string(&Value::Object(payload)).ok()?;
    text.push('\n');
    Some(text)
}

impl super::PargArtifact {
    /// Remove the compile-time metadata fields from this artifact and
    /// return the runtime envelope with its canonical checksum
    /// re-derived (no byte seal). Reads the runtime members only —
    /// skipped metadata is never decoded.
    pub fn metadata_stripped_envelope(&self) -> Result<Value, PargError> {
        strip_runtime(self.runtime_envelope())
    }

    /// Remove compile-time metadata from a verified JSON artifact and
    /// return the stripped runtime artifact text. The input must verify
    /// through [`Self::from_json`]'s tiers; the canonical
    /// `checksum` is re-derived over the runtime payload and the text is
    /// re-sealed with the byte tier (the same `Compiler.seal_json`
    /// protocol as parsanol-ruby#650's `parg compile --lint-sidecar`),
    /// so the emitted artifact loads on the sealed fast path. The skipped
    /// metadata is not decoded. Equivalent to parsanol-ruby#640's
    /// metadata-stripping emission.
    pub fn strip_metadata_json(json_text: &str) -> Result<String, PargError> {
        let artifact = Self::from_json(json_text)?;
        let stripped = artifact.metadata_stripped_envelope()?;
        seal_stripped_text(&stripped)
    }

    /// As [`Self::strip_metadata_json`], plus the `parg.lint-meta`
    /// sidecar text bound to the stripped artifact's checksum when the
    /// source artifact carried a `lint` payload. This is the Rust
    /// counterpart of `parg compile --lint-sidecar` (parsanol-ruby#650):
    /// the runtime artifact omits the compile-time fields; the sidecar
    /// keeps the lint diagnostics and pins the checksum it describes.
    pub fn strip_metadata_with_lint_sidecar(
        json_text: &str,
    ) -> Result<(String, Option<String>), PargError> {
        let artifact = Self::from_json(json_text)?;
        let kept = artifact.lint_value().cloned();
        let stripped = artifact.metadata_stripped_envelope()?;
        let sidecar = lint_sidecar_json(&stripped, kept.as_ref());
        let text = seal_stripped_text(&stripped)?;
        Ok((text, sidecar))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_envelope() -> Value {
        serde_json::json!({
            "version": "1.0.0",
            "grammar": "Sample",
            "shape": "parsanol-tree/v2",
            "schema_version": "1.0.0",
            "entries": {
                "main": {"root": "main", "grammar": {"atoms": [{"Str": {"pattern": "a"}}], "root": 0}, "bindings": []}
            },
            "lint": {"order_warnings": ["w1", "w2"]},
            "tests": [{"kind": "accept", "input": "a"}],
            "docs": {"main": "the main rule"},
            "source": "grammar Sample version \"1.0.0\" {\n main = \"a\"\n entry main: main\n}\n",
            "source_hash": "deadbeef",
            "semantics_hash": "sha256:keep-me",
            "checksum": "sha256:stale",
        })
    }

    #[test]
    fn stripping_removes_exactly_the_compile_time_fields_and_resigns() {
        let full = sample_envelope();
        let stripped = strip_runtime(&full).expect("strips");
        for field in METADATA_FIELDS {
            assert!(stripped.get(field).is_none(), "{field} is removed");
        }
        assert_eq!(stripped["semantics_hash"], "sha256:keep-me");
        assert_eq!(stripped["source_hash"], "deadbeef");
        let mut payload = stripped.as_object().unwrap().clone();
        payload.remove("checksum");
        assert_eq!(
            stripped["checksum"],
            checksum_hex(&Value::Object(payload)).unwrap(),
            "the stripped artifact carries its own canonical checksum"
        );
    }

    #[test]
    fn stripping_is_idempotent() {
        let stripped = strip_runtime(&sample_envelope()).expect("strips");
        let again = strip_runtime(&stripped).expect("strips again");
        assert_eq!(again, stripped);
    }

    #[test]
    fn the_lint_sidecar_binds_the_stripped_checksum() {
        let full = sample_envelope();
        let lint = full.get("lint").cloned();
        let stripped = strip_runtime(&full).expect("strips");
        let sidecar = lint_sidecar_json(&stripped, lint.as_ref()).expect("sidecar");
        assert!(sidecar.ends_with('\n'));
        let parsed: Value = serde_json::from_str(&sidecar).unwrap();
        assert_eq!(parsed["kind"], "parg.lint-meta");
        assert_eq!(parsed["schema_version"], SCHEMA_VERSION);
        assert_eq!(parsed["artifact_checksum"], stripped["checksum"]);
        assert_eq!(parsed["lint"], full["lint"]);
        let keys: Vec<&str> = parsed
            .as_object()
            .unwrap()
            .keys()
            .map(String::as_str)
            .collect();
        assert_eq!(
            keys,
            ["artifact_checksum", "kind", "lint", "schema_version"]
        );
        assert!(lint_sidecar_json(&stripped, None).is_none());
    }

    #[test]
    fn the_skipping_parser_keeps_non_metadata_and_skips_metadata() {
        let full = sample_envelope();
        let text = serde_json::to_string(&full).unwrap();
        let parsed: SkippingEnvelope = serde_json::from_str(&text).expect("parses");
        assert!(parsed.metadata.is_some(), "metadata was seen and skipped");
        for field in METADATA_FIELDS {
            assert!(parsed.envelope.get(field).is_none(), "{field} skipped");
        }
        assert_eq!(parsed.envelope["grammar"], "Sample");
        assert_eq!(parsed.envelope["entries"]["main"]["root"], "main");
        let metadata = parsed.metadata.unwrap();
        assert_eq!(metadata.field("lint"), Some(&full["lint"]));
        assert_eq!(metadata.field("source"), Some(&full["source"]));
        let reassembled = metadata.assemble_into(&parsed.envelope);
        assert_eq!(reassembled, full);
        let keys: Vec<&String> = reassembled.as_object().unwrap().keys().collect();
        let original: Vec<&String> = full.as_object().unwrap().keys().collect();
        assert_eq!(keys, original, "and in the original member order");
    }

    #[test]
    fn an_envelope_without_metadata_skips_nothing() {
        let mut full = sample_envelope();
        for field in METADATA_FIELDS {
            full.as_object_mut().unwrap().remove(field);
        }
        let parsed: SkippingEnvelope =
            serde_json::from_str(&serde_json::to_string(&full).unwrap()).expect("parses");
        assert!(parsed.metadata.is_none());
        assert_eq!(parsed.envelope, full);
    }
}
