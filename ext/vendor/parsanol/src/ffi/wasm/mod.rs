//! WASM bindings for Parsanol
//!
//! This module provides JavaScript/Opal bindings for the portable parser.
//! When compiled with the `wasm` feature, this exposes a `WasmParser` class
//! that can be used from JavaScript.

use crate::parg::export::ExportTarget;
use crate::parg::PargArtifact;
use crate::portable::{AstArena, AstNode, Grammar, PortableParser};
use js_sys::{Array, JsString, Object, Reflect};
use wasm_bindgen::prelude::*;

/// WASM parser instance
///
/// Create with `new WasmParser(grammarJson)` and parse with `parse(input)`.
#[wasm_bindgen]
pub struct WasmParser {
    grammar: Grammar,
    arena: AstArena,
}

#[wasm_bindgen]
impl WasmParser {
    /// Create a new parser from grammar JSON
    ///
    /// # Arguments
    /// * `grammar_json` - JSON string representing the grammar
    ///
    /// # Returns
    /// A new WasmParser instance
    ///
    /// # Throws
    /// If the grammar JSON is invalid
    #[wasm_bindgen(constructor)]
    pub fn new(grammar_json: &str) -> Result<WasmParser, JsValue> {
        let grammar: Grammar = Grammar::from_json(grammar_json)
            .map_err(|e| JsValue::from_str(&format!("Invalid grammar JSON: {}", e)))?;

        Ok(WasmParser {
            grammar,
            arena: AstArena::new(),
        })
    }

    /// Create a new parser from a PARG artifact envelope and entry name.
    ///
    /// The artifact's canonical checksum is verified before any parsing;
    /// a mismatched or corrupt artifact is rejected (PN 2).
    ///
    /// # Arguments
    /// * `artifact_json` - JSON text of the PARG artifact envelope
    /// * `entry` - entry point name declared in the artifact
    #[wasm_bindgen(js_name = fromArtifact)]
    pub fn from_artifact(artifact_json: &str, entry: &str) -> Result<WasmParser, JsValue> {
        let artifact = PargArtifact::from_json(artifact_json)
            .map_err(|e| JsValue::from_str(&e.to_string()))?;
        let grammar = artifact
            .grammar(entry)
            .map_err(|e| JsValue::from_str(&e.to_string()))?;

        Ok(WasmParser {
            grammar,
            arena: AstArena::new(),
        })
    }

    /// Create a new parser from a PACKED artifact (format v2) and an
    /// entry name: the JS door is `wasmParserFromPackedArtifact`.
    pub fn from_packed_artifact(bytes: &[u8], entry: &str) -> Result<WasmParser, JsValue> {
        let artifact =
            PargArtifact::from_bytes(bytes).map_err(|e| JsValue::from_str(&e.to_string()))?;
        let grammar = artifact
            .grammar(entry)
            .map_err(|e| JsValue::from_str(&e.to_string()))?;

        Ok(WasmParser {
            grammar,
            arena: AstArena::new(),
        })
    }

    /// Parse input and return JavaScript AST
    ///
    /// # Arguments
    /// * `input` - The input string to parse
    ///
    /// # Returns
    /// A JavaScript object representing the parsed AST
    ///
    /// # Throws
    /// If parsing fails
    #[wasm_bindgen]
    pub fn parse(&mut self, input: &str) -> Result<JsValue, JsValue> {
        // Reset arena, re-sizing if needed for significantly different input sizes
        let input_len = input.len();
        let current_capacity = self.arena.capacity();
        let optimal_capacity = (input_len / 10).clamp(64, 100_000) * 2;

        // Re-create arena if size difference is significant (> 4x)
        if current_capacity < optimal_capacity / 4 || current_capacity > optimal_capacity * 4 {
            self.arena = AstArena::for_input(input_len);
        } else {
            self.arena.reset();
        }

        let mut parser = PortableParser::new(&self.grammar, input, &mut self.arena);
        let ast = parser
            .parse()
            .map_err(|e| JsValue::from_str(&format!("Parse error: {}", e)))?;

        Ok(ast_to_js(&ast, &self.arena, input))
    }

