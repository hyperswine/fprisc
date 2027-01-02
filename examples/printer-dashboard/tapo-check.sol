# tapo-check.sol -- the published answers that tapo.sol must reproduce.
#
# Intent: a plug locks itself after a few failed logins, so every piece of the
# login is checked here against a known answer before tapo.sol is pointed at a
# plug. Needs no plug and no network:
#
#   fpr sol examples/printer-dashboard/tapo-check.sol
#
# Sources: FIPS 180 (SHA-1), RFC 4231 (HMAC), FIPS 197 (AES), RFC 9383
# appendix C (SPAKE2+ on P-256), and the unit tests of the `tapo` library's
# tpap_spake2p.rs and tpap_cipher.rs for the values that are TP-Link's own.
# The exit status is 0 when every check passes.
T = use "tapo".

same : String -> String -> String -> Bool .
same name got want =
  ok = got == want;
  print "{if ok then "PASS" else "FAIL"} {name}{if ok then "" else ": got {got}, want {want}"}" >> ok.

scalarHex : String -> String .
scalarHex h = Hex.encode (T.ofInt (T.toInt (T.hx h) % T.orderN) 32).

rfcProof : Result T.Proof String .
rfcProof = T.proveWith
  (T.toInt (T.hx "bb8e1bbcf3c48f62c08db243652ae55d3e5586053fca77102994f23ad95491b3"))
  (T.toInt (T.hx "7e945f34d78785b8a3ef44d0df5a1a97d6b3b460409a345ca7830387a74b1dba"))
  (T.toInt (T.hx "d1232c8e8693d02368976c174e2088851b8365d0d79a9eee709c6a05a2fad539"))
  (T.utf8 "SPAKE2+-P256-SHA256-HKDF-SHA256-HMAC-SHA256 Test Vectors") (T.utf8 "client") (T.utf8 "server")
  (T.hx "04c0f65da0d11927bdf5d560c69e1d7d939a05b0e88291887d679fcadea75810fb5cc1ca7494db39e82ff2f50665255d76173e09986ab46742c798a9a68437b048").

proofChecks : Unit -> List Bool .
proofChecks u = case rfcProof of
    Err why -> [same "RFC 9383 proof" why "a proof"]
  | Ok proof -> [
      same "RFC 9383 share" (Hex.encode proof.share) "04ef3bd051bf78a2234ec0df197f7828060fe9856503579bb1733009042c15c0c1de127727f418b5966afadfdd95a6e4591d171056b333dab97a79c7193e341727",
      same "RFC 9383 prover confirmation" (Hex.encode proof.confirm) "926cc713504b9b4d76c9162ded04b5493e89109f6d89462cd33adc46fda27527",
      same "RFC 9383 shared key" (Hex.encode proof.sharedKey) "0c5f8ccd1413423a54f6c1fb26ff01534a87f893779c6e68666d772bfd91f3e7",
      same "RFC 9383 verifier key" (Hex.encode proof.verifierKey) "ccd53c7c1fa37b64a462b40db8be101cedcf838950162902054e644b400f1680",
      same "RFC 9383 verifier confirmation accepted" "{T.verifierConfirms proof (T.hx "9747bcc4f8fe9f63defee53ac9b07876d907d55047e6ff2def2e7529089d3e68")}" "True",
      same "a wrong confirmation refused" "{T.verifierConfirms proof proof.confirm}" "False"].

cipherChecks : Unit -> List Bool .
cipherChecks u =
  (keys, nonce) = T.sessionKeys (T.bytesOf (List.range 0 31));
  message = "\{\"method\":\"get_device_info\"}";
  body = T.sealRequest keys nonce 16909060 message;
  tampered = unwrap (Bytes.set 10 (bxor 1 (unwrap (Bytes.at 10 body))) body);
  [same "request body under sequence 0x01020304" (Hex.encode body)
     "01020304c0331c1c36a5df4ce0c68e5a27b2667ebf842dc994a3fd24b9e860a60fab76d4b66b9b669d95cca10c012f13",
   same "the body opens again" (case T.openResponse keys nonce 16909060 body of Ok text -> text | Err why -> why) message,
   same "another sequence number refused" (case T.openResponse keys nonce 16909061 body of Ok text -> "opened" | Err why -> "refused") "refused",
   same "a changed byte refused" (case T.openResponse keys nonce 16909060 tampered of Ok text -> "opened" | Err why -> "refused") "refused"].

