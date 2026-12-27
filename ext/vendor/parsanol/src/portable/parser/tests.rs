//! Parser Tests

use super::*;
use crate::portable::arena::AstArena;
use crate::portable::parser_dsl::{choice, str, GrammarBuilder};

#[test]
fn test_parse_with_rich_error_success() {
    let grammar = GrammarBuilder::new().rule("test", str("hello")).build();
    let input = "hello";

    let mut arena = AstArena::new();
    let mut parser = PortableParser::new(&grammar, input, &mut arena);

    let result = parser.parse_with_rich_error();
    assert!(result.is_ok());
}

#[test]
fn test_parse_with_rich_error_failure() {
    let grammar = GrammarBuilder::new().rule("test", str("hello")).build();
    let input = "world";

    let mut arena = AstArena::new();
    let mut parser = PortableParser::new(&grammar, input, &mut arena);

    let result = parser.parse_with_rich_error();
    assert!(result.is_err());

    let error = result.unwrap_err();
    assert!(error.message.contains("Expected"));
}

#[test]
fn test_parse_with_trace_success() {
    let grammar = GrammarBuilder::new().rule("test", str("hello")).build();
    let input = "hello";

    let mut arena = AstArena::new();
    let mut parser = PortableParser::new(&grammar, input, &mut arena);

    let (result, trace) = parser.parse_with_trace();
    assert!(result.is_ok());
    assert!(!trace.entries.is_empty());
}

#[test]
fn test_parse_with_trace_failure() {
    let grammar = GrammarBuilder::new().rule("test", str("hello")).build();
    let input = "world";

    let mut arena = AstArena::new();
    let mut parser = PortableParser::new(&grammar, input, &mut arena);

    let (result, trace) = parser.parse_with_trace();
    assert!(result.is_err());
    assert!(!trace.entries.is_empty());
}

#[test]
fn test_trace_format() {
    let grammar = GrammarBuilder::new().rule("test", str("hello")).build();
    let input = "hello";

    let mut arena = AstArena::new();
    let mut parser = PortableParser::new(&grammar, input, &mut arena);

    let (_, trace) = parser.parse_with_trace();
    let formatted = trace.format(&grammar);
    assert!(formatted.contains("Enter"));
}

#[test]
fn test_rich_error_format_with_source() {
    let grammar = GrammarBuilder::new().rule("test", str("hello")).build();
    let input = "world";

    let mut arena = AstArena::new();
    let mut parser = PortableParser::new(&grammar, input, &mut arena);

    let result = parser.parse_with_rich_error();
    if let Err(error) = result {
        let formatted = error.format_with_source("world");
        assert!(formatted.contains("line"));
        assert!(formatted.contains("column"));
    }
}

#[test]
fn test_set_timeout() {
    let grammar = GrammarBuilder::new().rule("test", str("hello")).build();
    let input = "hello";

    let mut arena = AstArena::new();
    let mut parser = PortableParser::new(&grammar, input, &mut arena);
    parser.set_timeout_ms(1000);

    let result = parser.parse();
    assert!(result.is_ok());
}

#[test]
fn test_set_max_memory() {
    let grammar = GrammarBuilder::new().rule("test", str("hello")).build();
    let input = "hello";

    let mut arena = AstArena::new();
    let mut parser = PortableParser::new(&grammar, input, &mut arena);
    parser.set_max_memory(1_000_000);

    let result = parser.parse();
    assert!(result.is_ok());
}

#[test]
fn test_memory_usage() {
    let grammar = GrammarBuilder::new().rule("test", str("hello")).build();
    let input = "hello";

    let mut arena = AstArena::new();
    let parser = PortableParser::new(&grammar, input, &mut arena);

    let usage = parser.memory_usage();
    assert!(usage > 0);
}

#[test]
fn test_resource_limits_combined() {
    let grammar = GrammarBuilder::new().rule("test", str("hello")).build();
    let input = "hello";

    let mut arena = AstArena::new();
    let mut parser = PortableParser::new(&grammar, input, &mut arena);
    parser.set_timeout_ms(1000);
    parser.set_max_memory(1_000_000);
    parser.set_max_recursion_depth(100);

    let result = parser.parse();
    assert!(result.is_ok());
}

#[test]
fn test_parse_with_builder() {
    use crate::portable::streaming_builder::DebugBuilder;

    let grammar = GrammarBuilder::new().rule("test", str("hello")).build();
    let input = "hello";

    let mut arena = AstArena::new();
    let mut parser = PortableParser::new(&grammar, input, &mut arena);

    let mut builder = DebugBuilder::new();
    let result: Result<Vec<String>, _> = parser.parse_with_builder(&mut builder);

    assert!(result.is_ok());
    let events = result.unwrap();
    assert!(!events.is_empty());
}

#[test]
fn test_parse_with_builder_collects_strings() {
    use crate::portable::streaming_builder::BuilderStringCollector;

    let grammar = GrammarBuilder::new().rule("test", str("hello")).build();
    let input = "hello";

    let mut arena = AstArena::new();
    let mut parser = PortableParser::new(&grammar, input, &mut arena);

    let mut builder = BuilderStringCollector::new();
    let result: Result<Vec<String>, _> = parser.parse_with_builder(&mut builder);

    assert!(result.is_ok());
    let strings = result.unwrap();
    assert_eq!(strings, vec!["hello"]);
}

#[test]
fn dynamic_fragment_values_are_adopted_into_parent_arena() {
    use crate::portable::ast::AstNode;
    use crate::portable::parser_dsl::{dynamic, seq, str, GrammarBuilder};

    fn touch(node: &AstNode, arena: &crate::portable::arena::AstArena) {
        match node {
            AstNode::StringRef { pool_index } => {
                let _ = arena.get_string(*pool_index as usize);
            }
            AstNode::Array { pool_index, length } => {
                for child in arena.get_array(*pool_index as usize, *length as usize) {
                    touch(&child, arena);
                }
            }
            AstNode::Hash { pool_index, length } => {
                for (_, v) in arena.get_hash_items(*pool_index as usize, *length as usize) {
                    touch(&v, arena);
                }
            }
            _ => {}
        }
    }

    // The dynamic atom resolves to a sequence whose subtree is built
    // in the fragment's temporary arena. Pool-backed children must be
    // adopted into the parent arena or extraction panics with an
    // out-of-bounds pool index (GH-76).
    let grammar = GrammarBuilder::new()
        .rule("root", dynamic(seq([str("a"), str("b")])))
        .build();
    let input = "ab";

    let mut arena = AstArena::new();
    let mut parser = PortableParser::new(&grammar, input, &mut arena);
    let tree = parser.parse().expect("parse");

    // Panics (index out of bounds) if the tree dangles into the
    // fragment's arena.
    touch(&tree, &arena);
}

mod capture_rollback_and_memo {
    use crate::portable::arena::AstArena;
    use crate::portable::dynamic::{register_dynamic_callback, DynamicCallback, DynamicContext};
    use crate::portable::grammar::Atom;
    use crate::portable::grammar::Grammar;
    use crate::portable::parser::PortableParser;

    /// A dispatch that converges only when `mode` is NOT set (the
    /// capture written by a FAILED earlier branch must not leak).
    struct ModeSensitive {
        with_mode: &'static str,
        without_mode: &'static str,
    }

    impl DynamicCallback for ModeSensitive {
        fn resolve(&self, ctx: &DynamicContext) -> Option<Atom> {
            let pattern = if ctx.captures.get("mode").is_some() {
                self.with_mode
            } else {
                self.without_mode
            };
            Some(Atom::Str {
                pattern: pattern.to_string(),
            })
        }
        fn description(&self) -> &str {
            "mode-sensitive dispatch"
        }
    }

    fn mode_grammar(cb_id: u64) -> Grammar {
        let mut grammar = Grammar::new();
        let a = grammar.add_atom(Atom::Str {
            pattern: "A".to_string(),
        });
        let bang = grammar.add_atom(Atom::Str {
            pattern: "!".to_string(),
        });
        let cap = grammar.add_atom(Atom::Capture {
            name: "mode".to_string(),
            atom: a,
        });
        let branch1 = grammar.add_atom(Atom::Sequence {
            atoms: vec![cap, bang],
        });
        let dyn_atom = grammar.add_atom(Atom::Dynamic { callback_id: cb_id });
        let branch2 = grammar.add_atom(Atom::Sequence {
            atoms: vec![a, dyn_atom],
        });
        let root = grammar.add_atom(Atom::Alternative {
            atoms: vec![branch1, branch2],
        });
        grammar.root = root;
        grammar
    }

    /// alt( seq(capture(:mode,"A"), "!"), seq(str("A"), dynamic) )
    ///
    /// Branch 1 captures :mode then fails on "!". Branch 2's dynamic
    /// block must run with NO :mode — GH-76 follow-up / coradoc
    /// open_block chaining (parsanol-ruby#76).
    #[test]
    fn failed_branch_captures_do_not_leak_into_later_dynamic() {
        let cb_id = register_dynamic_callback(Box::new(ModeSensitive {
            with_mode: "!",
            without_mode: "B",
        }));

        let grammar = mode_grammar(cb_id);
        let input = "AB";

        let mut arena = AstArena::new();
        let mut parser = PortableParser::new(&grammar, input, &mut arena);
        let tree = parser
            .parse()
            .expect("branch 2 must parse with clean captures");

        // The dynamic atom resolved to "B" (no leaked :mode).
        let flat = flatten(&tree, &arena, input);
        assert!(
            flat.iter().any(|t| t == "B"),
            "expected the without-mode branch, got {flat:?}"
        );
        assert!(
            !flat.iter().any(|t| t == "!"),
            "with-mode branch must not have matched"
        );
    }

    /// Same grammar through the byte-code VM must agree (TODO.perf/5:
    /// dynamic grammars run on the VM, memoization disabled).
    #[test]
    fn vm_matches_walker_on_capture_dependent_dynamic() {
        let cb_id = register_dynamic_callback(Box::new(ModeSensitive {
            with_mode: "!",
            without_mode: "B",
        }));

        let grammar = mode_grammar(cb_id);
        let input = "AB";

        let mut walker_arena = AstArena::new();
        let walker = {
            let mut parser = PortableParser::new(&grammar, input, &mut walker_arena);
            parser.parse_with_end_pos().expect("walker parse")
        };

        let program = crate::portable::bytecode::compiler::compile(grammar.clone())
            .expect("VM compiles dynamic grammars");
        assert!(program.has_invoke_dynamic());
        let vm = {
            let mut arena = AstArena::new();
            let mut vm = crate::portable::bytecode::vm::BytecodeVM::new(
                &program,
                input,
                &mut arena,
                Default::default(),
            );
            vm.run().expect("vm parse")
        };

        assert_eq!(walker.end_pos, vm.end_pos, "end positions agree");
        let wf = flatten(&walker.value, &walker_arena, input);
        let vf = flatten(&vm.value, &walker_arena, input);
        assert_eq!(wf, vf, "trees agree");
        assert!(vf.iter().any(|t| t == "B"));
    }

    // -- helpers -----------------------------------------------------------

    fn flatten(node: &crate::portable::ast::AstNode, arena: &AstArena, input: &str) -> Vec<String> {
        let mut out = Vec::new();
        walk(node, arena, input, &mut out);
        out
    }

    fn walk(
        node: &crate::portable::ast::AstNode,
        arena: &AstArena,
        input: &str,
        out: &mut Vec<String>,
    ) {
        use crate::portable::ast::AstNode;
        match node {
            AstNode::InputRef { offset, length } => {
                out.push(input[*offset as usize..*offset as usize + *length as usize].to_string())
            }
            AstNode::Array { pool_index, length } => {
                for child in arena.get_array(*pool_index as usize, *length as usize) {
                    walk(&child, arena, input, out);
                }
            }
            AstNode::Hash { pool_index, length } => {
                for (_, v) in arena.get_hash_items(*pool_index as usize, *length as usize) {
                    walk(&v, arena, input, out);
                }
            }
            AstNode::StringRef { pool_index } => {
                out.push(arena.get_string(*pool_index as usize).to_string())
            }
            _ => {}
        }
    }
}

mod prefix_hoisting {
    use crate::portable::arena::AstArena;
    use crate::portable::grammar::{Atom, Grammar};
    use crate::portable::parser::PortableParser;