    /// Parse and return flat array (for Opal compatibility)
    ///
    /// # Arguments
    /// * `input` - The input string to parse
    ///
    /// # Returns
    /// A Uint32Array containing the flattened AST
    ///
    /// # Throws
    /// If parsing fails
    #[wasm_bindgen]
    pub fn parse_flat(&mut self, input: &str) -> Result<Vec<u64>, JsValue> {
        self.arena.reset();

        let mut parser = PortableParser::new(&self.grammar, input, &mut self.arena);
        let ast = parser
            .parse()
            .map_err(|e| JsValue::from_str(&format!("Parse error: {}", e)))?;

        // Use the unified flatten implementation
        let mut result = Vec::new();
        crate::ffi::shared::flatten_ast_to_u64(&ast, &self.arena, input, &mut result);

        Ok(result)
    }

    /// Parse and return JSON string
    ///
    /// # Arguments
    /// * `input` - The input string to parse
    ///
    /// # Returns
    /// A JSON string representing the parsed AST
    ///
    /// # Throws
    /// If parsing fails
    #[wasm_bindgen]
    pub fn parse_json(&mut self, input: &str) -> Result<String, JsValue> {
        self.arena.reset();

        let mut parser = PortableParser::new(&self.grammar, input, &mut self.arena);
        let ast = parser
            .parse()
            .map_err(|e| JsValue::from_str(&format!("Parse error: {}", e)))?;

        let js_val = ast_to_js(&ast, &self.arena, input);
        let json = js_sys::JSON::stringify(&js_val)
            .map_err(|_| JsValue::from_str("Failed to serialize AST"))?;

        Ok(json.as_string().unwrap_or_default())
    }
}

/// Convert AST node to JavaScript value
fn ast_to_js(node: &AstNode, arena: &AstArena, input: &str) -> JsValue {
    match node {
        AstNode::Nil => JsValue::NULL,

        AstNode::Bool(b) => JsValue::from_bool(*b),

        AstNode::Int(n) => JsValue::from_f64(*n as f64),

        AstNode::Float(f) => JsValue::from_f64(*f),

        AstNode::StringRef { pool_index } => {
            let s = arena.get_string(*pool_index as usize);
            JsString::from(s).into()
        }

        AstNode::InputRef { offset, length } => {
            let s = &input[*offset as usize..*offset as usize + *length as usize];
            JsString::from(s).into()
        }

        AstNode::Array { pool_index, length } => {
            let items = arena.get_array(*pool_index as usize, *length as usize);
            let arr = Array::new();
            for item in items {
                arr.push(&ast_to_js(&item, arena, input));
            }
            arr.into()
        }

        AstNode::Hash { pool_index, length } => {
            let pairs = arena.get_hash_items(*pool_index as usize, *length as usize);
            let obj = Object::new();
            for (key, value) in pairs {
                let js_key = JsString::from(key.as_str());
                let js_val = ast_to_js(&value, arena, input);
                Reflect::set(&obj, &js_key.into(), &js_val)
                    .unwrap_or_else(|_| panic!("Failed to set hash key"));
            }
            obj.into()
        }
    }
}

/// Compile PARG source to a checksummed artifact — the playground's
/// compiler-in-the-browser (site#19). Single-file grammars: `use`
/// imports have no filesystem here and reject with the merge error.
#[wasm_bindgen(js_name = compileSource)]
pub fn compile_source(source: &str) -> Result<String, JsValue> {
    serde_json::to_string(
        &crate::parg::frontend::envelope::compile_source(source)
            .map_err(|e| JsValue::from_str(&e))?,
    )
    .map_err(|_| JsValue::from_str("Failed to serialize artifact"))
}

fn parg_error_to_js(error: crate::parg::PargError) -> JsValue {
    let resource = match &error {
        crate::parg::PargError::RecursionLimitExceeded { depth, max_depth } => Some((
            "recursion_limit",
            "RecursionLimitExceeded",
            *depth,
            *max_depth,
        )),
        crate::parg::PargError::CallDepthLimitExceeded { depth, max_depth } => Some((
            "call_depth_limit",
            "CallDepthLimitExceeded",
            *depth,
            *max_depth,
        )),
        _ => None,
    };
    if let Some((category, name, depth, max_depth)) = resource {
        let value = js_sys::Error::new(&error.to_string());
        value.set_name(name);
        for (key, data) in [
            ("category", JsValue::from_str(category)),
            ("depth", JsValue::from_f64(depth as f64)),
            ("max_depth", JsValue::from_f64(max_depth as f64)),
        ] {
            let _ = js_sys::Reflect::set(&value, &JsValue::from_str(key), &data);
        }
        value.into()
    } else {
        JsValue::from_str(&error.to_string())
    }
}

