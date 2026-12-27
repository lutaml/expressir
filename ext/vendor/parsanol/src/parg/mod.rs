//! PARG artifact envelopes: the Rust consumer side of the parsanol grammar
//! language.
//!
//! PARG sources (`.pg`) are compiled by the Ruby-side `Parsanol::PARG` compiler
//! — one compiler, N consumers — into a checksummed JSON envelope. This
//! module loads an envelope, verifies its canonical sha256 checksum
//! (byte-compatible with the Ruby compiler's `Compiler.checksum`), and
//! extracts the portable [`Grammar`] of any entry for parsing.
//!
//! ```no_run
//! use parsanol::PargArtifact;
//!
//! let artifact = PargArtifact::from_path("artifacts/iso.json").unwrap();
//! let grammar = artifact.grammar("identifier").unwrap();
//! // parse `input` with PortableParser::new(&grammar, input, &mut arena)
//! ```
//!
//! # The checksum contract (rs#494)
//!
//! The canonical checksum is a compatibility contract between the
//! compiler that baked the artifact and this verifier: an envelope
//! with a byte array (`source`), float spellings (the B6 canonical
//! form), and a `checksum` field over the canonicalized payload minus
//! `checksum`/`byte_checksum`. Artifacts compiled by a compiler whose
//! canonicalization differs are refused at load — the refusal names
//! the artifact's `compiler_version` so consumers get version guidance
//! instead of a bare checksum error. The envelope's `compiler_version`
//! and `edition` fields are the machine-readable side of the matrix;
//! keep compilers and runtimes aligned on the same canonicalization
//! generation.
//!
//! # The packed carrier (format v2, rs#799)
//!
//! The same envelope travels as bytes. [`packed`] is the format: one
//! sha256 over the file, the small envelope in the index, each entry's
//! grammar in its own block. [`PargArtifact::pack`] verifies a JSON
//! artifact with the tiers above before packing it;
//! [`PargArtifact::from_bytes`] verifies the digest and decodes only the
//! small envelope, and an entry's grammar decodes on its first use. A
//! packed load is indistinguishable from the JSON load it was packed
//! from, and JSON artifacts stay loadable forever. `docs/PACKED-ARTIFACTS.md`
//! is the reference.

use std::collections::HashMap;
use std::fmt;
use std::fmt::Write as _;
use std::path::Path;
use std::sync::{Arc, Mutex};

use serde_json::Value;
use sha2::{Digest, Sha256};

pub mod bindings;
pub mod bindings_artifact;
pub mod canonical;
pub mod derive;
pub mod export;
pub mod export_text;
pub mod frontend;
pub mod generate;
pub mod metadata;
pub mod packed;
pub mod render;
pub mod schema;
pub mod suite;
pub mod writer;

use crate::portable::parser_analysis::ParserAnalysis;
use crate::portable::prepared::PreparedGrammar;
use crate::portable::Grammar;

/// Errors raised while loading or extracting from a PARG artifact envelope.
///
/// New failure modes arrive as the artifact schema grows; match with a
/// catch-all arm.
#[derive(Debug)]
#[non_exhaustive]
pub enum PargError {
    /// The envelope is not valid JSON.
    Json(serde_json::Error),
    /// The envelope is JSON but not shaped like an artifact.
    InvalidEnvelope(&'static str),
    /// A declared entry does not exist in the envelope.
    UnknownEntry(String),
    /// The stored checksum does not match the recomputed one. Never fall
    /// back: a mismatched artifact is a corrupt or tampered artifact.
    ChecksumMismatch {
        /// The `checksum` field stored in the envelope.
        stored: String,
        /// The checksum recomputed over the canonical payload.
        computed: String,
    },
    /// rs#494: the mismatch names the artifact's producer — usually a
    /// compiler whose canonicalization this runtime does not accept.
    /// The variant exists separately from [`PargError::ChecksumMismatch`]
    /// so exhaustive matches against the older shape keep compiling
    /// (variant additions are additive on this non_exhaustive enum).
    ChecksumCompilerMismatch {
        /// The `checksum` field stored in the envelope.
        stored: String,
        /// The checksum recomputed over the canonical payload.
        computed: String,
        /// The artifact's `compiler_version` (what produced it).
        compiler: String,
    },
    /// The payload is not a `parg-bindings` artifact (parsanol-ruby#432).
    InvalidBindingsArtifact(&'static str),
    /// The declared bindings artifact's checksum does not verify (#432).
    BindingsChecksumMismatch {
        /// The `checksum` field stored in the bindings artifact.
        stored: String,
        /// The checksum recomputed over the canonical payload.
        computed: String,
    },
    /// The bindings artifact declares a target the caller did not ask
    /// for (#432).
    BindingsTargetMismatch {
        /// The artifact's declared `target`.
        declared: String,
        /// The target the caller pinned.
        expected: String,
    },
    /// A bindings artifact declares a target name outside the set (#432).
    UnknownBindingsTarget(String),
    /// The bindings artifact's `binding_version` is not supported (#432).
    UnsupportedBindingVersion(i64),
    /// The bindings artifact does not pair with the parse artifact —
    /// grammar, version or source hash differ (#432).
    BindingsPairingMismatch(String),
    /// Filesystem access failed.
    Io(std::io::Error),
    /// A binding references an undeclared preprocess step.
    UnknownPreprocess(String),
    /// A preprocess step declares an op the engine does not implement.
    UnknownPreprocessOp(String),
    /// A binding references a table the artifact does not embed.
    UnknownTable(String),
    /// A binding path nests (`a.b` / `items[]` outside the leaf slot),
    /// which the flat binding contract does not support.
    NestedBindingPath {
        /// The offending binding's capture name.
        capture: String,
        /// The offending binding's path.
        path: String,
    },
    /// A value could not be cast to the binding's declared type.
    Cast(String, String),
    /// The artifact declares a shape contract this engine does not support.
    UnsupportedShape(String),
    /// rs#1007: the envelope's explicit `schema_version` is not a
    /// version this runtime supports, or is malformed (not the
    /// `major.minor.patch` string form). The payload is the offending
    /// value's text.
    UnsupportedSchemaVersion(String),
    /// A render spec references a variant the artifact does not declare.
    UnknownRenderVariant(String),
    /// A render segment type the engine does not implement.
    UnknownRenderSegment(String),
    /// The portable engine failed to parse the input.
    ParseFailed(String),
    /// Structured failure wire (F7): deepest offset, expected set, message.
    ParseWire {
        /// Byte offset of the deepest failure.
        offset: usize,
        /// One-based line of the deepest failure.
        line: usize,
        /// One-based column of the deepest failure.
        column: usize,
        /// The labels expected at that position (sorted, deduplicated).
        expected: Vec<String>,
        /// C4: ranked (position, expected) pairs, deepest first.
        ranked: Vec<(usize, Vec<String>)>,
        /// rs#1010: stable diagnostic code (`unexpected_token` /
        /// `unexpected_eof`).
        code: String,
        /// rs#1010: grammar rule names active at the deepest failure,
        /// outermost-first (empty when no rule names are available).
        rule_path: Vec<String>,
        /// rs#1010: canonical human-readable message.
        message: String,
    },
    /// A reject test unexpectedly parsed.
    UnexpectedParse(String),
    /// An example test's expected captures did not match the bound result.
    CaptureMismatch {
        /// The example's input.
        input: String,
        /// The mismatch description.
        detail: String,
    },
    /// Never constructed since floats were allowed to canonicalize (B6);
    /// kept so matchers written against 0.18.11 keep compiling.
    FloatInCanonicalJson,
    /// A rule-recursion guard aborted parsing, not a syntax refusal.
    RecursionLimitExceeded {
        /// Recursion depth at the guard.
        depth: usize,
        /// Configured rule-recursion budget.
        max_depth: usize,
    },
    /// VM atom-call depth reached the platform stack-resource guard.
    CallDepthLimitExceeded {
        /// VM atom-call depth at the guard.
        depth: usize,
        /// Configured VM atom-call budget.
        max_depth: usize,
    },
}

impl PargError {
    pub(crate) fn runtime_abort(
        error: crate::portable::ast::ParseError,
        call_depth_limit_hit: bool,
    ) -> Self {
        match error {
            crate::portable::ast::ParseError::RecursionLimitExceeded { depth, max_depth } => {
                if call_depth_limit_hit {
                    Self::CallDepthLimitExceeded { depth, max_depth }
                } else {
                    Self::RecursionLimitExceeded { depth, max_depth }
                }
            }
            other => Self::ParseFailed(other.to_string()),
        }
    }
}

impl fmt::Display for PargError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            PargError::Json(err) => write!(f, "PARG artifact is not valid JSON: {err}"),
            PargError::InvalidEnvelope(what) => {
                write!(f, "PARG artifact envelope is invalid: missing {what}")
            }
            PargError::UnknownEntry(entry) => write!(f, "PARG artifact has no entry {entry:?}"),
            PargError::ChecksumMismatch { stored, computed } => write!(
                f,
                "PARG artifact checksum mismatch: stored {stored:?}, computed {computed:?}"
            ),
            PargError::ChecksumCompilerMismatch {
                stored,
                computed,
                compiler,
            } => write!(
                f,
                "PARG artifact checksum mismatch: stored {stored:?}, computed {computed:?} — \
                 compiled by compiler {compiler:?}; this runtime accepts artifacts whose \
                 canonicalization matches its own compiler contract (compile with a \
                 compatible compiler version, or recompile this artifact)"
            ),
            PargError::InvalidBindingsArtifact(what) => {
                write!(f, "not a parg-bindings artifact: {what}")
            }
            PargError::BindingsChecksumMismatch { stored, computed } => write!(
                f,
                "bindings artifact checksum mismatch: stored {stored:?}, computed {computed:?}"
            ),
            PargError::BindingsTargetMismatch { declared, expected } => write!(
                f,
                "bindings artifact targets {declared:?}, not {expected:?}"
            ),
            PargError::UnknownBindingsTarget(target) => {
                write!(f, "unknown binding target {target:?}")
            }
            PargError::UnsupportedBindingVersion(version) => {
                write!(f, "unsupported binding_version {version}")
            }
            PargError::BindingsPairingMismatch(detail) => write!(
                f,
                "bindings artifact does not pair with the parse artifact: {detail}"
            ),
            PargError::UnknownPreprocess(name) => {
                write!(f, "preprocess step {name:?} not declared in artifact")
            }
            PargError::UnknownPreprocessOp(op) => write!(f, "unknown preprocess op {op:?}"),
            PargError::UnknownTable(name) => {
                write!(f, "artifact does not declare table {name:?}")
            }
            PargError::NestedBindingPath { capture, path } => write!(
                f,
                "binding {capture:?}: nested path {path:?} is not supported; bind the components instead"
            ),
            PargError::Cast(kind, value) => {
                write!(f, "cannot cast {value:?} to {kind}")
            }
            PargError::UnknownRenderVariant(v) => {
                write!(f, "render variant {v:?} not declared")
            }
            PargError::UnknownRenderSegment(t) => {
                write!(f, "unknown render segment {t:?}")
            }
            PargError::UnsupportedShape(shape) => {
                write!(f, "unsupported artifact shape {shape:?} (engine supports {SUPPORTED_SHAPE:?})")
            }
            PargError::UnsupportedSchemaVersion(version) => match parse_schema_version(version) {
                Some(_) => write!(
                    f,
                    "artifact schema_version {version:?} is not supported by this runtime \
                     (supports {SUPPORTED_SCHEMA_VERSION_MAJOR}.x.y) — upgrade parsanol or \
                     recompile the grammar"
                ),
                None => write!(
                    f,
                    "artifact schema_version {version:?} is malformed \
                     (expected a major.minor.patch string)"
                ),
            },
            PargError::ParseFailed(detail) => write!(f, "{detail}"),
            PargError::RecursionLimitExceeded { depth, max_depth } => write!(f,
                "PARG parse failed: {}", crate::portable::ast::ParseError::RecursionLimitExceeded { depth: *depth, max_depth: *max_depth }),
            PargError::CallDepthLimitExceeded { depth, max_depth } => write!(f,
                "PARG parse failed: VM call depth exceeded: depth {depth} exceeds limit of {max_depth}"),
            PargError::ParseWire { message, .. } => write!(f, "{message}"),
            PargError::UnexpectedParse(_input) => {
                write!(f, "expected the input to be rejected")
            }
            PargError::CaptureMismatch { detail, .. } => write!(f, "{detail}"),
            PargError::FloatInCanonicalJson => {
                write!(f, "floats are canonicalized, not refused")
            }
            PargError::Io(err) => write!(f, "PARG artifact could not be read: {err}"),
        }
    }
}