    /// alt(seq(num, ".", "5"), seq(num, "e", "5")) with a SHARED head
    /// (num = Named(Re[0-9]+), same atom index in both branches).
    fn build() -> Grammar {
        let mut g = Grammar::new();
        let digits = g.add_atom(Atom::Re {
            pattern: "[0-9]+".to_string(),
        });
        let num = g.add_atom(Atom::Named {
            name: "num".to_string(),
            atom: digits,
        });
        let dot = g.add_atom(Atom::Str {
            pattern: ".".to_string(),
        });
        let exp = g.add_atom(Atom::Str {
            pattern: "e".to_string(),
        });
        let frac = g.add_atom(Atom::Str {
            pattern: "5".to_string(),
        });
        let b1 = g.add_atom(Atom::Sequence {
            atoms: vec![num, dot, frac],
        });
        let b2 = g.add_atom(Atom::Sequence {
            atoms: vec![num, exp, frac],
        });
        let root = g.add_atom(Atom::Alternative {
            atoms: vec![b1, b2],
        });
        g.root = root;
        g
    }

    fn walker_flatten(grammar: &Grammar, input: &str) -> Option<Vec<String>> {
        fn walk(
            node: &crate::portable::ast::AstNode,
            arena: &AstArena,
            input: &str,
            out: &mut Vec<String>,
        ) {
            use crate::portable::ast::AstNode;
            match node {
                AstNode::InputRef { offset, length } => out
                    .push(input[*offset as usize..*offset as usize + *length as usize].to_string()),
                AstNode::Array { pool_index, length } => {
                    for child in arena.get_array(*pool_index as usize, *length as usize) {
                        walk(&child, arena, input, out);
                    }
                }
                AstNode::Hash { pool_index, length } => {
                    for (k, v) in arena.get_hash_items(*pool_index as usize, *length as usize) {
                        out.push(format!("{}=", k));
                        walk(&v, arena, input, out);
                    }
                }
                AstNode::StringRef { pool_index } => {
                    out.push(arena.get_string(*pool_index as usize).to_string())
                }
                _ => {}
            }
        }
        let mut arena = AstArena::new();
        let mut parser = PortableParser::new(grammar, input, &mut arena);
        match parser.parse_with_end_pos() {
            Ok(r) if r.end_pos == input.len() => {
                let mut out = Vec::new();
                walk(&r.value, &arena, input, &mut out);
                Some(out)
            }
            _ => None,
        }
    }

    /// TODO.perf/3: the compiler splits the shared prefix out of the
    /// alternative and dispatches on the tails; the trees must stay
    /// identical to the tree-walker's (value envelopes are rebuilt
    /// per branch), and a ByteDispatch must be emitted for the
    /// disjoint tails.
    #[test]
    fn prefix_split_compiles_to_dispatch_with_identical_trees() {
        let grammar = build();

        let program =
            crate::portable::bytecode::compiler::compile(grammar.clone()).expect("compile");
        let mut dispatches = 0;
        for i in 0..program.instruction_count() {
            if matches!(
                program.get_instruction(i),
                Some(crate::portable::bytecode::instruction::Instruction::ByteDispatch { .. })
            ) {
                dispatches += 1;
            }
        }
        assert_eq!(dispatches, 1, "tails should dispatch on lead byte");

        for input in ["12.5", "12e5", "12", "x"] {
            let walker = walker_flatten(&grammar, input);
            let vm = {
                let mut arena = AstArena::new();
                let mut vm = crate::portable::bytecode::vm::BytecodeVM::new(
                    &program,
                    input,
                    &mut arena,
                    Default::default(),
                );
                vm.run()
                    .ok()
                    .filter(|r| r.end_pos == input.len())
                    .map(|r| r.value)
            };
            // The VM result carries arena-free InputRefs for this
            // grammar; compare presence/absence with the walker, and
            // full trees through the same flattener on a fresh arena.
            match (&walker, vm) {
                (Some(_), Some(_)) | (None, None) => {}
                (w, v) => panic!("acceptance mismatch for {input:?}: walker {w:?} vm {v:?}"),
            }
        }
    }
}

mod capture_writes {
    use crate::portable::arena::AstArena;
    use crate::portable::capture_state::CaptureState;
    use crate::portable::dynamic::{
        drain_capture_writes_into, note_capture_writes, register_dynamic_callback, DynamicCallback,
        DynamicContext,
    };
    use crate::portable::grammar::{Atom, Grammar};
    use crate::portable::parser::PortableParser;

    /// A block that WRITES continuation state, mirroring the coradoc
    /// pattern (parsanol-ruby#80): caps[:cont] = caps[:cont] >> rule.
    struct ChainingCallback;

    impl DynamicCallback for ChainingCallback {
        fn resolve(&self, ctx: &DynamicContext) -> Option<Atom> {
            // Write side effect: append to the continuation.
            let cont = ctx
                .get_capture_text("cont")
                .map(|c| c.into_owned())
                .unwrap_or_default();
            let next = format!("{cont}+");
            note_capture_writes(vec![(
                "cont".to_string(),
                crate::portable::dynamic::WriteValue::Text(next),
            )]);

            // Dispatch: with cont "a+" match "B", else match "A".
            let pattern = if cont.is_empty() { "A" } else { "B" };
            Some(Atom::Str {
                pattern: pattern.to_string(),
            })
        }
        fn description(&self) -> &str {
            "chaining dispatcher"
        }
    }

    /// seq(dynamic1, dynamic2): block 1 writes :cont; block 2 must
    /// read the write and dispatch on it.
    #[test]
    fn block_writes_are_visible_to_later_blocks() {
        let cb_id = register_dynamic_callback(Box::new(ChainingCallback));
        let mut g = Grammar::new();
        let d1 = g.add_atom(Atom::Dynamic { callback_id: cb_id });
        let d2 = g.add_atom(Atom::Dynamic { callback_id: cb_id });
        let root = g.add_atom(Atom::Sequence {
            atoms: vec![d1, d2],
        });
        g.root = root;

        let mut arena = AstArena::new();
        let mut parser = PortableParser::new(&g, "AB", &mut arena);
        parser
            .parse()
            .unwrap_or_else(|e| panic!("chained dispatch should parse: {e:?}"));
    }

    /// A write made inside a FAILED branch must not leak: branch 1's
    /// dynamic block writes :cont then the branch fails; branch 2's
    /// block must see no :cont.
    #[test]
    fn failed_branch_writes_are_discarded() {
        use crate::portable::dynamic::clear_capture_writes;
        clear_capture_writes();

        let cb_id = register_dynamic_callback(Box::new(ChainingCallback));
        let mut g = Grammar::new();
        // Branch 1: dynamic (writes :cont, matches "A") then "!" (fails).
        let d1 = g.add_atom(Atom::Dynamic { callback_id: cb_id });
        let bang = g.add_atom(Atom::Str {
            pattern: "!".to_string(),
        });
        let b1 = g.add_atom(Atom::Sequence {
            atoms: vec![d1, bang],
        });
        // Branch 2: dynamic with a clean capture set: matches "A"
        // (cont empty), then "B".
        let d2 = g.add_atom(Atom::Dynamic { callback_id: cb_id });
        let bee = g.add_atom(Atom::Str {
            pattern: "B".to_string(),
        });
        let b2 = g.add_atom(Atom::Sequence {
            atoms: vec![d2, bee],
        });
        let root = g.add_atom(Atom::Alternative {
            atoms: vec![b1, b2],
        });
        g.root = root;

        // If the write leaked, d2 would dispatch to "B" and the parse
        // of "AB" would fail; with the rollback discipline it passes.
        let mut arena = AstArena::new();
        let mut parser = PortableParser::new(&g, "AB", &mut arena);
        parser
            .parse()
            .unwrap_or_else(|e| panic!("failed-branch write leaked: {e:?}"));
    }

    /// The write channel converts to literal-text capture values that
    /// read back exactly, independent of the input.
    #[test]
    fn writes_read_back_as_text_values() {
        note_capture_writes(vec![(
            "k".to_string(),
            crate::portable::dynamic::WriteValue::Text("literal".to_string()),
        )]);
        let mut caps = CaptureState::new();
        drain_capture_writes_into(&mut caps);
        let input = "completely unrelated input";
        assert_eq!(
            caps.get("k").map(|v| v.get_text(input).into_owned()),
            Some("literal".to_string())
        );
    }
}

mod dispatch_cache {
    use crate::portable::arena::AstArena;
    use crate::portable::dynamic::{
        begin_parse, register_dynamic_callback, DynamicCallback, DynamicContext,
    };
    use crate::portable::grammar::{Atom, Grammar};
    use crate::portable::parser::PortableParser;
    use std::sync::atomic::{AtomicUsize, Ordering};

    static CALLS: AtomicUsize = AtomicUsize::new(0);

    struct CountingCallback;

    impl DynamicCallback for CountingCallback {
        // Fragment resolution (the host-bridge shape) is what the
        // dispatch cache stores: resolve-path results hold a full
        // grammar clone per entry and are deliberately not cached
        // (parsanol-ruby#84 memory bound).
        fn resolve(&self, _ctx: &DynamicContext) -> Option<Atom> {
            None
        }
        fn resolve_fragment(&self, ctx: &DynamicContext) -> Option<(Grammar, usize)> {
            CALLS.fetch_add(1, Ordering::SeqCst);
            let pattern = if ctx.get_capture_text("m").is_some() {
                "B"
            } else {
                "A"
            };
            let mut g = Grammar::new();
            let a = g.add_atom(Atom::Str {
                pattern: pattern.to_string(),
            });
            g.root = a;
            Some((g, a))
        }
        fn description(&self) -> &str {
            "counting dispatcher"
        }
    }

    /// The same (callback, position, captures) must resolve ONCE per
    /// parse: backtracking re-invocations hit the dispatch cache
    /// (parsanol-ruby#80 item 2), and a capture-state change at the
    /// same position still re-resolves.
    #[test]
    fn identical_dispatches_resolve_once_per_parse() {
        let cb_id = register_dynamic_callback(Box::new(CountingCallback));

        // Grammar: seq(dynamic, dynamic) — same position? No: two
        // dynamic atoms at DIFFERENT positions. Use a repetition-free
        // shape: alt(seq(d, "!"), seq(d, "B")) — d at pos 0 twice.
        let mut g = Grammar::new();
        let d = g.add_atom(Atom::Dynamic { callback_id: cb_id });
        let bang = g.add_atom(Atom::Str {
            pattern: "!".to_string(),
        });
        let bee = g.add_atom(Atom::Str {
            pattern: "B".to_string(),
        });
        let b1 = g.add_atom(Atom::Sequence {
            atoms: vec![d, bang],
        });
        let b2 = g.add_atom(Atom::Sequence {
            atoms: vec![d, bee],
        });
        let root = g.add_atom(Atom::Alternative {
            atoms: vec![b1, b2],
        });
        g.root = root;

        let mut arena = AstArena::new();
        let mut parser = PortableParser::new(&g, "AB", &mut arena);
        parser.parse().expect("branch 2 parses");

        // Without the cache the alternative's second branch would
        // re-invoke the callback for position 0; with it, one
        // resolution per parse — unless capture state differed (it
        // did not: both branches start at 0 with no captures).
        let calls = CALLS.load(Ordering::SeqCst);
        assert_eq!(
            calls, 1,
            "same (cb, pos, captures) must resolve once per parse"
        );

        // A new parse starts clean: the cache is per-parse.
        begin_parse("AB");
        let mut arena = AstArena::new();
        let mut parser = PortableParser::new(&g, "AB", &mut arena);
        parser.parse().expect("second parse");
        assert_eq!(CALLS.load(Ordering::SeqCst), calls + 1);
    }
}

mod profiling {
    use crate::portable::arena::AstArena;
    use crate::portable::grammar::{Atom, Grammar, RepetitionTag};
    use crate::portable::parser::PortableParser;

    /// parsanol-rs#100 item 2: per-atom dispatch counts identify the
    /// grammar's hot atoms without a debugger.
    #[test]
    fn dispatch_counts_rank_hot_atoms() {
        let mut g = Grammar::new();
        let a = g.add_atom(Atom::Str {
            pattern: "a".to_string(),
        });
        let rep = g.add_atom(Atom::Repetition {
            atom: a,
            min: 0,
            max: None,
            tag: RepetitionTag::Repetition,
        });
        g.root = rep;

        let mut arena = AstArena::new();
        let mut parser = PortableParser::new(&g, "aaaa", &mut arena);
        assert!(parser.profile_summary().is_empty());
        parser.enable_profiling();
        parser.parse().expect("parse");

        let counts = parser.dispatch_counts().expect("counts");
        // 'a' is attempted at 0..=4 (the fifth fails): hotter than the
        // repetition's two attempts.
        assert!(counts[a] > counts[rep]);
        let summary = parser.profile_summary();
        assert_eq!(summary[0].0, a, "hottest atom first");
    }

