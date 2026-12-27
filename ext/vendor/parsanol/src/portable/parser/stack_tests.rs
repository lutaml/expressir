//! Runtime stack and public capture-result regressions.
use super::*;
use crate::portable::dynamic::{register_dynamic_callback, DynamicCallback, DynamicContext};

struct TagTail;
impl DynamicCallback for TagTail {
    fn resolve(&self, _context: &DynamicContext) -> Option<Atom> {
        Some(Atom::Str {
            pattern: ">".into(),
        })
    }
    fn description(&self) -> &str {
        "optional tag tail"
    }
}

fn right_recursive_grammar() -> Grammar {
    let mut grammar = Grammar::new();
    let rule = grammar.add_atom(Atom::Entity { atom: 0 });
    let letter = grammar.add_atom(Atom::Str {
        pattern: "x".into(),
    });
    let leaf = grammar.add_atom(Atom::Named {
        name: "text".into(),
        atom: letter,
    });
    let tail = grammar.add_atom(Atom::Named {
        name: "expression".into(),
        atom: rule,
    });
    let recursive = grammar.add_atom(Atom::Sequence {
        atoms: vec![leaf, tail],
    });
    let opening = grammar.add_atom(Atom::Str {
        pattern: "<".into(),
    });
    let dynamic = grammar.add_atom(Atom::Dynamic {
        callback_id: register_dynamic_callback(Box::new(TagTail)),
    });
    let tag = grammar.add_atom(Atom::Sequence {
        atoms: vec![opening, dynamic],
    });
    let body = grammar.add_atom(Atom::Alternative {
        atoms: vec![tag, recursive, leaf],
    });
    grammar.atoms[rule] = Atom::Entity { atom: body };
    grammar.root = rule;
    grammar
}

#[test]
fn right_recursive_native_walker_accepts_100_and_101_letters() {
    // Debug builds reserve much larger frames. The target regression uses
    // a 1MiB stack in release; debug suites exercise identical semantics with
    // enough headroom and must not abort the whole test process.
    let stack_size = if cfg!(debug_assertions) {
        16 * 1024 * 1024
    } else {
        1024 * 1024
    };
    std::thread::Builder::new()
        .stack_size(stack_size)
        .spawn(|| {
            for policy in [ParserCompatibility::Strict, ParserCompatibility::Parslet] {
                for length in [100, 101] {
                    let grammar = right_recursive_grammar();
                    let input = "x".repeat(length);
                    let mut arena = AstArena::new();
                    let mut parser = PortableParser::new(&grammar, &input, &mut arena);
                    parser.set_compatibility(policy).unwrap();
                    // This test measures the engine's own inline frames —
                    // the Windows release step runs it on this 1 MiB
                    // stack to catch per-level frame growth. It must not
                    // ride the worker (#905), which would hide that growth.
                    parser.set_stack_dispatch(StackDispatch::Caller);
                    let node = parser.parse().unwrap();
                    drop(parser);
                    // Walk iteratively so the test measures parser recursion,
                    // not an unrelated recursive tree conversion.
                    let mut pending = vec![node];
                    let mut spans = Vec::new();
                    let mut text_count = 0;
                    let mut expression_count = 0;
                    while let Some(node) = pending.pop() {
                        match node {
                            AstNode::InputRef { offset, length } => spans.push((offset, length)),
                            AstNode::Array { pool_index, length } => {
                                pending
                                    .extend(arena.get_array(pool_index as usize, length as usize));
                            }
                            AstNode::Hash { pool_index, length } => {
                                for (key, value) in
                                    arena.get_hash_items(pool_index as usize, length as usize)
                                {
                                    match key.as_str() {
                                        "text" => text_count += 1,
                                        "expression" => expression_count += 1,
                                        other => panic!("unexpected capture {other}"),
                                    }
                                    pending.push(value);
                                }
                            }
                            AstNode::StringRef { .. } => {} // structural sequence tag
                            other => panic!("unexpected node {other:?}"),
                        }
                    }
                    spans.sort_unstable();
                    let expected: Vec<_> = (0..length as u32).map(|offset| (offset, 1)).collect();
                    assert_eq!(spans, expected);
                    assert_eq!(text_count, length);
                    assert_eq!(expression_count, length - 1);
                }
            }
        })
        .unwrap()
        .join()
        .unwrap();
}

