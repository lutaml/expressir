//! Normative text export (#902, the lutaml#1437 phase-4 leg): a verified
//! PARG artifact rendered as a deterministic, human-readable grammar
//! document — RFC 5234/7405 ABNF or W3C-XML-notation EBNF — suitable
//! as the normative spec text published alongside the artifact.
//!
//! This module is a SIBLING of [`super::export`] (the constrained-
//! decoding lowering to XGrammar/llguidance): they share the error
//! type and the expansion cap, and nothing else. The decoding lowering
//! reads the compiled atom wire; this exporter reads the grammar the
//! way a spec reader does — the rule structure of the embedded PARG
//! source — because the wire has already inlined the plain (uncaptured)
//! rules whose `##` doc comments the exported document must carry. The
//! artifact is the input either way: the source text is part of the
//! checksummed envelope, so the same artifact bytes render byte-
//! identical text.
//!
//! # Dialects
//!
//! - ABNF: RFC 5234 with RFC 7405's `%i`/`%s` string forms. PARG
//!   literals match case-sensitively, so a literal is spelled `"…"`
//!   only when every character is lowercase or uncased (a
//!   case-insensitive ABNF reading of it is the same language) and
//!   `%s"…"` otherwise — exact under either reading. A `%i"…"` fold
//!   literal spells `%i"…"` (ASCII only: RFC 7405's case-insensitive
//!   string agrees with the engine's simple case folding there);
//!   EBNF spells the ASCII fold as its per-character case pairs.
//!   Ranges spell as `%x20-7a`, single codepoints as `%x7c`; ABNF has
//!   no escape inside a quoted string, so a literal carrying a quote
//!   or a non-printable spells as a `%x` sequence. The compiler's
//!   builtin ABNF core rules (DIGIT, ALPHA, …) reference by their RFC
//!   5234 names, and the table's non-core entries (ANY, ALNUM, WORD)
//!   spell as their class.
//! - EBNF: the W3C XML notation — `name ::= body`, `|` choice,
//!   juxtaposed sequence, `?`/`*`/`+` suffixes, `[#x20-#x7a]` classes,
//!   `/* … */` comments. W3C EBNF has no bounded repetition, so
//!   `{m,n}` expands mechanically to the exact and optional copies,
//!   rejected loudly past the [`super::export::MAX_EXPANSION`] cap —
//!   never approximated. The compiler's builtins spell as their
//!   classes (W3C EBNF defines no core rules).
//!
//! # What carries through
//!
//! - the `##` doc comments (the envelope's `docs` map) as comment
//!   lines above their rules;
//! - a header pinning the artifact checksum, grammar name and version,
//!   plus the declared entries;
//! - the `skip` declaration (trivia is part of the language contract)
//!   and `atomic` rules as annotations (trivia-injection metadata).
//!
//! # What does not, and how it fails
//!
//! The exporter renders the CLEAN language. Lookahead predicates are
//! carried only in the one shape a context-free text expresses
//! exactly — a negative lookahead of a character (class, single
//! character, alternation of those, or a rule/builtin resolving to
//! one) directly in front of a character match, which is the exact
//! class subtraction (`!"{" !"}" %x20-10ffff` renders as
//! `%x20-7a / %x7c / %x7e-10ffff`) — and every other predicate, every
//! Unicode category (`%p{…}`), every non-ASCII fold (the engine folds
//! with Unicode simple case folding; no dialect carries a fold table),
//! and table-driven alternatives REJECT naming the construct: the
//! importer philosophy in reverse, never silently dropped.
//! Capture/binding structure, preprocess tables and embedded tests are
//! the artifact's schema and conformance data (the JSON-schema
//! export's lane), not grammar text; declared `resync` patterns ride
//! the footer as recovery comments, outside the normative rules.
//!
//! Rule names render verbatim in EBNF. ABNF's name alphabet has no
//! `.` or `_` and its names are case-insensitive, so both spell to `-`
//! (`helper.code` → `helper-code`) and a collision after mapping or
//! case-folding rejects naming both source names. Rules imported
//! through `use` are absent from the embedded source, so they render
//! from the envelope entries that carry them (the qualified entry
//! grammars), under the qualified spelling the references use.

use serde_json::Value;
use std::collections::BTreeMap;

use super::export::{ExportError, MAX_EXPANSION};
use super::frontend::compile::builtin_ranges;
use super::frontend::parser::{self, Node};

/// The RFC 5234 appendix-B core rules the compiler's builtin table
/// carries: an ABNF document references them by name (the RFC defines
/// them); the rest of the table (ANY, ALNUM, WORD) is not core and
/// spells as its class.
const ABNF_CORE_RULES: [&str; 14] = [
    "ALPHA", "BIT", "CHAR", "CR", "CTL", "DIGIT", "DQUOTE", "HEXDIG", "HTAB", "LF", "OCTET", "SP",
    "VCHAR", "WSP",
];

/// The normative text dialects.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TextFormat {
    /// RFC 5234 ABNF (with RFC 7405 `%i`/`%s` strings): `name = body`,
    /// `/` choice, `;` comments, `%x` codepoints.
    Abnf,
    /// W3C XML notation EBNF: `name ::= body`, `|` choice, `/* … */`
    /// comments, `[#x…]` classes, mechanical bounded-repetition
    /// expansion.
    Ebnf,
}

impl TextFormat {
    /// The error-message prefix ("ebnf text export: …"), the
    /// [`super::export`] lowering's convention.
    fn dialect(self) -> &'static str {
        match self {
            TextFormat::Ebnf => "ebnf text export",
            TextFormat::Abnf => "abnf text export",
        }
    }

    fn label(self) -> &'static str {
        match self {
            TextFormat::Ebnf => "EBNF",
            TextFormat::Abnf => "ABNF",
        }
    }
}

impl super::PargArtifact {
    /// Render the verified artifact as normative grammar text in the
    /// given dialect. The rendering is a pure function of the verified
    /// envelope: the same artifact bytes produce byte-identical text,
    /// so the document can be checksum-pinned the way artifacts are.
    pub fn export_text(&self, format: TextFormat) -> Result<String, ExportError> {
        export_text_envelope(self.envelope_value(), format)
    }
}