impl std::error::Error for PargError {}

impl PargError {
    /// The structured diagnostic for this error (rs#1010), when the
    /// error is a parse failure or a parse abort. Non-parse errors
    /// (artifact/IO/JSON problems) return `None`.
    pub fn diagnostic(&self) -> Option<crate::portable::diagnostic::ParseDiagnostic> {
        use crate::portable::diagnostic::{codes, ParseDiagnostic, SEVERITY_ERROR};
        match self {
            PargError::ParseWire {
                offset,
                line,
                column,
                expected,
                code,
                rule_path,
                message,
                ..
            } => Some(ParseDiagnostic {
                code: code.clone(),
                offset: *offset,
                line: *line,
                column: *column,
                expected: expected.clone(),
                rule_path: rule_path.clone(),
                message: message.clone(),
                severity: SEVERITY_ERROR.to_string(),
            }),
            PargError::RecursionLimitExceeded { .. } => Some(ParseDiagnostic::abort(
                codes::RECURSION_LIMIT,
                self.to_string(),
            )),
            PargError::CallDepthLimitExceeded { .. } => Some(ParseDiagnostic::abort(
                codes::CALL_DEPTH_LIMIT,
                self.to_string(),
            )),
            _ => None,
        }
    }
}

/// The parsanol-shape contract this engine supports (F8). A mismatching
/// artifact is refused loudly at load, never parsed with wrong semantics.
pub const SUPPORTED_SHAPE: &str = "parsanol-tree/v2";

/// The explicit artifact schema version this compiler emits (rs#1007).
/// `major.minor.patch`: breaking envelope-schema changes bump the major,
/// additive fields the minor, corrections the patch.
pub const SCHEMA_VERSION: &str = "1.0.0";

/// The schema-version major this engine loads (rs#1007): any `1.x.y`
/// artifact loads; a different major refuses at load.
pub const SUPPORTED_SCHEMA_VERSION_MAJOR: u64 = 1;

/// The highest binding_version this engine executes (grow-with-minor,
/// rs#147): 1 = the v1 preprocess vocabulary (`table_lookup`); 2 adds
/// `const_map`, `default_when_absent`, and `rename`. Artifacts
/// declaring a higher level refuse at load.
pub const SUPPORTED_BINDING_VERSION: i64 = 2;

/// A verified PARG artifact envelope.
///
/// The checksum is verified at load time; a `PargArtifact` value never
/// exists for a mismatched envelope.
#[derive(Debug, Clone)]
pub struct PargArtifact {
    /// The verified envelope. On a JSON load it is the whole tree unless
    /// compile-time metadata was skipped (rs#1009): then the four
    /// metadata fields live in `metadata` and this is every runtime
    /// member. On a packed load (format v2) it is every member but the
    /// entry grammar bodies (which live in `packed` and decode on first
    /// use) and the lazy metadata blocks -- the whole tree is
    /// [`Self::envelope_value`].
    envelope: Value,
    /// Compile-time metadata (`lint`, `source`, `docs`, `tests`) skipped
    /// on a sealed JSON load, kept as raw JSON text and decoded only on
    /// demand (rs#1009). `None` on a full parse or a packed load.
    metadata: Option<Arc<metadata::SkippedMetadata>>,
    /// The entry grammar bodies of a packed artifact; `None` on a JSON
    /// load.
    packed: Option<packed::PackedBodies>,
    /// The whole tree of a packed artifact (or of a JSON load whose
    /// metadata was skipped), assembled once.
    whole_envelope: std::sync::OnceLock<Value>,
    /// The small envelope on a packed load whose metadata rides lazy
    /// blocks: assembled once, on the first `small_envelope()` ask.
    small_with_metadata: std::sync::OnceLock<Value>,
    /// Decoded grammars per entry, filled on first parse. The envelope
    /// is immutable after the verified load, so the decode is a pure
    /// cache: without it every `parse_and_bind` re-ran
    /// `serde_json::from_value` over the artifact's atom list — the
    /// dominant per-parse fixed cost on artifact-sized grammars
    /// (rs#486). Clones share the cache.
    grammar_cache: EntryCache,
    /// Lowered generators per render variant (rs#459 slice 2), same
    /// pure-cache discipline. Clones share.
    generators: GeneratorCache,
    /// Lowered derive templates per name (rs#459 slice 2). Clones share.
    gen_templates: TemplateCache,
    legacy_rule_identities: std::sync::OnceLock<std::collections::BTreeMap<String, Vec<usize>>>,
    /// rs#1010 rule-name tables per entry (atom id -> rule name),
    /// verified against the envelope's own entry grammar the same way
    /// `legacy_rule_identities` verifies memo identity. Lazy: filled
    /// only when a failure diagnostic needs the rule path.
    rule_name_tables:
        std::sync::OnceLock<std::collections::BTreeMap<String, Arc<Vec<Option<String>>>>>,
}

/// One decoded, analyzed entry: the grammar, its ascii-state-match
/// atoms, and the parser analyses — computed once per entry instead of
/// per parse (rs#486).
#[derive(Debug)]
pub(crate) struct DecodedEntry {
    pub(crate) grammar: Grammar,
    pub(crate) ascii_matches: Vec<usize>,
    pub(crate) analysis: Arc<ParserAnalysis>,
}

type EntryCache = Arc<Mutex<HashMap<String, Arc<DecodedEntry>>>>;
type GeneratorCache = Arc<Mutex<HashMap<String, Arc<generate::Generator>>>>;
type TemplateCache = Arc<Mutex<HashMap<String, Arc<generate::GenTemplate>>>>;

/// The edition spellings this runtime loads: edition 2 (named trees +
/// explicit spans) is the only edition — edition 1 was removed, so its
/// spellings normalize to `None` and the artifact is rejected at load
/// with the recompile instruction. Absent field = edition 2.
/// Public so the parity gates normalize both sides the same way.
pub fn normalize_edition(value: Option<&Value>) -> Option<u8> {
    match value {
        None | Some(Value::Null) => Some(2),
        Some(Value::Number(n)) => match n.as_u64() {
            Some(2) => Some(2),
            _ => None,
        },
        Some(Value::String(s)) => match s.as_str() {
            "2" | "v2" => Some(2),
            _ => None,
        },
        Some(_) => None,
    }
}

fn collect_terminals(atoms: &[Value], terms: &mut Vec<String>) {
    for atom in atoms {
        if let Some(obj) = atom.as_object() {
            if let Some(kind) = obj.keys().next() {
                match kind.as_str() {
                    "Str" => {
                        if let Some(p) = obj[kind].get("pattern").and_then(Value::as_str) {
                            terms.push(p.to_string());
                        }
                    }
                    "Re" => {
                        if let Some(p) = obj[kind].get("pattern").and_then(Value::as_str) {
                            terms.push(p.to_string());
                        }
                    }
                    _ => {}
                }
            }
        }
    }
}

