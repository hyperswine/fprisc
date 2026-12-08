# Native `Bytes` (9 December 2026)

Kind: delivery record and rule page. It covers the native half of D10's
`Bytes`. Sol has had a builtin `Bytes` since November
([Sol bytes and serial](2026-11-27-SOL-BYTES-AND-SERIAL.md)).

## What landed

- **`Bytes` is a native type,** declared in `core/prelude.fpr` next to
  `Vector` and `Map 1`. A value holds any bytes. It is a byte string kept
  apart from `String` by its type, so a `String` and a `Bytes` never unify.
- **The operations are Sol's,** with Sol's names, types, results and
  messages (`sol-vm/Sol/ScriptIO.hs` `api`). A source that uses them means
  the same on both sides (Q6):

| Operation | Type |
|---|---|
| `Bytes.empty` | `Unit -> Bytes` |
| `Bytes.fromList` | `List Int -> Result Bytes String` (`Err "byte values must be integers in 0..255"`) |
| `Bytes.toList` | `Bytes -> List Int` |
| `Bytes.len` | `Bytes -> Int` |
| `Bytes.at` | `Int -> Bytes -> Result Int String` (`Err "byte index out of range"`) |
| `Bytes.slice` | `Int -> Int -> Bytes -> Result Bytes String` (start, count; `Err "byte slice out of range"`) |
| `Bytes.concat` | `List Bytes -> Bytes` |
| `Bytes.contains` | `Bytes -> Bytes -> Bool` (needle, haystack) |
| `Bytes.u8`, `u16le`, `u16be`, `u32le`, `u32be`, `u64le`, `u64be` | `Int -> Bytes -> Option Int` (a read past the end is `None`) |
| `Bytes.putU8` ... `putU64be` | `Int -> Bytes` (the low bits; negatives as two's complement) |
| `Bytes.set` | `Int -> Int -> Bytes -> Result Bytes String` |
| `Bytes.patch` | `Int -> Bytes -> Bytes -> Result Bytes String` |
| `Bytes.crc32` | `Bytes -> Int` (IEEE 802.3, zlib's) |
| `Utf8.encode` | `String -> Result Bytes String` |
| `Utf8.decode` | `Bytes -> Result String String` (`Err "invalid UTF-8 at byte N"`) |
| `Utf8.decodeReplace` | `Bytes -> String` (each byte that starts no well-formed sequence becomes U+FFFD) |
| `Utf8.decodeChunk`, `decodeChunkReplace` | `Bytes -> Bytes -> Bool -> Result (String, Bytes) String` (carry, chunk, final) |

- **One decode message on both sides.** Sol's `Utf8.decode` used to answer
  the text library's exception text (`Cannot decode byte '\xe9':
  Data.Text.Encoding: Invalid UTF-8 stream`), which names a byte but not
  where it is. Both sides now answer `invalid UTF-8 at byte N`, where `N` is
  the first byte offset that does not start a well-formed sequence (Unicode
  table 3-7). Sol's other UTF-8 reads (`readPath` on a binary file, streams,
  pipes) use the same function and so give the same message.
- **The test.** `tests/shared/bytes.fpr` runs natively and as a Sol script
  under the `std-shared` check. The two runs must print the same bytes: every
  operation above, its error cases, and UTF-8 edges (overlong forms,
  surrogates, past U+10FFFF, truncated sequences, chunk carries).

## Text rules for 1.0

Jack decided both of these on 8 December 2026.

- **`chr` makes one byte.** `chr n` answers the one-byte string whose byte
  is `n`, and traps outside 0..255. It does not encode a code point:
  `chr 233` is the single byte `0xE9`, not `"é"` (which is the two bytes
  `0xC3 0xA9`). So a `String` built with `chr` may hold bytes that are not
  UTF-8. Code that needs checked text goes through `Utf8.decode`, and code
  that holds arbitrary bytes uses `Bytes`.
- **Slicing counts bytes, until 2.0.** Lengths, positions, `substr`,
  `charAt` and `Bytes.slice` count bytes. A slice whose start or end falls
  inside a multi-byte character is answered with the bytes asked for. It is
  not refused, trapped or rounded to a character boundary.
  `substr "é" 0 1` is the single byte `0xC3`. Character-aware slicing is a
  2.0 question.

## What this does not do

- **`String` validity is not checked.** Nothing refuses a `String` that is
  not UTF-8. With `chr` a byte maker, `chr 233` is such a string.
- **std still builds binary data as `String`.** `std/binary`, `std/ws` and
  `std/digest` still use `chr` byte strings. Moving them to `Bytes` is a
  separate change per module. Their callers (QOS, apps) would move with them.
- **No `Byte` element type, and no linear `Bytes 1`** for in-place writes.
  The buffer in `std/binary` (`Vector 1 Int`) is still the way to build
  large binary data in place.
- **No file I/O over `Bytes` natively.** Sol's `readBytes`/`writeBytes` are
  transactional script operations and have no native counterpart yet.
- **The printed form differs.** Sol prints a `Bytes` value as `<bytes N>`,
  native prints its constructor. The printed form is not a contract
  ([semantics §5](2026-11-26-V1-SEMANTICS.md)). Print `Bytes.toList b` for
  output both sides agree on.
- **The constructor is not hidden.** Native `Bytes` is
  `Type (BytesOf String)` in the prelude, so native code can match
  `BytesOf s` and treat the bytes as a `String` unchecked. Sol has no such
  constructor, so code that does this compiles natively only. Hiding it needs
  a private prelude name, which the compiler does not have yet.