/// The envelope-level primitive: the rendering is a pure function of
/// the envelope (a hand-built or foreign-baked envelope renders the
/// same way). Artifact-level entry points verify first.
pub fn export_text_envelope(envelope: &Value, format: TextFormat) -> Result<String, ExportError> {
    let source = envelope
        .get("source")
        .and_then(Value::as_str)
        .ok_or_else(|| ExportError {
            message: format!(
                "{}: the artifact carries no embedded PARG source; the normative text \
             export renders the grammar's rule structure, which only the source \
             text carries",
                format.dialect()
            ),
        })?;
    let parsed = parser::parse_grammar_mode_glue(source)
        .map_err(|e| ExportError {
            message: format!(
                "{}: the embedded source does not parse: {e}",
                format.dialect()
            ),
        })?
        .0;
    TextRenderer {
        envelope,
        format,
        names: BTreeMap::new(),
        rules: &parsed.document.rules,
    }
    .run(&parsed)
}

/// One rendering pass. `names` maps a reference KEY (case-folded for
/// ABNF, whose rule names are case-insensitive) to the spelling the
/// document actually uses, so every reference names a rule this
/// document defines — checked once at the end, since PARG rules may
/// forward-reference.
struct TextRenderer<'a> {
    envelope: &'a Value,
    format: TextFormat,
    names: BTreeMap<String, String>,
    /// The source rules, for the class resolution the lookahead
    /// subtraction needs (`!newline ANY` guards through the rule a
    /// name denotes).
    rules: &'a [(String, Node)],
}

impl<'a> TextRenderer<'a> {
    fn fail(&self, what: &str) -> ExportError {
        ExportError {
            message: format!("{}: {}", self.format.dialect(), what),
        }
    }

    fn run(mut self, parsed: &parser::ParsedSource) -> Result<String, ExportError> {
        let document = &parsed.document;
        let docs: BTreeMap<String, String> = self
            .envelope
            .get("docs")
            .and_then(Value::as_object)
            .map(|docs| {
                docs.iter()
                    .filter_map(|(rule, text)| {
                        text.as_str().map(|text| (rule.clone(), text.to_string()))
                    })
                    .collect()
            })
            .unwrap_or_default();

        let mut out = String::new();
        self.header(&mut out);
        out.push('\n');
        if let Some(skip) = &document.skip_declaration {
            self.comment(
                &mut out,
                "the skip declaration: trivia injected between tokens.",
            );
            if let Some(capture) = &document.skip_capture {
                self.comment(&mut out, &format!("skip capture mode: {capture}"));
            }
            let body = self.node(skip)?;
            self.define("skip", "skip")?;
            self.rule_line(&mut out, "skip", &body);
        }
        // Rules in declaration order (the source's order is the
        // document's order — no re-sorting, no precedence claims).
        for (name, node) in &document.rules {
            if let Some(doc) = docs.get(name) {
                self.comment_block(&mut out, doc);
            }
            if parsed.atomic_rules.iter().any(|rule| rule == name) {
                self.comment(
                    &mut out,
                    "atomic rule: matches contiguously, no trivia injection.",
                );
            }
            let body = self.node(node)?;
            let spelled = self.define(name, name)?;
            self.rule_line(&mut out, &spelled, &body);
        }
        self.foreign_rules(&mut out, &docs)?;
        self.validate_references(document)?;
        if !document.resyncs.is_empty() {
            out.push('\n');
            self.comment(
                &mut out,
                "recovery declarations (not part of the clean language).",
            );
            for (rule, pattern) in &document.resyncs {
                let body = self.node(pattern)?;
                let spelled = self.spell(rule)?;
                let line = format!("resync {spelled} = {body}");
                self.comment(&mut out, &line);
            }
        }
        Ok(out)
    }

    // ---- document assembly ----

    fn header(&self, out: &mut String) {
        self.comment(
            out,
            &format!(
                "normative {} export of a sealed PARG artifact.",
                self.format.label()
            ),
        );
        if let Some(name) = self.envelope.get("grammar").and_then(Value::as_str) {
            self.comment(out, &format!("grammar: {name}"));
        }
        if let Some(version) = self.envelope.get("version").and_then(Value::as_str) {
            self.comment(out, &format!("version: {version}"));
        }
        if let Some(checksum) = self.envelope.get("checksum").and_then(Value::as_str) {
            self.comment(out, &format!("artifact checksum: {checksum}"));
        }
        // Capture and binding structure is the artifact's schema side
        // (the JSON-schema export's lane), deliberately absent here.
        self.comment(
            out,
            "captures and bindings are schema data of the artifact, not part of this text.",
        );
        if let Some(default) = self.envelope.get("default_entry").and_then(Value::as_str) {
            self.comment(out, &format!("default entry: {default}"));
        }
        let mut entries: Vec<String> = self
            .envelope
            .get("entries")
            .and_then(Value::as_object)
            .map(|entries| entries.keys().cloned().collect())
            .unwrap_or_default();
        entries.sort();
        for entry in entries {
            self.comment(out, &format!("entry {entry}"));
        }
    }