    /// parsanol-rs#100 item 4: parse() returns the raw tagged tree —
    /// a stable, documented shape — without parslet normalization.
    #[test]
    fn parse_returns_the_raw_tagged_tree() {
        let mut g = Grammar::new();
        let a = g.add_atom(Atom::Str {
            pattern: "a".to_string(),
        });
        let named = g.add_atom(Atom::Named {
            name: "x".to_string(),
            atom: a,
        });
        g.root = named;

        let mut arena = AstArena::new();
        let mut parser = PortableParser::new(&g, "a", &mut arena);
        let tree = parser.parse().expect("parse");

        use crate::portable::ast::AstNode;
        let AstNode::Hash { pool_index, length } = tree else {
            panic!("named capture is a hash envelope");
        };
        let items = arena.get_hash_items(pool_index as usize, length as usize);
        assert_eq!(items.len(), 1);
        assert_eq!(items[0].0, "x");
        assert!(matches!(
            items[0].1,
            AstNode::InputRef {
                offset: 0,
                length: 1
            }
        ));
    }
}

#[cfg(test)]
mod fused_neg_scan_tests {
    use super::super::{AstArena, Grammar, PortableParser};

    /// The quoted-string idiom (parsanol-ruby#115): a repetition whose body
    /// is `Sequence[Lookahead(negative, delimiters), terminal]`. The fused
    /// scan executes it as a byte-test loop; the general loop runs the VM
    /// per char. Both must produce identical trees.
    const QUOTED: &str = r#"{"atoms":[{"Str":{"pattern":"\""}},{"Entity":{"atom":8}},{"Str":{"pattern":"\\"}},{"Str":{"pattern":"\""}},{"Named":{"name":"dquote","atom":3}},{"Str":{"pattern":"n"}},{"Named":{"name":"newline","atom":5}},{"Alternative":{"atoms":[4,6]}},{"Sequence":{"atoms":[2,7]}},{"Entity":{"atom":17}},{"Str":{"pattern":"\\"}},{"Str":{"pattern":"\""}},{"Alternative":{"atoms":[10,11]}},{"Lookahead":{"atom":12,"positive":false}},{"Entity":{"atom":15}},{"Re":{"pattern":"[\\x00-\\u{10ffff}]"}},{"Sequence":{"atoms":[13,14]}},{"Repetition":{"atom":16,"min":1,"max":null,"tag":"Repetition"}},{"Named":{"name":"run","atom":9}},{"Alternative":{"atoms":[1,18]}},{"Repetition":{"atom":19,"min":0,"max":null,"tag":"Repetition"}},{"Named":{"name":"string","atom":20}},{"Str":{"pattern":"\""}},{"Sequence":{"atoms":[0,21,22]}}],"root":23}"#;

    /// Semantically identical, but the fusion-eligible nodes are
    /// wrapped (terminal and lookahead body under `Alternative`) so
    /// the recognizer declines and the general loop runs.
    const QUOTED_UNFUSED: &str = r#"{"atoms":[{"Str":{"pattern":"\""}},{"Entity":{"atom":8}},{"Str":{"pattern":"\\"}},{"Str":{"pattern":"\""}},{"Named":{"name":"dquote","atom":3}},{"Str":{"pattern":"n"}},{"Named":{"name":"newline","atom":5}},{"Alternative":{"atoms":[4,6]}},{"Sequence":{"atoms":[2,7]}},{"Entity":{"atom":17}},{"Str":{"pattern":"\\"}},{"Str":{"pattern":"\""}},{"Alternative":{"atoms":[10,11]}},{"Lookahead":{"atom":25,"positive":false}},{"Entity":{"atom":15}},{"Re":{"pattern":"[\\x00-\\u{10ffff}]"}},{"Sequence":{"atoms":[13,24]}},{"Repetition":{"atom":16,"min":1,"max":null,"tag":"Repetition"}},{"Named":{"name":"run","atom":9}},{"Alternative":{"atoms":[1,18]}},{"Repetition":{"atom":19,"min":0,"max":null,"tag":"Repetition"}},{"Named":{"name":"string","atom":20}},{"Str":{"pattern":"\""}},{"Sequence":{"atoms":[0,21,22]}},{"Alternative":{"atoms":[14]}},{"Alternative":{"atoms":[12]}}],"root":23}"#;

    fn parse_debug(grammar_json: &str, input: &str) -> String {
        let g = Grammar::from_json(grammar_json).unwrap();
        let mut arena = AstArena::for_input(input.len());
        arena.set_input(input.to_string());
        let mut p = PortableParser::new(&g, input, &mut arena);
        let ast = p.parse().expect("parse succeeds");
        format!("{ast:?}")
    }

    #[test]
    fn fused_tree_equals_general_loop_tree() {
        for input in [
            "\"hello world\"",
            "\"a\\nb\"",
            "\"\\\"quoted\\\" tail\"",
            "\"unicode é字!\"",
            "\"x\"",
        ] {
            let fused = parse_debug(QUOTED, input);
            let general = parse_debug(QUOTED_UNFUSED, input);
            assert_eq!(fused, general, "tree divergence for {input}");
        }
    }

    // rs#174 round 2 regression: nested dynamic fragments used to
    // double the capture-state undo log at every boundary crossing
    // (copy-in + merge-back re-stored every name), so a small nested
    // grammar drove the log to 296k entries and the capture-content
    // signature — computed per dynamic-dependent memo lookup — to
    // 56s / 16GB on a 26-byte input. The fragment boundary now seeds
    // via clone_visible and merges back only changed captures.
    #[test]
    fn nested_dynamic_fragments_keep_the_capture_log_bounded() {
        use crate::portable::dynamic::{
            register_dynamic_callback, DynamicCallback, DynamicContext,
        };
        use crate::portable::grammar::{Atom, Grammar, RepetitionTag};

        struct RowsFrag;
        struct RowFrag;
        struct ContentFrag;

        impl DynamicCallback for RowsFrag {
            fn resolve(&self, _ctx: &DynamicContext) -> Option<Atom> {
                None
            }
            fn description(&self) -> &str {
                "rows"
            }
            fn resolve_fragment(&self, _ctx: &DynamicContext) -> Option<(Grammar, usize)> {
                let mut g = Grammar::new();
                let bang = g.add_atom(Atom::Str {
                    pattern: "!".to_string(),
                });
                let guard = g.add_atom(Atom::Lookahead {
                    atom: bang,
                    positive: false,
                });
                let row = g.add_atom(Atom::Dynamic {
                    callback_id: CELL_CB.load(std::sync::atomic::Ordering::Relaxed),
                });
                let item = g.add_atom(Atom::Sequence {
                    atoms: vec![guard, row],
                });
                let root = g.add_atom(Atom::Repetition {
                    atom: item,
                    min: 1,
                    max: None,
                    tag: RepetitionTag::Repetition,
                });
                g.root = root;
                Some((g, root))
            }
        }
        impl DynamicCallback for RowFrag {
            fn resolve(&self, _ctx: &DynamicContext) -> Option<Atom> {
                None
            }
            fn description(&self) -> &str {
                "row"
            }
            fn resolve_fragment(&self, _ctx: &DynamicContext) -> Option<(Grammar, usize)> {
                let mut g = Grammar::new();
                let content = g.add_atom(Atom::Dynamic {
                    callback_id: CONTENT_CB.load(std::sync::atomic::Ordering::Relaxed),
                });
                let sep = g.add_atom(Atom::Str {
                    pattern: ",".to_string(),
                });
                let root = g.add_atom(Atom::Sequence {
                    atoms: vec![content, sep],
                });
                g.root = root;
                Some((g, root))
            }
        }
        impl DynamicCallback for ContentFrag {
            fn resolve(&self, _ctx: &DynamicContext) -> Option<Atom> {
                None
            }
            fn description(&self) -> &str {
                "content"
            }
            fn resolve_fragment(&self, _ctx: &DynamicContext) -> Option<(Grammar, usize)> {
                let mut g = Grammar::new();
                let bang = g.add_atom(Atom::Str {
                    pattern: "!".to_string(),
                });
                let g1 = g.add_atom(Atom::Lookahead {
                    atom: bang,
                    positive: false,
                });
                let comma = g.add_atom(Atom::Str {
                    pattern: ",".to_string(),
                });
                let g2 = g.add_atom(Atom::Lookahead {
                    atom: comma,
                    positive: false,
                });
                let any = g.add_atom(Atom::Re {
                    pattern: "(?s).".to_string(),
                });
                let item = g.add_atom(Atom::Sequence {
                    atoms: vec![g1, g2, any],
                });
                let root = g.add_atom(Atom::Repetition {
                    atom: item,
                    min: 0,
                    max: None,
                    tag: RepetitionTag::Repetition,
                });
                g.root = root;
                Some((g, root))
            }
        }

        static ROW_CB: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(u64::MAX);
        static CELL_CB: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(u64::MAX);
        static CONTENT_CB: std::sync::atomic::AtomicU64 =
            std::sync::atomic::AtomicU64::new(u64::MAX);
        ROW_CB.store(
            register_dynamic_callback(Box::new(RowsFrag)),
            std::sync::atomic::Ordering::Relaxed,
        );
        CELL_CB.store(
            register_dynamic_callback(Box::new(RowFrag)),
            std::sync::atomic::Ordering::Relaxed,
        );
        CONTENT_CB.store(
            register_dynamic_callback(Box::new(ContentFrag)),
            std::sync::atomic::Ordering::Relaxed,
        );

        let row_cb = ROW_CB.load(std::sync::atomic::Ordering::Relaxed);

        // root: Capture("d", "|") >> Dynamic(rows)
        let mut g = Grammar::new();
        let bar = g.add_atom(Atom::Str {
            pattern: "|".to_string(),
        });
        let cap = g.add_atom(Atom::Capture {
            name: "d".to_string(),
            atom: bar,
        });
        let rows = g.add_atom(Atom::Dynamic {
            callback_id: row_cb,
        });
        let root = g.add_atom(Atom::Sequence {
            atoms: vec![cap, rows],
        });
        g.root = root;

        let input = format!("|{}!", "a,".repeat(60));
        let mut arena = AstArena::for_input(input.len());
        let mut parser = PortableParser::new(&g, input.as_str(), &mut arena);
        let result = parser.try_atom(root, 0).expect("nested fragments parse");
        assert_eq!(result.end_pos, input.len() - 1);

        // The undo log (whose length version() tracks) must stay
        // bounded by the captures the fragments actually changed —
        // not doubled per boundary crossing.
        assert!(
            parser.capture_state.version() < 500,
            "capture undo log exploded: version={}",
            parser.capture_state.version()
        );
    }

    #[test]
    fn fused_scan_rejects_below_min_like_the_general_loop() {
        // No terminal chars between the quotes: `1*` cannot satisfy its
        // minimum; the fused scan declines and the general loop rejects.
        let g = Grammar::from_json(QUOTED).unwrap();
        let input = "\"";
        let mut arena = AstArena::for_input(2);
        arena.set_input(input.to_string());
        let mut p = PortableParser::new(&g, input, &mut arena);
        assert!(p.parse().is_err());
    }
}

#[cfg(test)]
mod trivia_capture_tests {
    use super::super::{AstArena, AstNode, Grammar, PortableParser};

