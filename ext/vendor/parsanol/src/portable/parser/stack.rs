//! The engine's parser stack: where a derivation runs its
//! named-dispatch recursion (#905).
//!
//! [`super::PortableParser::try_atom_impl`] spends real stack per
//! simultaneous atom application: on an arm64 release build one level
//! of a right recursion costs ~6 KiB of it, so 1 MiB overflows between
//! 150 and 175 levels — and debug frames, like x86-64/MSVC frames, are
//! several times larger. The native rule-recursion budget is 1000
//! `Entity` evaluations ([`super::DEFAULT_MAX_RECURSION_DEPTH`]), so a
//! derivation that approaches it needs several MiB of stack. Linux and
//! macOS give the main thread 8 MiB and that fits; Windows gives its
//! main thread 1 MiB, and there a deep EXPRESS schema — the issue's
//! 3.2 KB `eval_gate.exp` derives ~130–160 applications deep — dies
//! with `STATUS_STACK_OVERFLOW` (`0xC00000FD`, empty stderr) before
//! any typed guard can fire. Rust's own default for a spawned thread
//! is 2 MiB everywhere, so the same overflow reaches any consumer that
//! parses on one.
//!
//! The derivation therefore runs on a worker with an explicit stack. The
//! artifact tier (the PARG suite, the C FFI) already did this; the plain
//! portable entry points join it here. One re-entrancy flag serves both:
//! a parse that starts on the worker (the failed-root label pass, a
//! recovery re-parse, a suite parse reaching back into the portable
//! parser) never stacks a second dispatch per level.
//!
//! The worker is REUSABLE (one per calling thread, spawned on that
//! thread's first dispatch and kept until the thread exits): every
//! artifact-tier parse and every C ABI door goes through
//! [`run_on_parser_stack`], and a per-call spawn charged each of them
//! the thread's creation and its 64 MiB mapping. A caller blocks for
//! exactly as long as the operation runs — the same borrow discipline a
//! joined spawn gave it — and the worker then waits for that thread's
//! next parse instead of dying.
//!
//! The engine cannot see how much stack its caller has, so
//! [`StackDispatch`] lets the caller say: [`StackDispatch::Auto`] is
//! the worker on Windows and the caller's stack elsewhere (the
//! platforms whose default main-thread stack already holds the
//! budget), and a consumer parsing on a small stack anywhere can
//! require the worker explicitly.
//!
//! Grammars carrying [`Atom::Dynamic`](super::super::Atom::Dynamic)
//! always stay on the caller's stack whatever the policy asks for: a
//! dynamic callback is host-affine — the Ruby bridge's resolves
//! through `Ruby::get()`, which fails off a Ruby thread — and an atom
//! that silently never matches is worse than a caller managing its
//! own stack.

use std::any::Any;

/// The worker stack, matching the artifact tier's: several MiB at the
/// native rule-recursion budget in release, several times that in
/// debug, so 64 MiB holds the budget in both profiles.
#[cfg_attr(target_arch = "wasm32", allow(dead_code))]
const PARSER_STACK_BYTES: usize = 64 * 1024 * 1024;

/// Where a derivation runs its recursion, with the stack arithmetic
/// behind each choice in the parser stack module docs.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum StackDispatch {
    /// The worker stack where default thread stacks are too small for
    /// the engine's depth budget (Windows), the caller's own stack
    /// elsewhere. The default.
    #[default]
    Auto,
    /// Always the scoped worker stack (native targets; a plain call
    /// where no thread can be spawned). For callers that know their
    /// stack is small — any derivation on a default spawned thread.
    Worker,
    /// Always the caller's own stack, the pre-#905 behavior. For
    /// callers that provisioned a stack that holds the depth budget
    /// and want no worker at all.
    Caller,
}

impl StackDispatch {
    /// Whether this policy sends the next derivation to the worker,
    /// on the current target.
    #[inline]
    pub fn uses_worker_stack(self) -> bool {
        match self {
            Self::Worker => true,
            Self::Caller => false,
            // Windows main threads default to 1 MiB; every other
            // supported target's default main-thread stack (8 MiB)
            // holds the native depth budget.
            Self::Auto => cfg!(windows),
        }
    }
}

