# tapo.sol -- read a TP-Link Tapo energy plug (P110) over the LAN, in Sol alone.
#
# Intent: the printer dashboard estimates each printer's power from a published
# average. A Tapo P110 on a printer's lead measures it. The plugs on current
# firmware only speak TPAP, a login that nothing in this tree spoke, and the one
# working client was a Python binding of a Rust library. This file is that
# login and the encrypted request that follows it, so the dashboard's helper
# needs no Python.
#
# TPAP, as the plug speaks it (plain HTTP on port 80, JSON bodies):
#   1. pake_register: we send 32 random bytes; the plug answers with its own
#      random bytes, a salt, an iteration count, its SPAKE2+ share and how the
#      password is to be prepared (`extra_crypt`).
#   2. pake_share: we send our SPAKE2+ share and a confirmation; the plug
#      answers with its confirmation, a token (`stok`) and a starting sequence
#      number.
#   3. Each request after that is AES-128-CCM under keys derived from the shared
#      secret, posted to /stok=TOKEN/ds as the sequence number and ciphertext.
# The login is SPAKE2+ (RFC 9383) on P-256 with SHA-256. The password never
# leaves this process, in any form: both sides prove they know it.
#
# Written from the protocol as the `tapo` library (github.com/mihai-dinculescu/tapo,
# src/api/protocol/tpap_*.rs, December 2026) implements it. tapo-check.sol
# holds the published test vectors this file must reproduce; run it before
# pointing this at a plug, because a plug locks itself after failed logins.
#
# Not constant-time: fine against a plug on the home LAN, not for a server
# that an attacker can time.
#
# Bounds: the plug may ask for 1 to 100000 PBKDF2 iterations (the reference
# client's range; the P110 asks for 3000). A request or response is at most
# 1 MiB, the HTTP body limit this file asks Sol for; CCM's own limit with a
# 3-byte length is 16 MiB.
J = use "std/jsondoc".
S = use "std/string".

# ---- bytes and integers -------------------------------------------------------

utf8 : String -> Bytes .
utf8 s = unwrap (Utf8.encode s).

hx : String -> Bytes .
hx s = unwrap (Hex.decode s).

bytesOf : List Int -> Bytes .
bytesOf xs = unwrap (Bytes.fromList xs).

zeros : Int -> Bytes .
zeros n = if n <= 0 then Bytes.empty Unit else bytesOf (List.map (fn i -> 0) (List.range 1 n)).

# The big-endian integer that the bytes spell.
toInt : Bytes -> Int .
toInt b = List.fold (fn acc x -> acc * 256 + x) 0 (Bytes.toList b).

# n as exactly `len` big-endian bytes (n must fit).
ofInt : Int -> Int -> Bytes .
ofInt n len = bytesOf (List.map (fn i -> band (BITSHIFTR n (8 * (len - i))) 255) (List.range 1 len)).

rev : List Int -> List Int .
rev xs = List.fold (fn acc x -> x :: acc) [] xs.

xorLists : List Int -> List Int -> List Int .
xorLists xs ys = List.map (fn pair -> (x, y) = pair; bxor x y) (List.zip xs ys).

sliceOf : Int -> Int -> Bytes -> Bytes .
sliceOf start count b = unwrap (Bytes.slice start count b).

# ---- SHA-1 (the plug asks for the password as its SHA-1 in hex) ---------------

mask32 : Int .
mask32 = 4294967295.

rotl32 : Int -> Int -> Int .
rotl32 x n = band (bor (BITSHIFTL x n) (BITSHIFTR x (32 - n))) mask32.

u32At : Int -> Bytes -> Int .
u32At i b = case Bytes.u32be i b of Some v -> v | None -> 0.

# The 80 words of one block, in order.
sha1Words : Bytes -> Int -> List Int .
sha1Words padded base =
  first = List.fold (fn ws i -> u32At (base + 4 * i) padded :: ws) [] (List.range 0 15);
  all = List.fold (fn ws i ->
      rotl32 (bxor (bxor (ws ! 2) (ws ! 7)) (bxor (ws ! 13) (ws ! 15))) 1 :: ws) first (List.range 16 79);
  rev all.

sha1Round : (Int, Int, Int, Int, Int) -> (Int, Int) -> (Int, Int, Int, Int, Int) .
sha1Round st iw =
  (a, b, c, d, e) = st;
  (i, w) = iw;
  f = if i < 20 then bor (band b c) (band (bxor b mask32) d)
      else if i < 40 then bxor b (bxor c d)
      else if i < 60 then bor (bor (band b c) (band b d)) (band c d)
      else bxor b (bxor c d);
  k = if i < 20 then 1518500249 else if i < 40 then 1859775393 else if i < 60 then 2400959708 else 3395469782;
  t = band (rotl32 a 5 + f + e + k + w) mask32;
  (t, a, rotl32 b 30, c, d).

