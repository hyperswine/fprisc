# Do the compiler's messages help a reader? A first study

Intent: say what the reader study is, how to run it, and what its numbers may
and may not be used for. It is the pilot of assurance stage A4
([proposal](2026-12-18-V1-ASSURANCE-SUITE-PROPOSAL.md), §6 and §7).

**Decided (the owner, 25 December 2026):** the first reader is DeepSeek V4.1,
through its API with a key, on parser errors and the most important families
of messages.

**State: built, not run.** No key is on this machine, so no model has been
asked. Everything up to the request, and the marking after it, is tested.

## What it measures

A small language model stands in for a reader who has not seen FP-RISC. It is
shown a program that the compiler refuses and asked for three things: the
line, the cause in one sentence, and the repaired program. Each case is asked
four times, each time in a fresh request:

| | source only (S) | with the compiler's message (D) |
| --- | --- | --- |
| no context (C0) | S.C0 | D.C0 |
| one page about the language (C1) | S.C1 | D.C1 |

**What a message adds is D against S** for the same case and context. A model
that repairs the program without the message tells us nothing about the
message, which is why S is asked.

The message shown is the one this compiler prints for that file, taken when
the prompts are written. Nobody types a message into a case.

## The cases

22 programs in [tests/readers/cases](../tests/readers/cases), each refused
for one reason, each with a reference repair. `tests/readers/cases.tsv` lists
them.

| family | cases | examples |
| --- | ---: | --- |
| parser | 10 | a missing period, parenthesis, brace, `else`, `;`, `\|`; `=>` for `->` |
| types | 5 | a wrong result type, `+` on a string, a wrong argument, one argument too many, a `case` with an arm missing |
| names | 2 | a misspelt function, a misspelt name inside a string |
| linearity | 2 | a linear value used twice, and never |
| preconditions | 3 | an index outside the list, a broken `n < 10`, a zero divisor |

Eight are marked `held`: wording may be tuned with the other fourteen in
view, and is then measured on these eight.

Five of the ten parser cases get a message in the new voice ("I expected a
period to end this top-level expression"). The other five still get the
parser's raw list (`unexpected '_'`, `expecting "!=", "::", ...`), and one
gets `expected uppercase identifier` for a signature with no period. Those
are the first candidates for rewording, and this study is how to tell whether
a rewording helped.

## How an answer is marked

Nothing here is a matter of taste, and no model marks a model.

| mark | means |
| --- | --- |
| parsed | the answer has a line, a sentence and a program |
| line | the line is one the case allows |
| cause | the sentence holds one of the case's words and none it forbids |
| accepted | `fpr check` accepts the answer's program |
| repaired | accepted, and no more lines added or taken away than the reference repair has (one of each at least) |
| exact | the program is the reference repair |

- **`repaired` is the number to compare.** It needs no reading of prose.
- **`cause` is a word filter,** loose on purpose. Read the sentences in
  `OUT/answers` before using it for anything.
- **A model's program is checked, never run.**
- **A request that fails is a missing answer,** counted apart, not a wrong one.

## How to run it

The key is read from the environment. It is not printed, written to a file or
put on a command line.

```bash
export DEEPSEEK_API_KEY=...
```

```bash
sol tests/readers/readers.sol prepare /tmp/readers
```

```bash
sol tests/readers/readers.sol run /tmp/readers
```

```bash
sol tests/readers/readers.sol score /tmp/readers
```

- **88 requests,** each at most 1,500 tokens of answer. At DeepSeek's listed
  prices for this model that is under 20 US cents.
- **What is sent:** the case's program, the compiler's message for it, the
  one-page overview and the question. The prompts are in `OUT/prompts` to read
  before sending. No path, name or other text of this machine is in them, and
  the self-test fails if a message holds one.
- **`run` can be repeated:** it asks only for answers it does not have.
- **`OUT/manifest.txt`** records the compiler revision, the model, the address
  and the settings. Keep it with any number that is quoted.
- `FPR_READERS_MODEL` and `FPR_READERS_URL` choose another model or service
  that speaks the same protocol.

**Settings:** model `deepseek-flash`, which DeepSeek's pages give as
DeepSeek-V4.1-Flash (they list no other "4.1"); temperature 0; thinking off;
no system message. The service documents no seed, so two runs may differ.
That is one reason a single run is not a result.

## What the numbers may be used for

- **To compare two wordings of one message** on the same cases, with the
  counts and the pairs shown, and the held cases kept apart.
- **Not to pass or fail a release,** and not as a claim about people. A model
  can repair a program in spite of a poor message and can fail with a good
  one. A person's reading stays the authority (proposal §6.2).
- **One model is one reader.** The proposal asks for three families before a
  number means much; this is the first.

## What is tested without a model

The `readers` check, on every push: every faulty program is still refused,
every reference repair is accepted and marked as a small, exact repair, no
message holds a path of the machine, and six canned answers get the marks
written beside them (a right one, a right one with chatter around it, a wrong
one, a rewrite of the whole program, another program that happens to be
accepted, and no answer at all).

The request itself was tried once against a stand-in server on the same
machine, which checked the header and the fields and answered in the
service's shape. It has not been tried against the service.

## Not done

- No run against DeepSeek: it waits for the key.
- No second or third model, no context C2 or C3, no second wording of any
  message to compare against.
- The structured diagnostics of proposal §7 (codes, spans, facts) are not
  part of this.
