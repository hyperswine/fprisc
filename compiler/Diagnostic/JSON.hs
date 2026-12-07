module Diagnostic.JSON (object, array, string) where

import Data.Char (ord)
import Data.List (intercalate)
import Numeric (showHex)

object :: [(String,String)] -> String
object xs="{"++intercalate "," [string k++":"++v | (k,v)<-xs]++"}"
array :: [String] -> String
array xs="["++intercalate "," xs++"]"
string :: String -> String
string s='"':concatMap escape s++"\""
  where
    escape '"'="\\\""; escape '\\'="\\\\"
    escape c | ord c<32=let h=showHex (ord c) "" in "\\u"++replicate (4-length h) '0'++h
             | otherwise=[c]
