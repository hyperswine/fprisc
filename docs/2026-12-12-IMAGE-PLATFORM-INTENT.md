# An image sharing platform at image.cswine.cloud (12 December 2026)

Kind: intent, draft 1. This records the experience we want to explore. The
defaults, URLs, implementation ideas and order of work are open for discussion.

Build a small image sharing site in FP-RISC alongside
[video.cswine.cloud](https://video.cswine.cloud). Take the ease of sharing a
picture on early Imgur and give equal care to finding it again. The site
should be useful with a single uploader and worth browsing as the public
collection grows.

## 1. Three things to try

- **Share something now.** Paste a screenshot on the home page, check the
  preview and copy a link. A friend can open it on a phone without signing
  in. Adding a title, tags or an account can wait.
- **Browse without a particular destination.** Look through this week's
  popular images, switch to the newest electronics projects, open an album
  on page 4 and come back to the same thumbnail on page 4.
- **Find something months later.** Remember a compiler error but forget the
  filename and upload date. Search for a phrase visible in the screenshot.
  Open the match and send someone a link zoomed in on that line.

The first two should work well before we invest in automatic indexing or
social features.

## 2. Home page and browsing

Put search and upload in the header on every page. Give Explore, Albums,
Tags and the user's own library short routes from there. Open the home page
straight onto a gallery of public images. A visitor should see what is on
the site before scrolling.

Start with a regular grid, newest first, 24 items per page. Keep the sort
and page controls visible. Offer more choices as the catalogue grows.

| Control | Choices to consider |
|---|---|
| Sort | Newest, oldest, most viewed, most favourited, popular, random |
| Period | Today, past week, past month, past year, all time |
| Category | Photography, art, technology, screenshots, diagrams, other |
| Layout | Grid, masonry, detailed list |
| Thumbnail size | Small, medium, large |
| Items per page | 24, 48, 96, 192 |

Show a large thumbnail, title, uploader and date. An album gets a cover
and image count so a batch of 30 photos takes one space in the gallery.
Keep dimensions, views and favourites available without crowding the image.
Preserve the whole frame for diagrams and screenshots. A centre crop can
cut off the very text someone is looking for.

Use numbered pages with Previous, Next and a jump to page control. Put
the query, filters, ordering, page and page size in the URL. For example,

```text
/?sort=latest&page=3
/?sort=popular&period=week
/search?q=pcb&sort=views&page=2&per_page=48
/tag/electronics
/@jasen
```

Changing a filter returns to page 1. Back restores the previous scroll
position and keyboard focus. Break ties by a stable image ID. Carry a seed
through a random browse so Next doesn't reshuffle the earlier pages.
Consider a snapshot time for long browsing sessions as new posts arrive.

Keep "most viewed" a simple count. If we add "popular", explain what it
rewards and over what period. A low-volume site may do better with a
curated collection than a complicated ranking formula.

## 3. Upload and share

Accept clipboard paste, drag and drop, a file picker and the mobile camera.
Show progress per file and let the user retry a failed file without
repeating a whole batch. For multiple images, offer an ordered album with
a selectable cover and a single share link. Individual links remain useful.

Make **Copy link** the obvious action once the image is ready. Also offer
direct image, thumbnail, Markdown, HTML and BBCode with a copy button for
each. Show what the recipient will see, including a link preview in chat.

| Link | Intended use |
|---|---|
| `/i/7Kp3Mx` | Viewer with title, caption and sharing controls |
| `/f/7Kp3Mx.png` | Embedding the image in a page or README |
| `/t/7Kp3Mx` | Small thumbnail |
| `/a/8Jk2Pa` | Ordered album |
| `/i/7Kp3Mx/v/2` | A particular revision for a discussion or document |

These are illustrative public IDs. Unlisted sharing needs a long,
unguessable link. Keep the right to manage an upload separate from the
right to view it.

### Visibility and lifetime

| Choice | Who can view it | Where it appears |
|---|---|---|
| Public | Anyone | Public gallery, profile and search |
| Unlisted | Anyone with the link | Owner's library and shared link |
| Private | Owner, potentially named collaborators later | Authorised users' libraries |

Try unlisted as the default for a quick share. Make publishing to the
gallery deliberate. Expiry is a separate choice, perhaps an hour, a day,
a week or no expiry. Explain that revoking a link cannot recall copies
already downloaded.

Consider guest uploads with a separate private management link. Accounts
would give people a durable upload history, editing, albums and favourites.
Before opening guest uploads, settle quotas, expiry, reporting and removal.
A first deployment could restrict uploading to invited authors while
keeping public viewing open.

Strip location metadata from shared copies by default. Make original-file
downloads an explicit choice when they would reveal additional metadata.
Apply visibility to thumbnails, embeds, search snippets, OCR and album
covers too. Adding a private image to a public album should never silently
publish it.

## 4. Search

Start with titles, captions, tags, uploader and album names. Search within
the public catalogue, my uploads, an album or my favourites. Give ordinary
filters and typed queries the same meaning. Possible searches include

```text
555 blinker
tag:electronics tag:pcb
user:jasen type:png width:>=1920
after:2026-10-01 before:2026-12-01
text:"RecursionFault"
album:"Terra II" orientation:landscape
tag:robotics -tag:simulation
has:transparency
```

The image equivalent of a video transcript is text read from the pixels.
OCR could make screenshots, whiteboards, circuit diagrams and scanned notes
searchable even when the author gave them no title. Show why a result
matched, distinguish extracted text from the author's words and, where
available, highlight the matching region. Let an upload be shared while
indexing is still in progress.

Later experiments could include finding visually similar images from an
example, grouping near duplicates, filtering by dominant colour, and
searching by meaning with local embeddings. Try these against real queries
that keyword search missed.

## 5. Viewing and organising images

A basic viewer should fit the image to the window, offer actual pixels,
zoom around the pointer, support touch and keyboard navigation, and let
someone copy or download the image. Offer light, dark and checkerboard
backgrounds. Keep captions and alternative text available. Try J and K for
gallery navigation, arrow keys within albums and / to focus search.

A few tools could make the viewer particularly good for technical work.

- **Link to a detail.** Share `/i/7Kp3Mx/v/2?x=1200&y=840&zoom=4` to
  point at a trace or a line in a screenshot. Use coordinates in the
  oriented, full-resolution image and show an easy way back to the whole.
- **Inspect pixels.** Show dimensions, file size, coordinates and colour
  values. Offer nearest-neighbour zoom for pixel art.
- **Compare revisions.** Keep a stable page for the latest revision and
  permanent revision links. Try side-by-side views, synchronised zoom
  and a draggable before/after divider.
- **Discuss a region.** Anchor a comment to a rectangle on a particular
  revision so later edits don't move feedback onto an unrelated feature.

An **image** stands alone. An **album** tells a story in order. A
**collection** curates existing images and albums without copying files.
For example, a 555 blinker album could start with the schematic, then show
the routed PCB, assembly drawing, top and angled KiCad renders and a photo
of the finished board. An Electronics Projects collection could hold that
album alongside the switched RLC board. A contact sheet would let someone
share the whole sequence as one picture.

Cropping, rotating, resizing, arrows and labels are useful candidates for
quick edits. For redaction, publish a separate flattened copy. Check that
its thumbnails, OCR, metadata and revision history cannot reveal the
removed content.

## 6. Relationship to the video platform

Start by looking at the [video platform proposal](2026-12-01-VIDEO-PLATFORM-PROPOSAL.md),
[the std/live and std/ui design](2026-12-10-VIDEO-PLATFORM-ON-STD-LIVE.md)
and [fpr-video-platform](https://github.com/hyperswine/fpr-video-platform).
The video project already has a content-addressed object store and HTTP
origin. Its ideas for server-side processing and search are useful design
references. Each application should be able to ship independently.

One possible split for the image service follows.

| Part | Responsibility |
|---|---|
| FP-RISC application | Upload sessions, visibility, album order, gallery routes and viewer state |
| Object store | Immutable originals and derived files identified by content hash |
| Image record | Stable ID, owner, revisions, metadata and references to the stored files |
| Processing workers | Decode, orient, resize, remove metadata and optionally extract text |
| Search index | Rebuildable lookup over authorised records and extracted text |

Identical uploads can share bytes while retaining independent ownership,
captions and lifetimes. Resolve permissions before serving a file. A hash
alone should give no access to private content. Decide how to reclaim
unreferenced objects after expiry or deletion given the video store's
append-only design.

Try small thumbnails at 160 and 480 pixels, larger previews at 960 and
1920 pixels, and full resolution on demand. Avoid upscaling small images.
Measure the cost of eagerly producing each size. A gallery page should
fetch thumbnails even when a user has uploaded very large originals.

Start with PNG, JPEG and WebP. Consider animated GIF, AVIF and HEIC as
decoder support permits. Decide how to preserve animation and handle
phone orientation. Treat SVG separately, with a sanitised or rasterised
preview. Keep decoders in isolated workers with limits on input bytes,
decoded pixels, frame count, memory, processing time and output size.

A small upload API could serve the browser and a command-line client.
For example, PCB Planner could publish renders directly from a build.

```sh
csi upload blinker.png
csi upload *.png --album "PCB experiments"
csi upload --clipboard
csi search "555 blinker"
```

Print the resulting URL to standard output for scripts. Other early uses
include CoSCAD previews, Terra II screenshots, HDL waveforms, QOS desktop
captures and video posters. Extract common code once both platforms have
a concrete use for it.

## 7. A possible order of work

1. **Sharing.** Paste one image, copy its link, open it on a second device
   and remove it. Verify that the unlisted upload stays out of the gallery.
2. **Browsing.** Publish enough images to fill several pages. Exercise
   sorting, filtering, numbered pages and returning from the viewer.
3. **Organisation.** Add accounts, albums, tags, favourites and metadata
   search. Try the blinker and RLC examples end to end.
4. **Retrieval.** Find an untitled screenshot by its visible text. Test
   that changing visibility removes results and snippets promptly.
5. **Experiments.** Pick the next feature from actual use. Region links,
   comparison, command-line uploads and visual search are candidates.

Profiles, follows, comments and notifications can grow with the audience.
Voting, direct messages and a personalised feed can wait until there is a
clear reason to operate and moderate them.

## 8. Questions for a first proposal

- Should the first uploaders be invited authors, registered users or guests?
- What should a permanent link promise, and who pays for long-lived embeds?
- Are gallery entries individual images, albums, or a mix with one cover
  per upload batch?
- Which originals should be retained, for how long, and at what storage cost?
- Which jobs need to finish before a share link works? What does a recipient
  see if a preview is still being generated?
- How much of the viewer can we express with the current FP-RISC UI libraries?
  Which missing capabilities would also help the video platform?