impl PargArtifact {
    /// Recover only identities witnessed by the exact source compiler. The
    /// wire graph stays untouched. Old/uncompilable sources or a different
    /// emitter graph retain the original per-atom memo behavior.
    fn legacy_rule_identity(&self, entry: &str) -> Option<&[usize]> {
        self.legacy_rule_identities
            .get_or_init(|| {
                let mut identities = std::collections::BTreeMap::new();
                let Some(source) = self.source() else {
                    return identities;
                };
                let Ok((mut parsed, mode, glue, state_decls)) =
                    frontend::parser::parse_grammar_mode_glue_state(source)
                else {
                    return identities;
                };
                if frontend::imports::merge_with_atomic(
                    &mut parsed.document,
                    &[],
                    &mut parsed.atomic_rules,
                )
                .is_err()
                {
                    return identities;
                }
                // Some producer versions place entry declarations after the
                // grammar block. Their verified envelope retains the roots even
                // when this frontend version parses only the block itself.
                if let Some(entries) = self.envelope.get("entries").and_then(Value::as_object) {
                    for (name, entry) in entries {
                        if !parsed.document.entries.iter().any(|(n, _)| n == name) {
                            if let Some(root) = entry.get("root").and_then(Value::as_str) {
                                parsed
                                    .document
                                    .entries
                                    .push((name.clone(), root.to_owned()));
                            }
                        }
                    }
                }
                let tables = frontend::compile::Tables::default();
                let Ok(mut compiler) = frontend::compile::compiler_for_legacy_identity_state(
                    &parsed.document,
                    &tables,
                    &parsed.atomic_rules,
                    mode.as_deref(),
                    &glue,
                    &state_decls,
                ) else {
                    return identities;
                };
                for (name, rule) in &parsed.document.entries {
                    let Ok(grammar) = compiler.compile_entry_grammar(rule) else {
                        continue;
                    };
                    let Ok(wire) = serde_json::to_value(&grammar) else {
                        continue;
                    };
                    if self.entry_value(name, "grammar") == Some(&wire) {
                        identities.insert(
                            name.clone(),
                            compiler.legacy_rule_identity(grammar.atoms.len()),
                        );
                    }
                }
                identities
            })
            .get(entry)
            .map(Vec::as_slice)
    }

    /// Recover the rule-name table of an entry (rs#1010): `table[atom
    /// id] = rule name` for the grammar's rule body root atoms, built
    /// from the envelope's PARG source only when the recompiled grammar
    /// matches the stored entry grammar wire exactly. Returns `None`
    /// when the source is absent/foreign (rule_path stays empty).
    /// Computed lazily — callers ask only on failure paths.
    pub fn rule_name_table(&self, entry: &str) -> Option<Arc<Vec<Option<String>>>> {
        self.rule_name_tables
            .get_or_init(|| {
                let mut tables = std::collections::BTreeMap::new();
                let Some(source) = self.source() else {
                    return tables;
                };
                let Ok((mut parsed, mode, glue, state_decls)) =
                    frontend::parser::parse_grammar_mode_glue_state(source)
                else {
                    return tables;
                };
                if frontend::imports::merge_with_atomic(
                    &mut parsed.document,
                    &[],
                    &mut parsed.atomic_rules,
                )
                .is_err()
                {
                    return tables;
                }
                if let Some(entries) = self.envelope.get("entries").and_then(Value::as_object) {
                    for (name, entry) in entries {
                        if !parsed.document.entries.iter().any(|(n, _)| n == name) {
                            if let Some(root) = entry.get("root").and_then(Value::as_str) {
                                parsed
                                    .document
                                    .entries
                                    .push((name.clone(), root.to_owned()));
                            }
                        }
                    }
                }
                let tables_default = frontend::compile::Tables::default();
                let Ok(mut compiler) = frontend::compile::compiler_for_legacy_identity_state(
                    &parsed.document,
                    &tables_default,
                    &parsed.atomic_rules,
                    mode.as_deref(),
                    &glue,
                    &state_decls,
                ) else {
                    return tables;
                };
                for (name, rule) in &parsed.document.entries {
                    let Ok(grammar) = compiler.compile_entry_grammar(rule) else {
                        continue;
                    };
                    let Ok(wire) = serde_json::to_value(&grammar) else {
                        continue;
                    };
                    if self.entry_value(name, "grammar") == Some(&wire) {
                        tables.insert(
                            name.clone(),
                            Arc::new(compiler.rule_name_table(grammar.atoms.len())),
                        );
                    }
                }
                tables
            })
            .get(entry)
            .cloned()
    }

    /// Parse an entry and return its structured diagnostic (rs#1010):
    /// `Ok(None)` on acceptance, `Ok(Some(diagnostic))` on a syntax
    /// rejection, `Err` for artifact/runtime aborts. The JSON form of
    /// the diagnostic is the shared cross-runtime wire
    /// (`ParseDiagnostic::to_json`).
    pub fn parse_diagnostic(
        &self,
        entry: &str,
        input: &str,
    ) -> Result<Option<crate::portable::diagnostic::ParseDiagnostic>, PargError> {
        match self.parse_shape(entry, input) {
            Ok(_) => Ok(None),
            Err(error) => match error.diagnostic() {
                Some(diagnostic) => Ok(Some(diagnostic)),
                None => Err(error),
            },
        }
    }

    /// Parse and verify an envelope from its JSON text. When the bake
    /// sealed the file (parsanol-ruby#443), the byte-level checksum is
    /// verified first: a zero-hole sha256 over the exact input text, one
    /// O(bytes) pass before any structural work.
    ///
    /// On a sealed artifact the compile-time metadata (`lint`, `source`,
    /// `docs`, `tests`) is skipped at load (rs#1009): the four fields are
    /// kept as raw JSON slices, decoded only when a metadata accessor or
    /// the whole-envelope read asks. An unsealed artifact's canonical
    /// checksum covers the whole payload including metadata, so it takes
    /// the full-tree parse.
    pub fn from_json(text: &str) -> Result<Self, PargError> {
        let instrument = LoadInstrument::start();
        // rs#799: the zero-hole digest is independent of the structural
        // parse -- both consume the same immutable text. The raw scan is
        // only a HINT (it cannot tell a key from a string body); the
        // parsed envelope decides whether the precomputed digest is
        // adopted, and any disagreement falls back to the sequential
        // tier.
        let raw_stored = raw_byte_checksum(text);
        // rs#1009: a sealed artifact verifies from its raw bytes, so the
        // compile-time metadata never needs a Value tree: parse the
        // top-level object with those four fields kept as raw JSON.
        // Anything not starting with `{` takes the full parse so the
        // non-object error shapes (`InvalidEnvelope`) stay unchanged.
        let skip_metadata = raw_stored.is_some() && text.trim_start().starts_with('{');
        let (envelope, metadata, prehashed) = if skip_metadata {
            let (parsed, prehashed) = parse_with_byte_digest(text, raw_stored, |text| {
                serde_json::from_str::<metadata::SkippingEnvelope>(text)
            });
            let skipping = parsed.map_err(PargError::Json)?;
            (skipping.envelope, skipping.metadata, prehashed)
        } else {
            let (parsed, prehashed) = parse_with_byte_digest(text, raw_stored, |text| {
                serde_json::from_str::<Value>(text)
            });
            let envelope: Value = parsed.map_err(PargError::Json)?;
            (envelope, None, prehashed)
        };
        let byte_verified = verify_byte_tier_prehashed(&envelope, text, prehashed, raw_stored)?;
        let parse_done = instrument.ms();
        // The skipped parse is only usable when the byte tier proved the
        // bytes: the canonical tier covers the skipped payload too. The
        // raw scan is a hint, so a false positive falls back to the
        // full-tree parse before verification.
        let (envelope, metadata) = if metadata.is_some() && !byte_verified {
            let full: Value = serde_json::from_str(text).map_err(PargError::Json)?;
            (full, None)
        } else {
            (envelope, metadata)
        };
        check_envelope(&envelope)?;
        // The byte-exact tier is the superset proof: when it verifies,
        // the artifact is byte-identical to its bake and the canonical
        // tier is redundant -- and, cross-language, actively wrong
        // (its JSON key ordering is the producer language's).
        // parsanol-ts#102: ruby-baked artifacts failed the canonical
        // tier in the wasm and could not load through the browser.
        let mut canonical_verify = None;
        if !byte_verified {
            let canonical = LoadInstrument::start();
            verify_checksum(&envelope)?;
            canonical_verify = Some(canonical.ms());
        }
        if instrument.enabled() {
            match canonical_verify {
                Some(canonical_ms) => eprintln!(
                    "ARTIFACT-LOAD bytes={bytes} total={total:.2}ms parse+digest={parse:.2}ms canonical={canonical:.2}ms",
                    bytes = text.len(),
                    total = instrument.ms(),
                    parse = parse_done,
                    canonical = canonical_ms,
                ),
                None => eprintln!(
                    "ARTIFACT-LOAD bytes={bytes} total={total:.2}ms parse+digest={parse:.2}ms byte-tier=verified metadata_skipped={skipped}",
                    bytes = text.len(),
                    total = instrument.ms(),
                    parse = parse_done,
                    skipped = metadata.is_some(),
                ),
            }
        }
        Ok(Self::adopted(envelope, None, metadata))
    }

    /// Load and verify a PACKED artifact (format v2, rs#799). The digest
    /// over the bytes is the verification -- only an artifact that passed
    /// [`Self::from_json`]'s own tiers is ever packed -- and the load
    /// decodes the small envelope only: an entry's grammar decodes from
    /// its block on first use, and compile-time metadata (index format 2,
    /// rs#1009) from its own block. The envelope checks are the JSON
    /// load's.
    pub fn from_bytes(bytes: &[u8]) -> Result<Self, PargError> {
        let instrument = LoadInstrument::start();
        let (small, bodies) = packed::unpack(bytes)?.split();
        let verified = instrument.ms();
        check_envelope(&small)?;
        if instrument.enabled() {
            eprintln!(
                "ARTIFACT-LOAD bytes={bytes} total={total:.2}ms packed=verified digest+index={verified:.2}ms metadata_skipped={skipped}",
                bytes = bytes.len(),
                total = instrument.ms(),
                skipped = bodies.has_metadata(),
            );
        }
        Ok(Self::adopted(small, Some(bodies), None))
    }

    /// Whether this artifact was loaded packed (format v2).
    pub fn is_packed(&self) -> bool {
        self.packed.is_some()
    }

    /// Pack this VERIFIED artifact in the binary format (format v2): the
    /// digest covers every byte after it, and a packed load verifies
    /// without building the tree.
    pub fn to_binary(&self) -> Vec<u8> {
        packed::pack(self.envelope_value())
    }

    /// Verify a JSON artifact, then pack it: the only way a packed
    /// artifact comes to exist, so its provenance chain is the JSON's.
    pub fn pack(json_text: &str) -> Result<Vec<u8>, PargError> {
        Ok(Self::from_json(json_text)?.to_binary())
    }

