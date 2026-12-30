-- | On/off settings read from the environment.
--
-- Intent: one reading for every switch. The tree had four: only `1` turns
-- it on; anything but `0` leaves it on; only `FPR_NO_X=1` turns X off; and
-- any text at all, `0` included, counts as set. So `FPR_NO_INLINE=false`
-- switched inlining off and `FPR_SHARED_MAP=true` did nothing, with no
-- message either way, which spoils a bisection or a timing comparison
-- without a trace. A switch now takes `1`, `true`, `yes` or `on`, or `0`,
-- `false`, `no` or `off`, in any letter case. An empty value is the same as
-- leaving it unset. Anything else is refused by name, never guessed.
module Compiler.Switch (readSwitch, switchValue, switchError, envSwitch) where

import Data.Char (toLower)
import System.Environment (lookupEnv)
import System.Exit (exitFailure)
import System.IO (hPutStrLn, stderr)

-- | What a value says, if it is one of the eight words.
readSwitch :: String -> Maybe Bool
readSwitch value
  | word `elem` ["1", "true", "yes", "on"] = Just True
  | word `elem` ["0", "false", "no", "off"] = Just False
  | otherwise = Nothing
  where word = map toLower value

-- | A switch's setting: its default when unset or empty; the name and the
-- value when the value is not one of the words.
switchValue :: Bool -> String -> Maybe String -> Either (String, String) Bool
switchValue whenUnset name value = case value of
  Nothing -> Right whenUnset
  Just "" -> Right whenUnset
  Just text -> maybe (Left (name, text)) Right (readSwitch text)

switchError :: String -> String -> String
switchError name value =
  "error: I can't read `" ++ name ++ "=" ++ value ++ "`. I expected `1`, `true`, `yes` or `on` to switch it on, or `0`, `false`, `no` or `off` to switch it off."

-- | Read a switch from the environment; a value that is not one of the
-- words ends the program with the message.
envSwitch :: Bool -> String -> IO Bool
envSwitch whenUnset name = do
  value <- lookupEnv name
  case switchValue whenUnset name value of
    Right setting -> pure setting
    Left (n, v) -> hPutStrLn stderr (switchError n v) >> exitFailure