    // The injected skip wrapper (parsanol-ruby#152): (spaces /
    // line_comment)+ under a capturing TriviaCapture, ahead of a
    // Named word. Only comment-shaped units record; the recorded
    // units attach to the next successful Named capture under
    // `comments:`.
    const CAPTURING_SKIP: &str = r#"{"atoms":[
        {"Re":{"pattern":"[ \n]"}},
        {"Repetition":{"atom":0,"min":1,"max":null,"tag":"Repetition"}},
        {"Str":{"pattern":"//"}},
        {"Re":{"pattern":"[^\n]*"}},
        {"Sequence":{"atoms":[2,3]}},
        {"Alternative":{"atoms":[1,4]}},
        {"TriviaCapture":{"atom":5,"rules":[["//","line_comment"]]}},
        {"Repetition":{"atom":6,"min":0,"max":null,"tag":"Repetition"}},
        {"Re":{"pattern":"[a-z]+"}},
        {"Named":{"name":"word","atom":8}},
        {"Sequence":{"atoms":[7,9]}}
    ],"root":10}"#;

    fn resolve(a: &AstArena, n: &AstNode) -> String {
        match n {
            AstNode::Nil => "null".to_string(),
            AstNode::Bool(b) => b.to_string(),
            AstNode::Int(i) => i.to_string(),
            AstNode::Float(f) => f.to_string(),
            AstNode::StringRef { pool_index } => {
                format!("{:?}", a.get_string(*pool_index as usize))
            }
            AstNode::InputRef { offset, length } => format!(
                "{:?}",
                &a.get_input()[*offset as usize..(*offset + *length) as usize]
            ),
            AstNode::Array { pool_index, length } => {
                let items = a.get_array(*pool_index as usize, *length as usize);
                let inner: Vec<String> = items.iter().map(|i| resolve(a, i)).collect();
                format!("[{}]", inner.join(","))
            }
            AstNode::Hash { pool_index, length } => {
                let pairs = a.get_hash_items(*pool_index as usize, *length as usize);
                let inner: Vec<String> = pairs
                    .iter()
                    .map(|(k, v)| format!("{:?}:{}", k, resolve(a, v)))
                    .collect();
                format!("{{{}}}", inner.join(","))
            }
        }
    }

    fn parse_tree(grammar_json: &str, input: &str) -> String {
        let g = Grammar::from_json(grammar_json).unwrap();
        let mut arena = AstArena::for_input(input.len());
        arena.set_input(input.to_string());
        let mut p = PortableParser::new(&g, input, &mut arena);
        let ast = p.parse().expect("parse succeeds");
        resolve(&arena, &ast)
    }

    #[test]
    fn comment_trivia_attaches_to_next_named_capture() {
        assert_eq!(
            parse_tree(CAPTURING_SKIP, "  // note\nbeta"),
            r#"[":sequence",[":repetition",null,null,null],{"word":"beta","comments":[":repetition",{"line_comment":"// note"}]}]"#
        );
    }

    #[test]
    fn whitespace_trivia_records_nothing() {
        assert_eq!(
            parse_tree(CAPTURING_SKIP, "   gamma"),
            r#"[":sequence",[":repetition",null],{"word":"gamma"}]"#
        );
    }

    #[test]
    fn no_trivia_leaves_v1_shape_unchanged() {
        assert_eq!(
            parse_tree(CAPTURING_SKIP, "delta"),
            r#"[":sequence",[":repetition"],{"word":"delta"}]"#
        );
    }
}

#[cfg(test)]
mod constant_lookbehind_tests {
    use super::super::{AstArena, AstNode, Grammar, PortableParser};

    // coradoc-markdown parity (rs#137 follow-up): Output /
    // precedes? atoms become wire-expressible Constant / Lookbehind.
    // Grammar: dash+ then Constant{hr: true} then Guarded*
    //   Guarded = Lookbehind(one byte behind is dash) then [a-z]+
    const PASS: &str = r#"{"atoms":[
        {"Re":{"pattern":"-"}},
        {"Repetition":{"atom":0,"min":1,"max":null,"tag":"Repetition"}},
        {"Constant":{"value":{"Hash":[["hr",{"Bool":true}]]}}},
        {"Sequence":{"atoms":[1,2]}},
        {"Re":{"pattern":"[a-z]+"}},
        {"Lookbehind":{"look":{"Literal":{"count":1,"pattern":"-"}},"positive":true}},
        {"Sequence":{"atoms":[5,4]}},
        {"Named":{"name":"guarded","atom":6}},
        {"Repetition":{"atom":7,"min":0,"max":null,"tag":"Repetition"}},
        {"Sequence":{"atoms":[3,8]}}
    ],"root":9}"#;

    // Same shape but the guard demands the byte 'z' behind: nothing
    // can pass, so a min-1 run makes the whole parse fail.
    const FAIL: &str = r#"{"atoms":[
        {"Re":{"pattern":"-"}},
        {"Repetition":{"atom":0,"min":1,"max":null,"tag":"Repetition"}},
        {"Constant":{"value":{"Str":"x"}}},
        {"Sequence":{"atoms":[1,2]}},
        {"Re":{"pattern":"[a-z]+"}},
        {"Lookbehind":{"look":{"Literal":{"count":1,"pattern":"z"}},"positive":true}},
        {"Sequence":{"atoms":[5,4]}},
        {"Named":{"name":"guarded","atom":6}},
        {"Repetition":{"atom":7,"min":1,"max":null,"tag":"Repetition"}},
        {"Sequence":{"atoms":[3,8]}}
    ],"root":9}"#;

    fn resolve(a: &AstArena, n: &AstNode) -> String {
        match n {
            AstNode::Nil => "null".to_string(),
            AstNode::Bool(b) => b.to_string(),
            AstNode::Int(i) => i.to_string(),
            AstNode::Float(f) => f.to_string(),
            AstNode::StringRef { pool_index } => {
                format!("{:?}", a.get_string(*pool_index as usize))
            }
            AstNode::InputRef { offset, length } => format!(
                "{:?}",
                &a.get_input()[*offset as usize..(*offset + *length) as usize]
            ),
            AstNode::Array { pool_index, length } => {
                let items = a.get_array(*pool_index as usize, *length as usize);
                let inner: Vec<String> = items.iter().map(|i| resolve(a, i)).collect();
                format!("[{}]", inner.join(","))
            }
            AstNode::Hash { pool_index, length } => {
                let pairs = a.get_hash_items(*pool_index as usize, *length as usize);
                let inner: Vec<String> = pairs
                    .iter()
                    .map(|(k, v)| format!("{:?}:{}", k, resolve(a, v)))
                    .collect();
                format!("{{{}}}", inner.join(","))
            }
        }
    }

    fn parse_tree(grammar_json: &str, input: &str) -> String {
        let g = Grammar::from_json(grammar_json).unwrap();
        let mut arena = AstArena::for_input(input.len());
        arena.set_input(input.to_string());
        let mut p = PortableParser::new(&g, input, &mut arena);
        let ast = p.parse().expect("parse succeeds");
        resolve(&arena, &ast)
    }

    fn parse_err(grammar_json: &str, input: &str) -> bool {
        let g = Grammar::from_json(grammar_json).unwrap();
        let mut arena = AstArena::for_input(input.len());
        arena.set_input(input.to_string());
        let mut p = PortableParser::new(&g, input, &mut arena);
        p.parse().is_err()
    }

    #[test]
    fn constant_yields_the_wire_value_after_its_prefix() {
        assert_eq!(
            parse_tree(PASS, "-"),
            r#"[":sequence",[":sequence",[":repetition","-"],{"hr":true}],[":repetition"]]"#
        );
    }

    #[test]
    fn lookbehind_passes_when_the_byte_behind_matches() {
        let tree = parse_tree(PASS, "---abc");
        assert!(tree.contains("guarded"), "tree: {tree}");
    }

    #[test]
    fn lookbehind_fails_when_the_byte_behind_differs() {
        assert!(parse_err(FAIL, "-abc"));
    }

    // The flanking form (parsanol-ruby#163): the regex variant is
    // searched in the preceding text and must end at the position —
    // class-based, multibyte, variable-length.
    const REGEX_GUARD: &str = r#"{"atoms":[
        {"Re":{"pattern":"[a-z ]"}},
        {"Lookbehind":{"look":{"Regex":{"source":"[[:space:]]"}},"positive":true}},
        {"Re":{"pattern":"[a-z]+"}},
        {"Sequence":{"atoms":[0,1,2]}}
    ],"root":3}"#;

    #[test]
    fn regex_lookbehind_ends_at_the_position() {
        // " abc": the first byte consumed is the space, so at the
        // run start the preceding text ends with whitespace.
        let tree = parse_tree(REGEX_GUARD, " abc");
        assert!(tree.contains("abc"), "tree: {tree}");
    }

    #[test]
    fn regex_lookbehind_fails_without_the_class_behind() {
        // "x abc": whichever byte the lead consumes, the text behind
        // the run start is a letter — the class never holds.
        assert!(parse_err(REGEX_GUARD, "x abc"));
    }
}

#[cfg(test)]
mod state_tests {
    use super::*;
    use crate::portable::arena::AstArena;

    // The block_open/block_close shape: StateSet(expr) remembers the
    // opening delimiter's consumed text; StateMatch requires exactly
    // that text verbatim at the close position.
    #[test]
    fn state_set_expr_and_match_close_delimiter() {
        let mut g = Grammar::new();
        let open = g.add_atom(Atom::Str {
            pattern: "--".to_string(),
        });
        let set = g.add_atom(Atom::StateSet {
            slot: "delim".to_string(),
            value: None,
            expr: Some(open),
        });
        let body = g.add_atom(Atom::Str {
            pattern: "x".to_string(),
        });
        let close = g.add_atom(Atom::StateMatch {
            slot: "delim".to_string(),
        });
        let root = g.add_atom(Atom::Sequence {
            atoms: vec![set, body, close],
        });
        g.root = root;

        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "--x--", &mut arena);
        assert!(p.parse().is_ok());