    /// The rules the embedded source does not carry (a `use` import's
    /// rules) render from the envelope entries that DO carry their
    /// compiled grammar, under the qualified spelling the references
    /// use. Entries iterate in sorted key order; within an entry the
    /// root rule renders first, then the remaining named rules in
    /// first-walk order.
    fn foreign_rules(
        &mut self,
        out: &mut String,
        docs: &BTreeMap<String, String>,
    ) -> Result<(), ExportError> {
        let mut entries: Vec<(String, Value)> = self
            .envelope
            .get("entries")
            .and_then(Value::as_object)
            .map(|entries| {
                entries
                    .iter()
                    .map(|(name, meta)| (name.clone(), meta.clone()))
                    .collect()
            })
            .unwrap_or_default();
        entries.sort_by(|a, b| a.0.cmp(&b.0));
        // Bodies this function has already emitted, by reference key:
        // an import reachable through two entry points must not render
        // twice, and two walks disagreeing is a bug to name.
        let mut emitted: BTreeMap<String, String> = BTreeMap::new();
        for (key, meta) in entries {
            let Some(root) = meta.get("root").and_then(Value::as_str).map(String::from) else {
                continue;
            };
            // The source file's own entries are already defined by the
            // rules loop; so is a root an earlier entry's walk defined.
            if self.names.contains_key(&self.reference_key(&root)) {
                continue;
            }
            let Some(grammar) = meta.get("grammar") else {
                continue;
            };
            let Some(atoms) = grammar.get("atoms").and_then(Value::as_array) else {
                return Err(self.fail(&format!(
                    "entry {key}: the compiled grammar carries no atoms"
                )));
            };
            let Some(root_index) = grammar.get("root").and_then(Value::as_u64) else {
                return Err(self.fail(&format!(
                    "entry {key}: the compiled grammar carries no root"
                )));
            };
            let root_index = root_index as usize;
            // The wire names rules by the import's own (unqualified)
            // spelling; the document spells them with the qualified
            // prefix the references use. The root rule renders under
            // the entry's own root name.
            let prefix = match root.rsplit_once('.') {
                Some((prefix, _)) => format!("{prefix}."),
                None => String::new(),
            };
            let root_wire = root_wire_name(atoms, root_index);
            let mut walk = WireWalk {
                renderer: self,
                atoms,
                defined: BTreeMap::new(),
                order: Vec::new(),
                prefix,
                root_wire: root_wire.clone(),
            };
            if let Some(name) = &root_wire {
                walk.defined.insert(name.clone(), root.clone());
            }
            // A Named root's body is its child (the root atom itself
            // only names the rule the entry renders).
            let body = match (&root_wire, wire_atom_child(atoms, root_index)) {
                (Some(_), Some(child)) => walk.body(child)?,
                _ => walk.body(root_index)?,
            };
            // Release the renderer borrow the walk holds before the
            // registration below mutates the name table.
            let WireWalk { defined, order, .. } = walk;
            // Emit the root rule first, then the named rules it
            // references, in first-walk order. Registration and
            // emission share the order, and an import reachable
            // through a second entry skips at the top of the loop.
            let root_spelled = self.define(&root, &root)?;
            if let Some(doc) = docs.get(&root) {
                self.comment_block(out, doc);
            }
            self.rule_line(out, &root_spelled, &body);
            emitted.insert(self.reference_key(&root), body);
            for (wire_name, wire_body) in order {
                let export = defined
                    .get(&wire_name)
                    .cloned()
                    .unwrap_or_else(|| wire_name.clone());
                let export_key = self.reference_key(&export);
                if let Some(existing) = emitted.get(&export_key) {
                    if *existing != wire_body {
                        return Err(self.fail(&format!(
                            "imported rule {export:?} renders two different bodies \
                             across the entries that carry it"
                        )));
                    }
                    continue;
                }
                let spelled = self.define(&export, &export)?;
                emitted.insert(export_key, wire_body.clone());
                if let Some(doc) = docs.get(&export) {
                    self.comment_block(out, doc);
                }
                self.rule_line(out, &spelled, &wire_body);
            }
        }
        Ok(())
    }

    /// Every reference in the rendered rules must name a rule this
    /// document defines (or a compiler builtin, which the rules name
    /// never defines) — a normative document with an undefined symbol
    /// is a bug, not a rendering.
    fn validate_references(&self, document: &parser::Document) -> Result<(), ExportError> {
        fn walk(node: &Node, renderer: &TextRenderer<'_>) -> Result<(), ExportError> {
            match node.kind.as_str() {
                "ref" => {
                    let name = node.name.clone().unwrap_or_default();
                    let defined = renderer.names.contains_key(&renderer.reference_key(&name))
                        || (!renderer.rules.iter().any(|(rule, _)| *rule == name)
                            && builtin_ranges(&name).is_some());
                    if !defined {
                        return Err(renderer.fail(&format!(
                            "rule {name:?} is referenced but the artifact's embedded \
                             source and entry grammars do not define it"
                        )));
                    }
                    Ok(())
                }
                "seq" => {
                    for item in node.items.as_deref().unwrap_or_default() {
                        walk(item, renderer)?;
                    }
                    Ok(())
                }
                "alt" => {
                    for branch in node.branches.as_deref().unwrap_or_default() {
                        walk(branch, renderer)?;
                    }
                    Ok(())
                }
                "rep" | "opt" | "lazy_rep" | "lazy_opt" | "pred" | "cap" => {
                    if let Some(child) = node.child.as_deref() {
                        walk(child, renderer)?;
                    }
                    Ok(())
                }
                _ => Ok(()),
            }
        }
        for (_, node) in &document.rules {
            walk(node, self)?;
        }
        if let Some(skip) = &document.skip_declaration {
            walk(skip, self)?;
        }
        for pattern in document.resyncs.values() {
            walk(pattern, self)?;
        }
        Ok(())
    }

    // ---- dialect surfaces ----

    /// One comment line in the dialect's comment syntax.
    fn comment(&self, out: &mut String, text: &str) {
        match self.format {
            TextFormat::Abnf => out.push_str(&format!("; {text}\n")),
            TextFormat::Ebnf => out.push_str(&format!("/* {text} */\n")),
        }
    }

    /// A doc comment block: one comment line per source line, so a
    /// re-rendered line never depends on the original wrapping.
    fn comment_block(&self, out: &mut String, text: &str) {
        for line in text.split('\n') {
            self.comment(out, line);
        }
    }

    /// The case-folded reference key: EBNF names are verbatim and
    /// case-sensitive; ABNF's are case-insensitive and carry no `.` or
    /// `_` (both map to `-`).
    fn reference_key(&self, name: &str) -> String {
        match self.format {
            TextFormat::Ebnf => name.to_string(),
            TextFormat::Abnf => name.replace(['.', '_'], "-").to_lowercase(),
        }
    }

    /// The spelling a rule or reference takes in the dialect, validated
    /// against the name alphabet.
    fn spell(&self, name: &str) -> Result<String, ExportError> {
        match self.format {
            TextFormat::Ebnf => Ok(name.to_string()),
            TextFormat::Abnf => {
                let mapped = name.replace(['.', '_'], "-");
                let shaped = mapped
                    .chars()
                    .next()
                    .is_some_and(|c| c.is_ascii_alphabetic())
                    && mapped
                        .chars()
                        .all(|c| c.is_ascii_alphanumeric() || c == '-');
                if !shaped {
                    return Err(self.fail(&format!(
                        "rule name {name:?} has no ABNF spelling (the name alphabet is \
                         letters, digits and dashes)"
                    )));
                }
                Ok(mapped)
            }
        }
    }

