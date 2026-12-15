# Only downloads are architecture independent. An explicit --cache remains
# self-contained. Serialize package updates and reads across both drivers.
packages home override =
  if override == "" then "{home}/.cache/fprisc-linux/packages"
  else "{override}/cabal/packages".
mount directory = "{directory}:/root/.cabal/packages".
locked steps = ["flock","/root/.cabal/packages/.build.lock","sh","-c",steps].
