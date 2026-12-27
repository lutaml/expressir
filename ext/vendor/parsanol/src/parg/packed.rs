//! The packed artifact (format v2, rs#799).
//!
//! A JSON artifact pays its DOM on every load: building the envelope tree
//! from the text is allocation-bound (the 364 KB `ieee` artifact is 12k
//! objects, 21k strings and 8.6k numbers), and an unsealed bake pays the
//! canonical walk on top. Decoding a binary encoding of the SAME tree does
//! not help -- measured: MessagePack 3.07 ms against JSON's 3.34 -- so the
//! packed format does not build the tree at load at all:
//!
//! ```text
//! magic "PARGBIN1"   8 bytes
//! sha256             32 bytes, over everything after it
//! index length       4 bytes, little-endian
//! index              MessagePack: the format version, the SMALL envelope
//!                    (every member but the entries' grammar bodies and the
//!                    compile-time metadata), the body blocks (entry, member,
//!                    offset, length), each touched entry's original member
//!                    order, and -- index format 2 (#1009) -- the top-level
//!                    metadata blocks (`lint`, `source`, `docs`, `tests`)
//!                    and the envelope's original top-level member order
//! body               the entry grammar bodies and metadata, MessagePack,
//!                    concatenated
//! ```
//!
//! A load verifies the digest and decodes the small envelope -- scalars,
//! bindings, preprocess, tables -- and an entry's grammar (or a skipped
//! compile-time metadata field) decodes from its block on FIRST USE. The
//! digest is the byte-exact superset proof (the sealed-bake model): only
//! an artifact that passed the JSON load's own verification is ever
//! packed, so the canonical `checksum` inside the envelope stays as
//! provenance and is not re-walked.
//! [`PargArtifact::envelope_value`](super::PargArtifact::envelope_value)
//! reassembles the whole tree, in the original member order, for the pure
//! functions that take it (export, schema).
//!
//! Index format 1 (engine 1.7.x-1.8.14) kept the metadata inline in the
//! small envelope; format 2 (rs#1009) moves it into lazy blocks. A loader
//! accepts both, and emits format 2.

use std::sync::{Arc, OnceLock};

use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest, Sha256};

use super::metadata;
use super::PargError;

/// The packed artifact's magic: `PARGBIN` plus the container version.
pub const MAGIC: [u8; 8] = *b"PARGBIN1";

/// The index format this engine emits: 2 adds lazy top-level metadata
/// blocks (rs#1009). A loader accepts formats 1 and 2 and refuses any
/// other.
pub const FORMAT_VERSION: u32 = 2;

/// The index formats a loader accepts: 1 (metadata inline in the small
/// envelope) and 2 (metadata in lazy blocks).
pub const SUPPORTED_FORMAT_VERSIONS: [u32; 2] = [1, 2];

const DIGEST_LEN: usize = 32;
const INDEX_LEN_BYTES: usize = 4;
const HEADER_LEN: usize = MAGIC.len() + DIGEST_LEN + INDEX_LEN_BYTES;

/// The entry members that live in the body, one block each.
const BODY_FIELDS: [&str; 2] = ["grammar", "resync"];

/// Whether a byte string opens as a packed artifact.
pub fn is_packed(bytes: &[u8]) -> bool {
    bytes.starts_with(&MAGIC)
}

pub(crate) fn is_body_field(field: &str) -> bool {
    BODY_FIELDS.contains(&field)
}

/// The entry members that live in the body, in the order the whole tree
/// carries them.
pub(crate) fn body_fields() -> &'static [&'static str] {
    &BODY_FIELDS
}

