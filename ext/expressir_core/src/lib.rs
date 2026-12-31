//! Ruby bridge for expressir-core: exposes the Rust parse + model
//! extraction pipeline to the expressir gem.
//!
//! Two entry points:
//! - `parse_to_model_hash` — the wire JSON string (tooling, parity runs)
//! - `parse_to_model` — the hydrated model, built by walking the wire
//!   JSON definition once and constructing each node through
//!   `Serializable.instantiate` (lutaml's fast bulk constructor).
//!   Skips the JSON string, `JSON.parse`, and the generic from_hash
//!   mapping machinery.

use std::borrow::Cow;
use std::collections::HashMap;
use std::fmt;
use std::sync::mpsc::Receiver;
use std::sync::Mutex;

use expressir::batch::{self, BatchOutcome};
use expressir::compiled_set::{CompiledFile, CompiledSet};
use expressir::{IncrementalSession as EngineIncrementalSession, ParsedTree};
use magnus::{function, method};
use magnus::prelude::*;
use magnus::typed_data::DataTypeBuilder;
use magnus::value::Lazy;
use magnus::{
    DataType, DataTypeFunctions, Error, IntoValue, RArray, RClass, RHash, RModule, Ruby,
    StaticSymbol, TypedData,
};
use serde::de::{self, DeserializeSeed, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde::Deserializer;
use serde_json::Value as Wire;

extern "C" {
    fn rb_ext_ractor_safe(flag: bool);
    fn rb_set_end_proc(func: Option<unsafe extern "C" fn(arg: usize)>, arg: usize);
}

/// Join the parsanol parser worker at a safe point before Ruby hands the
/// process to Windows DLL teardown (parsanol-rs#1106): the worker's TLS
/// destructor runs under the loader lock and can only detach the woken
/// worker, which then races the unload — an intermittent access violation
/// at exit on Ruby 4.1 Windows. Registered with rb_set_end_proc in init.
unsafe extern "C" fn shutdown_parsanol_worker(_arg: usize) {
    parsanol::shutdown_parser_worker();
}

fn parse_error(ruby: &Ruby, e: expressir::model_json::ModelJsonError) -> Error {
    Error::new(
        ruby.exception_runtime_error(),
        format!("expressir-core: parse error: {e:?}"),
    )
}

fn model_json(ruby: &Ruby, source: String, path: String) -> Result<String, Error> {
    let tree = ParsedTree::parse(&source).map_err(|e| {
        Error::new(
            ruby.exception_runtime_error(),
            format!("expressir-core: parse error: {e:?}"),
        )
    })?;
    let value = tree.to_model_json(&path).map_err(|e| parse_error(ruby, e))?;
    serde_json::to_string(&value).map_err(|e| {
        Error::new(
            ruby.exception_runtime_error(),
            format!("expressir-core: serialize error: {e}"),
        )
    })
}

/// `Expressir::Core::RemarkUnit` — typed value object returned by
/// `scan_remarks` (expressir#910). Fields mirror
/// `Expressir::Express::RemarkScanner::Remark`: position,
/// end_position, line, text, tag (nil when untagged), format.
#[derive(DataTypeFunctions)]
struct RemarkUnit {
    position: i64,
    end_position: i64,
    line: i64,
    text: String,
    tag: Option<String>,
    format: String,
}

unsafe impl TypedData for RemarkUnit {
    fn class(ruby: &Ruby) -> RClass {
        static CLASS: Lazy<RClass> = Lazy::new(|ruby| {
            let class = ruby
                .class_object()
                .const_get::<_, RModule>("Expressir")
                .and_then(|m| m.const_get::<_, RModule>("Core"))
                .and_then(|m| m.const_get::<_, RClass>("RemarkUnit"))
                .expect("Expressir::Core::RemarkUnit defined in init");
            class.undef_default_alloc_func();
            class
        });
        ruby.get_inner(&CLASS)
    }

    fn data_type() -> &'static DataType {
        static DATA_TYPE: DataType =
            DataTypeBuilder::<RemarkUnit>::new(c"Expressir::Core::RemarkUnit").build();
        &DATA_TYPE
    }
}

fn remark_unit_position(_ruby: &Ruby, unit: &RemarkUnit) -> i64 {
    unit.position
}

fn remark_unit_end_position(_ruby: &Ruby, unit: &RemarkUnit) -> i64 {
    unit.end_position
}

fn remark_unit_line(_ruby: &Ruby, unit: &RemarkUnit) -> i64 {
    unit.line
}

fn remark_unit_text(ruby: &Ruby, unit: &RemarkUnit) -> magnus::Value {
    ruby_str(ruby, &unit.text)
}

fn remark_unit_tag(ruby: &Ruby, unit: &RemarkUnit) -> magnus::Value {
    match unit.tag.as_deref() {
        Some(tag) => ruby_str(ruby, tag),
        None => ruby.qnil().as_value(),
    }
}

fn remark_unit_format(ruby: &Ruby, unit: &RemarkUnit) -> magnus::Value {
    ruby_str(ruby, &unit.format)
}

/// `Expressir::Core::CheckNote` — typed value object returned by
/// `check_model_hash` (expressir#910): id, severity, schema (nil when
/// the note names no schema), message.
#[derive(DataTypeFunctions)]
struct CheckNote {
    id: String,
    severity: String,
    schema: Option<String>,
    message: String,
}

unsafe impl TypedData for CheckNote {
    fn class(ruby: &Ruby) -> RClass {
        static CLASS: Lazy<RClass> = Lazy::new(|ruby| {
            let class = ruby
                .class_object()
                .const_get::<_, RModule>("Expressir")
                .and_then(|m| m.const_get::<_, RModule>("Core"))
                .and_then(|m| m.const_get::<_, RClass>("CheckNote"))
                .expect("Expressir::Core::CheckNote defined in init");
            class.undef_default_alloc_func();
            class
        });
        ruby.get_inner(&CLASS)
    }

    fn data_type() -> &'static DataType {
        static DATA_TYPE: DataType =
            DataTypeBuilder::<CheckNote>::new(c"Expressir::Core::CheckNote").build();
        &DATA_TYPE
    }
}

fn check_note_id(ruby: &Ruby, note: &CheckNote) -> magnus::Value {
    ruby_str(ruby, &note.id)
}

fn check_note_severity(ruby: &Ruby, note: &CheckNote) -> magnus::Value {
    ruby_str(ruby, &note.severity)
}

fn check_note_schema(ruby: &Ruby, note: &CheckNote) -> magnus::Value {
    match note.schema.as_deref() {
        Some(schema) => ruby_str(ruby, schema),
        None => ruby.qnil().as_value(),
    }
}

fn check_note_message(ruby: &Ruby, note: &CheckNote) -> magnus::Value {
    ruby_str(ruby, &note.message)
}

/// The remark scanner (issue #20): each unit mirrors
/// `Expressir::Express::RemarkScanner::Remark` — position,
/// end_position, line, text, tag (nil when untagged), format.
fn scan_remarks(
    ruby: &Ruby,
    source: String,
    annotations: Option<bool>,
) -> Result<magnus::Value, Error> {
    let units = expressir::remark::scan_with(&source, annotations.unwrap_or(false));
    let array = ruby.ary_new_capa(units.len());
    for unit in units {
        array.push(RemarkUnit {
            position: unit.position as i64,
            end_position: unit.end_position as i64,
            line: unit.line as i64,
            text: unit.text,
            tag: unit.tag,
            format: unit.format.to_string(),
        })?;
    }
    Ok(array.as_value())
}

/// Removes `source_end_offset` from a wire before it is SERIALIZED for
/// a Ruby-side `from_hash` consumer: the model layer declares no such
/// attribute, and lutaml rejects unknown keys. Hydration itself no
/// longer needs this pass — `value_to_ruby` and the streaming hydrator
/// skip the key while building attrs (expressir#1003).
fn strip_end_offsets(value: &mut Wire) {
    match value {
        Wire::Object(map) => {
            map.remove("source_end_offset");
            for (_key, item) in map.iter_mut() {
                strip_end_offsets(item);
            }
        }
        Wire::Array(items) => {
            for item in items {
                strip_end_offsets(item);
            }
        }
        _ => {}
    }
}