wChecks : Unit -> List Bool .
wChecks u =
  (w0, w1) = T.deriveW "f3bbbd66a63d4bf1747940578ec3d0103530e21d" (T.utf8 "0123456789abcdef") 3000;
  [same "w0 after 3000 PBKDF2 iterations" (Hex.encode (T.ofInt w0 32)) "f01588c03f935783a7c530a83ab1ade1a3261b13005521b6946dc5c7ad259f2c",
   same "w1 after 3000 PBKDF2 iterations" (Hex.encode (T.ofInt w1 32)) "de9bd4a17ba3b23e2a26fbf5ae94010c68f5e0e34388fe6ec227fcb45bd0b42e"].

main =
  (gx, gy, gz) = T.generator;
  aes = T.aesBlock (T.roundKeys (T.hx "000102030405060708090a0b0c0d0e0f")) (Bytes.toList (T.hx "00112233445566778899aabbccddeeff"));
  badShare = T.prove "credential" (T.zeros 16) 1 (T.zeros 40) (T.zeros 32) (T.zeros 32)
               (Bytes.concat [T.bytesOf [4], T.bytesOf (List.map (fn i -> 1) (List.range 1 64))]);
  results = [
    same "SHA-1 of abc" (Hex.encode (T.sha1 (T.utf8 "abc"))) "a9993e364706816aba3e25717850c26c9cd0d89d",
    same "SHA-1 of a 56-byte message (two blocks)" (Hex.encode (T.sha1 (T.utf8 "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"))) "84983e441c3bd26ebaae4aa1f95129e5e54670f1",
    same "SHA-1 of hunter2" (Hex.encode (T.sha1 (T.utf8 "hunter2"))) "f3bbbd66a63d4bf1747940578ec3d0103530e21d",
    same "HMAC-SHA256, RFC 4231 case 1" (Hex.encode (T.hmac (T.hx "0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b") (T.utf8 "Hi There"))) "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7",
    same "HKDF: TP-Link default passcode for AABBCCDDEEFF"
      (Hex.encode (T.hkdf (Bytes.concat [T.utf8 "GqY5o136oa4i6VprTlMW2DpVXxmfW8", T.hx "ddeeffaabbcc"]) (T.utf8 "tp-kdf-salt-default-passcode") (T.utf8 "tp-kdf-info-default-passcode") 32))
      "f9f270978baa582014cfc81e2b5966d92923b7f784dd84fd75429e38cc4eefc9",
    same "AES-128, FIPS 197 appendix C.1" (Hex.encode (T.bytesOf aes)) "69c4e0d86a7b0430d8cdb78070b4c55a",
    same "the generator is on the curve" "{T.onCurve gx gy}" "True",
    same "order times the generator is the identity" "{T.isIdentity (T.pointMul T.orderN T.generator)}" "True",
    same "2^256 modulo the order" (scalarHex "010000000000000000000000000000000000000000000000000000000000000000") "00000000ffffffff00000000000000004319055258e8617b0c46353d039cdaaf",
    same "2^320 - 1 modulo the order" (scalarHex "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff") "fffffffe00000001431905529c0166cd22159165b6faae70f756a571fc632550",
    same "a share that is not on the curve refused" (case badShare of Ok proof -> "accepted" | Err why -> "refused") "refused"];
  all = Bytes.concat [T.bytesOf (List.map (fn ok -> if ok then 1 else 0) results),
                      T.bytesOf (List.map (fn ok -> if ok then 1 else 0) (wChecks Unit)),
                      T.bytesOf (List.map (fn ok -> if ok then 1 else 0) (proofChecks Unit)),
                      T.bytesOf (List.map (fn ok -> if ok then 1 else 0) (cipherChecks Unit))];
  failed = List.len (List.filter (fn x -> x == 0) (Bytes.toList all));
  _ = print "{Bytes.len all - failed} of {Bytes.len all} checks passed";
  if failed == 0 then 0 else 1.
