# ExtBase and application builds

Design intent · 19 December 2026

Make it possible to finish an ordinary application with a supported FP-RISC installation. A developer should be able to open a project and see the same modules, flags and diagnostics that the build sees. The package names, versions and interfaces below are sketches.

## Choose the profile by building applications

Treat ExtBase as a versioned selection of packages over Base. Test the selection together and expose stable imports such as `std/http` and `std/json`. Packages can retain independent maintainers and release cycles. Making a package available by default need not put it in every binary or grant access to a host service.

Start with a small set of complete applications. Try fetching JSON over HTTP, editing the results in a portable UI and exporting CSV. Record where developers need extra dependencies or glue. Repeat with a headless service and a local file utility. Use recurring gaps, target coverage and maintenance cost to decide what belongs. Keep specialised protocols installable separately. Treat broad coverage as a goal to measure.

Keep `std/mvu` responsible for model updates, commands and subscriptions. A portable view can return `UI.Box [UI.Text model.title]` from `std/ui`. A driver translates that tree and routes events back to the application. A native view can use the shell SDK directly. A target distribution may supply defaults for UI and `std/live`. Report which providers were selected and allow explicit selection.

## Give the build and editor one project description

Ship `fprpkg` separately. Each release should publish its supported FP-RISC versions. Combine package resolution and build planning because features can change dependencies, generated modules and compiler options together. Keep compilation in the compiler and allow target SDKs to retain their own build entry points.

```toml
[project]
profile = "extbase"

[deps]
guishell = ["1.1"]

[features]
preview = false

[metadata]
team = "desktop"
```

Here the application explicitly opts into native shell APIs. A portable application can omit that dependency. Reserve a place for user metadata so a misspelled compiler option can still be diagnosed.

1. Read the selected profile, target, SDK and feature overrides. Check tool compatibility.
2. Resolve packages and providers. Record exact versions and expose the effective options and their origins.
3. Describe generated sources and ordered build steps. Then execute the plan through the appropriate toolchain.

Support a manifest alone, a standalone `build.sol`, or both. In a mixed build, let Sol declare extra inputs and steps before resolution. Reject conflicting settings with both locations. A script that changes imports after resolution would invalidate the editor's view.

## Watch for drift

Give each supported profile a machine-readable identity and schema version. Let the LSP read the resolved roots, module aliases, generated paths, flags, target and compiler version without running arbitrary build actions on file open. A custom script can publish the same description. If it is stale or unavailable, identify the missing information and keep basic editing available.

Test by toggling a feature that adds an import. The CLI and editor should agree before and after the change. Also try an unsupported SDK and a missing generator. Both should produce actionable diagnostics without an editor restart.