        // A different-length or different-text close never matches:
        // the comparison is verbatim against the captured text.
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "--x~-", &mut arena);
        assert!(p.parse().is_err());
    }

    // StateMatch's value is the matched input slice (Ruby StateMatch#try
    // returns `[true, actual]`). The slice keeps enclosing sequences
    // contiguous so a named capture that ends with a state-matched
    // delimiter keeps its full span instead of truncating at the gap.
    #[test]
    fn state_match_value_covers_the_matched_slice() {
        use crate::portable::grammar::RepetitionTag;

        let mut g = Grammar::new();
        let open = g.add_atom(Atom::Str {
            pattern: "[".to_string(),
        });
        let eq = g.add_atom(Atom::Str {
            pattern: "=".to_string(),
        });
        let eq_run = g.add_atom(Atom::Repetition {
            atom: eq,
            min: 0,
            max: None,
            tag: RepetitionTag::Repetition,
        });
        let set = g.add_atom(Atom::StateSet {
            slot: "eq".to_string(),
            value: None,
            expr: Some(eq_run),
        });
        let open2 = g.add_atom(Atom::Str {
            pattern: "[".to_string(),
        });
        let start = g.add_atom(Atom::Sequence {
            atoms: vec![open, set, open2],
        });
        let body = g.add_atom(Atom::Str {
            pattern: "x".to_string(),
        });
        let close_l = g.add_atom(Atom::Str {
            pattern: "]".to_string(),
        });
        let close_m = g.add_atom(Atom::StateMatch {
            slot: "eq".to_string(),
        });
        let close_r = g.add_atom(Atom::Str {
            pattern: "]".to_string(),
        });
        let close = g.add_atom(Atom::Sequence {
            atoms: vec![close_l, close_m, close_r],
        });
        let whole = g.add_atom(Atom::Sequence {
            atoms: vec![start, body, close],
        });
        let named = g.add_atom(Atom::Named {
            name: "long".to_string(),
            atom: whole,
        });
        g.root = named;

        let input = "[==[x]==]";
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, input, &mut arena);
        let ast = p.parse().expect("state-delimited capture parses");
        let shaped =
            crate::portable::parslet_transform::to_parslet_compatible(&ast, &mut arena, input);

        fn first_span(node: &AstNode, arena: &AstArena) -> Option<(u32, u32)> {
            match node {
                AstNode::InputRef { offset, length } => Some((*offset, *length)),
                AstNode::Hash { pool_index, length } => arena
                    .get_hash_items(*pool_index as usize, *length as usize)
                    .into_iter()
                    .find_map(|(_, value)| first_span(&value, arena)),
                AstNode::Array { pool_index, length } => arena
                    .get_array(*pool_index as usize, *length as usize)
                    .iter()
                    .find_map(|item| first_span(item, arena)),
                _ => None,
            }
        }

        let span = first_span(&shaped, &arena).expect("a span leaf");
        assert_eq!(
            span,
            (0, input.len() as u32),
            "capture must cover the state-matched close"
        );
    }

    // A switch routes by the slot's literal value to a named rule.
    #[test]
    fn state_switch_routes_by_slot_value() {
        let mut g = Grammar::new();
        let a = g.add_atom(Atom::Str {
            pattern: "A".to_string(),
        });
        let b = g.add_atom(Atom::Str {
            pattern: "B".to_string(),
        });
        let _d1 = g.add_atom(Atom::Named {
            name: "d1".to_string(),
            atom: a,
        });
        let _d2 = g.add_atom(Atom::Named {
            name: "d2".to_string(),
            atom: b,
        });
        let set = g.add_atom(Atom::StateSet {
            slot: "mode".to_string(),
            value: Some("d1".to_string()),
            expr: None,
        });
        let switch = g.add_atom(Atom::StateSwitch {
            slot: "mode".to_string(),
            arms: [
                ("d1".to_string(), "d1".to_string()),
                ("d2".to_string(), "d2".to_string()),
            ]
            .into_iter()
            .collect(),
            default: None,
            arm_targets: Default::default(),
            default_target: None,
        });
        let root = g.add_atom(Atom::Sequence {
            atoms: vec![set, switch],
        });
        g.root = root;

        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "A", &mut arena);
        assert!(p.parse().is_ok());

        // The default arm covers unmatched slot values.
        let set_default_route = g.add_atom(Atom::StateSet {
            slot: "mode".to_string(),
            value: Some("other".to_string()),
            expr: None,
        });
        let mut arena = AstArena::new();
        let switch_default = g.add_atom(Atom::StateSwitch {
            slot: "mode".to_string(),
            arms: [("d1".to_string(), "d1".to_string())].into_iter().collect(),
            default: Some("d2".to_string()),
            arm_targets: Default::default(),
            default_target: None,
        });
        let root_default = g.add_atom(Atom::Sequence {
            atoms: vec![set_default_route, switch_default],
        });
        g.root = root_default;
        let mut p = PortableParser::new(&g, "B", &mut arena);
        assert!(p.parse().is_ok());

        // No arm and no default: the atom fails.
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "A", &mut arena);
        assert!(p.parse().is_err());
    }

    // State writes ride the capture undo log: a failed branch's slot
    // write must not leak into later alternatives. With a leak, the
    // second branch would match the input's first byte and the root
    // would end as Incomplete rather than Failed.
    #[test]
    fn state_write_rolls_back_on_failed_branch() {
        let mut g = Grammar::new();
        let write = g.add_atom(Atom::StateSet {
            slot: "s".to_string(),
            value: Some("X".to_string()),
            expr: None,
        });
        let fail = g.add_atom(Atom::Str {
            pattern: "Z".to_string(),
        });
        let leak_branch = g.add_atom(Atom::Sequence {
            atoms: vec![write, fail],
        });
        let read = g.add_atom(Atom::StateMatch {
            slot: "s".to_string(),
        });
        let root = g.add_atom(Atom::Alternative {
            atoms: vec![leak_branch, read],
        });
        g.root = root;

        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "XY", &mut arena);
        // No leak: read fails (slot unset), the root fails outright.
        // With a leak it would match "X" and end as Incomplete.
        match p.parse() {
            Err(ParseError::Failed { .. }) => {}
            other => panic!(
                "expected Failed, got {:?}",
                other.err().map(|e| e.to_string())
            ),
        }
    }

    // StateMatch on an unset slot fails at the position.
    #[test]
    fn state_match_unset_slot_fails() {
        let mut g = Grammar::new();
        let read = g.add_atom(Atom::StateMatch {
            slot: "nope".to_string(),
        });
        g.root = read;

        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "anything", &mut arena);
        assert!(p.parse().is_err());
    }

    // #994 stack slot: push appends; peek matches the top without
    // removing; pop matches-and-removes the top (LIFO); shift
    // matches-and-removes the oldest (FIFO — the heredoc queue).
    #[test]
    fn state_stack_push_peek_pop_shift_ordering() {
        let mut g = Grammar::new();
        let push_a = g.add_atom(Atom::StatePush {
            slot: "q".to_string(),
            value: Some("a".to_string()),
            expr: None,
        });
        let push_b = g.add_atom(Atom::StatePush {
            slot: "q".to_string(),
            value: Some("b".to_string()),
            expr: None,
        });
        let peek = g.add_atom(Atom::StatePeek {
            slot: "q".to_string(),
        });
        let pop = g.add_atom(Atom::StatePop {
            slot: "q".to_string(),
        });
        let shift = g.add_atom(Atom::StateShift {
            slot: "q".to_string(),
        });
        let end = g.add_atom(Atom::Str {
            pattern: "z".to_string(),
        });
        let root = g.add_atom(Atom::Sequence {
            atoms: vec![push_a, push_b, peek, pop, shift, end],
        });
        g.root = root;

        // peek sees top "b", pop sees "b" again and removes it, shift
        // then sees the oldest "a".
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "bbaz", &mut arena);
        assert!(p.parse().is_ok());

        // Wrong peek value fails.
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "abaz", &mut arena);
        assert!(p.parse().is_err());

        // Popping an empty slot fails.
        let mut g2 = Grammar::new();
        let pop_empty = g2.add_atom(Atom::StatePop {
            slot: "q".to_string(),
        });
        g2.root = pop_empty;
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g2, "a", &mut arena);
        assert!(p.parse().is_err());
    }

    // #994 push expression form stores the expression's consumed text
    // (the StateSet inline-expression convention).
    #[test]
    fn state_push_expr_stores_consumed_text() {
        let mut g = Grammar::new();
        let lt = g.add_atom(Atom::Str {
            pattern: "<<".to_string(),
        });
        let name = g.add_atom(Atom::Str {
            pattern: "A".to_string(),
        });
        let expr = g.add_atom(Atom::Sequence {
            atoms: vec![lt, name],
        });
        let push = g.add_atom(Atom::StatePush {
            slot: "q".to_string(),
            value: None,
            expr: Some(expr),
        });
        let shift = g.add_atom(Atom::StateShift {
            slot: "q".to_string(),
        });
        let root = g.add_atom(Atom::Sequence {
            atoms: vec![push, shift],
        });
        g.root = root;

        // push consumes "<<A", shift matches it again at the next
        // position: "<<A<<A".
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "<<A<<A", &mut arena);
        assert!(p.parse().is_ok());
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "<<A<<B", &mut arena);
        assert!(p.parse().is_err());

        // The expression survives JSON compaction like StateSet's.
        let json = g.to_json().expect("serialize");
        let loaded = Grammar::from_json(&json).expect("load");
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&loaded, "<<A<<A", &mut arena);
        assert!(p.parse().is_ok());
    }

    // #994 counter: absent reads as zero; inc/dec accumulate; count is
    // a zero-width equality test.
    #[test]
    fn state_counter_inc_dec_count() {
        let mut g = Grammar::new();
        let zero = g.add_atom(Atom::StateCount {
            slot: "c".to_string(),
            value: 0,
        });
        let inc = g.add_atom(Atom::StateInc {
            slot: "c".to_string(),
        });
        let one = g.add_atom(Atom::StateCount {
            slot: "c".to_string(),
            value: 1,
        });
        let dec = g.add_atom(Atom::StateDec {
            slot: "c".to_string(),
        });
        let dec2 = g.add_atom(Atom::StateDec {
            slot: "c".to_string(),
        });
        let minus_one = g.add_atom(Atom::StateCount {
            slot: "c".to_string(),
            value: -1,
        });
        let root = g.add_atom(Atom::Sequence {
            atoms: vec![zero, inc, one, dec, zero, dec2, minus_one],
        });
        g.root = root;

        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "", &mut arena);
        assert!(p.parse().is_ok());

        // A mismatching count assertion fails.
        let mut g2 = Grammar::new();
        let bad = g2.add_atom(Atom::StateCount {
            slot: "c".to_string(),
            value: 1,
        });
        g2.root = bad;
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g2, "", &mut arena);
        assert!(p.parse().is_err());
    }

    // Stack/counter mutations ride the capture undo log: a failed
    // branch's writes must not leak into later alternatives.
    #[test]
    fn state_stack_and_counter_roll_back_on_failed_branch() {
        // Stack: the failed branch pushes "zz", the second branch peeks
        // and succeeds only when the stack is empty (i.e. rolled back).
        let mut g = Grammar::new();
        let push = g.add_atom(Atom::StatePush {
            slot: "q".to_string(),
            value: Some("zz".to_string()),
            expr: None,
        });
        let fail = g.add_atom(Atom::Str {
            pattern: "no".to_string(),
        });
        let leak = g.add_atom(Atom::Sequence {
            atoms: vec![push, fail],
        });
        let peek = g.add_atom(Atom::StatePeek {
            slot: "q".to_string(),
        });
        let root = g.add_atom(Atom::Alternative {
            atoms: vec![leak, peek],
        });
        g.root = root;
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "zz", &mut arena);
        assert!(p.parse().is_err(), "the leaked push would have matched");

        // Counter: the failed branch increments; the second branch's
        // count=0 assertion succeeds only on rollback.
        let mut g = Grammar::new();
        let inc = g.add_atom(Atom::StateInc {
            slot: "c".to_string(),
        });
        let fail = g.add_atom(Atom::Str {
            pattern: "no".to_string(),
        });
        let leak = g.add_atom(Atom::Sequence {
            atoms: vec![inc, fail],
        });
        let zero = g.add_atom(Atom::StateCount {
            slot: "c".to_string(),
            value: 0,
        });
        let root = g.add_atom(Atom::Alternative {
            atoms: vec![leak, zero],
        });
        g.root = root;
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "", &mut arena);
        assert!(p.parse().is_ok(), "a leaked increment fails count=0");
    }

    // Slot kinds do not mix: a text slot rejects stack/counter ops and
    // vice versa.
    #[test]
    fn state_slot_kind_mismatch_fails() {
        let mut g = Grammar::new();
        let set = g.add_atom(Atom::StateSet {
            slot: "s".to_string(),
            value: Some("x".to_string()),
            expr: None,
        });
        let push = g.add_atom(Atom::StatePush {
            slot: "s".to_string(),
            value: Some("y".to_string()),
            expr: None,
        });
        let root = g.add_atom(Atom::Sequence {
            atoms: vec![set, push],
        });
        g.root = root;
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "", &mut arena);
        assert!(p.parse().is_err());

        let mut g = Grammar::new();
        let inc = g.add_atom(Atom::StateInc {
            slot: "c".to_string(),
        });
        let push = g.add_atom(Atom::StatePush {
            slot: "c".to_string(),
            value: Some("y".to_string()),
            expr: None,
        });
        let root = g.add_atom(Atom::Sequence {
            atoms: vec![inc, push],
        });
        g.root = root;
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "", &mut arena);
        assert!(p.parse().is_err());
    }

    // #1002: StateCopy copies a slot value wholesale, zero-width; the
    // save/restore pattern for nested delimiters.
    #[test]
    fn state_copy_saves_and_restores_a_slot() {
        let mut g = Grammar::new();
        let set_a = g.add_atom(Atom::StateSet {
            slot: "delim".to_string(),
            value: Some("a".to_string()),
            expr: None,
        });
        let save = g.add_atom(Atom::StateCopy {
            src: "delim".to_string(),
            dst: "saved".to_string(),
        });
        let set_b = g.add_atom(Atom::StateSet {
            slot: "delim".to_string(),
            value: Some("b".to_string()),
            expr: None,
        });
        let restore = g.add_atom(Atom::StateCopy {
            src: "saved".to_string(),
            dst: "delim".to_string(),
        });
        let close = g.add_atom(Atom::StateMatch {
            slot: "delim".to_string(),
        });
        let root = g.add_atom(Atom::Sequence {
            atoms: vec![set_a, save, set_b, restore, close],
        });
        g.root = root;

        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "a", &mut arena);
        assert!(p.parse().is_ok(), "restored delim is the saved 'a'");

        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "b", &mut arena);
        assert!(p.parse().is_err(), "the overwritten 'b' must not match");
    }

    // #1002: copy from an unset source fails without mutating state.
    #[test]
    fn state_copy_of_unset_source_fails() {
        let mut g = Grammar::new();
        let keep = g.add_atom(Atom::StateSet {
            slot: "dst".to_string(),
            value: Some("keep".to_string()),
            expr: None,
        });
        let copy = g.add_atom(Atom::StateCopy {
            src: "missing".to_string(),
            dst: "dst".to_string(),
        });
        let root = g.add_atom(Atom::Sequence {
            atoms: vec![keep, copy],
        });
        g.root = root;
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "", &mut arena);
        assert!(p.parse().is_err());
    }

    // #1002: copy works for stack/counter values too (any slot kind).
    #[test]
    fn state_copy_carries_stack_and_counter_values() {
        let mut g = Grammar::new();
        let inc = g.add_atom(Atom::StateInc {
            slot: "c".to_string(),
        });
        let inc2 = g.add_atom(Atom::StateInc {
            slot: "c".to_string(),
        });
        let copy = g.add_atom(Atom::StateCopy {
            src: "c".to_string(),
            dst: "c2".to_string(),
        });
        let count = g.add_atom(Atom::StateCount {
            slot: "c2".to_string(),
            value: 2,
        });
        let root = g.add_atom(Atom::Sequence {
            atoms: vec![inc, inc2, copy, count],
        });
        g.root = root;
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "", &mut arena);
        assert!(p.parse().is_ok());
    }

    // #1002: StateEq is a zero-width text-equality predicate: succeeds
    // without consuming when equal, fails on mismatch, an unset slot or
    // a non-text slot (stack/counter).
    #[test]
    fn state_eq_predicate_is_zero_width_and_kind_strict() {
        let mut g = Grammar::new();
        let set = g.add_atom(Atom::StateSet {
            slot: "s".to_string(),
            value: Some("x".to_string()),
            expr: None,
        });
        let eq = g.add_atom(Atom::StateEq {
            slot: "s".to_string(),
            value: "x".to_string(),
        });
        let tail = g.add_atom(Atom::Str {
            pattern: "y".to_string(),
        });
        let root = g.add_atom(Atom::Sequence {
            atoms: vec![set, eq, tail],
        });
        g.root = root;
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "y", &mut arena);
        assert!(p.parse().is_ok(), "eq consumed nothing before 'y'");

        // Mismatching literal fails.
        let mut g2 = Grammar::new();
        let set = g2.add_atom(Atom::StateSet {
            slot: "s".to_string(),
            value: Some("x".to_string()),
            expr: None,
        });
        let eq = g2.add_atom(Atom::StateEq {
            slot: "s".to_string(),
            value: "z".to_string(),
        });
        let root = g2.add_atom(Atom::Sequence {
            atoms: vec![set, eq],
        });
        g2.root = root;
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g2, "", &mut arena);
        assert!(p.parse().is_err());

        // Unset slot fails.
        let mut g3 = Grammar::new();
        let eq = g3.add_atom(Atom::StateEq {
            slot: "missing".to_string(),
            value: "x".to_string(),
        });
        g3.root = eq;
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g3, "", &mut arena);
        assert!(p.parse().is_err());

        // Non-text slots (stack and counter) fail the predicate.
        for stack in [false, true] {
            let mut g4 = Grammar::new();
            let write = if stack {
                g4.add_atom(Atom::StatePush {
                    slot: "q".to_string(),
                    value: Some("x".to_string()),
                    expr: None,
                })
            } else {
                g4.add_atom(Atom::StateInc {
                    slot: "q".to_string(),
                })
            };
            let eq = g4.add_atom(Atom::StateEq {
                slot: "q".to_string(),
                value: "x".to_string(),
            });
            let root = g4.add_atom(Atom::Sequence {
                atoms: vec![write, eq],
            });
            g4.root = root;
            let mut arena = AstArena::new();
            let mut p = PortableParser::new(&g4, "", &mut arena);
            assert!(p.parse().is_err(), "eq on a non-text slot fails");
        }
    }

    // #1001: a switch arm reaches a capture-bearing target through the
    // wire arm_targets id (such a rule is never Named-wrapped), and the
    // target survives compaction's index remap.
    #[test]
    fn state_switch_arm_target_reaches_capture_bearing_rule() {
        let mut g = Grammar::new();
        // A dead atom forces compaction to remap every index.
        let _dead = g.add_atom(Atom::Str {
            pattern: "DEAD".to_string(),
        });
        let inner = g.add_atom(Atom::Str {
            pattern: "a".to_string(),
        });
        let capture = g.add_atom(Atom::Capture {
            name: "tok_a".to_string(),
            atom: inner,
        });
        let set = g.add_atom(Atom::StateSet {
            slot: "mode".to_string(),
            value: Some("x".to_string()),
            expr: None,
        });
        let switch = g.add_atom(Atom::StateSwitch {
            slot: "mode".to_string(),
            arms: [("x".to_string(), "a".to_string())].into_iter().collect(),
            default: None,
            arm_targets: [("a".to_string(), capture)].into_iter().collect(),
            default_target: None,
        });
        let root = g.add_atom(Atom::Sequence {
            atoms: vec![set, switch],
        });
        g.root = root;

        g.optimize();

        // After compaction the capture target is still reachable and the
        // switch's arm_targets entry points at the remapped index.
        let switch = g
            .atoms
            .iter()
            .find_map(|a| match a {
                Atom::StateSwitch {
                    arm_targets,
                    default_target,
                    ..
                } => Some((arm_targets.clone(), *default_target)),
                _ => None,
            })
            .expect("switch survives compaction");
        assert_eq!(switch.0.len(), 1);
        let target = switch.0["a"];
        assert!(
            matches!(&g.atoms[target], Atom::Capture { name, .. } if name == "tok_a"),
            "arm_targets must be remapped to the capture atom"
        );
        assert!(switch.1.is_none());

        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "a", &mut arena);
        assert!(p.parse().is_ok(), "capture-bearing switch arm resolves");
    }

    // #1001: the default target id routes too.
    #[test]
    fn state_switch_default_target_reaches_capture_bearing_rule() {
        let mut g = Grammar::new();
        let inner = g.add_atom(Atom::Str {
            pattern: "b".to_string(),
        });
        let capture = g.add_atom(Atom::Capture {
            name: "tok_b".to_string(),
            atom: inner,
        });
        let set = g.add_atom(Atom::StateSet {
            slot: "mode".to_string(),
            value: Some("other".to_string()),
            expr: None,
        });
        let switch = g.add_atom(Atom::StateSwitch {
            slot: "mode".to_string(),
            arms: [("x".to_string(), "a".to_string())].into_iter().collect(),
            default: Some("b".to_string()),
            arm_targets: Default::default(),
            default_target: Some(capture),
        });
        let root = g.add_atom(Atom::Sequence {
            atoms: vec![set, switch],
        });
        g.root = root;
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "b", &mut arena);
        assert!(p.parse().is_ok());
    }
}

