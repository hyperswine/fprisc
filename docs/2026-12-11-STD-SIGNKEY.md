# std/signkey and std/ed25519: sign in with a key kept in the browser (11 December 2026)

Kind: record of work, on branch `std-keys`. The video platform's owner asked for accounts made of a
key pair kept on the client: a person types a name, the browser makes an Ed25519 key, and signing in
is a challenge that only the key can answer. No passwords and no proof of work. The owner chose a
verifier in FP-RISC over linking OpenSSL (std/crypto's engine is not linked into an ordinary
`fpr build`, and std had no SHA-512), and an extractable key that can be saved as a file.

## What was added

- **std/sha: SHA-512** (`sha512`, `sha512Bytes`), whole messages only. 64-bit words in exact Ints;
  the constants are written as two 32-bit halves because a literal above 2^62 does not parse.
- **std/ed25519** (Builtin): `verify key message signature` and `validKey`, RFC 8032 in exact Int
  arithmetic modulo 2^255 - 19, extended coordinates and the unified addition formula. It refuses an
  S of L or more, a key or an R that does not decode, and the wrong lengths. It is not constant time:
  a verifier handles only public values. About 80 ms a check on this Mac (M-series), which is fine
  for one check a sign-in.
- **std/signkey** (ExtBase): the browser half, as structured JavaScript (std/javascript), on the
  ports std/livejs gives other std scripts:
  - WebCrypto makes the key and IndexedDB keeps it (database named by the application, object store
    "keys", one record). The key is extractable, so it can be saved, and so a script in the page
    could read it.
  - The session gives orders with `Live.Emit sid "signkey" (Keys.order o)`: `Create`, `Sign message`,
    `Save name file` (downloads `{v, algorithm, name, public, private}` as JSON) and `Forget`.
  - The page answers with the application's own messages, as open wires of its codec
    (`Keys.engine store codec found signed failed`): `found pub` when the page connects and after any
    change, `signed pub sig`, and `failed why` ("unsupported" outside a secure context, "no key", or
    the browser's words).
  - `Keys.importer attrs` is a file input; choosing a key file there restores the key, after
    checking that the private key gives the public key the file names.
  - Everything signed is prefixed `fpr-signkey/v1\n`, so a key signs nothing but these messages.
    `Keys.verify publicHex message signatureHex` adds the prefix and checks with std/ed25519;
    `Keys.validPublic` takes 64 lower-case hex digits that decode to a point (one spelling a key).

The message to sign is the application's: it should name its purpose, the origin and a fresh nonce
the session made, e.g. `app/login\n<origin>\n<nonce>`. std has no random source an ordinary build can
link (std/crypto's `random` is OpenSSL's), so `examples/signkey.fpr` reads 32 bytes of `/dev/urandom`
with std/file.

## Evidence

- `tests/std/ed25519.fpr`: SHA-512 vectors (empty, "abc", two blocks), RFC 8032 tests 1 to 3, a
  changed message, the wrong key, a flipped bit of R, S = L, short keys and signatures, keys that do
  not decode.
- `tests/std/signkey.fpr`: the orders, the open wires, the file input's markup, `verify` over the
  prefix (a vector made with Node's crypto), `validPublic`.
- `tests/check_live_signkey.cjs <examples/signkey.fpr built>` in Chromium: a fresh page has no key;
  Make a key; Sign in (checked on the server); the key survives a reload; a forged signature (the
  page's WebCrypto answering zeros) is refused; Save the key file; Forget; the file restores the same
  key and it signs in; a file whose public key does not match is refused; no page errors. 11 passes.
- Sol checks std-golden (68 cases), trust, std-layers and layer-gate pass.

## Open

- A random source in std that every build has (getentropy), so applications need not read
  `/dev/urandom` themselves.
- A non-extractable variant, for applications that would rather lose the key than expose it.
- SHA-512 streaming (init/update/finish), if anything needs it.