    /// Adopt a VERIFIED envelope with empty per-entry caches.
    fn adopted(
        envelope: Value,
        packed: Option<packed::PackedBodies>,
        metadata: Option<Arc<metadata::SkippedMetadata>>,
    ) -> Self {
        Self {
            envelope,
            metadata,
            packed,
            whole_envelope: std::sync::OnceLock::new(),
            small_with_metadata: std::sync::OnceLock::new(),
            grammar_cache: Arc::new(Mutex::new(HashMap::new())),
            generators: Arc::new(Mutex::new(HashMap::new())),
            gen_templates: Arc::new(Mutex::new(HashMap::new())),
            legacy_rule_identities: std::sync::OnceLock::new(),
            rule_name_tables: std::sync::OnceLock::new(),
        }
    }

    /// The envelope's runtime members as loaded: every member except the
    /// entry grammar bodies (packed loads) and the compile-time metadata
    /// the load skipped. This is the metadata-free view; a consumer that
    /// needs `lint`/`source`/`docs`/`tests` asks [`Self::source`],
    /// [`Self::tests`] or [`Self::envelope_value`], which materialize
    /// them.
    pub(crate) fn runtime_envelope(&self) -> &Value {
        &self.envelope
    }

    /// Whether the load skipped compile-time metadata (kept lazily, not
    /// decoded): true for a sealed JSON artifact or a format-2 packed
    /// artifact that carries any of `lint`, `source`, `docs`, `tests`.
    pub fn metadata_skipped(&self) -> bool {
        self.metadata.is_some()
            || self
                .packed
                .as_ref()
                .is_some_and(|packed| packed.has_metadata())
    }

    /// A top-level compile-time metadata member, decoded on first read
    /// when the load skipped it; otherwise read from the envelope.
    fn metadata_value(&self, field: &str) -> Option<&Value> {
        if let Some(metadata) = &self.metadata {
            return metadata.field(field);
        }
        if let Some(packed) = self.packed.as_ref().filter(|packed| packed.has_metadata()) {
            return packed.metadata(field);
        }
        self.envelope.get(field)
    }

    /// The `lint` payload (compile-time metadata, materialized on read).
    fn lint_value(&self) -> Option<&Value> {
        self.metadata_value("lint")
    }

    /// The language edition the artifact's trees carry (ruby#357):
    /// 2 = fully named trees, the only edition.
    pub fn edition(&self) -> u8 {
        normalize_edition(self.envelope.get("edition")).unwrap_or(2)
    }

    /// Parse and verify an envelope from a file.
    pub fn from_path(path: impl AsRef<Path>) -> Result<Self, PargError> {
        let read = LoadInstrument::start();
        let bytes = std::fs::read(path).map_err(PargError::Io)?;
        if read.enabled() {
            eprintln!(
                "ARTIFACT-LOAD read={:.2}ms bytes={}",
                read.ms(),
                bytes.len()
            );
        }
        // The format is the file's: the magic opens a packed artifact.
        if packed::is_packed(&bytes) {
            return Self::from_bytes(&bytes);
        }
        let text = String::from_utf8(bytes)
            .map_err(|_| PargError::InvalidEnvelope("the artifact text is not UTF-8"))?;
        Self::from_json(&text)
    }

    /// The grammar version declared in the PARG source header.
    pub fn version(&self) -> Option<&str> {
        self.envelope.get("version").and_then(Value::as_str)
    }

    /// The grammar name declared in the PARG source header.
    pub fn grammar_name(&self) -> Option<&str> {
        self.envelope.get("grammar").and_then(Value::as_str)
    }

    /// The parsanol-shape contract the artifact was compiled against.
    pub fn shape(&self) -> Option<&str> {
        self.envelope.get("shape").and_then(Value::as_str)
    }

    /// The explicit envelope schema version (`1.0.0`); `None` on a
    /// legacy artifact that predates the field (or carries null).
    pub fn schema_version(&self) -> Option<&str> {
        self.envelope.get("schema_version").and_then(Value::as_str)
    }

    /// The envelope without the entry grammar bodies on a packed load
    /// (the whole envelope otherwise): the members a consumer needs at
    /// construction -- the scalars, the entries' roots and bindings, the
    /// preprocess steps and tables, the tests. The whole tree is
    /// [`Self::envelope_value`].
    ///
    /// Metadata the load skipped (`lint`, `source`, `docs`, `tests`;
    /// rs#1009) is materialized here on the first ask, so the returned
    /// value carries every member it always did.
    pub fn small_envelope(&self) -> &Value {
        if let Some(packed) = &self.packed {
            return if packed.has_metadata() {
                self.small_with_metadata
                    .get_or_init(|| packed.assemble_top(self.envelope.clone()))
            } else {
                &self.envelope
            };
        }
        if self.metadata.is_some() {
            // A JSON load whose metadata was skipped: the small envelope
            // is the whole envelope (the grammar bodies are inline).
            return self.envelope_value();
        }
        &self.envelope
    }

    /// One entry's body members (`grammar`, `resync`: the members a
    /// packed artifact carries in its body blocks) as a JSON object.
    /// A packed load decodes that entry's block here, once; a JSON load
    /// serializes from the tree. An entry that declares neither, or an
    /// unknown name, answers `{}`. The door for a runtime that reads an
    /// envelope as data and parses entry by entry: it never assembles
    /// [`Self::envelope_value`].
    pub fn entry_body_json(&self, entry: &str) -> String {
        let mut body = serde_json::Map::new();
        for field in packed::body_fields() {
            if let Some(value) = self.entry_value(entry, field) {
                body.insert(field.to_string(), value.clone());
            }
        }
        // A JSON object of Value members always serializes.
        serde_json::to_string(&body).expect("a JSON object serializes")
    }

    /// One entry's portable grammar wire, as JSON text (the engine's
    /// serialization: a runtime that hands the wire to a parser lane
    /// needs no round trip through its own JSON). `None` when the entry
    /// declares no grammar.
    pub fn entry_grammar_json(&self, entry: &str) -> Option<String> {
        self.entry_value(entry, "grammar")
            .map(|grammar| serde_json::to_string(grammar).expect("a JSON value serializes"))
    }

    /// The verified envelope (read-only): the pure functions over the
    /// wire — export, schema, derive — take it from here. On a load that
    /// skipped compile-time metadata (rs#1009) or carries lazy body
    /// blocks, the whole tree is assembled here, once, in the original
    /// member order.
    pub fn envelope_value(&self) -> &Value {
        if let Some(metadata) = &self.metadata {
            return self
                .whole_envelope
                .get_or_init(|| metadata.assemble_into(&self.envelope));
        }
        if self.packed.is_none() {
            return &self.envelope;
        }
        self.whole_envelope.get_or_init(|| {
            let mut whole = self.envelope.clone();
            if let Some(entries) = whole.get_mut("entries").and_then(Value::as_object_mut) {
                self.packed
                    .as_ref()
                    .expect("checked above")
                    .reassemble_into(entries);
            }
            self.packed
                .as_ref()
                .expect("checked above")
                .assemble_top(whole)
        })
    }

    /// The embedded PARG source text (self-contained artifacts). On a
    /// load that skipped compile-time metadata the field decodes on this
    /// first read (rs#1009).
    pub fn source(&self) -> Option<&str> {
        self.metadata_value("source").and_then(Value::as_str)
    }

    /// The SHA-256 of the .parg text at compile time (parsanol-ruby#209
    /// freshness; pins the declared bindings artifact pairing, #432).
    pub fn source_hash(&self) -> Option<&str> {
        self.envelope.get("source_hash").and_then(Value::as_str)
    }

    /// The verified checksum (`sha256:...`).
    pub fn checksum(&self) -> Option<&str> {
        self.envelope.get("checksum").and_then(Value::as_str)
    }

    /// The semantics hash (ruby#377): sha256 over the canonicalized
    /// envelope minus the producer set — stable across re-bakes by a
    /// newer compiler when the grammar's behavior is unchanged. None
    /// on artifacts baked before the field existed; never an error.
    pub fn semantics_hash(&self) -> Option<&str> {
        self.envelope.get("semantics_hash").and_then(Value::as_str)
    }

    /// C12: constrained-decoding vocabulary — every terminal literal and
    /// character-class pattern in every entry's grammar, deduplicated and
    /// sorted, for LLM constrained-decoding integration.
    pub fn terminal_vocabulary(&self) -> Vec<String> {
        let mut terms: Vec<String> = Vec::new();
        for name in self.entry_names() {
            if let Some(atoms) = self
                .entry_value(name, "grammar")
                .and_then(|g| g.get("atoms"))
                .and_then(Value::as_array)
            {
                collect_terminals(atoms, &mut terms);
            }
        }
        terms.sort();
        terms.dedup();
        terms
    }

    /// The artifact's embedded test list. On a load that skipped
    /// compile-time metadata the list decodes on this first read
    /// (rs#1009); an artifact without tests answers the empty slice.
    pub fn tests(&self) -> &[Value] {
        self.metadata_value("tests")
            .and_then(Value::as_array)
            .map(Vec::as_slice)
            .unwrap_or(&[])
    }

    /// Declared entry point names, sorted.
    pub fn entry_names(&self) -> Vec<&str> {
        let mut names: Vec<&str> = self
            .envelope
            .get("entries")
            .and_then(Value::as_object)
            .map(|entries| entries.keys().map(String::as_str).collect())
            .unwrap_or_default();
        names.sort_unstable();
        names
    }

    /// The root rule name of an entry.
    pub fn entry_root(&self, entry: &str) -> Result<&str, PargError> {
        self.entry_value(entry, "root")
            .and_then(Value::as_str)
            .ok_or(PargError::UnknownEntry(entry.to_string()))
    }

    /// The portable [`Grammar`] of an entry, ready for the walker, VM, wasm
    /// or any other parsanol backend.
    pub fn grammar(&self, entry: &str) -> Result<Grammar, PargError> {
        let value = self
            .entry_value(entry, "grammar")
            .cloned()
            .ok_or(PargError::UnknownEntry(entry.to_string()))?;
        serde_json::from_value(value).map_err(PargError::Json)
    }

    /// Load executable grammar data, retaining the explicit StateMatchAscii wire
    /// operation as per-atom matching policy. The ordinary grammar() API keeps
    /// rejecting that unknown operation instead of silently dropping its mode.
    /// Atom and Grammar retain their existing public construction/match shapes.
    /// The entry's decoded grammar with its cached analyses (rs#486),
    /// ready for repeated parsing. The decode and the analyses were
    /// already cached per entry — this surface hands them to callers
    /// who hold a grammar and parse many inputs, instead of cloning
    /// the grammar out and paying per-construction recomputation.
    pub fn prepared_grammar(&self, entry: &str) -> Result<Arc<PreparedGrammar>, PargError> {
        let decoded = self.decoded_entry(entry)?;
        Ok(Arc::new(PreparedGrammar {
            grammar: Arc::new(decoded.grammar.clone()),
            analysis: decoded.analysis.clone(),
        }))
    }