/// The wasm half of the shared bindings-shape decoder: the depth
/// budget surfaces as a js Error carrying the category fields, the
/// syntax errors as plain strings.
fn binding_shape_from_json(input: &str) -> Result<serde_json::Value, JsValue> {
    match crate::ffi::shared::decode_binding_shape(input) {
        Ok(shape) => Ok(shape),
        Err(crate::ffi::shared::ShapeDecodeError::DepthLimit { depth }) => {
            let error = js_sys::Error::new("Binding shape exceeds the JSON container depth budget");
            error.set_name("ShapeDepthLimitExceeded");
            for (key, value) in [
                ("category", JsValue::from_str("shape_depth_limit")),
                ("depth", JsValue::from_f64(depth as f64)),
                (
                    "max_depth",
                    JsValue::from_f64(crate::ffi::shared::MAX_SHAPE_JSON_DEPTH as f64),
                ),
            ] {
                let _ = js_sys::Reflect::set(&error, &JsValue::from_str(key), &value);
            }
            Err(error.into())
        }
        Err(crate::ffi::shared::ShapeDecodeError::Invalid(message)) => {
            Err(JsValue::from_str(&message))
        }
    }
}

/// The JSON-text argument of the canonical-gate exports: one value tree.
fn canonical_value_from_json(input: &str) -> Result<serde_json::Value, JsValue> {
    serde_json::from_str(input)
        .map_err(|error| JsValue::from_str(&format!("value is not valid JSON: {error}")))
}

/// RFC 8785 (JCS) canonical JSON of a value tree (JSON text in, canonical
/// text out): object keys sorted by UTF-16 code unit, no whitespace,
/// floats in the ECMAScript spelling — the cross-runtime canonical form
/// every runtime reproduces for the same value map.
#[wasm_bindgen(js_name = canonicalJson)]
pub fn canonical_json_wasm(value_json: &str) -> Result<String, JsValue> {
    let value = canonical_value_from_json(value_json)?;
    crate::parg::canonical::canonical_json(&value)
        .map_err(|error| JsValue::from_str(&error.to_string()))
}

/// The lowercase hex sha256 of `canonicalJson`: the canonical gate a
/// runtime checks its own value map against.
#[wasm_bindgen(js_name = canonicalSha256)]
pub fn canonical_sha256_wasm(value_json: &str) -> Result<String, JsValue> {
    let value = canonical_value_from_json(value_json)?;
    crate::parg::canonical::canonical_sha256(&value)
        .map_err(|error| JsValue::from_str(&error.to_string()))
}

/// The reverse writer: a value map (`values_json`) rendered through the
/// emission templates keyed by its attributes (`templates_json`, the
/// object `{"attribute": "{field} ..."`), in the map's own order. A value
/// with no template, or a template naming an absent field, throws — the
/// writer never drops a value silently.
#[wasm_bindgen(js_name = renderTemplates)]
pub fn render_templates_wasm(values_json: &str, templates_json: &str) -> Result<String, JsValue> {
    crate::parg::writer::render_templates_json(values_json, templates_json)
        .map_err(|error| JsValue::from_str(&error.to_string()))
}

/// The normative text export (parsanol-rs#902): an artifact envelope
/// (`envelope_json`) rendered in `format` ("abnf" | "ebnf") — RFC 5234
/// ABNF or W3C XML EBNF, the grammar document published beside the
/// artifact. A pure function of the envelope: the same artifact bytes render
/// the same text, the `##` doc comments and the checksum header included. A
/// construct no dialect spells throws naming it — never a silent drop.
#[wasm_bindgen(js_name = exportText)]
pub fn export_text_wasm(envelope_json: &str, format: &str) -> Result<String, JsValue> {
    crate::ffi::shared::export_text_json(envelope_json, format)
        .map_err(|error| JsValue::from_str(&error))
}

/// Verify a JSON artifact with the JSON load's own tiers, then pack it
/// (format v2). The bytes load through `packedArtifactFromBytes` and
/// `wasmParserFromPackedArtifact`.
#[wasm_bindgen(js_name = packArtifact)]
pub fn pack_artifact(artifact_json: &str) -> Result<Vec<u8>, JsValue> {
    PargArtifact::pack(artifact_json).map_err(|e| JsValue::from_str(&e.to_string()))
}

/// Load and digest-verify a PACKED artifact (format v2): the bytes
/// `packArtifact` produced. An entry's grammar decodes on its first use.
#[wasm_bindgen(js_name = packedArtifactFromBytes)]
pub fn packed_artifact_from_bytes(bytes: &[u8]) -> Result<PargArtifactJs, JsValue> {
    PargArtifactJs::from_bytes(bytes)
}

