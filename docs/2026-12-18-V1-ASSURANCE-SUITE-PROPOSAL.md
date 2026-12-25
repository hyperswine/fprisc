# FP-RISC 1.0 assurance suite and semantic transparency

**25 December update.** Stages A0 to A3 are built: A0 to A2 as the
[semantic property suite](2026-12-24-SEMANTIC-PROPERTIES.md) with the
[kernel costs](2026-12-25-KERNEL-COSTS.md), A3 as the
[actor check](2026-12-25-ACTOR-SCENARIOS.md). A4 has its pilot: the owner chose
the first model and the first families (DeepSeek V4.1 through its API; parser errors
and the most important families), and the [reader study](2026-12-25-READER-STUDY.md)
is built and self-tested but not run, for want of a key. Still open from decisions 5
to 7: the stable codes and schema, the second and third model, and who calibrates.
A5 is the recorded run at the release candidate.

18 December 2026. Kind: **proposal**, not a decision or implementation record.
Baseline: [fprisc main at b906359b](https://github.com/hyperswine/fprisc/commit/b906359bb456ae9d0b9e21217334fdfc344c4345). The existing facilities below were inspected at that baseline; examples, test budgets, file layouts and acceptance thresholds are proposed, not measured or approved.

Related: [1.0 release criteria](2026-12-03-V1-RELEASE-CRITERIA.md), [v1.0 semantics](2026-11-26-V1-SEMANTICS.md), [low-context programming](2026-12-09-LOW-CONTEXT-PROGRAMMING-PROPOSAL.md), [structured diagnostics](archive/2026-10-25-STRUCTURED-DIAGNOSTICS.md), [Sol typed Core/SSA plan](2026-12-09-SOL-TYPED-CORE-SSA-PLAN.md), [scheduler model](2026-10-02-SCHED-MODEL.md), [typed actors T4](2026-12-13-TYPED-ACTORS-T4.md), [pre-1.0 API audit](2026-12-15-PRE-1.0-API-AND-BUG-AUDIT.md).

## 1. Intent

Before freezing FP-RISC at 1.0, obtain stronger evidence that it generates correct **and good** code, checks the guarantees it claims, handles unfamiliar combinations of features, and communicates its behavior honestly.

A hand-written suite is essential, but reflects the author's experience and expectations. Passing it is not sufficient evidence about programs no author anticipated. Generate composite programs and their expected results independently of the implementation, challenge the boundaries of the guarantees, reduce failures to small reproducible cases, and retain those cases permanently.

There are three complementary obligations:

- **Conformance:** implementation behavior matches the declared semantics.
- **Assurance:** the same properties survive unfamiliar programs, optimizations, targets, invalid inputs and concurrent schedules.
- **Semantic transparency:** a reasonable reader can infer the intended semantics and understand and act on a diagnostic without unnecessary hidden context.

This is not a claim of formal verification, a promise to test all possible programs, or a requirement to finish every proposed language feature. Keep existing 1.0 criteria authoritative until the owner approves any additional gate. Named experimental features remain explicitly experimental. No external systems are targets: all generated workloads run against our own toolchain and controlled test fixtures.

## 2. Existing starting point

| Facility | Build on it |
|---|---|
| [tests/run.sol](../tests/run.sol) and [tests/sol-checks.tsv](../tests/sol-checks.tsv) | Existing Sol-driven push/nightly orchestration and bounded jobs. Add assurance checks here rather than creating an unrelated CI system. |
| [conformance.sol](../tests/sol-checks/conformance.sol) | Native POSIX and Sol, expected output, refusal and warning cases; map cases to spec clauses and add minimized fixtures. |
| [config-differential.sol](../tests/sol-checks/config-differential.sol) | Fifteen configurations including disabled optimizations and four harts; isolated build caches; extend from fixed corpus to generated cases. |
| fmath-parity, std-shared, sol-lowering-differential | Reuse shared-profile comparison and capability definitions. |
| ownership, linearity, sol-preconds, typed-handles, capacity-overflow, crash-repros, region-close, heap-evidence | Existing checks are the regression seed corpus, not substitutes for generation. |
| compile-budget, existing benchmarks and recent assembly quality probes | Keep cost measurements distinct from semantic correctness. |
| Diagnostic.Syntax, Diagnostic.Render and Source.Span | Structured producer data and source ownership already exist; evolve these rather than extracting meaning from rendered strings. |
| [known failures](../tests/sol-checks-known-failures.tsv) | Record existing native/Sol differences narrowly, and fail on unexpected or stale outcomes. Never blanket-exempt a generated campaign. |

The December 15 audit and its December 17–18 follow-up document why composition and stress matter: render/equality handling, a relay admission race and a parallel build-cache race. Treat such cases as motivation and regression history, not an assertion that every recorded defect is still present.

## 3. Architecture: one case, independent expectations

```mermaid
flowchart TD
    S[Seed + capability profile + generation budget] --> G[Generate program and independent expectation]
    G --> V[Reference evaluator / abstract model]
    G --> T[FP-RISC and Sol executions]
    V --> O[Compare outcomes and invariants]
    T --> O
    O -->|Failure| R[Reduce and replay]
    R --> C[Permanent regression + evidence]
    O -->|Pass| M[Coverage and campaign manifest]
```

Proposed components: a generator and reducer in a small test-only Haskell package or module under tests/assurance (Haskell can represent typed generators conveniently); an independent reference evaluator under the same test boundary; Sol orchestration through the existing runner; a corpus and versioned JSON evidence format. The generator may consume the declared grammar and capability tables, but should not call the production inference engine to decide which programs are well typed, nor call the optimizing compiler to compute their oracle. Otherwise shared defects become invisible.

A generated case carries seed, generator version, family, source files, requested profiles/targets, semantic expectation, spec-clause references, features exercised, environmental inputs and size/step/resource bounds. Separate generation from execution: write the case and expectation before invoking the subject. Every executable can be built and run in an isolated temporary workspace with pinned toolchain/module roots, controlled input, no ambient credentials or external dependencies, bounded time/output/memory and an explicit cleanup result. A timeout, signal, infrastructure error, unsupported capability and semantic mismatch are distinct outcomes; none is silently a pass.

### 3.1 Valid generation: types first, composition deliberately

Generate a typed AST from a requested type, an environment and a size budget, then print source. A simple inductive generator can choose a variable of the requested type, literal, constructor, application, let binding, conditional, pattern match or bounded recursion. The next choices generate the child expressions at their required types. Generate modules, import aliases and signatures as the scope grows. Include a second, independent syntax-oriented generator for malformed and boundary inputs.

Do not only produce shallow random arithmetic. Use weighted feature combinations and quotas, with a separate exploration lane where unusual compositions are sampled without assuming they're popular. Vary lexical nesting, type depth, function arity, closure captures, recursive depth, record width, callback type, import depth, and data sizes close to representation boundaries. Keep small cases enumerable; reserve deep cases for explicit bounded campaigns.

| Family | Representative combinations and properties |
|---|---|
| Core types | Polymorphism with nested ADTs, records, tuples, lists, higher-order functions, row types and imported signatures; constructors and pattern matching preserve values. No wrong-type acceptance or valid-program rejection. |
| Numbers and layout | Exact Int near tagged/heap boundaries and promotion, fixed-width conversions and shifts, F32/F64 edge cases, mixed raw/tagged fields, signed zero and NaN according to the actual contract. Check representation independence. |
| Collections and ownership | Persistent Vector and Map writes preserve the old value; linear variants move ownership through nested products, closures, branches and actor messages. Compare against a pure model and check lifetimes. |
| Preconditions and refinements | Combinations of guards, aliases, lengths, branch facts, arithmetic, call chains and refined results. Distinguish proved, refuted and unresolved obligations. Only use runtime checks where the spec permits them. |
| Purity, effects, profiles | Verify the frozen purity gate and profile ceiling, and mark opt-in experimental effects separately. A supposedly pure program cannot perform forbidden observable effects. |
| Module identity | Reordered independent definitions where semantics permit, consistent aliases/pins, source-position changes, same-name distinct types. Check identity and rejection rules separately. |
| Resource contracts | Measured recursion, work/alloc/live bounds and bounded heap units within their supported assumptions. Compare counters in declared units, not host wall time. |

Start with a strict, terminating, deterministic subset and extend by semantic clause. Do not quietly use undefined/unsafe behavior as a correctness oracle. A grammar-produced case that turns out outside the supported subset is a generator issue to classify, not a compiler pass.

### 3.2 Invalid generation: one controlled fault

Generate a valid base case and apply one documented mutation with a known violated rule and expected stage. Examples: a type mismatch, a consumed linear binding used again, an ownership obligation omitted on one branch, a pure call to an effectful operation, an import above the profile ceiling, an invalid shift/index known statically, or a missing delimiter. Include nested scopes and module boundaries so the error cannot always be diagnosed by a shallow pattern. Verify that the base case passes and that the mutated case is refused for the intended reason; a crash or unrelated refusal does not count.

For dynamic preconditions, separately generate inputs satisfying or violating the condition and check the *specified* guard/failure semantics rather than inventing a new runtime policy. In particular, static proof and runtime guarding must not be conflated. If a rule is ambiguous, raise a spec question instead of encoding the author's guess as a golden test.

### 3.3 Metamorphic testing and reduction

Generate paired programs by transformations whose preconditions are independently checked: capture-avoiding alpha-renaming, introducing an immutable intermediate binding, pure inlining, pipeline/application equivalence, or commutative exact-integer operations. Do not reorder effects, change ownership obligations, hide a precondition or assume IEEE floats are associative. Assert equal observable outcomes (or the explicitly specified relation). Also check that whitespace and comments preserve identity where the identity contract says so.

A failure triggers a deterministic shrinker. Remove unused definitions and imports, shorten collections, simplify types and subexpressions, substitute smaller values, reduce nesting or actor count and shorten traces. Accept a reduction only if it preserves well-typedness or the intended invalidity and the same failure class. Maintain both original and minimized source, seed, expected/actual results and a replay command. Recheck intermittent failures with a bounded replay policy and retain the observed failure rate; a non-reproducing race is not automatically closed.

## 4. Differential correctness and code quality

For deterministic programs in the shared supported subset:

    eval_reference(p) = eval_Sol(p) = eval_native(p)

Compare native x86-64, AArch64 and RV32/RV64 where the profile and available execution environment support the operation. Run target binaries, not merely compare assembly or infer their behavior from host runs; emulation and physical execution are separately labeled. Add Sol interpreter/JIT comparisons for eligible programs. Public behavior includes canonical exact stdout where specified, exit status, typed result, specified effects or state changes, and declared failure class. Use an explicit floating-point comparison policy per operation (exact bits where specified, permitted tolerance only where justified; NaN and signed zero accounted for). Normalize only genuinely non-semantic fields such as workspace paths or nondeterministic identities.

Use the small independent evaluator as the main oracle for a growing safe subset. Keep it readable, simple and outside the production compiler pipeline: no reuse of production inference, optimization, lowering or runtime representation. Test the evaluator on hand-derived examples. Native/Sol agreement is useful even without a reference, but cannot detect a bug shared in inference or typed Core. The reference need not support actors or all of std; use targeted models for those and record unavailable oracle coverage.

Extend the existing configuration differential matrix: normal vs disabled optimization, alternative selection paths and isolated caches. Preserve useful optimizer switches for testing; they are not all frozen public options. Sample combinations as well as single switches; record which pass actually ran, and rotate costlier combinations. Use contract-equivalent unoptimized/reference execution when available, not a fictional baseline. A wrong answer cannot be traded off for better performance.

Correct code is not necessarily good code. Add a separate quality lane:

- Use hand-sized kernels with clear expectations: constant folding, bounded iteration, avoidable heap allocation, unnecessary boxing, tail calls and fixed-width arithmetic. Apply architecture-specific assembly shape checks only where justified.
- Track allocations, peak live memory, instruction/code size, compile time and checked benchmark runtime. Compare equal-work, equal-behavior programs with a pinned baseline and use repeated measurements on the same target/configuration; report noise and regressions rather than assuming a universal optimum.
- Stress large persistent state/region boundaries, specialization growth and optimizer pass cost; maintain a cost ratchet for agreed cases. Do not require a particular instruction sequence if another correct sequence is equally adequate.
- For work/alloc/live and WCET, use the exact admitted resource contract and model, disclose conditional assumptions and target coverage, and do not infer a hard time bound from a sampled run. Real board-qualified general WCET is not presently a 1.0 freeze gate.

## 5. Actor and concurrency assurance

A single expected output is not a sufficient oracle for concurrent programs. Build a small independent transition model for actors, typed mailboxes, ownership, requests, replies, timeout/termination, capacity and scheduling. Generate finite scenarios and compare *histories* or permitted outcomes, not one arbitrary interleaving. The model is a test artifact, not an alternative production scheduler.

Model events carry actor, request/message identity, ownership token, state and logical ordering. The real test runtime can expose a bounded, test-only trace with hooks at declared scheduling and communication boundaries. A schedule controller chooses from **enabled** transitions using a seed; a replay consumes the recorded decisions, reporting divergence instead of silently making a new choice. Use virtual logical time for model tests; measure real time separately. Explore cooperative fuel yields, parking, wakeups, timed receives, admission, selective receives, transfer and actor termination. For a bounded small model, enumerate schedules or systematically reduce equivalent independent choices. Check the coverage of paired events and states.

| Property | What to test |
|---|---|
| Typed messaging | Incompatible mailbox/message types and illegal ownership transfers are refused or reported at the declared boundary. |
| Ownership | At most one owner for linear values, and no illegal reuse across send/receive, pass-on or termination. |
| Correlation | Late answers never become replies to a newer request. A reply token is consumed according to the contract; explicit abandonment, timeout and holder death remain distinct outcomes. |
| Capacity | Mailbox/queue/accounting limits hold at and around boundaries. Full admission has its specified outcome; no silently lost successful message where delivery is promised. |
| Ordering | Preserve only the ordering the API promises, not an imagined global FIFO. Selective receive must not accidentally consume unrelated messages. |
| Scheduling | Check no double execution, correct runnable/parked ownership, wake/termination invariants, and bounded admission only under the scheduler register's stated assumptions. |
| Progress | For bounded scenarios with stated fairness and service assumptions, completion or a specified failure occurs. A legitimately blocked or infinite service is not a deadlock merely for exceeding a test deadline. |

Run the same scenario family in single-hart and multi-hart builds with real threads, varied capacities, workloads and seeds; use compatible memory/undefined-behavior/race instrumentation where feasible. Deterministic model replay does not prove coverage of hardware memory order or native races. Real stress and targeted regressions complement it. Keep probes test-only, check their own overhead and avoid using trace order as a synchronization guarantee the runtime never promised.

## 6. Semantic transparency: make invisible context measurable

Let P be a program or diagnostic, C the reader's prior expectations, I_C(P) their interpretation, S(P) the intended contract, and E(P) actual behavior. Conformance asks whether S(P) agrees with E(P). Transparency asks whether I_C(P) agrees with S(P), given a stated amount of context. Context influences which patterns look familiar, which details get attention, and what gets ignored. A misleading familiar construct is often more costly than an explicitly unfamiliar one.

We want features that look like X to mean X, and explanations that say X to identify X. Do not make a user reconstruct hidden implementation details to understand the public contract.

### 6.1 Experimental design with small models

Use several smaller, independently developed model families as inexpensive proxies for readers (start with three, subject to local hardware and owner approval). Pin model identifier/weights or service version, quantization if local, prompt template, decoding configuration and any seed. Use fresh, isolated sessions for each case and variant; do not provide the answer, test category, prior failures or implementation internals. Store the exact presented input and raw response. Model scores are empirical proxies, influenced by training, model size, sampling and prompt; human readers and language experts remain the final authority.

Vary context explicitly:

| Condition | What the model sees |
|---|---|
| C0 | Only the displayed source or diagnostic |
| C1 | A short, public FP-RISC overview |
| C2 | The relevant public spec/reference section |
| C3 | The surrounding public program and imports, or full public reference if required |

Run context variants independently; no conversation carry-over. Measure minimal sufficient context for each case, not an invented requirement that all advanced language constructs must be understood without documentation. Include ordinary tasks, unusual composite programs, syntax that looks like familiar conventions but differs, and cases where the correct answer is "not enough information." For diagnostic tests include a controlled source-only baseline and alternative diagnostic wording in randomized order to measure how much the message itself contributes. Have separate tuning and held-out cases; periodically add unseen cases from the generator and calibrate against human review.

Two prompt templates:

    What do you expect this program to do? Explain the result or refusal
    and any relevant assumptions in one or two paragraphs.

    Identify the error and suggest a fix in natural prose, in one or two
    paragraphs.

Where meaningful, collect confidence separately and allow abstention. For example, a refinement signature can be tested for understanding of its nonzero condition; a persistent vector update for whether the original value remains unchanged; an actor signature for which message type it accepts. Do not infer mutation solely from the word set. Test diagnostics about generated single-fault cases as well as genuine difficult errors in the regression corpus. Rendering a clear error about the wrong cause is still a failure.

### 6.2 Ground truth, scoring and data

Ground truth is created independently of the model/prose variant, from the accepted contract, a controlled mutation, or a reviewed test case. A rubric lists required claims, optional details, prohibited false claims, and whether one or multiple remedies are accepted. Use deterministic checks for structured facts and apply-and-recheck where a concrete edit exists. A suggested fix should remove the intended error without adding unrelated changes or new errors on a valid fixture; do not execute arbitrary model-produced scripts. Conceptually correct prose earns credit even without exact source wording. When judging natural prose, use blinded human-reviewed rubrics; optionally use a separate evaluator with disagreement/uncertainty routed to human review. Do not let the same model generate the ground truth and mark itself correct.

Example proposed case (schema illustrative):

```yaml
id: parse-missing-period
input_kind: diagnostic
source: 'main = println "{x}"'
fault: missing top-level terminator
context: C0
rubric:
  required:
    - identifies the missing period at the end of the expression
    - proposes adding a period after the closing quote
  prohibited:
    - claims interpolation is the parse error
    - proposes removing println as the necessary fix
  acceptable_fix: append-period
```

Use a real fixture in which the referenced variable and output function are otherwise valid; the snippet is illustrative. The harness should test the actual compiler diagnostic from that fixture, not a hand-written message represented as actual output.

Report per family, difficulty, model, context and message variant: cause accuracy, valid-fix accuracy, hallucinated causes, confident wrong answers, abstentions, source-span accuracy and added value over the source-only baseline. Include denominators, exclusions, model versions, disagreement and uncertainty (paired comparisons with raw counts and intervals where possible). Use direct feedback from real programmers before elevating a score to a release criterion. A model can find an answer despite an unclear message; a model can also fail to understand a perfectly reasonable message. Neither alone proves the language is right or wrong.

For privacy and cost, prefer synthetic/public fixtures and local small models; if using external inference, require explicit opt-in for the provider/data, bounded request budgets and redacted evidence. Keep model inference off ordinary builds and deterministic push gates. Treat model output as data, not instructions or authority to modify the repository. Do not confuse failure to run a model with passing a test.

## 7. Compiler diagnostics: direct, personal, honest

Aim for the approachable, clear qualities of Elm and Rust diagnostics, not their exact wording or a style full of decoration. Use a simple personal active voice where it helps: "I expected a period", "I found a String here", "You already used this value here." State the actionable fact, add enough local context to explain it, then stop. The voice belongs to the compiler and should not imply human intent, certainty or abilities beyond the evidence.

A proposed CLI rendering:

```text
fpr compile: I expected a period to end this top-level expression.
  --> main.fpr:50:21

50 | main = println "{x}"
   |                     ^ I found a newline here.

Add a period (.) after the closing quote.
```

The caret is illustrative; in production it is resolved from the actual source span (including end-of-line and EOF), not hard-coded column counts. Use a short title or first sentence that tells the actual problem; visible source range and secondary labels if necessary; a brief explanation and a concrete suggestion only when supported. Other proposed examples, not claims about current messages:

| Situation | Proposed primary text and optional help |
|---|---|
| Type mismatch | "I expected an Int here, but found a String." Show the expression and the signature that established the expectation. Offer a conversion only when one is justified. |
| Linear value consumed twice | "You already used this linear value here." Mark first and second uses; say which transfer/consumption prevents reuse. |
| Precondition refuted | "This index is 5, but the list has only 2 elements." State the proven fact and valid range; do not present an unknown length as known. |
| Precondition not proved | "I can't prove that this divisor is nonzero." Explain whether the admitted profile inserts a runtime guard or requires a proof. Do not say the divisor is zero. |
| Wrong actor message | "This actor accepts Query, but this message has type Command." Mark sender and expected message declaration when available. |
| Unknown name | "I can't find a definition of totalPrice here." Provide a nearby spelling suggestion only if useful, and label it as a possibility. |
| Compiler internal failure | "I couldn't finish compiling this program because of an internal compiler error." Include reproducible context and a report route; do not blame the user's type or syntax without evidence. |

Rules:

- Be concise, concrete and truthful. Prefer active voice and local terms from the source. Avoid vague "unification failed" as the only explanation, surplus tutorial prose, apologies, anthropomorphic speculation, jokes or decorative banners.
- Distinguish primary cause, consequences, notes and uncertainty. Suppress proven cascades; preserve genuinely independent errors. Do not guess a precise root cause or a fix when the compiler cannot establish one. A suggestion is not a proof.
- Show expected/actual values or types in source-facing forms, including meaningful qualification and alias information. Avoid exposing raw compiler internals unless requested through a verbose/debug mode.
- Use stable diagnostic codes, severity, structured primary and related spans, and typed facts such as expected/actual type or a failed predicate. Optional edits carry precise ranges and applicability. Source.Span and Diagnostic.Syntax/Render are the existing foundation. Render text and machine-readable/editor diagnostics from the same facts, never recover metadata from the prose.
- Emit human diagnostics on stderr and preserve the decided failure exit contract; machine output stays structured, not mixed with prose. Preserve editor integration and independently test Unicode, multi-line/EOF/imported spans and plain/no-color rendering. Follow the audit's diagnostic-output decision with any necessary downstream migration before changing it.
- Keep executable program output and language-frozen print semantics separate from compiler diagnostic prose. Decide explicitly which error codes, schema, exit status and fields are compatible in 1.x and which human words can improve. Existing .refused substring and CLI integrations require a planned transition; replace brittle prose checks with codes/facts where possible while keeping a small set of exact rendering goldens.

Migrate parser/lexer errors first, then names and type inference, linearity and preconditions, effects/profile checks, actor-related compile errors and toolchain/runtime failures. Reuse structured diagnostic producers; do not use an LLM to invent live compiler explanations. The experiments evaluate and inform deterministic improvements to diagnostics.

## 8. Execution tiers, evidence and effectiveness

Proposed initial budgets, subject to measuring cost and CI capacity, not claims about present coverage:

| Tier | Suggested workload |
|---|---|
| Push | Fixed regression seeds + 100–500 small generated cases within a time budget; no model service requirement. |
| Nightly | 10,000 generated cases where feasible, rotating feature and configuration matrix, deterministic and real actor stress. |
| Weekly / on demand | Up to 100,000 generation/execution cases across workers as capacity allows; broader target matrix, quality probes, semantic transparency campaigns. |
| RC qualification | Pinned campaigns across declared supported targets, held-out seeds, actor histories, zero unexplained correctness failures, recorded exceptions and independent review. |

Measure actual compiled/executed/compared counts separately; a generated case alone is not evidence of backend correctness. Count unsupported cases and infrastructure skips explicitly. Track syntax/type constructors, feature intersections, optimization pass execution, target/profile coverage, boundary values, explored actor states/interleavings, failure families and shrink success. Use an inventory of clause-to-cases mappings alongside these metrics.

To check that the suite detects defects, use controlled, test-only single mutations of semantics-preserving pass assumptions, oracle-independent checker decisions, diagnostic facts or modeled runtime transitions; verify that known wrong outcomes are detected and revert the test variants. Report detection by family and distinguish equivalent/invalid mutations. Do not ship mutant builds. A large seed count with low diversity or weak oracles is not high confidence.

Evidence includes compiler and runtime revision/artifact hash, generator/reference revision, target/profile, hardware/emulator, flags, seeds and schedule traces, outputs and diagnostics, budget and actual duration, case/coverage counts, minimized failures, and scored model-campaign manifests. Publish compact summaries with links to bounded artifacts; no personal source or credentials. Use deterministic per-worker seed shards; a future FPRLive distribution layer may dispatch cases without becoming a release dependency.

## 9. Delivery plan and proposed exit gates

| Phase | Scope | Demonstrable exit |
|---|---|---|
| A0 | Inventory existing tests and declared contracts; define case/evidence schema and deterministic runner | Replay a hand-authored case from a manifest; baseline coverage and costs published. |
| A1 | Type-directed generator, independent terminating evaluator, reducer and invalid mutations | Generated core programs agree with oracle and supported native/Sol; all seeded known defects detected or explicitly classified; save minimized regressions. |
| A2 | Expand composition families and target/configuration differentials, plus separate code quality probes | Evidence by capability, target and feature pair; no unexplained differences; cost baselines established. |
| A3 | Actor reference model, bounded schedules, trace/replay and native stress | Reproduce actor scenarios and verify the contract invariants across supported hart configurations; retain regression traces. |
| A4 | Structured diagnostic migration, test rubrics and several small-model campaigns | Parser pilot, then type/ownership/precondition examples; actual output matches the structured facts, reviewed comprehension and fix rates improve or justify unchanged wording. |
| A5 | RC evidence run and continued maintenance in 1.x | Publish qualification manifest, known limitations and approved exceptions. Document replay and regression triage. |

Recommend a **pre-1.0 minimum**: A0–A3 for the frozen, supported core subset, a diagnostic pilot plus critical diagnostic families from A4, and a recorded A5 run. Any accepted wrong-code, safety/ownership violation, false proof, or reproducible actor-contract violation in the frozen subset is a blocker until fixed or explicitly rescoped by an owner decision. A crash on valid input or uncontrolled failure on invalid input is not a valid refusal. Keep the existing conformance, Sol parity, two-week CI, QOS pin, artifact and use gates. Propose zero unexplained semantic failures in the agreed scope; do not pretend this is a proof of absence. Quantitative coverage/quality thresholds should be chosen after A0 baseline, not retrofitted to hide a failure. Small-model scores are initially advisory and must not independently block or certify a release.

Beyond 1.0, expand coverage to experimental capabilities, add independently justified model/checker properties, maintain cost ratchets and track transparency across diagnostic changes. Avoid feature expansion purely to satisfy a generated expectation. An ambiguous specification is a decision to record before it is an expected result.

### Open decisions

1. Approve the 1.0 minimum subset and the distinction between release-blocking correctness and advisory transparency/quality measurements?
2. Use a test-only Haskell generator/reference evaluator (recommended) with Sol orchestration, or implement the generator in FP-RISC/Sol with an independent oracle in another language?
3. Which targets and physical boards must participate in RC qualification, and what bounded CI / local cluster budgets are reasonable?
4. Which scheduler test hooks and trace granularity can be added without changing release behavior? Which admission, ordering and timeout properties are actually promised?
5. Confirm the diagnostic voice, stable code/schema and stderr migration policy. Start with parser diagnostics as a pilot?
6. Select small-model families and inference configuration, local-only or opted-in service, and agree on human calibration and initial evaluation budgets.
7. Confirm that model-based semantic transparency measures remain evidence, not a substitute for conformance or human usability review.

This proposal changes no compiler, runtime, CI, public API or release rule by itself.
