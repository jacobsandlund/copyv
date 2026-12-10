# copyv

Version control for copy paste!

## Project Overview

`src/main.zig` contains all the code for this small executable. It finds all `copyv:` tags and updates the copied code from changes made to the source, even allowing merges.

A **slice** is the unit this tool operates on: the region of a file between a `copyv:` begin tag and its matching `end` tag, mirroring a region of the source file (or the whole source file, when the URL has no line numbers). A slice is a region of text, not a syntactic unit — it may hold part of a code block, exactly one, or many. Use "slice" for this concept throughout the code and docs; never "block" or "chunk". Where the Zig sense of a slice (`[]const u8`) needs a name, call it `bytes` or `text`.

A `sha-only` tag tracks the commit of a file, directory or repository. It is a single line and opens no slice, even as `sha-only freeze`. Use `Action.opensSlice` to decide whether a tag has a body and an `end` tag.

## Build & Commands

* Build and run with: `zig build run -- .` (`copyv` with no paths prints usage)

Right now, use `zig build run -- .` and check the diff of changes in `examples` (except for minor changes like adding new `file_type_info_map` entries).

`examples/freeze_pending.zig` exercises `--freeze`. Run `zig build run -- --freeze examples/freeze_pending.zig` before the full run, which would otherwise expand it as a tracked slice.

## Package version and migrations

`copyv --version` prints the package version from `build.zig.zon`. Choose the bump as follows.

- **Major** (e.g. `1.2.3` → `2.0.0`) when existing slices need a migration at their current pins. Hold the source revision, selected range, destination settings, and local edits fixed. If the new rules require a different stored tag or body, bump the major and make `--migrate` perform that conversion in the same change. An indentation fix can qualify because the next refresh could otherwise mix a formatting change with upstream edits, and frozen slices would keep the old format.
- **Minor** (e.g. `1.2.3` → `1.3.0`) for a backward-compatible feature that needs no pinned migration, such as `--rerange` for explicitly resizing a slice.
- **Patch** (e.g. `1.2.3` → `1.2.4`) for a backward-compatible fix that needs no pinned migration. For example, correcting how a range follows its opening line across two upstream revisions changes future refreshes. A previously selected range remains a valid selection at its recorded pin.

`migration_version` in `src/main.zig` is the package's major version. Each repository records the major version its slices use in the committed `.copyv-version` at its root. After a major bump, run `zig build run -- --migrate examples` and include the resulting diff in the same change. A missed major bump leaves frozen slices on the old rules and updates other slices piecemeal as their sources change.

By default, copyv requires `copyv --migrate <path>...` before updating a repository with an older record. A copyv whose major version is older than the record refuses to run there.

## Code

Prefer self-documenting code to comments, but add detailed comments for anything that needs explanation.

Never leave trailing whitespace in lines of source code.