    /// Register a rule under its source name (for the collision
    /// message) and dialect spelling; returns the spelling the
    /// document references it by.
    fn define(&mut self, source: &str, name: &str) -> Result<String, ExportError> {
        let spelled = self.spell(name)?;
        let key = self.reference_key(name);
        if let Some(existing) = self.names.get(&key) {
            return Err(self.fail(&format!(
                "rule names {existing:?} and {source:?} collide at the {label} name \
                 {key:?}",
                label = self.format.label(),
            )));
        }
        self.names.insert(key, spelled.clone());
        Ok(spelled)
    }

    fn rule_line(&self, out: &mut String, spelled: &str, body: &str) {
        match self.format {
            TextFormat::Abnf => out.push_str(&format!("{spelled} = {body}\n")),
            TextFormat::Ebnf => out.push_str(&format!("{spelled} ::= {body}\n")),
        }
    }

    /// The compiler's builtin ABNF core rules (RFC 5234 appendix B and
    /// the Ruby table's extras): a core rule renders as its RFC name
    /// in ABNF and as its class in EBNF; the table's non-core entries
    /// (ANY, ALNUM, WORD) spell as their class in both.
    fn builtin(&self, name: &str) -> Result<Option<String>, ExportError> {
        let Some(ranges) = builtin_ranges(name) else {
            return Ok(None);
        };
        if self.format == TextFormat::Abnf && ABNF_CORE_RULES.contains(&name) {
            return Ok(Some(name.to_string()));
        }
        Ok(Some(self.merged_class(&ranges, true)?))
    }

    // ---- source-node rendering ----

    fn node(&self, node: &Node) -> Result<String, ExportError> {
        match node.kind.as_str() {
            "lit" => self.literal(
                &node.text.clone().unwrap_or_default(),
                node.fold.unwrap_or(false),
            ),
            "class" => {
                let ranges = node.ranges.clone().unwrap_or_default();
                if ranges.is_empty() {
                    return Err(self.fail("an empty character class (the source does not parse)"));
                }
                self.merged_class(&ranges, false)
            }
            "category" => Err(self.fail(&format!(
                "unicode category %p{{{}}} has no {} equivalent (no dialect spells a \
                 general category; the artifact's compiled class is the normative form)",
                node.code.clone().unwrap_or_default(),
                self.format.label(),
            ))),
            "seq" => self.sequence(node.items.as_deref().unwrap_or_default()),
            "alt" => {
                let branches = node.branches.as_deref().unwrap_or_default();
                let parts = branches
                    .iter()
                    .map(|branch| self.node(branch))
                    .collect::<Result<Vec<_>, _>>()?;
                let separator = match self.format {
                    TextFormat::Abnf => " / ",
                    TextFormat::Ebnf => " | ",
                };
                Ok(parts.join(separator))
            }
            "rep" => {
                let child = node
                    .child
                    .as_deref()
                    .ok_or_else(|| self.fail("a repetition without a body"))?;
                let min = node.min.unwrap_or(0);
                let max = node.max;
                self.repetition(child, min, max)
            }
            "opt" => {
                let child = node
                    .child
                    .as_deref()
                    .ok_or_else(|| self.fail("an optional without a body"))?;
                self.optional(child)
            }
            "lazy_rep" | "lazy_opt" => Err(self.fail(&format!(
                "a lazy repetition has no {} equivalent (its semantics depend \
                 on the enclosing sequence's continuation)",
                self.format.label(),
            ))),
            "pred" => Err(self.fail(&format!(
                "{} has no {} equivalent (only a negative lookahead directly in front \
                 of a character match, inside a sequence, lowers — to the exact class \
                 subtraction)",
                predicate_name(node),
                self.format.label(),
            ))),
            // The capture wrapper names a value shape, not a language:
            // the normative text renders the matched language and the
            // binding layer stays in the artifact's schema.
            "cap" => self.node(
                node.child
                    .as_deref()
                    .ok_or_else(|| self.fail("a capture without a body"))?,
            ),
            // A reference resolves to the document's own rules (any
            // declaration order) and otherwise to the compiler's
            // builtin ABNF core rules — an ABNF document references the
            // RFC 5234 core rules by name; everything else spells as
            // its class. Anything left is undefined, and the closing
            // validation names it.
            "ref" => {
                let name = node.name.clone().unwrap_or_default();
                if !self.rules.iter().any(|(rule, _)| *rule == name) {
                    if let Some(spelled) = self.builtin(&name)? {
                        return Ok(spelled);
                    }
                }
                self.spell(&name)
            }
            "table" => Err(self.fail(&format!(
                "table-driven alternatives (alt from_table {:?} column {:?}) have no {} \
                 equivalent: the alternatives are artifact data, not grammar text",
                node.table.clone().unwrap_or_default(),
                node.column.clone().unwrap_or_default(),
                self.format.label(),
            ))),
            other => Err(self.fail(&format!(
                "source node {other:?} has no {} equivalent",
                self.format.label(),
            ))),
        }
    }

    fn sequence(&self, items: &[Node]) -> Result<String, ExportError> {
        Ok(self.sequence_parts(items)?.0)
    }

    /// Render a sequence and report whether the result is ONE
    /// self-delimiting element (a parenthesized group or an EBNF
    /// class), so a repetition or optional binding to it needs no
    /// second pair of parentheses.
    fn sequence_parts(&self, items: &[Node]) -> Result<(String, bool), ExportError> {
        // The one predicate shape a context-free text carries exactly:
        // negative lookaheads of a character directly in front of a
        // character match subtract from that match's class.
        let mut merged: Vec<String> = Vec::new();
        let mut subtracted: Vec<(u32, u32)> = Vec::new();
        for item in items {
            if let Some(lookahead) = negative_character_lookahead(item, self.rules) {
                match lookahead {
                    Lookahead::Negative(ranges) => {
                        subtracted.extend(ranges);
                        continue;
                    }
                    Lookahead::Other(name) => {
                        return Err(self.fail(&format!(
                            "{name} has no {} equivalent (only a negative lookahead \
                             directly in front of a character match lowers — to the \
                             exact class subtraction)",
                            self.format.label()
                        )));
                    }
                }
            }
            if !subtracted.is_empty() {
                let ranges = character_ranges(item, self.rules).ok_or_else(|| {
                    self.fail(&format!(
                        "a negative lookahead in front of {} has no {} equivalent: the \
                         subtraction is only exact in front of a single-character match",
                        element_name(item),
                        self.format.label(),
                    ))
                })?;
                let ranges = subtract_ranges(&ranges, &subtracted);
                if ranges.is_empty() {
                    return Err(self.fail(
                        "the lookahead subtraction emptied the character class: the \
                         guarded element can match nothing",
                    ));
                }
                merged.push(self.merged_class(&ranges, true)?);
                subtracted.clear();
                continue;
            }
            let rendered = self.node(item)?;
            // An alternation inside a concatenation needs its own
            // group in both dialects.
            if item.kind == "alt" {
                merged.push(format!("( {rendered} )"));
            } else {
                merged.push(rendered);
            }
        }
        if !subtracted.is_empty() {
            return Err(self.fail(&format!(
                "a lookahead at the end of a sequence guards nothing consumable and \
                 has no {} equivalent",
                self.format.label()
            )));
        }
        let delimited =
            merged.len() == 1 && (merged[0].starts_with("( ") || merged[0].starts_with('['));
        Ok((merged.join(" "), delimited))
    }