/// Why the parser worker could not run an operation.
#[derive(Debug)]
#[cfg_attr(target_arch = "wasm32", allow(dead_code))]
pub(crate) enum ParserStackFailure {
    /// No worker could run the operation — the spawn failed, or a
    /// worker that already served this thread is gone.
    Unavailable(String),
    /// The operation panicked on the worker; the payload is the
    /// original one, for the caller to re-raise or map.
    Panicked(Box<dyn Any + Send + 'static>),
}

#[cfg(not(target_arch = "wasm32"))]
thread_local! {
    static ON_PARSER_STACK: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// Clears the re-entrancy flag when the worker's operation unwinds,
/// however it returns.
#[cfg(not(target_arch = "wasm32"))]
struct ParserStackScope;

#[cfg(not(target_arch = "wasm32"))]
impl Drop for ParserStackScope {
    fn drop(&mut self) {
        ON_PARSER_STACK.with(|flag| flag.set(false));
    }
}

/// Whether this thread already runs a derivation on the parser stack.
#[inline]
pub(crate) fn on_parser_stack() -> bool {
    #[cfg(not(target_arch = "wasm32"))]
    {
        ON_PARSER_STACK.with(|flag| flag.get())
    }
    #[cfg(target_arch = "wasm32")]
    {
        true
    }
}

// ============================================================================
// The reusable parser worker (native targets). One thread per calling
// thread, with the explicit stack the depth budget needs, living as long
// as its caller: a job is posted, the caller blocks until the worker has
// finished it, and the worker waits for the next one.
// ============================================================================

#[cfg(not(target_arch = "wasm32"))]
use std::sync::{Arc, Condvar, Mutex};

/// One operation lent to the worker, with its types erased.
///
/// `run` is the monomorphized trampoline ([`run_erased`]) and `context`
/// points at the caller's [`JobContext`]; the pair carries no lifetime,
/// which is what lets a single worker serve every `T` and every closure
/// type. The borrow it erased is documented on [`InFlight`].
#[cfg(not(target_arch = "wasm32"))]
struct ErasedJob {
    run: unsafe fn(*mut ()),
    context: *mut (),
}

/// The job slot: what the caller lends the worker for one operation.
///
/// # Safety
///
/// The context pointer borrows the caller's frame — its operation and
/// its output slot. It is dereferenced by the worker ONLY between the
/// caller posting the job and the worker clearing it, and the caller
/// cannot leave [`run_on_parser_stack`] — by return or by unwind — in
/// that window: it blocks on the condition variable until the worker has
/// written the slot and set `done`. That is the same borrow discipline a
/// joined scoped spawn enforces structurally, upheld here by the wait
/// protocol instead, which is why the type is safe to hand to another
/// thread.
#[cfg(not(target_arch = "wasm32"))]
struct InFlight(ErasedJob);

#[cfg(not(target_arch = "wasm32"))]
unsafe impl Send for InFlight {}

/// The caller's operation and the slot its result lands in, as the
/// trampoline sees them: raw pointers, because the whole point is that
/// they cross the thread boundary with the caller's lifetime erased.
#[cfg(not(target_arch = "wasm32"))]
struct JobContext<F, T> {
    operation: *mut F,
    slot: *mut Option<Result<T, Box<dyn Any + Send>>>,
}

/// Run one erased operation: the call itself inside
/// [`std::panic::catch_unwind`], so a panic becomes the operation's
/// result instead of unwinding into the worker's loop (which would
/// leave the slot unwritten and the worker unusable).
///
/// # Safety
///
/// `context` must point at a live [`JobContext<F, T>`] whose caller is
/// blocked in [`run_on_parser_stack`] until this returns — the invariant
/// [`InFlight`] documents.
#[cfg(not(target_arch = "wasm32"))]
unsafe fn run_erased<F: FnMut() -> T, T>(context: *mut ()) {
    // SAFETY: the caller is blocked for as long as this runs (see
    // `InFlight`), so the context and what it points at are live.
    let context = unsafe { &*context.cast::<JobContext<F, T>>() };
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        // SAFETY: `operation` borrows the caller's `&mut F`, live for the
        // whole call.
        unsafe { (*context.operation)() }
    }));
    // SAFETY: `slot` is the caller's stack slot, live and unused by
    // anyone else until `done` is set.
    unsafe { *context.slot = Some(result) };
}