    pub(crate) fn decoded_entry(&self, entry: &str) -> Result<Arc<DecodedEntry>, PargError> {
        if let Some(hit) = self.grammar_cache.lock().unwrap().get(entry) {
            return Ok(hit.clone());
        }
        let compile = LoadInstrument::start();
        let value = self
            .entry_value(entry, "grammar")
            .cloned()
            .ok_or_else(|| PargError::UnknownEntry(entry.to_owned()))?;
        let (grammar, ascii_matches) = decode_ascii_state_grammar(value)?;
        let entry_decoded = Arc::new(DecodedEntry {
            analysis: Arc::new(ParserAnalysis::compute(&grammar)),
            grammar,
            ascii_matches,
        });
        if compile.enabled() {
            eprintln!("ARTIFACT-LOAD compile entry={entry} {:.2}ms", compile.ms());
        }
        self.grammar_cache
            .lock()
            .unwrap()
            .insert(entry.to_string(), entry_decoded.clone());
        Ok(entry_decoded)
    }

    fn entry_value(&self, entry: &str, field: &str) -> Option<&Value> {
        if let Some(packed) = &self.packed {
            if packed::is_body_field(field) {
                return packed.field(entry, field);
            }
        }
        self.envelope
            .get("entries")
            .and_then(|entries| entries.get(entry))
            .and_then(|entry| entry.get(field))
    }
}

// Shared by executable entries and explicitly declared recovery grammars.
fn decode_ascii_state_grammar(mut value: Value) -> Result<(Grammar, Vec<usize>), PargError> {
    if !value.get("atoms").is_some_and(Value::is_array) {
        return serde_json::from_value(value)
            .map(|grammar| (grammar, Vec::new()))
            .map_err(PargError::Json);
    }

    let atoms = value
        .get_mut("atoms")
        .and_then(Value::as_array_mut)
        .ok_or(PargError::InvalidEnvelope("grammar atoms"))?;
    let mut indexes = Vec::new();
    for (index, atom) in atoms.iter_mut().enumerate() {
        let Some(fields) = atom.as_object_mut() else {
            continue;
        };
        if fields.contains_key("StateMatchAscii") {
            if fields.len() != 1 {
                return Err(PargError::InvalidEnvelope("StateMatchAscii atom fields"));
            }
            let payload = fields.remove("StateMatchAscii").unwrap();
            let valid = payload
                .as_object()
                .is_some_and(|p| p.len() == 1 && p.get("slot").is_some_and(Value::is_string));
            if !valid {
                return Err(PargError::InvalidEnvelope("StateMatchAscii slot"));
            }
            fields.insert("StateMatch".into(), payload);
            indexes.push(index);
        }
    }
    let grammar = serde_json::from_value(value).map_err(PargError::Json)?;
    Ok((grammar, indexes))
}

/// The byte-level checksum's fast tier: the bake hashed the file bytes
/// with the digest's own 64-hex region zeroed (parsanol-ruby#443); the
/// loader repeats the same substitution over the exact text it received.
/// The byte-exact tier: `Ok(true)` when the envelope carries a
/// `byte_checksum` and it verifies over the original text (the
/// strongest proof -- the artifact is byte-identical to the bake);
/// `Ok(false)` when the envelope carries none (the pre-seal shape --
/// the canonical tier covers it); `Err` on a stored-but-mismatched
/// checksum. Verified byte-exactly, this tier is language-
/// independent: it must replace, not merely precede, the canonical
/// check -- whose JSON key ordering is the producer language's
/// (parsanol-ts#102: a ruby bake canonicalizes insertion-ordered,
/// a rust runtime alphabetized, and every ruby-baked artifact
/// failed the canonical tier in the wasm).
/// Envelopes at least this large hash the byte tier on a second thread
/// while serde parses (#799). Below it a spawn costs more than the
/// digest it overlaps.
#[cfg_attr(target_arch = "wasm32", allow(dead_code))]
const PARALLEL_VERIFY_MIN: usize = 64 * 1024;

/// The structural parse and the byte tier's digest over the same
/// immutable text. Native targets overlap the two on large envelopes;
/// wasm has no threads and runs them in sequence. `parse` is the full
/// tree (`Value`) or the metadata-skipping envelope (rs#1009).
fn parse_with_byte_digest<T>(
    text: &str,
    raw_stored: Option<&str>,
    parse: impl FnOnce(&str) -> Result<T, serde_json::Error>,
) -> (Result<T, serde_json::Error>, Option<String>) {
    #[cfg(not(target_arch = "wasm32"))]
    if text.len() >= PARALLEL_VERIFY_MIN {
        return std::thread::scope(|scope| {
            let handle = raw_stored.map(|stored| scope.spawn(|| byte_tier_digest(text, stored)));
            let parsed = parse(text);
            let digest = handle.map(|handle| handle.join().expect("the byte tier digest"));
            (parsed, digest)
        });
    }
    (
        parse(text),
        raw_stored.map(|stored| byte_tier_digest(text, stored)),
    )
}

/// The ARTIFACT-LOAD instrument (#799): `PARG_ARTIFACT_LOAD=1` prints
/// one phase line per loaded artifact on stderr, the same pattern as
/// `PARG_SPLICE_PHASES`.
fn artifact_load_instrument() -> bool {
    std::env::var_os("PARG_ARTIFACT_LOAD").is_some_and(|value| value != "0")
}

/// A phase timer of the ARTIFACT-LOAD instrument. The clock is touched
/// ONLY when the instrument is on: `Instant::now` panics on
/// wasm32-unknown-unknown, so an unconditional timer would abort every
/// wasm artifact load.
struct LoadInstrument {
    started: Option<std::time::Instant>,
}

impl LoadInstrument {
    fn start() -> Self {
        Self {
            started: artifact_load_instrument().then(std::time::Instant::now),
        }
    }

    fn enabled(&self) -> bool {
        self.started.is_some()
    }

    /// Milliseconds since the start (0.0 when the instrument is off).
    fn ms(&self) -> f64 {
        self.started
            .map_or(0.0, |started| started.elapsed().as_secs_f64() * 1000.0)
    }
}

/// A pre-parse HINT at the `byte_checksum` value: the first
/// `"byte_checksum"` key whose value is a JSON string. A string body
/// can contain the same key text, and a duplicate key would resolve
/// differently under serde (last wins); the parsed envelope decides
/// whether the hint is usable, so a wrong guess only costs the
/// sequential fallback.
fn raw_byte_checksum(text: &str) -> Option<&str> {
    const KEY: &str = "\"byte_checksum\"";
    let mut from = 0;
    while let Some(offset) = text[from..].find(KEY) {
        let key_at = from + offset;
        let after = text[key_at + KEY.len()..].trim_start();
        if let Some(after) = after.strip_prefix(':') {
            let after = after.trim_start();
            if let Some(after) = after.strip_prefix('"') {
                if let Some(end) = after.find('"') {
                    let value = &after[..end];
                    if !value.is_empty() {
                        return Some(value);
                    }
                }
            }
        }
        from = key_at + KEY.len();
    }
    None
}

/// The byte tier's digest: sha256 over the text with every occurrence
/// of `stored` replaced by 64 zeros -- the ruby bake's zero-hole
/// protocol (parsanol-ruby#443), computed without materializing the
/// replaced copy (`str::replace` allocated the whole text, #799).
fn byte_tier_digest(text: &str, stored: &str) -> String {
    const ZERO_HOLE: [u8; 64] = [b'0'; 64];
    let mut hasher = Sha256::new();
    let bytes = text.as_bytes();
    let mut cursor = 0;
    if !stored.is_empty() {
        for (index, _) in text.match_indices(stored) {
            // `match_indices` yields non-overlapping matches left to
            // right, exactly like `str::replace`.
            if index < cursor {
                continue;
            }
            hasher.update(&bytes[cursor..index]);
            hasher.update(ZERO_HOLE);
            cursor = index + stored.len();
        }
    }
    hasher.update(&bytes[cursor..]);
    let digest = hasher.finalize();
    let mut hex = String::with_capacity(digest.len() * 2);
    for byte in digest {
        write!(hex, "{byte:02x}").expect("writing to a String cannot fail");
    }
    format!("sha256:{hex}")
}

/// The byte tier with the digest already computed concurrently. The
/// precomputed digest is adopted ONLY when the parsed envelope carries
/// the same stored value the raw scan hashed; otherwise the tier
/// re-decides sequentially (the hint was wrong, never the verdict).
/// `raw_hint` is the initial scan's value (rs#1009: avoids scanning the
/// text a second time on the common sealed path).
fn verify_byte_tier_prehashed(
    envelope: &Value,
    text: &str,
    prehashed: Option<String>,
    raw_hint: Option<&str>,
) -> Result<bool, PargError> {
    let Some(stored) = envelope.get("byte_checksum").and_then(Value::as_str) else {
        return Ok(false); // pre-seal artifact: the canonical tier covers it
    };
    match prehashed {
        Some(computed) if raw_hint == Some(stored) && stored == computed => Ok(true),
        Some(computed) if raw_hint == Some(stored) => Err(PargError::ChecksumMismatch {
            stored: stored.to_string(),
            computed,
        }),
        _ => verify_byte_tier(envelope, text),
    }
}

fn verify_byte_tier(envelope: &Value, text: &str) -> Result<bool, PargError> {
    let Some(stored) = envelope.get("byte_checksum").and_then(Value::as_str) else {
        return Ok(false); // pre-seal artifact: the canonical tier covers it
    };
    // Raw bytes, exactly like the ruby bake: Digest over the text, NOT
    // the canonical JSON form (this tier is byte-exact by design).
    let computed = byte_tier_digest(text, stored);
    if stored == computed {
        return Ok(true);
    }
    Err(PargError::ChecksumMismatch {
        stored: stored.to_string(),
        computed,
    })
}