#[derive(Serialize, Deserialize)]
struct Index {
    format: u32,
    small: Value,
    blocks: Vec<Block>,
    /// The original member order of every entry that lost a body, so the
    /// whole tree reassembles exactly as the JSON loaded it.
    order: Vec<(String, Vec<String>)>,
    /// Index format 2 (#1009): the compile-time metadata fields moved out
    /// of the small envelope, one block each.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    meta_blocks: Vec<MetaBlock>,
    /// Index format 2: the envelope's original top-level member order
    /// (metadata fields included), so reassembly keeps the JSON's order.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    top_order: Vec<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Block {
    entry: String,
    field: String,
    offset: u64,
    length: u64,
}

/// A top-level compile-time metadata block (index format 2).
#[derive(Clone, Debug, Serialize, Deserialize)]
struct MetaBlock {
    field: String,
    offset: u64,
    length: u64,
}

/// Pack a VERIFIED envelope.
pub(crate) fn pack(envelope: &Value) -> Vec<u8> {
    let mut small = envelope.clone();
    let mut blocks = Vec::new();
    let mut order = Vec::new();
    let mut meta_blocks = Vec::new();
    let mut top_order: Vec<String> = small
        .as_object()
        .map(|top| top.keys().cloned().collect())
        .unwrap_or_default();
    let mut body: Vec<u8> = Vec::new();
    if let Some(entries) = small.get_mut("entries").and_then(Value::as_object_mut) {
        let names: Vec<String> = entries.keys().cloned().collect();
        for name in names {
            let Some(entry) = entries.get_mut(&name).and_then(Value::as_object_mut) else {
                continue;
            };
            let members: Vec<String> = entry.keys().cloned().collect();
            let mut touched = false;
            for field in BODY_FIELDS {
                let Some(value) = entry.remove(field) else {
                    continue;
                };
                touched = true;
                let offset = body.len() as u64;
                rmp_serde::encode::write_named(&mut body, &value).expect("a Value encodes");
                blocks.push(Block {
                    entry: name.clone(),
                    field: field.to_string(),
                    offset,
                    length: body.len() as u64 - offset,
                });
            }
            if touched {
                order.push((name, members));
            }
        }
    }
    // Index format 2 (#1009): the compile-time metadata fields move to
    // body blocks too, so a packed load never decodes them. The small
    // envelope keeps every runtime member in its original relative order.
    if let Some(top) = small.as_object_mut() {
        let names: Vec<String> = top.keys().cloned().collect();
        for name in names {
            if !metadata::is_metadata_field(&name) {
                continue;
            }
            let Some(value) = top.remove(&name) else {
                continue;
            };
            let offset = body.len() as u64;
            rmp_serde::encode::write_named(&mut body, &value).expect("a Value encodes");
            meta_blocks.push(MetaBlock {
                field: name,
                offset,
                length: body.len() as u64 - offset,
            });
        }
    }
    if meta_blocks.is_empty() {
        top_order.clear();
    }
    let index = Index {
        format: FORMAT_VERSION,
        small,
        blocks,
        order,
        meta_blocks,
        top_order,
    };
    let mut index_bytes = Vec::new();
    rmp_serde::encode::write_named(&mut index_bytes, &index).expect("the index encodes");
    let index_len = (index_bytes.len() as u32).to_le_bytes();
    let mut hasher = Sha256::new();
    hasher.update(index_len);
    hasher.update(&index_bytes);
    hasher.update(&body);
    let mut out = Vec::with_capacity(HEADER_LEN + index_bytes.len() + body.len());
    out.extend_from_slice(&MAGIC);
    out.extend_from_slice(&hasher.finalize());
    out.extend_from_slice(&index_len);
    out.extend_from_slice(&index_bytes);
    out.extend_from_slice(&body);
    out
}

pub(crate) struct Unpacked {
    small: Value,
    body: Arc<[u8]>,
    blocks: Vec<Block>,
    order: Vec<(String, Vec<String>)>,
    meta_blocks: Vec<MetaBlock>,
    top_order: Vec<String>,
}

