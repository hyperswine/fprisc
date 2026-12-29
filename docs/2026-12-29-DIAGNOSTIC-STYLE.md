# How FP-RISC diagnostics are worded · 29 December 2026

Kind: rule. For anyone who writes or changes a message of the compiler,
the Sol VM, the runtime, std or the language server. The
[error message audit](2026-12-29-ERROR-MESSAGE-AUDIT.md) lists where the
tree does not follow it yet; a family moves when it is next touched.

## The rule

1. **Say what is wrong with the program, in the words of the program.**
   `` `add` takes 2 arguments, but this call gives it 3. `` Not what the
   checker did ("the types Int and Int -> r22 do not match").
2. **First person when the compiler speaks of itself:** `I expected`,
   `I can't find`, `I can't call`, `I can't prove`. A fact about the
   program needs no "I".
3. **Expected before found.** `I expected Int here, but this argument has
   type String.`
4. **One repair, and only a certain one.** Suggest a change only when the
   compiler has checked it (the period and semicolon messages reparse the
   file with the insertion) or when it is the only reading (a name one
   edit away from exactly one name in scope). Two repairs when both are
   certain. No general advice: where no repair is certain, the fact is the
   whole message.
5. **Names as written.** No module hashes, no internal type variables
   where a letter will do, a module member by the alias the file uses.
6. **Code in backticks:** anything the reader wrote or should write.
7. **Point at the mistake.** A line and a column on the token that is
   wrong, not on the place where the parser gave up. A rewording fixes the
   position in the same change.
8. **Plain sentences.** No capitals for emphasis, no `(s)` plurals, no
   printed lists (`["v"]`), no symbols the message does not explain
   (`ω`), no names of compiler phases or of theory ("occurs check",
   "decidable fragment").
9. **One word for one thing.** Precondition; linear value; "I can't
   prove" for every case where the checker could not establish something.

## Where it stops

- **std and the runtime** follow
  [the std error policy](2026-12-25-STD-ERROR-POLICY.md): `error` names
  the function and the rule, an `Err` reason is a lower-case fragment that
  reads well after a label. They gain the value and the rule, not a first
  person.
- **Protocol words** (`dead actor`, `mailbox full`, `deadline`, `empty`,
  `stale`) are compared by programs. They are not prose and do not change.
- **Machine output** (`--cost`, JSON, the WCET table) keeps its fixed
  words such as `PROVEN` and `UNPROVED`.
- **Runtime text is short:** a death reason has 160 bytes.

## With every change of wording

- A conformance case (`tests/conformance/NAME.refused`) that holds the new
  sentence, and a row in `tests/Diagnostics.hs` when the message carries a
  fact.
- A reader-study case for the family (`tests/readers/`), written before
  the new words, so the old and the new can both be measured.
- A fact, not prose, for anything a tool reads: the editor and the
  position lookup take the context from the diagnostic's fact.