    fn repetition(&self, child: &Node, min: u32, max: Option<u32>) -> Result<String, ExportError> {
        let inner = unwrap_caps(child);
        // A sequence that renders to one self-delimiting element binds
        // the operator directly.
        let (body, delimited) = match inner.kind.as_str() {
            "seq" => self.sequence_parts(inner.items.as_deref().unwrap_or_default())?,
            _ => (self.node(child)?, false),
        };
        let wrapped = if delimited {
            body
        } else {
            self.wrap_element(child, &body)?
        };
        match self.format {
            TextFormat::Abnf => {
                let prefix = match (min, max) {
                    (0, None) => "*".to_string(),
                    (1, None) => "1*".to_string(),
                    (min, None) => format!("{min}*"),
                    (min, Some(max)) if min == max => format!("{min}"),
                    (0, Some(max)) => format!("*{max}"),
                    (min, Some(max)) => format!("{min}*{max}"),
                };
                Ok(format!("{prefix}{wrapped}"))
            }
            TextFormat::Ebnf => match (min, max) {
                (0, None) => Ok(format!("{wrapped}*")),
                (1, None) => Ok(format!("{wrapped}+")),
                (0, Some(1)) => Ok(format!("{wrapped}?")),
                (1, Some(1)) => Ok(wrapped),
                _ => expand_text(&wrapped, min, max, self.format),
            },
        }
    }

    fn optional(&self, child: &Node) -> Result<String, ExportError> {
        let inner = unwrap_caps(child);
        let (body, delimited) = match inner.kind.as_str() {
            "seq" => self.sequence_parts(inner.items.as_deref().unwrap_or_default())?,
            _ => (self.node(child)?, false),
        };
        match self.format {
            // ABNF brackets are self-delimiting; EBNF uses the suffix.
            TextFormat::Abnf => Ok(format!("[ {body} ]")),
            TextFormat::Ebnf => {
                let wrapped = if delimited {
                    body
                } else {
                    self.wrap_element(child, &body)?
                };
                Ok(format!("{wrapped}?"))
            }
        }
    }

    /// Parenthesize a repetition/optional body the dialect cannot bind
    /// an operator to (everything but a single terminal or reference;
    /// captures unwrap first). An EBNF fold literal renders as a
    /// multi-element expansion, so only its single-character form is
    /// primary.
    fn wrap_element(&self, child: &Node, body: &str) -> Result<String, ExportError> {
        let inner = unwrap_caps(child);
        let primary = match inner.kind.as_str() {
            "lit" => {
                let fold = inner.fold.unwrap_or(false);
                !fold
                    || self.format == TextFormat::Abnf
                    || inner
                        .text
                        .as_ref()
                        .is_some_and(|text| text.chars().count() == 1)
            }
            "class" => inner
                .ranges
                .as_ref()
                .is_some_and(|ranges| ranges.len() == 1),
            "ref" => true,
            _ => false,
        };
        if primary {
            Ok(body.to_string())
        } else {
            Ok(format!("( {body} )"))
        }
    }

    /// A (possibly multi-range) class. `sequence_context`: ABNF spells
    /// a multi-range class as an alternation of ranges, which is only
    /// one element inside parentheses.
    fn merged_class(
        &self,
        ranges: &[(u32, u32)],
        sequence_context: bool,
    ) -> Result<String, ExportError> {
        match self.format {
            TextFormat::Abnf => {
                let mut parts = ranges
                    .iter()
                    .map(|(lo, hi)| {
                        if lo == hi {
                            format!("%x{lo:x}")
                        } else {
                            format!("%x{lo:x}-{hi:x}")
                        }
                    })
                    .collect::<Vec<_>>();
                if parts.len() == 1 {
                    Ok(parts.pop().unwrap_or_default())
                } else if sequence_context {
                    Ok(format!("( {} )", parts.join(" / ")))
                } else {
                    Ok(parts.join(" / "))
                }
            }
            TextFormat::Ebnf => {
                let body = ranges
                    .iter()
                    .map(|(lo, hi)| {
                        if lo == hi {
                            format!("#x{lo:x}")
                        } else {
                            format!("#x{lo:x}-#x{hi:x}")
                        }
                    })
                    .collect::<String>();
                Ok(format!("[{body}]"))
            }
        }
    }

    fn literal(&self, text: &str, fold: bool) -> Result<String, ExportError> {
        if fold {
            return self.fold_literal(text);
        }
        match self.format {
            TextFormat::Ebnf => Ok(self.ebnf_quoted(text)),
            // PARG literals are case-sensitive. A string every
            // character of which is lowercase or uncased reads the
            // same either way, so it quotes plainly; anything else
            // takes RFC 7405's explicit case-sensitive form, and a
            // literal carrying a quote or a non-printable spells as a
            // codepoint sequence (RFC 5234 has no string escape).
            TextFormat::Abnf => {
                let single_case = text.chars().all(|c| c.is_lowercase() || !c.is_alphabetic());
                let printable = text.chars().all(is_printable) && !text.contains('"');
                if single_case && printable {
                    Ok(format!("\"{text}\""))
                } else if printable {
                    Ok(format!("%s\"{text}\""))
                } else {
                    Ok(self.abnf_codepoints(text))
                }
            }
        }
    }

