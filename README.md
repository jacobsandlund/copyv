# copyv

Version control for copy paste! `copyv` will keep copy-pasted code up to date with a single command, even merging updates with your changes.

## Installation

The minimum Zig version is 0.17.0. If you use mise, run `mise install` after cloning to install the pinned toolchain.

```sh
git clone git@github.com:jacobsandlund/copyv.git # or use https
cd copyv
zig build --release=fast
cp zig-out/bin/copyv ~/.local/bin # or somewhere on your PATH
```

## Usage

Instead of copying code from GitHub, copy the URL for a file, then add a `copyv: <URL>` comment in your code. If you want only certain lines, that works too (click the first line number, then shift-click the final--for markdown files, first switch to the Code tab instead of the Preview).

For example, in your `~/.config/nvim/init.lua`, add:

```lua
-- copyv: https://github.com/nvim-telescope/telescope.nvim/blob/master/README.md?plain=1#L141-L145
```

Then run `copyv <file>` to copy the code.

> [!NOTE]
> If you actually want to try running this example, use this URL instead, since this is an example of running `copyv` in the past: <https://github.com/nvim-telescope/telescope.nvim/blob/63e279049652b514b7c3cbe5f6b248db53d77516/README.md?plain=1#L138-L142>

```console
$ copyv ~/.config/nvim/init.lua
```

Your file now contains:

```lua
-- copyv: https://github.com/nvim-telescope/telescope.nvim/blob/63e279049652b514b7c3cbe5f6b248db53d77516/README.md?plain=1#L157-L161 begin
local builtin = require('telescope.builtin')
vim.keymap.set('n', 'ff', builtin.find_files, {})
vim.keymap.set('n', 'fg', builtin.live_grep, {})
vim.keymap.set('n', 'fb', builtin.buffers, {})
vim.keymap.set('n', 'fh', builtin.help_tags, {})
-- copyv: end
```

The `begin`/`end` pair delimits a **slice**: a region of a file that `copyv`
keeps in sync with its source. A slice is whatever the URL selects — part of a
function, one whole function, several of them, or the entire file when the URL
carries no line numbers.

A URL that names a branch starts the slice at that branch's current commit.
Later updates follow the repository's default branch, whichever branch the
slice came from.

When Git matches the first selected line across revisions, copyv follows it.
New lines above that opening stay outside the slice. New lines between
selected lines are included, and so are new lines directly below the last
selected line. Whenever new lines touch either edge, copyv reports which
upstream lines it left out or took in, where the updated marker is, and the
`--rerange` that makes the other choice.

To resize a slice, leave its URL as written and pass the new, inclusive
upstream range and the destination file:

```sh
copyv --rerange 2401-2592 resources/tokens/json.hpp
```

Exactly one existing pinned range must overlap the requested lines. A shared
endpoint counts. If several upstream files use the same line numbers, add
the upstream filename or enough trailing path components to identify the slice:

```sh
copyv --rerange lexer.hpp:2401-2592 resources/tokens/json.hpp
copyv --rerange include/nlohmann/detail/input/lexer.hpp:2401-2592 resources/tokens/json.hpp
```

Zero matches or multiple matches leave the destination untouched, including
when two ranges in the same upstream file both overlap.

This edits one tracked or frozen slice at its current commit. It brings in
newly selected lines from the pin, carries local edits in the retained
portion, and adjusts their indentation if the opening moves to a different
depth. If shrinking would cut through local edits or remove an edited edge,
copyv leaves the file untouched so you can move or resolve those edits first.
Editing the URL by hand changes the base used to interpret your local edits.

When indentation matching is enabled, copyv converts a slice to the
destination's style only where the lines outside its slices clearly show one:
enough indented lines to tell tabs from spaces and, for spaces, a repeated
indent width. Otherwise each slice keeps its own source's style, including
later upstream reindents, rather than being converted to a guess. In both
cases the opening tag sets where the slice starts.