/// Resolves `Expressir::Model::*` classes by their wire `_class` name,
/// caching each lookup (the class set is closed), and interns the wire
/// attribute keys as Symbols once per key (the key set is closed too —
/// `sym_new` is a Ruby symbol-table lookup per key on every node).
#[derive(Default)]
struct ClassCache {
    classes: HashMap<String, RClass>,
    symbols: HashMap<String, StaticSymbol>,
}

impl ClassCache {
    fn symbol(&mut self, ruby: &Ruby, key: &str) -> StaticSymbol {
        if let Some(symbol) = self.symbols.get(key) {
            return *symbol;
        }
        let symbol = ruby.sym_new(key);
        self.symbols.insert(key.to_string(), symbol);
        symbol
    }

    fn resolve(&mut self, ruby: &Ruby, name: &str) -> Result<RClass, Error> {
        if let Some(klass) = self.classes.get(name) {
            return Ok(*klass);
        }

        let short = name.strip_prefix("Expressir::Model::").ok_or_else(|| {
            Error::new(
                ruby.exception_runtime_error(),
                format!("expressir-core: unknown model class {name:?}"),
            )
        })?;
        let mut current = ruby
            .class_object()
            .const_get::<_, RModule>("Expressir")?
            .const_get::<_, RModule>("Model")?;
        let segments: Vec<&str> = short.split("::").collect();
        let last = segments.len() - 1;
        for (i, segment) in segments.iter().enumerate() {
            let value = current
                .const_get::<_, magnus::Value>(segment.to_string())
                .map_err(|e| {
                    Error::new(
                        ruby.exception_runtime_error(),
                        format!("expressir-core: unknown model class {name:?}: {e}"),
                    )
                })?;
            if i == last {
                let klass = RClass::from_value(value).ok_or_else(|| {
                    Error::new(
                        ruby.exception_runtime_error(),
                        format!("expressir-core: {name:?} is not a class"),
                    )
                })?;
                self.classes.insert(name.to_string(), klass);
                return Ok(klass);
            }
            current = RModule::from_value(value).ok_or_else(|| {
                Error::new(
                    ruby.exception_runtime_error(),
                    format!("expressir-core: {name:?} is not a module"),
                )
            })?;
        }
        unreachable!()
    }
}

/// Live handle to a running batch compile: the outcomes channel plus
/// the per-stream class cache and the wire values retained for
/// artifact assembly. `next` blocks until a worker delivers; workers
/// are Rust threads, so they progress while Ruby waits.
#[derive(DataTypeFunctions)]
struct BatchStream {
    rx: Receiver<BatchOutcome>,
    cache: Mutex<ClassCache>,
    wires: Mutex<Vec<(String, Wire)>>,
    /// Wire paths in job order — the artifact layout must be
    /// deterministic regardless of completion order.
    order: Mutex<Vec<String>>,
}

// SAFETY: BatchStream never crosses threads itself; Send is required by
// magnus to expose methods, and every access happens on the Ruby thread
// that owns the stream.
unsafe impl Send for BatchStream {}

unsafe impl TypedData for BatchStream {
    fn class(ruby: &Ruby) -> RClass {
        static CLASS: Lazy<RClass> = Lazy::new(|ruby| {
            let class = ruby
                .class_object()
                .const_get::<_, RModule>("Expressir")
                .and_then(|m| m.const_get::<_, RModule>("Core"))
                .and_then(|m| m.const_get::<_, RClass>("BatchStream"))
                .expect("Expressir::Core::BatchStream defined in init");
            class.undef_default_alloc_func();
            class
        });
        ruby.get_inner(&CLASS)
    }

    fn data_type() -> &'static DataType {
        static DATA_TYPE: DataType =
            DataTypeBuilder::<BatchStream>::new(c"Expressir::Core::BatchStream").build();
        &DATA_TYPE
    }
}

fn batch_start(ruby: &Ruby, jobs: RArray, workers: usize) -> Result<BatchStream, Error> {
    let mut parsed: Vec<(String, String)> = Vec::with_capacity(jobs.len());
    for index in 0..jobs.len() {
        let job = jobs.entry(index as isize)?;
        let pair = RArray::from_value(job).ok_or_else(|| {
            Error::new(
                ruby.exception_arg_error(),
                "jobs must be [read_path, wire_path] pairs",
            )
        })?;
        let read_path: String = pair.entry(0)?;
        let wire_path: String = pair.entry(1)?;
        parsed.push((read_path, wire_path));
    }
    let order = parsed.iter().map(|(_, wire)| wire.clone()).collect();
    let rx = batch::parse_batch(parsed, workers);
    Ok(BatchStream {
        rx,
        cache: Mutex::new(ClassCache::default()),
        wires: Mutex::new(Vec::new()),
        order: Mutex::new(order),
    })
}

/// Write the compiled-set artifact from this stream's retained wires:
/// `read_paths` maps wire_path → physical source for digesting.
fn batch_write_set(
    ruby: &Ruby,
    stream: &BatchStream,
    out_path: String,
    read_paths: RHash,
    expressir_version: String,
) -> Result<magnus::Value, Error> {
    let wires = stream.wires.lock().expect("wires").clone();
    let order = stream.order.lock().expect("order").clone();
    let position: HashMap<String, usize> =
        order.iter().enumerate().map(|(i, p)| (p.clone(), i)).collect();
    let mut wires = wires;
    wires.sort_by_key(|(wire_path, _)| position.get(wire_path).copied().unwrap_or(usize::MAX));

    let mut files = Vec::with_capacity(wires.len());
    for (wire_path, wire) in wires {
        let read_path: Option<String> = read_paths
            .fetch(ruby.str_new(&wire_path))
            .map_err(|e| Error::new(ruby.exception_arg_error(), e.to_string()))?;
        let source_sha = read_path
            .as_deref()
            .map(compiled_set_file_sha)
            .unwrap_or_default();
        let wire_json = serde_json::to_string(&wire).map_err(|e| {
            Error::new(
                ruby.exception_runtime_error(),
                format!("wire encode {wire_path}: {e}"),
            )
        })?;
        files.push(CompiledFile {
            wire_path,
            source_sha,
            wire_json,
        });
    }
    let set = CompiledSet::build(files, &expressir_version, &expressir::grammar_digest());
    set.write_to(&out_path).map_err(|e| {
        Error::new(
            ruby.exception_io_error(),
            format!("compiled set {out_path}: {e}"),
        )
    })?;
    Ok(ruby.str_new(&set.header.set_digest).as_value())
}

fn compiled_set_file_sha(path: &str) -> String {
    expressir::compiled_set::file_sha256(path)
}

/// `[wire_path, model, nil]` / `[wire_path, nil, message]`, or nil when
/// the queue has drained.
fn batch_next(ruby: &Ruby, stream: &BatchStream) -> Result<magnus::Value, Error> {
    let outcome = stream.rx.recv();
    let Ok(outcome) = outcome else {
        return Ok(ruby.qnil().as_value());
    };
    let BatchOutcome { path, result } = outcome;
    let triple = RArray::with_capacity(3);
    triple.push(ruby.str_new(&path))?;
    match result {
        Ok(wire) => {
            stream
                .wires
                .lock()
                .expect("wires")
                .push((path.clone(), wire.clone()));
            let mut cache = stream.cache.lock().expect("class cache");
            // `value_to_ruby` skips the attacher's source_end_offset
            // itself (expressir#1003), so the retained wire needs no copy.
            let model = value_to_ruby(ruby, &mut cache, &wire)?;
            triple.push(model)?;
            triple.push(ruby.qnil())?;
        }
        Err(message) => {
            triple.push(ruby.qnil())?;
            triple.push(ruby.str_new(&message))?;
        }
    }
    Ok(triple.as_value())
}

/// Reader over a compiled-set artifact: ordered, lazy — each `next`
/// hydrates one file's wire model through the shared class cache.
#[derive(DataTypeFunctions)]
struct SetReader {
    set: CompiledSet,
    index: Mutex<usize>,
    cache: Mutex<ClassCache>,
}

// SAFETY: only ever touched from the owning Ruby thread.
unsafe impl Send for SetReader {}