impl Unpacked {
    /// The small envelope to verify and adopt, and the body blocks.
    pub(crate) fn split(self) -> (Value, PackedBodies) {
        (
            self.small,
            PackedBodies {
                body: self.body,
                slots: self
                    .blocks
                    .into_iter()
                    .map(|block| Slot {
                        entry: block.entry,
                        field: block.field,
                        range: (block.offset, block.length),
                        decoded: OnceLock::new(),
                    })
                    .collect(),
                meta_slots: self
                    .meta_blocks
                    .into_iter()
                    .map(|block| MetaSlot {
                        field: block.field,
                        range: (block.offset, block.length),
                        decoded: OnceLock::new(),
                    })
                    .collect(),
                order: self.order,
                top_order: self.top_order,
            },
        )
    }
}

pub(crate) fn unpack(bytes: &[u8]) -> Result<Unpacked, PargError> {
    if bytes.len() < HEADER_LEN || !is_packed(bytes) {
        return Err(PargError::InvalidEnvelope(
            "packed artifact: not a packed artifact",
        ));
    }
    let mut hasher = Sha256::new();
    hasher.update(&bytes[MAGIC.len() + DIGEST_LEN..]);
    let computed = hasher.finalize();
    let stored = &bytes[MAGIC.len()..MAGIC.len() + DIGEST_LEN];
    if computed[..] != stored[..] {
        return Err(PargError::ChecksumMismatch {
            stored: digest_hex(stored),
            computed: digest_hex(&computed),
        });
    }
    let index_len = u32::from_le_bytes(
        bytes[MAGIC.len() + DIGEST_LEN..HEADER_LEN]
            .try_into()
            .expect("four bytes"),
    ) as usize;
    let index_end = HEADER_LEN + index_len;
    if index_end > bytes.len() {
        return Err(PargError::InvalidEnvelope(
            "packed artifact: the index overruns the file",
        ));
    }
    let index: Index = rmp_serde::from_slice(&bytes[HEADER_LEN..index_end])
        .map_err(|_| PargError::InvalidEnvelope("packed artifact: the index does not decode"))?;
    if !SUPPORTED_FORMAT_VERSIONS.contains(&index.format) {
        return Err(PargError::InvalidEnvelope(
            "packed artifact: unsupported format version",
        ));
    }
    let body = &bytes[index_end..];
    let overruns = |offset: u64, length: u64| offset.saturating_add(length) > body.len() as u64;
    if index
        .blocks
        .iter()
        .any(|block| overruns(block.offset, block.length))
        || index
            .meta_blocks
            .iter()
            .any(|block| overruns(block.offset, block.length))
    {
        return Err(PargError::InvalidEnvelope(
            "packed artifact: a block overruns the body",
        ));
    }
    Ok(Unpacked {
        small: index.small,
        body: Arc::from(body),
        blocks: index.blocks,
        order: index.order,
        meta_blocks: index.meta_blocks,
        top_order: index.top_order,
    })
}

fn digest_hex(digest: &[u8]) -> String {
    let mut hex = String::with_capacity(7 + digest.len() * 2);
    hex.push_str("sha256:");
    for byte in digest {
        use std::fmt::Write as _;
        write!(hex, "{byte:02x}").expect("writing to a String cannot fail");
    }
    hex
}

/// The body blocks of one loaded packed artifact: each decodes once, on
/// the first use of its member, and every later reader shares it.
#[derive(Clone, Debug)]
pub(crate) struct PackedBodies {
    body: Arc<[u8]>,
    slots: Vec<Slot>,
    meta_slots: Vec<MetaSlot>,
    order: Vec<(String, Vec<String>)>,
    top_order: Vec<String>,
}

#[derive(Clone, Debug)]
struct Slot {
    entry: String,
    field: String,
    range: (u64, u64),
    decoded: OnceLock<Arc<Value>>,
}

/// A top-level compile-time metadata block (index format 2, rs#1009).
#[derive(Clone, Debug)]
struct MetaSlot {
    field: String,
    range: (u64, u64),
    decoded: OnceLock<Arc<Value>>,
}