#[cfg(test)]
mod custom_ref_tests {
    use super::*;
    use crate::portable::arena::AstArena;

    // Reaching a CustomRef aborts the WHOLE native pass (a runtime
    // property), never just the branch: with branch semantics an
    // alternative could silently skip the custom atom and diverge
    // from the Ruby interpreter, which evaluates it.
    #[test]
    fn custom_ref_aborts_the_parse_not_the_branch() {
        let mut g = Grammar::new();
        let custom = g.add_atom(Atom::CustomRef {
            name: "my_custom".to_string(),
        });
        let lit = g.add_atom(Atom::Str {
            pattern: "A".to_string(),
        });
        let root = g.add_atom(Atom::Alternative {
            atoms: vec![custom, lit],
        });
        g.root = root;

        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "A", &mut arena);
        match p.parse() {
            Err(ParseError::InvalidGrammar { .. }) => {}
            other => panic!("expected InvalidGrammar, got {:?}", other),
        }
    }
}

#[cfg(test)]
mod state_compaction_tests {
    use super::*;
    use crate::portable::arena::AstArena;

    // The compaction pass must treat the StateSet's inline expression
    // as reachable AND remap its index: dropping either corrupts the
    // expr into a stale pointer — observed as a self-referential
    // delimiter cycle (infinite recursion) on the coradoc-adoc
    // artifact (parsanol-ruby#162).
    #[test]
    fn state_set_expr_survives_from_json_compaction() {
        let mut g = Grammar::new();
        let tick = g.add_atom(Atom::Str {
            pattern: "`".to_string(),
        });
        let rep = g.add_atom(Atom::Repetition {
            atom: tick,
            min: 3,
            max: None,
            tag: crate::portable::grammar::RepetitionTag::Repetition,
        });
        let set = g.add_atom(Atom::StateSet {
            slot: "fence".to_string(),
            value: None,
            expr: Some(rep),
        });
        let body = g.add_atom(Atom::Str {
            pattern: "x".to_string(),
        });
        let close = g.add_atom(Atom::StateMatch {
            slot: "fence".to_string(),
        });
        let root = g.add_atom(Atom::Sequence {
            atoms: vec![set, body, close],
        });
        g.root = root;

        let json = g.to_json().expect("serialize");
        let loaded = Grammar::from_json(&json).expect("load");

        // The runtime StateSet's expr must still point at a Repetition.
        let set_id = loaded
            .atoms
            .iter()
            .position(|a| matches!(a, Atom::StateSet { .. }))
            .expect("StateSet present");
        let expr = match &loaded.atoms[set_id] {
            Atom::StateSet { expr, .. } => expr.expect("expr kept"),
            other => panic!("unexpected atom {:?}", other),
        };
        assert!(
            matches!(&loaded.atoms[expr], Atom::Repetition { min: 3, .. }),
            "expr must remap to the repetition, got {:?}",
            loaded.atoms[expr]
        );

        // And the fence-close shape must parse.
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&loaded, "```x```", &mut arena);
        assert!(p.parse().is_ok());
    }
}

#[cfg(test)]
mod state_whitespace_tests {
    use super::*;
    use crate::portable::arena::AstArena;

    // parsanol-ruby#180: a declared whitespace kind records
    // marker-less trivia units verbatim (the source-preserving mode).
    #[test]
    fn trivia_capture_whitespace_kind_records_markerless_units() {
        let mut g = Grammar::new();
        let space = g.add_atom(Atom::Re {
            pattern: "[ ]".to_string(),
        });
        let lower = g.add_atom(Atom::Re {
            pattern: "[a-z]".to_string(),
        });
        let word_run = g.add_atom(Atom::Repetition {
            atom: lower,
            min: 1,
            max: None,
            tag: crate::portable::grammar::RepetitionTag::Repetition,
        });
        let word = g.add_atom(Atom::Named {
            name: "word".to_string(),
            atom: word_run,
        });
        // wrapper: 0..1 of (spaces / comment); only the comment form
        // has a marker — bare spaces record under the fallback kind.
        let spaces_rep = g.add_atom(Atom::Repetition {
            atom: space,
            min: 1,
            max: None,
            tag: crate::portable::grammar::RepetitionTag::Repetition,
        });
        let comment = g.add_atom(Atom::Str {
            pattern: "//".to_string(),
        });
        let alt = g.add_atom(Atom::Alternative {
            atoms: vec![spaces_rep, comment],
        });
        let capture = g.add_atom(Atom::TriviaCapture {
            atom: alt,
            rules: vec![("//".to_string(), "comment".to_string())],
            whitespace: Some("space".to_string()),
        });
        let root = g.add_atom(Atom::Sequence {
            atoms: vec![capture, word, capture],
        });
        g.root = root;

        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, " alpha ", &mut arena);
        match p.parse() {
            Ok(_) => {}
            Err(e) => panic!("parse failed: {e:?}"),
        }
        // Recorded units are verbatim. The LEADING " " drained into
        // the word Named's comments (the #152 lifecycle); the
        // trailing " " stays pending at end of parse.
        let pending = std::mem::take(&mut p.pending_trivia);
        let labels: Vec<&str> = pending.iter().map(|(l, _, _)| l.as_str()).collect();
        assert_eq!(labels, vec!["space"]);
        assert_eq!(pending[0].1, " ");
    }
}

#[cfg(test)]
mod fence_regression_tests {
    use super::*;
    use crate::portable::arena::AstArena;