unsafe impl TypedData for SetReader {
    fn class(ruby: &Ruby) -> RClass {
        static CLASS: Lazy<RClass> = Lazy::new(|ruby| {
            let class = ruby
                .class_object()
                .const_get::<_, RModule>("Expressir")
                .and_then(|m| m.const_get::<_, RModule>("Core"))
                .and_then(|m| m.const_get::<_, RClass>("Set"))
                .expect("Expressir::Core::Set defined in init");
            class.undef_default_alloc_func();
            class
        });
        ruby.get_inner(&CLASS)
    }

    fn data_type() -> &'static DataType {
        static DATA_TYPE: DataType =
            DataTypeBuilder::<SetReader>::new(c"Expressir::Core::Set").build();
        &DATA_TYPE
    }
}

fn set_open(_ruby: &Ruby, path: String) -> Result<SetReader, Error> {
    let set = CompiledSet::read_from(&path).map_err(|e| {
        Error::new(
            _ruby.exception_runtime_error(),
            format!("compiled set {path}: {e}"),
        )
    })?;
    Ok(SetReader {
        set,
        index: Mutex::new(0),
        cache: Mutex::new(ClassCache::default()),
    })
}

fn set_digest(ruby: &Ruby, reader: &SetReader) -> Result<magnus::Value, Error> {
    Ok(ruby.str_new(&reader.set.header.set_digest).as_value())
}

fn set_count(_ruby: &Ruby, reader: &SetReader) -> usize {
    reader.set.files.len()
}

/// Every wire path in the artifact, in artifact order — no hydration.
fn set_wire_paths(_ruby: &Ruby, reader: &SetReader) -> Result<magnus::Value, Error> {
    let paths = RArray::with_capacity(reader.set.files.len());
    for file in &reader.set.files {
        paths.push(ruby_str(_ruby, &file.wire_path))?;
    }
    Ok(paths.as_value())
}

fn ruby_str(ruby: &Ruby, s: &str) -> magnus::Value {
    ruby.str_new(s).as_value()
}

/// `[wire_path, model]` for ONE file, addressed by wire path — the
/// lazy-access path (M2): callers hydrate only the schemas a render
/// touches instead of the whole set.
fn set_hydrate_one(ruby: &Ruby, reader: &SetReader, wire_path: String) -> Result<magnus::Value, Error> {
    let file = reader
        .set
        .files
        .iter()
        .find(|f| f.wire_path == wire_path)
        .ok_or_else(|| {
            Error::new(
                ruby.exception_runtime_error(),
                format!("wire path {wire_path} not in compiled set"),
            )
        })?;
    let mut cache = reader.cache.lock().expect("class cache");
    // The stored wire keeps the attacher's source_end_offset; the model
    // layer does not declare it (the streaming hydrator skips the key).
    let model = hydrate_wire_json(ruby, &mut cache, &file.wire_path, &file.wire_json)?;
    let pair = RArray::with_capacity(2);
    pair.push(ruby.str_new(&file.wire_path))?;
    pair.push(model)?;
    Ok(pair.as_value())
}

/// `[wire_path, model]` for the next file in artifact order, nil at
/// the end.
fn set_next(ruby: &Ruby, reader: &SetReader) -> Result<magnus::Value, Error> {
    let mut index = reader.index.lock().expect("index");
    if *index >= reader.set.files.len() {
        return Ok(ruby.qnil().as_value());
    }
    let file = &reader.set.files[*index];
    *index += 1;
    let mut cache = reader.cache.lock().expect("class cache");
    // The stored wire keeps the attacher's source_end_offset; the model
    // layer does not declare it (the streaming hydrator skips the key).
    let model = hydrate_wire_json(ruby, &mut cache, &file.wire_path, &file.wire_json)?;
    let pair = RArray::with_capacity(2);
    pair.push(ruby.str_new(&file.wire_path))?;
    pair.push(model)?;
    Ok(pair.as_value())
}

/// Whether the artifact still matches the given {wire_path => read_path}
/// sources; nil when a source is unreadable.
fn set_matches_sources(ruby: &Ruby, reader: &SetReader, read_paths: RHash) -> Result<magnus::Value, Error> {
    let lookup = |wire_path: &str| -> Option<String> {
        read_paths
            .fetch(ruby.str_new(wire_path))
            .ok()
            .and_then(|v| String::try_convert(v).ok())
    };
    match reader.set.matches_sources(&lookup) {
        Some(ok) => Ok(ok.into_value()),
        None => Ok(ruby.qnil().as_value()),
    }
}

/// Write a compiled set from Ruby-provided entries —
/// `[wire_path, source_sha, wire_json]` triples (the post-remark wire
/// of finalized models, so warm loads skip remark attachment).
fn set_write(
    ruby: &Ruby,
    out_path: String,
    entries: RArray,
    expressir_version: String,
) -> Result<magnus::Value, Error> {
    let mut files = Vec::with_capacity(entries.len());
    for index in 0..entries.len() {
        let triple = RArray::from_value(entries.entry(index as isize)?).ok_or_else(|| {
            Error::new(
                ruby.exception_arg_error(),
                "entries must be [wire_path, source_sha, wire_json] triples",
            )
        })?;
        let wire_path: String = triple.entry(0)?;
        let source_sha: String = triple.entry(1)?;
        let wire_json: String = triple.entry(2)?;
        files.push(CompiledFile {
            wire_path,
            source_sha,
            wire_json,
        });
    }
    let set = CompiledSet::build(files, &expressir_version, &expressir::grammar_digest());
    set.write_to(&out_path).map_err(|e| {
        Error::new(
            ruby.exception_io_error(),
            format!("compiled set {out_path}: {e}"),
        )
    })?;
    Ok(ruby.str_new(&set.header.set_digest).as_value())
}

/// Builds a Ruby value from a `Wire` tree. Shared by the parse lane
/// (the tree comes straight from the core) and `BatchStream`.
fn value_to_ruby(ruby: &Ruby, cache: &mut ClassCache, wire: &Wire) -> Result<magnus::Value, Error> {
    match wire {
        Wire::Null => Ok(ruby.qnil().as_value()),
        Wire::Bool(b) => Ok(b.into_value()),
        Wire::Number(n) => {
            if let Some(i) = n.as_i64() {
                Ok(ruby.integer_from_i64(i).into_value())
            } else {
                Ok(ruby.float_from_f64(n.as_f64().unwrap_or(0.0)).into_value())
            }
        }
        Wire::String(s) => Ok(ruby.str_new(s).as_value()),
        Wire::Array(items) => {
            let array = ruby.ary_new_capa(items.len());
            for item in items {
                array.push(value_to_ruby(ruby, cache, item)?)?;
            }
            Ok(array.as_value())
        }
        Wire::Object(map) => {
            // RemarkInfo wires carry no `_class` (the Ruby map does not
            // render one); their key set is closed, so recognize them
            // structurally and construct through the declared class.
            let is_remark_info = !map.contains_key("_class")
                && map.keys().all(|k| {
                    matches!(
                        k.as_str(),
                        "source_end_offset"
                            | "text"
                            | "format"
                            | "tag"
                            | "placement"
                            | "region"
                            | "source_offset"
                    )
                });
            let klass = if is_remark_info {
                cache.resolve(ruby, "Expressir::Model::RemarkInfo")?
            } else {
                let class_name = map.get("_class").and_then(Wire::as_str).ok_or_else(|| {
                    let mut keys: Vec<&str> = map
                        .keys()
                        .map(String::as_str)
                        .filter(|k| *k != "source_end_offset")
                        .collect();
                    keys.sort_unstable();
                    Error::new(
                        ruby.exception_runtime_error(),
                        format!(
                            "expressir-core: model node without _class (keys: {:?})",
                            keys
                        ),
                    )
                })?;
                cache.resolve(ruby, class_name)?
            };
            let attrs = ruby.hash_new_capa(map.len());
            let mut null_members: Vec<String> = Vec::new();
            for (key, item) in map {
                // The model layer declares no source_end_offset; the wire
                // carries it for the remark attacher only (expressir#1003).
                if key == "source_end_offset" {
                    continue;
                }
                if matches!(item, Wire::Null) {
                    // instantiate coerces nil collections to []; a null
                    // wire member means the source had no value (e.g. no
                    // parameter parentheses, expressir#558), so it goes
                    // through the setter afterwards, which keeps nil
                    null_members.push(key.clone());
                    continue;
                }
                let symbol = cache.symbol(ruby, key);
                attrs.aset(symbol, value_to_ruby(ruby, cache, item)?)?;
            }
            let instantiate = cache.symbol(ruby, "instantiate");
            let object = klass.funcall::<_, _, magnus::Value>(instantiate, (attrs,))?;
            if !null_members.is_empty() {
                let ivar_set = cache.symbol(ruby, "instance_variable_set");
                for key in &null_members {
                    // the compiled writers coerce nil collections to [];
                    // the raw ivar keeps the null (no parentheses in the
                    // source, expressir#558)
                    let ivar = format!("@{key}");
                    let nil = ruby.qnil().as_value();
                    let _: magnus::Value =
                        object.funcall(ivar_set, (ivar.as_str(), nil))?;
                }
            }
            Ok(object)
        }
    }
}