/// The worker's shared state: one job slot, the flags both sides signal
/// each other with, and the condition variable they signal on.
#[cfg(not(target_arch = "wasm32"))]
struct WorkerState {
    /// The job the caller posted, taken by the worker before it runs.
    /// Empty whenever the caller is not blocked.
    job: Option<InFlight>,
    /// The worker finished the job it took: the slot is written and the
    /// job cleared. Reset by the caller when it posts the next one.
    done: bool,
    /// The caller's thread is exiting: no further jobs will come.
    shutdown: bool,
    /// The worker's loop ended (its drop guard). A caller blocked on a
    /// job that will never run reads this instead of waiting forever.
    worker_dead: bool,
}

#[cfg(not(target_arch = "wasm32"))]
impl WorkerState {
    fn new() -> Self {
        Self {
            job: None,
            done: false,
            shutdown: false,
            worker_dead: false,
        }
    }
}

#[cfg(not(target_arch = "wasm32"))]
type Shared = Arc<(Mutex<WorkerState>, Condvar)>;

#[cfg(not(target_arch = "wasm32"))]
fn lock_shared(shared: &Shared) -> std::sync::MutexGuard<'_, WorkerState> {
    // The lock is only ever held for field updates, so a poison can only
    // come from an abort in between; the state itself stays consistent.
    shared.0.lock().unwrap_or_else(|error| error.into_inner())
}

/// The worker's loop: take a job, run it, signal `done`, repeat until the
/// caller's thread shuts the worker down.
///
/// A job is taken (and the slot cleared) before it runs, so the caller's
/// erased borrow is live only on this frame — never in the shared state
/// while the caller is free to return.
#[cfg(not(target_arch = "wasm32"))]
fn worker_loop(shared: Shared) {
    /// Marks the worker gone on ANY exit from the loop, unwinding
    /// included, and wakes a caller that would otherwise wait forever.
    struct WorkerGone(Shared);

    impl Drop for WorkerGone {
        fn drop(&mut self) {
            let mut state = lock_shared(&self.0);
            state.worker_dead = true;
            drop(state);
            self.0 .1.notify_all();
        }
    }

    let _gone = WorkerGone(Arc::clone(&shared));
    loop {
        // Take the job under the lock, so the slot is empty by the time
        // the operation runs: the caller's erased borrow lives on this
        // frame only, never in the shared state while the caller is free
        // to return.
        let job = {
            let mut state = lock_shared(&shared);
            loop {
                if let Some(job) = state.job.take() {
                    break job;
                }
                if state.shutdown {
                    return;
                }
                state = shared
                    .1
                    .wait(state)
                    .unwrap_or_else(|error| error.into_inner());
            }
        };
        run_job(&job);
        {
            let mut state = lock_shared(&shared);
            state.done = true;
        }
        shared.1.notify_all();
    }
}

/// One job's body: the re-entrancy flag is set for exactly the length of
/// the operation, exactly as a per-call spawn had it, so a nested
/// dispatch runs inline instead of queueing behind itself.
#[cfg(not(target_arch = "wasm32"))]
fn run_job(job: &InFlight) {
    ON_PARSER_STACK.with(|flag| flag.set(true));
    let _scope = ParserStackScope;
    // SAFETY: the caller that posted this job is blocked until `done`.
    unsafe { (job.0.run)(job.0.context) };
}