/// A parser over one entry of a PACKED artifact (format v2): the digest
/// over the bytes is verified before any parsing, and the entry's
/// grammar decodes here, once.
///
/// # Arguments
/// * `bytes` - the packed artifact (`packArtifact` produced it)
/// * `entry` - entry point name declared in the artifact
#[wasm_bindgen(js_name = wasmParserFromPackedArtifact)]
pub fn wasm_parser_from_packed_artifact(bytes: &[u8], entry: &str) -> Result<WasmParser, JsValue> {
    WasmParser::from_packed_artifact(bytes, entry)
}

/// A verified PARG artifact exposed to JavaScript: checksum-verified
/// load, native parse, bindings application, embedded-suite runs and
/// the binding-requirements schema (PN 2/4).
#[wasm_bindgen]
pub struct PargArtifactJs {
    artifact: PargArtifact,
}

#[wasm_bindgen]
impl PargArtifactJs {
    /// Load and checksum-verify an artifact envelope.
    #[wasm_bindgen(constructor)]
    pub fn new(artifact_json: &str) -> Result<PargArtifactJs, JsValue> {
        let artifact = PargArtifact::from_json(artifact_json)
            .map_err(|e| JsValue::from_str(&e.to_string()))?;
        Ok(PargArtifactJs { artifact })
    }

    /// Load and digest-verify a PACKED artifact (format v2). An entry's
    /// grammar decodes on its first use. The JS door is the free function
    /// `packedArtifactFromBytes`: wasm-bindgen places an associated
    /// function on the prototype, where a factory cannot be called.
    pub fn from_bytes(bytes: &[u8]) -> Result<PargArtifactJs, JsValue> {
        let artifact =
            PargArtifact::from_bytes(bytes).map_err(|e| JsValue::from_str(&e.to_string()))?;
        Ok(PargArtifactJs { artifact })
    }

    /// The envelope WITHOUT the entry grammar bodies, as JSON text (the
    /// whole envelope on a JSON load): what a caller needs at
    /// construction -- the scalars, the entries' roots and bindings, the
    /// preprocess steps and tables, the tests.
    #[wasm_bindgen(js_name = smallEnvelopeJson)]
    pub fn small_envelope_json(&self) -> String {
        self.artifact.small_envelope().to_string()
    }

    /// The WHOLE envelope as JSON text; on a packed artifact every
    /// entry's grammar body decodes here.
    #[wasm_bindgen(js_name = envelopeJson)]
    pub fn envelope_json(&self) -> String {
        self.artifact.envelope_value().to_string()
    }

    /// Declared entry point names, sorted.
    #[wasm_bindgen(js_name = entryNames)]
    pub fn entry_names(&self) -> Vec<JsString> {
        self.artifact
            .entry_names()
            .into_iter()
            .map(JsString::from)
            .collect()
    }

    /// Parse an entry with the native engine; returns the parsanol-shape
    /// tree as JSON text.
    #[wasm_bindgen(js_name = parseShape)]
    pub fn parse_shape(&self, entry: &str, input: &str) -> Result<JsString, JsValue> {
        let shape = self
            .artifact
            .parse_shape(entry, input)
            .map_err(parg_error_to_js)?;
        serde_json::to_string(&shape)
            .map(JsString::from)
            .map_err(|_| JsValue::from_str("Failed to serialize shape"))
    }

    /// Structured parse diagnostic (rs#1010): `{"ok": true, "shape": ...}`
    /// on acceptance, `{"ok": false, "diagnostic": {code, offset, line,
    /// column, expected, rule_path, message, severity}}` on a syntax
    /// rejection. Runtime aborts still throw.
    #[wasm_bindgen(js_name = parseShapeDiagnostic)]
    pub fn parse_shape_diagnostic(&self, entry: &str, input: &str) -> Result<JsString, JsValue> {
        let value = match self.artifact.parse_shape(entry, input) {
            Ok(shape) => serde_json::json!({"ok": true, "shape": shape}),
            Err(error) => match error.diagnostic() {
                Some(diagnostic) => serde_json::json!({
                    "ok": false,
                    "diagnostic": diagnostic.to_value(),
                }),
                None => return Err(parg_error_to_js(error)),
            },
        };
        serde_json::to_string(&value)
            .map(JsString::from)
            .map_err(|_| JsValue::from_str("Failed to serialize parse diagnostic"))
    }