/// Hydrates one wire JSON text straight into Ruby objects (expressir#1003).
///
/// The compiled set stores each file's wire as JSON text. Decoding that
/// text into a `serde_json::Value` tree first allocated a tree per file
/// (key strings, maps, value enums) that `value_to_ruby` then walked;
/// the streaming visitor below builds the same Ruby objects directly
/// from the JSON events, with the same rules as `value_to_ruby`:
/// `source_end_offset` is skipped, RemarkInfo objects are recognized
/// structurally, and null members are restored through the raw ivar
/// after `instantiate`.
fn hydrate_wire_json(
    ruby: &Ruby,
    cache: &mut ClassCache,
    wire_path: &str,
    wire_json: &str,
) -> Result<magnus::Value, Error> {
    let mut ctx = HydrationCtx {
        ruby,
        cache,
        ruby_error: None,
    };
    let mut deserializer = serde_json::Deserializer::from_str(wire_json);
    let outcome = Hydrator { ctx: &mut ctx }.deserialize(&mut deserializer);
    let result = match outcome {
        Ok(value) => match deserializer.end() {
            Ok(()) => Ok(value),
            Err(error) => Err(wire_decode_error(ruby, wire_path, &error)),
        },
        Err(error) => Err(wire_decode_error(ruby, wire_path, &error)),
    };
    // A Ruby exception raised by `instantiate` (or the class lookup) is
    // the real failure: serde's error channel only carried a placeholder.
    if let Some(error) = ctx.ruby_error.take() {
        return Err(error);
    }
    result
}

fn wire_decode_error(ruby: &Ruby, wire_path: &str, error: &serde_json::Error) -> Error {
    Error::new(
        ruby.exception_runtime_error(),
        format!("{wire_path}: wire decode: {error}"),
    )
}

/// Shared state of one streaming hydration: the Ruby handle, the class
/// cache, and the original Ruby exception when one is raised mid-parse
/// (serde's error channel can only carry a message, not a Ruby
/// exception object).
struct HydrationCtx<'a> {
    ruby: &'a Ruby,
    cache: &'a mut ClassCache,
    ruby_error: Option<Error>,
}

impl HydrationCtx<'_> {
    fn ruby_result<E: de::Error, T>(&mut self, result: Result<T, Error>) -> Result<T, E> {
        match result {
            Ok(value) => Ok(value),
            Err(error) => {
                self.ruby_error = Some(error);
                Err(<E as de::Error>::custom("expressir-core: hydration interrupted"))
            }
        }
    }
}

/// Seeds a wire value: `magnus::Value` built directly from the JSON
/// events (the streaming counterpart of `value_to_ruby`).
struct Hydrator<'a, 'b> {
    ctx: &'b mut HydrationCtx<'a>,
}

impl<'de, 'a, 'b> DeserializeSeed<'de> for Hydrator<'a, 'b> {
    type Value = magnus::Value;

    fn deserialize<D>(self, deserializer: D) -> Result<Self::Value, D::Error>
    where
        D: Deserializer<'de>,
    {
        deserializer.deserialize_any(self)
    }
}

impl<'de, 'a, 'b> Visitor<'de> for Hydrator<'a, 'b> {
    type Value = magnus::Value;

    fn expecting(&self, formatter: &mut fmt::Formatter) -> fmt::Result {
        formatter.write_str("a compiled-set wire value")
    }

    fn visit_unit<E>(self) -> Result<Self::Value, E> {
        Ok(self.ctx.ruby.qnil().as_value())
    }

    fn visit_bool<E>(self, value: bool) -> Result<Self::Value, E> {
        Ok(value.into_value_with(self.ctx.ruby))
    }

    fn visit_i64<E>(self, value: i64) -> Result<Self::Value, E> {
        Ok(self.ctx.ruby.integer_from_i64(value).as_value())
    }

    fn visit_u64<E>(self, value: u64) -> Result<Self::Value, E> {
        match i64::try_from(value) {
            Ok(value) => Ok(self.ctx.ruby.integer_from_i64(value).as_value()),
            Err(_) => Ok(self.ctx.ruby.float_from_f64(value as f64).as_value()),
        }
    }

    fn visit_f64<E>(self, value: f64) -> Result<Self::Value, E> {
        Ok(self.ctx.ruby.float_from_f64(value).as_value())
    }

    fn visit_str<E>(self, value: &str) -> Result<Self::Value, E> {
        Ok(self.ctx.ruby.str_new(value).as_value())
    }

    fn visit_borrowed_str<E>(self, value: &'de str) -> Result<Self::Value, E> {
        Ok(self.ctx.ruby.str_new(value).as_value())
    }

    fn visit_string<E>(self, value: String) -> Result<Self::Value, E> {
        Ok(self.ctx.ruby.str_new(&value).as_value())
    }

    fn visit_seq<A>(self, mut seq: A) -> Result<Self::Value, A::Error>
    where
        A: SeqAccess<'de>,
    {
        let Hydrator { ctx } = self;
        let array = ctx.ruby.ary_new();
        loop {
            let Some(item) = seq.next_element_seed(Hydrator { ctx: &mut *ctx })? else {
                break;
            };
            let pushed = array.push(item);
            ctx.ruby_result::<A::Error, _>(pushed)?;
        }
        Ok(array.as_value())
    }

    fn visit_map<A>(self, mut map: A) -> Result<Self::Value, A::Error>
    where
        A: MapAccess<'de>,
    {
        let Hydrator { ctx } = self;
        let ruby = ctx.ruby;
        let mut attrs: Option<RHash> = None;
        let mut null_members: Vec<String> = Vec::new();
        let mut klass: Option<RClass> = None;
        let mut all_remark_keys = true;
        // Keys seen before the node's class resolved; only used to
        // build the malformed-node error message (a valid `_class` is
        // the first key, so this stays empty on the wire path).
        let mut class_keys: Vec<Cow<'de, str>> = Vec::new();

        while let Some(key) = map.next_key_seed(KeySeed)? {
            if key.as_ref() == "source_end_offset" {
                // Skipped without constructing anything (replaces the
                // whole-wire strip pass; expressir#1003).
                map.next_value::<IgnoredAny>()?;
                continue;
            }
            if key.as_ref() == "_class" && klass.is_none() {
                all_remark_keys = false;
                match map.next_value_seed(OptionalStringSeed)? {
                    Some(name) => {
                        let resolved = ctx.cache.resolve(ruby, name.as_ref());
                        let resolved = ctx.ruby_result::<A::Error, _>(resolved)?;
                        let value = ruby.str_new(name.as_ref()).as_value();
                        let symbol = ctx.cache.symbol(ruby, "_class");
                        let hash = attrs.get_or_insert_with(|| ruby.hash_new_capa(8));
                        let set = hash.aset(symbol, value);
                        ctx.ruby_result::<A::Error, _>(set)?;
                        klass = Some(resolved);
                    }
                    None => class_keys.push(key),
                }
                continue;
            }
            if !matches!(
                key.as_ref(),
                "text" | "format" | "tag" | "placement" | "region" | "source_offset"
            ) {
                all_remark_keys = false;
            }
            if klass.is_none() {
                class_keys.push(key.clone());
            }
            let value = map.next_value_seed(Hydrator { ctx: &mut *ctx })?;
            if value.is_nil() {
                // instantiate coerces nil collections to []; a null wire
                // member means the source had no value (expressir#558).
                null_members.push(key.into_owned());
                continue;
            }
            let symbol = ctx.cache.symbol(ruby, key.as_ref());
            let hash = attrs.get_or_insert_with(|| ruby.hash_new_capa(8));
            let set = hash.aset(symbol, value);
            ctx.ruby_result::<A::Error, _>(set)?;
        }

        let klass = match klass {
            Some(klass) => klass,
            None if all_remark_keys => {
                let resolved = ctx.cache.resolve(ruby, "Expressir::Model::RemarkInfo");
                ctx.ruby_result::<A::Error, _>(resolved)?
            }
            None => {
                let mut keys: Vec<&str> = class_keys.iter().map(|key| key.as_ref()).collect();
                keys.sort_unstable();
                return Err(<A::Error as de::Error>::custom(format!(
                    "expressir-core: model node without _class (keys: {:?})",
                    keys
                )));
            }
        };
        let attrs = attrs.unwrap_or_else(|| ruby.hash_new());
        let instantiate = ctx.cache.symbol(ruby, "instantiate");
        let instantiated = klass.funcall::<_, _, magnus::Value>(instantiate, (attrs,));
        let object = ctx.ruby_result::<A::Error, _>(instantiated)?;
        if !null_members.is_empty() {
            let ivar_set = ctx.cache.symbol(ruby, "instance_variable_set");
            for key in &null_members {
                // the compiled writers coerce nil collections to []; the
                // raw ivar keeps the null (no parentheses in the source,
                // expressir#558)
                let ivar = format!("@{key}");
                let nil = ruby.qnil().as_value();
                let set = object
                    .funcall::<_, _, magnus::Value>(ivar_set, (ivar.as_str(), nil));
                ctx.ruby_result::<A::Error, _>(set)?;
            }
        }
        Ok(object)
    }
}