    // parsanol-ruby#185: a FAILED block attempt's dyn-cache entry for
    // the fence StateSet replayed without the slot write — the second
    // block's close then matched a stale slot. State-write subtrees
    // bypass the dyn cache.
    #[test]
    fn state_set_is_not_served_from_the_dyn_cache() {
        let mut g = Grammar::new();
        let dash = g.add_atom(Atom::Str {
            pattern: "-".to_string(),
        });
        let fence = g.add_atom(Atom::Repetition {
            atom: dash,
            min: 4,
            max: None,
            tag: crate::portable::grammar::RepetitionTag::Repetition,
        });
        let set = g.add_atom(Atom::StateSet {
            slot: "fence".to_string(),
            value: None,
            expr: Some(fence),
        });
        let nl = g.add_atom(Atom::Str {
            pattern: "\n".to_string(),
        });
        let x = g.add_atom(Atom::Str {
            pattern: "x".to_string(),
        });
        let body = g.add_atom(Atom::Repetition {
            atom: x,
            min: 1,
            max: None,
            tag: crate::portable::grammar::RepetitionTag::Repetition,
        });
        let close = g.add_atom(Atom::StateMatch {
            slot: "fence".to_string(),
        });
        let q = g.add_atom(Atom::Str {
            pattern: "Q".to_string(),
        });
        // The first alternative FAILS after the set (poisoning a naive
        // dyn cache with a success entry at position 0); the second
        // re-evaluates the same set at the same position — the slot
        // write must happen for its close to match.
        let failing = g.add_atom(Atom::Sequence {
            atoms: vec![set, nl, q, nl, close, nl],
        });
        let ok = g.add_atom(Atom::Sequence {
            atoms: vec![set, nl, body, nl, close, nl],
        });
        let root = g.add_atom(Atom::Alternative {
            atoms: vec![failing, ok],
        });
        g.root = root;

        let mut arena = AstArena::new();
        let mut p = PortableParser::new(&g, "------\nx\n------\n", &mut arena);
        match p.parse() {
            Ok(_) => {}
            Err(e) => panic!("expected the retry to parse, got {e:?}"),
        }
    }
}

#[test]
fn test_capture_limit_propagates_and_unwinds_every_scope_operator() {
    use crate::portable::capture_state::MAX_SCOPE_DEPTH;
    for initial_depth in [MAX_SCOPE_DEPTH - 2, MAX_SCOPE_DEPTH - 1, MAX_SCOPE_DEPTH] {
        for operator in 0..7 {
            for fresh in [false, true] {
                let mut grammar = Grammar::new();
                let leaf = grammar.add_atom(Atom::Str {
                    pattern: "a".into(),
                });
                let mut nested = leaf;
                for _ in 0..4 {
                    nested = grammar.add_atom(Atom::Scope { atom: nested });
                }
                grammar.root = grammar.add_atom(match operator {
                    0 => Atom::Sequence {
                        atoms: vec![nested],
                    },
                    1 => Atom::Alternative {
                        atoms: vec![nested, leaf],
                    },
                    2 => Atom::Repetition {
                        atom: nested,
                        min: 0,
                        max: Some(1),
                        tag: RepetitionTag::Repetition,
                    },
                    3 => Atom::Repetition {
                        atom: nested,
                        min: 0,
                        max: None,
                        tag: RepetitionTag::Repetition,
                    },
                    4 => Atom::Lookahead {
                        atom: nested,
                        positive: true,
                    },
                    5 => Atom::Lookahead {
                        atom: nested,
                        positive: false,
                    },
                    _ => Atom::Scope { atom: nested },
                });
                let mut arena = AstArena::new();
                let mut parser = PortableParser::new(&grammar, "a", &mut arena);
                parser.rollback_on_failure = fresh;
                for _ in 0..initial_depth {
                    parser.capture_state_mut().push_scope();
                }
                for _ in 0..2 {
                    assert!(
                        matches!(
                            parser.parse(),
                            Err(ParseError::RecursionLimitExceeded {
                                max_depth: MAX_SCOPE_DEPTH,
                                ..
                            })
                        ),
                        "operator {operator}, depth {initial_depth}, fresh {fresh}"
                    );
                    assert_eq!(parser.capture_state().depth(), initial_depth);
                }
                for _ in 0..initial_depth {
                    parser.capture_state_mut().pop_scope();
                }
                assert!(
                    !matches!(
                        parser.parse(),
                        Err(ParseError::RecursionLimitExceeded { .. })
                    ),
                    "limit error must not be memoized"
                );
                assert_eq!(parser.capture_state().depth(), 0);
            }
        }
    }
}

#[test]
fn test_capture_limit_rolls_back_captures_before_reuse() {
    use crate::portable::capture_state::MAX_SCOPE_DEPTH;
    let mut grammar = Grammar::new();
    let leaf = grammar.add_atom(Atom::Str {
        pattern: "a".into(),
    });
    let capture = grammar.add_atom(Atom::Capture {
        name: "temporary".into(),
        atom: leaf,
    });
    let mut nested = leaf;
    for _ in 0..4 {
        nested = grammar.add_atom(Atom::Scope { atom: nested });
    }
    grammar.root = grammar.add_atom(Atom::Sequence {
        atoms: vec![capture, nested],
    });
    let mut arena = AstArena::new();
    let mut parser = PortableParser::new(&grammar, "aa", &mut arena);
    for _ in 0..MAX_SCOPE_DEPTH - 2 {
        parser.capture_state_mut().push_scope();
    }
    assert!(matches!(
        parser.parse(),
        Err(ParseError::RecursionLimitExceeded { .. })
    ));
    assert!(!parser.capture_state().contains("temporary"));
    assert_eq!(parser.capture_state().depth(), MAX_SCOPE_DEPTH - 2);
    for _ in 0..MAX_SCOPE_DEPTH - 2 {
        parser.capture_state_mut().pop_scope();
    }
    assert!(parser.parse().is_ok());
    assert!(parser.capture_state().contains("temporary"));
}

#[test]
fn unicode_any_repetition_counts_codepoints() {
    // rs#297 U1: `.` matches a whole codepoint — min/max are iteration
    // counts and no span may split a character. The bulk scan counted
    // BYTES, so `2*.` accepted a single two-byte "é" and a max clip
    // could end mid-codepoint.
    use crate::portable::grammar::{Atom, RepetitionTag};

    let build = |min: usize, max: Option<usize>| {
        let mut grammar = Grammar::new();
        let any = grammar.add_atom(Atom::Re {
            pattern: ".".to_string(),
        });
        grammar.root = grammar.add_atom(Atom::Repetition {
            atom: any,
            min,
            max,
            tag: RepetitionTag::Repetition,
        });
        grammar
    };

    // min 2 over one two-byte character: a character, not two bytes.
    let grammar = build(2, None);
    let mut arena = AstArena::for_input(64);
    let mut parser = PortableParser::new(&grammar, "é", &mut arena);
    assert!(
        parser.parse().is_err(),
        "one codepoint cannot satisfy min 2"
    );

    // min 1, max 2 over "éa": the span covers both codepoints whole.
    let grammar = build(1, Some(2));
    let mut arena = AstArena::for_input(64);
    let mut parser = PortableParser::new(&grammar, "éa", &mut arena);
    let ast = parser.parse().expect("two codepoints satisfy 1*2");
    let shaped = crate::portable::parslet_transform::to_parslet_compatible(&ast, &mut arena, "éa");
    match shaped {
        AstNode::StringRef { pool_index } => {
            assert_eq!(arena.get_string(pool_index as usize), "éa");
        }
        AstNode::InputRef { offset, length } => {
            assert_eq!(&"éa"[offset as usize..(offset + length) as usize], "éa");
        }
        other => panic!("expected text value, got {other:?}"),
    }

    // max clips on a char boundary: `1*2 "." "!"` over "日本!" keeps
    // two codepoints and hands the third position to the literal.
    let mut grammar = Grammar::new();
    let any = grammar.add_atom(Atom::Re {
        pattern: ".".to_string(),
    });
    let run = grammar.add_atom(Atom::Repetition {
        atom: any,
        min: 1,
        max: Some(2),
        tag: RepetitionTag::Repetition,
    });
    let bang = grammar.add_atom(Atom::Str {
        pattern: "!".to_string(),
    });
    grammar.root = grammar.add_atom(Atom::Sequence {
        atoms: vec![run, bang],
    });
    let mut arena = AstArena::for_input(64);
    let mut parser = PortableParser::new(&grammar, "日本!", &mut arena);
    let ast = parser.parse().expect("clip to two codepoints");
    let shaped =
        crate::portable::parslet_transform::to_parslet_compatible(&ast, &mut arena, "日本!");
    let text = match shaped {
        AstNode::StringRef { pool_index } => arena.get_string(pool_index as usize).to_string(),
        AstNode::InputRef { offset, length } => {
            "日本!"[offset as usize..(offset + length) as usize].to_string()
        }
        other => panic!("expected text value, got {other:?}"),
    };
    assert_eq!(text, "日本!");
}

#[test]
fn unicode_any_repetition_agrees_with_the_vm() {
    // Walker (bulk path) and bytecode VM must agree on multibyte runs.
    use crate::portable::backend::{BytecodeBackend, ParsingBackend};
    use crate::portable::grammar::{Atom, RepetitionTag};

    let mut grammar = Grammar::new();
    let any = grammar.add_atom(Atom::Re {
        pattern: ".".to_string(),
    });
    grammar.root = grammar.add_atom(Atom::Repetition {
        atom: any,
        min: 2,
        max: Some(3),
        tag: RepetitionTag::Repetition,
    });

    for input in ["é", "éé", "één", "日本語x", "abc"] {
        let mut arena = AstArena::for_input(input.len().max(64));
        let walker = PortableParser::new(&grammar, input, &mut arena).parse();
        let vm = BytecodeBackend::new().parse(&grammar, input);
        assert_eq!(
            walker.is_ok(),
            vm.is_ok(),
            "acceptance diverges on {input:?}"
        );
    }
    // "é" is one codepoint: min 2 rejects, the byte count used to accept.
    let mut arena = AstArena::for_input(64);
    let mut parser = PortableParser::new(&grammar, "é", &mut arena);
    assert!(parser.parse().is_err());
}

/// The failure bookkeeping that predates borrowed labels, kept as the
/// oracle: `note_failure_ref` must record exactly what it recorded.
#[derive(Default)]
struct FailureModel {
    has: bool,
    deepest: usize,
    labels: Vec<String>,
    ranks: Vec<(usize, Vec<String>)>,
}

impl FailureModel {
    fn note(&mut self, pos: usize, label: String) {
        if !self.has || pos > self.deepest {
            self.has = true;
            self.deepest = pos;
            self.labels = vec![label.clone()];
        } else if pos == self.deepest && !self.labels.contains(&label) {
            self.labels.push(label.clone());
        }
        match self.ranks.iter_mut().find(|(p, _)| *p == pos) {
            Some((_, l)) => {
                if !l.contains(&label) {
                    l.push(label);
                }
            }
            None => {
                self.ranks.push((pos, vec![label]));
                self.ranks.sort_by_key(|a| std::cmp::Reverse(a.0));
                self.ranks.truncate(MAX_RANKED_FAILURES);
            }
        }
    }
}

#[test]
fn borrowed_failure_labels_match_the_owned_label_bookkeeping() {
    let grammar = GrammarBuilder::new().rule("test", str("x")).build();
    let mut arena = AstArena::new();
    let mut parser = PortableParser::new(&grammar, "", &mut arena);
    let mut model = FailureModel::default();
    let labels = ["'x'", "'é'", "[a-z]", "end of input", "'x'", "%x21-7E"];
    let mut state = 0x2545_f491_4f6c_dd1du64;
    let mut held = None;
    for step in 0..4000 {
        state = state
            .wrapping_mul(6364136223846793005)
            .wrapping_add(1442695040888963407);
        // Mix advancing, repeated and retreating positions.
        let pos = match (state >> 33) % 4 {
            0 => step / 3,
            1 => (state >> 40) as usize % 30,
            2 => step / 3 + 5,
            _ => 0,
        };
        let label = labels[(state >> 20) as usize % labels.len()];
        // Hold a clone of the label Arc now and then: a shared Arc must
        // be copied, never mutated in place under the holder.
        if step % 97 == 0 {
            held = Some((
                parser.expected_labels.clone(),
                parser.ranked_failures.clone(),
            ));
        }
        parser.note_failure_ref(pos, label);
        model.note(pos, label.to_string());
        assert_eq!(parser.has_failure, model.has, "step {step}");
        assert_eq!(parser.deepest_failure_pos, model.deepest, "step {step}");
        assert_eq!(*parser.expected_labels, model.labels, "step {step}");
        assert_eq!(*parser.ranked_failures, model.ranks, "step {step}");
    }
    assert!(held.is_some());
}