/// Decode one MessagePack body block. A digest-valid block this engine
/// packed always decodes; a damaged block surfaces as `Null`.
fn decode_block(body: &[u8], range: (u64, u64)) -> Arc<Value> {
    let start = range.0 as usize;
    let end = start + range.1 as usize;
    match rmp_serde::from_slice::<Value>(&body[start..end]) {
        Ok(value) => Arc::new(value),
        Err(_) => Arc::new(Value::Null),
    }
}

impl PackedBodies {
    /// A member that lives in the body, decoded on first use.
    pub(crate) fn field(&self, entry: &str, field: &str) -> Option<&Value> {
        let slot = self
            .slots
            .iter()
            .find(|slot| slot.entry == entry && slot.field == field)?;
        let decoded = slot
            .decoded
            .get_or_init(|| decode_block(&self.body, slot.range));
        Some(decoded.as_ref())
    }

    /// Whether this packed artifact carries lazily-blocked top-level
    /// compile-time metadata (index format 2).
    pub(crate) fn has_metadata(&self) -> bool {
        !self.meta_slots.is_empty()
    }

    /// A top-level compile-time metadata field, decoded on first use.
    pub(crate) fn metadata(&self, field: &str) -> Option<&Value> {
        let slot = self.meta_slots.iter().find(|slot| slot.field == field)?;
        let decoded = slot
            .decoded
            .get_or_init(|| decode_block(&self.body, slot.range));
        Some(decoded.as_ref())
    }

    /// Put every top-level metadata block back into `base` (the small
    /// envelope, expanded or not), in the envelope's original member
    /// order. A packed artifact with no metadata blocks hands `base`
    /// back unchanged.
    pub(crate) fn assemble_top(&self, base: Value) -> Value {
        if !self.has_metadata() {
            return base;
        }
        let Value::Object(mut map) = base else {
            return base;
        };
        let mut out = serde_json::Map::with_capacity(map.len() + self.meta_slots.len());
        for name in &self.top_order {
            if let Some(value) = map.remove(name) {
                out.insert(name.clone(), value);
            } else if let Some(value) = self.metadata(name) {
                out.insert(name.clone(), value.clone());
            }
        }
        // Defensive: any member the recorded order did not name.
        for (key, value) in map {
            if !out.contains_key(&key) {
                out.insert(key, value);
            }
        }
        Value::Object(out)
    }