/// Map-key seed: borrows unescaped keys straight from the wire text.
struct KeySeed;

impl<'de> DeserializeSeed<'de> for KeySeed {
    type Value = Cow<'de, str>;

    fn deserialize<D>(self, deserializer: D) -> Result<Self::Value, D::Error>
    where
        D: Deserializer<'de>,
    {
        deserializer.deserialize_str(KeyVisitor)
    }
}

struct KeyVisitor;

impl<'de> Visitor<'de> for KeyVisitor {
    type Value = Cow<'de, str>;

    fn expecting(&self, formatter: &mut fmt::Formatter) -> fmt::Result {
        formatter.write_str("a wire key")
    }

    fn visit_borrowed_str<E>(self, value: &'de str) -> Result<Self::Value, E> {
        Ok(Cow::Borrowed(value))
    }

    fn visit_str<E>(self, value: &str) -> Result<Self::Value, E> {
        Ok(Cow::Owned(value.to_string()))
    }

    fn visit_string<E>(self, value: String) -> Result<Self::Value, E> {
        Ok(Cow::Owned(value))
    }
}

/// Value seed for `_class`: the (borrowed) class name when the value is
/// a JSON string, `None` otherwise (the non-string value is drained,
/// matching `Wire::as_str()` returning `None`).
struct OptionalStringSeed;

impl<'de> DeserializeSeed<'de> for OptionalStringSeed {
    type Value = Option<Cow<'de, str>>;

    fn deserialize<D>(self, deserializer: D) -> Result<Self::Value, D::Error>
    where
        D: Deserializer<'de>,
    {
        deserializer.deserialize_any(OptionalStringVisitor)
    }
}

struct OptionalStringVisitor;

impl<'de> Visitor<'de> for OptionalStringVisitor {
    type Value = Option<Cow<'de, str>>;

    fn expecting(&self, formatter: &mut fmt::Formatter) -> fmt::Result {
        formatter.write_str("a wire value")
    }

    fn visit_borrowed_str<E>(self, value: &'de str) -> Result<Self::Value, E> {
        Ok(Some(Cow::Borrowed(value)))
    }

    fn visit_str<E>(self, value: &str) -> Result<Self::Value, E> {
        Ok(Some(Cow::Owned(value.to_string())))
    }

    fn visit_string<E>(self, value: String) -> Result<Self::Value, E> {
        Ok(Some(Cow::Owned(value)))
    }

    fn visit_unit<E>(self) -> Result<Self::Value, E> {
        Ok(None)
    }

    fn visit_bool<E>(self, _value: bool) -> Result<Self::Value, E> {
        Ok(None)
    }

    fn visit_i64<E>(self, _value: i64) -> Result<Self::Value, E> {
        Ok(None)
    }

    fn visit_u64<E>(self, _value: u64) -> Result<Self::Value, E> {
        Ok(None)
    }

    fn visit_f64<E>(self, _value: f64) -> Result<Self::Value, E> {
        Ok(None)
    }

    fn visit_seq<A>(self, mut seq: A) -> Result<Self::Value, A::Error>
    where
        A: SeqAccess<'de>,
    {
        while seq.next_element::<IgnoredAny>()?.is_some() {}
        Ok(None)
    }

    fn visit_map<A>(self, mut map: A) -> Result<Self::Value, A::Error>
    where
        A: MapAccess<'de>,
    {
        while map.next_entry::<IgnoredAny, IgnoredAny>()?.is_some() {}
        Ok(None)
    }
}

fn model_object(ruby: &Ruby, source: String, path: String) -> Result<magnus::Value, Error> {
    let tree = ParsedTree::parse(&source).map_err(|e| {
        Error::new(
            ruby.exception_runtime_error(),
            format!("expressir-core: parse error: {e:?}"),
        )
    })?;
    let wire = tree.to_model_json(&path).map_err(|e| parse_error(ruby, e))?;
    let mut cache = ClassCache::default();
    value_to_ruby(ruby, &mut cache, &wire)
}

/// `parse_to_model` with the remark attachment run in the core
/// (issue #20): the scanner + attacher produce the attached wire before
/// hydration, so the Ruby lane never runs RemarkAttacher.
fn model_object_attached(
    ruby: &Ruby,
    source: String,
    path: String,
    annotations: Option<bool>,
) -> Result<magnus::Value, Error> {
    let annotations = annotations.unwrap_or(false);
    let tree = ParsedTree::parse(&source).map_err(|e| {
        Error::new(
            ruby.exception_runtime_error(),
            format!("expressir-core: parse error: {e:?}"),
        )
    })?;
    let wire = tree.to_model_json(&path).map_err(|e| parse_error(ruby, e))?;
    attached_model(ruby, wire, &source, annotations)
}

/// Build the attached Ruby model from a model wire — the shared tail of
/// the attached-parse and incremental-attached lanes: remark attachment
/// runs in the core, then the wire hydrates straight into Ruby objects
/// through `value_to_ruby` (no JSON string round trip, no Ruby
/// `from_hash`).
fn attached_model(
    ruby: &Ruby,
    mut wire: Wire,
    source: &str,
    annotations: bool,
) -> Result<magnus::Value, Error> {
    expressir::attach::attach_tagged_remarks(&mut wire, source, annotations);
    expressir::attach::attach_untagged_remarks(&mut wire, source, annotations);
    let mut cache = ClassCache::default();
    value_to_ruby(ruby, &mut cache, &wire)
}

/// `format_model_hash(wire_json, no_remarks)`: the SourceFormatter
/// over a wire (issue #22). `wire_json` is the model-hash JSON of one
/// file; the rendered EXPRESS text comes back as a string.
fn format_model_hash(
    ruby: &Ruby,
    wire_json: String,
    no_remarks: bool,
    keep_untagged_remarks: bool,
) -> Result<String, Error> {
    let wire: Wire = serde_json::from_str(&wire_json)
        .map_err(|e| Error::new(ruby.exception_arg_error(), format!("wire: {e}")))?;
    Ok(expressir::formatter::format_with_keep(
        &wire,
        no_remarks,
        keep_untagged_remarks,
    ))
}