fn verify_checksum(envelope: &Value) -> Result<(), PargError> {
    let obj = envelope
        .as_object()
        .ok_or(PargError::InvalidEnvelope("top-level object"))?;
    let stored = obj
        .get("checksum")
        .and_then(Value::as_str)
        .ok_or(PargError::InvalidEnvelope("checksum"))?
        .to_string();
    // The byte tier's own digest region is producer-serialization
    // specific (parsanol-ruby#443) and must not enter the canonical
    // payload — rs#397: including it rejected every ruby-1.3.131+ bake.
    let computed = envelope_checksum_hex(envelope, &["checksum", "byte_checksum"])?;
    if stored != computed {
        // rs#494: a mismatch usually means the artifact was compiled by
        // a compiler whose canonicalization this runtime does not
        // accept. Name the artifact's producer and the known-good
        // contract instead of a bare checksum failure.
        let compiler = obj
            .get("compiler_version")
            .and_then(Value::as_str)
            .unwrap_or("unknown (pre-compiler_version artifact)");
        return Err(PargError::ChecksumCompilerMismatch {
            stored,
            computed,
            compiler: compiler.to_string(),
        });
    }
    Ok(())
}

/// Render an `f64` the way Ruby's JSON gem does: the shortest round-trip
/// digits, decimal notation for decimal exponents -9..=14, scientific
/// notation (`d.ddde+NN`, sign always, exponent unpadded) outside that
/// range, and no trailing-`.0` stripping (2.0 stays `2.0`, 1e15 is
/// `1e+15`). This is the B6 canonical float form; it makes checksums and
/// expectations byte-identical with the reference compiler.
pub(crate) fn ruby_json_float(value: f64) -> String {
    if value == 0.0 {
        return if value.is_sign_negative() {
            "-0.0"
        } else {
            "0.0"
        }
        .to_string();
    }

    let sign = if value < 0.0 { "-" } else { "" };
    // Shortest round-trip digits: raise precision until parsing recovers
    // the exact value (16 significant digits always suffice for f64).
    let (digits, exponent) = (0..=17)
        .map(|precision| format!("{value:.precision$e}"))
        .find(|text| text.parse::<f64>() == Ok(value))
        .map(|text| {
            let (mantissa, exp) = text.split_once('e').expect("scientific form");
            let digits: String = mantissa.chars().filter(|c| c.is_ascii_digit()).collect();
            let digits = digits.trim_end_matches('0');
            let digits = if digits.is_empty() { "0" } else { digits };
            (digits.to_string(), exp.parse::<i32>().expect("exponent"))
        })
        .expect("at least 17 digits always round-trips");

    if !(-9..=14).contains(&exponent) {
        let head = digits[..1].to_string();
        let tail = &digits[1..];
        let mantissa = if tail.is_empty() {
            head
        } else {
            format!("{head}.{tail}")
        };
        return format!("{sign}{mantissa}e{exponent:+03}");
    }

    if exponent >= 0 {
        let point = exponent as usize + 1;
        if point >= digits.len() {
            let zeros = "0".repeat(point - digits.len());
            format!("{sign}{digits}{zeros}.0")
        } else {
            format!("{sign}{}.{}", &digits[..point], &digits[point..])
        }
    } else {
        let zeros = "0".repeat((-exponent) as usize - 1);
        format!("{sign}0.{zeros}{digits}")
    }
}

/// Canonical JSON, byte-compatible with the Ruby compiler's
/// `JSON.generate` of its key-sorted payload: object keys sorted, no
/// whitespace, short escapes for `\b \t \n \f \r " \`, lowercase `\u00xx`
/// for other control characters, raw UTF-8 otherwise, and floats rendered
/// with the B6 float form (see `ruby_json_float`).
pub fn canonical_json(value: &Value) -> Result<String, PargError> {
    let mut out = String::new();
    write_canonical(value, &mut out)?;
    Ok(out)
}

/// Where the canonical writer emits: the canonical text itself, or a
/// digest fed straight off the traversal (#799 -- a checksum does not
/// need the text materialized).
pub(crate) trait CanonicalSink {
    fn emit(&mut self, text: &str);
}

impl CanonicalSink for String {
    fn emit(&mut self, text: &str) {
        self.push_str(text);
    }
}

struct HashSink<'a> {
    hasher: &'a mut Sha256,
}

impl CanonicalSink for HashSink<'_> {
    fn emit(&mut self, text: &str) {
        self.hasher.update(text.as_bytes());
    }
}

fn emit_char(out: &mut impl CanonicalSink, character: char) {
    let mut buffer = [0u8; 4];
    out.emit(character.encode_utf8(&mut buffer));
}

fn write_canonical(value: &Value, out: &mut impl CanonicalSink) -> Result<(), PargError> {
    match value {
        Value::Null => out.emit("null"),
        Value::Bool(true) => out.emit("true"),
        Value::Bool(false) => out.emit("false"),
        Value::Number(number) => {
            if number.is_f64() {
                // B6 float canonical form: the shortest round-trip digits
                // rendered with the Ruby JSON gem's rules, so checksums and
                // expectations match the reference compiler byte for byte.
                out.emit(&ruby_json_float(number.as_f64().unwrap()));
            } else {
                out.emit(&number.to_string());
            }
        }
        Value::String(text) => write_canonical_string(text, out),
        Value::Array(items) => {
            out.emit("[");
            for (index, item) in items.iter().enumerate() {
                if index > 0 {
                    out.emit(",");
                }
                write_canonical(item, out)?;
            }
            out.emit("]");
        }
        Value::Object(map) => {
            // serde_json's default map is a BTreeMap (sorted); sort
            // explicitly so the canonical form does not depend on the
            // `preserve_order` feature being off.
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            out.emit("{");
            for (index, key) in keys.iter().enumerate() {
                if index > 0 {
                    out.emit(",");
                }
                write_canonical_string(key, out);
                out.emit(":");
                write_canonical(&map[*key], out)?;
            }
            out.emit("}");
        }
    }
    Ok(())
}

/// The string escaping shared with the RFC 8785 gate (`canonical`): both
/// canonical forms spell a string the RFC 8785 §3.2.2.2 way, so they must
/// not drift.
pub(crate) fn write_canonical_string(text: &str, out: &mut impl CanonicalSink) {
    out.emit("\"");
    for character in text.chars() {
        match character {
            '"' => out.emit("\\\""),
            '\\' => out.emit("\\\\"),
            '\u{08}' => out.emit("\\b"),
            '\u{0c}' => out.emit("\\f"),
            '\n' => out.emit("\\n"),
            '\r' => out.emit("\\r"),
            '\t' => out.emit("\\t"),
            other if (other as u32) < 0x20 => {
                out.emit(&format!("\\u{:04x}", other as u32));
            }
            other => emit_char(out, other),
        }
    }
    out.emit("\"");
}

fn hex_digest(hasher: Sha256) -> String {
    let digest = hasher.finalize();
    let mut hex = String::with_capacity(digest.len() * 2);
    for byte in digest {
        write!(hex, "{byte:02x}").expect("writing to a String cannot fail");
    }
    format!("sha256:{hex}")
}

/// The `sha256:...` checksum of a payload's canonical JSON.
pub fn checksum_hex(payload: &Value) -> Result<String, PargError> {
    let mut hasher = Sha256::new();
    write_canonical(
        payload,
        &mut HashSink {
            hasher: &mut hasher,
        },
    )?;
    Ok(hex_digest(hasher))
}

/// The `sha256:...` checksum of an ENVELOPE's canonical JSON with its
/// digest keys left out: the same bytes as cloning the envelope,
/// removing the keys and calling [`checksum_hex`], without the clone
/// or the materialized canonical text (#799 -- the canonical tier ran
/// on every load of an unsealed artifact).
fn envelope_checksum_hex(envelope: &Value, exclude: &[&str]) -> Result<String, PargError> {
    let map = envelope
        .as_object()
        .ok_or(PargError::InvalidEnvelope("top-level object"))?;
    let mut keys: Vec<&String> = map
        .keys()
        .filter(|key| !exclude.contains(&key.as_str()))
        .collect();
    keys.sort();
    let mut hasher = Sha256::new();
    let mut sink = HashSink {
        hasher: &mut hasher,
    };
    sink.emit("{");
    for (index, key) in keys.iter().enumerate() {
        if index > 0 {
            sink.emit(",");
        }
        write_canonical_string(key, &mut sink);
        sink.emit(":");
        write_canonical(&map[*key], &mut sink)?;
    }
    sink.emit("}");
    Ok(hex_digest(hasher))
}

/// Parse a `schema_version` string: exactly three numeric components
/// (`major.minor.patch`), returning the major number. Anything else —
/// missing components, extra components, signs, whitespace, non-digit
/// characters — is malformed (`None`).
fn parse_schema_version(version: &str) -> Option<u64> {
    let mut parts = version.split('.');
    let major = numeric_component(parts.next()?)?;
    numeric_component(parts.next()?)?;
    numeric_component(parts.next()?)?;
    if parts.next().is_some() {
        return None;
    }
    Some(major)
}

fn numeric_component(component: &str) -> Option<u64> {
    if component.is_empty() || !component.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    component.parse().ok()
}

/// The envelope checks every load runs, JSON or packed: the shape
/// contract, the binding-version window, the edition, and the explicit
/// schema version.
fn check_envelope(envelope: &Value) -> Result<(), PargError> {
    let shape = envelope
        .get("shape")
        .and_then(Value::as_str)
        .ok_or(PargError::InvalidEnvelope("shape"))?;
    if shape != SUPPORTED_SHAPE {
        return Err(PargError::UnsupportedShape(shape.to_string()));
    }
    // Grow-with-minor (rs#147): the envelope's binding_version is
    // the contract level the artifact relies on. 1 = the v1
    // preprocess vocabulary (table_lookup); 2 = the v1.1 ops
    // (const_map, default_when_absent, rename). Absent = 1 (the
    // minimal pre-v1.1 envelopes some fixtures hand-build).
    let binding_version = envelope
        .get("binding_version")
        .and_then(Value::as_i64)
        .unwrap_or(1);
    if !(1..=SUPPORTED_BINDING_VERSION).contains(&binding_version) {
        return Err(PargError::UnsupportedBindingVersion(binding_version));
    }
    // Edition 2 is the only edition (edition 1 was removed): a
    // removed or unknown spelling rejects the artifact at load
    // with the recompile instruction. The quoted v-form stays
    // loadable for artifacts baked before the numeric surface.
    normalize_edition(envelope.get("edition")).ok_or(PargError::InvalidEnvelope(
        "artifact edition is not supported -- edition 1 was removed; \
             recompile the grammar with edition \"v2\" (named trees + spans)",
    ))?;
    // rs#1007: the explicit schema version. Absent or null is a legacy
    // artifact (accepted); present must be a major.minor.patch string
    // whose major this runtime loads.
    match envelope.get("schema_version") {
        None | Some(Value::Null) => {}
        Some(Value::String(version)) => {
            if parse_schema_version(version) != Some(SUPPORTED_SCHEMA_VERSION_MAJOR) {
                return Err(PargError::UnsupportedSchemaVersion(version.clone()));
            }
        }
        Some(other) => {
            return Err(PargError::UnsupportedSchemaVersion(other.to_string()));
        }
    }
    Ok(())
}