sha1 : Bytes -> Bytes .
sha1 msg =
  len = Bytes.len msg;
  padded = Bytes.concat [msg, bytesOf [128], zeros ((55 - len) % 64), Bytes.putU64be (len * 8)];
  blocks = Bytes.len padded / 64;
  start = (1732584193, 4023233417, 2562383102, 271733878, 3285377520);
  (h0, h1, h2, h3, h4) = List.fold (fn h blk ->
      (a0, b0, c0, d0, e0) = h;
      (a, b, c, d, e) = List.fold sha1Round h (List.zip (List.range 0 79) (sha1Words padded (64 * blk)));
      (band (a0 + a) mask32, band (b0 + b) mask32, band (c0 + c) mask32, band (d0 + d) mask32, band (e0 + e) mask32))
    start (List.range 0 (blocks - 1));
  Bytes.concat [Bytes.putU32be h0, Bytes.putU32be h1, Bytes.putU32be h2, Bytes.putU32be h3, Bytes.putU32be h4].

# ---- HMAC-SHA256, PBKDF2, HKDF ------------------------------------------------

# The key XORed into the inner and the outer pad, worked out once per key.
hmacKeys : Bytes -> (Bytes, Bytes) .
hmacKeys key =
  k = if Bytes.len key > 64 then Sha256.bytes key else key;
  ks = Bytes.toList (Bytes.concat [k, zeros (64 - Bytes.len k)]);
  (bytesOf (List.map (fn x -> bxor x 54) ks), bytesOf (List.map (fn x -> bxor x 92) ks)).

hmacWith : (Bytes, Bytes) -> Bytes -> Bytes .
hmacWith keys msg =
  (inner, outer) = keys;
  Sha256.bytes (Bytes.concat [outer, Sha256.bytes (Bytes.concat [inner, msg])]).

hmac : Bytes -> Bytes -> Bytes .
hmac key msg = hmacWith (hmacKeys key) msg.

# One 32-byte block of PBKDF2-HMAC-SHA256. The running XOR is kept as an Int.
pbkdf2Block : (Bytes, Bytes) -> Bytes -> Int -> Int -> Bytes .
pbkdf2Block keys salt iterations index =
  u1 = hmacWith keys (Bytes.concat [salt, Bytes.putU32be index]);
  (last, acc) = List.fold (fn st k ->
      (u, acc) = st;
      v = hmacWith keys u;
      (v, bxor acc (toInt v))) (u1, toInt u1) (List.range 2 iterations);
  ofInt acc 32.

pbkdf2 : Bytes -> Bytes -> Int -> Int -> Bytes .
pbkdf2 password salt iterations len =
  keys = hmacKeys password;
  blocks = (len + 31) / 32;
  sliceOf 0 len (Bytes.concat (List.map (fn i -> pbkdf2Block keys salt iterations i) (List.range 1 blocks))).

# HKDF-SHA256 for up to 255 * 32 bytes. An empty salt is 32 zero bytes (RFC 5869).
hkdf : Bytes -> Bytes -> Bytes -> Int -> Bytes .
hkdf ikm salt info len =
  prk = hmac (if Bytes.len salt == 0 then zeros 32 else salt) ikm;
  keys = hmacKeys prk;
  blocks = (len + 31) / 32;
  (last, out) = List.fold (fn st i ->
      (prev, parts) = st;
      t = hmacWith keys (Bytes.concat [prev, info, bytesOf [i]]);
      (t, Bytes.concat [parts, t])) (Bytes.empty Unit, Bytes.empty Unit) (List.range 1 blocks);
  sliceOf 0 len out.

# ---- P-256 --------------------------------------------------------------------

fieldP : Int .
fieldP = toInt (hx "ffffffff00000001000000000000000000000000ffffffffffffffffffffffff").
orderN : Int .
orderN = toInt (hx "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551").
curveB : Int .
curveB = toInt (hx "5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b").

# A point in Jacobian coordinates (X, Y, Z): x = X / Z^2, y = Y / Z^3; Z = 0 is the identity.
generator : (Int, Int, Int) .
generator = (toInt (hx "6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296"),
             toInt (hx "4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"), 1).

identity : (Int, Int, Int) .
identity = (1, 1, 0).