/// `scan_ascii(source, check_remarks)`: the ASCII scan (#643) —
/// the violation rows for one file's source, straight from the Rust
/// engine; the JSON array comes back as a ruby string for the bridge.
fn scan_ascii(ruby: &Ruby, source: String, check_remarks: bool) -> Result<String, Error> {
    expressir::wasm::scan_ascii_json(source, check_remarks).map_err(|e| {
        Error::new(
            ruby.exception_runtime_error(),
            format!("expressir-core: scan error: {e}"),
        )
    })
}

/// `coverage_model_hash(wire_json, skip_types_json)`: the
/// documentation-coverage engine (#644/#645) — per-schema entity rows
/// in walk order over an attached model-hash wire; the JSON report
/// comes back as a ruby string for the bridge.
fn coverage_model_hash(
    ruby: &Ruby,
    wire_json: String,
    skip_types_json: String,
) -> Result<String, Error> {
    expressir::coverage::coverage_model_json(&wire_json, &skip_types_json).map_err(|e| {
        Error::new(
            ruby.exception_runtime_error(),
            format!("expressir-core: coverage error: {e}"),
        )
    })
}

/// `uos_xml(population_json, schema_json, options_json)`: the clause 9
/// uos binding writer (#640) — byte-identical to the ruby
/// P28::Uos.emit over the same wires (the parity gate proves it).
fn uos_xml(
    ruby: &Ruby,
    population_json: String,
    schema_json: String,
    options_json: String,
) -> Result<String, Error> {
    expressir::p28::uos_xml_json(&population_json, &schema_json, &options_json).map_err(|e| {
        Error::new(
            ruby.exception_runtime_error(),
            format!("expressir-core: uos error: {e}"),
        )
    })
}

/// `xsd_xml(schema_json)`: the EXPRESS → XML Schema writer (#641) —
/// byte-identical to the ruby Expressir::Express::Xsd.format over the
/// same wire (the xsd parity gate proves it).
fn xsd_xml(ruby: &Ruby, schema_json: String) -> Result<String, Error> {
    expressir::xsd::xsd_xml_json(&schema_json).map_err(|e| {
        Error::new(
            ruby.exception_runtime_error(),
            format!("expressir-core: xsd error: {e}"),
        )
    })
}

/// `resolve_model_hash(wire_json)`: the reference-resolution pass
/// (expressir#635) — fills `base_path` on every reference node exactly
/// like the Ruby ResolveReferencesModelVisitor. `wire_json` is the
/// model-hash JSON of one file; the resolved wire comes back as a
/// string for `from_hash` rehydration.
fn resolve_model_hash(ruby: &Ruby, wire_json: String) -> Result<String, Error> {
    let mut wire: Wire = serde_json::from_str(&wire_json)
        .map_err(|e| Error::new(ruby.exception_arg_error(), format!("wire: {e}")))?;
    expressir::checker::resolve_references(&mut wire);
    serde_json::to_string(&wire).map_err(|e| {
        Error::new(
            ruby.exception_runtime_error(),
            format!("expressir-core: serialize error: {e}"),
        )
    })
}

/// `check_model_hash(wire_json, dialect)`: the semantic checks over a
/// wire (issue #21). `wire_json` is the model-hash JSON of one file;
/// findings come back as `Expressir::Core::CheckNote` value objects
/// (id/severity/schema/message) in the checker's canonical order.
fn check_model_hash(ruby: &Ruby, wire_json: String, dialect: Option<String>) -> Result<magnus::Value, Error> {
    let mut wire: Wire = serde_json::from_str(&wire_json)
        .map_err(|e| Error::new(ruby.exception_arg_error(), format!("wire: {e}")))?;
    let notes = expressir::checker::check(&mut wire, dialect.as_deref());
    let array = ruby.ary_new_capa(notes.len());
    for note in notes {
        array.push(CheckNote {
            id: note.id,
            severity: note.severity.to_string(),
            schema: note.schema,
            message: note.message,
        })?;
    }
    Ok(array.as_value())
}

/// `parse_to_model_attached_with_wire(source, path)`: the attached
/// model AND the attached wire JSON it came from. The wire lets the
/// Ruby tier keep a lossless handle for the Rust formatter (issue
/// #22) — a `to_hash` round trip would drop empty collections.
fn parse_to_model_attached_with_wire(
    ruby: &Ruby,
    source: String,
    path: String,
    annotations: Option<bool>,
) -> Result<magnus::Value, Error> {
    let annotations = annotations.unwrap_or(false);
    let tree = ParsedTree::parse(&source).map_err(|e| {
        Error::new(
            ruby.exception_runtime_error(),
            format!("expressir-core: parse error: {e:?}"),
        )
    })?;
    let mut wire = tree.to_model_json(&path).map_err(|e| parse_error(ruby, e))?;
    expressir::attach::attach_tagged_remarks(&mut wire, &source, annotations);
    expressir::attach::attach_untagged_remarks(&mut wire, &source, annotations);
    let mut cache = ClassCache::default();
    let model = value_to_ruby(ruby, &mut cache, &wire)?;
    let wire_json = serde_json::to_string(&wire).map_err(|e| {
        Error::new(
            ruby.exception_runtime_error(),
            format!("wire encode {path}: {e}"),
        )
    })?;
    let pair = RArray::with_capacity(2);
    pair.push(model)?;
    pair.push(ruby.str_new(&wire_json))?;
    Ok(pair.as_value())
}

/// `parse_to_model_attached_hash(source, path)`: the attached wire
/// JSON only — the remark attachment runs in the core over the wire
/// and the result serializes straight out, skipping the magnus object
/// construction. The from_file fast lane: the Ruby tier hydrates via
/// `ExpFile.from_hash` (which measures linear on the real corpus
/// wires) and keeps this string as `core_wire`.
fn parse_to_model_attached_hash(
    ruby: &Ruby,
    source: String,
    path: String,
    annotations: Option<bool>,
) -> Result<String, Error> {
    attached_wire_json(ruby, source, path, annotations, false)
}

/// `parse_to_model_resolved_hash(source, path)`: the attached wire
/// with `base_path` filled on every reference by the core's
/// resolution pass (`resolve_references`, expressir#635) BEFORE
/// serialization. The Ruby ResolveReferencesModelVisitor never runs on
/// this lane, and the 256KB delegation cap does not apply: that cap
/// priced the old lane's Ruby `to_hash` round trip, while the
/// resolver here reads the wire the lane already holds.
fn parse_to_model_resolved_hash(
    ruby: &Ruby,
    source: String,
    path: String,
    annotations: Option<bool>,
) -> Result<String, Error> {
    attached_wire_json(ruby, source, path, annotations, true)
}

fn attached_wire_json(
    ruby: &Ruby,
    source: String,
    path: String,
    annotations: Option<bool>,
    resolve: bool,
) -> Result<String, Error> {
    let annotations = annotations.unwrap_or(false);
    // The parse arena (hundreds of MB on corpus wires) must drop
    // BEFORE serialization — holding it across the return inflates
    // every later Ruby-side allocation's GC cost.
    let mut wire = {
        let tree = ParsedTree::parse(&source).map_err(|e| {
            Error::new(
                ruby.exception_runtime_error(),
                format!("expressir-core: parse error: {e:?}"),
            )
        })?;
        tree.to_model_json(&path).map_err(|e| parse_error(ruby, e))?
    };
    finish_wire(&mut wire, &source, annotations, resolve);
    serde_json::to_string(&wire).map_err(|e| {
        Error::new(
            ruby.exception_runtime_error(),
            format!("wire encode {path}: {e}"),
        )
    })
}

/// The wire's post-parse passes, shared by the full-parse and the
/// incremental-session lanes: remark attachment, the #712 source-slice
/// extension, the optional core reference resolution (#635) and the
/// end-offset strip.
fn finish_wire(wire: &mut Wire, source: &str, annotations: bool, resolve: bool) {
    expressir::attach::attach_tagged_remarks(wire, source, annotations);
    expressir::attach::attach_untagged_remarks(wire, source, annotations);
    extend_source_slices_in_wire(wire, source);
    if resolve {
        expressir::checker::resolve_references(wire);
    }
    strip_end_offsets(wire);
}