    /// A `%i"…"` fold literal: `%i"…"` when ASCII (RFC 7405's
    /// case-insensitive string agrees with the engine's Unicode simple
    /// case folding on ASCII) or the per-character case pairs in EBNF
    /// (where ASCII folding is exactly the letter pairs). A non-ASCII
    /// fold rejects naming itself: the engine folds with Unicode
    /// simple case folding, whose classes (σ folds with ς) no pair
    /// expansion carries — the same rule the decoding lowering
    /// applies to its fold groups.
    fn fold_literal(&self, text: &str) -> Result<String, ExportError> {
        if self.format == TextFormat::Abnf && text.is_ascii() {
            return Ok(format!("%i\"{text}\""));
        }
        if !text.is_ascii() {
            return Err(self.fail(&format!(
                "case-folded literal {text:?} is not ASCII: no {} spelling carries a \
                 Unicode fold table, so the fold cannot render exactly",
                self.format.label()
            )));
        }
        let mut parts: Vec<String> = Vec::new();
        for ch in text.chars() {
            match (ch.to_uppercase().next(), ch.to_lowercase().next()) {
                (Some(upper), Some(lower)) if upper != lower => {
                    parts.push(format!(
                        "( {} / {} )",
                        self.quote_char(upper)?,
                        self.quote_char(lower)?
                    ));
                }
                _ => parts.push(self.quote_char(ch)?),
            }
        }
        Ok(parts.join(" "))
    }

    /// One character as a terminal: quoted when the dialect's string
    /// syntax can carry it, a codepoint class otherwise.
    fn quote_char(&self, ch: char) -> Result<String, ExportError> {
        if is_printable(ch) && ch != '"' && ch != '\'' {
            return Ok(format!("\"{ch}\""));
        }
        match self.format {
            TextFormat::Abnf => Ok(format!("%x{:x}", ch as u32)),
            TextFormat::Ebnf => Ok(format!("[#x{:x}]", ch as u32)),
        }
    }

    /// W3C literal quoting: double quotes, flipping to single when the
    /// text carries a double quote, and a codepoint-class
    /// concatenation when it carries both (or a non-printable).
    fn ebnf_quoted(&self, text: &str) -> String {
        let printable = text.chars().all(is_printable);
        if printable && !text.contains('"') {
            return format!("\"{text}\"");
        }
        if printable && !text.contains('\'') {
            return format!("'{text}'");
        }
        text.chars()
            .map(|ch| format!("[#x{:x}]", ch as u32))
            .collect()
    }

    /// RFC 5234 has no escape inside a quoted string: a literal with a
    /// quote or a non-printable character spells as a codepoint
    /// sequence.
    fn abnf_codepoints(&self, text: &str) -> String {
        let specs: Vec<String> = text.chars().map(|ch| format!("{:x}", ch as u32)).collect();
        format!("%x{}", specs.join("."))
    }

    /// A wire `Re` pattern (an imported rule's compiled class): a
    /// character class spells as the dialect's class; a `(?i:…)` fold
    /// group expands to the per-character case pairs; anything else
    /// rejects naming the pattern.
    fn wire_class(&self, pattern: &str) -> Result<String, ExportError> {
        if let Some(folded) = pattern
            .strip_prefix("(?i:")
            .and_then(|rest| rest.strip_suffix(')'))
        {
            return self.fold_literal(folded);
        }
        let ranges = parse_wire_class(pattern).ok_or_else(|| {
            self.fail(&format!(
                "wire regex pattern {pattern:?} has no {} equivalent (only character \
                 classes and (?i:…) fold groups lower)",
                self.format.label()
            ))
        })?;
        if ranges.is_empty() {
            return Err(self.fail(&format!(
                "wire regex pattern {pattern:?} carries no characters"
            )));
        }
        self.merged_class(&ranges, false)
    }
}

// ---- helpers over the source nodes ----

fn is_printable(ch: char) -> bool {
    ('\u{20}'..='\u{7e}').contains(&ch) || ch >= '\u{a0}'
}

fn unwrap_caps(node: &Node) -> &Node {
    match node.kind.as_str() {
        "cap" => node.child.as_deref().map(unwrap_caps).unwrap_or(node),
        _ => node,
    }
}

fn predicate_name(node: &Node) -> String {
    match (node.positive.unwrap_or(false), node.behind.unwrap_or(false)) {
        (true, false) => "a positive lookahead (&x)",
        (false, false) => "a negative lookahead (!x)",
        (true, true) => "a positive behind-guard (&<x)",
        (false, true) => "a negative behind-guard (!<x)",
    }
    .to_string()
}

fn element_name(node: &Node) -> String {
    match node.kind.as_str() {
        "ref" => format!("a reference ({})", node.name.clone().unwrap_or_default()),
        "seq" => "a sequence".to_string(),
        "alt" => "an alternation".to_string(),
        "rep" => "a repetition".to_string(),
        "lazy_rep" => "a lazy repetition".to_string(),
        "opt" => "an optional".to_string(),
        "lazy_opt" => "a lazy optional".to_string(),
        "lit" => format!("a literal ({:?})", node.text.clone().unwrap_or_default()),
        "class" => "a character class".to_string(),
        other => format!("a {other} node"),
    }
}

/// The character span a node matches, when it is a single-character
/// matcher: a class, a one-character literal, an alternation of such
/// (their union), or a reference to a rule whose body is one (the
/// `!newline ANY` idiom guards through the name). The visited set
/// bounds the reference chase.
fn character_ranges(node: &Node, rules: &[(String, Node)]) -> Option<Vec<(u32, u32)>> {
    fn chase(
        node: &Node,
        rules: &[(String, Node)],
        seen: &mut Vec<String>,
    ) -> Option<Vec<(u32, u32)>> {
        let inner = unwrap_caps(node);
        match inner.kind.as_str() {
            "class" => inner.ranges.clone(),
            "lit" => {
                let text = inner.text.clone()?;
                let mut chars = text.chars();
                let ch = chars.next()?;
                if chars.next().is_none() {
                    Some(vec![(ch as u32, ch as u32)])
                } else {
                    None
                }
            }
            "alt" => {
                let mut ranges: Vec<(u32, u32)> = Vec::new();
                for branch in inner.branches.as_deref()? {
                    ranges.extend(chase(branch, rules, seen)?);
                }
                Some(ranges)
            }
            "ref" => {
                let name = inner.name.clone()?;
                if seen.contains(&name) {
                    return None;
                }
                seen.push(name.clone());
                if let Some((_, body)) = rules.iter().find(|(rule, _)| *rule == name) {
                    return chase(body, rules, seen);
                }
                // Not a document rule: the compiler's builtin table is
                // the last resolution (ANY, DIGIT, …).
                builtin_ranges(&name)
            }
            _ => None,
        }
    }
    chase(node, rules, &mut Vec::new())
}