    /// Explicit compatibility without changing parseShape defaults.
    /// The JSON envelope contains either shape or causal error diagnostics;
    /// it does not claim best-effort recovery captures.
    #[wasm_bindgen(js_name = parseShapeWithCompatibility)]
    pub fn parse_shape_with_compatibility(
        &self,
        entry: &str,
        input: &str,
        compatibility: &str,
    ) -> Result<JsString, JsValue> {
        self.parse_shape_with_reporter(entry, input, compatibility, "default")
    }

    /// Explicit reporter without changing existing parseShape defaults.
    /// Compatibility is "strict" or "parslet"; reporter is "default" or
    /// "deepest". The owned JSON result uses the existing shape/error envelope.
    #[wasm_bindgen(js_name = parseShapeWithReporter)]
    pub fn parse_shape_with_reporter(
        &self,
        entry: &str,
        input: &str,
        compatibility: &str,
        reporter: &str,
    ) -> Result<JsString, JsValue> {
        self.parse_shape_report(entry, input, compatibility, reporter, None)
    }

    /// Explicit finite VM atom-depth budget (1..=8192), local to this call.
    /// The default API keeps its 1024-call WASM guard. This does not change the
    /// rule-recursion or shape-JSON budgets, nor guarantee a host stack size.
    #[wasm_bindgen(js_name = parseShapeWithCallDepth)]
    pub fn parse_shape_with_call_depth(
        &self,
        entry: &str,
        input: &str,
        compatibility: &str,
        reporter: &str,
        max_call_depth: f64,
    ) -> Result<JsString, JsValue> {
        if !(1.0..=8192.0).contains(&max_call_depth) || max_call_depth.fract() != 0.0 {
            return Err(JsValue::from_str(
                "call depth must be an integer between 1 and 8192",
            ));
        }
        self.parse_shape_report(
            entry,
            input,
            compatibility,
            reporter,
            Some(max_call_depth as usize),
        )
    }
    /// Best-effort recovery (TODO.sota/1): success returns
    /// `{"ok": true, "shape": ...}`; failure returns
    /// `{"ok": false, "captures": ..., "error": ..., "consumed_upto"}`.
    #[wasm_bindgen(js_name = parseShapeRecovering)]
    pub fn parse_shape_recovering(&self, entry: &str, input: &str) -> Result<JsString, JsValue> {
        let recovered = self
            .artifact
            .parse_shape_recovering(entry, input)
            .map_err(parg_error_to_js)?;
        serde_json::to_string(&recovered)
            .map(JsString::from)
            .map_err(|_| JsValue::from_str("Failed to serialize recovery"))
    }

    /// Apply an entry's bindings to a parsanol-shape tree (JSON text).
    #[wasm_bindgen(js_name = applyBindings)]
    pub fn apply_bindings(&self, entry: &str, shape_json: &str) -> Result<JsString, JsValue> {
        self.apply_bindings_json(entry, shape_json)
            .map(JsString::from)
    }

    /// Apply an entry's DECLARED bindings artifact (parsanol-ruby#432)
    /// to a parsanol-shape tree. The bindings artifact is verified
    /// (kind, checksum, `ts` target, binding version) and pair-checked
    /// against this parse artifact by grammar source hash before the
    /// shared apply core runs.
    #[wasm_bindgen(js_name = applyBindingsArtifact)]
    pub fn apply_bindings_artifact(
        &self,
        bindings_json: &str,
        entry: &str,
        shape_json: &str,
    ) -> Result<JsString, JsValue> {
        let bindings = crate::parg::bindings_artifact::PargBindingsArtifact::from_json(
            bindings_json,
            Some("ts"),
        )
        .map_err(|e| JsValue::from_str(&e.to_string()))?;
        let shape = binding_shape_from_json(shape_json)?;
        let bound = bindings
            .apply(&self.artifact, entry, &shape)
            .map_err(|e| JsValue::from_str(&e.to_string()))?;
        serde_json::to_string(&bound)
            .map(JsString::from)
            .map_err(|_| JsValue::from_str("Failed to serialize bindings"))
    }

    /// Parse and bind in one step: the bound attribute hash as JSON.
    ///
    /// Returns `{}` when the entry declares no `bindings` block — the
    /// parse succeeded, there was simply nothing to bind.
    #[wasm_bindgen(js_name = parseAndBind)]
    pub fn parse_and_bind(&self, entry: &str, input: &str) -> Result<JsString, JsValue> {
        self.parse_and_bind_json(entry, input).map(JsString::from)
    }