For a whole JSON object, the destination supplies the outer braces. Place
the `"$copyv"` property two spaces in to put root properties two spaces in.
A marker in column 1 puts root properties in column 1. To reposition an
existing copy, shift both markers and the body together, leaving the outer
braces in place. For an unedited body, you can instead move just the two
markers and run `copyv --reindent <file>` to reposition it at its current pin.

When detecting a space width, copyv counts increases in indentation between
lines. Widths of 2, 4, and 8, and the usual width for the file's type where
that is another (3 for Ada), can qualify with three increases and win
immediately at six. Other widths need 32 increases of the same size, since
repeated alignment under a long expression can look like nesting.

To choose a style explicitly, add e.g. `indent 4` (four spaces) or `indent tabs`
after the URL, or put it on a separate copyv directive to apply it to
subsequent slices.

Two more settings choose where the style comes from instead of naming it.
`indent theirs` always keeps the source's style. `indent ours` uses the file's
style and, where the file shows none, leaves the slice in whatever style it is
already in. That suits a codebase with a formatter: updates then follow what
the formatter did instead of undoing it.

`copyv --indent=<style>` applies a setting to the slices that run creates and
writes it on their tags, where `<style>` is `auto` (the default behavior),
`ours`, `theirs`, `tabs` or a number of spaces. A tag's own `indent` takes
precedence. `copyv --reindent=<style> .` does the same for slices that already
exist: it replaces whatever setting their tags carry and reindents them to
match, without moving any slice to a newer version. With no style,
`copyv --reindent .` keeps each tag's setting and reindents the slice to match
it, which brings an unedited body along after its tags are moved. Attach the
style with `=`: a separate word after `--reindent` is read as a path.

When an upgrade changes the stored format of slices at their current pins,
copyv asks you to run `copyv --migrate .` before updating again. That brings
existing slices, frozen
ones included, up to date. It works from the version each slice was copied
from and never moves a slice to a newer one, so the result can be committed on
its own. Add `--reindent=<style>` to choose how the slices are indented as
they are migrated. A successful migration records the upgrade for the repository,
so include all the paths and platforms you want migrated. A slice whose pinned
source cannot be fetched is left as it is and reported, and the migration is
not recorded: restore access to the source and rerun.

The record is `.copyv-version`, a file at the root of the repository. It stores
the major version of copyv that its slices were last migrated to. For example,
copyv 1.0.0 and 1.1.0 both use record `1`, so upgrading between them requires
no migration. Commit the file so every checkout uses the same record.
An older copyv refuses to run where the file names a newer version: upgrade it
rather than mix the two. The downloaded sources in `.copyv-cache/` are only a
cache, and belong in `.gitignore`.

Later, when the upstream config improves, run `copyv .` to update every tagged
slice under the current directory:

```console
$ copyv .
```

Directories are searched recursively, so `copyv .` is the usual way to update
everything. Run `copyv --help` (or `copyv` with no arguments) to see all
options.

Use `copyv --changed` to rewrite only slices whose source content changed. This
leaves a slice completely untouched when only its commit SHA or line numbers
changed. Use `copyv --changed-or-moved` to also rewrite slices whose source
moved to different line numbers, while still ignoring SHA-only changes. Options
may appear before or after paths; `--` ends option parsing, for the rare path
that starts with `-`.

Slices match the line endings of the file they live in: copyv detects whether
the destination file predominantly uses LF or CRLF and converts copied code to
that ending, so a CRLF source never introduces mixed line endings into an LF
file (or vice versa). Diffing and merging ignore line-ending differences.
Use `copyv --force-lf` or `copyv --force-crlf` to override the detection and
write every visited slice with that ending. These cannot be combined with
`--changed` or `--changed-or-moved`, since those modes leave unchanged slices
untouched and would skip rewriting stale line endings.

Use `copyv --pinned --force-lf red.reds` to convert just the line endings of
existing slices, including frozen slices and their tags. This works offline
and preserves indentation and local edits. `--pinned` alone leaves the file
as it is. Pending URL and `get` tags stay unexpanded even when the URL
names a commit SHA. Both `--migrate` and `--reindent` imply `--pinned`.

A frozen slice has `freeze` in place of `begin` on its opening tag, and a
regular update leaves it as it is. To freeze a slice that already exists,
change the `begin` on its tag to `freeze`, and change it back to resume
updates.

