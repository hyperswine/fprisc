# Passkeys (plan for 0.23)

Status: plan, not started. Written 2026-12-11 against `std/signkey.fpr`,
`std/ed25519.fpr` and `std/sha.fpr` on main (2a26afe5). This is the second
0.23 item, beside [clientcalc let and fold](2026-12-11-CLIENTCALC-LET-FOLD-PLAN.md).

## Why

`std/signkey` keeps an extractable Ed25519 key in the page's IndexedDB. The
person has to save a key file or lose the account when the browser's storage
is cleared. Passkeys (WebAuthn) keep the key in the platform authenticator
(iCloud Keychain, Google Password Manager, Windows Hello, a security key).
They sync across the person's devices and need no file. The video platform
signs in with std/signkey today, and it is the first user.

## How WebAuthn differs from std/signkey

1. **The private key never leaves the authenticator.** There is nothing to
   save or import.
2. **The signed bytes have a fixed format.** The signature covers
   `authenticatorData || SHA-256(clientDataJSON)`. `clientDataJSON` carries the
   challenge (base64url), the origin and `type` (`webauthn.create` or
   `webauthn.get`). The server must check all of these, then the first 32
   bytes of `authenticatorData` (SHA-256 of the RP ID) and its flags
   (UP, and UV when it is required), and only then the signature.
3. **The algorithm is usually ES256 (P-256 ECDSA)**, and iCloud Keychain only
   offers ES256. Some authenticators offer EdDSA (COSE alg -8), which
   `std/ed25519` already verifies. std has no P-256.
4. **Registration returns the public key as a COSE key inside CBOR**
   (`attestedCredentialData` in `authenticatorData`). With attestation
   `"none"` no certificate chain is checked, but the key still has to be
   decoded.
5. **The sign count** is in `authenticatorData`. Synced passkeys report 0
   forever. Record the count, and refuse a nonzero count that does not
   increase.

## Design

### std/p256 (new, ExtBase, beside std/ed25519)

- `verify : String -> String -> String -> Bool`: the public key
  (uncompressed point, 65 bytes, hex), the message bytes, and the DER
  signature. It hashes with `std/sha` SHA-256. The arithmetic is over Int
  (bignum), in the same style as `std/ed25519`: affine or Jacobian points,
  and modular inverse by exponentiation.
- `validKey`: the point is on the curve and not the identity.
- DER decoding of `(r, s)`: refuse `r` or `s` outside `[1, n-1]` and non-minimal
  encodings.
- Tests: Wycheproof `ecdsa_secp256r1_sha256` vectors (valid and invalid,
  including the DER edge cases) in a std golden. Also a Sol check, if Sol
  must verify too (it must, if `std/live` apps run under Sol).
- Speed: verifying runs once per sign-in. Measure against `std/ed25519` and
  record the time; this is not optimised up front.

### std/cbor (minimal) and the COSE key

- Read only what WebAuthn needs: unsigned and negative ints, byte and text
  strings, arrays and maps, with definite lengths. Refuse everything else
  (tags, floats, indefinite lengths) with a message, never silently.
- `coseKey : String -> Result CoseKey String`, where
  `CoseKey = Type (Es256 String | EdDsa String)`. It checks kty, alg and crv,
  and coordinate lengths.
- `authData : String -> Result AuthData String` returns the rpIdHash, flags,
  sign count, and, when present, the credential id and COSE key.

### std/passkey (new, for std/live pages)

It has the same shape as `std/signkey`'s engine, so an app swaps one for the
other or offers both:

```
Keys = use "std/passkey".
Msg = Type (... | PasskeyMade String String String     # credential id, attestationObject, clientDataJSON
               | PasskeyProved String String String String  # credential id, authData, clientDataJSON, sig
               | PasskeyFailed String).
keys = Keys.engine "video.cswine.cloud" codec PasskeyMade PasskeyProved PasskeyFailed.
Live.Emit sid "passkey" (Keys.order (Keys.Create userHandle displayName challenge))
Live.Emit sid "passkey" (Keys.order (Keys.Get challenge allowIds))
Keys.register rp origin challenge made        # -> Result Credential String
Keys.check rp origin challenge cred proved    # -> Result Int String (the new sign count)
```

- The page script calls `navigator.credentials.create` / `get` with
  `attestation: "none"`, `residentKey: "preferred"`,
  `userVerification: "preferred"`, and `pubKeyCredParams` ES256 (-7) then
  EdDSA (-8). The bytes come back to the session as hex.
- The challenge is made by the server and used once. The origin and RP ID
  come from the engine, never from the page.
- A page that is not a secure context, or has no
  `PublicKeyCredential`, fails every order with "unsupported", the same as
  std/signkey.
- Conditional UI (passkey autofill) is left out of 0.23.

### Accounts: several credentials

This is in the app, but the pattern belongs in the doc:

```
Credential = Type (KeyFile String                  # std/signkey Ed25519 public hex
                 | Passkey String CoseKey Int)     # credential id, key, last sign count
```

- An account holds a list of credentials. Sign-in accepts any of them.
- `name#tag` stays derived from the account's first credential (a hash of its
  public key), so existing tags do not change.
- Recovery: from a signed-in page, offer "Add a passkey" and "Download a key
  file". A passkey syncs within one ecosystem only. The key file stays a
  first-class method, not a legacy one.

## Tests

- **std/p256:** the Wycheproof vectors, and a signature from the browser's
  WebCrypto ECDSA checked by `verify`.
- **std/cbor and COSE:** fixtures captured from Chrome's virtual
  authenticator, plus malformed inputs (truncated, wrong alg, wrong curve,
  indefinite length) that must be refused.
- **std/passkey browser check** (`tests/check_live_passkey.cjs`): Playwright
  with a CDP virtual authenticator (`WebAuthn.addVirtualAuthenticator`, ctap2,
  internal transport, user verified). It covers create, then get, then verify
  on the server; a wrong origin, a wrong challenge, a replayed assertion and a
  decreasing sign count are refused.
- **Video platform:** sign up with a passkey and land on `/`; sign in with it;
  add a key file to a passkey account and sign in with that; an account made
  from a key file adds a passkey.

## Steps

1. **std/p256 with Wycheproof** (1½ days). The riskiest part, so it goes
   first.
2. **Minimal std/cbor, COSE and authData** (½ day).
3. **std/passkey engine and server checks** (½ day).
4. **Browser check with the virtual authenticator** (½ day).
5. **Docs** (¼ day): a std/passkey header, docs/STD.md, and a dated page.
6. **App: credentials list, register and sign-in branches, and "add passkey"
   and "download key file"** (1 day, after 0.23.0 ships).

About 3½ to 4 days, plus the release. Together with clientcalc let and fold,
0.23 is roughly 7 to 8 days of work.

## Not in scope

- Attestation verification (certificate chains, the FIDO metadata service).
- RSA (COSE -257) credentials.
- Conditional UI / autofill, and cross-device hybrid flows beyond what the
  browser does by itself.
- Removing std/signkey.