# base ^ e mod m, for an exponent below 2^256.
modPow : Int -> Int -> Int -> Int .
modPow base e m = List.fold (fn acc i ->
    sq = acc * acc % m;
    if band (BITSHIFTR e (255 - i)) 1 == 1 then sq * base % m else sq) 1 (List.range 0 255).

pointDouble : (Int, Int, Int) -> (Int, Int, Int) .
pointDouble pt =
  (x, y, z) = pt;
  if z == 0 or y == 0 then identity else (
    p = fieldP;
    delta = z * z % p;
    gamma = y * y % p;
    beta = x * gamma % p;
    alpha = 3 * (x - delta) * (x + delta) % p;
    x3 = (alpha * alpha - 8 * beta) % p;
    z3 = ((y + z) * (y + z) - gamma - delta) % p;
    y3 = (alpha * (4 * beta - x3) - 8 * gamma * gamma) % p;
    (x3, y3, z3)).

pointAdd : (Int, Int, Int) -> (Int, Int, Int) -> (Int, Int, Int) .
pointAdd a b =
  (x1, y1, z1) = a;
  (x2, y2, z2) = b;
  if z1 == 0 then b else if z2 == 0 then a else (
    p = fieldP;
    z1z1 = z1 * z1 % p;
    z2z2 = z2 * z2 % p;
    u1 = x1 * z2z2 % p;
    u2 = x2 * z1z1 % p;
    s1 = y1 * z2 * z2z2 % p;
    s2 = y2 * z1 * z1z1 % p;
    if u1 == u2 then (if s1 == s2 then pointDouble a else identity) else (
      h = (u2 - u1) % p;
      i = 4 * h * h % p;
      j = h * i % p;
      r = 2 * (s2 - s1) % p;
      v = u1 * i % p;
      x3 = (r * r - j - 2 * v) % p;
      y3 = (r * (v - x3) - 2 * s1 * j) % p;
      z3 = ((z1 + z2) * (z1 + z2) - z1z1 - z2z2) * h % p;
      (x3, y3, z3))).

pointNeg : (Int, Int, Int) -> (Int, Int, Int) .
pointNeg pt = (x, y, z) = pt; (x, (fieldP - y) % fieldP, z).

# k * pt for 0 <= k < 2^256, most significant bit first.
pointMul : Int -> (Int, Int, Int) -> (Int, Int, Int) .
pointMul k pt = List.fold (fn acc i ->
    d = pointDouble acc;
    if band (BITSHIFTR k (255 - i)) 1 == 1 then pointAdd d pt else d) identity (List.range 0 255).

isIdentity : (Int, Int, Int) -> Bool .
isIdentity pt = (x, y, z) = pt; z == 0.

# The affine (x, y) of a point that is not the identity.
affine : (Int, Int, Int) -> (Int, Int) .
affine pt =
  (x, y, z) = pt;
  p = fieldP;
  zi = modPow z (p - 2) p;
  zi2 = zi * zi % p;
  (x * zi2 % p, y * zi2 % p * zi % p).

onCurve : Int -> Int -> Bool .
onCurve x y = y * y % fieldP == (x * x % fieldP * x - 3 * x + curveB) % fieldP.

# The 65 bytes 04 || x || y (SEC1, uncompressed).
pointBytes : (Int, Int, Int) -> Bytes .
pointBytes pt = (x, y) = affine pt; Bytes.concat [bytesOf [4], ofInt x 32, ofInt y 32].

# A SEC1 point, compressed (33 bytes) or not (65 bytes). The identity and
# anything that is not on the curve are refused.
pointOf : Bytes -> Result (Int, Int, Int) String .
pointOf b =
  tag = case Bytes.u8 0 b of Some v -> v | None -> 0;
  if tag == 4 and Bytes.len b == 65 then (
    x = toInt (sliceOf 1 32 b);
    y = toInt (sliceOf 33 32 b);
    if x < fieldP and y < fieldP and onCurve x y then Ok (x, y, 1) else Err "not a point of P-256")
  else if (tag == 2 or tag == 3) and Bytes.len b == 33 then (
    x = toInt (sliceOf 1 32 b);
    rhs = (x * x % fieldP * x - 3 * x + curveB) % fieldP;
    root = modPow rhs ((fieldP + 1) / 4) fieldP;
    y = if root % 2 == tag % 2 then root else fieldP - root;
    if x < fieldP and onCurve x y then Ok (x, y, 1) else Err "not a point of P-256")
  else Err "not a SEC1 point".

# ---- SPAKE2+ (RFC 9383), the prover's side ------------------------------------