Use `copyv --freeze <path>...` to expand pending URLs into frozen slices.
A commit URL uses that exact commit and line range. A branch URL resolves to
the branch's current commit. Existing slices keep their contents and tags.
To mix frozen and tracked slices in one file, add the URLs you want frozen,
run `copyv --freeze`, then add the other URLs and run copyv normally.

For pending tags that say `gf` or `get freeze`, remove that command and run
`copyv --freeze`.

To track upstream without copying any code, add `sha-only` after the URL of a
file, a directory or a whole repository:

```zig
// copyv: https://github.com/ghostty-org/ghostty/tree/main/src/benchmark sha-only
```

This tag is a single line with no slice and no `end`. The first run replaces
the branch with its current commit, and a repository URL with no branch gets
the latest commit. After that, copyv moves the tag to the latest commit on the
default branch only when the file or directory has changed since the commit on
the tag. For a whole repository, any new commit counts. If the path no longer
exists upstream, copyv leaves the tag as it is and names the last commit that
changed the path, which is the one that deleted or moved it.

Use `sha-only freeze` to keep the tag at its commit. `copyv --freeze` pins
pending `sha-only` tags and adds `freeze` to them, while `--pinned`,
`--migrate` and `--reindent` leave all `sha-only` tags alone. The tag takes no
line numbers and no `indent` setting.

Use `copyv --force-sha <path>...` to move every `sha-only` tag under those
paths to the latest commit even when its file or directory has not changed,
for example to trigger a rebuild that reads the tag. A `sha-only freeze` tag
stays put, as does one whose path no longer exists upstream. Slices update as
they would without the option. It cannot be combined with `--pinned`,
`--freeze`, `--migrate`, `--reindent` or `--rerange`, which leave pinned tags
alone.

A branch or tag whose name contains `/`, such as `release/1.x`, is not
supported in a URL, for slices and `sha-only` tags alike: copyv reads only
`release` as the name. Use a commit URL instead.

In the Neovim example, a regular update merges in the latest changes, including [commit `286628d`](https://github.com/nvim-telescope/telescope.nvim/commit/286628d9f2056cc71d3f3871b5ca4f3209de0dbf) which adds a missing `<leader>`, and updates the SHA:

```diff
--- copyv: https://github.com/nvim-telescope/telescope.nvim/blob/63e279049652b514b7c3cbe5f6b248db53d77516/README.md?plain=1#L138-L142 begin
+-- copyv: https://github.com/nvim-telescope/telescope.nvim/blob/3a12a853ebf21ec1cce9a92290e3013f8ae75f02/README.md?plain=1#L145-L149 begin
 local builtin = require('telescope.builtin')
-vim.keymap.set('n', 'ff', builtin.find_files, {})
-vim.keymap.set('n', 'fg', builtin.live_grep, {})
-vim.keymap.set('n', 'fb', builtin.buffers, {})
-vim.keymap.set('n', 'fh', builtin.help_tags, {})
+vim.keymap.set('n', '<leader>ff', builtin.find_files, { desc = 'Telescope find files' })
+vim.keymap.set('n', '<leader>fg', builtin.live_grep, { desc = 'Telescope live grep' })
+vim.keymap.set('n', '<leader>fb', builtin.buffers, { desc = 'Telescope buffers' })
+vim.keymap.set('n', '<leader>fh', builtin.help_tags, { desc = 'Telescope help tags' })
 -- copyv: end
```

### GitHub's rate limit

GitHub allows 60 API requests an hour without a token, and slices and
`sha-only` tags share them. A run spends:

- one request for each repository's latest commit
- one for each branch named in a pending URL
- one or two for each `sha-only` path in a repository with new commits, and
  one more when that path has changed
- with `--force-sha`, instead one for each such path and one for each commit
  that the tags name

Copied files are downloaded without the API. When the limit runs out, copyv
says so once and leaves the remaining GitHub slices and tags as they are until
a later run. Set `GITHUB_TOKEN` to a GitHub token to raise the limit to 5000 an
hour.