/// A host-callback-free right recursion: the same named shape as
/// [`right_recursive_grammar`] without the dynamic tag alternative, so
/// a derivation may leave the caller's thread for the parser stack
/// (#905).
fn deep_right_recursive_grammar() -> Grammar {
    let mut grammar = Grammar::new();
    let rule = grammar.add_atom(Atom::Entity { atom: 0 });
    let letter = grammar.add_atom(Atom::Str {
        pattern: "x".into(),
    });
    let leaf = grammar.add_atom(Atom::Named {
        name: "text".into(),
        atom: letter,
    });
    let tail = grammar.add_atom(Atom::Named {
        name: "expression".into(),
        atom: rule,
    });
    let recursive = grammar.add_atom(Atom::Sequence {
        atoms: vec![leaf, tail],
    });
    let body = grammar.add_atom(Atom::Alternative {
        atoms: vec![recursive, leaf],
    });
    grammar.atoms[rule] = Atom::Entity { atom: body };
    grammar.root = rule;
    grammar
}

/// `text` captures in a parsed right recursion, counted iteratively so
/// the assertion measures the tree, not another recursion.
fn text_captures(node: AstNode, arena: &AstArena) -> usize {
    let mut pending = vec![node];
    let mut count = 0;
    while let Some(node) = pending.pop() {
        match node {
            AstNode::Array { pool_index, length } => {
                pending.extend(arena.get_array(pool_index as usize, length as usize));
            }
            AstNode::Hash { pool_index, length } => {
                for (key, value) in arena.get_hash_items(pool_index as usize, length as usize) {
                    if key.as_str() == "text" {
                        count += 1;
                    }
                    pending.push(value);
                }
            }
            _ => {}
        }
    }
    count
}

/// #905: the named-dispatch recursion spends real stack per level — on
/// an arm64 release build 1 MiB overflows between 150 and 175 levels of
/// this recursion, and debug and x86-64/MSVC frames are several times
/// larger — while the native rule-recursion budget is 1000 `Entity`
/// evaluations. Windows gives its main thread 1 MiB, and deep EXPRESS
/// schemas died there with `STATUS_STACK_OVERFLOW` (`0xC00000FD`)
/// before any typed guard could fire. This depth (800 applications)
/// aborts the whole test process on a 1 MiB caller stack unless the
/// entry point moves the derivation to the parser stack.
///
/// The policy under test is the default on Windows, where it is the
/// fix; everywhere else it is forced, so the mechanism — not the
/// target's default — is what every CI lane pins.
#[test]
fn deep_derivation_survives_a_one_mib_caller_stack() {
    const DEPTH: usize = 400;
    std::thread::Builder::new()
        .stack_size(1024 * 1024)
        .spawn(|| {
            let policy = if cfg!(windows) {
                StackDispatch::Auto
            } else {
                StackDispatch::Worker
            };
            let grammar = deep_right_recursive_grammar();
            let input = "x".repeat(DEPTH);
            let mut arena = AstArena::new();
            let mut parser = PortableParser::new(&grammar, &input, &mut arena);
            parser.set_stack_dispatch(policy);
            assert!(
                parser.stack_dispatch_uses_worker(),
                "this derivation must be the one the dispatch moves"
            );
            let node = parser
                .parse()
                .expect("a deep derivation must not overflow a 1 MiB caller stack (#905)");
            drop(parser);
            assert_eq!(text_captures(node, &arena), DEPTH);

            // The end-position entry point — the timed interpreters'
            // — rides the same dispatch.
            let mut arena = AstArena::new();
            let mut parser = PortableParser::new(&grammar, &input, &mut arena);
            parser.set_stack_dispatch(policy);
            let result = parser
                .parse_with_end_pos()
                .expect("the end-position entry must ride the parser stack too (#905)");
            drop(parser);
            assert_eq!(result.end_pos, DEPTH);
            assert_eq!(text_captures(result.value, &arena), DEPTH);
        })
        .unwrap()
        .join()
        .unwrap();
}