    /// Run the artifact's embedded tests; returns the failure list as
    /// JSON (empty array means green).
    #[wasm_bindgen(js_name = runTests)]
    pub fn run_tests(&self) -> Result<JsString, JsValue> {
        let failures = self.artifact.run_tests();
        serde_json::to_string(&failures)
            .map(JsString::from)
            .map_err(|_| JsValue::from_str("Failed to serialize failures"))
    }

    /// The binding-requirements schema as JSON text.
    pub fn schema(&self) -> Result<JsString, JsValue> {
        let schema = crate::parg::schema::from_artifact(&self.artifact)
            .map_err(|e| JsValue::from_str(&e.to_string()))?;
        serde_json::to_string(&schema)
            .map(JsString::from)
            .map_err(|_| JsValue::from_str("Failed to serialize schema"))
    }

    /// The binding-requirements schema as TypeScript source.
    #[wasm_bindgen(js_name = schemaTypescript)]
    pub fn schema_typescript(&self) -> Result<JsString, JsValue> {
        let schema = crate::parg::schema::from_artifact(&self.artifact)
            .map_err(|e| JsValue::from_str(&e.to_string()))?;
        Ok(JsString::from(crate::parg::schema::to_typescript(&schema)))
    }

    /// The semantics hash (ruby#377): sha256 over the canonicalized
    /// envelope minus the producer set — byte-stable across re-bakes
    /// by a newer compiler when the grammar is unchanged. `undefined`
    /// on artifacts baked before the field existed.
    #[wasm_bindgen(js_name = semanticsHash)]
    pub fn semantics_hash(&self) -> Option<JsString> {
        self.artifact
            .semantics_hash()
            .map(|hash| JsString::from(hash.to_string()))
    }

    /// Lower the artifact to a constrained-decoder grammar form
    /// (`target`: "xgrammar" | "llguidance"); `recovery` lowers each
    /// declared resync pattern as an escape alternative at the
    /// repetition spine. Rust is the authoritative lowering — TS
    /// inherits it through this surface instead of a per-language port.
    #[wasm_bindgen(js_name = export)]
    pub fn export(&self, target: &str, recovery: bool) -> Result<JsString, JsValue> {
        let target = match target {
            "xgrammar" => ExportTarget::Xgrammar,
            "llguidance" => ExportTarget::Llguidance,
            other => {
                return Err(JsValue::from_str(&format!(
                    "unknown export target {other:?} (supported: xgrammar, llguidance)"
                )))
            }
        };
        self.artifact
            .export(target, recovery)
            .map(JsString::from)
            .map_err(|e| JsValue::from_str(&e.message))
    }

    /// Emit a render variant against a bound attribute map (rs#459
    /// slice 2 — the graduated generation path). `model_json` is the
    /// bound map as JSON text (what `parseAndBind` returns). Rust is
    /// the authoritative lowering; TS inherits it through this surface
    /// instead of a per-language renderer.
    #[wasm_bindgen(js_name = generate)]
    pub fn generate(&self, variant: &str, model_json: &str) -> Result<JsString, JsValue> {
        let model: serde_json::Value = serde_json::from_str(model_json)
            .map_err(|e| JsValue::from_str(&format!("model is not valid JSON: {e}")))?;
        self.artifact
            .generate(variant, &model)
            .map(JsString::from)
            .map_err(|e| JsValue::from_str(&e.to_string()))
    }
}

/// Initialize the WASM module
#[wasm_bindgen]
extern "C" {
    #[wasm_bindgen(js_namespace = console)]
    fn log(s: &str);
}

/// Install the panic hook (better panic messages in the console).
///
/// The glue's real bootstrap is the DEFAULT export —
/// `__wbg_init(module_or_path?)` / `initSync` — which calls this on
/// its way up; calling it directly is only needed outside the
/// bootstrap. It is deliberately NOT named `init`: that name in the
/// generated d.ts typed the bootstrap as `() => void` and hid the
/// real signatures (rs#308).
#[wasm_bindgen(js_name = setPanicHook)]
pub fn set_panic_hook() {
    // Set up panic hook for better error messages
    #[cfg(feature = "console_error_panic_hook")]
    console_error_panic_hook::set_once();
}

impl PargArtifactJs {
    /// The applyBindings wire without the JS-value boundary: shape JSON
    /// in, bound-map JSON out. The export wraps this in JsString; the
    /// wasm-feature tests run it natively (the JS stubs panic off-wasm).
    fn apply_bindings_json(&self, entry: &str, shape_json: &str) -> Result<String, JsValue> {
        let shape = binding_shape_from_json(shape_json)?;
        let bound = self
            .artifact
            .apply_bindings(entry, &shape)
            .map_err(|e| JsValue::from_str(&e.to_string()))?;
        serde_json::to_string(&bound).map_err(|_| JsValue::from_str("Failed to serialize bindings"))
    }