#[cfg(test)]
mod byte_tier_tests {
    use super::*;

    /// The parsanol-ts#102 pin: a ruby-shaped envelope (the
    /// insertion-ordered keys + a byte_checksum) must LOAD via the
    /// byte-exact tier even though the canonical tier -- recomputed
    /// over this runtime's ALPHABETIZED serde_json payload -- would
    /// reject it. The byte tier is the superset proof: the whole text
    /// is byte-identical to the bake, so the canonical re-check is
    /// redundant and, cross-language, actively wrong.
    #[test]
    fn a_ruby_baked_envelope_loads_via_the_byte_tier() {
        // Compile a real artifact, then simulate the ruby bake: insert
        // the byte_checksum as a KEY (so the serialized JSON stays
        // valid) and digest the text with the byte_checksum zeroed --
        // the ruby bake's exact protocol. The reordered top-level keys
        // exercise the cross-language canonical mismatch: this runtime
        // alphabetizes on parse, the ruby bake preserved order.
        let source = concat!(
            "grammar T version \"1.0.0\" edition \"v2\" {\n",
            "  main = \"a\"\n",
            "  entry main: main\n",
            "}\n"
        );
        let env =
            crate::parg::frontend::envelope::compile_source(source).expect("grammar compiles");
        let value = serde_json::to_value(&env).expect("serializes");
        let obj = value.as_object().expect("object");

        // The insertion-style order: the byte_checksum zeroed first
        // (NOT the alphabetized iteration order), then the rest.
        let mut ordered = serde_json::Map::new();
        ordered.insert(
            "byte_checksum".to_string(),
            serde_json::Value::String("0".repeat(64)),
        );
        for (k, v) in obj {
            if k != "byte_checksum" {
                ordered.insert(k.clone(), v.clone());
            }
        }
        let text = serde_json::to_string(&serde_json::Value::Object(ordered)).expect("serializes");
        let digest = Sha256::digest(text.as_bytes());
        let hex: String = digest.iter().map(|b| format!("{b:02x}")).collect();
        let sealed = text.replace(&"0".repeat(64), &format!("sha256:{hex}"));

        let artifact = PargArtifact::from_json(&sealed)
            .expect("the ruby-baked envelope loads via the byte tier");
        if let Err(e) = artifact.parse_shape("main", "a") {
            panic!("the loaded artifact failed to parse: {e:?}");
        }
    }

    /// The other boundary of the byte tier: a tampered byte_checksum
    /// still refuses (the tier is not a bypass).
    #[test]
    fn a_tampered_byte_checksum_still_refuses() {
        let envelope = concat!(
            "{",
            "\"version\":\"1.0.0\",",
            "\"checksum\":\"sha256:0000000000000000000000000000000000000000000000000000000000000000\",",
            "\"shape\":\"parsanol-tree/v2\",",
            "\"edition\":\"v2\",",
            "\"byte_checksum\":\"sha256:",
            "deadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeefdeadbeef\",",
            "\"grammar\":{\"atoms\":[],\"root\":0}",
            "}"
        );
        assert!(
            PargArtifact::from_json(envelope).is_err(),
            "a tampered byte_checksum must refuse"
        );
    }

    /// rs#799: the streaming digest must stay byte-identical to the
    /// zero-hole replace it replaced, including repeated occurrences of
    /// the stored value (the replace rewrote every one of them).
    #[test]
    fn the_streaming_digest_matches_the_zero_hole_replace() {
        let stored = format!("sha256:{}", "ab".repeat(32));
        let text = format!("lead {stored} middle {stored} tail");
        let zeroed = text.replace(&stored, &"0".repeat(64));
        let digest = Sha256::digest(zeroed.as_bytes());
        let hex: String = digest.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(
            byte_tier_digest(&text, &stored),
            format!("sha256:{hex}"),
            "the streaming digest must equal the zero-hole replace"
        );
    }

    /// The raw scan is a HINT: it finds the key through whitespace, and
    /// an occurrence inside a string body is left for the parsed
    /// envelope to adjudicate (the fallback covers it).
    #[test]
    fn the_raw_scan_reads_the_key_through_whitespace() {
        let text = "{\"byte_checksum\" : \"sha256:00ff\"}";
        assert_eq!(raw_byte_checksum(text), Some("sha256:00ff"));
        assert_eq!(raw_byte_checksum("{\"other\":1}"), None);
    }
}

#[cfg(test)]
mod canonical_digest_tests {
    use super::*;

    /// rs#799: the exclusion digest must equal the reference it
    /// replaced -- clone the envelope, remove the digest keys, hash the
    /// clone's canonical JSON -- across every canonical scalar and
    /// container shape, including the escapes.
    #[test]
    fn the_envelope_digest_matches_the_clone_and_remove_reference() {
        let mut map = serde_json::Map::new();
        map.insert(
            "checksum".to_string(),
            Value::String("sha256:stale".to_string()),
        );
        map.insert(
            "byte_checksum".to_string(),
            Value::String("sha256:bytes".to_string()),
        );
        map.insert("version".to_string(), Value::String("1.0.0".to_string()));
        map.insert(
            "shape".to_string(),
            Value::String("parsanol-tree/v2".to_string()),
        );
        map.insert(
            "nested".to_string(),
            serde_json::json!({
                "z": [1.5, 2.0, -0.0, 1e-9, 1e15, "a\"b", "line\nbreak", "\u{1f}", null, true, false, [], {}],
                "a": {"k": "tab\there", "n": -42}
            }),
        );
        let envelope = Value::Object(map);

        let mut reference = envelope.as_object().expect("object").clone();
        reference.remove("checksum");
        reference.remove("byte_checksum");
        assert_eq!(
            envelope_checksum_hex(&envelope, &["checksum", "byte_checksum"]).unwrap(),
            checksum_hex(&Value::Object(reference)).unwrap(),
        );

        // A narrower exclusion keeps the byte digest INSIDE the payload.
        let mut only_checksum = envelope.as_object().expect("object").clone();
        only_checksum.remove("checksum");
        assert_eq!(
            envelope_checksum_hex(&envelope, &["checksum"]).unwrap(),
            checksum_hex(&Value::Object(only_checksum)).unwrap(),
        );

        // Nothing excluded: the whole envelope.
        assert_eq!(
            envelope_checksum_hex(&envelope, &[]).unwrap(),
            checksum_hex(&envelope).unwrap(),
        );
    }
}
#[cfg(test)]
mod float_tests {
    use super::ruby_json_float;

    #[test]
    fn floats_render_like_the_ruby_json_gem() {
        // Ground truth: JSON.generate(v) on ruby 3.4 (JSON gem 2.x).
        let cases: &[(f64, &str)] = &[
            (0.1, "0.1"),
            (1.5, "1.5"),
            (2.0, "2.0"),
            (100.0, "100.0"),
            (-2.5, "-2.5"),
            (-0.0, "-0.0"),
            (0.0, "0.0"),
            (0.0001, "0.0001"),
            (1e-5, "0.00001"),
            (1e-8, "0.00000001"),
            (1.5e-10, "1.5e-10"),
            (5e-324, "5e-324"),
            (12345.6789, "12345.6789"),
            (123456789012345.0, "123456789012345.0"),
            (999999999999999.9, "999999999999999.9"),
            (1e15, "1e+15"),
            (1e16, "1e+16"),
            (1e17, "1e+17"),
            (1e300, "1e+300"),
            (1.7976931348623157e308, "1.7976931348623157e+308"),
        ];
        for (value, text) in cases {
            assert_eq!(&ruby_json_float(*value), *text, "value {value:?}");
        }
    }
}

#[cfg(test)]
mod legacy_identity_source_tests {
    use super::*;

    #[test]
    fn identity_reconstruction_requires_the_exact_baked_grammar() {
        let source = r#"grammar IdentityWire version "0.1.0" {
          tree = ("a") as tree
          entry main: tree
        }"#;
        let wire = frontend::envelope::compile_source(source).unwrap();
        let artifact = PargArtifact::from_json(&wire.to_string()).unwrap();
        assert!(artifact.legacy_rule_identity("main").is_some());

        let mut mismatched = PargArtifact::from_json(&wire.to_string()).unwrap();
        mismatched.envelope["source"] = Value::String(source.replace("\"a\"", "\"b\""));
        assert!(mismatched.legacy_rule_identity("main").is_none());
        let parsed = mismatched
            .parse_shape_with_compatibility(
                "main",
                "a",
                crate::portable::parser::ParserCompatibility::Parslet,
            )
            .unwrap();
        assert_eq!(parsed["tree"]["value"], "a");