/// `Expressir::Core::IncrementalSession` — the edit-driven re-parse
/// session of expressir-rs (#254): `new(source, path, annotations)`
/// parses and keeps the engine's memo cache; `apply_edit(offset,
/// old_length, new_length, new_source)` re-parses the edited text and
/// returns the same attached + resolved wire JSON
/// `parse_to_model_resolved_hash` emits for a full parse of that text;
/// `wire` returns the current tree's wire.
///
/// A failed edit raises and leaves the session without a tree (the next
/// edit runs a full parse), so an editor can keep editing through
/// syntax errors.
#[derive(DataTypeFunctions)]
struct IncrementalSession {
    inner: Mutex<EngineIncrementalSession>,
    path: String,
    annotations: bool,
}

// SAFETY: only ever touched from the owning Ruby thread.
unsafe impl Send for IncrementalSession {}

unsafe impl TypedData for IncrementalSession {
    fn class(ruby: &Ruby) -> RClass {
        static CLASS: Lazy<RClass> = Lazy::new(|ruby| {
            let class = ruby
                .class_object()
                .const_get::<_, RModule>("Expressir")
                .and_then(|m| m.const_get::<_, RModule>("Core"))
                .and_then(|m| m.const_get::<_, RClass>("IncrementalSession"))
                .expect("Expressir::Core::IncrementalSession defined in init");
            class.undef_default_alloc_func();
            class
        });
        ruby.get_inner(&CLASS)
    }

    fn data_type() -> &'static DataType {
        static DATA_TYPE: DataType =
            DataTypeBuilder::<IncrementalSession>::new(c"Expressir::Core::IncrementalSession")
                .build();
        &DATA_TYPE
    }
}

fn incremental_parse_error(ruby: &Ruby, e: &parsanol::portable::ParseError, source: &str) -> Error {
    Error::new(
        ruby.exception_runtime_error(),
        format!("expressir-core: parse error: {}", e.format_with_position(source)),
    )
}

fn incremental_new(
    ruby: &Ruby,
    source: String,
    path: Option<String>,
    annotations: Option<bool>,
) -> Result<IncrementalSession, Error> {
    let inner = EngineIncrementalSession::new(&source)
        .map_err(|e| incremental_parse_error(ruby, &e, &source))?;
    Ok(IncrementalSession {
        inner: Mutex::new(inner),
        path: path.unwrap_or_else(|| "(from string)".to_string()),
        annotations: annotations.unwrap_or(false),
    })
}

fn incremental_wire(ruby: &Ruby, session: &IncrementalSession) -> Result<String, Error> {
    let inner = session.inner.lock().expect("incremental session lock");
    let mut wire = inner
        .to_model_json(&session.path)
        .map_err(|e| parse_error(ruby, e))?;
    finish_wire(&mut wire, inner.source(), session.annotations, true);
    serde_json::to_string(&wire).map_err(|e| {
        Error::new(
            ruby.exception_runtime_error(),
            format!("wire encode {}: {e}", session.path),
        )
    })
}

fn incremental_apply_edit(
    ruby: &Ruby,
    session: &IncrementalSession,
    offset: usize,
    old_length: usize,
    new_length: usize,
    new_source: String,
) -> Result<String, Error> {
    let mut inner = session.inner.lock().expect("incremental session lock");
    inner
        .apply_edit(offset, old_length, new_length, &new_source)
        .map_err(|e| incremental_parse_error(ruby, &e, &new_source))?;
    let mut wire = inner
        .to_model_json(&session.path)
        .map_err(|e| parse_error(ruby, e))?;
    finish_wire(&mut wire, &new_source, session.annotations, true);
    serde_json::to_string(&wire).map_err(|e| {
        Error::new(
            ruby.exception_runtime_error(),
            format!("wire encode {}: {e}", session.path),
        )
    })
}

/// `attached`: the session's current tree hydrated straight into the
/// Ruby model — the same attached object `parse_to_model_attached`
/// builds for the session's source, with no wire JSON string and no
/// Ruby `from_hash` (expressir#1030). A session seeded with a full
/// parse (cold open or post-fallback) hydrates its model through this
/// entry, leaving the tree warm for the edits that follow.
fn incremental_attached(
    ruby: &Ruby,
    session: &IncrementalSession,
) -> Result<magnus::Value, Error> {
    let (source, wire) = {
        let inner = session.inner.lock().expect("incremental session lock");
        let wire = inner
            .to_model_json(&session.path)
            .map_err(|e| parse_error(ruby, e))?;
        (inner.source().to_string(), wire)
    };
    attached_model(ruby, wire, &source, session.annotations)
}

/// `apply_edit_attached(offset, old_length, new_length, new_source)`:
/// `apply_edit` returning the edited tree's hydrated Ruby model instead
/// of the wire JSON (expressir#1030). The result has the same object
/// shape as `parse_to_model_attached` on `new_source`; the Ruby
/// post-parse passes (parents, reference resolution, source-slice
/// extension, header remarks) run on it exactly as after a full parse.
fn incremental_apply_edit_attached(
    ruby: &Ruby,
    session: &IncrementalSession,
    offset: usize,
    old_length: usize,
    new_length: usize,
    new_source: String,
) -> Result<magnus::Value, Error> {
    let wire = {
        let mut inner = session.inner.lock().expect("incremental session lock");
        inner
            .apply_edit(offset, old_length, new_length, &new_source)
            .map_err(|e| incremental_parse_error(ruby, &e, &new_source))?;
        inner
            .to_model_json(&session.path)
            .map_err(|e| parse_error(ruby, e))?
    };
    attached_model(ruby, wire, &new_source, session.annotations)
}

/// Whether the session holds a tree: false after a failed edit (a syntax
/// error), until the next edit re-parses the full text.
fn incremental_has_tree(_ruby: &Ruby, session: &IncrementalSession) -> bool {
    session
        .inner
        .lock()
        .expect("incremental session lock")
        .has_tree()
}

/// The #712 remark-aware slice extension, ported from
/// `RemarkAttacher.extend_source_slices`: per wire node carrying
/// `source_offset`/`source_length`, each attached untagged remark
/// starting after the node's offset extends the slice to its line's
/// end (the remark may trail the node's closing keyword). The wire's
/// `untagged_remarks` entries carry their `source_offset` from the
/// attach, so the walk is self-contained. Idempotent.
fn extend_source_slices_in_wire(wire: &mut Wire, source: &str) {
    fn walk(obj: &mut Wire, source: &str) {
        match obj {
            Wire::Array(items) => items.iter_mut().for_each(|v| walk(v, source)),
            Wire::Object(map) => {
                for (_, v) in map.iter_mut() {
                    walk(v, source);
                }
                let Some(offset) = map.get("source_offset").and_then(Wire::as_u64).map(|v| v as usize)
                else {
                    return;
                };
                let Some(length) = map.get("source_length").and_then(Wire::as_u64).map(|v| v as usize)
                else {
                    return;
                };
                let mut ends = vec![offset + length];
                if let Some(remarks) = map.get("untagged_remarks").and_then(Wire::as_array) {
                    for remark in remarks {
                        let Some(remark_offset) =
                            remark.get("source_offset").and_then(Wire::as_u64).map(|v| v as usize)
                        else {
                            continue;
                        };
                        if remark_offset > offset {
                            let newline = source[remark_offset..]
                                .find('\n')
                                .map(|i| remark_offset + i + 1)
                                .unwrap_or(source.len());
                            ends.push(newline);
                        }
                    }
                }
                let end = *ends.iter().max().expect("ends non-empty");
                if end <= offset + length {
                    return;
                }
                let new_length = end - offset;
                map.insert("source_length".into(), Wire::from(new_length as u64));
                // Re-slice only on char boundaries; the offsets are byte
                // offsets and the rare mid-char edge keeps the previous
                // slice rather than producing invalid UTF-8 (the Ruby
                // byteslice path force-encodes instead).
                if let Some(slice) = source.get(offset..end) {
                    map.insert("source".into(), Wire::String(slice.to_string()));
                }
            }
            _ => {}
        }
    }
    walk(wire, source);
}

// The LSP engines (expressir#646): document text in, the engine's
// JSON rows out — the same faces the rs LSP gates differential-pin.
fn lsp_symbols(ruby: &Ruby, source: String) -> Result<String, Error> {
    expressir::lsp::symbols_json(&source)
        .map_err(|e| Error::new(ruby.exception_runtime_error(), e))
}