    /// The parseAndBind wire without the JS-value boundary.
    fn parse_and_bind_json(&self, entry: &str, input: &str) -> Result<String, JsValue> {
        let bound = self
            .artifact
            .parse_and_bind(entry, input)
            .map_err(|e| JsValue::from_str(&e.to_string()))?;
        serde_json::to_string(&bound).map_err(|_| JsValue::from_str("Failed to serialize bindings"))
    }

    fn parse_shape_report(
        &self,
        entry: &str,
        input: &str,
        compatibility: &str,
        reporter: &str,
        max_call_depth: Option<usize>,
    ) -> Result<JsString, JsValue> {
        use crate::portable::parser::{FailureReporter, ParserCompatibility};
        let reporter = match reporter {
            "default" => FailureReporter::Default,
            "deepest" => FailureReporter::Deepest,
            _ => return Err(JsValue::from_str("unknown failure reporter")),
        };
        let policy = match compatibility {
            "strict" => ParserCompatibility::Strict,
            "parslet" => ParserCompatibility::Parslet,
            _ => return Err(JsValue::from_str("unknown parsing compatibility policy")),
        };
        let value = match self.artifact.parse_shape_with_call_depth(
            entry,
            input,
            policy,
            reporter,
            max_call_depth,
        ) {
            Ok(shape) => serde_json::json!({"ok": true, "shape": shape}),
            Err(error @ crate::parg::PargError::ParseWire { .. }) => {
                let ranked = match &error {
                    crate::parg::PargError::ParseWire { ranked, .. } => ranked.clone(),
                    _ => Vec::new(),
                };
                let diagnostic = error
                    .diagnostic()
                    .expect("a ParseWire error carries a diagnostic");
                serde_json::json!({"ok": false, "error": {
                    "offset": diagnostic.offset,
                    "ranked": ranked,
                    "code": diagnostic.code,
                    "line": diagnostic.line,
                    "column": diagnostic.column,
                    "expected": diagnostic.expected,
                    "rule_path": diagnostic.rule_path,
                    "message": diagnostic.message,
                    "severity": diagnostic.severity,
                }})
            }
            Err(crate::parg::PargError::RecursionLimitExceeded { depth, max_depth }) => {
                serde_json::json!({"ok": false, "error": {"category": "recursion_limit", "offset": null, "depth": depth, "max_depth": max_depth}})
            }
            Err(crate::parg::PargError::CallDepthLimitExceeded { depth, max_depth }) => {
                serde_json::json!({"ok": false, "error": {"category": "call_depth_limit", "offset": null, "depth": depth, "max_depth": max_depth}})
            }
            Err(error) => return Err(parg_error_to_js(error)),
        };
        serde_json::to_string(&value)
            .map(JsString::from)
            .map_err(|_| JsValue::from_str("Failed to serialize parse result"))
    }
}

#[cfg(test)]
mod bindings_tests {
    use super::*;

    fn fixture() -> serde_json::Value {
        let text = include_str!("../../../tests/fixtures/parg_bindings.json");
        serde_json::from_str(text).expect("fixture is valid JSON")
    }

    /// #906 leg 1: the wasm tier replays the SAME fixture the in-process
    /// runtime and the Ruby tier pin — every non-empty case's bound map
    /// equals the recorded Ruby output through both wire helpers the
    /// `applyBindings` / `parseAndBind` exports wrap (the JS stubs panic
    /// off-wasm, so the native wasm-feature tests drive these).
    #[test]
    fn bindings_wire_replays_the_ruby_fixture() {
        for case in fixture()["cases"].as_array().unwrap() {
            if case["bound"]
                .as_object()
                .is_none_or(|bound| bound.is_empty())
            {
                continue; // grammars without bindings have nothing to compare
            }
            let envelope_text = serde_json::to_string(&case["envelope"]).unwrap();
            let artifact =
                PargArtifactJs::new(&envelope_text).expect("the envelope checksum verifies");
            let entry = case["entry"].as_str().unwrap();
            let shape_json = serde_json::to_string(&case["shape"]).unwrap();

            let bound = artifact
                .apply_bindings_json(entry, &shape_json)
                .expect("applyBindings succeeds");
            let bound: serde_json::Value = serde_json::from_str(&bound).expect("wire is JSON");
            assert_eq!(
                &bound, &case["bound"],
                "applyBindings diverges from Ruby for {} / {:?}",
                case["grammar"], case["input"]
            );

            let bound = artifact
                .parse_and_bind_json(entry, case["input"].as_str().unwrap())
                .expect("parseAndBind succeeds");
            let bound: serde_json::Value = serde_json::from_str(&bound).expect("wire is JSON");
            assert_eq!(
                &bound, &case["bound"],
                "parseAndBind diverges from Ruby for {}",
                case["grammar"]
            );
        }
    }
}