# The points M and N that RFC 9383 assigns to P-256.
spakeM : (Int, Int, Int) .
spakeM = unwrap (pointOf (hx "02886e2f97ace46e55ba9dd7242579f2993b64e16ef3dcab95afd497333d8fa12f")).
spakeN : (Int, Int, Int) .
spakeN = unwrap (pointOf (hx "03d8bbd6c639c62937b04d997f38c3770719c629d7014d49a24b4f98baa1292b49")).

# Each item behind its length as 8 little-endian bytes.
transcript : List Bytes -> Bytes .
transcript items = Bytes.concat (List.map (fn item -> Bytes.concat [Bytes.putU64le (Bytes.len item), item]) items).

# What the prover holds after seeing the verifier's share: its own share, its
# confirmation, the shared key, and the key that checks the verifier's confirmation.
Proof = Record { share : Bytes, confirm : Bytes, sharedKey : Bytes, verifierKey : Bytes }.

proveWith : Int -> Int -> Int -> Bytes -> Bytes -> Bytes -> Bytes -> Result Proof String .
proveWith w0 w1 x context proverId verifierId verifierShare =
  case pointOf verifierShare of
      Err why -> Err "the plug's share is {why}"
    | Ok theirs -> (
        mine = pointAdd (pointMul x generator) (pointMul w0 spakeM);
        unmasked = pointAdd theirs (pointNeg (pointMul w0 spakeN));
        z = pointMul x unmasked;
        v = pointMul w1 unmasked;
        if isIdentity z or isIdentity v then Err "the plug's share leads to a key that is not secret" else (
          share = pointBytes mine;
          theirBytes = pointBytes theirs;
          mainKey = Sha256.bytes (transcript [context, proverId, verifierId, pointBytes spakeM, pointBytes spakeN,
                                              share, theirBytes, pointBytes z, pointBytes v, ofInt w0 32]);
          confirmKeys = hkdf mainKey (Bytes.empty Unit) (utf8 "ConfirmationKeys") 64;
          Ok { share = share,
               confirm = hmac (sliceOf 0 32 confirmKeys) theirBytes,
               sharedKey = hkdf mainKey (Bytes.empty Unit) (utf8 "SharedKey") 32,
               verifierKey = sliceOf 32 32 confirmKeys })).

# Whether `confirm` shows that the plug knows the password too.
verifierConfirms : Proof -> Bytes -> Bool .
verifierConfirms proof confirm = Hex.encode (hmac proof.verifierKey proof.share) == Hex.encode confirm.

# w0 and w1: the two 40-byte halves of PBKDF2's output, each reduced modulo the group order.
deriveW : String -> Bytes -> Int -> (Int, Int) .
deriveW credential salt iterations =
  key = pbkdf2 (utf8 credential) salt iterations 80;
  (toInt (sliceOf 0 40 key) % orderN, toInt (sliceOf 40 40 key) % orderN).

# `secret` is 40 random bytes: it becomes the prover's private scalar.
prove : String -> Bytes -> Int -> Bytes -> Bytes -> Bytes -> Bytes -> Result Proof String .
prove credential salt iterations secret userRandom deviceRandom deviceShare =
  (w0, w1) = deriveW credential salt iterations;
  x = 1 + toInt secret % (orderN - 1);
  context = Sha256.bytes (Bytes.concat [utf8 "PAKE V1", userRandom, deviceRandom]);
  proveWith w0 w1 x context (Bytes.empty Unit) (Bytes.empty Unit) deviceShare.

# ---- AES-128 and CCM ----------------------------------------------------------

sbox : Bytes .
sbox = hx ("637c777bf26b6fc53001672bfed7ab76ca82c97dfa5947f0add4a2af9ca472c0"
         + "b7fd9326363ff7cc34a5e5f171d8311504c723c31896059a071280e2eb27b275"
         + "09832c1a1b6e5aa0523bd6b329e32f8453d100ed20fcb15b6acbbe394a4c58cf"
         + "d0efaafb434d338545f9027f503c9fa851a3408f929d38f5bcb6da2110fff3d2"
         + "cd0c13ec5f974417c4a77e3d645d197360814fdc222a908846eeb814de5e0bdb"
         + "e0323a0a4906245cc2d3ac629195e479e7c8376d8dd54ea96c56f4ea657aae08"
         + "ba78252e1ca6b4c6e8dd741f4bbd8b8a703eb5664803f60e613557b986c11d9e"
         + "e1f8981169d98e949b1e87e9ce5528df8ca1890dbfe6426841992d0fb054bb16").

sub : Int -> Int .
sub x = case Bytes.u8 x sbox of Some v -> v | None -> 0.

