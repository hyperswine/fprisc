# FP-RISC and Sol brand assets

The symbol is for small surfaces; the wordmark is for labeling; the full art
is for headers and artwork with room. Keep the project names **FP-RISC** and
**Sol** in ordinary text. The lettering inside the artwork is a design
choice, not a change to project names, commands, or file extensions.

## Full artwork

| FP-RISC · T3 | Sol · O1A (wide) | Sol · O1B (compact) |
| --- | --- | --- |
| <img src="fprisc-t3.svg" width="104" alt="FP-RISC in an upright wireframe"> | <img src="sol-o1a.svg" width="188" alt="SOL inside the wider two-star orbit"> | <img src="sol-o1b.svg" width="160" alt="SOL inside the compact two-star orbit"> |

Use [T3](fprisc-t3.svg) for the FP-RISC README and other project headers.
Use [O1A](sol-o1a.svg) where there is room for the longer Sol orbit and
[O1B](sol-o1b.svg) where width is limited. Preserve the proportions.

## Wordmarks and symbols

| Use | FP-RISC | Sol |
| --- | --- | --- |
| Docs or release-notes masthead | [Angular wordmark and cobalt triangle](fprisc-wordmark.svg) | [Rounded uppercase wordmark](sol-wordmark.svg) |
| Favicon, file icon, extension tile | [Nested frame](fprisc-symbol.svg) | [Compact two-star orbit](sol-symbol.svg) |

Use the symbols without lettering at 16–20 px. If a header already places
the nested frame beside “FP RISC”, don't add a second sign in the form of a
triangle. Keep terminal help and command output as plain text.

The SVGs have transparent backgrounds and follow the reader's system light
or dark preference when embedded as images. For an interface with a manual
theme choice, set the paths' foreground color to match that theme instead.
The letterforms are paths so they don't depend on a font being installed.

## Link previews

Both PNGs are 1280 × 640, have opaque backgrounds, and can be used on surfaces
that crop previews to a wide frame:

- [FP-RISC social preview](fprisc-social.png)
- [Sol social preview](sol-social.png)

GitHub's repository social preview is a separate settings upload; the PNGs
are available here without changing that setting. A README image does not
set the social preview. There is no separate docs-site build in this tree;
the symbol SVGs are available for favicons when a site consumes these assets.
