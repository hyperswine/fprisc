# Do the compiler's messages help a reader? A first study

Intent: say what the reader study is, how to run it, and what its numbers may
and may not be used for. It is the pilot of assurance stage A4
([proposal](2026-12-18-V1-ASSURANCE-SUITE-PROPOSAL.md), §6 and §7).

**Decided (the owner, 25 December 2026):** the first reader is DeepSeek V4.1,
through its API with a key, on parser errors and the most important families
of messages.

**State: built, and run twice** (25 December, below): once as the compiler
was, once after four messages were reworded. Two runs of one model on 22
cases are a first look, not a result.

## The first run

DeepSeek `deepseek-flash`, 88 requests, all answered; 30,058 tokens in and
5,220 out. The prompts' manifest, the marks and every answer are in
[tests/readers/runs/2026-12-25-deepseek-flash](../tests/readers/runs/2026-12-25-deepseek-flash).

| programs repaired, of 22 | source only | with the compiler's message |
| --- | ---: | ---: |
| no context (C0) | 15 | 18 |
| with the one-page overview (C1) | 22 | 22 |

- **With the overview the model repairs everything either way,** so these
  cases cannot tell a good message from a poor one once the reader knows the
  language. Only the C0 column says anything about the messages, and harder
  cases are needed for C1.
- **With no context the message helped on five cases and hurt on two.**
  Helped: both missing periods, the signature with no period, `=>` for `->`,
  and the wrong result type. Hurt: the linear value used twice, and `+` on a
  string.
- **Four cases failed with the message in front of the reader.** Each points
  at something the message does not say:

| case | the message | what the model did |
| --- | --- | --- |
| `parse-semicolon-let` | `unexpected '.'` and a list of 30 tokens, on the line after the mistake | changed the final period to a semicolon |
| `linear-twice` | `linear variable 'v' used 2 time(s), expected exactly 1` | freed the first free's result instead of dropping the second |
| `linear-unused` | `linear variable 'v' used 0 time(s), expected exactly 1` | printed `v`; the message does not say how a vector is ended |
| `type-plus` | `Type mismatch in (+). The types Int and String do not match.` | left the program as it was; nothing says strings are joined by `"{...}"` |

- **The signature with no period was repaired** in spite of
  `expected uppercase identifier`, so that message is misleading to read but
  did not stop this reader.
- **Tuned against held cases, with no context:** 11 of 13 and 7 of 9 with
  the message, 9 of 13 and 6 of 9 without. No wording has been tuned yet, so
  the split means nothing so far.
- **`cause` was right 22 times of 22 with the message at C0,** by the word
  filter. The four failing answers above were read; the others were not.

## The second run, after four messages were reworded

The four messages of the table above were changed in the compiler, and the
same 88 requests were sent again. Manifest, marks and answers:
[tests/readers/runs/2026-12-25-deepseek-flash-2](../tests/readers/runs/2026-12-25-deepseek-flash-2).

| programs repaired, of 22 | source only | with the compiler's message |
| --- | ---: | ---: |
| no context (C0), first run | 15 | 18 |
| no context (C0), second run | 16 | **22** |
| with the overview (C1), second run | 22 | 22 |

| case | the message now | what the model did |
| --- | --- | --- |
| `parse-semicolon-let` | at the end of line 2, the step itself: `I expected a semicolon here. Every step of a body but the last ends with ;. Add ; at the end of this line.` | added the `;` |
| `linear-twice` | the count, then `The first use takes the value, and after it the name holds nothing: remove the other use(s), or go on with a value the first use returns` | removed the second free |
| `linear-unused` | the count, then `A linear value cannot be left: pass it to a function that takes it, or end it with the function that frees it (Vector.Lin.free for a linear vector)` | freed the vector |
| `type-plus` | the mismatch, then `(+) adds numbers. To put a value into text, write it in braces inside the string: "count: {n}".` | wrote `"count: {3}"` |

What this does and does not show:

- **The four failures are gone, and no case got worse** with the message
  (repaired only with the message: 6 cases; only without it: 0).
- **It is not a fair test of the new words.** They were written with the four
  failing answers in view, and two of the four cases (`linear-unused`,
  `type-plus`) were held cases. For those two the held set is used up. A fair
  test needs new cases of the same kinds that nobody has looked at.
- **The noise is at least one case.** The source-only column moved from 15 to
  16 though nothing it sees changed.
- The semicolon message is found by trying the repair: the compiler looks
  back through the definition for a line end where a `;` makes the file
  parse, and points there. When no such line end exists the old message
  stands.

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

Nine are marked `held`: wording may be tuned with the other thirteen in
view, and is then measured on these nine.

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

- **88 requests,** each at most 1,500 tokens of answer. The first run used
  about 30,000 tokens in and 5,000 out, a few US cents at the listed prices.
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

The request itself was first tried against a stand-in server on the same
machine, and then against the service in the run above.

## Not done

- No repeat of a run with nothing changed. The one number there is (source
  only, 15 then 16) says the noise is at least one case.
- No new cases to test the reworded messages fairly.
- No second or third model, no context C2 or C3, no second wording of any
  message to compare against.
- The structured diagnostics of proposal §7 (codes, spans, facts) are not
  part of this.