xtime : Int -> Int .
xtime x = band (bxor (x * 2) (if x >= 128 then 27 else 0)) 255.

# The 11 round keys of a 16-byte key, each as 16 bytes.
roundKeys : Bytes -> List (List Int) .
roundKeys key =
  first = List.fold (fn ws i -> u32At (4 * i) key :: ws) [] (List.range 0 3);
  rcon = [1, 2, 4, 8, 16, 32, 64, 128, 27, 54];
  all = rev (List.fold (fn ws i ->
      prev = ws ! 0;
      mixed = if i % 4 == 0
        then (r = band (bor (BITSHIFTL prev 8) (BITSHIFTR prev 24)) mask32;
              s = bor (bor (BITSHIFTL (sub (BITSHIFTR r 24)) 24) (BITSHIFTL (sub (band (BITSHIFTR r 16) 255)) 16))
                      (bor (BITSHIFTL (sub (band (BITSHIFTR r 8) 255)) 8) (sub (band r 255)));
              bxor s (BITSHIFTL (rcon ! (i / 4 - 1)) 24))
        else prev;
      bxor (ws ! 3) mixed :: ws) first (List.range 4 43));
  List.map (fn r -> Bytes.toList (Bytes.concat (List.map (fn c -> Bytes.putU32be (all ! (4 * r + c))) (List.range 0 3))))
    (List.range 0 10).

shiftRows : List Int -> List Int .
shiftRows s = List.map (fn i -> s ! (i % 4 + 4 * ((i / 4 + i % 4) % 4))) (List.range 0 15).

mixColumn : List Int -> Int -> List Int .
mixColumn s c =
  a0 = s ! (4 * c); a1 = s ! (4 * c + 1); a2 = s ! (4 * c + 2); a3 = s ! (4 * c + 3);
  [bxor (bxor (xtime a0) (bxor (xtime a1) a1)) (bxor a2 a3),
   bxor (bxor a0 (xtime a1)) (bxor (bxor (xtime a2) a2) a3),
   bxor (bxor a0 a1) (bxor (xtime a2) (bxor (xtime a3) a3)),
   bxor (bxor (bxor (xtime a0) a0) a1) (bxor a2 (xtime a3))].

mixColumns : List Int -> List Int .
mixColumns s = List.fold (fn out c -> Bytes.toList (Bytes.concat [bytesOf out, bytesOf (mixColumn s c)])) [] (List.range 0 3).

# One block under the round keys.
aesBlock : List (List Int) -> List Int -> List Int .
aesBlock keys block =
  start = xorLists block (keys ! 0);
  mid = List.fold (fn s r -> xorLists (mixColumns (shiftRows (List.map sub s))) (keys ! r)) start (List.range 1 9);
  xorLists (shiftRows (List.map sub mid)) (keys ! 10).

# CCM with a 12-byte nonce, a 16-byte tag and no associated data (RFC 3610
# with L = 3, M = 16): the counter block for index i, and the CBC-MAC.
ccmCounter : Bytes -> Int -> List Int .
ccmCounter nonce i = Bytes.toList (Bytes.concat [bytesOf [2], nonce, ofInt i 3]).

ccmMac : List (List Int) -> Bytes -> Bytes -> List Int .
ccmMac keys nonce plain =
  len = Bytes.len plain;
  first = aesBlock keys (Bytes.toList (Bytes.concat [bytesOf [58], nonce, ofInt len 3]));
  padded = Bytes.concat [plain, zeros ((16 - len % 16) % 16)];
  mac = if len == 0 then first else List.fold (fn x i ->
      aesBlock keys (xorLists x (Bytes.toList (sliceOf (16 * i) 16 padded)))) first (List.range 0 (Bytes.len padded / 16 - 1));
  xorLists mac (aesBlock keys (ccmCounter nonce 0)).

# The keystream XORed into `data` (the same call encrypts and decrypts).
ccmStream : List (List Int) -> Bytes -> Bytes -> Bytes .
ccmStream keys nonce data =
  len = Bytes.len data;
  if len == 0 then data else Bytes.concat (List.map (fn i ->
      part = sliceOf (16 * i) (if 16 * i + 16 <= len then 16 else len - 16 * i) data;
      bytesOf (xorLists (Bytes.toList part) (aesBlock keys (ccmCounter nonce (i + 1)))))
    (List.range 0 ((len - 1) / 16))).

# Ciphertext followed by its 16-byte tag.
ccmSeal : List (List Int) -> Bytes -> Bytes -> Bytes .
ccmSeal keys nonce plain = Bytes.concat [ccmStream keys nonce plain, bytesOf (ccmMac keys nonce plain)].