    /// Put every body back into `entries`, at its original member
    /// position; the entries the packer never touched stay as they are.
    pub(crate) fn reassemble_into(&self, entries: &mut serde_json::Map<String, Value>) {
        for (name, members) in &self.order {
            let Some(entry) = entries.get_mut(name).and_then(Value::as_object_mut) else {
                continue;
            };
            let mut kept = std::mem::take(entry);
            let mut restored = serde_json::Map::new();
            for member in members {
                let value = match kept.remove(member) {
                    Some(value) => value,
                    None => match self.field(name, member) {
                        Some(body) => body.clone(),
                        None => continue,
                    },
                };
                restored.insert(member.clone(), value);
            }
            restored.extend(kept);
            *entry = restored;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn envelope() -> Value {
        serde_json::json!({
            "shape": "parsanol-tree/v2",
            "entries": {
                "main": {"root": "main", "grammar": {"atoms": [{"Str": {"pattern": "a"}}], "root": 0}, "bindings": []},
                "other": {"root": "r", "resync": {"atoms": [], "root": 0}},
            },
            "tests": [{"kind": "accept", "input": "a"}],
        })
    }

    fn load(bytes: &[u8]) -> (Value, PackedBodies) {
        unpack(bytes).expect("unpacks").split()
    }

    fn whole(bytes: &[u8]) -> Value {
        let (small, bodies) = load(bytes);
        let mut whole = small;
        if let Some(entries) = whole.get_mut("entries").and_then(Value::as_object_mut) {
            bodies.reassemble_into(entries);
        }
        bodies.assemble_top(whole)
    }

    /// The index format 1 this engine emitted before rs#1009: the
    /// compile-time metadata stayed inline in the small envelope. The
    /// exact old layout, for the compatibility test.
    fn pack_format_1(envelope: &Value) -> Vec<u8> {
        let mut small = envelope.clone();
        let mut blocks = Vec::new();
        let mut order = Vec::new();
        let mut body: Vec<u8> = Vec::new();
        if let Some(entries) = small.get_mut("entries").and_then(Value::as_object_mut) {
            let names: Vec<String> = entries.keys().cloned().collect();
            for name in names {
                let Some(entry) = entries.get_mut(&name).and_then(Value::as_object_mut) else {
                    continue;
                };
                let members: Vec<String> = entry.keys().cloned().collect();
                let mut touched = false;
                for field in BODY_FIELDS {
                    let Some(value) = entry.remove(field) else {
                        continue;
                    };
                    touched = true;
                    let offset = body.len() as u64;
                    rmp_serde::encode::write_named(&mut body, &value).expect("a Value encodes");
                    blocks.push(Block {
                        entry: name.clone(),
                        field: field.to_string(),
                        offset,
                        length: body.len() as u64 - offset,
                    });
                }
                if touched {
                    order.push((name, members));
                }
            }
        }
        let index = Index {
            format: 1,
            small,
            blocks,
            order,
            meta_blocks: Vec::new(),
            top_order: Vec::new(),
        };
        let mut index_bytes = Vec::new();
        rmp_serde::encode::write_named(&mut index_bytes, &index).expect("the index encodes");
        let index_len = (index_bytes.len() as u32).to_le_bytes();
        let mut hasher = Sha256::new();
        hasher.update(index_len);
        hasher.update(&index_bytes);
        hasher.update(&body);
        let mut out = Vec::with_capacity(HEADER_LEN + index_bytes.len() + body.len());
        out.extend_from_slice(&MAGIC);
        out.extend_from_slice(&hasher.finalize());
        out.extend_from_slice(&index_len);
        out.extend_from_slice(&index_bytes);
        out.extend_from_slice(&body);
        out
    }

    #[test]
    fn the_packed_artifact_round_trips_the_whole_tree() {
        let envelope = envelope();
        let bytes = pack(&envelope);
        assert!(is_packed(&bytes));
        let (small, bodies) = load(&bytes);
        assert!(
            small["entries"]["main"].get("grammar").is_none()
                && small["entries"]["other"].get("resync").is_none(),
            "the bodies stay out of the small envelope"
        );
        assert_eq!(
            &bodies.field("main", "grammar").unwrap()["atoms"][0]["Str"]["pattern"],
            "a"
        );
        assert_eq!(whole(&bytes), envelope);
    }

    /// rs#1009: compile-time metadata is a lazy block too, so a packed
    /// load of a metadata-bearing artifact never decodes it.
    #[test]
    fn compile_time_metadata_rides_the_body_and_decodes_on_demand() {
        let mut envelope = envelope();
        envelope["lint"] = serde_json::json!({"order_warnings": ["w1", "w2"]});
        envelope["source"] = Value::String("grammar T { main = \"a\" }".to_string());
        let bytes = pack(&envelope);
        let (small, bodies) = load(&bytes);
        for field in metadata::METADATA_FIELDS {
            assert!(
                small.get(field).is_none(),
                "{field} stays out of the small envelope"
            );
        }
        assert!(bodies.has_metadata());
        assert!(
            bodies
                .meta_slots
                .iter()
                .all(|slot| slot.decoded.get().is_none()),
            "no metadata block decodes at load"
        );
        assert_eq!(bodies.metadata("lint").unwrap()["order_warnings"][1], "w2");
        assert_eq!(bodies.metadata("missing"), None);
        let restored = whole(&bytes);
        assert_eq!(restored, envelope, "the whole tree is the JSON's");
        let original: Vec<&String> = envelope.as_object().unwrap().keys().collect();
        let restored_keys: Vec<&String> = restored.as_object().unwrap().keys().collect();
        assert_eq!(restored_keys, original, "top-level order is preserved");
    }

    /// Index format 1 files (engine <= 1.8.14) stay loadable: their
    /// metadata is inline in the small envelope.
    #[test]
    fn a_format_1_index_still_loads() {
        let envelope = envelope();
        let bytes = pack_format_1(&envelope);
        let (small, bodies) = load(&bytes);
        assert!(small.get("tests").is_some(), "v1 metadata stays inline");
        assert!(!bodies.has_metadata());
        assert_eq!(whole(&bytes), envelope);
    }

    #[test]
    fn an_unsupported_index_format_refuses() {
        let envelope = envelope();
        let index = Index {
            format: 99,
            small: envelope,
            blocks: Vec::new(),
            order: Vec::new(),
            meta_blocks: Vec::new(),
            top_order: Vec::new(),
        };
        let mut index_bytes = Vec::new();
        rmp_serde::encode::write_named(&mut index_bytes, &index).expect("encodes");
        let index_len = (index_bytes.len() as u32).to_le_bytes();
        let mut hasher = Sha256::new();
        hasher.update(index_len);
        hasher.update(&index_bytes);
        let mut out = Vec::new();
        out.extend_from_slice(&MAGIC);
        out.extend_from_slice(&hasher.finalize());
        out.extend_from_slice(&index_len);
        out.extend_from_slice(&index_bytes);
        assert!(matches!(unpack(&out), Err(PargError::InvalidEnvelope(_))));
    }

    #[test]
    fn packing_is_deterministic_and_order_faithful() {
        let envelope = envelope();
        assert_eq!(pack(&envelope), pack(&envelope));
        let restored = whole(&pack(&envelope));
        let members: Vec<&str> = restored["entries"]["main"]
            .as_object()
            .unwrap()
            .keys()
            .map(String::as_str)
            .collect();
        assert_eq!(
            members,
            ["root", "grammar", "bindings"],
            "the original member order"
        );
        assert_eq!(restored, envelope);
    }

    #[test]
    fn every_tampered_byte_refuses() {
        let bytes = pack(&envelope());
        for position in [0_usize, 7, 8, 39, 40, 44, bytes.len() - 1] {
            let mut damaged = bytes.clone();
            damaged[position] ^= 0x01;
            assert!(
                unpack(&damaged).is_err(),
                "a flip at byte {position} must refuse"
            );
        }
        assert!(unpack(&bytes[..bytes.len() - 3]).is_err(), "truncated");
        assert!(unpack(b"{\"shape\"").is_err(), "JSON text is not packed");
        assert!(unpack(&MAGIC).is_err(), "a bare magic");
    }

    #[test]
    fn an_envelope_without_entries_packs_and_round_trips() {
        let envelope = serde_json::json!({"shape": "parsanol-tree/v2", "n": [1, 2.5, null]});
        let bytes = pack(&envelope);
        assert!(unpack(&bytes).expect("unpacks").split().1.slots.is_empty());
        assert_eq!(whole(&bytes), envelope);
    }

    #[test]
    fn a_block_decodes_once_and_is_shared() {
        let (_, bodies) = load(&pack(&envelope()));
        let first = bodies.field("main", "grammar").unwrap() as *const Value;
        let second = bodies.field("main", "grammar").unwrap() as *const Value;
        assert_eq!(first, second, "the decoded block is shared");
        assert!(
            bodies.field("main", "bindings").is_none(),
            "only body members"
        );
        assert!(bodies.field("missing", "grammar").is_none());
    }
}