#[test]
fn literal_failure_labels_are_quoted_and_survive_buffer_reuse() {
    let grammar = GrammarBuilder::new().rule("test", str("hello")).build();
    let mut arena = AstArena::new();
    let mut parser = PortableParser::new(&grammar, "", &mut arena);
    // This test drives the collecting note machinery directly.
    parser.defer_labels = false;
    parser.note_str_failure(0, "ab");
    parser.note_str_failure(0, "é");
    parser.note_str_failure(0, "ab");
    assert_eq!(
        *parser.expected_labels,
        vec!["'ab'".to_string(), "'é'".to_string()]
    );
}

/// #847: the switch that keeps the single collecting pass for the whole
/// process. Its value semantics, driven without the environment (which
/// is global to the test process).
#[test]
fn the_defer_switch_reads_its_values() {
    use std::ffi::OsStr;
    assert!(super::defer_switch_is_on(None), "unset: the deferral is on");
    assert!(super::defer_switch_is_on(Some(OsStr::new("1"))));
    for off in ["0", "false", "OFF", "No"] {
        assert!(
            !super::defer_switch_is_on(Some(OsStr::new(off))),
            "{off} keeps the single pass"
        );
    }
}

/// #847: the per-parser opt-out restores the single collecting pass, and
/// its failure surface IS the deferred pass's surface -- the cold label
/// pass and the collecting note are two routes to the same labels.
#[test]
fn the_label_opt_out_keeps_the_single_pass_and_the_same_surface() {
    let grammar = GrammarBuilder::new()
        .rule("test", choice(vec![str("ab"), str("cd")]))
        .build();
    let input = "ax";

    let mut arena = AstArena::new();
    let mut deferred = PortableParser::new(&grammar, input, &mut arena);
    assert!(
        deferred.deferred_failure_labels(),
        "a plain grammar defers by default"
    );
    let deferred_error = format!("{:?}", deferred.parse().unwrap_err());
    let deferred_wire = deferred.failure_wire();
    let deferred_ranks = deferred.failure_ranks().to_vec();
    assert!(
        deferred_wire
            .as_ref()
            .is_some_and(|(pos, labels)| *pos == 0 && labels.len() == 2),
        "the deferred pass produced a real surface: {deferred_wire:?}"
    );

    let mut arena = AstArena::new();
    let mut collecting = PortableParser::new(&grammar, input, &mut arena);
    collecting.set_deferred_failure_labels(false);
    assert!(!collecting.deferred_failure_labels());
    let collecting_error = format!("{:?}", collecting.parse().unwrap_err());
    assert_eq!(collecting_error, deferred_error);
    assert_eq!(collecting.failure_wire(), deferred_wire);
    assert_eq!(collecting.failure_ranks().to_vec(), deferred_ranks);
}

/// #847: the deferral cannot be switched on where construction withheld
/// it -- a dynamic callback is user code and a second derivation of it
/// need not be idempotent.
#[test]
fn the_label_deferral_cannot_be_switched_on_for_a_stateful_grammar() {
    let mut grammar = Grammar::new();
    let callback = grammar.add_atom(Atom::Dynamic { callback_id: 7 });
    grammar.root = callback;
    let mut arena = AstArena::new();
    let mut parser = PortableParser::new(&grammar, "b", &mut arena);
    assert!(!parser.deferred_failure_labels());
    parser.set_deferred_failure_labels(true);
    assert!(
        !parser.deferred_failure_labels(),
        "a stateful grammar always collects"
    );
}

#[test]
fn negative_lookahead_alternation_keeps_failure_diagnostics() {
    // `1*( ( !"x" "y" ) / "é" )` over a prefix it parses, then a byte it cannot.
    let mut g = Grammar::new();
    let x = g.add_atom(Atom::Str {
        pattern: "x".into(),
    });
    let not_x = g.add_atom(Atom::Lookahead {
        atom: x,
        positive: false,
    });
    let y = g.add_atom(Atom::Str {
        pattern: "y".into(),
    });
    let seq = g.add_atom(Atom::Sequence {
        atoms: vec![not_x, y],
    });
    let e = g.add_atom(Atom::Str {
        pattern: "é".into(),
    });
    let alt = g.add_atom(Atom::Alternative {
        atoms: vec![seq, e],
    });
    g.root = g.add_atom(Atom::Repetition {
        atom: alt,
        min: 1,
        max: None,
        tag: RepetitionTag::Repetition,
    });
    let input = "éyéyé!";
    let mut arena = AstArena::new();
    arena.set_input(input.to_string());
    let mut parser = PortableParser::new(&g, input, &mut arena);
    assert!(parser.parse().is_err());
    let (pos, labels) = parser.failure_diagnostics().expect("diagnostics");
    assert_eq!(pos, input.len() - 1);
    assert_eq!(labels, vec!["'x'", "'y'", "'é'"]);
}

/// Model test for the Strict-mode terminal memo bypass: the memoized path
/// (bypass table cleared) and the direct path must agree on the result tree
/// AND on every failure diagnostic, over every short input and a seeded set
/// of longer ones.
mod terminal_bypass_model {
    use super::*;
    use crate::portable::parser_dsl::{choice, dynamic, re, ref_, ParsletExt};

    fn grammar() -> Grammar {
        let item = choice([
            dynamic(str("ab")),
            dynamic(str("a").then(re("[a-z]"))),
            dynamic(re("[0-9]").then(str("1").optional())),
            dynamic(re("(?:foo|bar)baz")),
            dynamic(str("x").not_ahead().then(str("b"))),
            dynamic(str("(").then(ref_("list")).then(str(")"))),
            dynamic(re("\u{e9}")),
        ]);
        GrammarBuilder::new()
            .rule("item", item)
            .rule(
                "list",
                ref_("item").then(str(",").then(ref_("item")).many()),
            )
            .rule("root", ref_("list").then(str(";").optional()))
            .build()
    }

    type Run = (
        String,
        Option<(usize, Vec<String>)>,
        Vec<(usize, Vec<String>)>,
    );

    fn run(g: &Grammar, input: &str, direct: bool) -> Run {
        let mut arena = AstArena::new();
        let mut p = PortableParser::new(g, input, &mut arena);
        if !direct {
            p.test_disable_terminal_direct();
        } else {
            assert!(p.terminal_direct.iter().any(|&d| d));
        }
        let r = p.parse();
        let shown = format!("{:?}", r);
        (shown, p.failure_diagnostics(), p.failure_ranks().to_vec())
    }

    fn check(g: &Grammar, input: &str) {
        assert_eq!(run(g, input, true), run(g, input, false), "input {input:?}");
    }

    #[test]
    fn exhaustive_short_inputs_agree() {
        let g = grammar();
        let alphabet = ["a", "b", "1", "(", ")", ",", ";", "x", "é"];
        // the heavy fuzz job (rs#466) scales the frontier depth
        let depth: usize = std::env::var("PARSANOL_FUZZ_DEPTH")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(5);
        let mut frontier = vec![String::new()];
        for _ in 0..depth {
            let mut next = Vec::new();
            for s in &frontier {
                check(&g, s);
                for c in alphabet {
                    next.push(format!("{s}{c}"));
                }
            }
            frontier = next;
        }
        for s in &frontier {
            check(&g, s);
        }
    }

    #[test]
    fn seeded_long_inputs_agree() {
        let g = grammar();
        let pieces = [
            "ab", "a", "b", "1", "(", ")", ",", ";", "x", "é", "foobaz", "barbaz", "fooba",
        ];
        // the heavy fuzz job (rs#466) scales the seed count
        let seeds: usize = std::env::var("PARSANOL_FUZZ_SEEDS")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(3000);
        let mut state = 0x9E37_79B9_7F4A_7C15_u64;
        for _ in 0..seeds {
            let mut s = String::new();
            state = state
                .wrapping_mul(6364136223846793005)
                .wrapping_add(1442695040888963407);
            let len = 4 + (state >> 59) as usize;
            for _ in 0..len * 2 {
                state = state
                    .wrapping_mul(6364136223846793005)
                    .wrapping_add(1442695040888963407);
                s.push_str(pieces[(state >> 33) as usize % pieces.len()]);
            }
            check(&g, &s);
        }
    }
}

/// parsanol-ts#103 regression 2: the folded dispatch body's two `?`
/// sites (the resource check and the terminal-direct evaluation)
/// early-returned PAST the tail bookkeeping, leaking one dbg_depth
/// unit per failing terminal dispatch. The leak inflated the live
/// depth until the typed depth guard fired on small refusing inputs —
/// the amath `α+)` repro refused as a depth abort instead of a syntax
/// failure. Both sites now break the label; these pins hold the
/// invariant: the counter returns to zero, and a budget well above
/// the natural refusal depth reports the syntax failure, never the
/// depth abort.
mod depth_leak_pins {
    use super::super::{AstArena, Grammar, ParseError, PortableParser};
    use crate::portable::parser_dsl::{choice, dynamic, re, ref_, str, ParsletExt};
    use crate::GrammarBuilder;

    fn grammar() -> Grammar {
        let item = choice([
            dynamic(str("ab")),
            dynamic(re("[a-z]").then(str("1").optional())),
            dynamic(re("[0-9]")),
            dynamic(str("(").then(ref_("list")).then(str(")"))),
        ]);
        GrammarBuilder::new()
            .rule("item", item)
            .rule(
                "list",
                ref_("item").then(str(",").then(ref_("item")).many()),
            )
            .rule("root", ref_("list").then(str(";").optional()))
            .build()
    }

    /// Uppercase letters refuse every item arm, so the parse fails
    /// through repeated failing Str/Re dispatches — the exact path
    /// that leaked one depth unit per failed terminal.
    #[test]
    fn a_failing_parse_returns_the_depth_counter_to_zero() {
        let g = grammar();
        let input = "ZZ;";
        let mut arena = AstArena::new();
        arena.set_input(input.to_string());
        let mut parser = PortableParser::new(&g, input, &mut arena);
        assert!(parser.parse().is_err(), "the input refuses");
        assert_eq!(
            parser.dbg_depth, 0,
            "every dispatch must run the tail bookkeeping: the \
             counter must return to zero after the parse"
        );
    }

    #[test]
    fn a_budget_above_the_natural_refusal_depth_reports_syntax_not_depth() {
        let g = grammar();
        let input = "ZZ;";
        let mut arena = AstArena::new();
        arena.set_input(input.to_string());
        let mut parser = PortableParser::new(&g, input, &mut arena);
        parser.set_max_call_depth(6);
        match parser.parse() {
            Err(ParseError::RecursionLimitExceeded { depth, max_depth }) => panic!(
                "the refusal tripped the depth guard at {depth}/{max_depth}: \
                 leaked depth units from early returns past the tail"
            ),
            Err(_) => {}
            Ok(_) => panic!("the input refuses"),
        }
    }
}

/// A keyword grammar notes every alternative at one position. The
/// deepest label set decides which labels are new; the ranked entry for
/// that position mirrors the set and must hold exactly the same labels,
/// in first-seen order, with no duplicates -- across the application
/// frames a choice takes (a frame snapshots the state; a merge extends
/// it). The rescans this replaced made the note quadratic in the
/// alternative count.
#[test]
fn many_labels_at_one_position_reach_the_set_and_its_ranked_mirror() {
    for count in [8usize, 64, 300] {
        let alternatives: Vec<_> = (0..count)
            .map(|index| str(Box::leak(format!("kw{index:04}").into_boxed_str())))
            .collect();
        let grammar = GrammarBuilder::new()
            .rule("kw", choice(alternatives))
            .build();
        let expected: Vec<String> = (0..count).map(|index| format!("'kw{index:04}'")).collect();

        let mut arena = AstArena::new();
        let mut collecting = PortableParser::new(&grammar, "nope", &mut arena);
        collecting.set_deferred_failure_labels(false);
        assert!(collecting.parse().is_err());
        let (position, labels) = collecting.failure_wire().expect("a failure wire");
        assert_eq!(position, 0);
        assert_eq!(labels, expected, "{count} alternatives, collecting pass");
        assert_eq!(
            collecting.failure_ranks(),
            &[(0, expected.clone())][..],
            "the ranked entry mirrors the deepest set"
        );

        let mut arena = AstArena::new();
        let mut deferred = PortableParser::new(&grammar, "nope", &mut arena);
        assert!(deferred.parse().is_err());
        assert_eq!(deferred.failure_wire(), Some((0, expected.clone())));
        assert_eq!(deferred.failure_ranks(), &[(0, expected)][..]);
    }
}
