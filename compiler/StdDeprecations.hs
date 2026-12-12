-- StdDeprecations.hs — std modules that were renamed, merged or moved out
-- of std (the v0.15.0 consolidation, the v1.0 Set removal).
--
-- D11: renames happen in one change, with no aliases.  An unpinned
-- `use "std/bytes"` is an error that names the replacement (and the
-- exports renamed on the way); nothing loads the new module in its place.
-- A pinned use (`use "std/bytes#hash"`) still resolves by hash from the
-- .fpr store: that is content addressing, not an alias.
module StdDeprecations
  ( StdDeprecation (..),
    removedStdModuleMessage,
    normalizeStdSpec,
  )
where

import Data.List (intercalate, isSuffixOf)
import Data.Maybe (listToMaybe)

data StdDeprecation = StdDeprecation
  { depOld :: String, -- "std/bytes"
    depNew :: String, -- "std/binary"
    depRenames :: [(String, String)] -- old export -> new export, only when different
  }

-- Strip a trailing .fpr so "std/bytes.fpr" and "std/bytes" share an entry.
normalizeStdSpec :: String -> String
normalizeStdSpec nm
  | ".fpr" `isSuffixOf` nm = take (length nm - 4) nm
  | otherwise = nm

-- The error for an unpinned use of a removed std module, naming what to
-- use instead.  Only exact std/ paths, so a user-local file is not caught.
removedStdModuleMessage :: String -> Maybe String
removedStdModuleMessage nm0 =
  case listToMaybe [d | d <- stdDeprecations, depOld d == nm] of
    Just d ->
      Just
        ( "use: \"" ++ nm ++ "\" was removed in v0.17.0; use \"" ++ depNew d ++ "\" instead"
            ++ (if null (depRenames d) then "" else " (renamed exports: " ++ intercalate ", " [o ++ " -> " ++ n | (o, n) <- depRenames d] ++ ")")
        )
    Nothing -> case lookup nm movedOut of
      Just dest ->
        Just ("use: \"" ++ nm ++ "\" left std in v0.15.0 and its copy was removed in v1.0; it is \"" ++ dest ++ "\" in the fprisc tree now: copy it into your program")
      Nothing
        | nm == "std/set" -> Just "use: \"std/set\" was removed in v0.15.0 (the v1.0 spec removed the Set type)"
        | otherwise -> Nothing
  where
    nm = normalizeStdSpec nm0

-- Helpers

-- modules that left std for examples/ (the copies kept for one cycle are gone)
movedOut :: [(String, String)]
movedOut =
  [ ("std/appearance", "examples/lib/appearance"),
    ("std/checkdemo", "examples/checkdemo"),
    ("std/gitrevision", "examples/lib/gitrevision"),
    ("std/mjpeg", "examples/lib/mjpeg"),
    ("std/money", "examples/lib/money"),
    ("std/pagination", "examples/lib/pagination"),
    ("std/printeralertcodes", "examples/printer-dashboard/printeralertcodes"),
    ("std/printeralerts", "examples/printer-dashboard/printeralerts"),
    ("std/printertelemetry", "examples/printer-dashboard/printertelemetry"),
    ("std/sessionauth", "examples/printer-dashboard/sessionauth")
  ]

-- ---------------------------------------------------------------------------
-- The table. dest is the module that absorbed the old file. Renames are
-- required whenever the old name still exists on the destination with a
-- *different* meaning, or was prefixed when the modules were merged.
-- ---------------------------------------------------------------------------

stdDeprecations :: [StdDeprecation]
stdDeprecations =
  -- pass 3: merge bytes / dir / native / ble / wifi / viewcache
  [ StdDeprecation "std/bytes" "std/binary" [],
    StdDeprecation "std/dir" "std/file" [],
    StdDeprecation "std/native" "std/reload" nativeRenames,
    StdDeprecation "std/ble" "std/esp" bleRenames,
    StdDeprecation "std/wifi" "std/esp" wifiRenames,
    StdDeprecation "std/viewcache" "std/view" viewcacheRenames,
    -- pass 2: merge log / durable
    StdDeprecation "std/logfile" "std/log" [],
    StdDeprecation "std/durable" "std/live" durableRenames,
    -- pass 1: os, transport, http, mqtt, browser
    StdDeprecation "std/osnet" "std/os" [],
    StdDeprecation "std/osio" "std/os" [],
    StdDeprecation "std/osfs" "std/os" [],
    StdDeprecation "std/oswatch" "std/os" [],
    StdDeprecation "std/osconnection" "std/os" osconnectionRenames,
    StdDeprecation "std/httpclient" "std/http" [],
    StdDeprecation "std/httpcore" "std/http" [],
    StdDeprecation "std/mqttclient" "std/mqtt" [],
    StdDeprecation "std/mqttsession" "std/mqtt" [],
    StdDeprecation "std/ownedmqtt" "std/mqtt" ownedmqttRenames,
    StdDeprecation "std/resolver" "std/transport" resolverRenames,
    StdDeprecation "std/sockettransport" "std/transport" socketRenames,
    StdDeprecation "std/connect" "std/transport" [],
    StdDeprecation "std/watchedtransport" "std/transport" watchedRenames,
    StdDeprecation "std/browserautocomplete" "std/browser" autocompleteRenames,
    StdDeprecation "std/browsercalc" "std/browser" [],
    StdDeprecation "std/browserconsole" "std/browser" consoleRenames,
    StdDeprecation "std/browserfeedback" "std/browser" feedbackRenames,
    StdDeprecation "std/browserformfill" "std/browser" formfillRenames,
    StdDeprecation "std/browsermedia" "std/browser" mediaRenames,
    StdDeprecation "std/browserstorage" "std/browser" storageRenames,
    StdDeprecation "std/livemetrics" "std/browser" metricsRenames,
    StdDeprecation "std/livenotice" "std/browser" noticeRenames
  ]

