module Report (writeCase, indexPage) where

import Assembly
import System.FilePath
import System.IO (readFile')
import Control.Monad (forM)

escape :: String -> String
escape = concatMap escapeChar
  where escapeChar '<' = "&lt;"
        escapeChar '>' = "&gt;"
        escapeChar '&' = "&amp;"
        escapeChar c = [c]

style :: String
style = "<!doctype html><meta charset=utf-8><title>FP-RISC assembly</title>" ++
  "<style>body{font:16px system-ui;background:#10202b;color:#e7edf1;margin:3%}" ++
  "a{color:#91e6da}summary{cursor:pointer;background:#254659;padding:12px}" ++
  "pre{overflow:auto;background:#152d3b;padding:12px}section{display:grid;grid-template-columns:50% 50%}" ++
  "details{margin:8px}article{min-width:0}</style>"

indexPage :: FilePath -> IO ()
indexPage out = writeFile (out </> "index.html") (style ++ "<h1>FP-RISC assembly comparisons</h1>")

writeCase :: FilePath -> [String] -> Bool -> IO ()
writeCase dir targets old = do
  source <- readFile' (dir </> "case.fpr")
  chunks <- forM targets $ \t -> do
    asm <- readFile' (dir </> t <.> "s")
    metrics <- readFile' (dir </> t <.> "tsv")
    let panel title name code = "<article>" ++ title ++ "<pre>" ++
          escape (unlines (body name code)) ++ "</pre></article>"
        pair title l r = "<details><summary>" ++ title ++ "</summary><section>" ++ l ++ r ++ "</section></details>"
    revisions <- if old then do
      previous <- readFile' (dir </> t ++ "-old.s")
      pure $ concat [pair ("Compiler versions · " ++ n) (panel "Previous" n previous)
                        (panel "Current" n asm) | n <- ["base","probe"]]
      else pure ""
    pure $ "<h2>" ++ t ++ "</h2>" ++ pair "Current compiler" (panel "Base" "base" asm)
      (panel "Probe" "probe" asm) ++ revisions ++ "<pre>" ++ escape metrics ++ "</pre>"
  writeFile (dir </> "index.html") $ style ++ "<pre>" ++ escape source ++ "</pre>" ++ concat chunks