/// The subtraction idiom's shapes: a negative (non-behind) lookahead
/// whose body is a character matcher yields its ranges; any other
/// predicate is unspellable and names itself.
enum Lookahead {
    Negative(Vec<(u32, u32)>),
    Other(String),
}

fn negative_character_lookahead(node: &Node, rules: &[(String, Node)]) -> Option<Lookahead> {
    let inner = unwrap_caps(node);
    if inner.kind != "pred" {
        return None;
    }
    let positive = inner.positive.unwrap_or(false);
    let behind = inner.behind.unwrap_or(false);
    if positive || behind {
        return Some(Lookahead::Other(predicate_name(inner)));
    }
    match inner
        .child
        .as_deref()
        .and_then(|child| character_ranges(child, rules))
    {
        Some(ranges) => Some(Lookahead::Negative(ranges)),
        None => Some(Lookahead::Other(predicate_name(inner))),
    }
}

/// Subtract the guard characters from a matcher's ranges. The inputs
/// are small (a class and a handful of guards), so the pairwise pass
/// is the whole story.
fn subtract_ranges(ranges: &[(u32, u32)], guards: &[(u32, u32)]) -> Vec<(u32, u32)> {
    let mut current = ranges.to_vec();
    for &(lo, hi) in guards {
        let mut next = Vec::new();
        for &(start, end) in &current {
            if hi < start || lo > end {
                next.push((start, end));
                continue;
            }
            if start < lo {
                next.push((start, lo - 1));
            }
            if end > hi {
                next.push((hi + 1, end));
            }
        }
        current = next;
    }
    current.sort_unstable();
    current
}

/// The mechanical bounded-repetition expansion for a rendered,
/// already-wrapped body: the exact copies, then the optional copies —
/// rejected loudly past the expansion cap (the decoding lowering's
/// rule), never approximated.
fn expand_text(
    body: &str,
    min: u32,
    max: Option<u32>,
    format: TextFormat,
) -> Result<String, ExportError> {
    let cap = max.unwrap_or(min);
    if cap as usize > MAX_EXPANSION {
        return Err(ExportError {
            message: format!(
                "{}: bounded repetition {{{min},{}}} exceeds the {MAX_EXPANSION}-item \
                 expansion cap",
                format.dialect(),
                max.map_or("n".to_string(), |m| m.to_string())
            ),
        });
    }
    let mut parts = vec![body.to_string(); min as usize];
    match max {
        None => {
            if min > 0 {
                parts.push(format!("{body}*"));
            }
        }
        Some(max) => {
            for _ in min..max {
                parts.push(format!("{body}?"));
            }
        }
    }
    Ok(parts.join(" "))
}

/// Parse a wire class pattern (`[\x61-\x7a]`, `[\u{1f600}]`, `[a-z_]`)
/// into its inclusive codepoint ranges. `None`: not a class the wire
/// lowering can carry.
fn parse_wire_class(pattern: &str) -> Option<Vec<(u32, u32)>> {
    let body = pattern.strip_prefix('[')?.strip_suffix(']')?;
    if body.starts_with('^') {
        return None;
    }
    let chars: Vec<char> = body.chars().collect();
    let mut i = 0;
    // One codepoint: a `\xHH` / `\uHHHH` / `\u{H…}` escape, a `\`-escaped
    // character, or itself.
    fn value(chars: &[char], i: &mut usize) -> Option<u32> {
        let ch = *chars.get(*i)?;
        *i += 1;
        if ch != '\\' {
            return Some(ch as u32);
        }
        let escape = *chars.get(*i)?;
        *i += 1;
        match escape {
            'x' => {
                let mut value: u32 = 0;
                for _ in 0..2 {
                    value = value * 16 + chars.get(*i)?.to_digit(16)?;
                    *i += 1;
                }
                Some(value)
            }
            'u' if chars.get(*i) == Some(&'{') => {
                *i += 1;
                let mut value: u32 = 0;
                while let Some(digit) = chars.get(*i).and_then(|c| c.to_digit(16)) {
                    value = value * 16 + digit;
                    *i += 1;
                }
                if chars.get(*i) != Some(&'}') {
                    return None;
                }
                *i += 1;
                Some(value)
            }
            'u' => {
                let mut value: u32 = 0;
                for _ in 0..4 {
                    value = value * 16 + chars.get(*i)?.to_digit(16)?;
                    *i += 1;
                }
                Some(value)
            }
            'n' => Some('\n' as u32),
            'r' => Some('\r' as u32),
            't' => Some('\t' as u32),
            other => Some(other as u32),
        }
    }
    let mut ranges: Vec<(u32, u32)> = Vec::new();
    while i < chars.len() {
        let low = value(&chars, &mut i)?;
        if chars.get(i) == Some(&'-') && chars.get(i + 1).is_some_and(|&next| next != ']') {
            i += 1;
            let high = value(&chars, &mut i)?;
            if high < low {
                return None;
            }
            ranges.push((low, high));
        } else {
            ranges.push((low, low));
        }
    }
    Some(ranges)
}

// ---- the wire walk (imported rules render from their entry grammar) ----

fn root_wire_name(atoms: &[Value], index: usize) -> Option<String> {
    let atom = atoms.get(index)?;
    let fields = atom.as_object()?.get("Named")?.as_object()?;
    fields.get("name").and_then(Value::as_str).map(String::from)
}

/// The child index of a Named wire atom (the rule's body), when the
/// atom at `index` is Named.
fn wire_atom_child(atoms: &[Value], index: usize) -> Option<usize> {
    let atom = atoms.get(index)?;
    let fields = atom.as_object()?.get("Named")?.as_object()?;
    fields
        .get("atom")
        .and_then(Value::as_u64)
        .map(|v| v as usize)
}

fn wire_children(fields: &Value) -> Option<Vec<usize>> {
    fields
        .get("atoms")
        .and_then(Value::as_array)
        .and_then(|atoms| {
            atoms
                .iter()
                .map(|a| a.as_u64().map(|v| v as usize))
                .collect::<Option<Vec<_>>>()
        })
}