/// A calling thread's worker handle: the shared state plus the thread,
/// kept so the thread is detached (never joined) when this drops.
#[cfg(not(target_arch = "wasm32"))]
struct ParserWorker {
    shared: Shared,
    /// The process the worker thread was spawned in. A forked child
    /// inherits this handle and the shared state, but NOT the thread:
    /// comparing pids is how a caller tells a live worker from that
    /// ghost, which would otherwise be waited on forever.
    pid: u32,
    /// Taken and joined by [`shutdown_parser_worker`]; dropped (detached)
    /// by [`ParserWorker::drop`] when no shutdown ran first.
    handle: Option<std::thread::JoinHandle<()>>,
}

#[cfg(not(target_arch = "wasm32"))]
impl ParserWorker {
    /// Spawn the worker for the calling thread.
    fn spawn() -> Result<Self, String> {
        let shared: Shared = Arc::new((Mutex::new(WorkerState::new()), Condvar::new()));
        let thread_shared = Arc::clone(&shared);
        let handle = std::thread::Builder::new()
            .name("parsanol-parser".into())
            .stack_size(PARSER_STACK_BYTES)
            .spawn(move || worker_loop(thread_shared))
            .map_err(|error| error.to_string())?;
        Ok(Self {
            shared,
            pid: std::process::id(),
            handle: Some(handle),
        })
    }

    /// Whether the worker thread is in the process asking. False only in a
    /// forked child, which inherited the handle but none of the parent's
    /// threads: posting a job to that ghost would wait forever.
    #[inline]
    fn lives_in_this_process(&self) -> bool {
        self.pid == std::process::id()
    }
}

#[cfg(not(target_arch = "wasm32"))]
impl Drop for ParserWorker {
    fn drop(&mut self) {
        {
            let mut state = lock_shared(&self.shared);
            state.shutdown = true;
        }
        self.shared.1.notify_one();
        // `handle` drops here and DETACHES the worker: it wakes on the
        // signal and exits by itself. Joining would be wrong twice over —
        // this runs in the thread's TLS destructor, and joining a thread
        // there deadlocks a Windows DLL unload (`DllMain`'s
        // DLL_PROCESS_DETACH holds the loader lock the worker needs to
        // exit). Hosts that must not leave a woken worker racing process
        // teardown call [`shutdown_parser_worker`] at a safe point first
        // (parsanol-rs#1106).
    }
}

#[cfg(not(target_arch = "wasm32"))]
thread_local! {
    /// This thread's worker, spawned on its first dispatch. `None` until
    /// then, and again after a failed spawn or a fork (both of which the
    /// next call recovers from by spawning), so a caller never inherits a
    /// worker that cannot run anything.
    static PARSER_WORKER: std::cell::RefCell<Option<ParserWorker>> =
        const { std::cell::RefCell::new(None) };
}

/// This thread's worker state, spawning the worker on first use.
///
/// `try_with`, not `with`: a parse that reaches here from another slot's
/// TLS destructor would have nothing to hand a worker's own destructor
/// slot, and a panic there is an abort. "No worker" is the answer the
/// callers already handle.
#[cfg(not(target_arch = "wasm32"))]
fn calling_threads_worker() -> Result<Shared, String> {
    PARSER_WORKER
        .try_with(|slot| {
            let mut slot = slot.borrow_mut();
            if let Some(worker) = slot.as_mut() {
                // A per-call getpid is the one signal that a fork happened
                // under us (the runtimes that parse — gunicorn's and puma's
                // preforked workers, multiprocessing — fork as a matter of
                // course, and the child's first parse must not hang).
                if worker.lives_in_this_process() {
                    return Ok(Arc::clone(&worker.shared));
                }
                *slot = None;
            }
            let worker = ParserWorker::spawn()?;
            let shared = Arc::clone(&worker.shared);
            *slot = Some(worker);
            Ok(shared)
        })
        .map_err(|_| "the calling thread is being destroyed".to_string())?
}

