# copyv

Version control for copy paste!

## Project Overview

`src/main.zig` contains all the code for this small executable. It finds all `copyv:` tags and updates the copied code from changes made to the source, even allowing merges.

A **slice** is the unit this tool operates on: the region of a file between a `copyv:` begin tag and its matching `end` tag, mirroring a region of the source file (or the whole source file, when the URL has no line numbers). A slice is a region of text, not a syntactic unit — it may hold part of a code block, exactly one, or many. Use "slice" for this concept throughout the code and docs; never "block" or "chunk". Where the Zig sense of a slice (`[]const u8`) needs a name, call it `bytes` or `text`.

## Build & Commands

* Build and run with: `zig build run -- .` (`copyv` with no paths prints usage)

Right now, use `zig build run -- .` and check the diff of changes in `examples` (except for minor changes like adding new `file_type_info_map` entries).

## Migration version

`migration_version` in `src/main.zig` identifies what `copyv --migrate` brings a repository's slices up to. So far that is the rules that decide how a slice is indented in its destination: style detection, the choice of destination style, and the reindenting itself, across `src/indent.zig` and `src/main.zig`. Bump it in the same change as any edit that could write an existing slice differently, whether its indentation or its tags. Nothing checks this for you, and a missed bump is silent: `copyv --migrate` is never asked for, so slices written by the old version are brought up to date one at a time, mixed into whichever update next changes them, and frozen slices never are.

After a bump, `copyv` refuses to run in a repository until `copyv --migrate <path>...` has brought its slices up to date. The version a repository is at is recorded in `.copyv-version` at its root, which is committed. A `copyv` older than that version refuses to run there at all. Do that for `examples` (`zig build run -- --migrate examples`) and include the resulting diff in the change.

## Code

Prefer self-documenting code to comments, but add detailed comments for anything that needs explanation.

Never leave trailing whitespace in lines of source code.