/// One entry's wire walk: renders a body and extracts the named rules
/// it references (first-walk order, root pre-seeded by the caller).
/// Rule references render as references — a recursive import walks
/// finitely, unlike an inline unfold.
struct WireWalk<'a, 'b> {
    renderer: &'b TextRenderer<'a>,
    atoms: &'a [Value],
    /// wire rule name -> its export (qualified) name.
    defined: BTreeMap<String, String>,
    /// (wire name, rendered body) in first-walk order, root excluded.
    order: Vec<(String, String)>,
    prefix: String,
    root_wire: Option<String>,
}

impl<'a, 'b> WireWalk<'a, 'b> {
    fn export_name(&self, wire_name: &str) -> String {
        self.defined
            .get(wire_name)
            .cloned()
            .unwrap_or_else(|| format!("{}{}", self.prefix, wire_name))
    }

    fn body(&mut self, index: usize) -> Result<String, ExportError> {
        let atom = self.atoms.get(index).ok_or_else(|| {
            self.renderer
                .fail(&format!("wire atom {index} out of range"))
        })?;
        let (tag, fields) = atom
            .as_object()
            .and_then(|object| object.iter().next())
            .ok_or_else(|| {
                self.renderer
                    .fail(&format!("wire atom {index}: empty envelope"))
            })?;
        match tag.as_str() {
            "Str" => {
                let text = fields.get("pattern").and_then(Value::as_str).unwrap_or("");
                match self.renderer.format {
                    TextFormat::Abnf => self.renderer.literal(text, false),
                    TextFormat::Ebnf => Ok(self.renderer.ebnf_quoted(text)),
                }
            }
            "Re" => self
                .renderer
                .wire_class(fields.get("pattern").and_then(Value::as_str).unwrap_or("")),
            "Sequence" | "Alternative" => {
                let children = wire_children(fields).ok_or_else(|| {
                    self.renderer
                        .fail("a wire sequence/alternative without an atom index list")
                })?;
                let parts = children
                    .iter()
                    .map(|&child| self.body(child))
                    .collect::<Result<Vec<_>, _>>()?;
                if tag == "Sequence" {
                    Ok(parts.join(" "))
                } else {
                    Ok(format!("( {} )", parts.join(" | ")))
                }
            }
            "Repetition" | "Maybe" => {
                let child = fields
                    .get("atom")
                    .and_then(Value::as_u64)
                    .map(|v| v as usize)
                    .ok_or_else(|| self.renderer.fail("a wire repetition/maybe without a body"))?;
                let body = self.body(child)?;
                let wrapped = self.wrap(child, &body)?;
                if tag == "Maybe" {
                    return Ok(format!("{wrapped}?"));
                }
                let min = fields.get("min").and_then(Value::as_u64).unwrap_or(0) as u32;
                let max = fields.get("max").and_then(Value::as_u64).map(|m| m as u32);
                Ok(match (self.renderer.format, min, max) {
                    (TextFormat::Abnf, 0, None) => format!("*{wrapped}"),
                    (TextFormat::Abnf, 1, None) => format!("1*{wrapped}"),
                    (TextFormat::Abnf, min, None) => format!("{min}*{wrapped}"),
                    (TextFormat::Abnf, min, Some(max)) if min == max => format!("{min}{wrapped}"),
                    (TextFormat::Abnf, 0, Some(max)) => format!("*{max}{wrapped}"),
                    (TextFormat::Abnf, min, Some(max)) => format!("{min}*{max}{wrapped}"),
                    (TextFormat::Ebnf, 0, None) => format!("{wrapped}*"),
                    (TextFormat::Ebnf, 1, None) => format!("{wrapped}+"),
                    (TextFormat::Ebnf, 0, Some(1)) => format!("{wrapped}?"),
                    (TextFormat::Ebnf, 1, Some(1)) => wrapped,
                    (TextFormat::Ebnf, ..) => {
                        expand_text(&wrapped, min, max, self.renderer.format)?
                    }
                })
            }
            "Named" => {
                let name = fields.get("name").and_then(Value::as_str).unwrap_or("");
                let export = self.export_name(name);
                let reference = self.renderer.spell(&export)?;
                if self.defined.contains_key(name) {
                    return Ok(reference);
                }
                let child = fields
                    .get("atom")
                    .and_then(Value::as_u64)
                    .map(|v| v as usize)
                    .ok_or_else(|| self.renderer.fail("a wire named rule without a body"))?;
                self.defined.insert(name.to_string(), export);
                let body = self.body(child)?;
                if Some(name) != self.root_wire.as_deref() {
                    self.order.push((name.to_string(), body));
                }
                Ok(reference)
            }
            // Entity wraps lazily and carries no language; Ignore and
            // the trivia wrappers match their body exactly, so the
            // language text renders the body (the capture annotation
            // stays with the schema, like every cap above).
            "Entity" | "Ignore" | "Trivia" | "TriviaCapture" => {
                let child = fields
                    .get("atom")
                    .and_then(Value::as_u64)
                    .map(|v| v as usize)
                    .ok_or_else(|| self.renderer.fail(&format!("a wire {tag} without a body")))?;
                self.body(child)
            }
            "Lookahead" => Err(self.renderer.fail(&format!(
                "a wire lookahead predicate has no {} equivalent",
                self.renderer.format.label()
            ))),
            "BehindGuard" => Err(self.renderer.fail(&format!(
                "a wire behind-guard has no {} equivalent",
                self.renderer.format.label()
            ))),
            other => Err(self.renderer.fail(&format!(
                "wire atom {other} has no {} equivalent",
                self.renderer.format.label()
            ))),
        }
    }

    fn wrap(&self, child: usize, body: &str) -> Result<String, ExportError> {
        let object = self.atoms.get(child).and_then(Value::as_object);
        let primary = match object.and_then(|fields| fields.keys().next()) {
            Some(tag) if tag == "Str" => true,
            // A single-range class is one element; a multi-range class
            // renders as an ABNF alternation of ranges and a fold
            // group as a per-character expansion — both need parens.
            Some(tag) if tag == "Re" => {
                let pattern = object
                    .and_then(|fields| fields.get("Re"))
                    .and_then(|fields| fields.get("pattern"))
                    .and_then(Value::as_str);
                pattern
                    .and_then(parse_wire_class)
                    .is_some_and(|ranges| ranges.len() == 1)
            }
            _ => false,
        };
        if primary {
            Ok(body.to_string())
        } else {
            Ok(format!("( {body} )"))
        }
    }
}
