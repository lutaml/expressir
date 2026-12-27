//! Portable core module for Parsanol
//!
//! This module contains the pure Rust parsing implementation that can be
//! compiled to both native Ruby extensions and WASM for Opal.
//!
//! # Module Organization
//!
//! The module is organized into the following areas:
//!
//! ## Core Types
//! - [`AstArena`] - Arena allocator for AST nodes
//! - [`AstNode`] - AST node type (16 bytes, Copy)
//! - [`Grammar`] - PEG grammar definition
//! - [`PortableParser`] - Main parser type
//! - [`ParseContext`] - Mutable parsing context
//!
//! ## Parser DSL
//! - [`parser_dsl`] - Parser combinator DSL
//!
//! ## Caching
//! - [`DenseCache`] - Dense packrat cache
//! - [`CacheEntry`] - Cache entry type
//!
//! ## Error Handling
//! - [`error`] - Rich error reporting
//!
//! ## Transforms
//! - [`transform`] - AST transformation utilities
//!
//! ## Infix Parsing
//! - [`infix`] - Infix expression parsing with precedence
//!
//! ## Incremental Parsing
//! - [`incremental`] - Incremental parsing support
//!
//! ## Streaming Parsing
//! - [`streaming`] - Streaming parser for large inputs
//!
//! ## Source Location
//! - [`source_location`] - Line/column tracking
//!
//! ## Visitor Pattern
//! - [`visitor`] - AST visitor utilities

// ============================================================================
// Module Declarations
// ============================================================================

pub mod arena;
pub mod ast;
pub mod backend;
pub mod bytecode;
pub mod cache;
pub mod capture_state;
pub mod char_class;
pub mod custom;
pub mod debug;
pub mod diagnostic;
pub mod dynamic;
pub mod error;
pub mod events;
pub mod grammar;
pub mod grammar_analysis;
pub mod incremental;
pub mod infix;
pub mod parser;
pub mod parser_analysis;
pub mod parser_dsl;
pub mod parslet_transform;
pub mod plugin;
pub mod prepared;
pub(crate) mod probe_regex;
pub(crate) mod read_marks;
pub mod regex_cache;
pub mod scan;
pub mod source_location;
pub mod source_map;
pub mod spine;
pub mod streaming;
pub mod streaming_builder;
pub mod string_shape;
pub mod token_cert;
pub mod token_fastpath;
pub mod token_leaf;
pub mod transform;
pub mod visitor;

// Parallel parsing (always available, uses rayon when feature is enabled)
pub mod parallel;

// ============================================================================
// Core Types
// ============================================================================

pub use arena::AstArena;
pub use ast::{AstNode, ParseError, ParseResult};
pub use diagnostic::{codes as diagnostic_codes, ParseDiagnostic};
pub use grammar::{Atom, AtomTypeCounter, AtomVisitor, Grammar};
pub use parser::{
    shutdown_parser_worker, DiagnosticsPolicy, ParseContext, ParserCompatibility, ParserConfig,
    PortableParser, StackDispatch,
};

// ============================================================================
// Error Handling
// ============================================================================

pub use error::{ErrorSeverity, RichError};

// ============================================================================
// Caching
// ============================================================================

pub use cache::{CacheEntry, DenseCache};

// ============================================================================
// Backend Abstraction
// ============================================================================

pub use backend::{
    Backend, BackendCharacteristics, BytecodeBackend, DynBackend, PackratBackend, ParsingBackend,
};

// ============================================================================
// Character Classes
// ============================================================================

pub use char_class::{utf8_char_len, CharClassTables, CharacterPattern, CHAR_CLASSES};

// ============================================================================
// Capture State
// ============================================================================

pub use capture_state::{
    current_capture, current_captures, set_current_captures, CaptureGuard, CaptureSnapshot,
    CaptureState, CaptureValue, MAX_SCOPE_DEPTH,
};

// ============================================================================
// Dynamic Callbacks
// ============================================================================

pub use dynamic::{
    clear_dynamic_callbacks, dynamic_callback_count, get_dynamic_callback_description,
    has_dynamic_callback, invoke_dynamic_callback, register_dynamic_callback,
    register_dynamic_callback_with_id, unregister_dynamic_callback, CaptureSwitchCallback,
    ConstCallback, DynamicCallback, DynamicContext,
};

// ============================================================================
// Regex Cache
// ============================================================================

pub use regex_cache::{get_or_compile as get_regex, stats as regex_stats, CacheStats};

// ============================================================================
// FFI Utilities (re-exported from crate::ffi)
// ============================================================================

pub use crate::ffi::{
    flatten_ast, flatten_ast_to_u64, parse_and_transform_flat, parse_to_flat, TAG_ARRAY_END,
    TAG_ARRAY_START, TAG_BOOL, TAG_FLOAT, TAG_HASH_END, TAG_HASH_KEY, TAG_HASH_START,
    TAG_INLINE_STRING, TAG_INT, TAG_NIL, TAG_STRING,
};

// ============================================================================
// Grammar Analysis
// ============================================================================

pub use grammar_analysis::{GrammarAnalyzer, GrammarWarning, WarningKind};

// ============================================================================
// Transforms
// ============================================================================

pub use transform::{DirectTransform, TransformError, Value};

// ============================================================================
// Incremental Parsing
// ============================================================================

pub use incremental::{
    DirtyRegion, DirtyRegionTracker, Edit, IncrementalParser, IncrementalResult,
};

// ============================================================================
// Streaming Parsing
// ============================================================================

pub use streaming::{ChunkConfig, ChunkSource, StreamingError, StreamingParser, StreamingResult};

pub use streaming_builder::{
    walk_ast, BuildError, BuildResult, BuilderNodeCounter, BuilderStringCollector, DebugBuilder,
    DepthTracker, StreamingBuilder,
};

// ============================================================================
// Source Location
// ============================================================================

pub use source_location::{
    get_line_at_offset, offset_to_line_col, SourceContext, SourcePosition, SourceSpan,
};

// ============================================================================
// Visitor Pattern
// ============================================================================

pub use visitor::{walk, DefaultVisitor, DepthAnalyzer, NodeCounter, StringCollector, Visitor};

// ============================================================================
// Source Map
// ============================================================================

pub use source_map::{SourceMapBuilder, SourceMapCollection, SourceMapped};

// ============================================================================
// Parslet Transform
// ============================================================================

pub use parslet_transform::to_parslet_compatible;

// ============================================================================
// Parallel Parsing
// ============================================================================

pub use parallel::{parse_batch_parallel, parse_batch_parallel_owned, ParallelConfig};

// ============================================================================
// Plugin Architecture
// ============================================================================

pub use plugin::{
    clear_plugins, get_plugin_info, has_plugin, list_plugins, plugin_count, register_plugin,
    unregister_plugin, AtomRegistry, ParsanolPlugin, PluginInfo, PluginRegistry, TransformRegistry,
};

// ============================================================================
// Bytecode VM Backend
// ============================================================================

pub use bytecode::{
    compiler::{compile as compile_bytecode, CompileError, Compiler},
    instruction::{CaptureKind, Instruction, Opcode},
    program::{CharSet, Program},
    vm::{parse_with_vm, BytecodeVM, VMConfig, VMResult},
};