/// The policy table (#905): the worker is the default exactly where
/// default thread stacks are too small for the depth budget, and a
/// grammar with a dynamic callback never leaves the caller's thread —
/// its callback is host-affine, and silently never matching is worse
/// than the caller managing its own stack.
#[test]
fn stack_dispatch_policy_resolves_per_target_and_skips_host_callbacks() {
    assert!(StackDispatch::Worker.uses_worker_stack());
    assert!(!StackDispatch::Caller.uses_worker_stack());
    assert_eq!(
        StackDispatch::Auto.uses_worker_stack(),
        cfg!(windows),
        "Auto is the worker on the 1 MiB-stack target only"
    );

    let input = "x".repeat(4);
    let deep_grammar = deep_right_recursive_grammar();
    let mut arena = AstArena::new();
    let mut plain = PortableParser::new(&deep_grammar, &input, &mut arena);
    assert_eq!(
        plain.stack_dispatch_uses_worker(),
        cfg!(windows),
        "a callback-free grammar follows the policy"
    );
    plain.set_stack_dispatch(StackDispatch::Worker);
    assert!(plain.stack_dispatch_uses_worker());
    drop(plain);

    let host_grammar = right_recursive_grammar();
    let mut arena = AstArena::new();
    let mut host_bound = PortableParser::new(&host_grammar, &input, &mut arena);
    host_bound.set_stack_dispatch(StackDispatch::Worker);
    assert!(
        !host_bound.stack_dispatch_uses_worker(),
        "a dynamic callback keeps the caller's stack under any policy"
    );
}

fn state_set_grammar() -> Grammar {
    let mut grammar = Grammar::new();
    grammar.root = grammar.add_atom(Atom::StateSet {
        slot: "mode".into(),
        value: Some("chosen".into()),
        expr: None,
    });
    grammar
}

struct StateFragment;
impl DynamicCallback for StateFragment {
    fn resolve(&self, _context: &DynamicContext) -> Option<Atom> {
        None
    }
    fn resolve_fragment(&self, _context: &DynamicContext) -> Option<(Grammar, usize)> {
        let grammar = state_set_grammar();
        let root = grammar.root;
        Some((grammar, root))
    }
    fn description(&self) -> &str {
        "state-writing fragment"
    }
}

#[test]
fn public_results_keep_the_original_capture_snapshot_type_and_values() {
    for policy in [ParserCompatibility::Strict, ParserCompatibility::Parslet] {
        for dynamic in [false, true] {
            for with_end_pos in [false, true] {
                let mut grammar = state_set_grammar();
                if dynamic {
                    grammar.root = grammar.add_atom(Atom::Dynamic {
                        callback_id: register_dynamic_callback(Box::new(StateFragment)),
                    });
                }
                let mut arena = AstArena::new();
                let mut parser = PortableParser::new(&grammar, "", &mut arena);
                parser.set_compatibility(policy).unwrap();
                let result: ParseResult = if with_end_pos {
                    parser.parse_with_end_pos().unwrap()
                } else {
                    parser.try_atom(grammar.root, 0).unwrap()
                };
                // This explicit assignment also pins the unchanged public field type.
                let captures: Option<CaptureState> = result.capture_state;
                let state = captures.expect("the public snapshot must survive conversion");
                assert_eq!(state.get("mode").unwrap().get_text(""), "chosen");
            }
        }
    }
}

/// The worker is the calling thread's, and it is ONE worker: a second
/// dispatch from the same thread lands on the same 64 MiB thread instead
/// of paying a thread's creation and its mapping on every call.
#[test]
fn a_calling_thread_reuses_its_parser_worker() {
    let caller = std::thread::current().id();
    let mut worker: Option<std::thread::ThreadId> = None;
    for round in 0..4u32 {
        let (value, running_on, running_thread) = stack::run_on_parser_stack(&mut || {
            (round, stack::on_parser_stack(), std::thread::current().id())
        })
        .expect("the dispatch runs");
        assert_eq!(value, round, "each call returns its own result");
        assert!(
            running_on,
            "the operation runs with the re-entrancy flag set"
        );
        assert_ne!(
            caller, running_thread,
            "the derivation leaves the caller's own stack"
        );
        match worker {
            None => worker = Some(running_thread),
            Some(first) => assert_eq!(
                first, running_thread,
                "one worker serves every dispatch from one calling thread"
            ),
        }
    }
}

/// A panic is data, not a dead worker: the payload comes back to the
/// caller (which re-raises or maps it) and the same worker serves the
/// next call.
#[test]
fn a_panicking_operation_comes_back_as_its_payload_and_keeps_the_worker() {
    let worker =
        stack::run_on_parser_stack(&mut || std::thread::current().id()).expect("the worker runs");
    let failure = stack::run_on_parser_stack(&mut || -> u32 { panic!("the operation panicked") });
    let payload = match failure {
        Err(stack::ParserStackFailure::Panicked(payload)) => payload,
        other => panic!("the panic must come back as its payload, got {other:?}"),
    };
    assert_eq!(
        payload.downcast_ref::<&str>().copied(),
        Some("the operation panicked"),
        "the ORIGINAL payload, not a summary"
    );

    // The worker that panicked is the worker that serves the next call.
    for round in 0..3u32 {
        let (value, running_on) =
            stack::run_on_parser_stack(&mut || (round, std::thread::current().id()))
                .expect("the worker survives an operation's panic");
        assert_eq!(value, round);
        assert_eq!(
            running_on, worker,
            "the same worker, not a respawn per call"
        );
    }
}

