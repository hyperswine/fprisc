-- The vendored BLAKE3 (compiler/cbits/blake3) against the official test
-- vectors (tests/blake3-vectors.json, a copy of BLAKE3's test_vectors.json),
-- and the module-hash forms built on it (compiler/Blake3.hs).
module Main (main) where

import Blake3
import Control.Monad (forM_, unless, when)
import qualified Data.ByteString as B
import Data.IORef
import Data.List (isPrefixOf)
import System.Exit (exitFailure)

-- (input_len, hash) pairs: the `hash` field, 131 bytes of extended output
vectors :: String -> [(Int, String)]
vectors = go
  where
    go s = case breakOn "\"input_len\":" s of
      Nothing -> []
      Just rest ->
        let (n, rest') = span (`elem` "0123456789") (dropWhile (== ' ') rest)
         in case breakOn "\"hash\":" rest' of
              Nothing -> []
              Just h ->
                let hex = takeWhile (/= '"') (drop 1 (dropWhile (/= '"') h))
                 in (read n, hex) : go h
    breakOn pat s
      | null s = Nothing
      | pat `isPrefixOf` s = Just (drop (length pat) s)
      | otherwise = breakOn pat (tail s)

main :: IO ()
main = do
  json <- readFile "tests/blake3-vectors.json"
  let vs = vectors json
  failures <- newIORef (0 :: Int)
  let check what ok = unless ok $ do
        putStrLn ("FAIL " ++ what)
        modifyIORef' failures (+ 1)
  check "the vector file has its 35 cases" (length vs == 35)
  forM_ vs $ \(n, want) -> do
    let input = B.pack [fromIntegral (i `mod` 251) | i <- [0 .. n - 1]]
    check ("input_len " ++ show n ++ ": extended output") (blake3Hex (length want `div` 2) input == want)
    check ("input_len " ++ show n ++ ": 32-byte hash") (blake3Hex 32 input == take 64 want)
    check ("input_len " ++ show n ++ ": 16-byte prefix") (blake3Hex 16 input == take 32 want)
  -- the module hash: 128 bits of BLAKE3 over the UTF-8 bytes, 32 hex digits
  check "moduleHashHex is the 16-byte prefix" (moduleHashHex "" == take 32 (maybe "" id (lookup 0 vs)))
  check "moduleHashHex has 32 digits" (length (moduleHashHex "x = 1.") == moduleHashDigits)
  check "UTF-8 input" (moduleHashHex "λ" == blake3Hex 16 (B.pack [0xce, 0xbb]))
  -- the written forms
  let h = moduleHashHex "x = 1."
  check "showModuleHash tags b3:" (showModuleHash h == "b3:" ++ h)
  check "readModuleHash round-trips" (readModuleHash (showModuleHash h) == Just h)
  check "storeBlobName" (storeBlobName h == "b3-" ++ h ++ ".fpr")
  check "pinForm b3" (case pinForm ("b3:" ++ h) of PinB3 x -> x == h; _ -> False)
  check "pinForm legacy 16 hex" (case pinForm "0123456789abcdef" of PinLegacy _ -> True; _ -> False)
  check "pinForm untagged 32 hex is not a pin" (case pinForm h of PinBad _ -> True; _ -> False)
  check "pinForm upper-case hex is not a pin" (case pinForm ("b3:" ++ map up h) of PinBad _ -> True; _ -> h == map up h)
  check "pinForm short b3 is not a pin" (case pinForm "b3:0123" of PinBad _ -> True; _ -> False)
  check "readModuleHash refuses the legacy form" (readModuleHash "0123456789abcdef" == Nothing)
  n <- readIORef failures
  when (n > 0) $ putStrLn (show n ++ " failure(s)") >> exitFailure
  putStrLn ("Blake3: " ++ show (length vs) ++ " official vectors (extended, 32- and 16-byte), module-hash forms: PASS")
  where
    up c = if c >= 'a' && c <= 'f' then toEnum (fromEnum c - 32) else c