/// Shut down the calling thread's reusable parser worker and join it.
///
/// The worker is otherwise kept in this thread's TLS until the thread
/// exits. On Windows that TLS destructor runs during process teardown
/// (`DLL_PROCESS_DETACH`, loader lock held), where it can only detach the
/// woken worker — the worker then races the DLL unload and the process
/// dies with an intermittent access violation after its work is done
/// (parsanol-rs#1106). Hosts call this at a safe point before exit (a Ruby
/// end proc, an `atexit` hook): the worker is signalled and joined while
/// the loader lock is free, and the next dispatch on this thread spawns a
/// fresh worker. A thread with no worker, or a second call, is a no-op.
#[cfg(not(target_arch = "wasm32"))]
pub fn shutdown_parser_worker() {
    let worker = PARSER_WORKER.try_with(|slot| slot.borrow_mut().take());
    let Ok(Some(mut worker)) = worker else {
        return;
    };
    {
        let mut state = lock_shared(&worker.shared);
        state.shutdown = true;
    }
    worker.shared.1.notify_one();
    if let Some(handle) = worker.handle.take() {
        let _ = handle.join();
    }
}

/// wasm32 has no worker threads: there is nothing to shut down.
#[cfg(target_arch = "wasm32")]
pub fn shutdown_parser_worker() {}

/// Run `operation` on the parser stack.
///
/// Native targets run it on the calling thread's worker — the reusable
/// 64 MiB thread [`PARSER_STACK_BYTES`] sizes — and block until it has
/// finished, so borrowed grammars, inputs and arenas remain valid for the
/// whole call, exactly as a joined spawn left them. A nested call — the
/// flag is already set — runs inline on the same worker. wasm32 has no
/// threads to spawn and runs the operation inline.
///
/// The operation is lent, not moved: when no worker can run it the
/// operation has not run, and the caller keeps it to run (or report)
/// itself. A panic is returned as its payload rather than dropped, for
/// the caller to re-raise or map to its own error wire.
pub(crate) fn run_on_parser_stack<T: Send, F: FnMut() -> T + Send>(
    operation: &mut F,
) -> Result<T, ParserStackFailure> {
    #[cfg(target_arch = "wasm32")]
    {
        Ok(operation())
    }
    #[cfg(not(target_arch = "wasm32"))]
    {
        if on_parser_stack() {
            return Ok(operation());
        }
        let shared = calling_threads_worker().map_err(ParserStackFailure::Unavailable)?;
        let mut slot: Option<Result<T, Box<dyn Any + Send>>> = None;
        let mut context = JobContext {
            operation: operation as *mut F,
            slot: &mut slot as *mut Option<Result<T, Box<dyn Any + Send>>>,
        };
        let job = InFlight(ErasedJob {
            run: run_erased::<F, T>,
            context: &mut context as *mut JobContext<F, T> as *mut (),
        });
        {
            let mut state = lock_shared(&shared);
            state.done = false;
            state.job = Some(job);
        }
        shared.1.notify_one();
        // The unconditional wait: `context` borrows this frame, so this
        // thread may not return — and cannot unwind — until the worker has
        // run the operation, written `slot`, cleared the job and set
        // `done`. `worker_dead` is the one other way out, and it means
        // nothing holds the borrow anymore.
        let mut state = lock_shared(&shared);
        while !state.done && !state.worker_dead {
            state = shared
                .1
                .wait(state)
                .unwrap_or_else(|error| error.into_inner());
        }
        drop(state);
        match slot {
            Some(result) => result.map_err(ParserStackFailure::Panicked),
            // Only reachable when the worker died without running the
            // operation (its loop guard): the operation has not run, and
            // this call reports it. Forget the dead worker so the NEXT
            // call spawns a fresh one instead of inheriting the corpse —
            // the same "the next call retries" a failed spawn has.
            None => {
                // Best effort: `try_with` because this runs on whatever
                // state the thread is in, and the answer is the same either
                // way — the operation has not run.
                PARSER_WORKER
                    .try_with(|worker| {
                        worker.borrow_mut().take();
                    })
                    .ok();
                Err(ParserStackFailure::Unavailable(
                    "the parser worker exited before the operation ran".to_string(),
                ))
            }
        }
    }
}