ccmOpen : List (List Int) -> Bytes -> Bytes -> Result Bytes String .
ccmOpen keys nonce sealed =
  len = Bytes.len sealed - 16;
  if len < 0 then Err "shorter than its 16-byte tag" else (
    plain = ccmStream keys nonce (sliceOf 0 len sealed);
    if Hex.encode (bytesOf (ccmMac keys nonce plain)) == Hex.encode (sliceOf len 16 sealed)
      then Ok plain else Err "the tag does not match").

# ---- the session --------------------------------------------------------------

# The request keys of a session: AES round keys, the 12-byte base nonce, and
# where requests go.
Session = Record { keys : List (List Int), nonce : Bytes, url : String, seq : Int }.

sessionKeys : Bytes -> (List (List Int), Bytes) .
sessionKeys sharedKey =
  (roundKeys (hkdf sharedKey (utf8 "tp-kdf-salt-aes128-key") (utf8 "tp-kdf-info-aes128-key") 16),
   hkdf sharedKey (utf8 "tp-kdf-salt-aes128-iv") (utf8 "tp-kdf-info-aes128-iv") 12).

# The base nonce with its last 4 bytes replaced by the sequence number.
seqNonce : Bytes -> Int -> Bytes .
seqNonce base seq = Bytes.concat [sliceOf 0 8 base, Bytes.putU32be seq].

# A request body: the sequence number, then ciphertext and tag.
sealRequest : List (List Int) -> Bytes -> Int -> String -> Bytes .
sealRequest keys base seq text = Bytes.concat [Bytes.putU32be seq, ccmSeal keys (seqNonce base seq) (utf8 text)].

openResponse : List (List Int) -> Bytes -> Int -> Bytes -> Result String String .
openResponse keys base seq body =
  if Bytes.len body < 20 then Err "a response of {Bytes.len body} bytes is too short"
  else if u32At 0 body != seq then Err "the response is for request {u32At 0 body}, not {seq}"
  else (case ccmOpen keys (seqNonce base seq) (sliceOf 4 (Bytes.len body - 4) body) of
      Err why -> Err "the response could not be decrypted: {why}"
    | Ok plain -> (case Utf8.decode plain of Ok text -> Ok text | Err e -> Err "the response is not text")).

# ---- talking to the plug (immediate: use from a `>!` statement) ----------------

# The HTTP exchange, two ways. Sol's own client is the default. With
# TAPO_TRANSPORT=curl in the environment the system's `curl` does it instead:
# on macOS a launchd job may reach the local network only through Apple's own
# programs (Local Network privacy refuses others with "couldn't connect"), and
# the meter's timer is such a job. The body goes to `curl` as hex on standard
# input and the answer comes back as hex, so no byte passes through a shell
# argument; the URL and content type are positional arguments, never spliced.
viaCurl : Unit -> Bool .
viaCurl u = case Env.get "TAPO_TRANSPORT" of Ok (EnvText v) -> v == "curl" | _ -> False.

curlScript : String .
curlScript = "/usr/bin/xxd -r -p | /usr/bin/curl -s -S --fail --max-time \"$3\" -X POST -H \"Content-Type: $2\" --data-binary @- \"$1\" | /usr/bin/xxd -p; exit $\{PIPESTATUS[1]}".

curlPost : Int -> String -> String -> Bytes -> Result Bytes String .
curlPost ms url kind body =
  seconds = "{ms / 1000}.{(ms % 1000) / 100}";
  case Proc.query (ProcessSpec ["/bin/bash", "-c", curlScript, "tapo", url, kind, seconds] "" [] (Hex.encode body) (ms + 5000)) of
      Err e -> Err "no answer from the plug (curl could not be run)"
    | Ok result -> (case result of ProcessResult status out err ->
        if status == 22 then Err "the plug answered an HTTP error"
        else if status != 0 then Err "no answer from the plug (curl exit {status})"
        else (case Hex.decode (S.concat (S.words out)) of Ok bytes -> Ok bytes | Err e2 -> Err "the plug's answer could not be read")).

post : Int -> String -> String -> Bytes -> Result Bytes String .
post ms url kind body =
  if viaCurl Unit then curlPost ms url kind body else
  (case Http.request (HttpOptions ms 1048576 65536 NoRedirect "" [])
                    (HttpRequest "POST" url [("Content-Type", kind)] body) of
      Err e -> (case e of HttpError reason code detail -> Err "no answer from the plug ({detail})")
    | Ok response -> (case response of HttpResponse status headers bytes ->
        if status == 200 then Ok bytes else Err "the plug answered HTTP {status}")).