fn lsp_inventory(ruby: &Ruby, source: String) -> Result<String, Error> {
    expressir::lsp::inventory_json(&source)
        .map_err(|e| Error::new(ruby.exception_runtime_error(), e))
}

fn lsp_rename_edits(ruby: &Ruby, source: String, path: String) -> Result<String, Error> {
    expressir::lsp::rename_edits_json(&source, &path)
        .map_err(|e| Error::new(ruby.exception_runtime_error(), e))
}

#[magnus::init]
fn init(ruby: &Ruby) -> Result<(), Error> {
    // Rust state is limited to immutable OnceLock/DataType caches and
    // per-instance state on Ruby-owned objects; allow worker Ractors to call
    // the extension.
    unsafe {
        rb_ext_ractor_safe(true);
        rb_set_end_proc(Some(shutdown_parsanol_worker), 0);
    }
    let module = ruby.define_module("Expressir")?.define_module("Core")?;
    module.define_singleton_method("parse_to_model_hash", function!(model_json, 2))?;
    module.define_singleton_method("check_model_hash", function!(check_model_hash, 2))?;
    module.define_singleton_method("format_model_hash", function!(format_model_hash, 3))?;
    module.define_singleton_method("resolve_model_hash", function!(resolve_model_hash, 1))?;
    module.define_singleton_method("scan_ascii", function!(scan_ascii, 2))?;
    module.define_singleton_method("coverage_model_hash", function!(coverage_model_hash, 2))?;
    module.define_singleton_method("uos_xml", function!(uos_xml, 3))?;
    module.define_singleton_method("xsd_xml", function!(xsd_xml, 1))?;
    module.define_singleton_method("parse_to_model", function!(model_object, 2))?;
    module.define_singleton_method("parse_to_model_attached", function!(model_object_attached, 3))?;
    module.define_singleton_method(
        "parse_to_model_attached_with_wire",
        function!(parse_to_model_attached_with_wire, 3),
    )?;
    module.define_singleton_method(
        "parse_to_model_attached_hash",
        function!(parse_to_model_attached_hash, 3),
    )?;
    module.define_singleton_method(
        "parse_to_model_resolved_hash",
        function!(parse_to_model_resolved_hash, 3),
    )?;
    module.define_singleton_method("scan_remarks", function!(scan_remarks, 2))?;
    module.define_singleton_method("lsp_symbols", function!(lsp_symbols, 1))?;
    module.define_singleton_method("lsp_inventory", function!(lsp_inventory, 1))?;
    module.define_singleton_method("lsp_rename_edits", function!(lsp_rename_edits, 2))?;
    module.define_singleton_method("write_set", function!(set_write, 3))?;
    module.define_singleton_method("concat_schema", function!(concat_schema, 2))?;
    module.define_singleton_method("parse_population_recovering", function!(parse_population_recovering, 1))?;
    module.define_singleton_method("xref", function!(xref, 2))?;
    module.define_singleton_method("flatten_schema", function!(flatten_schema, 3))?;
    let batch_class = module.define_class("BatchStream", ruby.class_object())?;
    batch_class.define_singleton_method("start", function!(batch_start, 2))?;
    batch_class.define_method("next", method!(batch_next, 0))?;
    batch_class.define_method(
        "write_set",
        method!(batch_write_set, 3),
    )?;
    let set_class = module.define_class("Set", ruby.class_object())?;
    set_class.define_singleton_method("open", function!(set_open, 1))?;
    set_class.define_method("digest", method!(set_digest, 0))?;
    set_class.define_method("count", method!(set_count, 0))?;
    set_class.define_method("next", method!(set_next, 0))?;
    set_class.define_method("wire_paths", method!(set_wire_paths, 0))?;
    set_class.define_method("hydrate_one", method!(set_hydrate_one, 1))?;
    set_class.define_method("matches_sources", method!(set_matches_sources, 1))?;
    let incremental_class = module.define_class("IncrementalSession", ruby.class_object())?;
    incremental_class.define_singleton_method("new", function!(incremental_new, 3))?;
    incremental_class.define_method("wire", method!(incremental_wire, 0))?;
    incremental_class.define_method("apply_edit", method!(incremental_apply_edit, 4))?;
    incremental_class.define_method("attached", method!(incremental_attached, 0))?;
    incremental_class.define_method(
        "apply_edit_attached",
        method!(incremental_apply_edit_attached, 4),
    )?;
    incremental_class.define_method("has_tree?", method!(incremental_has_tree, 0))?;
    let remark_unit_class = module.define_class("RemarkUnit", ruby.class_object())?;
    remark_unit_class.define_method("position", method!(remark_unit_position, 0))?;
    remark_unit_class.define_method("end_position", method!(remark_unit_end_position, 0))?;
    remark_unit_class.define_method("line", method!(remark_unit_line, 0))?;
    remark_unit_class.define_method("text", method!(remark_unit_text, 0))?;
    remark_unit_class.define_method("tag", method!(remark_unit_tag, 0))?;
    remark_unit_class.define_method("format", method!(remark_unit_format, 0))?;
    let check_note_class = module.define_class("CheckNote", ruby.class_object())?;
    check_note_class.define_method("id", method!(check_note_id, 0))?;
    check_note_class.define_method("severity", method!(check_note_severity, 0))?;
    check_note_class.define_method("schema", method!(check_note_schema, 0))?;
    check_note_class.define_method("message", method!(check_note_message, 0))?;
    Ok(())
}

/// The concatenated artifact over a hydrated repository wire (#636):
/// `wire_json` is the repository wire, `root_id` the schema to expand.
/// Returns `[ids, artifact]` — the closure ids and the artifact text
/// (the sections embed the files the wire names).
fn concat_schema(ruby: &Ruby, wire_json: String, root_id: String) -> Result<RArray, Error> {
    let wire: serde_json::Value =
        serde_json::from_str(&wire_json).map_err(|e| {
            Error::new(ruby.exception_runtime_error(), format!("wire json: {e}"))
        })?;
    let sections = expressir::expand::closure(&root_id, &wire);
    let artifact = expressir::expand::write(&sections).map_err(|e| {
        Error::new(ruby.exception_runtime_error(), format!("concat: {e}"))
    })?;
    let ids = ruby.ary_new_capa(sections.len());
    for section in &sections {
        ids.push(ruby.str_new(&section.id));
    }
    let out = ruby.ary_new_capa(2);
    out.push(ids);
    out.push(ruby.str_new(&artifact));
    Ok(out)
}

/// The SHTOLO longform over a hydrated repository (#636): the full
/// stage order runs in Rust over the repository's flat wire. Returns
/// the longform schema wire JSON string.
fn flatten_schema(
    ruby: &Ruby,
    wire_json: String,
    root_id: String,
    longform_name: String,
) -> Result<String, Error> {
    let wire: serde_json::Value = serde_json::from_str(&wire_json).map_err(|e| {
        Error::new(ruby.exception_runtime_error(), format!("wire json: {e}"))
    })?;
    let longform = expressir::expand::shtolo_flatten(&root_id, &wire, &longform_name);
    serde_json::to_string(&longform).map_err(|e| {
        Error::new(ruby.exception_runtime_error(), format!("serialize: {e}"))
    })
}

/// The P21 recovery envelope over raw exchange-structure text (#627):
/// the population on well-formed input, the failure forensics on
/// malformed input. Returns the envelope as JSON.
fn parse_population_recovering(
    ruby: &Ruby,
    source: String,
) -> Result<String, Error> {
    let recovered = expressir::population::parse_population_recovering(&source)
        .map_err(|e| Error::new(ruby.exception_runtime_error(), format!("p21 recovery: {e}")))?;
    serde_json::to_string(&recovered).map_err(|e| {
        Error::new(ruby.exception_runtime_error(), format!("serialize: {e}"))
    })
}

/// The eengine-style per-instance cross-reference report (eengine
/// `--xref` parity): the report text over an EXPRESS schema and a
/// Part 21 population.
fn xref(
    ruby: &Ruby,
    schema_source: String,
    population_source: String,
) -> Result<String, Error> {
    expressir::xref::xref(&schema_source, &population_source).map_err(|e| {
        Error::new(ruby.exception_runtime_error(), format!("xref: {e}"))
    })
}