/// A dispatch made from the worker runs inline on that worker: the
/// re-entrancy flag is what keeps a nested derivation (the failed-root
/// label pass, a recovery re-parse, a suite parse reaching back into the
/// portable parser) from queueing behind itself and deadlocking.
#[test]
fn a_nested_dispatch_runs_inline_on_the_same_worker() {
    let worker =
        stack::run_on_parser_stack(&mut || std::thread::current().id()).expect("the worker runs");
    let (outer, inner, nested_flag) = stack::run_on_parser_stack(&mut || {
        let nested_flag = stack::run_on_parser_stack(&mut || stack::on_parser_stack())
            .expect("the nested dispatch runs inline");
        (
            std::thread::current().id(),
            stack::run_on_parser_stack(&mut || std::thread::current().id())
                .expect("the nested dispatch runs inline"),
            nested_flag,
        )
    })
    .expect("the outer dispatch runs");
    assert_eq!(
        outer, worker,
        "the outer dispatch is the worker's own thread"
    );
    assert_eq!(
        inner, worker,
        "the nested dispatch runs on the SAME thread, not a second worker"
    );
    assert!(
        nested_flag,
        "a nested derivation sees itself on the parser stack"
    );
}

/// One worker per calling thread: concurrent callers each get their own,
/// each keeps it across calls (panics included), and each releases it
/// when the thread exits — the TLS shutdown path, which must never join.
#[test]
fn concurrent_calling_threads_each_keep_their_own_worker() {
    const CALLERS: usize = 8;
    const ROUNDS: u32 = 24;
    std::thread::scope(|scope| {
        // Every caller first, so the eight really are concurrent: each
        // holds a worker while the others are dispatching.
        let callers: Vec<_> = (0..CALLERS)
            .map(|index| {
                // A 1 MiB caller stack: these callers cannot run the
                // derivation themselves, so every call must reach a worker.
                std::thread::Builder::new()
                    .stack_size(1024 * 1024)
                    .spawn_scoped(scope, move || {
                        let caller = std::thread::current().id();
                        let mut worker: Option<std::thread::ThreadId> = None;
                        for round in 0..ROUNDS {
                            if round % 3 == 2 {
                                // Every third round panics on the worker: the
                                // payload comes back and the worker lives on.
                                let failure = stack::run_on_parser_stack(&mut || -> u32 {
                                    panic!("caller {index} round {round}")
                                });
                                assert!(
                                    matches!(failure, Err(stack::ParserStackFailure::Panicked(_))),
                                    "round {round} must come back as a panic payload"
                                );
                                continue;
                            }
                            let (returned, thread_index, running_on, running_thread) =
                                stack::run_on_parser_stack(&mut || {
                                    (
                                        round,
                                        index,
                                        stack::on_parser_stack(),
                                        std::thread::current().id(),
                                    )
                                })
                                .expect("a healthy worker runs every round");
                            assert_eq!(returned, round);
                            assert_eq!(thread_index, index);
                            assert!(running_on);
                            assert_ne!(running_thread, caller);
                            match worker {
                                None => worker = Some(running_thread),
                                Some(first) => assert_eq!(
                                    first, running_thread,
                                    "caller {index} keeps ONE worker across {ROUNDS} rounds"
                                ),
                            }
                        }
                    })
                    .expect("the caller thread spawns")
            })
            .collect();
        for handle in callers {
            // Joining a caller also runs its TLS destructor, i.e. the
            // worker shutdown: a hang here is the bug this pins.
            handle.join().expect("a caller thread exits cleanly");
        }
    });
}

#[test]
fn recursive_result_layout_stays_within_one_cache_line() {
    let recursive = std::mem::size_of::<Result<AtomResult, ParseError>>();
    let public = std::mem::size_of::<Result<ParseResult, ParseError>>();
    eprintln!("recursive result bytes={recursive}, public result bytes={public}");
    assert!(recursive <= 64);
}