nativeRenames :: [(String, String)]
nativeRenames =
  [ ("attach", "nativeAttach"),
    ("loadAt", "nativeLoadAt"),
    ("loadVersionAt", "nativeLoadVersionAt")
  ]

bleRenames :: [(String, String)]
bleRenames =
  [ ("scan", "bleScan"),
    ("advertise", "bleAdvertise")
  ]

wifiRenames :: [(String, String)]
wifiRenames =
  [ ("info", "wifiInfo"),
    ("scan", "wifiScan"),
    ("startAp", "wifiStartAp"),
    ("stations", "wifiStations"),
    ("stop", "wifiStop")
  ]

viewcacheRenames :: [(String, String)]
viewcacheRenames =
  [ ("Output", "CacheOutput"),
    ("empty", "cacheEmpty"),
    ("begin", "cacheBegin"),
    ("output", "cacheOutput"),
    ("fragment", "cacheFragment"),
    ("item", "cacheItem"),
    ("fresh", "cacheFresh"),
    ("many", "cacheMany"),
    ("manyGo", "cacheManyGo"),
    ("finish", "cacheFinish"),
    ("retain", "cacheRetain"),
    ("stats", "cacheStats"),
    ("size", "cacheSize")
  ]

durableRenames :: [(String, String)]
durableRenames =
  [ ("Store", "DurableStore"),
    ("open", "durableOpen"),
    ("save", "durableSave"),
    ("close", "durableClose"),
    ("log", "durableLog")
  ]

osconnectionRenames :: [(String, String)]
osconnectionRenames =
  [ ("adopt", "connAdopt"),
    ("begin", "connBegin"),
    ("fd", "connFd"),
    ("status", "connStatus"),
    ("read", "connRead"),
    ("write", "connWrite"),
    ("close", "connClose")
  ]

ownedmqttRenames :: [(String, String)]
ownedmqttRenames =
  [ ("create", "ownedCreate"),
    ("begin", "ownedBegin"),
    ("next", "ownedNext"),
    ("subscribe", "ownedSubscribe"),
    ("publish", "ownedPublish"),
    ("takeNotices", "ownedTakeNotices"),
    ("phase", "ownedPhase"),
    ("close", "ownedClose"),
    ("stop", "ownedStop")
  ]

resolverRenames :: [(String, String)]
resolverRenames =
  [ ("create", "resolverCreate"),
    ("close", "resolverClose"),
    ("gate", "resolverGate"),
    ("nap", "resolverNap")
  ]

socketRenames :: [(String, String)]
socketRenames =
  [ ("failure", "socketFailure"),
    ("handle", "socketHandle"),
    ("valid", "socketValid"),
    ("readNow", "socketReadNow"),
    ("writeNow", "socketWriteNow"),
    ("waitNow", "socketWaitNow"),
    ("release", "socketRelease"),
    ("now", "socketNow")
  ]

watchedRenames :: [(String, String)]
watchedRenames =
  [ ("failure", "watchFailure"),
    ("wait", "watchWait")
  ]

autocompleteRenames :: [(String, String)]
autocompleteRenames =
  [ ("src", "autocomplete"),
    ("scope", "autocompleteScope"),
    ("from", "autocompleteFrom"),
    ("prototypes", "autocompletePrototypes"),
    ("reset", "autocompleteReset"),
    ("onPointerDown", "autocompleteOnPointerDown")
  ]

consoleRenames :: [(String, String)]
consoleRenames =
  [ ("script", "console"),
    ("remembered", "consoleRemembered"),
    ("recallIndex", "consoleRecallIndex"),
    ("remember", "consoleRemember")
  ]

feedbackRenames :: [(String, String)]
feedbackRenames =
  [ ("src", "feedback"),
    ("theme", "feedbackTheme"),
    ("prototypes", "feedbackPrototypes"),
    ("onPointerDown", "feedbackOnPointerDown")
  ]

formfillRenames :: [(String, String)]
formfillRenames =
  [ ("src", "formFill")
  ]

mediaRenames :: [(String, String)]
mediaRenames =
  [ ("program", "media"),
    ("programWithRetry", "mediaWithRetry"),
    ("programWithReconnect", "mediaWithReconnect"),
    ("active", "mediaActive"),
    ("evaluate", "mediaEvaluate"),
    ("phase", "mediaPhase"),
    ("message", "mediaMessage")
  ]

storageRenames :: [(String, String)]
storageRenames =
  [ ("script", "storage")
  ]

metricsRenames :: [(String, String)]
metricsRenames =
  [ ("script", "metrics"),
    ("milliseconds", "metricsMilliseconds"),
    ("ms", "metricsMs"),
    ("summary", "metricsSummary"),
    ("initial", "metricsInitial"),
    ("sent", "metricsSent"),
    ("reset", "metricsReset"),
    ("frame", "metricsFrame")
  ]

noticeRenames :: [(String, String)]
noticeRenames =
  [ ("init", "noticeInit"),
    ("pending", "noticePending"),
    ("adopted", "noticeAdopted"),
    ("adoptedAt", "noticeAdoptedAt"),
    ("tick", "noticeTick"),
    ("expireAt", "noticeExpireAt"),
    ("view", "noticeView"),
    ("appearance", "noticeAppearance"),
    ("styles", "noticeStyles")
  ]
