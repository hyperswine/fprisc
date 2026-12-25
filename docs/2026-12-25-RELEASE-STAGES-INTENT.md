# FP-RISC release stages

Intent for FP-RISC and Sol, 25 December 2026. Proposed for future builds,
with [0.24.0](2026-12-23-FPRISC-0.24.0-RELEASE.md) as a reference.
Existing tags and the [1.0 release criteria](2026-12-03-V1-RELEASE-CRITERIA.md)
keep their meanings.

## What the label promises

A stage tells someone choosing a build what was tested and what the maintainer
has committed to deliver. A build advances when the maintainer records a new
decision backed by evidence. Time spent in a stage, percentages complete and
tester hours alone never promote it.

| Stage | What the maintainer can say | What to record |
| --- | --- | --- |
| **Dev** | Anyone can build a commit from `main`. For a green snapshot we can vouch only for the checks that ran on that revision. | Pin the commit and link its CI results. Identify failures, skips and untested targets. |
| **Alpha** | I picked this green snapshot for people who want a named build to try without tracking `main`. | Tag the exact commit as alpha. Green CI and deliberate selection suffice. |
| **Beta** | I tested this build substantially beyond routine CI and can show the results. | Tag the commit as beta. Publish the extra workloads, environments, scale or duration, results and known failures. |
| **Pre-release** | I am committing to ship a specific release and working through its remaining risks. | Name the target release, freeze its intended scope, record stronger evidence than beta, and list blockers and exit criteria. This is the final preparation stage. There is no separate release candidate. |
| **Release** | The named artifacts meet the published release requirements for the stated targets. | Complete the release document and link the artifacts, checksums, installation results, compatibility notes and known limitations. Verify the documentation, website and package listings agree. |

Development numbers identify an iteration. In particular, `0.15-dev` and
`0.16-dev` can be mutually incompatible. Neither implies a SemVer upgrade
path. A tag makes a build identifiable. Compatibility comes from the
published contract for that version.

## Applying this to the toolchain

Keep three questions separate. Which compiler build did we install? Which
language rules does the package request? What evidence supports this build?
For example, a beta compiler could implement a released language version.
Under the proposed package rule, one language declaration covers every source
file in that package. Code needing another language version belongs in a
separate package or directory with its own declaration.

Use one release record per target version. Start with the selected commit and
CI links. Add the following evidence as it becomes available.

- **Beta.** Build representative downstream projects such as QOS and QRepo.
  Record revisions, targets, test counts and required source edits. Compare
  Sol and native results for shared examples and retain failing cases.
- **Pre-release.** Rehearse the intended distribution on each advertised
  host. Build the archives, install them in clean environments and repeat the
  downstream checks using those installed tools. Identify regressions that
  block publication and document migrations for intentional breaks.
- **Release.** Follow the applicable release checklist. Verify a first-time
  user can follow the website through the package manager or archive route,
  select the pinned compiler, build and run a program and run a Sol script
  without a sibling checkout. Check the [release notes](../RELEASE.md) against
  the shipped tools. Enumerate failure cases such as an unavailable pin,
  unsupported host or damaged archive. Test the diagnostic and recovery path
  for each, including whether the previous installation still works.

If the compiler or packaging changes after rehearsal, identify the new
artifacts and repeat the affected checks before signing off. A green source
build alone cannot establish that the distributed toolchain installs.

## Open decisions

Which downstream projects and host architectures are mandatory for each
release line? How should tags and the toolchain selector expose experimental
builds while keeping default installs predictable?