postTo : String -> String -> Bytes -> Result Bytes String .
postTo url kind body = post 15000 url kind body.

# One step of the login: the `result` object, or the plug's error code.
loginStep : String -> String -> Result J.Json String .
loginStep url body =
  postTo "{url}/" "application/json" (utf8 body) |>? (fn bytes ->
  (case Utf8.decode bytes of Err e -> Err "the plug's answer is not text" | Ok text ->
  J.parse text |>? (fn doc ->
  J.get "error_code" doc |>? J.num |>? (fn code ->
  if code != 0 then Err "the plug refused the login step with error {code}" else J.get "result" doc)))).

b64Field : String -> J.Json -> Result Bytes String .
b64Field name doc = J.get name doc |>? J.text |>? (fn text -> case Base64.decode text of
    Ok bytes -> Ok bytes | Err e -> Err "the plug's {name} is not base64").

# How the plug wants the password prepared. Only what a P110 was seen to ask
# for (the SHA-1 in hex) and the plain password are known here.
credentialFor : String -> J.Json -> Result String String .
credentialFor password result =
  case J.path ["extra_crypt", "params", "passwd_id"] result |>? J.num of
      Ok 2 -> Ok (Hex.encode (sha1 (utf8 password)))
    | Ok 4 -> Ok password
    | Ok other -> Err "the plug asks for password transform {other}, which this file does not know"
    | Err e -> Err "the plug names no password transform".

# What pake_register answers, checked.
Registration = Record { iterations : Int, deviceRandom : Bytes, salt : Bytes, deviceShare : Bytes, credential : String }.

registerBody : Bytes -> String .
registerBody userRandom = "\{\"method\":\"login\",\"params\":\{\"sub_method\":\"pake_register\","
  + "\"username\":\"21232f297a57a5a743894a0e4a801fc3\","
  + "\"user_random\":\"{Base64.encode userRandom}\",\"cipher_suites\":[1],"
  + "\"encryption\":[\"aes_128_ccm\"],\"passcode_type\":\"userpw\"}}".

shareBody : Proof -> String .
shareBody proof = "\{\"method\":\"login\",\"params\":\{\"sub_method\":\"pake_share\","
  + "\"user_share\":\"{Base64.encode proof.share}\","
  + "\"user_confirm\":\"{Base64.encode proof.confirm}\"}}".

checkedRegistration : Int -> Int -> String -> Bytes -> Bytes -> Bytes -> String -> Result Registration String .
checkedRegistration iterations suite encryption deviceRandom salt deviceShare credential =
  if suite != 1 or encryption != "aes_128_ccm" then Err "the plug picked a cipher this file does not speak"
  else if iterations < 1 or iterations > 100000 then Err "the plug asks for {iterations} PBKDF2 iterations"
  else if Bytes.len deviceRandom != 32 then Err "the plug's dev_random is not 32 bytes"
  else Ok { iterations = iterations, deviceRandom = deviceRandom, salt = salt, deviceShare = deviceShare, credential = credential }.

registrationOf : String -> J.Json -> Result Registration String .
registrationOf password reg =
  J.get "iterations" reg |>? J.num |>? (fn iterations ->
  J.get "cipher_suites" reg |>? J.num |>? (fn suite ->
  J.get "encryption" reg |>? J.text |>? (fn encryption ->
  b64Field "dev_random" reg |>? (fn deviceRandom ->
  b64Field "dev_salt" reg |>? (fn salt ->
  b64Field "dev_share" reg |>? (fn deviceShare ->
  credentialFor password reg |>? (fn credential ->
  checkedRegistration iterations suite encryption deviceRandom salt deviceShare credential))))))).

sessionOf : String -> Proof -> J.Json -> Result Session String .
sessionOf url proof shared =
  b64Field "dev_confirm" shared |>? (fn deviceConfirm ->
  J.get "stok" shared |>? J.text |>? (fn token ->
  J.get "start_seq" shared |>? J.num |>? (fn startSeq ->
  if not (verifierConfirms proof deviceConfirm) then Err "the plug did not prove it knows the password"
  else ((keys, nonce) = sessionKeys proof.sharedKey;
        Ok { keys = keys, nonce = nonce, url = "{url}/stok={token}/ds", seq = startSeq })))).