        let mut missing = PargArtifact::from_json(&wire.to_string()).unwrap();
        missing.envelope.as_object_mut().unwrap().remove("source");
        assert!(missing.legacy_rule_identity("main").is_none());
    }

    #[test]
    fn identity_reconstruction_restores_trailing_entry_roots() {
        let source = r#"grammar IdentityEntries version "0.1.0" {
          tree = (t) as tree
          t = (e ((o) as other)) / e / (e " " ((t) as expr))
          e = (("a" "b") as s) / ([("a") as f] (("b c") as p)) / (("c") as c) / ("(" t ")")
          o = "!"
          entry main: tree
        }"#;
        let wire = frontend::envelope::compile_source(source).unwrap();
        let mut artifact = PargArtifact::from_json(&wire.to_string()).unwrap();
        // Model the producer's equivalent trailing-declaration source spelling.
        artifact.envelope["source"] = Value::String(format!(
            "{}\nentry main: tree\n",
            source.replace("entry main: tree", "")
        ));
        let identity = artifact.legacy_rule_identity("main").unwrap();
        let classes: std::collections::BTreeSet<_> = identity.iter().collect();
        assert!(
            classes.len() < identity.len(),
            "mutual recursion must preserve duplicate identities"
        );
        let legacy = artifact
            .parse_shape_with_compatibility(
                "main",
                "ab c",
                crate::portable::parser::ParserCompatibility::Parslet,
            )
            .unwrap();
        assert!(legacy["tree"].get("s").is_some());
        assert!(legacy["tree"].get("expr").is_some());
        let strict = artifact.parse_shape("main", "ab c").unwrap();
        assert!(strict["tree"].get("f").is_some());
        assert!(strict["tree"].get("p").is_some());
    }
}
#[cfg(test)]
mod canonical_sink_tests {
    use super::*;

    /// The digest path writes no text: its bytes must be the canonical
    /// TEXT's bytes, number spellings and escapes included. The text is
    /// the oracle (a clone-and-remove reference alone cannot tell a byte
    /// drift in the digest path from a matching drift on both sides).
    #[test]
    fn the_digest_sink_hashes_exactly_the_canonical_text() {
        let mut control = String::from("control");
        control.push('\u{1f}');
        control.push('\u{7}');
        let payload = serde_json::json!({
            "numbers": [0u64, 7u64, 4294967296u64, u64::MAX, -1i64, i64::MIN, 1.5, -0.0, 1e-9],
            "text": ["plain", "quote\"inside", "back\\slash", "line\nbreak\ttab", control,
                     "unicode: ertugrul"],
            "nested": {"b": [1, {"a": null, "c": true}], "a": []},
        });
        let text = canonical_json(&payload).expect("canonicalizes");
        assert!(
            text.contains(r#""control\u001f\u0007""#),
            "the control characters escape as four lowercase hex digits: {text}"
        );
        assert_eq!(
            text,
            r#"{"nested":{"a":[],"b":[1,{"a":null,"c":true}]},"numbers":[0,7,4294967296,18446744073709551615,-1,-9223372036854775808,1.5,-0.0,0.000000001],"text":["plain","quote\"inside","back\\slash","line\nbreak\ttab","control\u001f\u0007","unicode: ertugrul"]}"#,
        );
        let digest = Sha256::digest(text.as_bytes());
        let mut hex = String::new();
        for byte in digest {
            write!(hex, "{byte:02x}").expect("writing to a String cannot fail");
        }
        assert_eq!(
            checksum_hex(&payload).expect("digests"),
            format!("sha256:{hex}")
        );
        // The envelope exclusion digest goes through the same sink.
        assert_eq!(
            envelope_checksum_hex(&payload, &[]).expect("digests"),
            format!("sha256:{hex}")
        );
    }

    /// A string far larger than any internal buffering hashes exactly
    /// the text.
    #[test]
    fn the_digest_sink_hashes_a_long_string_exactly() {
        let long = "x".repeat(20_000);
        let payload = serde_json::json!({ "long": long, "tail": [1, 2, 3] });
        let text = canonical_json(&payload).expect("canonicalizes");
        let digest = Sha256::digest(text.as_bytes());
        let mut hex = String::new();
        for byte in digest {
            write!(hex, "{byte:02x}").expect("writing to a String cannot fail");
        }
        assert_eq!(
            checksum_hex(&payload).expect("digests"),
            format!("sha256:{hex}")
        );
    }
}

/// The packed artifact (format v2, rs#799) at the artifact's surface: a
/// packed load is indistinguishable from the JSON load it was packed
/// from, refuses every tampered byte, and only ever comes from a JSON
/// artifact that verified.
#[cfg(test)]
mod packed_tests {
    use super::*;

    fn loadable_text() -> String {
        let source = concat!(
            "grammar T version \"1.0.0\" edition \"v2\" {\n",
            "  main = \"a\" (1*%x62-64 as word)\n",
            "  entry main: main\n",
            "}\n",
        );
        let env = crate::parg::frontend::envelope::compile_source(source).expect("compiles");
        let mut value = serde_json::to_value(&env).expect("serializes");
        value
            .as_object_mut()
            .expect("object")
            .remove("byte_checksum");
        let checksum =
            envelope_checksum_hex(&value, &["checksum", "byte_checksum"]).expect("digests");
        value
            .as_object_mut()
            .expect("object")
            .insert("checksum".to_string(), Value::String(checksum));
        serde_json::to_string(&value).expect("text")
    }

    fn same_surfaces(json: &PargArtifact, packed: &PargArtifact) {
        assert!(!json.is_packed() && packed.is_packed());
        assert_eq!(
            json.envelope_value(),
            packed.envelope_value(),
            "the whole tree"
        );
        assert_eq!(json.checksum(), packed.checksum());
        assert_eq!(json.source(), packed.source());
        assert_eq!(json.source_hash(), packed.source_hash());
        assert_eq!(json.entry_names(), packed.entry_names());
        assert_eq!(json.terminal_vocabulary(), packed.terminal_vocabulary());
        for entry in json.entry_names() {
            assert_eq!(
                json.grammar(entry).unwrap(),
                packed.grammar(entry).unwrap(),
                "grammar {entry}"
            );
            for input in ["a bbb", "abcd", "x"] {
                assert_eq!(
                    format!("{:?}", json.parse_shape(entry, input)),
                    format!("{:?}", packed.parse_shape(entry, input)),
                    "{entry} {input:?}"
                );
            }
        }
    }

    #[test]
    fn a_packed_artifact_is_indistinguishable_from_its_json() {
        let text = loadable_text();
        let json = PargArtifact::from_json(&text).expect("the JSON loads");
        let bytes = PargArtifact::pack(&text).expect("packs");
        let packed = PargArtifact::from_bytes(&bytes).expect("the packed artifact loads");
        same_surfaces(&json, &packed);
        assert_eq!(json.to_binary(), bytes, "the formats pack identically");
        assert_eq!(
            packed.to_binary(),
            bytes,
            "a packed load re-packs to the same bytes"
        );
        let target = crate::parg::export::ExportTarget::Xgrammar;
        assert_eq!(
            json.export(target, false).expect("exports"),
            packed.export(target, false).expect("exports"),
            "the pure functions read the whole tree either way"
        );
    }

    #[test]
    fn an_entry_body_decodes_per_entry_on_either_load() {
        let text = loadable_text();
        let json = PargArtifact::from_json(&text).expect("the JSON loads");
        let packed =
            PargArtifact::from_bytes(&PargArtifact::pack(&text).expect("packs")).expect("loads");
        let body: Value =
            serde_json::from_str(&packed.entry_body_json("main")).expect("a JSON object");
        assert!(body.get("grammar").is_some(), "the entry's grammar decodes");
        assert_eq!(
            body,
            serde_json::from_str::<Value>(&json.entry_body_json("main")).expect("a JSON object"),
            "the door reads the same members on both loads"
        );
        assert!(
            packed.small_envelope()["entries"]["main"]
                .get("grammar")
                .is_none(),
            "the door does not assemble the whole tree"
        );
        assert!(
            packed.whole_envelope.get().is_none(),
            "the whole tree stays unassembled"
        );
        assert_eq!(packed.entry_body_json("no-such-entry"), "{}");
        let wire = packed.entry_grammar_json("main").expect("the grammar wire");
        assert_eq!(
            Some(wire),
            json.entry_grammar_json("main"),
            "the wire reads the same on both loads"
        );
        assert_eq!(packed.entry_grammar_json("no-such-entry"), None);
    }

    #[test]
    fn a_tampered_packed_artifact_refuses() {
        let bytes = PargArtifact::pack(&loadable_text()).expect("packs");
        let mut body_flip = bytes.clone();
        *body_flip.last_mut().expect("non-empty") ^= 0x01;
        match PargArtifact::from_bytes(&body_flip) {
            Err(PargError::ChecksumMismatch { .. }) => {}
            other => panic!("a flipped body byte must refuse with the digest, got {other:?}"),
        }
        let mut magic_flip = bytes.clone();
        magic_flip[7] ^= 0x01;
        assert!(
            matches!(
                PargArtifact::from_bytes(&magic_flip),
                Err(PargError::InvalidEnvelope(_))
            ),
            "a damaged magic is not a packed artifact"
        );
        assert!(PargArtifact::from_bytes(loadable_text().as_bytes()).is_err());
    }

    #[test]
    fn from_path_loads_whichever_format_the_file_is() {
        let dir = std::env::temp_dir().join(format!("parsanol-packed-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("a scratch dir");
        let text = loadable_text();
        let json_path = dir.join("t.json");
        let packed_path = dir.join("t.pargc");
        std::fs::write(&json_path, &text).expect("writes the JSON");
        std::fs::write(&packed_path, PargArtifact::pack(&text).expect("packs"))
            .expect("writes the packed artifact");
        let json = PargArtifact::from_path(&json_path).expect("loads the JSON");
        let packed = PargArtifact::from_path(&packed_path).expect("loads the packed artifact");
        same_surfaces(&json, &packed);
        std::fs::remove_dir_all(&dir).expect("removes the scratch dir");
    }

    #[test]
    fn packing_runs_the_json_verification_first() {
        let text = loadable_text();
        let tampered = text.replacen("sha256:", "sha256:0", 1);
        assert_ne!(tampered, text);
        assert!(
            PargArtifact::pack(&tampered).is_err(),
            "an artifact that fails the JSON load never packs"
        );
    }

    /// rs#1007: the schema_version gate runs on the packed load too
    /// (check_envelope is shared by both carriers).
    #[test]
    fn a_packed_artifact_with_an_unsupported_schema_version_refuses() {
        let mut value: Value = serde_json::from_str(&loadable_text()).expect("json");
        value["schema_version"] = Value::String("2.0.0".to_string());
        let bytes = packed::pack(&value);
        match PargArtifact::from_bytes(&bytes) {
            Err(PargError::UnsupportedSchemaVersion(version)) => assert_eq!(version, "2.0.0"),
            other => panic!("expected UnsupportedSchemaVersion, got {other:?}"),
        }
    }
}
