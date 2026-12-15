# Native build cache and garbage collection

The POSIX driver shares compiled dependencies across projects through the
user's XDG cache. In the December 15 local audit, unpacked package sources
totalled 452 KiB. The assembly and unit-object caches alone contained about
10.2 GiB of duplicate bytes, measured by comparing SHA-256 digests after
excluding shared inodes. The figures describe one development machine.

## Inspect and manage

```sh
fpr cache stats
fpr cache doctor
fpr cache gc --dry-run --max-mib=8192
```

Stats counts logical paths by class and total inode bytes, counting each
hard-linked file once. Physical allocation on compressed or copy-on-write
filesystems may differ. Doctor hashes the blob pool to catch corruption.
It does not reconstruct missing inputs or verify legacy files without a digest.

```sh
fpr cache compact
fpr cache gc --max-mib=8192
```

Compact links identical legacy assembly and object files without removing
lookup keys. It reads each eligible file and can take time on a large cache.
GC removes orphan blobs first, then least recently accessed inode groups
until the managed total meets the budget. A zero budget requests removal
of all eligible groups. Directories, unknown files, symlinks and groups
with external links are excluded. Package archives, runtime objects, Sol
state, project outputs and installed SDKs are outside the budget.

The explicit GC command defaults to 8192 MiB. Set `FPR_CACHE_MAX_MIB` to
override that default and opt in to automatic collection before native
builds and runs, at most once per hour under normal use. This is a soft
limit. A build can temporarily exceed it. Use `--max-mib=N` to override it
for one manual collection. Access times provide approximate LRU ordering.
The driver touches hits explicitly. Reading files during an audit can also
update access times.

Run maintenance with older toolchains idle. New drivers hold a shared
POSIX lock through linking or exec. Compaction and collection take the
exclusive lock. Older binaries and external tools cannot observe this
protocol. The cache requires a local filesystem supporting hard links and
advisory locks. Treat generated units as immutable. Never edit them in place.

## Reuse and invalidation

- The compiler fingerprints its executable contents with BLAKE3 and memoizes
  that digest against filesystem identity, size, modification and change
  times. Reinstalling identical bytes preserves the fingerprint.
- Each unit keeps contracts for definitions, references and checked entries.
  Its lowered program, call arities, layouts, target and flag identities
  still participate. The root is compiled and checked independently.
- Assembly keys in `build/units` and objects in `unit-obj` link to
  `blobs/<BLAKE3-256>`. The object lookup key uses the assembly digest
  under the target, compiler and assembler flag directory. Distinct
  configuration keys can therefore share identical bytes. Executables
  in `run` participate in eviction without entering the blob pool.
- Direct compiler output under an arbitrary project directory stays local.

## Other build trees

From an older FP-RISC checkout, `fpr cache compact --test-helpers` shares
identical, same-mode `build/test-helpers/frames/<64 hex digits>/emit`
executables within that tree. This is an explicit operation independent
of normal GC. The retired helper generator is absent from the current tree.

The Linux archive and fprmeta builders mount the common Hackage downloads
from `~/.cache/fprisc-linux/packages`. A Linux flock serializes builders
using that mount. Build trees and compiled Cabal stores remain architecture
specific. Explicit `--cache` directories keep their own downloads. Existing
per-architecture downloads are left intact. The first shared build may need
to fetch an index.

## Verification

```sh
make unit-tests UNIT=ArtifactCache
./fpr sol tests/sol-checks/artifact-cache.sol
```

A local macOS test copied the first 128 sorted assembly files and 128
objects to a disposable cache. Compaction preserved all 256 lookup paths,
produced 65 blobs and reduced unique inode bytes from 175,200,808 to
28,871,522. This ordered sample overrepresents similar files. It does
not predict whole-cache savings.