# Log in to the plug at `host` (an address, or address:port) with the account
# password and 72 fresh random bytes. Answers a session for `request`.
login : String -> String -> Bytes -> Result Session String .
login host password random =
  if Bytes.len random < 72 then Err "login needs 72 random bytes" else (
    url = "http://{host}";
    userRandom = sliceOf 0 32 random;
    loginStep url (registerBody userRandom) |>? (fn reg ->
    registrationOf password reg |>? (fn r ->
    prove r.credential r.salt r.iterations (sliceOf 32 40 random) userRandom r.deviceRandom r.deviceShare |>? (fn proof ->
    loginStep url (shareBody proof) |>? (fn shared ->
    sessionOf url proof shared))))).

# One request, as JSON text such as {"method":"get_energy_usage"}. Answers the
# decrypted JSON text and the session to use for the next request.
request : Session -> String -> (Result String String, Session) .
request session text =
  next = { session | seq = session.seq + 1 };
  (postTo session.url "application/octet-stream" (sealRequest session.keys session.nonce session.seq text) |>? (fn body ->
     openResponse session.keys session.nonce session.seq body), next).

# ---- what a reader script needs around the session ------------------------------

# Whether a device that speaks TPAP answers at `host` within `ms`. No login and
# no password: the question every Tapo device answers to anyone on the LAN.
answers : String -> Int -> Bool .
answers host ms =
  case post ms "http://{host}/" "application/json" (utf8 "\{\"method\":\"login\",\"params\":\{\"sub_method\":\"discover\"}}") of
      Err e -> False
    | Ok bytes -> Bytes.contains (utf8 "\"tpap\"") bytes.

unquote : String -> String .
unquote v =
  n = String.len v;
  if n >= 2 and (String.at v 0 == 34 or String.at v 0 == 39) and String.at v (n - 1) == String.at v 0
    then S.slice 1 (n - 1) v else v.

# The value of the TAPO_PASSWORD line of an env file's text, or "".
passwordIn : String -> String .
passwordIn text = List.fold (fn found line ->
    trimmed = S.trim line;
    entry = if S.startsWith "export " trimmed then S.trim (S.dropLeft 7 trimmed) else trimmed;
    if found == "" and S.startsWith "TAPO_PASSWORD=" entry then unquote (S.dropLeft 14 entry) else found) "" (S.lines text).

# 72 bytes from the system's random source. Sol has no random call and its file
# reader takes regular files only, so `od` reads /dev/urandom and prints hex.
randomBytes : Unit -> Result Bytes String .
randomBytes u = Proc.query (ProcessSpec ["/usr/bin/od", "-An", "-v", "-tx1", "-N72", "/dev/urandom"] "" [] "" 5000) |>? (fn result ->
  case result of ProcessResult status out err ->
    (if status != 0 then Err "od could not read /dev/urandom" else
      (case Hex.decode (S.concat (S.words out)) of
          Ok bytes -> (if Bytes.len bytes == 72 then Ok bytes else Err "the random source gave {Bytes.len bytes} bytes")
        | Err e -> Err "the random source gave no hex"))).

# The `result` object of a decrypted answer, or the plug's error code.
resultOf : String -> Result J.Json String .
resultOf text = J.parse text |>? (fn doc -> J.get "error_code" doc |>? J.num |>? (fn code ->
  if code != 0 then Err "the plug answered error {code}" else J.get "result" doc)).

# What a P110 measures: the draw now, and its own energy counters.
Reading = Record { name : String, watts : Int, todayWh : Int, monthWh : Int }.

# The name the owner gave the device in the Tapo app (sent as base64).
nameOf : J.Json -> Result String String .
nameOf info = J.get "nickname" info |>? J.text |>? (fn coded -> case Base64.decode coded of
    Err e -> Err "the device's name is not base64"
  | Ok bytes -> (case Utf8.decode bytes of Ok name -> Ok name | Err e2 -> Err "the device's name is not text")).

# Name, power and energy on one session.
measure : Session -> Result Reading String .
measure session =
  (info, session2) = request session "\{\"method\":\"get_device_info\"}";
  (power, session3) = request session2 "\{\"method\":\"get_current_power\"}";
  (usage, session4) = request session3 "\{\"method\":\"get_energy_usage\"}";
  info |>? resultOf |>? nameOf |>? (fn name ->
  power |>? resultOf |>? (fn p -> usage |>? resultOf |>? (fn e ->
  J.get "current_power" p |>? J.num |>? (fn watts ->
  J.get "today_energy" e |>? J.num |>? (fn today ->
  J.get "month_energy" e |>? J.num |>? (fn month ->
  Ok { name = name, watts = watts, todayWh = today, monthWh = month })))))).

# Log in to `host` and measure. A fresh login each time: 3000 PBKDF2 rounds, a few seconds.
readPlug : String -> String -> Result Reading String .
readPlug host password = randomBytes Unit |>? (fn random -> login host password random) |>? measure.