#[cfg(test)]
mod canonical_writer_tests {
    use super::*;

    /// #906 legs 2 and 3: the wasm tier carries the same canonical gate
    /// and writer, so the lutaml/lutaml#1577 INI identity holds through
    /// the `canonicalJson` / `canonicalSha256` / `renderTemplates` exports
    /// (the JS stubs panic off-wasm, so only the success paths run here;
    /// the rejections are the C ABI tier's tests).
    #[test]
    fn canonical_gate_and_writer_carry_the_pinned_identity() {
        const CANONICAL: &str = r#"{"sections":[{"name":"core"},{"name":"extra"}],"settings":[{"key":"name","value":"x"},{"key":"debug","value":"true"}]}"#;
        const TEMPLATES: &str = r#"{"sections":"[{name}]\n","settings":"{key} = {value}\n"}"#;

        assert_eq!(canonical_json_wasm(CANONICAL).unwrap(), CANONICAL);
        assert_eq!(
            canonical_sha256_wasm(CANONICAL).unwrap(),
            "1ae756ad64921bd8b26a7dbaa237bae4c8a6329b02bb6f86334830f90006b307"
        );
        assert_eq!(
            render_templates_wasm(CANONICAL, TEMPLATES).unwrap(),
            "[core]\n[extra]\nname = x\ndebug = true\n"
        );
    }
}

#[cfg(test)]
mod export_text_tests {
    use super::*;
    use crate::parg::export_text::TextFormat;

    /// The golden export fixture of parsanol-rs#902, verbatim -- the
    /// grammar every runtime's door pins the same bytes for.
    const GOLDEN: &str = r##"## The golden export fixture: docs, classes, fold, bounded and
## open repetitions, an optional, a choice, and a skip declaration.
grammar GoldenExport version "2.3.1" edition "v2" {
  ## ws = whitespace between tokens.
  ws = 1*( %x20 / %x09 )
  ## word = lowercase letters and digits, at least two.
  word = 2*( %x61-7A / %x30-39 )
  ## item = a word or a quoted span.
  item = word / %x22 *%x20-21 %x22
  ## mode = the case-insensitive keyword, one of off/on.
  mode = %i"on" / %i"off"
  ## row = items joined by commas, optionally followed by a bang.
  row = item *( "," item ) [ "!" ] mode

  skip = ws

  entry row: row
}
"##;

    /// The normative text export rides the wasm tier through the
    /// `exportText` export: the Rust tier's own bytes in both dialects, the
    /// envelope arriving as the JSON text `compileSource` hands over (the JS
    /// stubs panic off-wasm, so only the success paths run here; the
    /// refusals are the C ABI tier's tests).
    #[test]
    fn text_export_carries_the_rust_tiers_bytes() {
        let envelope_json = compile_source(GOLDEN).expect("the golden grammar compiles");
        let artifact = PargArtifact::from_json(&envelope_json).expect("the artifact loads");

        let abnf = export_text_wasm(&envelope_json, "abnf").unwrap();
        assert_eq!(
            abnf,
            artifact.export_text(TextFormat::Abnf).unwrap(),
            "the wasm tier renders the Rust tier's ABNF"
        );
        assert!(abnf.contains("; grammar: GoldenExport\n; version: 2.3.1\n"));
        assert!(abnf.contains("; mode = the case-insensitive keyword, one of off/on.\n"));
        assert!(abnf.contains("mode = %i\"on\" / %i\"off\"\n"));

        let ebnf = export_text_wasm(&envelope_json, "ebnf").unwrap();
        assert_eq!(
            ebnf,
            artifact.export_text(TextFormat::Ebnf).unwrap(),
            "the wasm tier renders the Rust tier's EBNF"
        );
        assert!(
            ebnf.contains("mode ::= ( \"O\" / \"o\" ) ( \"N\" / \"n\" ) | ( \"O\" / \"o\" ) ( \"F\" / \"f\" ) ( \"F\" / \"f\" )\n")
        );
    }
}
