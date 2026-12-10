const std = @import("std");
const repeat = @import("testing.zig").repeat;
const indent_module = @import("indent.zig");
const v0_indent = @import("legacy/v0_indent.zig");
const eol_module = @import("eol.zig");
const builtin = @import("builtin");

const Eol = eol_module.Eol;

const Action = enum {
    track,
    get,
    check_freeze,
    sha_only,
    frozen_sha_only,

    /// Whether the tag opens a slice, whose body runs through an `end` tag.
    /// The other tags are a single line.
    fn opensSlice(action: Action) bool {
        return switch (action) {
            .track, .check_freeze => true,
            .get, .sha_only, .frozen_sha_only => false,
        };
    }
};

const Platform = enum {
    github,
    gitlab,
    codeberg,

    fn parse(host: []const u8) !Platform {
        if (std.mem.eql(u8, host, "github.com")) return .github;
        if (std.mem.eql(u8, host, "gitlab.com")) return .gitlab;
        if (std.mem.eql(u8, host, "codeberg.org")) return .codeberg;
        return error.UnknownPlatform;
    }
};

const DebugIndent = indent_module.DebugIndent;

const UpdateMode = enum {
    all,
    changed,
    changed_or_moved,
};

fn shouldUpdate(
    mode: UpdateMode,
    action: Action,
    content_changed: bool,
    lines_changed: bool,
) bool {
    if (action != .track) return true;
    return switch (mode) {
        .all => true,
        .changed => content_changed,
        .changed_or_moved => content_changed or lines_changed,
    };
}

test "selective update modes" {
    try std.testing.expect(shouldUpdate(.all, .track, false, false));
    try std.testing.expect(!shouldUpdate(.changed, .track, false, true));
    try std.testing.expect(shouldUpdate(.changed, .track, true, false));
    try std.testing.expect(shouldUpdate(.changed_or_moved, .track, false, true));
    try std.testing.expect(!shouldUpdate(.changed_or_moved, .track, false, false));
    try std.testing.expect(shouldUpdate(.changed, .get, false, false));
}

const PlatformFilter = packed struct {
    github: bool = true,
    gitlab: bool = true,
    codeberg: bool = true,

    const blacklist_default = PlatformFilter{};
    const whitelist_default = PlatformFilter{ .github = false, .gitlab = false, .codeberg = false };

    fn isEnabled(self: PlatformFilter, platform: Platform) bool {
        return switch (platform) {
            inline else => |tag| {
                return @field(self, @tagName(tag));
            },
        };
    }

    fn setPlatform(self: *PlatformFilter, platform: Platform, enabled: bool) void {
        switch (platform) {
            inline else => |tag| {
                @field(self, @tagName(tag)) = enabled;
            },
        }
    }
};

const GlobalContext = struct {
    arena: *std.heap.ArenaAllocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    cache_dir: std.Io.Dir,
    sha_cache: *ShaCache,
    hosts: *Hosts,
    platform_filter: PlatformFilter,
    debug_indent: DebugIndent = .off,
    verbose: bool = false,
    use_gitignore: bool,
    update_mode: UpdateMode,
    /// Keep every existing slice at the commit its tag names and expand no
    /// pending tag, so that a run changes only what its other options ask
    /// for. `migrate` and `reindent` imply it.
    pinned: bool = false,
    rerange: ?Rerange = null,
    /// Expand pending tags as frozen slices, each at the revision its URL
    /// names, and leave existing slices alone.
    freeze: bool = false,
    force_eol: ?Eol = null,
    /// Move pinned `sha-only` tags to the head commit even when no commit has
    /// touched what they name.
    force_sha: bool = false,
    /// Bring existing slices up to date with the current version of copyv and
    /// do nothing else: no slice is moved to a newer version. Unlike a
    /// reindent, which works on existing slices in the same way, it also
    /// recognizes bodies written by historical versions of copyv.
    migrate: bool = false,
    /// Reindent every existing slice visited at its pinned revision, to its
    /// tag's setting or to one given in its place.
    reindent: ?Reindent = null,
    /// The indent setting for slices created in this run whose tags do not
    /// state one.
    new_slice_indent: ?IndentSetting = null,
    /// Counts the slices a migration had to leave as they were because their
    /// pinned source could not be fetched.
    unmigrated: *usize,
};

const ShaQuery = enum {
    /// The commit that `ref` names.
    commit,
    /// The last commit, up to `ref`, that changed `path`.
    last_change,
    /// `ref` itself, once the host confirms that it has something at `path`.
    path_exists,
};

const ShaCacheKey = struct {
    query: ShaQuery = .commit,
    platform: Platform,
    repo: []const u8,
    ref: []const u8,
    /// Unused by a `commit` query.
    path: []const u8 = "",
    /// Set only for a `path_exists` query to GitLab, whose API has separate
    /// endpoints for files and directories.
    is_gitlab_file: bool = false,
};
/// A null answer means the host has no such repository, commit or path.
const ShaCache = std.HashMap(ShaCacheKey, ?[]const u8, struct {
    pub fn hash(self: @This(), key: ShaCacheKey) u64 {
        _ = self;
        var hasher = std.hash.Wyhash.init(718259503);
        std.hash.autoHashStrat(&hasher, key, .Deep);
        const result = hasher.final();
        return result;
    }

    pub fn eql(self: @This(), a: ShaCacheKey, b: ShaCacheKey) bool {
        _ = self;
        return a.query == b.query and
            a.platform == b.platform and
            std.mem.eql(u8, a.repo, b.repo) and
            std.mem.eql(u8, a.ref, b.ref) and
            std.mem.eql(u8, a.path, b.path) and
            a.is_gitlab_file == b.is_gitlab_file;
    }
}, std.hash_map.default_max_load_percentage);

const Comment = union(enum) {
    json: Json,
    line: []const u8,
    paired: struct {
        begin: []const u8,
        end: []const u8,
    },

    const Json = enum {
        open,
        bare_open,
        close,
        comma_close,
    };
};

const FileTypeIndentDefault = indent_module.FileTypeIndentDefault;
const FileTypeIndent = union(enum) {
    default: FileTypeIndentDefault,
    off,
};

const FileTypeInfo = struct {
    comments: []const Comment,
    indent: FileTypeIndent,

    const json = &[_]Comment{
        .{ .json = .open },
        .{ .json = .bare_open },
        .{ .json = .close },
        .{ .json = .comma_close },
    };
};

const Match = struct {
    prefix: []const u8,
    indent: []const u8,
    comment: Comment,
};

const Indent = indent_module.Indent;
const IndentSetting = indent_module.Setting;

const FileSettings = struct {
    current_indent: Indent = .{},
    base_indent: Indent = .{},
    new_indent: Indent = .{},
};

const FileContext = struct {
    dir: std.Io.Dir = .cwd(),
    name: []const u8,
    type_info: FileTypeInfo,
    outside_indent: Indent = .{},
    rerange_line: ?usize = null,
    line_number: usize,
    settings: FileSettings,
    debug_indent: DebugIndent,
    eol: Eol,
};

const text_file_type_info = FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .off };

const file_type_info_map = std.StaticStringMap(FileTypeInfo).initComptime(.{
    .{ ".4th", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "\\" }, .{ .paired = .{ .begin = "(", .end = ")" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".R", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".adb", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "--" }}, .indent = .{ .default = .{ .width = 3, .char = ' ' } } } },
    .{ ".adoc", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .line = "////" } }, .indent = .off } },
    .{ ".ads", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "--" }}, .indent = .{ .default = .{ .width = 3, .char = ' ' } } } },
    .{ ".am", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".asm", FileTypeInfo{ .comments = &[_]Comment{.{ .line = ";" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".awk", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".bash", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".bas", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "'" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".bat", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "REM" }, .{ .line = "::" } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".bib", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "%" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".bqn", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".bzl", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".c", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .paired = .{ .begin = "/**", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".cc", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .paired = .{ .begin = "/**", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".cfg", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "#" }, .{ .line = ";" } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".cjs", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".clj", FileTypeInfo{ .comments = &[_]Comment{.{ .line = ";" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".cljc", FileTypeInfo{ .comments = &[_]Comment{.{ .line = ";" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".cljs", FileTypeInfo{ .comments = &[_]Comment{.{ .line = ";" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".cls", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "'" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".cmake", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".cmd", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "REM" }, .{ .line = "::" } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".conf", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "#" }, .{ .line = ";" } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".containerfile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".cpp", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .paired = .{ .begin = "/**", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".cs", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .line = "///" }, .{ .paired = .{ .begin = "/**", .end = "*/" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".csh", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".cshtml", FileTypeInfo{ .comments = &[_]Comment{ .{ .paired = .{ .begin = "<!--", .end = "-->" } }, .{ .paired = .{ .begin = "@*", .end = "*@" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".css", FileTypeInfo{ .comments = &[_]Comment{.{ .paired = .{ .begin = "/*", .end = "*/" } }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".cxx", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .paired = .{ .begin = "/**", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".dart", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .line = "///" } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".dat", text_file_type_info },
    .{ ".def", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .paired = .{ .begin = "/**", .end = "*/" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".dockerfile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".editorconfig", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = ";" }, .{ .line = "#" } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".edn", FileTypeInfo{ .comments = &[_]Comment{.{ .line = ";" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".ejs", FileTypeInfo{ .comments = &[_]Comment{.{ .paired = .{ .begin = "<%#", .end = "%>" } }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".el", FileTypeInfo{ .comments = &[_]Comment{.{ .line = ";" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".elm", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "--" }, .{ .paired = .{ .begin = "{-", .end = "-}" } }, .{ .paired = .{ .begin = "{-|", .end = "-}" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".env", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".erl", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "%" }, .{ .line = "%%" } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".ex", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".exs", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".factor", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "!" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".fish", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".forth", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "\\" }, .{ .paired = .{ .begin = "(", .end = ")" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".frag", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".frm", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "'" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".fs", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "(*", .end = "*)" } }, .{ .paired = .{ .begin = "(**", .end = "*)" } }, .{ .line = "///" } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".fsl", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".fsx", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "(*", .end = "*)" } }, .{ .paired = .{ .begin = "(**", .end = "*)" } }, .{ .line = "///" } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".fsy", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".fth", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "\\" }, .{ .paired = .{ .begin = "(", .end = ")" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".g4", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".glsl", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".go", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 8, .char = '\t' } } } },
    .{ ".gql", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".gradle", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".graphql", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".groovy", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".h", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .paired = .{ .begin = "/**", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".handlebars", FileTypeInfo{ .comments = &[_]Comment{ .{ .paired = .{ .begin = "{{!--", .end = "--}}" } }, .{ .paired = .{ .begin = "{{!", .end = "}}" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".hbs", FileTypeInfo{ .comments = &[_]Comment{ .{ .paired = .{ .begin = "{{!--", .end = "--}}" } }, .{ .paired = .{ .begin = "{{!", .end = "}}" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".hcl", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .line = "#" } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".hh", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .paired = .{ .begin = "/**", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".hpp", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .paired = .{ .begin = "/**", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".hxx", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .paired = .{ .begin = "/**", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".hrl", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "%" }, .{ .line = "%%" } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".hs", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "--" }, .{ .paired = .{ .begin = "{-", .end = "-}" } }, .{ .paired = .{ .begin = "{-|", .end = "-}" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".idr", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "--" }, .{ .paired = .{ .begin = "{-", .end = "-}" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".htm", FileTypeInfo{ .comments = &[_]Comment{.{ .paired = .{ .begin = "<!--", .end = "-->" } }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".html", FileTypeInfo{ .comments = &[_]Comment{.{ .paired = .{ .begin = "<!--", .end = "-->" } }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".http", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".ini", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = ";" }, .{ .line = "#" } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".j2", FileTypeInfo{ .comments = &[_]Comment{.{ .paired = .{ .begin = "{#", .end = "#}" } }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".java", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .paired = .{ .begin = "/**", .end = "*/" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".jenkinsfile", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".jinja", FileTypeInfo{ .comments = &[_]Comment{.{ .paired = .{ .begin = "{#", .end = "#}" } }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".jl", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "#" }, .{ .paired = .{ .begin = "#=", .end = "=#" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".js", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".json", FileTypeInfo{ .comments = FileTypeInfo.json, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".json5", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".jsonc", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".jsx", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".ksh", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".kt", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .paired = .{ .begin = "/**", .end = "*/" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".l", FileTypeInfo{ .comments = &[_]Comment{.{ .paired = .{ .begin = "/*", .end = "*/" } }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".kts", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .paired = .{ .begin = "/**", .end = "*/" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".latex", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "%" }}, .indent = .off } },
    .{ ".lean", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "--" }, .{ .paired = .{ .begin = "/-", .end = "-/" } }, .{ .paired = .{ .begin = "/--", .end = "-/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".less", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".liquid", FileTypeInfo{ .comments = &[_]Comment{.{ .paired = .{ .begin = "{% comment %}", .end = "{% endcomment %}" } }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".lisp", FileTypeInfo{ .comments = &[_]Comment{.{ .line = ";" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".lua", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "--" }, .{ .paired = .{ .begin = "--[[", .end = "]]" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".mak", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 8, .char = '\t' } } } },
    .{ ".make", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 8, .char = '\t' } } } },
    .{ ".markdown", FileTypeInfo{ .comments = &[_]Comment{.{ .paired = .{ .begin = "<!--", .end = "-->" } }}, .indent = .off } },
    .{ ".md", FileTypeInfo{ .comments = &[_]Comment{.{ .paired = .{ .begin = "<!--", .end = "-->" } }}, .indent = .off } },
    .{ ".mjs", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".mk", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 8, .char = '\t' } } } },
    .{ ".ml", FileTypeInfo{ .comments = &[_]Comment{ .{ .paired = .{ .begin = "(*", .end = "*)" } }, .{ .paired = .{ .begin = "(**", .end = "*)" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".mli", FileTypeInfo{ .comments = &[_]Comment{ .{ .paired = .{ .begin = "(*", .end = "*)" } }, .{ .paired = .{ .begin = "(**", .end = "*)" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".mustache", FileTypeInfo{ .comments = &[_]Comment{.{ .paired = .{ .begin = "{{!", .end = "}}" } }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".nginx", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".nim", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "#" }, .{ .line = "##" }, .{ .paired = .{ .begin = "#[", .end = "]#" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".nix", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "#" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".nqp", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".nu", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".p6", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "#" }, .{ .paired = .{ .begin = "#`(", .end = ")" } }, .{ .paired = .{ .begin = "#`[", .end = "]" } }, .{ .paired = .{ .begin = "#`{", .end = "}" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".php", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .line = "#" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .paired = .{ .begin = "/**", .end = "*/" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".pl", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".pm", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".pm6", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "#" }, .{ .paired = .{ .begin = "#`(", .end = ")" } }, .{ .paired = .{ .begin = "#`[", .end = "]" } }, .{ .paired = .{ .begin = "#`{", .end = "}" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".po", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .off } },
    .{ ".pot", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .off } },
    .{ ".prettierrc", FileTypeInfo{ .comments = FileTypeInfo.json, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".properties", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "#" }, .{ .line = "!" } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".proto", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".proto3", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".ps1", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "#" }, .{ .paired = .{ .begin = "<#", .end = "#>" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".psm1", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "#" }, .{ .paired = .{ .begin = "<#", .end = "#>" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".psql", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "--" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".purs", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "--" }, .{ .paired = .{ .begin = "{-", .end = "-}" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".py", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".r", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".rake", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".raku", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "#" }, .{ .paired = .{ .begin = "#`(", .end = ")" } }, .{ .paired = .{ .begin = "#`[", .end = "]" } }, .{ .paired = .{ .begin = "#`{", .end = "}" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".rakumod", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "#" }, .{ .paired = .{ .begin = "#`(", .end = ")" } }, .{ .paired = .{ .begin = "#`[", .end = "]" } }, .{ .paired = .{ .begin = "#`{", .end = "}" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".rakutest", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "#" }, .{ .paired = .{ .begin = "#`(", .end = ")" } }, .{ .paired = .{ .begin = "#`[", .end = "]" } }, .{ .paired = .{ .begin = "#`{", .end = "}" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".rb", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".red", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = ";" }, .{ .line = ";;" }, .{ .line = ";--" }, .{ .paired = .{ .begin = "comment {", .end = "}" } } }, .indent = .{ .default = .{ .width = 4, .char = '\t' } } } },
    .{ ".reds", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = ";" }, .{ .line = ";;" }, .{ .line = ";--" }, .{ .paired = .{ .begin = "comment {", .end = "}" } } }, .indent = .{ .default = .{ .width = 4, .char = '\t' } } } },
    .{ ".rkt", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = ";" }, .{ .paired = .{ .begin = "#|", .end = "|#" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".rs", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .line = "///" }, .{ .line = "//!" }, .{ .paired = .{ .begin = "/**", .end = "*/" } }, .{ .paired = .{ .begin = "/*!", .end = "*/" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".rst", FileTypeInfo{ .comments = &[_]Comment{.{ .line = ".." }}, .indent = .off } },
    .{ ".s", FileTypeInfo{ .comments = &[_]Comment{.{ .line = ";" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".sass", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".scala", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .paired = .{ .begin = "/**", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".scm", FileTypeInfo{ .comments = &[_]Comment{.{ .line = ";" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".scss", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".sed", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".service", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "#" }, .{ .line = ";" } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".sh", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".smk", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".sql", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "--" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".st", FileTypeInfo{ .comments = &[_]Comment{.{ .paired = .{ .begin = "\"", .end = "\"" } }}, .indent = .{ .default = .{ .width = 4, .char = '\t' } } } },
    .{ ".styl", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".sv", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".svelte", FileTypeInfo{ .comments = &[_]Comment{ .{ .paired = .{ .begin = "<!--", .end = "-->" } }, .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".svg", FileTypeInfo{ .comments = &[_]Comment{.{ .paired = .{ .begin = "<!--", .end = "-->" } }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".swift", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .line = "///" }, .{ .paired = .{ .begin = "/**", .end = "*/" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".tcsh", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".tex", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "%" }}, .indent = .off } },
    .{ ".td", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .paired = .{ .begin = "/**", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".tf", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .line = "#" } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".tfvars", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .line = "#" } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".thrift", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .line = "#" } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".toml", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".ts", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".tsx", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".twig", FileTypeInfo{ .comments = &[_]Comment{.{ .paired = .{ .begin = "{#", .end = "#}" } }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".txt", text_file_type_info },
    .{ ".v", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".vb", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "'" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".vba", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "'" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".vbhtml", FileTypeInfo{ .comments = &[_]Comment{ .{ .paired = .{ .begin = "<!--", .end = "-->" } }, .{ .paired = .{ .begin = "@*", .end = "*@" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".vbs", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "'" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".vert", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".vhd", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "--" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".vhdl", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "--" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".vue", FileTypeInfo{ .comments = &[_]Comment{ .{ .paired = .{ .begin = "<!--", .end = "-->" } }, .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".wgsl", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "//" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".x", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "--" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".xaml", FileTypeInfo{ .comments = &[_]Comment{.{ .paired = .{ .begin = "<!--", .end = "-->" } }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".xhtml", FileTypeInfo{ .comments = &[_]Comment{.{ .paired = .{ .begin = "<!--", .end = "-->" } }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".xml", FileTypeInfo{ .comments = &[_]Comment{.{ .paired = .{ .begin = "<!--", .end = "-->" } }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".y", FileTypeInfo{ .comments = &[_]Comment{ .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .line = "//" } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".yy", FileTypeInfo{ .comments = &[_]Comment{ .{ .paired = .{ .begin = "/*", .end = "*/" } }, .{ .line = "//" } }, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".yaml", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".yml", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ ".yrl", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "%" }, .{ .line = "%%" } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".zig", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .line = "///" }, .{ .line = "//!" } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ ".zsh", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ "AUTHORS", text_file_type_info },
    .{ "BSDmakefile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 8, .char = '\t' } } } },
    .{ "BUILD", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ "CHANGELOG", text_file_type_info },
    .{ "CHANGES", text_file_type_info },
    .{ "CONTRIBUTING", text_file_type_info },
    .{ "CONTRIBUTORS", text_file_type_info },
    .{ "COPYRIGHT", text_file_type_info },
    .{ "Capfile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ "Containerfile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ "Dockerfile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ "Doxyfile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ "GNUMakefile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 8, .char = '\t' } } } },
    .{ "GNUmakefile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 8, .char = '\t' } } } },
    .{ "Gemfile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ "Guardfile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ "HISTORY", text_file_type_info },
    .{ "Jenkinsfile", FileTypeInfo{ .comments = &[_]Comment{ .{ .line = "//" }, .{ .paired = .{ .begin = "/*", .end = "*/" } } }, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ "Justfile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ "LICENCE", text_file_type_info },
    .{ "Makefile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 8, .char = '\t' } } } },
    .{ "NOTICE", text_file_type_info },
    .{ "Podfile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ "Procfile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ "README", text_file_type_info },
    .{ "Rakefile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ "SConscript", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ "SConstruct", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ "SECURITY", text_file_type_info },
    .{ "Snakefile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ "TODO", text_file_type_info },
    .{ "Tiltfile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ "Vagrantfile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ "WORKSPACE", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 4, .char = ' ' } } } },
    .{ "justfile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 2, .char = ' ' } } } },
    .{ "makefile", FileTypeInfo{ .comments = &[_]Comment{.{ .line = "#" }}, .indent = .{ .default = .{ .width = 8, .char = '\t' } } } },
});

const TraversalEntry = struct {
    name: []const u8,
    kind: std.Io.File.Kind,
};

fn recursivelyUpdate(
    ctx: GlobalContext,
    parent_dir: std.Io.Dir,
    name: []const u8,
    kind: std.Io.File.Kind,
) !void {
    if (kind == .directory) {
        if (name.len > 1 and name[0] == '.') return;

        var dir = try parent_dir.openDir(ctx.io, name, .{ .iterate = true });
        defer dir.close(ctx.io);
        const allocator = std.heap.smp_allocator;
        var entries: std.ArrayList(TraversalEntry) = .empty;
        defer {
            for (entries.items) |entry| allocator.free(entry.name);
            entries.deinit(allocator);
        }
        var it = dir.iterate();
        while (try it.next(ctx.io)) |entry| {
            try entries.append(allocator, .{
                .name = try allocator.dupe(u8, entry.name),
                .kind = entry.kind,
            });
        }

        var ignored = try gitIgnoredEntries(ctx, allocator, dir, entries.items);
        defer ignored.deinit();
        for (entries.items) |entry| {
            if (!ignored.contains(entry.name)) {
                try recursivelyUpdate(ctx, dir, entry.name, entry.kind);
            }
        }
    } else if (kind == .file) {
        try updateFile(ctx, parent_dir, name);
    }
}

fn gitIgnoredEntries(
    ctx: GlobalContext,
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    entries: []const TraversalEntry,
) !std.StringHashMap(void) {
    var ignored = std.StringHashMap(void).init(allocator);
    errdefer ignored.deinit();
    if (!ctx.use_gitignore or entries.len == 0) return ignored;

    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    for (entries) |entry| {
        try input.appendSlice(allocator, entry.name);
        try input.append(allocator, 0);
    }

    var child = try std.process.spawn(ctx.io, .{
        .cwd = .{ .dir = dir },
        .argv = &.{ "git", "check-ignore", "--stdin", "-z" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(ctx.io);

    var stdout_task = try ctx.io.concurrent(readStreamAlloc, .{ allocator, ctx.io, child.stdout.? });
    defer if (stdout_task.cancel(ctx.io)) |bytes| allocator.free(bytes) else |_| {};
    var stderr_task = try ctx.io.concurrent(readStreamAlloc, .{ allocator, ctx.io, child.stderr.? });
    defer if (stderr_task.cancel(ctx.io)) |bytes| allocator.free(bytes) else |_| {};

    try child.stdin.?.writeStreamingAll(ctx.io, input.items);
    child.stdin.?.close(ctx.io);
    child.stdin = null;

    const stdout = try stdout_task.await(ctx.io);
    _ = try stderr_task.await(ctx.io);
    switch (try child.wait(ctx.io)) {
        .exited => |code| if (code > 1) return error.GitCheckIgnoreFailed,
        else => return error.GitCheckIgnoreFailed,
    }

    var names = std.mem.splitScalar(u8, stdout, 0);
    while (names.next()) |ignored_name| {
        for (entries) |entry| {
            if (std.mem.eql(u8, entry.name, ignored_name)) {
                try ignored.put(entry.name, {});
                break;
            }
        }
    }
    return ignored;
}

fn readStreamAlloc(allocator: std.mem.Allocator, io: std.Io, file: std.Io.File) ![]u8 {
    var file_reader: std.Io.File.Reader = .initStreaming(file, io, &.{});
    return file_reader.interface.allocRemaining(allocator, .unlimited) catch |err| switch (err) {
        error.ReadFailed => return file_reader.err.?,
        else => |e| return e,
    };
}

fn updateFile(
    ctx: GlobalContext,
    dir: std.Io.Dir,
    file_name: []const u8,
) !void {
    if (ctx.verbose) {
        var path_buffer: [4096]u8 = undefined;
        if (dir.realPathFile(ctx.io, file_name, &path_buffer)) |path_len| {
            std.log.info("Updating file: {s}", .{path_buffer[0..path_len]});
        } else |_| {
            std.log.info("Updating file: {s}", .{file_name});
        }
    } else {
        std.log.debug("Updating file: {s}", .{file_name});
    }
    const ext = std.Io.Dir.path.extension(file_name);
    const file_type_info = file_type_info_map.get(ext) orelse
        file_type_info_map.get(std.Io.Dir.path.basename(file_name)) orelse return if (ctx.rerange != null) error.NoMatchingSlice else {};

    const allocator = ctx.arena.allocator();
    defer _ = ctx.arena.reset(.{ .retain_with_limit = 1024 * 1024 });
    const bytes = blk: {
        var file = try dir.openFile(ctx.io, file_name, .{});
        defer file.close(ctx.io);
        var buf: [4096]u8 = undefined;
        var file_reader = file.reader(ctx.io, &buf);
        break :blk try file_reader.interface.allocRemaining(allocator, .unlimited);
    };
    if (!mightMatchTag(bytes)) return if (ctx.rerange != null) error.NoMatchingSlice else {};
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var has_update = false;
    var has_conflicts = false;

    var updated_bytes = try std.ArrayList(u8).initCapacity(allocator, bytes.len + 1024);
    var fc = FileContext{
        .dir = dir,
        .name = file_name,
        .type_info = file_type_info,
        .line_number = 1,
        .settings = .{
            .current_indent = .{ .enabled = file_type_info.indent != .off },
        },
        .debug_indent = ctx.debug_indent,
        .eol = ctx.force_eol orelse eol_module.detect(bytes),
    };

    if (ctx.rerange) |request| fc.rerange_line = try request.selectLine(fc, lines, ctx.platform_filter);
    if (!ctx.pinned or ctx.migrate or ctx.reindent != null or ctx.rerange != null) fc.outside_indent = detectOutsideIndent(fc, bytes);
    const migration = if (ctx.migrate) migrationStyles(fc, bytes) else null;

    while (lines.next()) |line| : (fc.line_number += 1) {
        if (mightMatchTag(line)) {
            if (ctx.verbose) {
                std.log.info("Checking possible slice: {s}[{d}]", .{ fc.name, fc.line_number });
            }
            switch (try updateSlice(
                allocator,
                ctx,
                if (migration) |*styles| styles else null,
                &fc,
                &updated_bytes,
                &lines,
                line,
            )) {
                .updated => {
                    has_update = true;
                },
                .updated_with_conflicts => {
                    has_update = true;
                    has_conflicts = true;
                },
                .untouched => {},
                .not_a_slice => {
                    try updated_bytes.appendSlice(allocator, line);
                    try maybeAppendNewline(allocator, &updated_bytes, &lines);
                },
            }
        } else {
            try updated_bytes.appendSlice(allocator, line);
            try maybeAppendNewline(allocator, &updated_bytes, &lines);
        }
    }

    if (ctx.rerange != null) {
        std.debug.assert(has_update);
        if (std.mem.eql(u8, bytes, updated_bytes.items)) return;
    }
    if (has_update) {
        try dir.writeFile(ctx.io, .{ .sub_path = file_name, .data = updated_bytes.items });
    }
    if (has_conflicts) {
        const prefix_result = try std.process.run(allocator, ctx.io, .{
            // A file named on the command line comes with the current
            // directory, whose handle is not one a child can be started in.
            .cwd = if (dir.handle == std.Io.Dir.cwd().handle) .inherit else .{ .dir = dir },
            .argv = &.{ "git", "rev-parse", "--show-prefix" },
        });
        const prefix = std.mem.trimEnd(u8, prefix_result.stdout, &std.ascii.whitespace);
        const git_path = try std.Io.Dir.path.join(allocator, &.{ prefix, file_name });
        std.log.warn("File has conflicts: {s}\n", .{git_path});
    }
}

fn maybeAppendNewline(
    allocator: std.mem.Allocator,
    bytes: *std.ArrayList(u8),
    lines: *std.mem.SplitIterator(u8, .scalar),
) !void {
    if (lines.peek() != null) {
        try bytes.append(allocator, '\n');
    }
}

fn mightMatchTag(line: []const u8) bool {
    return std.mem.find(u8, line, "copyv") != null;
}

const line_whitespace = " \t\r";

fn matchesTag(
    fc: *const FileContext,
    line: []const u8,
) ?Match {
    const line_trimmed = std.mem.trimStart(u8, line, line_whitespace);
    for (fc.type_info.comments) |comment| {
        var payload = line_trimmed;
        const prefix_start: []const u8 = switch (comment) {
            .line => |l| l,
            .paired => |p| p.begin,
            .json => |json_type| switch (json_type) {
                .open => "\"$copyv\":",
                .bare_open => "\"copyv\":",
                .close => "\"$$copyv\":",
                .comma_close => ",\"$$copyv\":",
            },
        };

        const prefix_end: []const u8 = switch (comment) {
            .line, .paired => "copyv:",
            .json => "\"",
        };

        if (std.mem.startsWith(u8, payload, prefix_start)) {
            payload = payload[prefix_start.len..];
            payload = std.mem.trimStart(u8, payload, line_whitespace);
            if (std.mem.startsWith(u8, payload, prefix_end)) {
                payload = payload[prefix_end.len..];
                payload = std.mem.trimStart(u8, payload, line_whitespace);
                const prefix_len = payload.ptr - line.ptr;
                const indent_len = line.len - line_trimmed.len;
                return .{
                    .prefix = line[0..prefix_len],
                    .indent = line[0..indent_len],
                    .comment = comment,
                };
            }
        }
    }

    return null;
}

const SliceStatus = enum {
    updated,
    updated_with_conflicts,
    untouched,
    not_a_slice,
};

const FetchError = error{
    HttpError,
    /// The host has no such repository, commit or path.
    NotFound,
    /// Already reported, once for the run.
    RateLimited,
};

/// Whether a lookup that the caches cannot answer fails instead of going to
/// the host. A test seeds the caches with every answer it needs. Otherwise a
/// missing one would be asked of the real host, and a test that expects an
/// untouched tag would pass on the failed request.
var offline = builtin.is_test;

fn skipSliceUntouched(
    allocator: std.mem.Allocator,
    fc: *FileContext,
    action: Action,
    updated_bytes: *std.ArrayList(u8),
    lines: *std.mem.SplitIterator(u8, .scalar),
    current_line: []const u8,
    indent: Indent,
) !SliceStatus {
    if (action.opensSlice()) {
        const current_start = current_line.ptr - lines.buffer.ptr;
        const end_line = skipToEndLine(
            fc,
            lines,
            indent,
        );
        const current_end = end_line.ptr - lines.buffer.ptr + end_line.len;
        try updated_bytes.appendSlice(
            allocator,
            lines.buffer[current_start..current_end],
        );
        try maybeAppendNewline(allocator, updated_bytes, lines);
    } else {
        try updated_bytes.appendSlice(allocator, current_line);
        try maybeAppendNewline(allocator, updated_bytes, lines);
    }
    return .untouched;
}

fn skipSliceAfterFetchError(
    allocator: std.mem.Allocator,
    fc: *FileContext,
    action: Action,
    updated_bytes: *std.ArrayList(u8),
    lines: *std.mem.SplitIterator(u8, .scalar),
    current_line: []const u8,
    indent: Indent,
    url: []const u8,
    failure: FetchError,
) !SliceStatus {
    switch (failure) {
        FetchError.RateLimited => {},
        FetchError.NotFound => std.log.warn("{s}[{d}]: Found no such repository, branch or commit. Leaving {s} slice untouched: {s}", .{
            fc.name,
            fc.line_number,
            @tagName(action),
            url,
        }),
        FetchError.HttpError => std.log.warn("{s}[{d}]: Leaving {s} slice untouched after fetch failure", .{
            fc.name,
            fc.line_number,
            @tagName(action),
        }),
    }
    return skipSliceUntouched(
        allocator,
        fc,
        action,
        updated_bytes,
        lines,
        current_line,
        indent,
    );
}

const LocalSlice = struct {
    /// The lines between the begin and end tags.
    body: []const u8,
    /// Everything from the begin tag through the end tag and its line ending.
    tagged: []const u8,
    end_line: []const u8,
};

fn readLocalSlice(
    fc: *FileContext,
    lines: *std.mem.SplitIterator(u8, .scalar),
    current_line: []const u8,
    indent: Indent,
) LocalSlice {
    const begin = current_line.ptr - lines.buffer.ptr;
    const body_start = begin + current_line.len + 1;
    const end_line = skipToEndLine(
        fc,
        lines,
        indent,
    );
    const end = end_line.ptr - lines.buffer.ptr;
    return .{
        .body = lines.buffer[body_start..@max(body_start, end - 1)],
        .tagged = lines.buffer[begin .. end + end_line.len + @intFromBool(lines.peek() != null)],
        .end_line = end_line,
    };
}

fn migrationStyles(fc: FileContext, bytes: []const u8) v0_indent.FileStyles {
    // A v0 get could see just the directives or an already populated file.
    const unexpanded = OutsideLines{
        .fc = fc,
        .lines = std.mem.splitScalar(u8, bytes, '\n'),
        .include_tags_and_blanks = true,
    };
    return v0_indent.FileStyles.init(unexpanded, bytes, indentContext(&fc).file_type);
}

/// With a source, reindent the local body at its pinned revision. Without
/// one, only a forced line ending can change the original bytes.
fn rewritePinnedSlice(
    allocator: std.mem.Allocator,
    migration: ?*const v0_indent.FileStyles,
    fc: *FileContext,
    updated_bytes: *std.ArrayList(u8),
    lines: *std.mem.SplitIterator(u8, .scalar),
    match: Match,
    current_line: []const u8,
    tag: SliceTag,
    indent: Indent,
    base: ?struct { formatted: FormattedBase, file: []const u8 },
    force_eol: ?Eol,
) !SliceStatus {
    const begin_line_number = fc.line_number;
    const local = readLocalSlice(fc, lines, current_line, indent);
    const reindented = if (base) |pinned| blk: {
        const current = try eol_module.canonicalize(allocator, local.body);
        if (std.mem.eql(u8, current, pinned.formatted.indented)) break :blk null;
        if (migration) |styles| {
            if (styles.matchesBody(.{
                .file = pinned.file,
                .bytes = pinned.formatted.bytes,
                .overrides = tag.base_indent,
            }, current, tag.indent, fc.settings.current_indent.setting)) break :blk pinned.formatted.indented;
        }
        break :blk try reindentLocal(allocator, fc, begin_line_number, current, pinned.formatted);
    } else null;
    const retagged = !sameIndentSetting(indent, tag.indent);
    const begin_text = std.mem.trimEnd(u8, current_line, "\r");
    if (retagged) {
        const payload = tagPayload(match, begin_text);
        const contents = try tagContentsWithIndent(allocator, fc, payload, indent);
        try updated_bytes.appendSlice(allocator, match.prefix);
        try updated_bytes.appendSlice(allocator, contents);
        try updated_bytes.appendSlice(allocator, begin_text[match.prefix.len + payload.len ..]);
    }
    const body = reindented orelse {
        const rest = if (retagged) local.tagged[begin_text.len..] else local.tagged;
        const converted = if (force_eol) |eol| try eol_module.convert(allocator, rest, eol) else rest;
        try updated_bytes.appendSlice(allocator, converted);
        return if (retagged or converted.ptr != rest.ptr) .updated else .untouched;
    };
    if (!retagged) try updated_bytes.appendSlice(allocator, begin_text);
    std.log.info("Reindenting: {s}[{d}]", .{ fc.name, begin_line_number });
    try updated_bytes.appendSlice(allocator, fc.eol.bytes());
    try updated_bytes.appendSlice(allocator, try eol_module.convert(allocator, body, fc.eol));
    try updated_bytes.appendSlice(allocator, fc.eol.bytes());
    try updated_bytes.appendSlice(allocator, std.mem.trimEnd(u8, local.end_line, "\r"));
    if (lines.peek() != null) try updated_bytes.appendSlice(allocator, fc.eol.bytes());
    return .updated;
}

const TagArguments = std.mem.TokenIterator(u8, .any);

fn tagPayload(match: Match, line: []const u8) []const u8 {
    var line_remainder = line[match.prefix.len..];
    switch (match.comment) {
        .line => {},
        .paired => |p| {
            if (std.mem.findLast(u8, line_remainder, p.end)) |idx| {
                line_remainder = line_remainder[0..idx];
            }
        },
        .json => {
            if (std.mem.findLast(u8, line_remainder, "\"")) |idx| {
                line_remainder = line_remainder[0..idx];
            }
        },
    }
    return std.mem.trimEnd(u8, line_remainder, line_whitespace);
}

/// The commands on a tag that decide its action, in whatever order they come.
const ActionCommands = struct {
    get: bool = false,
    begin: bool = false,
    freeze: bool = false,
    sha_only: bool = false,

    /// Whether the command is one of these.
    fn read(commands: *ActionCommands, command: []const u8) bool {
        if (std.mem.eql(u8, command, "begin")) {
            commands.begin = true;
        } else if (std.mem.eql(u8, command, "freeze")) {
            commands.freeze = true;
        } else if (std.mem.eql(u8, command, "sha-only")) {
            commands.sha_only = true;
        } else if (std.mem.startsWith(u8, "get", command)) {
            commands.get = true;
        } else return false;
        return true;
    }

    fn action(commands: ActionCommands) error{ConflictingCommands}!Action {
        if (commands.get) {
            if (commands.begin or commands.freeze or commands.sha_only) return error.ConflictingCommands;
            return .get;
        }
        if (commands.sha_only) {
            if (commands.begin) return error.ConflictingCommands;
            return if (commands.freeze) .frozen_sha_only else .sha_only;
        }
        if (commands.freeze) return .check_freeze;
        return if (commands.begin) .track else .get;
    }
};

test "a tag's commands make one action in any order, or conflict" {
    const Case = struct { commands: []const []const u8, action: ?Action };
    for ([_]Case{
        .{ .commands = &.{}, .action = .get },
        .{ .commands = &.{"g"}, .action = .get },
        .{ .commands = &.{"begin"}, .action = .track },
        .{ .commands = &.{"freeze"}, .action = .check_freeze },
        .{ .commands = &.{ "begin", "freeze" }, .action = .check_freeze },
        .{ .commands = &.{"sha-only"}, .action = .sha_only },
        .{ .commands = &.{ "sha-only", "freeze" }, .action = .frozen_sha_only },
        .{ .commands = &.{ "get", "begin" }, .action = null },
        .{ .commands = &.{ "get", "freeze" }, .action = null },
        .{ .commands = &.{ "get", "sha-only" }, .action = null },
        .{ .commands = &.{ "begin", "sha-only" }, .action = null },
        .{ .commands = &.{ "begin", "freeze", "sha-only" }, .action = null },
        .{ .commands = &.{ "freeze", "begin", "sha-only" }, .action = null },
    }) |case| {
        var forward: ActionCommands = .{};
        var backward: ActionCommands = .{};
        for (case.commands, 0..) |command, i| {
            try std.testing.expect(forward.read(command));
            try std.testing.expect(backward.read(case.commands[case.commands.len - 1 - i]));
        }
        for ([_]ActionCommands{ forward, backward }) |commands| {
            if (case.action) |action|
                try std.testing.expectEqual(action, try commands.action())
            else
                try std.testing.expectError(error.ConflictingCommands, commands.action());
        }
    }

    var commands: ActionCommands = .{};
    try std.testing.expect(!commands.read("gf"));
    try std.testing.expect(!commands.read("indent"));
    try std.testing.expectEqual(ActionCommands{}, commands);
}

/// What `--reindent` asks of each existing slice at its pinned revision.
const Reindent = union(enum) {
    /// Reindent to the setting the tag already has.
    as_tagged,
    /// Replace the tag's setting, then reindent to it.
    to: IndentSetting,
};

const SliceTag = struct {
    url: []const u8,
    action: Action,
    indent: Indent,
    /// Whether the tag itself carries an `indent` command, as opposed to
    /// taking its setting from the file's directives.
    states_indent: bool,
    /// Whether the tag carries any indent command, of either side.
    has_indent_command: bool,
    base_indent: Indent,
    new_indent: Indent,
};

fn parseTag(fc: *FileContext, match: Match, current_line: []const u8) ?SliceTag {
    var indent = fc.settings.current_indent;
    indent.start_chars = match.indent;
    var base_indent: Indent = fc.settings.base_indent;
    var new_indent: Indent = fc.settings.new_indent;

    var line_args = std.mem.tokenizeAny(u8, tagPayload(match, current_line), line_whitespace);
    var url_with_line_numbers: []const u8 = undefined;
    var has_command: bool = false;
    var has_url: bool = false;

    while (line_args.next()) |arg| {
        if (std.mem.eql(u8, arg, "end")) {
            std.debug.panic(
                "{s}[{d}]: Unexpected 'copyv: end' outside of a copyv slice\n",
                .{ fc.name, fc.line_number },
            );
        } else if (std.mem.eql(u8, arg, "indent") or std.mem.eql(u8, arg, "our-indent")) {
            has_command = true;
            handleIndentCommand(fc, &line_args, &fc.settings.current_indent);
        } else if (std.mem.eql(u8, arg, "their-indent")) {
            has_command = true;
            handleSourceIndentCommand(fc, &line_args, &fc.settings.new_indent);
            copyIndentAsDefault(
                &fc.settings.base_indent,
                fc.settings.new_indent,
            );
        } else if (std.mem.eql(u8, arg, "base-indent")) {
            has_command = true;
            handleSourceIndentCommand(fc, &line_args, &fc.settings.base_indent);
            copyIndentAsDefault(
                &fc.settings.new_indent,
                fc.settings.base_indent,
            );
        } else if (std.mem.startsWith(u8, arg, "https://")) {
            if (has_command) {
                std.debug.panic(
                    "{s}[{d}]: Unexpected URL after command. Command must either follow URL (applies only to that slice), or be on a separate line (applies to all following slices in the file)\n",
                    .{ fc.name, fc.line_number },
                );
            }

            has_url = true;
            url_with_line_numbers = arg;
            break;
        } else if (arg.len > 0) {
            std.debug.panic(
                "{s}[{d}]: Expected a valid command or a URL beginning with https:// after 'copyv:', got: {s}",
                .{ fc.name, fc.line_number, arg },
            );
        }
    }

    if (!has_command and !has_url) {
        std.debug.panic(
            "{s}[{d}]: Expected a command or a URL beginning with https:// after 'copyv:'",
            .{ fc.name, fc.line_number },
        );
    }

    if (has_command) return null;

    var action_commands: ActionCommands = .{};
    var states_indent = false;
    var has_indent_command = false;

    while (line_args.next()) |command| {
        if (action_commands.read(command)) continue;
        if (std.mem.endsWith(u8, command, "indent")) has_indent_command = true;
        if (std.mem.eql(u8, command, "indent") or std.mem.eql(u8, command, "our-indent")) {
            states_indent = true;
            handleIndentCommand(fc, &line_args, &indent);
        } else if (std.mem.eql(u8, command, "their-indent")) {
            handleSourceIndentCommand(fc, &line_args, &new_indent);
            copyIndentAsDefault(
                &base_indent,
                new_indent,
            );
        } else if (std.mem.eql(u8, command, "base-indent")) {
            handleSourceIndentCommand(fc, &line_args, &base_indent);
            copyIndentAsDefault(
                &new_indent,
                base_indent,
            );
        } else if (command.len > 0) {
            std.debug.panic("{s}[{d}]: Unknown command: {s}\n", .{
                fc.name,
                fc.line_number,
                command,
            });
        }
    }

    const action = action_commands.action() catch
        fatal("{s}[{d}]: Conflicting commands. A tag is one of: get, begin, freeze, sha-only, or sha-only freeze.", .{ fc.name, fc.line_number });

    return .{
        .url = url_with_line_numbers,
        .action = action,
        .indent = indent,
        .states_indent = states_indent,
        .has_indent_command = has_indent_command,
        .base_indent = base_indent,
        .new_indent = new_indent,
    };
}

fn updateSlice(
    allocator: std.mem.Allocator,
    ctx: GlobalContext,
    migration: ?*const v0_indent.FileStyles,
    fc: *FileContext,
    updated_bytes: *std.ArrayList(u8),
    lines: *std.mem.SplitIterator(u8, .scalar),
    current_line: []const u8,
) !SliceStatus {
    const match = matchesTag(fc, current_line) orelse return .not_a_slice;
    const begin_line_number = fc.line_number;
    const tag = parseTag(fc, match, current_line) orelse {
        try updated_bytes.appendSlice(allocator, current_line);
        try maybeAppendNewline(allocator, updated_bytes, lines);
        return .untouched;
    };
    const action = tag.action;
    if (fc.rerange_line) |target_line| {
        if (target_line != begin_line_number)
            return skipSliceUntouched(allocator, fc, action, updated_bytes, lines, current_line, tag.indent);
    }
    if (action == .sha_only or action == .frozen_sha_only) {
        return updateShaOnlyTag(allocator, ctx, fc, updated_bytes, lines, match, current_line, tag);
    }
    const indent = indent: {
        if (!tag.indent.enabled) break :indent tag.indent;
        if (ctx.reindent) |reindent| switch (reindent) {
            .to => |setting| break :indent withIndentSetting(tag.indent, setting),
            .as_tagged => {},
        };
        if (action == .get and !tag.states_indent) {
            if (ctx.new_slice_indent) |setting| break :indent withIndentSetting(tag.indent, setting);
        }
        break :indent tag.indent;
    };
    const new_indent = tag.new_indent;
    const source = SourceUrl.parseFile(tag.url) catch |err| fatalTag(fc, tag.url, err);
    const platform = source.platform;
    const repo = source.repo;
    const ref = source.ref.?;
    const platform_enabled = ctx.platform_filter.isEnabled(platform);
    if (platform_enabled and action == .check_freeze and source.pin() == null) fatalTag(fc, tag.url, error.UnpinnedFreeze);

    const format_indent = ctx.migrate or ctx.reindent != null;
    const pinned_only = ctx.pinned or format_indent;
    const reindent_at_pin = format_indent and indent.enabled;
    const visit = if (ctx.rerange != null) true else if (pinned_only)
        action != .get and source.pin() != null and (reindent_at_pin or ctx.force_eol != null)
    else if (ctx.freeze)
        action == .get
    else
        action != .check_freeze;
    if (!platform_enabled or !visit) {
        return skipSliceUntouched(
            allocator,
            fc,
            action,
            updated_bytes,
            lines,
            current_line,
            indent,
        );
    }

    if (ctx.rerange == null and pinned_only and !reindent_at_pin) {
        return rewritePinnedSlice(allocator, migration, fc, updated_bytes, lines, match, current_line, tag, indent, null, ctx.force_eol);
    }

    const range = try source.range();
    const whole_file = range == null;
    const base_start = if (range) |r| r.start else 0;
    const base_end = if (range) |r| r.end else 0;
    const path = source.path;

    const base_sha = if (source.pin()) |pin|
        pin
    else
        fetchSha(allocator, ctx, .{ .platform = platform, .repo = repo, .ref = ref }) catch |err| switch (err) {
            FetchError.HttpError, FetchError.NotFound, FetchError.RateLimited => |failure| return skipSliceAfterFetchError(
                allocator,
                fc,
                action,
                updated_bytes,
                lines,
                current_line,
                indent,
                tag.url,
                failure,
            ),
            else => return err,
        };

    const base_file = fetchFile(
        allocator,
        ctx,
        platform,
        repo,
        base_sha,
        path,
    ) catch |err| switch (err) {
        FetchError.HttpError => {
            if (ctx.rerange != null) return err;
            // A migration goes on to the slices it can reach. The count keeps
            // it from being recorded as complete.
            if (pinned_only) ctx.unmigrated.* += 1;
            return skipSliceAfterFetchError(
                allocator,
                fc,
                action,
                updated_bytes,
                lines,
                current_line,
                indent,
                tag.url,
                FetchError.HttpError,
            );
        },
        else => return err,
    };
    // Slice contents are canonicalized to LF so diffing and merging never see
    // line-ending mismatches; the file's ending is restored at write-back.
    const base_data = try eol_module.convert(allocator, base_file.data, .lf);
    const base_bytes = if (whole_file)
        normalizeWholeFile(base_data, match.comment)
    else
        getLines(base_data, base_start, base_end);

    var detected_source_indent = tag.base_indent;
    indent_module.detectInFile(indentContext(fc), &detected_source_indent, base_data, base_bytes);

    const own_style: ?Indent = if (needsOwnStyle(indent, fc.outside_indent))
        try ownStyle(allocator, fc, lines.*, current_line, action, tag.indent, base_bytes, detected_source_indent)
    else
        null;
    const base_destination = destinationIndent(indent, fc.outside_indent, own_style orelse detected_source_indent);
    var base_suspicious: std.ArrayList(usize) = .empty;
    const base_indented = try matchIndent(
        allocator,
        fc,
        base_bytes,
        base_destination,
        detected_source_indent,
        &base_suspicious,
    );

    const base: FormattedBase = .{
        .bytes = base_bytes,
        .source = detected_source_indent,
        .previous_setting = tag.indent.setting,
        .destination = base_destination,
        .indented = base_indented,
    };
    if (ctx.rerange) |request| {
        return rerangeSlice(allocator, fc, updated_bytes, lines, current_line, tag, platform, base, base_data, .{ .start = base_start, .end = base_end }, request.range, own_style);
    }
    if (pinned_only) return rewritePinnedSlice(allocator, migration, fc, updated_bytes, lines, match, current_line, tag, indent, .{ .formatted = base, .file = base_data }, ctx.force_eol);

    // A pending branch URL starts the slice where the branch is. Later updates
    // follow the default branch from there.
    const new_sha = if (ctx.freeze or (action == .get and source.pin() == null))
        base_sha
    else
        fetchSha(allocator, ctx, .{ .platform = platform, .repo = repo, .ref = "HEAD" }) catch |err| switch (err) {
            FetchError.HttpError, FetchError.NotFound, FetchError.RateLimited => |failure| return skipSliceAfterFetchError(
                allocator,
                fc,
                action,
                updated_bytes,
                lines,
                current_line,
                indent,
                tag.url,
                failure,
            ),
            else => return err,
        };

    var new_start: usize = undefined;
    var new_end: usize = undefined;
    var updated_slice: []const u8 = undefined;
    var has_conflicts = false;
    var suspicious_lines: []const usize = &.{};
    var slice_changed = false;

    if (std.mem.eql(u8, new_sha, base_sha)) {
        if (action == .track and ctx.update_mode != .all) {
            return skipSliceUntouched(
                allocator,
                fc,
                action,
                updated_bytes,
                lines,
                current_line,
                indent,
            );
        }
        new_start = base_start;
        new_end = base_end;
        switch (action) {
            .get => {
                updated_slice = base_indented;
                suspicious_lines = base_suspicious.items;
                slice_changed = true;
            },
            .track => {
                updated_slice = try eol_module.canonicalize(
                    allocator,
                    readLocalSlice(fc, lines, current_line, indent).body,
                );
            },
            else => unreachable,
        }
    } else {
        std.debug.assert(action == .track or (action == .get and source.pin() != null));
        const new_file = fetchFile(
            allocator,
            ctx,
            platform,
            repo,
            new_sha,
            path,
        ) catch |err| switch (err) {
            FetchError.HttpError => return skipSliceAfterFetchError(
                allocator,
                fc,
                action,
                updated_bytes,
                lines,
                current_line,
                indent,
                tag.url,
                FetchError.HttpError,
            ),
            else => return err,
        };

        const new_data = try eol_module.convert(allocator, new_file.data, .lf);
        var omitted_start: ?usize = null;
        var matched_end: ?usize = null;
        const new_bytes = if (whole_file)
            normalizeWholeFile(new_data, match.comment)
        else new_bytes: {
            new_start = 0;
            new_end = 0;

            // Diff the files

            var base_file_path_buffer: [1024]u8 = undefined;
            var new_file_path_buffer: [1024]u8 = undefined;
            const base_file_path_len = try ctx.cache_dir.realPathFile(ctx.io, base_file.name, &base_file_path_buffer);
            const new_file_path_len = try ctx.cache_dir.realPathFile(ctx.io, new_file.name, &new_file_path_buffer);
            const base_file_path = base_file_path_buffer[0..base_file_path_len];
            const new_file_path = new_file_path_buffer[0..new_file_path_len];

            // A surviving opening or last line has to show up as context to
            // be told apart from the additions beside it, whatever the
            // user's diff.context says.
            const diff_result = try std.process.run(allocator, ctx.io, .{
                .argv = &.{ "git", "diff", "--no-index", "--unified=3", base_file_path, new_file_path },
                .stdout_limit = .limited(max_file_bytes),
                .stderr_limit = .limited(max_file_bytes),
            });

            // Check if diff is in the slice

            var diff_lines = std.mem.splitScalar(u8, diff_result.stdout, '\n');
            var base_line: usize = 0;
            var new_line: usize = 0;
            var base_range: GitRange = .{ .start = 0, .len = 0 };
            var new_range: GitRange = .{ .start = 0, .len = 0 };
            var has_diff_in_slice = false;

            for (0..4) |_| _ = diff_lines.next(); // Skip diff header

            while (diff_lines.next()) |diff_line| {
                if (std.mem.startsWith(u8, diff_line, "@@")) {
                    std.debug.assert(base_line == base_range.start + base_range.len);
                    std.debug.assert(new_line == new_range.start + new_range.len);
                    var header_parts = std.mem.splitScalar(u8, diff_line, ' ');
                    _ = header_parts.next().?; // skip @@
                    base_range = try parseRange(header_parts.next().?);
                    new_range = try parseRange(header_parts.next().?);
                    base_line = base_range.start;
                    new_line = new_range.start;
                    const base_range_end = base_range.start + base_range.len;

                    if ((base_line <= base_start and base_end <= base_range_end) or
                        (base_start <= base_line and base_range_end <= base_end) or
                        (base_line < base_start and base_start < base_range_end) or
                        (base_start < base_line and base_line < base_end))
                    {
                        has_diff_in_slice = true;
                    }

                    if (new_start == 0 and base_line > base_start) {
                        const delta: usize = base_line - base_start;
                        new_start = new_line - delta;
                    }
                    if (new_end == 0 and base_line > base_end) {
                        const delta: usize = base_line - base_end;
                        new_end = new_line - delta;
                    }
                } else if (std.mem.startsWith(u8, diff_line, "-")) {
                    base_line += 1;
                } else if (std.mem.startsWith(u8, diff_line, "+")) {
                    new_line += 1;
                } else if (std.mem.eql(u8, diff_line, "\\ No newline at end of file")) {
                    continue;
                } else {
                    // Either it's a shared line or the last empty line of the diff
                    std.debug.assert(std.mem.startsWith(u8, diff_line, " ") or diff_lines.peek() == null);
                    if (base_start <= base_end and std.mem.startsWith(u8, diff_line, " ")) {
                        // Additions before a surviving opening advance only the new cursor.
                        if (base_line == base_start) {
                            if (new_start != 0 and new_start < new_line) omitted_start = new_start;
                            new_start = new_line;
                        }
                        if (base_line == base_end) matched_end = new_line;
                    }
                    base_line += 1;
                    new_line += 1;
                }

                if (base_line == base_start and new_start == 0) {
                    new_start = new_line;
                }
                if (base_line == base_end) {
                    new_end = new_line;
                } else if (base_line == base_end + 1) {
                    // In case there's a series of '-' lines followed by a series of
                    // '+' lines right at the end of the slice, we want to capture
                    // that, so we need this extra check.

                    new_end = new_line - 1;
                }
            }

            if (has_diff_in_slice) {
                // We've at least set the start because the diff affected the slice
                std.debug.assert(new_start != 0);

                if (new_end == 0) {
                    // The only diffs were before the end of this slice
                    std.debug.assert(base_line < base_end);
                    const delta = @as(isize, @intCast(new_line)) - @as(isize, @intCast(base_line));
                    new_end = @intCast(@as(isize, @intCast(base_end)) + delta);
                }
            } else {
                // None of the diffs affected the slice

                if (new_start == 0) {
                    // The slice falls entirely after the last hunk, so apply
                    // the cumulative shift accumulated through all hunks.
                    std.debug.assert(new_end == 0);
                    const delta = @as(isize, @intCast(new_line)) - @as(isize, @intCast(base_line));
                    new_start = @intCast(@as(isize, @intCast(base_start)) + delta);
                    new_end = @intCast(@as(isize, @intCast(base_end)) + delta);
                } else if (new_end == 0) {
                    // The last hunk's context stopped on the line above the
                    // slice: the cursor reached the start, and nothing after
                    // it in the diff reached the end.
                    new_end = new_start + base_end - base_start;
                } else {
                    std.debug.assert(new_end + base_start == new_start + base_end);
                }
            }

            break :new_bytes getLines(new_data, new_start, new_end);
        };
        const content_changed = !std.mem.eql(u8, base_bytes, new_bytes);
        const lines_changed = !whole_file and
            (base_start != new_start or base_end != new_end);
        const should_update = shouldUpdate(ctx.update_mode, action, content_changed, lines_changed);
        if (!should_update) {
            return skipSliceUntouched(
                allocator,
                fc,
                action,
                updated_bytes,
                lines,
                current_line,
                indent,
            );
        }

        // Lines added right beside a surviving edge could belong on either
        // side of it. Say which way each went, and how to choose the other.
        const taken_after: ?usize = if (matched_end) |last| if (last < new_end) last else null else null;
        if (omitted_start != null or taken_after != null) {
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path_len = fc.dir.realPathFile(ctx.io, fc.name, &buffer) catch 0;
            const file_path = if (path_len > 0) buffer[0..path_len] else fc.name;
            const output_line = std.mem.count(u8, updated_bytes.items, "\n") + 1;
            if (omitted_start) |first| {
                std.log.info("{s}:{d}: followed the opening to L{d}. Upstream added L{d}-L{d} immediately before it. To include those lines, use --rerange {s}:{d}-{d} on this file.", .{
                    file_path, output_line, new_start, first, new_start - 1, source.path, first, new_end,
                });
            }
            if (taken_after) |last| {
                std.log.info("{s}:{d}: included L{d}-L{d}, which upstream added immediately after the last selected line. To leave those lines out, use --rerange {s}:{d}-{d} on this file.", .{
                    file_path, output_line, last + 1, new_end, source.path, new_start, last,
                });
            }
        }
        var incoming_context = indentContext(fc);
        incoming_context.previous_style = detected_source_indent;
        var incoming = new_indent;
        indent_module.detectInFile(incoming_context, &incoming, new_data, new_bytes);
        const destination = destinationIndent(indent, fc.outside_indent, own_style orelse incoming);
        var new_suspicious: std.ArrayList(usize) = .empty;
        const new_indented = try matchIndent(allocator, fc, new_bytes, destination, incoming, &new_suspicious);

        const current_slice = if (action == .track)
            try eol_module.canonicalize(
                allocator,
                readLocalSlice(fc, lines, current_line, indent).body,
            )
        else
            undefined;

        const untouched_locally = action == .get or std.mem.eql(u8, current_slice, base_indented);
        const has_incoming = !std.mem.eql(u8, new_indented, base_indented);
        // The local copy's format matters only when there is something to
        // merge into it. Then it is never assumed: a copy reformatted by hand
        // or by a formatter, or written under older rules, would otherwise
        // conflict on every line whose indentation differs.
        const local: LocalFormat = if (untouched_locally or !has_incoming)
            .{ .destination = base_destination, .base = base_indented }
        else
            try detectLocalFormat(allocator, fc, current_slice, base);
        if (local.base.ptr != base_indented.ptr) {
            std.log.info("Reindenting: {s}[{d}]", .{ fc.name, begin_line_number });
        }
        if (untouched_locally or std.mem.eql(u8, current_slice, local.base)) {
            updated_slice = new_indented;
            suspicious_lines = new_suspicious.items;
            slice_changed = action == .get or !std.mem.eql(u8, current_slice, new_indented);
        } else if (!has_incoming) {
            updated_slice = current_slice;
        } else {
            std.log.info("Merging file: {s}[{d}]", .{ fc.name, begin_line_number });
            std.debug.assert(action == .track);
            // Both local inputs were positioned at the tag using the old style.
            // Convert them together so an upstream reindent does not overlap every local edit.
            var merge_suspicious: std.ArrayList(usize) = .empty;
            const merge_base = try matchIndent(allocator, fc, local.base, destination, local.destination, &merge_suspicious);
            const merge_current = try matchIndent(allocator, fc, current_slice, destination, local.destination, &merge_suspicious);
            try ctx.cache_dir.writeFile(ctx.io, .{ .sub_path = "base", .data = merge_base });
            try ctx.cache_dir.writeFile(ctx.io, .{ .sub_path = "new", .data = new_indented });
            var base_slice_path_buffer: [1024]u8 = undefined;
            var new_slice_path_buffer: [1024]u8 = undefined;
            const base_slice_path_len = try ctx.cache_dir.realPathFile(ctx.io, "base", &base_slice_path_buffer);
            const new_slice_path_len = try ctx.cache_dir.realPathFile(ctx.io, "new", &new_slice_path_buffer);
            const base_slice_path = base_slice_path_buffer[0..base_slice_path_len];
            const new_slice_path = new_slice_path_buffer[0..new_slice_path_len];

            try ctx.cache_dir.writeFile(ctx.io, .{ .sub_path = "current", .data = merge_current });
            var current_slice_path_buffer: [1024]u8 = undefined;
            const current_slice_path_len = try ctx.cache_dir.realPathFile(
                ctx.io,
                "current",
                &current_slice_path_buffer,
            );
            const current_slice_path = current_slice_path_buffer[0..current_slice_path_len];

            const config_result = try std.process.run(allocator, ctx.io, .{
                .argv = &.{ "git", "config", "--get", "merge.conflictstyle" },
            });
            const conflict_style = std.mem.trim(u8, config_result.stdout, &std.ascii.whitespace);
            var merge_args = try std.ArrayList([]const u8).initCapacity(allocator, 13);
            try merge_args.appendSlice(
                allocator,
                &[_][]const u8{
                    "git",
                    "merge-file",
                    "-p",
                    "-L",
                    "ours",
                    "-L",
                    "base",
                    "-L",
                    "theirs",
                },
            );

            if (std.mem.eql(u8, conflict_style, "diff3")) {
                try merge_args.append(allocator, "--diff3");
            } else if (std.mem.eql(u8, conflict_style, "zdiff3")) {
                try merge_args.append(allocator, "--zdiff3");
            }

            try merge_args.appendSlice(
                allocator,
                &[_][]const u8{
                    current_slice_path,
                    base_slice_path,
                    new_slice_path,
                },
            );

            const merge_result = try std.process.run(allocator, ctx.io, .{
                .argv = merge_args.items,
                .stdout_limit = .limited(max_file_bytes),
                .stderr_limit = .limited(max_file_bytes),
            });
            updated_slice = merge_result.stdout;
            suspicious_lines = new_suspicious.items;
            slice_changed = !std.mem.eql(u8, updated_slice, current_slice);

            switch (merge_result.term) {
                .exited => |code| {
                    if (code >= 127) {
                        std.debug.panic("{s}[{d}]: Unexpected merge result error code: {d}\n", .{
                            fc.name,
                            fc.line_number,
                            code,
                        });
                    } else if (code != 0) {
                        has_conflicts = true;
                    }
                },
                else => {
                    std.debug.panic("{s}[{d}]: Unexpected merge result term\n", .{
                        fc.name,
                        fc.line_number,
                    });
                },
            }
        }
    }

    // Write back bytes

    const command = if (ctx.freeze) "freeze" else "begin";
    var indent_setting: std.ArrayList([]const u8) = .empty;
    try appendIndentSetting(allocator, &indent_setting, indent, fc.settings.current_indent);
    const indent_differs = indent_setting.items.len > 0;
    // We don't care if base indent differs, since we've already merged in the
    // new changes by now.
    const new_indent_differs = !sameStyle(new_indent, fc.settings.base_indent);
    var commands: []const u8 = undefined;
    if (indent_differs or new_indent_differs) {
        var array: std.ArrayList([]const u8) = .empty;
        if (indent_differs) {
            try array.append(allocator, if (new_indent_differs) "our-indent" else "indent");
            try array.appendSlice(allocator, indent_setting.items);
        }

        if (new_indent_differs) {
            // The `new_indent` is now the new `base_indent`
            try array.append(allocator, "base-indent");
            try appendStyle(allocator, &array, new_indent.char, new_indent.width);
        }

        try array.append(allocator, command);
        commands = try std.mem.join(allocator, " ", array.items);
    } else {
        commands = command;
    }
    const line_fragment = if (whole_file)
        ""
    else
        try (SourceRange{ .start = new_start, .end = new_end }).fragment(allocator, platform);
    const begin = try std.mem.concat(allocator, u8, &.{ try source.urlAt(allocator, new_sha, line_fragment), " ", commands });
    try appendTag(allocator, updated_bytes, indent, match.comment, begin);
    try updated_bytes.appendSlice(allocator, fc.eol.bytes());
    if (slice_changed and suspicious_lines.len > 0) {
        const first_body_line = std.mem.count(u8, updated_bytes.items, "\n") + 1;
        const ranges = try indent_module.formatLineRanges(allocator, suspicious_lines, first_body_line - 1);
        std.log.warn("{s}[{d}]: suspicious reindent (indent shifted beyond start delta) near lines {s}", .{
            fc.name,
            begin_line_number,
            ranges,
        });
    }
    try updated_bytes.appendSlice(allocator, try eol_module.convert(allocator, updated_slice, fc.eol));
    try updated_bytes.appendSlice(allocator, fc.eol.bytes());
    try appendTag(allocator, updated_bytes, indent, fc.type_info.comments[0], "end");
    if (lines.peek() != null) {
        try updated_bytes.appendSlice(allocator, fc.eol.bytes());
    }

    if (has_conflicts) {
        return .updated_with_conflicts;
    } else {
        return .updated;
    }
}

const TagError = error{
    UnsupportedUrl,
    GitlabUrlWithoutSeparator,
    GitSuffix,
    NotAFile,
    UnexpectedLineNumbers,
    UnexpectedIndent,
    UnpinnedFreeze,
};

fn fatalTag(fc: *const FileContext, url: []const u8, err: TagError) noreturn {
    const reason = switch (err) {
        error.UnsupportedUrl => "Expected the URL of a file, a directory or a repository on GitHub, GitLab or Codeberg",
        error.GitlabUrlWithoutSeparator => "Use the form of the GitLab URL that has `/-/` after the repository, such as /-/blob/ or /-/tree/",
        error.GitSuffix => "Remove `.git` from the repository's name",
        error.NotAFile => "A slice needs the URL of a file. To track something else without copying code, add `sha-only`",
        error.UnexpectedLineNumbers => "A sha-only tag tracks a whole file, directory or repository. Remove the line numbers",
        error.UnexpectedIndent => "A sha-only tag copies no code, so it takes no indent command",
        error.UnpinnedFreeze => "'freeze' line must point to a commit SHA",
    };
    fatal("{s}[{d}]: {s}: {s}", .{ fc.name, fc.line_number, reason, url });
}

/// Checks a `sha-only` tag and reads its URL. Like a frozen slice, a frozen
/// tag has to name a commit only where its platform is enabled.
fn shaOnlySource(tag: SliceTag, filter: PlatformFilter) TagError!SourceUrl {
    const source = try SourceUrl.parse(tag.url);
    if (source.hasLineNumbers()) return error.UnexpectedLineNumbers;
    if (tag.has_indent_command) return error.UnexpectedIndent;
    if (tag.action == .frozen_sha_only and source.pin() == null and filter.isEnabled(source.platform)) return error.UnpinnedFreeze;
    return source;
}

/// Rewrites the commit on a `sha-only` tag. The tag copies no code, so the
/// rest of its line is kept as written, and nothing below it is touched.
fn updateShaOnlyTag(
    allocator: std.mem.Allocator,
    ctx: GlobalContext,
    fc: *const FileContext,
    updated_bytes: *std.ArrayList(u8),
    lines: *std.mem.SplitIterator(u8, .scalar),
    match: Match,
    current_line: []const u8,
    tag: SliceTag,
) !SliceStatus {
    const source = shaOnlySource(tag, ctx.platform_filter) catch |err| fatalTag(fc, tag.url, err);
    const visit = if (!ctx.platform_filter.isEnabled(source.platform) or tag.action == .frozen_sha_only or
        ctx.pinned or ctx.migrate or ctx.reindent != null)
        false
    else
        !ctx.freeze or source.pin() == null;
    const update: ShaOnlyUpdate = if (!visit) .current else source.fetchUpdate(allocator, ctx) catch |err| switch (err) {
        FetchError.RateLimited => .current,
        FetchError.HttpError => failed: {
            std.log.warn("{s}[{d}]: Leaving sha-only tag untouched after fetch failure", .{ fc.name, fc.line_number });
            break :failed .current;
        },
        else => return err,
    };
    const sha = switch (update) {
        .move_to => |sha| sha,
        else => {
            if (try update.warning(allocator, source)) |warning| {
                std.log.warn("{s}[{d}]: {s} Leaving the sha-only tag untouched.", .{ fc.name, fc.line_number, warning });
            }
            try updated_bytes.appendSlice(allocator, current_line);
            try maybeAppendNewline(allocator, updated_bytes, lines);
            return .untouched;
        },
    };
    if (source.pin()) |pin| {
        if (ctx.force_sha and source.path.len > 0) {
            std.log.info("{s}[{d}]: Forced {s} from {s} to {s} without checking whether it changed", .{ fc.name, fc.line_number, source.path, pin, sha });
        } else {
            std.log.info("{s}[{d}]: {s} changed upstream between {s} and {s}", .{ fc.name, fc.line_number, source.subject(), pin, sha });
        }
    } else {
        std.log.info("{s}[{d}]: Pinned {s} at {s}", .{ fc.name, fc.line_number, source.subject(), sha });
    }

    const payload = tagPayload(match, current_line);
    const url_start = tag.url.ptr - current_line.ptr;
    const payload_end = payload.ptr - current_line.ptr + payload.len;
    try updated_bytes.appendSlice(allocator, current_line[0..url_start]);
    try updated_bytes.appendSlice(allocator, try source.urlAt(allocator, sha, source.fragment));
    try updated_bytes.appendSlice(allocator, current_line[url_start + tag.url.len .. payload_end]);
    if (ctx.freeze) try updated_bytes.appendSlice(allocator, " freeze");
    try updated_bytes.appendSlice(allocator, current_line[payload_end..]);
    try maybeAppendNewline(allocator, updated_bytes, lines);
    return .updated;
}

fn appendTag(
    allocator: std.mem.Allocator,
    updated_bytes: *std.ArrayList(u8),
    indent: Indent,
    comment: Comment,
    contents: []const u8,
) !void {
    try updated_bytes.appendSlice(allocator, indent.start_chars);
    switch (comment) {
        .line => |line_comment| {
            try updated_bytes.appendSlice(allocator, line_comment);
            try updated_bytes.appendSlice(allocator, " copyv: ");
            try updated_bytes.appendSlice(allocator, contents);
        },
        .paired => |p| {
            try updated_bytes.appendSlice(allocator, p.begin);
            try updated_bytes.appendSlice(allocator, " copyv: ");
            try updated_bytes.appendSlice(allocator, contents);
            try updated_bytes.append(allocator, ' ');
            try updated_bytes.appendSlice(allocator, p.end);
        },
        .json => {
            if (std.mem.eql(u8, contents, "end")) {
                const items = updated_bytes.items;
                const last = std.mem.findLastNone(u8, items, &std.ascii.whitespace);
                const has_trailing_comma = last != null and items[last.?] == ',';
                if (has_trailing_comma) {
                    try updated_bytes.appendSlice(allocator, "\"$$copyv\": \"end\"");
                } else {
                    try updated_bytes.appendSlice(allocator, ",\"$$copyv\": \"end\"");
                }
            } else {
                try updated_bytes.appendSlice(allocator, "\"$copyv\": \"");
                try updated_bytes.appendSlice(allocator, contents);
                try updated_bytes.appendSlice(allocator, "\",");
            }
        },
    }
}

const IndentCommand = struct {
    enabled: ?bool = null,
    setting: ?IndentSetting = null,
};

/// Reads the values of an indent command: `on` or `off`, and one setting.
///
/// A setting is one of `auto`, `ours`, `theirs`, `tabs`, `tabs N` and `N`
/// (that many spaces; `spaces` and `spaces N` say the same at length). The
/// first three name no style, so they cannot stand beside one.
fn parseIndentCommand(fc: *const FileContext, args: *TagArguments) IndentCommand {
    if (args.peek() == null) {
        std.debug.panic(
            "{s}[{d}]: Expected argument (e.g. 'off', 'tabs', '4', 'ours', 'theirs') after 'indent' command\n",
            .{ fc.name, fc.line_number },
        );
    }

    var command: IndentCommand = .{};
    var policy: ?IndentSetting = null;
    var char: ?u8 = null;
    var width: ?usize = null;

    while (args.peek()) |peek| {
        if (std.mem.eql(u8, peek, "off") or std.mem.eql(u8, peek, "on")) {
            command.enabled = std.mem.eql(u8, peek, "on");
        } else if (policyWord(peek)) |stated| {
            policy = stated;
        } else if (std.mem.eql(u8, peek, "tab") or std.mem.eql(u8, peek, "tabs")) {
            char = '\t';
        } else if (std.mem.eql(u8, peek, "space") or std.mem.eql(u8, peek, "spaces")) {
            char = ' ';
        } else {
            // Unknown commands will be handled in caller
            width = std.fmt.parseUnsigned(usize, peek, 10) catch break;
        }
        _ = args.next();
    }

    if (width == 0) {
        std.debug.panic("{s}[{d}]: An indent width must be at least 1\n", .{ fc.name, fc.line_number });
    }

    const states_style = char != null or width != null;
    if (policy) |stated| {
        if (states_style) {
            std.debug.panic(
                "{s}[{d}]: '{s}' cannot be combined with a style: use one of 'auto', 'ours', 'theirs', 'tabs', 'tabs N' or 'N' (that many spaces)\n",
                .{ fc.name, fc.line_number, @tagName(stated) },
            );
        }
        command.setting = stated;
    } else if (states_style) {
        // A number alone means that many spaces. Only `tabs` beside it makes
        // it a tab's width.
        command.setting = if (char == '\t') .{ .tabs = width } else .{ .spaces = width };
    }
    return command;
}

/// The settings that say where a style comes from instead of naming one.
fn policyWord(word: []const u8) ?IndentSetting {
    for ([_]IndentSetting{ .auto, .ours, .theirs }) |policy| {
        if (std.mem.eql(u8, word, @tagName(policy))) return policy;
    }
    return null;
}

/// Applies an `indent` or `our-indent` command. Its setting replaces the one
/// before it, such as a directive's earlier in the file.
fn handleIndentCommand(
    fc: *const FileContext,
    args: *TagArguments,
    indent: *Indent,
) void {
    const command = parseIndentCommand(fc, args);
    if (command.enabled) |enabled| indent.enabled = enabled;
    if (command.setting) |setting| indent.setting = setting;
}

/// Applies a `their-indent` or `base-indent` command, which states the style
/// a source is in and so takes a style only.
fn handleSourceIndentCommand(
    fc: *const FileContext,
    args: *TagArguments,
    style: *Indent,
) void {
    const command = parseIndentCommand(fc, args);
    const setting = command.setting orelse .auto;
    const names_style = setting == .tabs or setting == .spaces;
    if (command.enabled != null or (command.setting != null and !names_style)) {
        std.debug.panic(
            "{s}[{d}]: 'base-indent' and 'their-indent' take a style only ('tabs', 'tabs N' or 'N'): use 'indent'/'our-indent' for 'on', 'off', 'auto', 'ours' and 'theirs'\n",
            .{ fc.name, fc.line_number },
        );
    }
    if (command.setting == null) return;
    style.char = setting.char();
    style.width = setting.width();
}

fn copyIndentAsDefault(
    dest: *Indent,
    source: Indent,
) void {
    if (dest.char == null) {
        dest.char = source.char;
    }
    if (dest.width == null) {
        dest.width = source.width;
    }
}

fn isIndentValue(word: []const u8) bool {
    for ([_][]const u8{ "on", "off", "tab", "tabs", "space", "spaces" }) |value| {
        if (std.mem.eql(u8, word, value)) return true;
    }
    if (policyWord(word) != null) return true;
    _ = std.fmt.parseUnsigned(usize, word, 10) catch return false;
    return true;
}

fn sameIndentSetting(a: Indent, b: Indent) bool {
    return a.enabled == b.enabled and std.meta.eql(a.setting, b.setting);
}

fn withIndentSetting(indent: Indent, setting: IndentSetting) Indent {
    var result = indent;
    result.setting = setting;
    return result;
}

/// Appends the words that state `indent` on a tag: nothing where the file's
/// directives already establish the same setting, and otherwise the whole
/// setting, since an `indent` command replaces the one before it.
fn appendIndentSetting(
    allocator: std.mem.Allocator,
    words: *std.ArrayList([]const u8),
    indent: Indent,
    file_level: Indent,
) !void {
    if (indent.enabled != file_level.enabled) try words.append(allocator, if (indent.enabled) "on" else "off");
    if (!indent.enabled) return;
    if (std.meta.eql(indent.setting, file_level.setting)) return;

    switch (indent.setting) {
        .auto, .ours, .theirs => try words.append(allocator, @tagName(indent.setting)),
        .tabs, .spaces => try appendStyle(allocator, words, indent.setting.char(), indent.setting.width()),
    }
}

/// Appends the words for a style's character and width.
///
/// A number alone reads as that many spaces, so spaces at a width are written
/// as the number, and a tab's width is written beside `tabs`.
fn appendStyle(
    allocator: std.mem.Allocator,
    words: *std.ArrayList([]const u8),
    style_char: ?u8,
    style_width: ?usize,
) !void {
    if (style_char) |char| {
        if (char == '\t') {
            try words.append(allocator, "tabs");
        } else if (style_width == null) {
            try words.append(allocator, "spaces");
        }
    }
    if (style_width) |width| {
        try words.append(allocator, try allocator.print("{d}", .{width}));
    }
}

/// The contents of a begin tag with its `indent` setting replaced and its URL
/// and other commands as they are.
fn tagContentsWithIndent(
    allocator: std.mem.Allocator,
    fc: *const FileContext,
    payload: []const u8,
    indent: Indent,
) ![]const u8 {
    var setting: std.ArrayList([]const u8) = .empty;
    try appendIndentSetting(allocator, &setting, indent, fc.settings.current_indent);

    var url: []const u8 = "";
    var commands: std.ArrayList([]const u8) = .empty;
    var states_source_indent = false;
    var args = std.mem.tokenizeAny(u8, payload, line_whitespace);
    while (args.next()) |arg| {
        if (url.len == 0) {
            url = arg;
        } else if (std.mem.eql(u8, arg, "indent") or std.mem.eql(u8, arg, "our-indent")) {
            while (args.peek()) |value| {
                if (!isIndentValue(value)) break;
                _ = args.next();
            }
        } else {
            if (std.mem.eql(u8, arg, "their-indent") or std.mem.eql(u8, arg, "base-indent")) states_source_indent = true;
            try commands.append(allocator, arg);
        }
    }

    var words: std.ArrayList([]const u8) = .empty;
    try words.append(allocator, url);
    if (setting.items.len > 0) {
        try words.append(allocator, if (states_source_indent) "our-indent" else "indent");
        try words.appendSlice(allocator, setting.items);
    }
    try words.appendSlice(allocator, commands.items);
    return std.mem.join(allocator, " ", words.items);
}

test "an indent command states one setting: a policy, or a style where a number alone means spaces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const fc = FileContext{
        .name = "",
        .type_info = text_file_type_info,
        .line_number = 1,
        .settings = .{},
        .debug_indent = .off,
        .eol = .lf,
    };
    const tabs_4: IndentSetting = .{ .tabs = 4 };
    const spaces_4: IndentSetting = .{ .spaces = 4 };
    const Case = struct {
        file_level: IndentSetting = .auto,
        words: []const u8,
        setting: IndentSetting,
        written: []const u8,
    };
    const cases = [_]Case{
        .{ .words = "4", .setting = spaces_4, .written = "4" },
        .{ .words = "spaces 4", .setting = spaces_4, .written = "4" },
        .{ .words = "spaces", .setting = .{ .spaces = null }, .written = "spaces" },
        .{ .words = "tabs", .setting = .{ .tabs = null }, .written = "tabs" },
        .{ .words = "tabs 4", .setting = tabs_4, .written = "tabs 4" },
        .{ .words = "4 tabs", .setting = tabs_4, .written = "tabs 4" },
        .{ .words = "theirs", .setting = .theirs, .written = "theirs" },
        .{ .words = "auto", .setting = .auto, .written = "" },
        // A directive's setting is replaced whole, not field by field.
        .{ .file_level = tabs_4, .words = "2", .setting = .{ .spaces = 2 }, .written = "2" },
        .{ .file_level = tabs_4, .words = "spaces", .setting = .{ .spaces = null }, .written = "spaces" },
        .{ .file_level = tabs_4, .words = "tabs 8", .setting = .{ .tabs = 8 }, .written = "tabs 8" },
        .{ .file_level = spaces_4, .words = "tabs", .setting = .{ .tabs = null }, .written = "tabs" },
        .{ .file_level = spaces_4, .words = "4", .setting = spaces_4, .written = "" },
        .{ .file_level = spaces_4, .words = "ours", .setting = .ours, .written = "ours" },
        .{ .file_level = spaces_4, .words = "auto", .setting = .auto, .written = "auto" },
        .{ .file_level = .ours, .words = "4", .setting = spaces_4, .written = "4" },
        .{ .file_level = .ours, .words = "auto", .setting = .auto, .written = "auto" },
        .{ .file_level = .ours, .words = "ours", .setting = .ours, .written = "" },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.words});
        const file_level: Indent = .{ .setting = case.file_level };
        var indent = file_level;
        var args = std.mem.tokenizeAny(u8, case.words, line_whitespace);
        handleIndentCommand(&fc, &args, &indent);
        try std.testing.expectEqual(case.setting, indent.setting);

        var words: std.ArrayList([]const u8) = .empty;
        try appendIndentSetting(allocator, &words, indent, file_level);
        const written = try std.mem.join(allocator, " ", words.items);
        try std.testing.expectEqualStrings(case.written, written);

        // What is written reads back as the same setting.
        if (written.len == 0) continue;
        var reread = file_level;
        var written_args = std.mem.tokenizeAny(u8, written, line_whitespace);
        handleIndentCommand(&fc, &written_args, &reread);
        try std.testing.expectEqual(case.setting, reread.setting);
    }

    // `their-indent` and `base-indent` read the same style words.
    var source_style: Indent = .{ .char = ' ', .width = 2 };
    var source_args = std.mem.tokenizeAny(u8, "tabs begin", line_whitespace);
    handleSourceIndentCommand(&fc, &source_args, &source_style);
    try std.testing.expectEqual(@as(?u8, '\t'), source_style.char);
    try std.testing.expectEqual(@as(?usize, null), source_style.width);
    try std.testing.expectEqualStrings("begin", source_args.next().?);
}

/// Removes the `ref_type` parameter from the end of a GitLab URL. GitLab adds
/// it to the URLs of branches and tags, and answers 404 when the ref it
/// describes is replaced with a commit.
fn withoutRefType(allocator: std.mem.Allocator, url_tail: []const u8) ![]const u8 {
    const query_end = std.mem.findScalar(u8, url_tail, '#') orelse url_tail.len;
    const query_start = std.mem.findScalar(u8, url_tail[0..query_end], '?') orelse return url_tail;
    var result: std.ArrayList(u8) = .empty;
    try result.appendSlice(allocator, url_tail[0..query_start]);
    var separator: u8 = '?';
    var parameters = std.mem.splitScalar(u8, url_tail[query_start + 1 .. query_end], '&');
    while (parameters.next()) |parameter| {
        if (std.mem.startsWith(u8, parameter, "ref_type=")) continue;
        try result.append(allocator, separator);
        try result.appendSlice(allocator, parameter);
        separator = '&';
    }
    try result.appendSlice(allocator, url_tail[query_end..]);
    return result.items;
}

/// What a `sha-only` tag should do.
const ShaOnlyUpdate = union(enum) {
    current,
    move_to: []const u8,
    /// The host does not have the repository, or this ref in it.
    ref_not_found: []const u8,
    path_not_found: struct {
        head: []const u8,
        /// The last commit to change the path, which deleted or moved it.
        /// Null when the host reports no such commit, or was not asked.
        last_change: ?[]const u8 = null,
    },
    pin_not_found: []const u8,

    fn warning(update: ShaOnlyUpdate, allocator: std.mem.Allocator, source: SourceUrl) !?[]const u8 {
        // A branch name is cut at its first slash, so it can be the reason
        // that a ref or a path is not there.
        const hint = if (source.pin() == null and source.path.len > 0) " If the branch's name contains `/`, use the URL of a commit instead." else "";
        return switch (update) {
            .current, .move_to => null,
            .ref_not_found => |ref| try allocator.print("{s} has no ref {s}, or the repository is missing or private.{s}", .{ source.repo, ref, hint }),
            .path_not_found => |missing| if (missing.last_change) |commit|
                try allocator.print("{s} no longer exists upstream at {s}. {s} was the last commit to change it. Update or remove the tag, or add `freeze` to keep it.", .{
                    source.path,
                    missing.head,
                    commit,
                })
            else
                try allocator.print("{s} does not exist in {s} at {s}.{s}", .{ source.path, source.repo, missing.head, hint }),
            .pin_not_found => |commit| try allocator.print("Commit {s} is not in {s}, so changes since then cannot be found. Replace it with a branch or another commit.", .{
                commit,
                source.repo,
            }),
        };
    }
};

/// The URL on a tag: that of a file, a directory, or a whole repository.
const SourceUrl = struct {
    platform: Platform,
    repo: []const u8,
    /// Whether the URL says that it shows a file or a directory. Those of
    /// Codeberg do not, and neither does that of a repository.
    view: enum { blob, tree, unspecified },
    /// Null when the URL is that of the repository itself.
    ref: ?[]const u8,
    /// Empty when the URL names no file or directory.
    path: []const u8,
    /// The URL through the repository's name.
    repo_url: []const u8,
    /// What follows the ref, or the repository's name without one, up to the
    /// fragment.
    path_and_query: []const u8,
    /// Includes its `#`. Empty when the URL has none.
    fragment: []const u8,

    fn parse(url: []const u8) TagError!SourceUrl {
        const protocol = "https://";
        const address = std.mem.cutPrefix(u8, url, protocol) orelse return error.UnsupportedUrl;
        const fragment_start = std.mem.findScalar(u8, address, '#') orelse address.len;
        const address_end = std.mem.findScalar(u8, address[0..fragment_start], '?') orelse fragment_start;

        const host_end = std.mem.findScalar(u8, address[0..address_end], '/') orelse return error.UnsupportedUrl;
        const platform = Platform.parse(address[0..host_end]) catch return error.UnsupportedUrl;
        const location = address[host_end + 1 .. address_end];
        // The host would resolve these, and the cache's file names must not.
        var segments = std.mem.splitScalar(u8, location, '/');
        while (segments.next()) |segment| {
            if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return error.UnsupportedUrl;
        }
        const repo_end = switch (platform) {
            // Groups nest to any depth, so only the separator ends the name.
            .gitlab => std.mem.find(u8, location, "/-/") orelse std.mem.trimEnd(u8, location, "/").len,
            .github, .codeberg => end: {
                const owner_end = std.mem.findScalar(u8, location, '/') orelse return error.UnsupportedUrl;
                break :end std.mem.findScalarPos(u8, location, owner_end + 1, '/') orelse location.len;
            },
        };
        const repo = location[0..repo_end];
        const slash = std.mem.findScalar(u8, repo, '/') orelse return error.UnsupportedUrl;
        if (slash == 0 or slash + 1 == repo.len) return error.UnsupportedUrl;
        if (std.mem.endsWith(u8, repo, ".git")) return error.GitSuffix;

        var source: SourceUrl = .{
            .platform = platform,
            .repo = repo,
            .view = .unspecified,
            .ref = null,
            .path = "",
            .repo_url = url[0 .. protocol.len + host_end + 1 + repo_end],
            .path_and_query = address[address_end..fragment_start],
            .fragment = address[fragment_start..],
        };
        const after_repo = location[repo_end..];
        if (std.mem.trimStart(u8, after_repo, "/").len == 0) {
            if (platform == .gitlab and (std.mem.find(u8, repo, "/tree/") != null or std.mem.find(u8, repo, "/blob/") != null)) {
                return error.GitlabUrlWithoutSeparator;
            }
            return source;
        }

        const markers: []const []const u8 = switch (platform) {
            .github => &.{ "/tree/", "/blob/" },
            .gitlab => &.{ "/-/tree/", "/-/blob/" },
            .codeberg => &.{ "/src/branch/", "/src/commit/", "/src/tag/" },
        };
        const after_marker = for (markers) |marker| {
            if (std.mem.cutPrefix(u8, after_repo, marker)) |rest| {
                if (std.mem.endsWith(u8, marker, "/blob/")) source.view = .blob;
                if (std.mem.endsWith(u8, marker, "/tree/")) source.view = .tree;
                break rest;
            }
        } else return error.UnsupportedUrl;
        const ref_end = std.mem.findScalar(u8, after_marker, '/') orelse after_marker.len;
        if (ref_end == 0) return error.UnsupportedUrl;
        source.ref = after_marker[0..ref_end];
        source.path = std.mem.trim(u8, after_marker[ref_end..], "/");
        source.path_and_query = address[address_end - (after_marker.len - ref_end) .. fragment_start];
        return source;
    }

    /// A slice's URL, which has both a ref and a path.
    fn parseFile(url: []const u8) TagError!SourceUrl {
        const source = try parse(url);
        if (source.view == .tree or source.path.len == 0) return error.NotAFile;
        return source;
    }

    /// The commit the URL names. Without one, the tag is pending.
    fn pin(source: SourceUrl) ?[]const u8 {
        const ref = source.ref orelse return null;
        return if (isCommitSha(ref)) ref else null;
    }

    /// What to call the URL's target in a message.
    fn subject(source: SourceUrl) []const u8 {
        return if (source.path.len > 0) source.path else source.repo;
    }

    /// Other fragments name a heading, or a part of the host's page.
    fn hasLineNumbers(source: SourceUrl) bool {
        const name = std.mem.cutPrefix(u8, source.fragment, "#L") orelse return false;
        return name.len > 0 and std.ascii.isDigit(name[0]);
    }

    fn range(source: SourceUrl) !?SourceRange {
        const fragment = std.mem.cutPrefix(u8, source.fragment, "#") orelse return null;
        var parts = std.mem.splitScalar(u8, fragment, '-');
        const first = std.mem.cutPrefix(u8, parts.first(), "L") orelse return error.InvalidRange;
        const start = try std.fmt.parseUnsigned(usize, first, 10);
        const end = if (parts.next()) |last| end: {
            const digits = if (source.platform == .gitlab) last else std.mem.cutPrefix(u8, last, "L") orelse return error.InvalidRange;
            break :end try std.fmt.parseUnsigned(usize, digits, 10);
        } else start;
        return .{ .start = start, .end = end };
    }

    fn urlAt(source: SourceUrl, allocator: std.mem.Allocator, sha: []const u8, fragment: []const u8) ![]const u8 {
        const marker = switch (source.platform) {
            .github => if (source.view == .blob) "/blob/" else "/tree/",
            .gitlab => if (source.view == .blob) "/-/blob/" else "/-/tree/",
            .codeberg => "/src/commit/",
        };
        const path_and_query = if (source.platform == .gitlab)
            try withoutRefType(allocator, source.path_and_query)
        else
            source.path_and_query;
        return std.mem.concat(allocator, u8, &.{ source.repo_url, marker, sha, path_and_query, fragment });
    }

    /// Finds what a `sha-only` tag with this URL should do.
    fn fetchUpdate(source: SourceUrl, allocator: std.mem.Allocator, ctx: GlobalContext) !ShaOnlyUpdate {
        const ref = if (source.pin() == null) source.ref orelse "HEAD" else "HEAD";
        const head = source.fetch(allocator, ctx, .commit, ref) catch |err| switch (err) {
            FetchError.NotFound => return .{ .ref_not_found = ref },
            else => |e| return e,
        };
        if (source.pin()) |old_sha| if (std.mem.eql(u8, old_sha, head)) return .current;
        if (source.path.len == 0) return .{ .move_to = head };

        var last_change: ?[]const u8 = null;
        if (ctx.force_sha) {
            // Whether the path changed does not matter, but a pin that is gone
            // still needs the user's attention.
            if (source.pin()) |old_sha| {
                _ = source.fetch(allocator, ctx, .commit, old_sha) catch |err| switch (err) {
                    FetchError.NotFound => return .{ .pin_not_found = old_sha },
                    else => |e| return e,
                };
            }
        } else if (source.pin()) |old_sha| {
            last_change = source.fetch(allocator, ctx, .last_change, head) catch |err| switch (err) {
                FetchError.NotFound => return .{ .path_not_found = .{ .head = head } },
                else => |e| return e,
            };
            const old_change: ?[]const u8 = source.fetch(allocator, ctx, .last_change, old_sha) catch |err| switch (err) {
                // For a commit that a force push removed, GitHub answers 404,
                // GitLab an empty list, and Codeberg 500. Looking up the
                // commit itself tells that apart from a path that is newer
                // than the pin.
                FetchError.NotFound, FetchError.HttpError => |failure| missing: {
                    _ = source.fetch(allocator, ctx, .commit, old_sha) catch |commit_err| switch (commit_err) {
                        FetchError.NotFound => return .{ .pin_not_found = old_sha },
                        else => |e| return e,
                    };
                    if (failure == FetchError.HttpError) return failure;
                    break :missing null;
                },
                else => |e| return e,
            };
            if (old_change) |change| if (std.mem.eql(u8, change, last_change.?)) return .current;
        }
        // A deletion or a move upstream is also a change, but following it
        // would leave a dead link that never sees another one.
        _ = source.fetch(allocator, ctx, .path_exists, head) catch |err| switch (err) {
            FetchError.NotFound => {
                // A forced move has not needed this until now, to say what
                // deleted the path.
                if (ctx.force_sha and source.pin() != null) {
                    last_change = source.fetch(allocator, ctx, .last_change, head) catch |change_err| switch (change_err) {
                        FetchError.NotFound => null,
                        else => |e| return e,
                    };
                }
                return .{ .path_not_found = .{ .head = head, .last_change = last_change } };
            },
            else => |e| return e,
        };
        return .{ .move_to = head };
    }

    fn fetch(source: SourceUrl, allocator: std.mem.Allocator, ctx: GlobalContext, query: ShaQuery, ref: []const u8) ![]const u8 {
        return fetchSha(allocator, ctx, .{
            .query = query,
            .platform = source.platform,
            .repo = source.repo,
            .ref = ref,
            .path = if (query == .commit) "" else source.path,
            .is_gitlab_file = query == .path_exists and source.platform == .gitlab and source.view == .blob,
        });
    }
};

const SourceRange = struct {
    start: usize,
    end: usize,

    fn fragment(range: SourceRange, allocator: std.mem.Allocator, platform: Platform) ![]const u8 {
        const separator = if (platform == .gitlab) "-" else "-L";
        return allocator.print("#L{d}{s}{d}", .{ range.start, separator, range.end });
    }

    fn parse(text: []const u8) !SourceRange {
        var parts = std.mem.splitScalar(u8, text, '-');
        const start = try positiveLine(parts.first());
        const end = if (parts.next()) |last| try positiveLine(last) else start;
        if (parts.next() != null or start > end) return error.InvalidRange;
        return .{ .start = start, .end = end };
    }
};

fn positiveLine(text: []const u8) !usize {
    for (text) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidLine;
    const line = try std.fmt.parseUnsigned(usize, text, 10);
    if (line == 0) return error.InvalidLine;
    return line;
}

const Rerange = struct {
    source_path: ?[]const u8 = null,
    range: SourceRange,

    fn parse(text: []const u8) !Rerange {
        const colon = std.mem.findScalarLast(u8, text, ':') orelse return .{ .range = try SourceRange.parse(text) };
        if (colon == 0) return error.InvalidRange;
        return .{ .source_path = text[0..colon], .range = try SourceRange.parse(text[colon + 1 ..]) };
    }

    fn matches(request: Rerange, source: SourceUrl) !bool {
        if (request.source_path) |suffix| {
            const prefix = std.mem.cutSuffix(u8, source.path, suffix) orelse return false;
            if (prefix.len != 0 and prefix[prefix.len - 1] != '/') return false;
        }
        const old = try source.range() orelse return false;
        return @max(request.range.start, old.start) <= @min(request.range.end, old.end);
    }

    // Resolve the target from the destination snapshot before fetching any pin.
    // Nested markers belong to the outer slice's copied text.
    fn selectLine(request: Rerange, initial: FileContext, input: std.mem.SplitIterator(u8, .scalar), filter: PlatformFilter) !usize {
        var fc = initial;
        var lines = input;
        var first: ?struct { line: usize, url: []const u8 } = null;
        var ambiguous = false;
        while (lines.next()) |line| : (fc.line_number += 1) {
            if (!mightMatchTag(line)) continue;
            const match = matchesTag(&fc, line) orelse continue;
            const tag = parseTag(&fc, match, line) orelse continue;
            if (!tag.action.opensSlice()) continue;
            const marker_line = fc.line_number;
            _ = skipToEndLine(&fc, &lines, tag.indent);
            const source = SourceUrl.parseFile(tag.url) catch |err| fatalTag(&fc, tag.url, err);
            if (source.pin() == null or !filter.isEnabled(source.platform) or !try request.matches(source)) continue;
            if (first) |prior| {
                if (!ambiguous) std.log.info("{s}:{d} matches {s}", .{ fc.name, prior.line, prior.url });
                std.log.info("{s}:{d} matches {s}", .{ fc.name, marker_line, tag.url });
                ambiguous = true;
            } else first = .{ .line = marker_line, .url = tag.url };
        }
        if (ambiguous) return error.AmbiguousSlices;
        return if (first) |target| target.line else error.NoMatchingSlice;
    }
};

/// The inputs include each selected line's LF, so zero lines and one blank
/// line remain distinct, even at the end of the selection.
fn partitionRange(text: []const u8, range: SourceRange, overlap: SourceRange) struct { prefix: []const u8, kept: []const u8, suffix: []const u8 } {
    var lines = std.mem.splitScalar(u8, text, '\n');
    for (range.start..overlap.start) |_| _ = lines.next().?;
    const kept_start = text.len - lines.rest().len;
    for (0..overlap.end - overlap.start + 1) |_| _ = lines.next().?;
    const kept_end = text.len - lines.rest().len;
    return .{ .prefix = text[0..kept_start], .kept = text[kept_start..kept_end], .suffix = text[kept_end..] };
}

fn rerangeSlice(
    allocator: std.mem.Allocator,
    fc: *FileContext,
    updated_bytes: *std.ArrayList(u8),
    lines: *std.mem.SplitIterator(u8, .scalar),
    current_line: []const u8,
    tag: SliceTag,
    platform: Platform,
    base: FormattedBase,
    source_file: []const u8,
    old: SourceRange,
    new: SourceRange,
    own_style: ?Indent,
) !SliceStatus {
    const line_count = std.mem.count(u8, source_file, "\n") + @intFromBool(source_file.len > 0 and source_file[source_file.len - 1] != '\n');
    if (new.end > line_count) return error.RangeOutsideSource;
    const local = readLocalSlice(fc, lines, current_line, tag.indent);
    if (old.start == new.start and old.end == new.end) {
        try updated_bytes.appendSlice(allocator, local.tagged);
        return .updated;
    }

    const selected = getLines(source_file, new.start, new.end);
    var source_indent = tag.base_indent;
    indent_module.detectInFile(indentContext(fc), &source_indent, source_file, selected);
    const destination = destinationIndent(tag.indent, fc.outside_indent, own_style orelse source_indent);
    var suspicious: std.ArrayList(usize) = .empty;
    const formatted = try matchIndent(allocator, fc, selected, destination, source_indent, &suspicious);
    const incoming = try std.mem.concat(allocator, u8, &.{ formatted, "\n" });

    const body = body: {
        const current = try eol_module.canonicalize(allocator, local.body);
        const local_has_lines = local.body.ptr != local.end_line.ptr;
        if (local_has_lines and std.mem.eql(u8, current, base.indented)) break :body incoming;

        const overlap = SourceRange{ .start = @max(new.start, old.start), .end = @min(new.end, old.end) };
        std.debug.assert(overlap.start <= overlap.end);
        const old_text = try std.mem.concat(allocator, u8, &.{ base.indented, "\n" });
        const before = partitionRange(old_text, old, overlap);
        const after = partitionRange(incoming, new, overlap);
        const current_text = if (local_has_lines) try std.mem.concat(allocator, u8, &.{ current, "\n" }) else "";
        const tail = std.mem.cutPrefix(u8, current_text, before.prefix) orelse return error.EditedEdge;
        var kept = std.mem.cutSuffix(u8, tail, before.suffix) orelse return error.EditedEdge;
        if (kept.len > 0 and kept[kept.len - 1] != '\n') return error.EditedEdge;

        // A different first line can change the indentation of the overlap.
        // Take shared lines straight from the newly formatted pin. Position
        // edited lines via the source so they shift by the same amount.
        if (kept.len > 0 and !std.mem.eql(u8, before.kept, after.kept)) {
            const at_source = try matchIndent(allocator, fc, kept, base.source, base.destination, &suspicious);
            const positioned = try matchIndent(allocator, fc, at_source, destination, source_indent, &suspicious);
            kept = try withBaseLines(allocator, kept, positioned, before.kept, after.kept);
        }
        break :body try std.mem.concat(allocator, u8, &.{ after.prefix, kept, after.suffix });
    };

    // Only the fragment changes. In particular the original SHA, freeze
    // state, tag spacing, and any text after a paired comment are retained.
    const fragment = std.mem.findScalar(u8, tag.url, '#').?;
    const url_start = tag.url.ptr - current_line.ptr;
    try updated_bytes.appendSlice(allocator, current_line[0 .. url_start + fragment]);
    try updated_bytes.appendSlice(allocator, try new.fragment(allocator, platform));
    try updated_bytes.appendSlice(allocator, current_line[url_start + tag.url.len ..]);
    try updated_bytes.append(allocator, '\n');
    try updated_bytes.appendSlice(allocator, try eol_module.convert(allocator, if (body.len == 0) "\n" else body, fc.eol));
    try updated_bytes.appendSlice(allocator, local.end_line);
    try maybeAppendNewline(allocator, updated_bytes, lines);
    return .updated;
}

const GitRange = struct {
    start: usize,
    len: usize,
};

fn parseRange(range_str: []const u8) !GitRange {
    var parts = std.mem.splitScalar(u8, range_str, ',');
    const start_str = parts.next().?;
    const start = try std.fmt.parseUnsigned(usize, start_str[1..], 10);
    const len = if (parts.next()) |len_str| try std.fmt.parseUnsigned(usize, len_str, 10) else 1;
    return .{ .start = start, .len = len };
}

/// What the run's requests share.
const Hosts = struct {
    /// Keeps connections open between requests. Its allocator has to outlive
    /// the arena, which is reset after every file.
    client: std.http.Client,
    /// Set when GitHub refuses a request for being over its rate limit. The
    /// rest of the run's requests would be refused too.
    github_rate_limited: bool = false,

    const Request = struct {
        url: []const u8,
        method: std.http.Method = .GET,
        authorization: ?[]const u8 = null,
        /// Whether only the status of a successful response matters.
        ignore_body: bool = false,
        body_limit: std.Io.Limit = .unlimited,
    };

    const Response = struct {
        status: std.http.Status,
        /// Empty when there is none, or when it was ignored.
        body: []const u8,
    };

    const Answer = union(enum) {
        response: Response,
        redirect: []const u8,
    };

    const max_redirects = 3;

    /// Follows redirects itself, because `std.http.Client` would send the
    /// `authorization` header on to any host. Its `privileged_headers` are
    /// meant to be dropped there, but Zig 0.17.1 never sends them at all. It
    /// also does not follow a redirect of a `HEAD` request.
    fn send(hosts: *Hosts, allocator: std.mem.Allocator, request: Request) !Response {
        var uri = try std.Uri.parse(request.url);
        var authorization = request.authorization;
        for (0..max_redirects + 1) |_| {
            const answer = hosts.sendOnce(allocator, request, uri, authorization) catch |err| switch (err) {
                // The host may have closed a connection that was left open
                // while idle. The failed request discarded it, so this opens
                // another.
                error.HttpConnectionClosing, error.ReadFailed, error.WriteFailed => try hosts.sendOnce(allocator, request, uri, authorization),
                else => |e| return e,
            };
            const location = switch (answer) {
                .response => |response| return response,
                .redirect => |location| location,
            };
            // Room for a relative location to be merged with the current path.
            var buffer = try allocator.alloc(u8, location.len + request.url.len + 8 * 1024);
            @memcpy(buffer[0..location.len], location);
            const target = try uri.resolveInPlace(location.len, &buffer);
            if (!try sameOrigin(uri, target)) authorization = null;
            uri = target;
        }
        return error.TooManyHttpRedirects;
    }

    fn sameOrigin(a: std.Uri, b: std.Uri) !bool {
        var a_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
        var b_buffer: [std.Io.net.HostName.max_len]u8 = undefined;
        const a_host = try std.Io.net.HostName.fromUri(a, &a_buffer);
        const b_host = try std.Io.net.HostName.fromUri(b, &b_buffer);
        return std.ascii.eqlIgnoreCase(a.scheme, b.scheme) and a_host.eql(b_host) and a.port == b.port;
    }

    fn sendOnce(hosts: *Hosts, allocator: std.mem.Allocator, request: Request, uri: std.Uri, authorization: ?[]const u8) !Answer {
        var req = try hosts.client.request(request.method, uri, .{
            .redirect_behavior = .unhandled,
            .headers = .{ .authorization = if (authorization) |value| .{ .override = value } else .default },
        });
        defer req.deinit();
        try req.sendBodiless();
        var response = try req.receiveHead(&.{});
        const status = response.head.status;
        if (status.class() == .redirect) {
            if (response.head.location) |location| return .{ .redirect = try allocator.dupe(u8, location) };
        }
        if (request.method == .HEAD or (request.ignore_body and status.class() == .success)) {
            return .{ .response = .{ .status = status, .body = "" } };
        }

        const decompress_buffer: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .zstd => try allocator.alloc(u8, std.compress.zstd.default_window_len),
            .deflate, .gzip => try allocator.alloc(u8, std.compress.flate.max_window_len),
            .compress => return error.UnsupportedCompressionMethod,
        };
        defer allocator.free(decompress_buffer);
        var transfer_buffer: [64]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);
        return .{ .response = .{ .status = status, .body = try reader.allocRemaining(allocator, request.body_limit) } };
    }
};

/// Whether a lookup of `key` can be a `HEAD` request. Codeberg answers 405.
fn shaQueryMethod(key: ShaCacheKey) std.http.Method {
    return if (key.query == .path_exists and key.platform != .codeberg) .HEAD else .GET;
}

/// How many commits' answers a path's `last_change` file holds. The newest
/// push out the oldest, so a tag whose pin was pushed out asks for it again
/// once in this many head commits.
const kept_last_changes = 32;

/// The cache file for a path's last changes. Each line has a commit and the
/// last change up to it, which never changes, with the newest answer first.
/// The path is hashed because it may be longer than a file name, or differ
/// from another only in case.
fn lastChangesCacheName(allocator: std.mem.Allocator, key: ShaCacheKey) ![]const u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(key.repo);
    hasher.update("\x00");
    hasher.update(key.path);
    const digest = std.fmt.bytesToHex(hasher.finalResult(), .lower);
    return allocator.print("last_change/{t}/{s}.txt", .{ key.platform, digest });
}

fn readLastChanges(allocator: std.mem.Allocator, ctx: GlobalContext, key: ShaCacheKey) ![]const u8 {
    const name = try lastChangesCacheName(allocator, key);
    return ctx.cache_dir.readFileAlloc(ctx.io, name, allocator, .limited(64 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "",
    };
}

fn readLastChange(allocator: std.mem.Allocator, ctx: GlobalContext, key: ShaCacheKey) !?[]const u8 {
    var lines = std.mem.splitScalar(u8, try readLastChanges(allocator, ctx, key), '\n');
    while (lines.next()) |line| {
        const change = std.mem.cutPrefix(u8, line, key.ref) orelse continue;
        if (change.len > 0 and change[0] == ' ' and isCommitSha(change[1..])) return change[1..];
    }
    return null;
}

fn writeLastChange(allocator: std.mem.Allocator, ctx: GlobalContext, key: ShaCacheKey, sha: []const u8) !void {
    const name = try lastChangesCacheName(allocator, key);
    var lines = std.mem.splitScalar(u8, try readLastChanges(allocator, ctx, key), '\n');
    var data: std.ArrayList(u8) = .empty;
    try data.print(allocator, "{s} {s}\n", .{ key.ref, sha });
    var kept: usize = 1;
    while (lines.next()) |line| {
        if (kept == kept_last_changes) break;
        if (line.len == 0 or std.mem.startsWith(u8, line, key.ref)) continue;
        try data.appendSlice(allocator, line);
        try data.append(allocator, '\n');
        kept += 1;
    }
    try ctx.cache_dir.createDirPath(ctx.io, std.Io.Dir.path.dirnamePosix(name).?);
    try ctx.cache_dir.writeFile(ctx.io, .{ .sub_path = name, .data = data.items });
}

fn isCommitSha(text: []const u8) bool {
    if (text.len != 40) return false;
    for (text) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

/// The SHA in a host's answer, which is one commit or a list of them. Null
/// when the list is empty.
fn commitInResponse(allocator: std.mem.Allocator, platform: Platform, body: []const u8) !?[]const u8 {
    const value = std.json.parseFromSliceLeaky(std.json.Value, allocator, body, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.UnexpectedResponse,
    };
    const commit = switch (value) {
        .array => |commits| if (commits.items.len > 0) commits.items[0] else return null,
        else => value,
    };
    const fields = switch (commit) {
        .object => |object| object,
        else => return error.UnexpectedResponse,
    };
    const sha = fields.get(if (platform == .gitlab) "id" else "sha") orelse return error.UnexpectedResponse;
    return switch (sha) {
        .string => |text| if (isCommitSha(text)) text else error.UnexpectedResponse,
        else => error.UnexpectedResponse,
    };
}

/// Escapes a path taken from a URL for use in an API URL's path or query. The
/// path is already percent-encoded, but a URL's path may hold characters that
/// mean something else in a query, such as the `+` in `c++`.
fn escapeUrlPath(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    var escaped: std.ArrayList(u8) = .empty;
    for (path) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.findScalar(u8, "/%-._~", ch) != null) {
            try escaped.append(allocator, ch);
        } else {
            try escaped.appendSlice(allocator, try allocator.print("%{X:0>2}", .{ch}));
        }
    }
    return escaped.items;
}

fn shaQueryUrl(allocator: std.mem.Allocator, key: ShaCacheKey) ![]const u8 {
    const ref = key.ref;
    const path = try escapeUrlPath(allocator, key.path);
    switch (key.platform) {
        .github => {
            const repo_url = try allocator.print("https://api.github.com/repos/{s}", .{key.repo});
            return switch (key.query) {
                .commit => allocator.print("{s}/commits/{s}", .{ repo_url, ref }),
                .last_change => allocator.print("{s}/commits?sha={s}&path={s}&per_page=1", .{ repo_url, ref, path }),
                .path_exists => allocator.print("{s}/contents/{s}?ref={s}", .{ repo_url, path, ref }),
            };
        },
        .gitlab => {
            const encoded_repo = try std.mem.replaceOwned(u8, allocator, key.repo, "/", "%2F");
            const repo_url = try allocator.print("https://gitlab.com/api/v4/projects/{s}/repository", .{encoded_repo});
            return switch (key.query) {
                .commit => allocator.print("{s}/commits/{s}", .{ repo_url, ref }),
                .last_change => allocator.print("{s}/commits?ref_name={s}&path={s}&per_page=1", .{ repo_url, ref, path }),
                .path_exists => if (key.is_gitlab_file)
                    allocator.print("{s}/files/{s}?ref={s}", .{
                        repo_url,
                        try std.mem.replaceOwned(u8, allocator, path, "/", "%2F"),
                        ref,
                    })
                else
                    allocator.print("{s}/tree?path={s}&ref={s}&per_page=1", .{ repo_url, path, ref }),
            };
        },
        .codeberg => {
            const repo_url = try allocator.print("https://codeberg.org/api/v1/repos/{s}", .{key.repo});
            return switch (key.query) {
                .commit => allocator.print("{s}/git/commits/{s}", .{ repo_url, ref }),
                .last_change => allocator.print("{s}/commits?sha={s}&path={s}&limit=1&stat=false&files=false&verification=false", .{ repo_url, ref, path }),
                .path_exists => allocator.print("{s}/contents/{s}?ref={s}", .{ repo_url, path, ref }),
            };
        },
    }
}

fn fetchSha(allocator: std.mem.Allocator, ctx: GlobalContext, key: ShaCacheKey) ![]const u8 {
    if (ctx.sha_cache.get(key)) |answer| return answer orelse FetchError.NotFound;
    // Only the answer for a commit never changes.
    const keeps_between_runs = key.query == .last_change and isCommitSha(key.ref);
    if (keeps_between_runs) {
        if (try readLastChange(allocator, ctx, key)) |sha| return cacheSha(ctx.sha_cache, key, sha);
    }
    if (key.platform == .github and ctx.hosts.github_rate_limited) return FetchError.RateLimited;
    if (offline) return error.Offline;

    const github_token = if (key.platform == .github) ctx.environ.get("GITHUB_TOKEN") else null;
    var request: Hosts.Request = .{
        .url = try shaQueryUrl(allocator, key),
        .method = shaQueryMethod(key),
        .authorization = if (github_token) |token| try allocator.print("Bearer {s}", .{token}) else null,
        .ignore_body = key.query == .path_exists,
        .body_limit = .limited(max_file_bytes),
    };
    var response = try ctx.hosts.send(allocator, request);
    const is_missing = response.status == .not_found or response.status == .unprocessable_entity;
    if (request.method == .HEAD and response.status.class() != .success and !is_missing) {
        // Only the body says why.
        request.method = .GET;
        response = try ctx.hosts.send(allocator, request);
    }

    switch (response.status) {
        // GitHub answers 422 for a commit or a branch it does not have.
        .not_found, .unprocessable_entity => {
            try cacheAnswer(ctx.sha_cache, key, null);
            return FetchError.NotFound;
        },
        .forbidden, .too_many_requests => if (key.platform == .github and isRateLimit(response.body)) {
            ctx.hosts.github_rate_limited = true;
            std.log.warn("GitHub's API rate limit is used up. Leaving the GitHub slices and sha-only tags that still need it untouched. {s}", .{
                if (github_token == null) "Set GITHUB_TOKEN to raise the limit, or run copyv again later." else "Run copyv again later.",
            });
            return FetchError.RateLimited;
        },
        else => {},
    }
    const platform_name = switch (key.platform) {
        .github => "GitHub",
        .gitlab => "GitLab",
        .codeberg => "Codeberg",
    };
    if (response.status.class() != .success) {
        std.log.err("{s} API error fetching {s}: HTTP {d} ({s}){s}{s}", .{
            platform_name,
            request.url,
            @backingInt(response.status),
            @tagName(response.status),
            if (response.body.len > 0) ": " else "",
            response.body,
        });
        return FetchError.HttpError;
    }
    if (key.query == .path_exists) return cacheSha(ctx.sha_cache, key, key.ref);

    const answer = commitInResponse(allocator, key.platform, response.body) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.UnexpectedResponse => {
            std.log.err("{s} API error: expected a commit in the response for {s}: {s}", .{
                platform_name,
                request.url,
                response.body[0..@min(response.body.len, 1000)],
            });
            return FetchError.HttpError;
        },
    };
    const sha = answer orelse {
        try cacheAnswer(ctx.sha_cache, key, null);
        return FetchError.NotFound;
    };
    if (keeps_between_runs) try writeLastChange(allocator, ctx, key, sha);
    return cacheSha(ctx.sha_cache, key, sha);
}

/// GitHub also answers 403 for a repository it blocks or a token it rejects.
fn isRateLimit(body: []const u8) bool {
    return std.ascii.findIgnoreCase(body, "rate limit") != null;
}

/// Returns the cache's copy of the SHA, which outlives the current file.
fn cacheSha(sha_cache: *ShaCache, key: ShaCacheKey, sha: []const u8) ![]const u8 {
    const owned_sha = try sha_cache.allocator.dupe(u8, sha);
    errdefer sha_cache.allocator.free(owned_sha);
    try cacheAnswer(sha_cache, key, owned_sha);
    return owned_sha;
}

/// Keeps a copy of the key. The answer itself has to be the cache's already.
fn cacheAnswer(sha_cache: *ShaCache, key: ShaCacheKey, answer: ?[]const u8) !void {
    const allocator = sha_cache.allocator;
    var owned_key = key;
    owned_key.repo = try allocator.dupe(u8, key.repo);
    errdefer allocator.free(owned_key.repo);
    owned_key.ref = try allocator.dupe(u8, key.ref);
    errdefer allocator.free(owned_key.ref);
    owned_key.path = try allocator.dupe(u8, key.path);
    errdefer allocator.free(owned_key.path);
    try sha_cache.put(owned_key, answer);
}

const max_file_bytes = 100_000_000;

const File = struct {
    name: []const u8,
    data: []const u8,
};

fn fetchFile(
    allocator: std.mem.Allocator,
    ctx: GlobalContext,
    platform: Platform,
    repo: []const u8,
    sha: []const u8,
    path: []const u8,
) !File {
    const io = ctx.io;
    const cache_dir = ctx.cache_dir;
    const name = try allocator.print("files/{s}/{s}/{s}/{s}", .{ repo, path, sha[0..1], sha[1..] });
    if (cache_dir.readFileAlloc(io, name, allocator, .limited(max_file_bytes)) catch null) |data| {
        return .{ .name = name, .data = data };
    }
    if (offline) return error.Offline;

    const url = switch (platform) {
        .github => try allocator.print(
            "https://raw.githubusercontent.com/{s}/{s}/{s}",
            .{ repo, sha, path },
        ),
        .gitlab => try allocator.print(
            "https://gitlab.com/{s}/-/raw/{s}/{s}",
            .{ repo, sha, path },
        ),
        .codeberg => try allocator.print(
            "https://codeberg.org/{s}/raw/commit/{s}/{s}",
            .{ repo, sha, path },
        ),
    };
    const response = try ctx.hosts.send(allocator, .{ .url = url });
    if (response.status.class() != .success) {
        std.log.err("Failed to fetch file from {s}: HTTP {d} ({s})", .{
            url,
            @backingInt(response.status),
            @tagName(response.status),
        });
        return FetchError.HttpError;
    }

    const data = response.body;
    if (std.Io.Dir.path.dirnamePosix(name)) |dir| {
        try cache_dir.createDirPath(io, dir);
    }
    try cache_dir.writeFile(io, .{ .sub_path = name, .data = data });
    return .{ .name = name, .data = data };
}

fn removeFinalNewline(bytes: []const u8) []const u8 {
    if (bytes.len > 0 and bytes[bytes.len - 1] == '\n') {
        return bytes[0 .. bytes.len - 1];
    }
    return bytes;
}

fn normalizeWholeFile(bytes: []const u8, comment: Comment) []const u8 {
    var result = removeFinalNewline(bytes);
    switch (comment) {
        .json => {
            var lines = std.mem.splitScalar(u8, result, '\n');
            while (lines.next()) |line| {
                if (std.mem.eql(u8, line, "{")) {
                    result = result[line.ptr - result.ptr + line.len + 1 ..];
                    break;
                }
            } else {
                @panic("normalizeWholeFile: no opening '{' line found in json file");
            }

            var rlines = std.mem.splitBackwardsScalar(u8, result, '\n');
            while (rlines.next()) |line| {
                if (std.mem.eql(u8, line, "}")) {
                    result = result[0 .. line.ptr - result.ptr];
                    break;
                }
            } else {
                @panic("normalizeWholeFile: no closing '}' line found in json file");
            }

            result = std.mem.trimEnd(u8, result, "\n");
        },
        .line, .paired => {},
    }
    return result;
}

fn getLines(bytes: []const u8, start_line: usize, end_line: usize) []const u8 {
    const total_lines = std.mem.count(u8, bytes, "\n") + 1;
    if (start_line == end_line + 1) {
        if (start_line == total_lines + 1) return bytes[bytes.len..];

        var lines = std.mem.splitScalar(u8, bytes, '\n');
        var i: usize = 1;
        while (lines.next()) |line| : (i += 1) {
            if (i == start_line) {
                const offset = line.ptr - bytes.ptr;
                return bytes[offset..offset];
            }
        }
    }
    if (end_line > total_lines) {
        std.debug.panic(
            "Source file only has {d} lines, but the URL references lines {d}-{d}. " ++
                "The source file may have changed — update the line numbers in the copyv tag.\n",
            .{ total_lines, start_line, end_line },
        );
    }

    var start: usize = undefined;
    var end: usize = undefined;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var i: usize = 1;

    while (lines.next()) |line| : (i += 1) {
        if (i == start_line) {
            start = line.ptr - bytes.ptr;
        }
        if (i == end_line) {
            end = line.ptr - bytes.ptr + line.len;
        }
    }

    return bytes[start..end];
}

test "getLines returns empty bytes for a deleted range" {
    const bytes = "one\ntwo\nthree";
    const empty_middle = getLines(bytes, 2, 1);
    const empty_at_end = getLines(bytes, 4, 3);

    try std.testing.expectEqual(@intFromPtr(bytes.ptr + 4), @intFromPtr(empty_middle.ptr));
    try std.testing.expectEqual(@intFromPtr(bytes.ptr + bytes.len), @intFromPtr(empty_at_end.ptr));
    try std.testing.expectEqual(0, empty_middle.len);
    try std.testing.expectEqual(0, empty_at_end.len);
}

fn skipToEndLine(
    fc: *FileContext,
    lines: *std.mem.SplitIterator(u8, .scalar),
    indent: Indent,
) []const u8 {
    var nesting: usize = 0;
    fc.line_number += 1;

    return while (lines.next()) |line| : (fc.line_number += 1) {
        if (!mightMatchTag(line)) continue;

        const maybe_match = matchesTag(fc, line);
        if (maybe_match) |match| {
            if (!std.mem.eql(u8, match.indent, indent.start_chars)) continue;

            var args = std.mem.tokenizeAny(u8, tagPayload(match, line), line_whitespace);
            const first = args.next() orelse continue;
            if (std.mem.eql(u8, first, "end")) {
                if (nesting == 0) break line;
                nesting -= 1;
            } else if (std.mem.startsWith(u8, first, "https://")) {
                var commands: ActionCommands = .{};
                while (args.next()) |command| _ = commands.read(command);
                // Conflicting commands are an error on a tag that copyv acts on,
                // but this one is part of the copied text. Of those commands,
                // only `begin` implies an `end`: `get freeze` was once how to
                // write a pending tag.
                const opens_slice = if (commands.action()) |action| action.opensSlice() else |_| commands.begin;
                if (opens_slice) nesting += 1;
            }
        }
    } else {
        std.debug.panic(
            "{s}[{d}]: Expected copyv: end, but instead reached end of file\n",
            .{
                fc.name,
                fc.line_number,
            },
        );
    };
}

const OutsideLines = struct {
    fc: FileContext,
    lines: std.mem.SplitIterator(u8, .scalar),
    discontinuity: bool = false,
    include_tags_and_blanks: bool = false,

    pub fn next(self: *OutsideLines) ?[]const u8 {
        self.discontinuity = false;
        while (self.lines.next()) |line| {
            defer self.fc.line_number += 1;
            if (mightMatchTag(line)) {
                if (matchesTag(&self.fc, line)) |match| {
                    if (parseTag(&self.fc, match, line)) |tag| {
                        if (tag.action.opensSlice()) {
                            _ = skipToEndLine(&self.fc, &self.lines, tag.indent);
                        }
                    }
                    if (self.include_tags_and_blanks) return line;
                    self.discontinuity = true;
                    continue;
                }
            }
            if (self.include_tags_and_blanks or std.mem.findNone(u8, line, line_whitespace) != null) return line;
        }
        return null;
    }
};

/// The style of the file's own lines, as far as they establish one. Where
/// they do not, slices keep their source's style rather than being converted
/// to a guess.
fn detectOutsideIndent(fc: FileContext, bytes: []const u8) Indent {
    const outside = OutsideLines{ .fc = fc, .lines = std.mem.splitScalar(u8, bytes, '\n') };
    return indent_module.detectConclusiveStyle(indentContext(&fc), outside);
}

/// The style a slice is written in. A style its setting names comes first,
/// then, except under `theirs`, what the file's lines outside slices show.
/// `fallback` settles the rest: the source's style, or under `ours` the
/// slice's own.
fn destinationIndent(settings: Indent, outside: Indent, fallback: Indent) Indent {
    var result = settings;
    const file_style: Indent = if (settings.setting == .theirs) .{} else outside;
    result.char = settings.setting.char() orelse file_style.char orelse fallback.char;
    result.width = settings.setting.width() orelse file_style.width orelse fallback.width;
    result.start_width = indent_module.getIndentStart(settings.start_chars, result.width.?);
    return result;
}

fn needsOwnStyle(settings: Indent, outside: Indent) bool {
    return settings.enabled and settings.setting == .ours and
        (outside.char == null or outside.width == null);
}

/// The style an `ours` slice takes where the file's lines outside slices show
/// none.
///
/// An existing slice keeps the style it is in, which a formatter may have
/// chosen. That style is read per slice and checked against the slice's base,
/// not detected across the file's slices: neighbouring slices can each be in
/// another style, and unchecked detection over slice bodies is too easily
/// wrong to convert local text by.
///
/// A slice being created has no style yet, and nothing local that a wrong
/// guess could damage. It takes the file's style with slices included, then
/// the file type default.
fn ownStyle(
    allocator: std.mem.Allocator,
    fc: *FileContext,
    lines: std.mem.SplitIterator(u8, .scalar),
    current_line: []const u8,
    action: Action,
    indent: Indent,
    base_bytes: []const u8,
    source: Indent,
) !Indent {
    if (action == .get) {
        const context = indentContext(fc);
        const file = indent_module.detectConclusiveStyleOfText(context, lines.buffer);
        return .{ .char = file.char orelse context.file_type.char, .width = file.width orelse context.file_type.width };
    }

    var ahead = lines;
    const line_number = fc.line_number;
    defer fc.line_number = line_number;
    const current_slice = try eol_module.canonicalize(allocator, readLocalSlice(fc, &ahead, current_line, indent).body);

    const as_source = destinationIndent(withIndentSetting(indent, .ours), fc.outside_indent, source);
    var unreported_suspicious: std.ArrayList(usize) = .empty;
    const base: FormattedBase = .{
        .bytes = base_bytes,
        .source = source,
        .previous_setting = indent.setting,
        .destination = as_source,
        .indented = try matchIndent(allocator, fc, base_bytes, as_source, source, &unreported_suspicious),
    };
    return (try detectLocalFormat(allocator, fc, current_slice, base)).destination;
}

/// A source revision as it is written into the destination under the
/// current rules.
const FormattedBase = struct {
    /// The slice's text in the source.
    bytes: []const u8,
    source: Indent,
    previous_setting: IndentSetting,
    destination: Indent,
    indented: []const u8,
};

/// How the local copy of a slice is formatted: the style and position it is
/// in, and the base as it would read in that format.
const LocalFormat = struct {
    destination: Indent,
    base: []const u8,
};

/// The local copy is normally the base as we would format it today plus local
/// edits, but it may be in another style: the rules may have changed since it
/// was written, and a body can be reformatted by hand or by a formatter.
/// Use the body as evidence for how the base was formatted. The `ours` policy
/// also uses this result to choose the destination.
fn detectLocalFormat(
    allocator: std.mem.Allocator,
    fc: *const FileContext,
    current_slice: []const u8,
    base: FormattedBase,
) !LocalFormat {
    var local: LocalFormat = .{ .destination = base.destination, .base = base.indented };

    if (!base.destination.enabled or std.mem.eql(u8, current_slice, base.indented)) return local;

    // Moving a tag can leave the entire body at its former column. Accept
    // that explanation only when it reproduces the local text exactly.
    if (sameIgnoringIndent(current_slice, base.indented)) {
        var positioned = base.destination;
        positioned.start_width = null;
        indent_module.detect(indentContext(fc), &positioned, current_slice);
        if (!std.mem.eql(u8, positioned.start_chars, base.destination.start_chars)) {
            var suspicious: std.ArrayList(usize) = .empty;
            const at_position = try matchIndent(allocator, fc, base.bytes, positioned, base.source, &suspicious);
            if (std.mem.eql(u8, current_slice, at_position)) return .{ .destination = positioned, .base = at_position };
        }
    }

    // One moved statement can look like a change of style in a short slice.
    // Compare formats of the pinned source against the surviving local lines
    // before using any candidate to convert local edits.
    const local_context = indentContext(fc);
    var unreported_suspicious: std.ArrayList(usize) = .empty;
    const at_root = destinationIndent(.{}, .{}, base.destination);
    const relative = try matchIndent(allocator, fc, current_slice, at_root, base.destination, &unreported_suspicious);
    var observed = indent_module.detectConclusiveStyleOfText(local_context, relative);
    if (observed.char == '\t') observed.width = base.destination.width;
    // A formatter or an earlier version of copyv will nearly always have used
    // tabs or a common width. Include styles from the source, the body and
    // the previous tag so a short slice can still have an unusual width.
    const common_space_widths = indent_module.common_space_widths;
    var candidates: [4 + common_space_widths.len]Indent = undefined;
    candidates[0] = observed;
    candidates[1] = .{ .char = base.source.char, .width = base.source.width };
    candidates[2] = .{ .char = '\t', .width = base.source.width };
    candidates[3] = destinationIndent(.{ .setting = base.previous_setting }, fc.outside_indent, base.source);
    for (common_space_widths, candidates[4..]) |width, *candidate| candidate.* = .{ .char = ' ', .width = width };
    var local_lines = try linesByContent(allocator, current_slice);
    defer local_lines.deinit(allocator);
    // When the body already shows the requested style, one statement moved to
    // a different depth is insufficient evidence to reindent every local edit.
    const current_score = try sharedLineCount(allocator, local_lines, base.indented);
    var most_shared = current_score + @intFromBool(sameStyle(observed, base.destination));
    const own_steps = indentStepCount(current_slice, indentStepSizes(base.indented));
    for (candidates, 0..) |style, i| {
        if (style.char == null or sameStyle(style, base.destination) or containsStyle(candidates[0..i], style)) continue;
        const candidate = destinationIndent(.{ .start_chars = base.destination.start_chars }, .{}, style);
        const candidate_base = try matchIndent(allocator, fc, base.bytes, candidate, base.source, &unreported_suspicious);
        if (std.mem.eql(u8, current_slice, candidate_base)) return .{ .destination = candidate, .base = candidate_base };
        // A local edit can move lines to where another width would have put
        // them: a block wrapped in a new condition sits where twice the width
        // would, and one taken out of a condition where half would. Such lines
        // are shared with that candidate, but the body still steps in the way
        // the style it is really in does.
        if (indentStepCount(current_slice, indentStepSizes(candidate_base)) <= own_steps) continue;
        const shared = try sharedLineCount(allocator, local_lines, candidate_base);
        if (shared > most_shared) {
            most_shared = shared;
            local = .{ .destination = candidate, .base = candidate_base };
        }
    }
    return local;
}

/// Re-expresses the local copy in the style its base is formatted to today,
/// changing nothing but indentation. Returns null when there is nothing to
/// change: the copy is already in that style, or its style cannot be told.
fn reindentLocal(
    allocator: std.mem.Allocator,
    fc: *const FileContext,
    begin_line_number: usize,
    current_slice: []const u8,
    base: FormattedBase,
) !?[]const u8 {
    const local = try detectLocalFormat(allocator, fc, current_slice, base);
    if (std.mem.eql(u8, current_slice, local.base)) return base.indented;
    if (sameStyle(local.destination, base.destination)) return null;

    var unreported_suspicious: std.ArrayList(usize) = .empty;
    const converted = try matchIndent(allocator, fc, current_slice, base.destination, local.destination, &unreported_suspicious);
    const reindented = try withBaseLines(allocator, current_slice, converted, local.base, base.indented);
    if (std.mem.eql(u8, reindented, current_slice)) return null;
    if (!sameIgnoringIndent(reindented, current_slice)) {
        std.log.warn("{s}[{d}]: Leaving indentation untouched: reindenting would change more than leading whitespace", .{
            fc.name,
            begin_line_number,
        });
        return null;
    }
    return reindented;
}

/// Returns `converted`, the local copy converted to another style, with every
/// line the local copy shares with its base taken from the base in that style.
///
/// Converting text from one style to another has to guess at lines such as
/// aligned continuations, and does not always guess the way back. The base in
/// the new style is formatted straight from the source, so only the lines of
/// local edits are left to the conversion.
fn withBaseLines(
    allocator: std.mem.Allocator,
    current_slice: []const u8,
    converted: []const u8,
    local_base: []const u8,
    reindented_base: []const u8,
) ![]const u8 {
    if (std.mem.count(u8, local_base, "\n") != std.mem.count(u8, reindented_base, "\n") or
        std.mem.count(u8, current_slice, "\n") != std.mem.count(u8, converted, "\n")) return converted;

    // Null where equal lines of the base in the local style differ in the
    // other, leaving no single answer for a local line that reads the same.
    var reindented_by_local: std.StringHashMapUnmanaged(?[]const u8) = .empty;
    defer reindented_by_local.deinit(allocator);
    var local_lines = std.mem.splitScalar(u8, local_base, '\n');
    var reindented_lines = std.mem.splitScalar(u8, reindented_base, '\n');
    while (local_lines.next()) |local_line| {
        const reindented_line = reindented_lines.next().?;
        const entry = try reindented_by_local.getOrPut(allocator, local_line);
        if (!entry.found_existing) {
            entry.value_ptr.* = reindented_line;
        } else if (entry.value_ptr.*) |known| {
            if (!std.mem.eql(u8, known, reindented_line)) entry.value_ptr.* = null;
        }
    }

    var output = try std.ArrayList(u8).initCapacity(allocator, converted.len);
    var current_lines = std.mem.splitScalar(u8, current_slice, '\n');
    var converted_lines = std.mem.splitScalar(u8, converted, '\n');
    while (current_lines.next()) |current_line| {
        const converted_line = converted_lines.next().?;
        const from_base = reindented_by_local.get(current_line) orelse null;
        try output.appendSlice(allocator, from_base orelse converted_line);
        if (current_lines.peek() != null) try output.append(allocator, '\n');
    }
    return output.items;
}

fn withoutIndent(line: []const u8) []const u8 {
    return std.mem.trimStart(u8, line, " \t");
}

fn sameIgnoringIndent(a: []const u8, b: []const u8) bool {
    var a_lines = std.mem.splitScalar(u8, a, '\n');
    var b_lines = std.mem.splitScalar(u8, b, '\n');
    while (a_lines.next()) |a_line| {
        const b_line = b_lines.next() orelse return false;
        if (!std.mem.eql(u8, withoutIndent(a_line), withoutIndent(b_line))) return false;
    }
    return b_lines.next() == null;
}

fn sameStyle(a: Indent, b: Indent) bool {
    return a.char == b.char and a.width == b.width;
}

fn containsStyle(styles: []const Indent, style: Indent) bool {
    for (styles) |other| {
        if (sameStyle(style, other)) return true;
    }
    return false;
}

const LinesByContent = std.StringHashMapUnmanaged(?[]const u8);

/// Lines that occur at several depths, such as closing braces, cannot tell
/// which occurrence in the base corresponds to one in the local copy.
fn linesByContent(allocator: std.mem.Allocator, bytes: []const u8) !LinesByContent {
    var by_content: LinesByContent = .empty;
    errdefer by_content.deinit(allocator);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const content = withoutIndent(line);
        if (content.len == 0) continue;
        const entry = try by_content.getOrPut(allocator, content);
        if (!entry.found_existing) {
            entry.value_ptr.* = line;
        } else if (entry.value_ptr.*) |known| {
            if (!std.mem.eql(u8, known, line)) entry.value_ptr.* = null;
        }
    }
    return by_content;
}

fn sharedLineCount(allocator: std.mem.Allocator, local: LinesByContent, formatted_base: []const u8) !usize {
    var base = try linesByContent(allocator, formatted_base);
    defer base.deinit(allocator);
    var shared: usize = 0;
    var it = base.iterator();
    while (it.next()) |entry| {
        const base_line = entry.value_ptr.* orelse continue;
        const local_line = (local.get(entry.key_ptr.*) orelse null) orelse continue;
        shared += @intFromBool(std.mem.eql(u8, local_line, base_line));
    }
    return shared;
}

/// The steps by which a text indents: for each line indented further than the
/// line before it, the number of characters further.
const IndentSteps = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    previous: ?usize = null,

    fn init(bytes: []const u8) IndentSteps {
        return .{ .lines = std.mem.splitScalar(u8, bytes, '\n') };
    }

    fn next(self: *IndentSteps) ?usize {
        while (self.lines.next()) |line| {
            const content = withoutIndent(line);
            if (content.len == 0) continue;
            const indent = line.len - content.len;
            defer self.previous = indent;
            const previous = self.previous orelse continue;
            if (indent > previous) return indent - previous;
        }
        return null;
    }
};

const IndentStepSizes = std.bit_set.Integer(64);

/// The sizes of the steps `bytes` indents by. Four spaces a level gives
/// steps of four, and tabs give steps of one.
fn indentStepSizes(bytes: []const u8) IndentStepSizes {
    var sizes: IndentStepSizes = .empty;
    var steps = IndentSteps.init(bytes);
    while (steps.next()) |step| {
        if (step < IndentStepSizes.bit_length) sizes.set(step);
    }
    return sizes;
}

/// How many of the steps `bytes` indents by are of one of `sizes`.
fn indentStepCount(bytes: []const u8, sizes: IndentStepSizes) usize {
    var count: usize = 0;
    var steps = IndentSteps.init(bytes);
    while (steps.next()) |step| {
        count += @intFromBool(step < IndentStepSizes.bit_length and sizes.isSet(step));
    }
    return count;
}

fn indentContext(fc: *const FileContext) indent_module.Context {
    return .{
        .file_type = switch (fc.type_info.indent) {
            .off => .{ .width = 2, .char = ' ' },
            .default => |default| default,
        },
        .debug = fc.debug_indent,
        .name = fc.name,
        .line_number = fc.line_number,
    };
}

fn matchIndent(
    allocator: std.mem.Allocator,
    fc: *const FileContext,
    bytes: []const u8,
    desired: Indent,
    current: Indent,
    suspicious_lines: *std.ArrayList(usize),
) ![]const u8 {
    if (!desired.enabled or (desired.width == current.width and desired.char == current.char and
        std.mem.eql(u8, desired.start_chars, current.start_chars))) return bytes;
    var output = try std.ArrayList(u8).initCapacity(allocator, bytes.len);
    try indent_module.match(allocator, indentContext(fc), &output, bytes, desired, current, suspicious_lines);
    return output.items;
}

test "destination evidence excludes directives and complete slices, including nested slices" {
    const fc = FileContext{
        .name = "test.js",
        .type_info = file_type_info_map.get(".js").?,
        .line_number = 1,
        .settings = .{},
        .debug_indent = .off,
        .eol = .lf,
    };
    const url = "https://example.com/source";
    const slices = "  // copyv: indent on\n" ++
        "// copyv: " ++ url ++ " begin\n" ++
        "// copyv: " ++ url ++ " indent 4 freeze\n" ++
        repeat("\tfrozen();\n", 12) ++ "// copyv: end\n" ++
        repeat("\ttracked();\n", 12) ++ "// copyv: end\n" ++
        "  // copyv: " ++ url ++ " get\n";
    const flat = "flat();\r\n \t\r\n";
    const local = repeat("root();\n    nested();\n", 6);
    try std.testing.expectEqual(@as(?usize, null), detectOutsideIndent(fc, slices ++ flat).width);
    for ([_][]const u8{ slices ++ local, local ++ slices }) |bytes| {
        const outside = detectOutsideIndent(fc, bytes);
        try std.testing.expectEqual(' ', outside.char.?);
        try std.testing.expectEqual(4, outside.width.?);
    }
    // Shifts across a slice are not evidence, and without evidence there is
    // no style to convert to: not even the file type default.
    const gap = "root();\n" ++ slices ++ "    nested();\n";
    for ([_][]const u8{ repeat(gap, 4), repeat("flat();\n", 1000) ++ "    one();\n" }) |bytes| {
        const outside = detectOutsideIndent(fc, bytes);
        try std.testing.expectEqual(@as(?u8, null), outside.char);
        try std.testing.expectEqual(@as(?usize, null), outside.width);
    }
}

const TestHarness = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    sha_cache: ShaCache,
    env: std.process.Environ.Map,
    hosts: Hosts,
    unmigrated: usize,

    fn init(harness: *TestHarness) void {
        harness.* = .{
            .tmp = std.testing.tmpDir(.{}),
            .arena = .init(std.testing.allocator),
            .sha_cache = .init(std.testing.allocator),
            .env = .init(std.testing.allocator),
            .hosts = .{ .client = .{ .allocator = std.testing.allocator, .io = std.testing.io } },
            .unmigrated = 0,
        };
    }

    fn deinit(harness: *TestHarness) void {
        harness.hosts.client.deinit();
        harness.env.deinit();
        harness.sha_cache.deinit();
        harness.arena.deinit();
        harness.tmp.cleanup();
    }

    /// The options of a regular update. The files and the cache share a
    /// directory.
    fn context(harness: *TestHarness) GlobalContext {
        return .{
            .arena = &harness.arena,
            .io = std.testing.io,
            .environ = &harness.env,
            .cache_dir = harness.tmp.dir,
            .sha_cache = &harness.sha_cache,
            .hosts = &harness.hosts,
            .platform_filter = .{},
            .use_gitignore = false,
            .update_mode = .all,
            .unmigrated = &harness.unmigrated,
        };
    }
};

const test_old_sha = "1111111111111111111111111111111111111111";
const test_new_sha = "2222222222222222222222222222222222222222";
const test_url = "https://github.com/example/repo/blob/";

fn expectRefresh(
    file: []const u8,
    old_source: []const u8,
    new_source: []const u8,
    before: []const u8,
    after: []const u8,
) !void {
    const io = std.testing.io;
    var harness: TestHarness = undefined;
    harness.init();
    defer harness.deinit();
    const tmp = &harness.tmp;
    const sha_cache = &harness.sha_cache;
    const ctx = harness.context();

    const cache = "files/example/repo/src/";
    try tmp.dir.createDirPath(io, cache ++ "1");
    try tmp.dir.createDirPath(io, cache ++ "2");
    try tmp.dir.writeFile(io, .{ .sub_path = cache ++ "1/" ++ test_old_sha[1..], .data = old_source });
    try tmp.dir.writeFile(io, .{ .sub_path = cache ++ "2/" ++ test_new_sha[1..], .data = new_source });
    try sha_cache.put(.{ .platform = .github, .repo = "example/repo", .ref = "HEAD" }, test_new_sha);
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = before });
    for (0..2) |_| {
        try updateFile(ctx, tmp.dir, file);
        const result = try tmp.dir.readFileAlloc(io, file, std.testing.allocator, .limited(4096));
        defer std.testing.allocator.free(result);
        try std.testing.expectEqualStrings(after, result);
    }
}

test "a preceding replacement in YAML ends before the selected key" {
    const opening = "tokens:\n  - name: EOF\n    id: 1\n";
    const last = "  - name: END\n";
    const inserted = "  - name: PLUS\n";
    try expectRefresh(
        "ruby.yml",
        "warnings:\n  - OLD\n" ++ opening ++ last ++ "flags:\n",
        "warnings:\n  - name: NEW\n    message: new\n" ++ opening ++ inserted ++ last ++ "flags:\n",
        "# copyv: " ++ test_url ++ test_old_sha ++ "/src#L3-L6 begin\n" ++ opening ++ last ++ "# copyv: end\n",
        "# copyv: " ++ test_url ++ test_new_sha ++ "/src#L4-L8 begin\n" ++ opening ++ inserted ++ last ++ "# copyv: end\n",
    );
}

test "an insertion before an unchanged macro is outside its slice" {
    const body = "#define get_token(read) token(read)\nstatic Token\ntoken(Read read)\n{ return read.current;\n}\n";
    try expectRefresh(
        "prolog.c",
        "/* previous */\n\n" ++ body,
        "/* previous */\n\n/* blobs */\nint blob(void);\n\n" ++ body,
        "// copyv: " ++ test_url ++ test_old_sha ++ "/src#L3-L7 begin\n" ++ body ++ "// copyv: end\n",
        "// copyv: " ++ test_url ++ test_new_sha ++ "/src#L6-L10 begin\n" ++ body ++ "// copyv: end\n",
    );
}

test "an indented partial function follows its documentation and keeps interior edits" {
    const opening = "    /*!\n    @brief scan a string literal\n    */\n";
    const old = "    int scan() {\n        return value;\n";
    const new = "    int scan() {\n        prepare();\n        return value;\n";
    const local = "/*!\n@brief scan a string literal\n*/\nint scan() {\n";
    try expectRefresh(
        "json.hpp",
        "class Lexer {\n" ++ opening ++ old ++ "    }\n};\n",
        "class Lexer {\n    /// scan helper\n    int helper();\n" ++ opening ++ new ++ "    }\n};\n",
        "// copyv: " ++ test_url ++ test_old_sha ++ "/src#L2-L6 begin\n" ++ local ++ "    return value;\n// copyv: end\n",
        "// copyv: " ++ test_url ++ test_new_sha ++ "/src#L4-L9 begin\n" ++ local ++ "    prepare();\n    return value;\n// copyv: end\n",
    );
}

test "a surviving first line excludes an adjacent helper even when the following lines change" {
    const opening = "void skip()\n{\n";
    const old = opening ++ "    advance();\n}\n";
    const new = "bool ready();\n" ++ opening ++ "    if (ready()) advance();\n}\n";
    try expectRefresh(
        "lexer.hpp",
        "int previous;\n" ++ old,
        "int previous;\n" ++ new,
        "// copyv: " ++ test_url ++ test_old_sha ++ "/src#L2-L5 begin\n" ++ old ++ "// copyv: end\n",
        "// copyv: " ++ test_url ++ test_new_sha ++ "/src#L3-L6 begin\n" ++ new["bool ready();\n".len..] ++ "// copyv: end\n",
    );
}

test "a single selected line survives an insertion at the beginning of its source" {
    try expectRefresh(
        "single.c",
        "selected\n",
        "before\nselected\n",
        "// copyv: " ++ test_url ++ test_old_sha ++ "/src#L1-L1 begin\nselected\n// copyv: end\n",
        "// copyv: " ++ test_url ++ test_new_sha ++ "/src#L2-L2 begin\nselected\n// copyv: end\n",
    );
}

test "lines added directly below a surviving last line join the slice" {
    const body = "first\nsecond\nthird\n";
    try expectRefresh(
        "append.c",
        body ++ "after\nmore\n",
        body ++ "fourth\nafter\nmore\n",
        "// copyv: " ++ test_url ++ test_old_sha ++ "/src#L1-L3 begin\n" ++ body ++ "// copyv: end\n",
        "// copyv: " ++ test_url ++ test_new_sha ++ "/src#L1-L4 begin\n" ++ body ++ "fourth\n// copyv: end\n",
    );
}

test "a slice just below the last hunk's context keeps its length" {
    const context = "one\ntwo\nthree\n";
    const body = "first\nsecond\nthird\nfourth\n";
    try expectRefresh(
        "below.c",
        "old\n" ++ context ++ body ++ "after\n",
        "new\nadded\n" ++ context ++ body ++ "after\n",
        "// copyv: " ++ test_url ++ test_old_sha ++ "/src#L5-L8 begin\n" ++ body ++ "// copyv: end\n",
        "// copyv: " ++ test_url ++ test_new_sha ++ "/src#L6-L9 begin\n" ++ body ++ "// copyv: end\n",
    );
}

test "a URL names a file, a directory or a repository, and only its commit is replaced" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const new = test_new_sha;
    const Case = struct { url: []const u8, repo: []const u8, ref: ?[]const u8, path: []const u8, updated: []const u8 };
    const cases = [_]Case{
        .{ .url = "https://github.com/o/r", .repo = "o/r", .ref = null, .path = "", .updated = "https://github.com/o/r/tree/" ++ new },
        .{ .url = "https://github.com/o/r/?tab=readme#usage", .repo = "o/r", .ref = null, .path = "", .updated = "https://github.com/o/r/tree/" ++ new ++ "?tab=readme#usage" },
        .{ .url = "https://github.com/o/blob/blob/main/blob/a", .repo = "o/blob", .ref = "main", .path = "blob/a", .updated = "https://github.com/o/blob/blob/" ++ new ++ "/blob/a" },
        .{ .url = "https://github.com/o/tree/tree/main", .repo = "o/tree", .ref = "main", .path = "", .updated = "https://github.com/o/tree/tree/" ++ new },
        .{ .url = "https://github.com/o/r/tree/main/a/b/", .repo = "o/r", .ref = "main", .path = "a/b", .updated = "https://github.com/o/r/tree/" ++ new ++ "/a/b/" },
        .{ .url = "https://github.com/o/r/blob/v1/a.md?plain=1#Links", .repo = "o/r", .ref = "v1", .path = "a.md", .updated = "https://github.com/o/r/blob/" ++ new ++ "/a.md?plain=1#Links" },
        .{ .url = "https://gitlab.com/g/sub/r", .repo = "g/sub/r", .ref = null, .path = "", .updated = "https://gitlab.com/g/sub/r/-/tree/" ++ new },
        .{ .url = "https://gitlab.com/g/sub/r/-/tree/main", .repo = "g/sub/r", .ref = "main", .path = "", .updated = "https://gitlab.com/g/sub/r/-/tree/" ++ new },
        .{ .url = "https://gitlab.com/g/r/-/blob/main/a.md?plain=1", .repo = "g/r", .ref = "main", .path = "a.md", .updated = "https://gitlab.com/g/r/-/blob/" ++ new ++ "/a.md?plain=1" },
        .{ .url = "https://codeberg.org/o/r", .repo = "o/r", .ref = null, .path = "", .updated = "https://codeberg.org/o/r/src/commit/" ++ new },
        .{ .url = "https://codeberg.org/o/r/src/branch/main/a", .repo = "o/r", .ref = "main", .path = "a", .updated = "https://codeberg.org/o/r/src/commit/" ++ new ++ "/a" },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.url});
        const source = try SourceUrl.parse(case.url);
        try std.testing.expectEqualStrings(case.repo, source.repo);
        try std.testing.expectEqualDeep(case.ref, source.ref);
        try std.testing.expectEqualStrings(case.path, source.path);
        try std.testing.expectEqualStrings(case.updated, try source.urlAt(arena.allocator(), new, source.fragment));
    }

    for ([_][]const u8{
        "https://",
        "https://github.com",
        "https://github.com/o",
        "https://github.com/o/",
        "https://github.com/o/r/tree/",
        "https://github.com/o/r/issues/1",
        "https://gitlab.com/g/r/-/issues/1",
        "https://example.com/o/r",
        "https://github.com/o/r/tree/main/../a",
        "https://github.com/../r",
    }) |url| try std.testing.expectError(error.UnsupportedUrl, SourceUrl.parse(url));
    for ([_][]const u8{
        "https://gitlab.com/g/r/tree/main/docs",
        "https://gitlab.com/g/sub/r/blob/main/a.md",
    }) |url| try std.testing.expectError(error.GitlabUrlWithoutSeparator, SourceUrl.parse(url));
    for ([_][]const u8{
        "https://gitlab.com/g/r.git",
        "https://github.com/o/r.git/tree/main",
    }) |url| try std.testing.expectError(error.GitSuffix, SourceUrl.parse(url));
    for ([_][]const u8{
        "https://github.com/o/r",
        "https://github.com/o/r/blob/main",
        "https://github.com/o/r/tree/main/a",
        "https://gitlab.com/g/r/-/tree/main/a",
        "https://codeberg.org/o/r/src/branch/main",
    }) |url| try std.testing.expectError(error.NotAFile, SourceUrl.parseFile(url));
    _ = try SourceUrl.parseFile("https://codeberg.org/o/r/src/branch/main/a#L1-L2");

    const long_branch = "a-branch-name-that-is-as-long-as-a-commit";
    try std.testing.expectEqual(null, (try SourceUrl.parse("https://github.com/o/r/tree/" ++ long_branch[0..40])).pin());
    try std.testing.expectEqualStrings(new, (try SourceUrl.parse("https://github.com/o/r/tree/" ++ new)).pin().?);
}

test "a sha-only tag takes no line numbers or indent, and its freeze needs a commit" {
    const pinned = "https://github.com/o/r/blob/" ++ test_old_sha ++ "/a";
    const Case = struct { tag: []const u8, err: ?TagError = null, filter: PlatformFilter = .{} };
    for ([_]Case{
        .{ .tag = pinned ++ " sha-only" },
        .{ .tag = pinned ++ " sha-only freeze" },
        .{ .tag = pinned ++ "#Links sha-only" },
        .{ .tag = pinned ++ "#L1-L2 sha-only", .err = error.UnexpectedLineNumbers },
        .{ .tag = pinned ++ "#L3 sha-only freeze", .err = error.UnexpectedLineNumbers },
        .{ .tag = pinned ++ " sha-only indent 4", .err = error.UnexpectedIndent },
        .{ .tag = pinned ++ " their-indent 4 sha-only", .err = error.UnexpectedIndent },
        .{ .tag = "https://github.com/o/r/tree/main/a sha-only" },
        .{ .tag = "https://github.com/o/r/tree/main/a sha-only freeze", .err = error.UnpinnedFreeze },
        .{ .tag = "https://github.com/o/r freeze sha-only", .err = error.UnpinnedFreeze },
        .{ .tag = "https://github.com/o/r sha-only freeze", .filter = .{ .github = false } },
        .{ .tag = "https://example.com/o/r sha-only", .err = error.UnsupportedUrl },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.tag});
        var buffer: [200]u8 = undefined;
        const line = try std.mem.print(&buffer, "// copyv: {s}", .{case.tag});
        var fc = FileContext{
            .dir = std.Io.Dir.cwd(),
            .name = "destination.js",
            .type_info = file_type_info_map.get(".js").?,
            .line_number = 1,
            .settings = .{},
            .debug_indent = .off,
            .eol = .lf,
        };
        const tag = parseTag(&fc, matchesTag(&fc, line).?, line).?;
        if (case.err) |err|
            try std.testing.expectError(err, shaOnlySource(tag, case.filter))
        else
            _ = try shaOnlySource(tag, case.filter);
    }
}

test "each query has its own URL on each host" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const github = "https://api.github.com/repos/o/r";
    const gitlab = "https://gitlab.com/api/v4/projects/g%2Fsub%2Fr/repository";
    const codeberg = "https://codeberg.org/api/v1/repos/o/r";
    const Case = struct { query: ShaQuery, platform: Platform, is_gitlab_file: bool = false, url: []const u8, method: std.http.Method = .GET };
    for ([_]Case{
        .{ .platform = .github, .query = .commit, .url = github ++ "/commits/main" },
        .{ .platform = .github, .query = .last_change, .url = github ++ "/commits?sha=main&path=c%2B%2B/a%20b&per_page=1" },
        .{ .platform = .github, .query = .path_exists, .url = github ++ "/contents/c%2B%2B/a%20b?ref=main", .method = .HEAD },
        .{ .platform = .gitlab, .query = .commit, .url = gitlab ++ "/commits/main" },
        .{ .platform = .gitlab, .query = .last_change, .url = gitlab ++ "/commits?ref_name=main&path=c%2B%2B/a%20b&per_page=1" },
        .{ .platform = .gitlab, .query = .path_exists, .url = gitlab ++ "/tree?path=c%2B%2B/a%20b&ref=main&per_page=1", .method = .HEAD },
        .{ .platform = .gitlab, .query = .path_exists, .is_gitlab_file = true, .url = gitlab ++ "/files/c%2B%2B%2Fa%20b?ref=main", .method = .HEAD },
        .{ .platform = .codeberg, .query = .commit, .url = codeberg ++ "/git/commits/main" },
        .{ .platform = .codeberg, .query = .last_change, .url = codeberg ++ "/commits?sha=main&path=c%2B%2B/a%20b&limit=1&stat=false&files=false&verification=false" },
        .{ .platform = .codeberg, .query = .path_exists, .url = codeberg ++ "/contents/c%2B%2B/a%20b?ref=main" },
    }) |case| {
        const key: ShaCacheKey = .{
            .query = case.query,
            .platform = case.platform,
            .repo = if (case.platform == .gitlab) "g/sub/r" else "o/r",
            .ref = "main",
            .path = "c++/a%20b",
            .is_gitlab_file = case.is_gitlab_file,
        };
        try std.testing.expectEqualStrings(case.url, try shaQueryUrl(arena.allocator(), key));
        try std.testing.expectEqual(case.method, shaQueryMethod(key));
    }
}

/// Answers each connection with the next response, keeps the start of the
/// request it got, and closes the connection whatever the response said.
fn serveResponses(server: *std.Io.net.Server, responses: []const []const u8, requests: [][]const u8, allocator: std.mem.Allocator) !void {
    const io = std.testing.io;
    for (responses, requests) |response, *request| {
        const stream = try server.accept(io);
        defer stream.close(io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        var head: std.ArrayList(u8) = .empty;
        while (!std.mem.endsWith(u8, head.items, "\r\n\r\n")) {
            try head.appendSlice(allocator, try reader.interface.takeDelimiterInclusive('\n'));
        }
        request.* = head.items;
        var write_buffer: [1024]u8 = undefined;
        var writer = stream.writer(io, &write_buffer);
        try writer.interface.writeAll(response);
        try writer.interface.flush();
    }
}

test "a request survives a closed connection, and its token stays with its host" {
    const io = std.testing.io;
    var harness: TestHarness = undefined;
    harness.init();
    defer harness.deinit();
    const allocator = harness.arena.allocator();
    var server_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer server_arena.deinit();

    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    // The server closes each connection after a response that keeps it alive,
    // so every request after the first starts on a connection that is gone.
    const ok = "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok";
    const responses = [_][]const u8{
        ok,
        "HTTP/1.1 301 Moved Permanently\r\nlocation: /renamed\r\ncontent-length: 4\r\n\r\ngone",
        try allocator.print("HTTP/1.1 302 Found\r\nlocation: http://localhost:{d}/elsewhere\r\ncontent-length: 0\r\n\r\n", .{port}),
        ok,
        "HTTP/1.1 301 Moved Permanently\r\nlocation: /renamed\r\n\r\n",
        "HTTP/1.1 404 Not Found\r\n\r\n",
    };
    var requests: [responses.len][]const u8 = undefined;
    var serving = try io.concurrent(serveResponses, .{ &server, &responses, &requests, server_arena.allocator() });
    defer serving.cancel(io) catch {};

    var request: Hosts.Request = .{
        .url = try allocator.print("http://127.0.0.1:{d}/first", .{port}),
        .authorization = "Bearer secret",
    };
    try std.testing.expectEqualStrings("ok", (try harness.hosts.send(allocator, request)).body);
    request.url = try allocator.print("http://127.0.0.1:{d}/second", .{port});
    try std.testing.expectEqualStrings("ok", (try harness.hosts.send(allocator, request)).body);
    request.method = .HEAD;
    try std.testing.expectEqual(.not_found, (try harness.hosts.send(allocator, request)).status);
    try serving.await(io);

    for (requests, [_]struct { line: []const u8, authorized: bool }{
        .{ .line = "GET /first ", .authorized = true },
        .{ .line = "GET /second ", .authorized = true },
        .{ .line = "GET /renamed ", .authorized = true },
        .{ .line = "GET /elsewhere ", .authorized = false },
        .{ .line = "HEAD /second ", .authorized = true },
        .{ .line = "HEAD /renamed ", .authorized = true },
    }) |got, expected| {
        errdefer std.debug.print("{s}", .{got});
        try std.testing.expect(std.mem.startsWith(u8, got, expected.line));
        try std.testing.expectEqual(expected.authorized, std.mem.find(u8, got, "Bearer secret") != null);
    }
}

test "a commit is read from one object or a list, and any other answer is an error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const sha = test_old_sha;
    try std.testing.expectEqualStrings(sha, (try commitInResponse(allocator, .github, "{\"sha\":\"" ++ sha ++ "\"}")).?);
    try std.testing.expectEqualStrings(sha, (try commitInResponse(allocator, .codeberg, "[{\"sha\":\"" ++ sha ++ "\"}]")).?);
    try std.testing.expectEqualStrings(sha, (try commitInResponse(allocator, .gitlab, "[{\"id\":\"" ++ sha ++ "\"}]")).?);
    try std.testing.expectEqual(null, try commitInResponse(allocator, .gitlab, "[]"));
    for ([_][]const u8{ "", "<html>", "null", "\"sha\"", "[1]", "{}", "{\"sha\":1}", "{\"sha\":\"main\"}", "{\"id\":\"" ++ sha ++ "\"}" }) |body| {
        try std.testing.expectError(error.UnexpectedResponse, commitInResponse(allocator, .github, body));
    }
    try std.testing.expect(isRateLimit("{\"message\":\"API rate limit exceeded for 192.0.2.1.\"}"));
    try std.testing.expect(isRateLimit("{\"message\":\"You have exceeded a secondary rate limit.\"}"));
    try std.testing.expect(!isRateLimit("{\"message\":\"Repository access blocked\"}"));
}

test "the last change up to a commit is kept between runs" {
    const ref = test_old_sha;
    const change = test_new_sha;
    const key: ShaCacheKey = .{ .query = .last_change, .platform = .github, .repo = "o/r", .ref = ref, .path = "A" };
    var harness: TestHarness = undefined;
    harness.init();
    defer harness.deinit();
    const tmp = &harness.tmp;
    const ctx = harness.context();
    const allocator = harness.arena.allocator();

    try std.testing.expectError(error.Offline, fetchSha(allocator, ctx, key));
    try writeLastChange(allocator, ctx, key, change);
    try std.testing.expectEqualStrings(change, (try readLastChange(allocator, ctx, key)).?);
    var other = key;
    other.path = "a";
    try std.testing.expectEqual(null, try readLastChange(allocator, ctx, other));
    other = key;
    other.platform = .codeberg;
    try std.testing.expectEqual(null, try readLastChange(allocator, ctx, other));

    // A damaged line is no answer.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = try lastChangesCacheName(allocator, key), .data = ref ++ " " ++ change[0..10] });
    try std.testing.expectEqual(null, try readLastChange(allocator, ctx, key));

    // Only the newest answers are kept, and each commit has one.
    var buffer: [40]u8 = undefined;
    for (0..kept_last_changes + 1) |i| {
        var numbered = key;
        numbered.ref = try std.mem.print(&buffer, "{d:0>40}", .{i});
        try writeLastChange(allocator, ctx, numbered, change);
        try writeLastChange(allocator, ctx, numbered, change);
    }
    for (0..kept_last_changes + 1) |i| {
        var numbered = key;
        numbered.ref = try std.mem.print(&buffer, "{d:0>40}", .{i});
        try std.testing.expectEqual(i > 0, try readLastChange(allocator, ctx, numbered) != null);
    }
    try std.testing.expectEqual(kept_last_changes, std.mem.count(u8, try readLastChanges(allocator, ctx, key), "\n"));
}

test "a sha-only tag that cannot be updated says why and stays as it is" {
    const log_level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = log_level;
    const io = std.testing.io;
    var harness: TestHarness = undefined;
    harness.init();
    defer harness.deinit();
    const tmp = &harness.tmp;
    const sha_cache = &harness.sha_cache;
    const allocator = harness.arena.allocator();
    var ctx = harness.context();

    const old = test_old_sha;
    const new = test_new_sha;
    const gone = "3333333333333333333333333333333333333333";
    const repo = "example/repo";
    const last_change: ShaCacheKey = .{ .query = .last_change, .platform = .github, .repo = repo, .ref = new };
    const at = struct {
        fn at(key: ShaCacheKey, ref: []const u8, path: []const u8) ShaCacheKey {
            var result = key;
            result.ref = ref;
            result.path = path;
            return result;
        }
    }.at;
    const commit: ShaCacheKey = .{ .platform = .github, .repo = repo, .ref = "HEAD" };
    const exists: ShaCacheKey = .{ .query = .path_exists, .platform = .github, .repo = repo, .ref = new };
    try sha_cache.put(commit, new);
    try sha_cache.put(at(commit, "main", ""), new);
    try sha_cache.put(at(commit, old, ""), old);
    try sha_cache.put(at(commit, gone, ""), null);
    try sha_cache.put(at(commit, "feature", ""), null);
    try sha_cache.put(at(last_change, new, "deleted"), new);
    try sha_cache.put(at(last_change, old, "deleted"), old);
    try sha_cache.put(at(exists, new, "deleted"), null);
    try sha_cache.put(at(last_change, new, "typo"), null);
    try sha_cache.put(at(exists, new, "typo"), null);
    try sha_cache.put(at(last_change, new, "src"), new);
    try sha_cache.put(at(last_change, gone, "src"), null);
    // The path is newer than the pin, so this is a change like any other.
    try sha_cache.put(at(last_change, old, "src"), null);
    try sha_cache.put(at(exists, new, "src"), new);

    const tree = "https://github.com/example/repo/tree/";
    const Case = struct { url: []const u8, update: ShaOnlyUpdate, warning: ?[]const u8 };
    const cases = [_]Case{
        .{
            .url = tree ++ old ++ "/deleted",
            .update = .{ .path_not_found = .{ .head = new, .last_change = new } },
            .warning = "deleted no longer exists upstream at " ++ new ++ ". " ++ new ++ " was the last commit to change it. Update or remove the tag, or add `freeze` to keep it.",
        },
        .{
            .url = tree ++ old ++ "/typo",
            .update = .{ .path_not_found = .{ .head = new } },
            .warning = "typo does not exist in example/repo at " ++ new ++ ".",
        },
        .{
            .url = tree ++ "main/typo",
            .update = .{ .path_not_found = .{ .head = new } },
            .warning = "typo does not exist in example/repo at " ++ new ++ ". If the branch's name contains `/`, use the URL of a commit instead.",
        },
        .{
            .url = tree ++ "feature/x/src",
            .update = .{ .ref_not_found = "feature" },
            .warning = "example/repo has no ref feature, or the repository is missing or private. If the branch's name contains `/`, use the URL of a commit instead.",
        },
        .{
            .url = tree ++ gone ++ "/src",
            .update = .{ .pin_not_found = gone },
            .warning = "Commit " ++ gone ++ " is not in example/repo, so changes since then cannot be found. Replace it with a branch or another commit.",
        },
        .{ .url = tree ++ old ++ "/src", .update = .{ .move_to = new }, .warning = null },
    };
    // A forced move stays put for the same reasons.
    for ([_]bool{ false, true }) |force_sha| {
        ctx.force_sha = force_sha;
        for (cases) |case| {
            errdefer std.debug.print("{s}, forced: {}\n", .{ case.url, force_sha });
            const source = try SourceUrl.parse(case.url);
            const update = try source.fetchUpdate(allocator, ctx);
            try std.testing.expectEqualDeep(case.update, update);
            try std.testing.expectEqualDeep(case.warning, try update.warning(allocator, source));
        }
    }

    const tag = "// copyv: " ++ tree;
    const pinned_tags = tag ++ old ++ "/deleted sha-only\n" ++ tag ++ old ++ "/typo sha-only\n" ++ tag ++ gone ++ "/src sha-only\n";
    const pending_tags = tag ++ "main/typo sha-only\n" ++ tag ++ "feature/x/src sha-only\n";
    const slices = "// copyv: https://github.com/example/repo/blob/feature/x/f.js\n" ++
        "// copyv: https://github.com/example/repo/blob/feature/x/f.js begin\nlocal();\n// copyv: end\n";
    // These need a host that is refusing requests.
    const unanswered = tag ++ "other/src sha-only\n// copyv: https://github.com/example/repo/blob/other/f.js\n";
    for ([_]struct { freeze: bool = false, force_sha: bool = false }{ .{}, .{ .freeze = true }, .{ .force_sha = true } }) |option| {
        ctx.freeze = option.freeze;
        ctx.force_sha = option.force_sha;
        for ([_]bool{ false, true }) |rate_limited| {
            harness.hosts.github_rate_limited = rate_limited;
            const file = if (rate_limited) pinned_tags ++ pending_tags ++ slices ++ unanswered else pinned_tags ++ pending_tags ++ slices;
            try tmp.dir.writeFile(io, .{ .sub_path = "destination.js", .data = file });
            try updateFile(ctx, tmp.dir, "destination.js");
            const result = try tmp.dir.readFileAlloc(io, "destination.js", std.testing.allocator, .limited(4096));
            defer std.testing.allocator.free(result);
            try std.testing.expectEqualStrings(file, result);
        }
    }
}

test "a sha-only tag follows a directory on GitLab and a path on Codeberg" {
    const io = std.testing.io;
    var harness: TestHarness = undefined;
    harness.init();
    defer harness.deinit();
    const tmp = &harness.tmp;
    const sha_cache = &harness.sha_cache;
    const ctx = harness.context();

    const old = test_old_sha;
    const new = test_new_sha;
    for ([_]struct { platform: Platform, repo: []const u8 }{
        .{ .platform = .gitlab, .repo = "g/sub/r" },
        .{ .platform = .codeberg, .repo = "o/r" },
    }) |host| {
        for ([_][]const u8{ "HEAD", "main" }) |ref| {
            try sha_cache.put(.{ .platform = host.platform, .repo = host.repo, .ref = ref }, new);
        }
        try sha_cache.put(.{ .query = .last_change, .platform = host.platform, .repo = host.repo, .ref = old, .path = "docs" }, old);
        try sha_cache.put(.{ .query = .last_change, .platform = host.platform, .repo = host.repo, .ref = new, .path = "docs" }, new);
        try sha_cache.put(.{ .query = .path_exists, .platform = host.platform, .repo = host.repo, .ref = new, .path = "docs" }, new);
    }

    const gitlab = "# copyv: https://gitlab.com/g/sub/r/-/tree/";
    const codeberg = "# copyv: https://codeberg.org/o/r/src/";
    try tmp.dir.writeFile(io, .{ .sub_path = "destination.py", .data = gitlab ++ old ++ "/docs sha-only\n" ++
        gitlab ++ "main/docs/?ref_type=heads sha-only\n" ++
        codeberg ++ "commit/" ++ old ++ "/docs sha-only\n" ++
        codeberg ++ "branch/main/docs sha-only\n" });
    for (0..2) |_| {
        try updateFile(ctx, tmp.dir, "destination.py");
        const result = try tmp.dir.readFileAlloc(io, "destination.py", std.testing.allocator, .limited(4096));
        defer std.testing.allocator.free(result);
        try std.testing.expectEqualStrings(gitlab ++ new ++ "/docs sha-only\n" ++
            gitlab ++ new ++ "/docs/ sha-only\n" ++
            repeat(codeberg ++ "commit/" ++ new ++ "/docs sha-only\n", 2), result);
    }
}

test "a GitLab tag drops ref_type when its branch is replaced with a commit" {
    const io = std.testing.io;
    var harness: TestHarness = undefined;
    harness.init();
    defer harness.deinit();
    const tmp = &harness.tmp;
    const sha_cache = &harness.sha_cache;
    var ctx = harness.context();
    const sha = test_new_sha;
    for ([_][]const u8{ "HEAD", "main" }) |ref| {
        try sha_cache.put(.{ .platform = .gitlab, .repo = "g/r", .ref = ref }, sha);
    }
    try sha_cache.put(.{ .query = .path_exists, .platform = .gitlab, .repo = "g/r", .ref = sha, .path = "f.js", .is_gitlab_file = true }, sha);
    try tmp.dir.createDirPath(io, "files/g/r/f.js/2");
    try tmp.dir.writeFile(io, .{ .sub_path = "files/g/r/f.js/2/" ++ sha[1..], .data = "one();\ntwo();\n" });

    const tag = "// copyv: https://gitlab.com/g/r/-/blob/";
    const end = "// copyv: end\n";
    for ([_]struct { before: []const u8, after: []const u8, freeze: bool = false }{
        .{ .before = "main/f.js?ref_type=heads#L1-2\n", .after = sha ++ "/f.js#L1-2 begin\none();\ntwo();\n" ++ end },
        .{ .before = "main/f.js?ref_type=heads\n", .after = sha ++ "/f.js freeze\none();\ntwo();\n" ++ end, .freeze = true },
        // A slice pinned with the parameter still in place loses it too.
        .{ .before = sha ++ "/f.js?ref_type=heads#L1-1 begin\none();\n" ++ end, .after = sha ++ "/f.js#L1-1 begin\none();\n" ++ end },
        .{ .before = "main/f.js?plain=1&ref_type=heads&x=2#L1-1\n", .after = sha ++ "/f.js?plain=1&x=2#L1-1 begin\none();\n" ++ end },
        .{ .before = "main/f.js?ref_type=heads sha-only\n", .after = sha ++ "/f.js sha-only\n" },
        .{ .before = "main/f.js?ref_type=heads&plain=1#Usage sha-only\n", .after = sha ++ "/f.js?plain=1#Usage sha-only freeze\n", .freeze = true },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.before});
        ctx.freeze = case.freeze;
        const before = try std.mem.concat(std.testing.allocator, u8, &.{ tag, case.before });
        defer std.testing.allocator.free(before);
        const after = try std.mem.concat(std.testing.allocator, u8, &.{ tag, case.after });
        defer std.testing.allocator.free(after);
        try tmp.dir.writeFile(io, .{ .sub_path = "destination.js", .data = before });
        try updateFile(ctx, tmp.dir, "destination.js");
        const result = try tmp.dir.readFileAlloc(io, "destination.js", std.testing.allocator, .limited(4096));
        defer std.testing.allocator.free(result);
        try std.testing.expectEqualStrings(after, result);
    }
}

test "a path from a URL is escaped for an API query without encoding it twice" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("a%20b/c%2B%2B/%5Bid%5D.ts", try escapeUrlPath(arena.allocator(), "a%20b/c++/[id].ts"));
}

test "a pending slice starts where its branch is, then follows the default branch" {
    const io = std.testing.io;
    var harness: TestHarness = undefined;
    harness.init();
    defer harness.deinit();
    const tmp = &harness.tmp;
    const sha_cache = &harness.sha_cache;
    const ctx = harness.context();

    const branch = test_old_sha;
    const head = test_new_sha;
    try sha_cache.put(.{ .platform = .github, .repo = "example/repo", .ref = "HEAD" }, head);
    try sha_cache.put(.{ .platform = .github, .repo = "example/repo", .ref = "release" }, branch);
    const cache = "files/example/repo/f.js/";
    try tmp.dir.createDirPath(io, cache ++ "1");
    try tmp.dir.createDirPath(io, cache ++ "2");
    try tmp.dir.writeFile(io, .{ .sub_path = cache ++ "1/" ++ branch[1..], .data = "one();\ntwo();\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = cache ++ "2/" ++ head[1..], .data = "zero();\none();\nthree();\n" });

    const tag = "// copyv: " ++ test_url;
    const end = "// copyv: end\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "destination.js", .data = tag ++ "release/f.js\n" ++ tag ++ "release/f.js#L1-L1 get\n" });
    for ([_][]const u8{
        tag ++ branch ++ "/f.js begin\none();\ntwo();\n" ++ end ++ tag ++ branch ++ "/f.js#L1-L1 begin\none();\n" ++ end,
        tag ++ head ++ "/f.js begin\nzero();\none();\nthree();\n" ++ end ++ tag ++ head ++ "/f.js#L2-L2 begin\none();\n" ++ end,
    }) |expected| {
        try updateFile(ctx, tmp.dir, "destination.js");
        const result = try tmp.dir.readFileAlloc(io, "destination.js", std.testing.allocator, .limited(4096));
        defer std.testing.allocator.free(result);
        try std.testing.expectEqualStrings(expected, result);
    }
}

test "a sha-only tag moves to the head commit when what it names has changed" {
    const io = std.testing.io;
    var harness: TestHarness = undefined;
    harness.init();
    defer harness.deinit();
    const tmp = &harness.tmp;
    const sha_cache = &harness.sha_cache;
    var ctx = harness.context();

    // A query missing from the cache fails the test instead of reaching a host.
    const old = test_old_sha;
    const new = test_new_sha;
    const branch = "3333333333333333333333333333333333333333";
    const repo = "example/repo";
    try sha_cache.put(.{ .platform = .github, .repo = repo, .ref = "HEAD" }, new);
    try sha_cache.put(.{ .platform = .github, .repo = repo, .ref = "release" }, branch);
    for ([_]struct { path: []const u8, old: []const u8, new: []const u8 }{
        .{ .path = "changed", .old = old, .new = new },
        .{ .path = "same", .old = old, .new = old },
        .{ .path = "f.js", .old = old, .new = new },
    }) |change| {
        try sha_cache.put(.{ .query = .last_change, .platform = .github, .repo = repo, .ref = old, .path = change.path }, change.old);
        try sha_cache.put(.{ .query = .last_change, .platform = .github, .repo = repo, .ref = new, .path = change.path }, change.new);
    }
    try sha_cache.put(.{ .query = .last_change, .platform = .github, .repo = repo, .ref = branch, .path = "changed" }, old);
    try sha_cache.put(.{ .query = .path_exists, .platform = .github, .repo = repo, .ref = new, .path = "changed" }, new);
    try sha_cache.put(.{ .query = .path_exists, .platform = .github, .repo = repo, .ref = branch, .path = "changed" }, branch);
    try sha_cache.put(.{ .query = .path_exists, .platform = .github, .repo = repo, .ref = new, .path = "f.js" }, new);
    // Without an answer for its last change, only a forced move succeeds.
    try sha_cache.put(.{ .platform = .github, .repo = repo, .ref = old }, old);
    try sha_cache.put(.{ .query = .path_exists, .platform = .github, .repo = repo, .ref = new, .path = "unasked" }, new);
    try sha_cache.put(.{ .query = .path_exists, .platform = .github, .repo = repo, .ref = new, .path = "same" }, new);
    try tmp.dir.createDirPath(io, "files/example/repo/f.js/1");
    try tmp.dir.createDirPath(io, "files/example/repo/f.js/2");
    try tmp.dir.writeFile(io, .{ .sub_path = "files/example/repo/f.js/1/" ++ old[1..], .data = "one();\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "files/example/repo/f.js/2/" ++ new[1..], .data = "two();\n" });
    for ([_][]const u8{ old, new }) |sha| {
        const dir = try std.fs.path.join(harness.arena.allocator(), &.{ "files/example/repo/still.js", sha[0..1] });
        try tmp.dir.createDirPath(io, dir);
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(harness.arena.allocator(), &.{ dir, sha[1..] }), .data = "one();\n" });
    }

    const url = "https://github.com/example/repo";
    const tree = "// copyv: " ++ url ++ "/tree/";
    const blob = "// copyv: " ++ url ++ "/blob/";
    const end = "// copyv: end\n";
    const frozen = tree ++ old ++ "/changed sha-only freeze\n";
    const pinned = tree ++ old ++ "/changed sha-only\n";
    // Each tag is a single line, so what is below it is read as usual.
    const slice = blob ++ old ++ "/f.js begin\none();\n" ++ end;
    const updated_slice = blob ++ new ++ "/f.js begin\ntwo();\n" ++ end;
    const still = blob ++ old ++ "/still.js begin\none();\n" ++ end;
    const nested = blob ++ old ++ "/f.js freeze\n" ++ frozen ++ pinned ++ "local();\n" ++ end;

    const Case = struct {
        file: []const u8,
        expected: ?[]const u8 = null,
        name: []const u8 = "destination.js",
        pinned: bool = false,
        migrate: bool = false,
        reindent: ?Reindent = null,
        freeze: bool = false,
        force_eol: ?Eol = null,
        force_sha: bool = false,
        update_mode: UpdateMode = .all,
        platform_filter: PlatformFilter = .{},
        rerange: ?Rerange = null,
    };
    const cases = [_]Case{
        .{ .file = pinned ++ slice, .expected = tree ++ new ++ "/changed sha-only\n" ++ updated_slice },
        .{ .file = tree ++ old ++ "/same sha-only\n" ++ slice, .expected = tree ++ old ++ "/same sha-only\n" ++ updated_slice },
        .{ .file = blob ++ old ++ "/f.js sha-only\n", .expected = blob ++ new ++ "/f.js sha-only\n" },
        .{ .file = tree ++ old ++ " sha-only\n", .expected = tree ++ new ++ " sha-only\n" },
        .{ .file = frozen ++ slice, .expected = frozen ++ updated_slice },
        .{ .file = nested },
        .{ .file = "// copyv: " ++ url ++ " sha-only\n", .expected = tree ++ new ++ " sha-only\n" },
        .{ .update_mode = .changed, .file = pinned, .expected = tree ++ new ++ "/changed sha-only\n" },
        .{ .platform_filter = .{ .github = false }, .file = pinned },
        // Everything around the commit stays as written.
        .{
            .file = "  /*  copyv:  " ++ url ++ "/tree/" ++ old ++ "/changed   sha-only  */ // note\r\nlocal();",
            .expected = "  /*  copyv:  " ++ url ++ "/tree/" ++ new ++ "/changed   sha-only  */ // note\r\nlocal();",
        },
        .{
            .name = "destination.json",
            .file = "{\n  \"$copyv\": \"" ++ url ++ "/tree/" ++ old ++ "/changed sha-only\",\n  \"a\": 1\n}\n",
            .expected = "{\n  \"$copyv\": \"" ++ url ++ "/tree/" ++ new ++ "/changed sha-only\",\n  \"a\": 1\n}\n",
        },
        // `--freeze` pins and freezes a pending tag, at the revision it names.
        .{
            .freeze = true,
            .file = tree ++ "release/changed sha-only\n/* copyv: " ++ url ++ " sha-only */\n" ++ pinned ++ frozen ++ slice,
            .expected = tree ++ branch ++ "/changed sha-only freeze\n/* copyv: " ++ url ++ "/tree/" ++ new ++ " sha-only freeze */\n" ++ pinned ++ frozen ++ slice,
        },
        .{ .pinned = true, .file = tree ++ "release/changed sha-only\n" ++ pinned ++ frozen ++ slice },
        .{ .pinned = true, .force_eol = .crlf, .file = pinned ++ frozen },
        .{ .migrate = true, .file = pinned ++ frozen ++ slice },
        .{ .reindent = .as_tagged, .file = pinned ++ frozen ++ slice },
        .{
            .rerange = .{ .range = .{ .start = 1, .end = 1 } },
            .file = pinned ++ frozen ++ blob ++ old ++ "/f.js#L1-L1 begin\none();\n" ++ end,
        },
        .{
            .force_sha = true,
            .file = tree ++ old ++ "/same sha-only\n" ++ tree ++ old ++ "/unasked sha-only\n" ++ tree ++ old ++ " sha-only\n" ++ frozen ++ slice,
            .expected = tree ++ new ++ "/same sha-only\n" ++ tree ++ new ++ "/unasked sha-only\n" ++ tree ++ new ++ " sha-only\n" ++ frozen ++ updated_slice,
        },
        // At the head, not even the path is looked up.
        .{ .force_sha = true, .file = tree ++ new ++ "/unknown sha-only\n" },
        .{ .force_sha = true, .file = nested },
        .{ .force_sha = true, .platform_filter = .{ .github = false }, .file = pinned },
        // The slice's content is the same at both commits.
        .{
            .force_sha = true,
            .update_mode = .changed,
            .file = tree ++ old ++ "/same sha-only\n" ++ still,
            .expected = tree ++ new ++ "/same sha-only\n" ++ still,
        },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        ctx.pinned = case.pinned;
        ctx.migrate = case.migrate;
        ctx.reindent = case.reindent;
        ctx.freeze = case.freeze;
        ctx.force_eol = case.force_eol;
        ctx.force_sha = case.force_sha;
        ctx.update_mode = case.update_mode;
        ctx.platform_filter = case.platform_filter;
        ctx.rerange = case.rerange;
        try tmp.dir.writeFile(io, .{ .sub_path = case.name, .data = case.file });
        // A second run finds nothing left to do.
        for (0..2) |_| {
            try updateFile(ctx, tmp.dir, case.name);
            const result = try tmp.dir.readFileAlloc(io, case.name, std.testing.allocator, .limited(4096));
            defer std.testing.allocator.free(result);
            try std.testing.expectEqualStrings(case.expected orelse case.file, result);
        }
    }

    // A pending branch tag is pinned where the branch is, and follows the
    // repository's head from there.
    ctx = harness.context();
    try tmp.dir.writeFile(io, .{ .sub_path = "destination.js", .data = tree ++ "release/changed sha-only\n" });
    for ([_][]const u8{ branch, new }) |sha| {
        try updateFile(ctx, tmp.dir, "destination.js");
        const result = try tmp.dir.readFileAlloc(io, "destination.js", std.testing.allocator, .limited(4096));
        defer std.testing.allocator.free(result);
        const expected = try std.mem.concat(std.testing.allocator, u8, &.{ tree, sha, "/changed sha-only\n" });
        defer std.testing.allocator.free(expected);
        try std.testing.expectEqualStrings(expected, result);
    }
}

test "rerange parses positive inclusive source lines" {
    try std.testing.expectEqual(SourceRange{ .start = 1, .end = 1 }, try SourceRange.parse("1"));
    try std.testing.expectEqual(SourceRange{ .start = 2, .end = 4 }, try SourceRange.parse("2-4"));
    for ([_][]const u8{ "", "0", "0-1", "2-1", "-1", "1-", "1-2-3", "L2", "1_0" }) |bad| {
        if (SourceRange.parse(bad)) |_| return error.ExpectedInvalidRange else |_| {}
    }
}

test "rerange splices pinned lines around local edits and protects edited edges" {
    const io = std.testing.io;
    var harness: TestHarness = undefined;
    harness.init();
    defer harness.deinit();
    const tmp = &harness.tmp;
    var ctx = harness.context();
    const source = "parent\n  first\n  middle\n  last\nend\n";
    const cache = "files/example/repo/src/1";
    try tmp.dir.createDirPath(io, cache);
    try tmp.dir.writeFile(io, .{ .sub_path = cache ++ "/" ++ test_old_sha[1..], .data = source });

    const tag = "// copyv: " ++ test_url ++ test_old_sha ++ "/src#L";
    const end = "// copyv: end\n";
    const narrow = tag ++ "2-L4 begin\n";
    const wide = tag ++ "1-L5 begin\n";
    const edited = "first(local)\n    extra\nlast(local)\n";
    const at_source = "  first(local)\n      extra\n  last(local)\n";
    const pending = "// copyv: " ++ test_url ++ "main/src\r\n";
    const frozen = pending ++ "/* copyv: https://gitlab.com/example/repo/-/blob/" ++ test_old_sha ++ "/src?q=1#L";
    const note = "   freeze */ // local note\r\n";
    const frozen_end = "/* copyv: end */";
    const other = "// copyv: " ++ test_url ++ test_old_sha ++ "/other.hpp#L3-L7 begin\nlocal text\n" ++ end;
    const another_src = "// copyv: " ++ test_url ++ test_old_sha ++ "/another/src#L3-L7 freeze\nfrozen text\n" ++ end;
    const nested_src = "// copyv: " ++ test_url ++ test_old_sha ++ "/dir/src?q=1#L";
    const nested = nested_src ++ "2-L4 begin\n" ++ edited ++ end;
    const nested_wide = nested_src ++ "1-L5 begin\nparent\n" ++ at_source ++ "end\n" ++ end;
    const whole = "// copyv: " ++ test_url ++ test_old_sha ++ "/whole begin\n" ++ other ++ end;
    const nested_cache = "files/example/repo/dir/src/1";
    try tmp.dir.createDirPath(io, nested_cache);
    try tmp.dir.writeFile(io, .{ .sub_path = nested_cache ++ "/" ++ test_old_sha[1..], .data = source });

    const Case = struct { request: []const u8, before: []const u8, after: ?[]const u8 = null, failure: ?anyerror = null };
    const cases = [_]Case{
        .{ .request = "1-5", .before = narrow ++ edited ++ end, .after = wide ++ "parent\n" ++ at_source ++ "end\n" ++ end },
        .{ .request = "2-4", .before = wide ++ "parent\n" ++ at_source ++ "end\n" ++ end, .after = narrow ++ edited ++ end },
        .{ .request = "3-5", .before = narrow ++ "first\nlocal a\nlocal b\nlast\n" ++ end, .after = tag ++ "3-L5 begin\nlocal a\nlocal b\nlast\nend\n" ++ end },
        .{ .request = "1-5", .before = narrow ++ "  first\n  middle\n  last\n" ++ end, .after = wide ++ "parent\n    first\n    middle\n    last\nend\n" ++ end },
        .{ .request = "3", .before = narrow ++ "first\nlast\n" ++ end, .after = tag ++ "3-L3 begin\n\n" ++ end },
        .{ .request = "1", .before = tag ++ "2-L1 begin\n\n" ++ end, .failure = error.NoMatchingSlice },
        .{ .request = "5", .before = narrow ++ "first\nmiddle\nlast\n" ++ end, .failure = error.NoMatchingSlice },
        .{ .request = "2-4", .before = narrow ++ edited ++ end, .after = narrow ++ edited ++ end },
        .{ .request = "3-4", .before = frozen ++ "2-4" ++ note ++ "first\r\nlocal\r\nlast\r\n" ++ frozen_end, .after = frozen ++ "3-4" ++ note ++ "local\r\nlast\r\n" ++ frozen_end },
        .{ .request = "3-4", .before = narrow ++ edited ++ end, .failure = error.EditedEdge },
        .{ .request = "2-3", .before = narrow ++ "first\nmiddle\nverylast\n" ++ end, .failure = error.EditedEdge },
        .{ .request = "5", .before = narrow ++ edited ++ end, .failure = error.NoMatchingSlice },
        .{ .request = "1-6", .before = narrow ++ edited ++ end, .failure = error.RangeOutsideSource },
        .{ .request = "1-5", .before = other ++ narrow ++ edited ++ end, .failure = error.AmbiguousSlices },
        .{ .request = "src:1-5", .before = narrow ++ edited ++ end ++ narrow ++ edited ++ end, .failure = error.AmbiguousSlices },
        .{ .request = "src:1-5", .before = another_src ++ nested, .failure = error.AmbiguousSlices },
        .{ .request = "dir/src:1-5", .before = another_src ++ nested, .after = another_src ++ nested_wide },
        .{ .request = "rc:1-5", .before = narrow ++ edited ++ end, .failure = error.NoMatchingSlice },
        .{ .request = "ir/src:1-5", .before = nested, .failure = error.NoMatchingSlice },
        .{ .request = "src:1-5", .before = other ++ narrow ++ edited ++ end, .after = other ++ wide ++ "parent\n" ++ at_source ++ "end\n" ++ end },
        .{ .request = "1-5", .before = whole ++ narrow ++ edited ++ end, .after = whole ++ wide ++ "parent\n" ++ at_source ++ "end\n" ++ end },
        .{ .request = "4-5", .before = narrow ++ "first\nmiddle\nlocal\n" ++ end, .after = tag ++ "4-L5 begin\nlocal\nend\n" ++ end },
        .{ .request = "1-5", .before = pending, .failure = error.NoMatchingSlice },
    };

    for (cases) |case| {
        ctx.rerange = try Rerange.parse(case.request);
        try tmp.dir.writeFile(io, .{ .sub_path = "test.c", .data = case.before });
        if (case.failure) |err| {
            try std.testing.expectError(err, updateFile(ctx, tmp.dir, "test.c"));
        } else {
            try updateFile(ctx, tmp.dir, "test.c");
            try updateFile(ctx, tmp.dir, "test.c");
        }
        const actual = try tmp.dir.readFileAlloc(io, "test.c", std.testing.allocator, .limited(4096));
        defer std.testing.allocator.free(actual);
        try std.testing.expectEqualStrings(case.after orelse case.before, actual);
    }
}

test "whole-file JSON expansion and refresh use the opening marker's column" {
    const old = "{\n  \"name\": \"old\",\n  \"rules\": {\n    \"first\": 1\n  }\n}\n";
    const new = "{\n  \"name\": \"new\",\n  \"rules\": {\n    \"second\": 2\n  }\n}\n";
    inline for (.{ "", "  " }) |indent| {
        const start = "{\n" ++ indent ++ "\"$copyv\": \"" ++ test_url;
        const end = indent ++ ",\"$$copyv\": \"end\"\n}\n";
        const old_file = start ++ test_old_sha ++ "/src begin\",\n" ++ indent ++ "\"name\": \"old\",\n" ++
            indent ++ "\"rules\": {\n" ++ indent ++ "  \"first\": 1\n" ++ indent ++ "}\n" ++ end;
        const new_file = start ++ test_new_sha ++ "/src begin\",\n" ++ indent ++ "\"name\": \"new\",\n" ++
            indent ++ "\"rules\": {\n" ++ indent ++ "  \"second\": 2\n" ++ indent ++ "}\n" ++ end;
        try expectRefresh("grammar.json", old, new, start ++ test_new_sha ++ "/src\"\n}\n", new_file);
        try expectRefresh("grammar.json", old, new, old_file, new_file);
    }
}

test "get and track follow each source's style and merge local edits across an upstream reindent" {
    const io = std.testing.io;
    var harness: TestHarness = undefined;
    harness.init();
    defer harness.deinit();
    const tmp = &harness.tmp;
    const sha_cache = &harness.sha_cache;
    const ctx = harness.context();

    const head = ShaCacheKey{ .platform = .github, .repo = "example/repo", .ref = "HEAD" };
    const old_sha = "1234567890123456789012345678901234567890";
    const new_sha = "2234567890223456789022345678902234567890";
    const url = "https://github.com/example/repo/blob/";
    const cache = "files/example/repo/";
    const base = "function f() {\n  start();\n  if (x) {\n    work();\n  }\n  if (y) {\n    finish();\n  }\n}\n";
    const incoming = "function f() {\n    start();\n    if (x) {\n        work();\n    }\n    if (y) {\n        done();\n    }\n}\n";
    const tabs = "function g() {\n\tg();\n}\n";
    try tmp.dir.createDirPath(io, cache ++ "f.js/1");
    try tmp.dir.createDirPath(io, cache ++ "f.js/2");
    try tmp.dir.createDirPath(io, cache ++ "g.js/1");
    try tmp.dir.writeFile(io, .{ .sub_path = cache ++ "f.js/1/" ++ old_sha[1..], .data = base });
    try tmp.dir.writeFile(io, .{ .sub_path = cache ++ "f.js/2/" ++ new_sha[1..], .data = incoming });
    try tmp.dir.writeFile(io, .{ .sub_path = cache ++ "g.js/1/" ++ old_sha[1..], .data = tabs });

    const other_frozen = "const local = 0;\n  // copyv: " ++ url ++ old_sha ++ "/g.js freeze\n" ++
        "  function g() {\n  \tg();\n  }\n  // copyv: end\n";
    inline for (.{ "", " indent 2" }) |command| {
        try sha_cache.put(head, old_sha);
        const path = "destination.js";
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = other_frozen ++ "// copyv: " ++ url ++ old_sha ++ "/f.js" ++ command ++ "\n" });
        try updateFile(ctx, tmp.dir, path);

        const old_tag = "// copyv: " ++ url ++ old_sha ++ "/f.js" ++ command ++ " begin\n";
        const new_tag = "// copyv: " ++ url ++ new_sha ++ "/f.js" ++ command ++ " begin\n";
        const after_get = try tmp.dir.readFileAlloc(io, path, std.testing.allocator, .limited(4096));
        defer std.testing.allocator.free(after_get);
        try std.testing.expectEqualStrings(other_frozen ++ old_tag ++ base ++ "// copyv: end\n", after_get);

        const edited = try std.mem.replaceOwned(u8, std.testing.allocator, after_get, "work();", "work(local);");
        defer std.testing.allocator.free(edited);
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = edited });
        try sha_cache.put(head, new_sha);
        const expected_body = if (command.len == 0)
            "function f() {\n    start();\n    if (x) {\n        work(local);\n    }\n    if (y) {\n        done();\n    }\n}\n"
        else
            "function f() {\n  start();\n  if (x) {\n    work(local);\n  }\n  if (y) {\n    done();\n  }\n}\n";
        for (0..2) |_| {
            try updateFile(ctx, tmp.dir, path);
            const result = try tmp.dir.readFileAlloc(io, path, std.testing.allocator, .limited(4096));
            defer std.testing.allocator.free(result);
            try std.testing.expectEqualStrings(other_frozen ++ new_tag ++ expected_body ++ "// copyv: end\n", result);
        }
    }

    // An earlier copyv could format a four-space source to the JS default of two.
    // An update to a two-space upstream should keep the local edit at that depth.
    const legacy_body = "function f() {\n  start();\n  if (x) {\n    work(local);\n  }\n  if (y) {\n    done();\n  }\n}\n";
    try tmp.dir.writeFile(io, .{
        .sub_path = "legacy.js",
        .data = "// copyv: " ++ url ++ new_sha ++ "/f.js begin\n" ++ legacy_body ++ "// copyv: end\n",
    });
    try sha_cache.put(head, old_sha);
    try updateFile(ctx, tmp.dir, "legacy.js");
    const migrated = try tmp.dir.readFileAlloc(io, "legacy.js", std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(migrated);
    try std.testing.expectEqualStrings("// copyv: " ++ url ++ old_sha ++ "/f.js begin\n" ++
        "function f() {\n  start();\n  if (x) {\n    work(local);\n  }\n  if (y) {\n    finish();\n  }\n}\n// copyv: end\n", migrated);

    // The far more common update for such a copy leaves the upstream style alone.
    // A new commit that does not touch the slice leaves the body as it is. One
    // that does must not conflict on every line the earlier copyv reindented,
    // with or without a local edit.
    const untouched_sha = "3234567890323456789032345678903234567890";
    const renamed_sha = "4234567890423456789042345678904234567890";
    const renamed = try std.mem.replaceOwned(u8, std.testing.allocator, incoming, "start();", "begin();");
    defer std.testing.allocator.free(renamed);
    try tmp.dir.createDirPath(io, cache ++ "f.js/3");
    try tmp.dir.createDirPath(io, cache ++ "f.js/4");
    try tmp.dir.writeFile(io, .{ .sub_path = cache ++ "f.js/3/" ++ untouched_sha[1..], .data = incoming });
    try tmp.dir.writeFile(io, .{ .sub_path = cache ++ "f.js/4/" ++ renamed_sha[1..], .data = renamed });
    inline for (.{ "work();", "work(local);" }) |call| {
        const legacy_copy = try std.mem.replaceOwned(u8, std.testing.allocator, legacy_body, "work(local);", call);
        defer std.testing.allocator.free(legacy_copy);
        const legacy_file = try std.mem.concat(std.testing.allocator, u8, &.{ "// copyv: " ++ url ++ new_sha ++ "/f.js begin\n", legacy_copy, "// copyv: end\n" });
        defer std.testing.allocator.free(legacy_file);
        try tmp.dir.writeFile(io, .{ .sub_path = "legacy.js", .data = legacy_file });
        const expected = [_][]const u8{
            legacy_copy,
            "function f() {\n    begin();\n    if (x) {\n        " ++ call ++ "\n    }\n    if (y) {\n        done();\n    }\n}\n",
        };
        for ([_][]const u8{ untouched_sha, renamed_sha }, expected) |sha, body| {
            try sha_cache.put(head, sha);
            try updateFile(ctx, tmp.dir, "legacy.js");
            const result = try tmp.dir.readFileAlloc(io, "legacy.js", std.testing.allocator, .limited(4096));
            defer std.testing.allocator.free(result);
            const expected_file = try std.mem.concat(std.testing.allocator, u8, &.{ "// copyv: ", url, sha, "/f.js begin\n", body, "// copyv: end\n" });
            defer std.testing.allocator.free(expected_file);
            try std.testing.expectEqualStrings(expected_file, result);
        }
    }

    const tabbed_source = try std.mem.replaceOwned(u8, std.testing.allocator, incoming, "    ", "\t");
    defer std.testing.allocator.free(tabbed_source);
    try tmp.dir.writeFile(io, .{ .sub_path = cache ++ "f.js/2/" ++ new_sha[1..], .data = tabbed_source });
    const anchored_spaces = "  // copyv: " ++ url ++ old_sha ++ "/f.js begin\n" ++
        "  function f() {\n    start();\n    if (x) {\n      work(local);\n    }\n    if (y) {\n      finish();\n    }\n  }\n  // copyv: end\n";
    const anchored_tabs = "  // copyv: " ++ url ++ new_sha ++ "/f.js begin\n" ++
        "  function f() {\n  \tstart();\n  \tif (x) {\n  \t\twork(local);\n  \t}\n  \tif (y) {\n  \t\tdone();\n  \t}\n  }\n  // copyv: end\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "anchored.js", .data = anchored_spaces });
    for ([_][]const u8{ new_sha, old_sha }, [_][]const u8{ anchored_tabs, anchored_spaces }) |sha, expected| {
        try sha_cache.put(head, sha);
        try updateFile(ctx, tmp.dir, "anchored.js");
        const result = try tmp.dir.readFileAlloc(io, "anchored.js", std.testing.allocator, .limited(4096));
        defer std.testing.allocator.free(result);
        try std.testing.expectEqualStrings(expected, result);
    }
}

test "a reindent takes the lines a slice shares with its base from the base" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // The base aligns `x,` in a way no conversion of the local line would
    // reproduce. `same` reads alike twice locally but not in the base, so it
    // is left to the conversion, as the local edit is.
    try std.testing.expectEqualStrings(
        "f(\n      x,\n    mine,\n    same\n",
        try withBaseLines(
            arena.allocator(),
            "f(\n  x,\n  mine,\n  same\n",
            "f(\n    x,\n    mine,\n    same\n",
            "f(\n  x,\n  same\n  same\n",
            "f(\n      x,\n    same\n        same\n",
        ),
    );
}

test "a migration brings slices up to date, and an update merges into a copy in another style" {
    const io = std.testing.io;
    var harness: TestHarness = undefined;
    harness.init();
    defer harness.deinit();
    const tmp = &harness.tmp;
    const sha_cache = &harness.sha_cache;
    var ctx = harness.context();

    const head = ShaCacheKey{ .platform = .github, .repo = "example/repo", .ref = "HEAD" };
    const pinned_sha = "1234567890123456789012345678901234567890";
    const changed_sha = "2234567890223456789022345678902234567890";
    const unchanged_sha = "3234567890323456789032345678903234567890";
    const url = "https://github.com/example/repo/blob/";
    const cache = "files/example/repo/";
    const source = "function f() {\n    start();\n    if (x) {\n        work();\n    }\n    if (y) {\n        done();\n    }\n}\n";
    const changed = "function f() {\n    begin();\n    if (x) {\n        work();\n    }\n    if (y) {\n        done();\n    }\n}\n";
    // The file shows its four-space style, though its first function alone
    // would not.
    const nested_function = "function h() {\n    if (a) {\n        b();\n    }\n}\n";
    const small = "function g() {\n    one();\n    two();\n}\n" ++ nested_function ++ nested_function ++ nested_function;
    const pair = "function f() {\n    a();\n    b();\n    c();\n}\n\nfunction g() {\n    tail();\n}\n";
    const pair_changed = "function f() {\n    a();\n    b();\n    c();\n}\n\nfunction g() {\n    end();\n}\n";
    inline for (
        .{ "f.js/", "f.js/", "f.js/", "g.js/", "pair.js/", "pair.js/" },
        .{ pinned_sha, changed_sha, unchanged_sha, pinned_sha, pinned_sha, changed_sha },
        .{ source, changed, source, small, pair, pair_changed },
    ) |file, sha, data| {
        try tmp.dir.createDirPath(io, cache ++ file ++ sha[0..1]);
        try tmp.dir.writeFile(io, .{ .sub_path = cache ++ file ++ sha[0..1] ++ "/" ++ sha[1..], .data = data });
    }

    // An earlier copyv formatted this four-space source to the JS default of
    // two, as the destination has no indentation of its own.
    const stale = "function f() {\n  start();\n  if (x) {\n    work();\n  }\n  if (y) {\n    done();\n  }\n}\n";
    const stale_edited = "function f() {\n  start();\n  if (x) {\n    work(local);\n  }\n  if (y) {\n    done();\n  }\n}\n";
    const edited = "function f() {\n    start();\n    if (x) {\n        work(local);\n    }\n    if (y) {\n        done();\n    }\n}\n";
    const merged = "function f() {\n    begin();\n    if (x) {\n        work(local);\n    }\n    if (y) {\n        done();\n    }\n}\n";
    const frozen_tag = "// copyv: " ++ url ++ pinned_sha ++ "/f.js freeze\n";
    const get_line = "// copyv: " ++ url ++ pinned_sha ++ "/f.js\n";
    const end = "// copyv: end\n";
    const tracked_tag = "// copyv: " ++ url ++ pinned_sha ++ "/f.js begin\n";
    const tracked_tag_unchanged = "// copyv: " ++ url ++ unchanged_sha ++ "/f.js begin\n";
    const tracked_tag_changed = "// copyv: " ++ url ++ changed_sha ++ "/f.js begin\n";
    const stale_file = frozen_tag ++ stale ++ end ++ tracked_tag ++ stale_edited ++ end;
    const reindented_file = frozen_tag ++ source ++ end ++ tracked_tag ++ edited ++ end;
    const small_tag = "// copyv: " ++ url ++ pinned_sha ++ "/g.js#L1-L4 begin\n";
    const wrapped = "function f() {\n    if (x) {\n        a();\n        b();\n        c();\n    }\n}\n\nfunction g() {\n    tail();\n}\n";
    const wrapped_merged = "function f() {\n    if (x) {\n        a();\n        b();\n        c();\n    }\n}\n\nfunction g() {\n    end();\n}\n";

    const Case = struct {
        migrate: bool = false,
        pinned: bool = false,
        force_eol: ?Eol = null,
        head: []const u8,
        file: []const u8 = stale_file,
        expected: []const u8,
    };
    const reformatted_edited = try std.mem.replaceOwned(u8, std.testing.allocator, edited, "    ", "\t");
    defer std.testing.allocator.free(reformatted_edited);
    const reformatted_file = try std.mem.concat(std.testing.allocator, u8, &.{ frozen_tag, source, end, tracked_tag, reformatted_edited, end });
    defer std.testing.allocator.free(reformatted_file);
    const pending = get_line ++ "// copyv: " ++ url ++ "main/f.js get\r\n" ++
        "// copyv: " ++ url ++ pinned_sha ++ "/f.js get\r\n";
    const outside = "outside();\r\n" ++ pending;
    const crlf_slices = try eol_module.convert(std.testing.allocator, stale_file, .crlf);
    defer std.testing.allocator.free(crlf_slices);
    const crlf_file = try std.mem.concat(std.testing.allocator, u8, &.{ crlf_slices, outside });
    defer std.testing.allocator.free(crlf_file);
    const cases = [_]Case{
        // A pinned run changes nothing by itself. With a forced line ending
        // it converts existing slices, frozen ones included, and leaves the
        // lines outside them and the pending tags as they are.
        .{ .pinned = true, .head = changed_sha, .file = crlf_file, .expected = crlf_file },
        .{ .pinned = true, .force_eol = .lf, .head = changed_sha, .file = crlf_file, .expected = stale_file ++ outside },
        .{ .pinned = true, .force_eol = .crlf, .head = changed_sha, .file = stale_file ++ outside, .expected = crlf_file },
        // A reindent reaches frozen and edited slices alike, and leaves a
        // pending get and a newer upstream version alone.
        .{ .migrate = true, .head = changed_sha, .file = stale_file ++ get_line, .expected = reindented_file ++ get_line },
        .{ .pinned = true, .migrate = true, .head = changed_sha, .file = stale_file ++ get_line, .expected = reindented_file ++ get_line },
        // An update of a copy that is not in the style its base is formatted
        // to today merges into it all the same, whether an earlier copyv or a
        // formatter put it there. The frozen slice is left for a reindent.
        .{
            .head = changed_sha,
            .expected = frozen_tag ++ stale ++ end ++ tracked_tag_changed ++ merged ++ end,
        },
        .{
            .head = changed_sha,
            .file = reformatted_file,
            .expected = frozen_tag ++ source ++ end ++ tracked_tag_changed ++ merged ++ end,
        },
        // With nothing incoming there is nothing to merge, and the body stays
        // as it is.
        .{
            .head = unchanged_sha,
            .expected = frozen_tag ++ stale ++ end ++ tracked_tag_unchanged ++ stale_edited ++ end,
        },
        // Lines wrapped in a new block sit where twice the width would have
        // put them. That is a local edit to merge, not a copy in that style.
        .{
            .head = changed_sha,
            .file = "// copyv: " ++ url ++ pinned_sha ++ "/pair.js begin\n" ++ wrapped ++ end,
            .expected = "// copyv: " ++ url ++ changed_sha ++ "/pair.js begin\n" ++ wrapped_merged ++ end,
        },
        // An edited copy too small to show its own style is still recognized,
        // because the common styles are tried whatever the body looks like.
        .{
            .migrate = true,
            .head = pinned_sha,
            .file = small_tag ++ "function g() {\n  one();\n  two(local);\n}\n" ++ end,
            .expected = small_tag ++ "function g() {\n    one();\n    two(local);\n}\n" ++ end,
        },
        .{
            .migrate = true,
            .head = pinned_sha,
            .file = small_tag ++ "function g() {\n\tone();\n\ttwo(local);\n}\n" ++ end,
            .expected = small_tag ++ "function g() {\n    one();\n    two(local);\n}\n" ++ end,
        },
    };
    for (cases) |case| {
        ctx.pinned = case.pinned;
        ctx.force_eol = case.force_eol;
        ctx.migrate = case.migrate;
        try sha_cache.put(head, case.head);
        try tmp.dir.writeFile(io, .{ .sub_path = "destination.js", .data = case.file });
        // A second run finds nothing left to do.
        for (0..2) |_| {
            try updateFile(ctx, tmp.dir, "destination.js");
            const result = try tmp.dir.readFileAlloc(io, "destination.js", std.testing.allocator, .limited(4096));
            defer std.testing.allocator.free(result);
            try std.testing.expectEqualStrings(case.expected, result);
        }
    }
}

test "an indent policy chooses between the file's style, the slice's own and the source's" {
    const io = std.testing.io;
    var harness: TestHarness = undefined;
    harness.init();
    defer harness.deinit();
    const tmp = &harness.tmp;
    const sha_cache = &harness.sha_cache;
    var ctx = harness.context();

    const head = ShaCacheKey{ .platform = .github, .repo = "example/repo", .ref = "HEAD" };
    const pinned_sha = "1234567890123456789012345678901234567890";
    const changed_sha = "2234567890223456789022345678902234567890";
    const cache = "files/example/repo/f.js/";
    const four = "function f() {\n    start();\n    if (x) {\n        work();\n    }\n    if (y) {\n        done();\n    }\n}\n";
    const four_changed = "function f() {\n    begin();\n    if (x) {\n        work();\n    }\n    if (y) {\n        done();\n    }\n}\n";
    inline for (.{ pinned_sha, changed_sha }, .{ four, four_changed }) |sha, data| {
        try tmp.dir.createDirPath(io, cache ++ sha[0..1]);
        try tmp.dir.writeFile(io, .{ .sub_path = cache ++ sha[0..1] ++ "/" ++ sha[1..], .data = data });
    }

    const four_edited = "function f() {\n    start();\n    if (x) {\n        work(local);\n    }\n    if (y) {\n        done();\n    }\n}\n";
    const four_merged = "function f() {\n    begin();\n    if (x) {\n        work(local);\n    }\n    if (y) {\n        done();\n    }\n}\n";
    const two = "function f() {\n  start();\n  if (x) {\n    work();\n  }\n  if (y) {\n    done();\n  }\n}\n";
    const two_moved = "  function f() {\n    start();\n    if (x) {\n      work();\n    }\n    if (y) {\n      done();\n    }\n  }\n";
    const two_edited = "function f() {\n  start();\n  if (x) {\n    work(local);\n  }\n  if (y) {\n    done();\n  }\n}\n";
    const two_merged = "function f() {\n  begin();\n  if (x) {\n    work(local);\n  }\n  if (y) {\n    done();\n  }\n}\n";
    const tabbed = "function f() {\n\tstart();\n\tif (x) {\n\t\twork();\n\t}\n\tif (y) {\n\t\tdone();\n\t}\n}\n";
    const tabbed_edited = "function f() {\n\tstart();\n\tif (x) {\n\t\twork(local);\n\t}\n\tif (y) {\n\t\tdone();\n\t}\n}\n";
    // Enough lines outside any slice to show the file's two-space style.
    const two_space_function = "function h() {\n  if (a) {\n    b();\n  }\n}\n";
    const two_space_file = two_space_function ++ two_space_function ++ two_space_function;
    const pinned = "// copyv: https://github.com/example/repo/blob/" ++ pinned_sha ++ "/f.js";
    const changed = "// copyv: https://github.com/example/repo/blob/" ++ changed_sha ++ "/f.js";
    const end = "// copyv: end\n";
    const spaces_2_directive = "// copyv: indent spaces 2\n";
    try sha_cache.put(.{ .platform = .github, .repo = "example/repo", .ref = "release" }, pinned_sha);

    const Case = struct {
        migrate: bool = false,
        reindent: ?Reindent = null,
        new_slice_indent: ?IndentSetting = null,
        pinned: bool = false,
        freeze: bool = false,
        head: []const u8 = pinned_sha,
        file: []const u8,
        expected: []const u8,
    };
    const cases = [_]Case{
        // `theirs` keeps the source's style in a file that shows another, and
        // the tag carries it into later updates.
        .{
            .reindent = .{ .to = .theirs },
            .file = two_space_file ++ pinned ++ " begin\n" ++ two_edited ++ end,
            .expected = two_space_file ++ pinned ++ " indent theirs begin\n" ++ four_edited ++ end,
        },
        .{
            .head = changed_sha,
            .file = two_space_file ++ pinned ++ " indent theirs begin\n" ++ four_edited ++ end,
            .expected = two_space_file ++ changed ++ " indent theirs begin\n" ++ four_merged ++ end,
        },
        // `ours` in a file that shows no style leaves the slice in the style
        // it is in, through a reindent, an update and a migration.
        .{
            .reindent = .{ .to = .ours },
            .file = pinned ++ " freeze\n" ++ two ++ end ++ pinned ++ " begin\n" ++ two_edited ++ end,
            .expected = pinned ++ " indent ours freeze\n" ++ two ++ end ++ pinned ++ " indent ours begin\n" ++ two_edited ++ end,
        },
        .{
            .head = changed_sha,
            .file = pinned ++ " indent ours begin\n" ++ two_edited ++ end,
            .expected = changed ++ " indent ours begin\n" ++ two_merged ++ end,
        },
        .{
            .migrate = true,
            .file = pinned ++ " indent ours begin\n" ++ two_edited ++ end,
            .expected = pinned ++ " indent ours begin\n" ++ two_edited ++ end,
        },
        // Where the file does show a style, `ours` follows it.
        .{
            .migrate = true,
            .file = two_space_file ++ pinned ++ " indent ours begin\n" ++ tabbed_edited ++ end,
            .expected = two_space_file ++ pinned ++ " indent ours begin\n" ++ two_edited ++ end,
        },
        // `auto` drops the policy, and a style drops it for that style.
        .{
            .reindent = .{ .to = .auto },
            .file = pinned ++ " indent ours begin\n" ++ two_edited ++ end,
            .expected = pinned ++ " begin\n" ++ four_edited ++ end,
        },
        .{
            .reindent = .{ .to = .{ .spaces = 2 } },
            .file = pinned ++ " indent theirs begin\n" ++ four_edited ++ end,
            .expected = pinned ++ " indent 2 begin\n" ++ two_edited ++ end,
        },
        .{
            .reindent = .{ .to = .{ .tabs = null } },
            .file = pinned ++ " begin\n" ++ four_edited ++ end,
            .expected = pinned ++ " indent tabs begin\n" ++ tabbed_edited ++ end,
        },
        // Without a style, a reindent keeps the tag's setting, and brings an
        // unedited body along after its tags were moved.
        .{
            .reindent = .as_tagged,
            .file = "  " ++ pinned ++ " indent 2 begin\n" ++ two ++ "  " ++ end,
            .expected = "  " ++ pinned ++ " indent 2 begin\n" ++ two_moved ++ "  " ++ end,
        },
        .{
            .reindent = .as_tagged,
            .file = pinned ++ " indent ours begin\n" ++ two_edited ++ end,
            .expected = pinned ++ " indent ours begin\n" ++ two_edited ++ end,
        },
        // A reindent implies `--pinned`, so stating both is the same reindent:
        // the slice stays behind HEAD and the pending tag stays unexpanded.
        .{
            .pinned = true,
            .reindent = .{ .to = .{ .tabs = null } },
            .head = changed_sha,
            .file = pinned ++ " begin\n" ++ four_edited ++ end ++ pinned ++ "\n",
            .expected = pinned ++ " indent tabs begin\n" ++ tabbed_edited ++ end ++ pinned ++ "\n",
        },
        .{
            .pinned = true,
            .reindent = .{ .to = .auto },
            .head = changed_sha,
            .file = pinned ++ " indent ours begin\n" ++ two_edited ++ end,
            .expected = pinned ++ " begin\n" ++ four_edited ++ end,
        },
        // A tag restates the policy to drop a style set by a directive, and
        // keeps its commands other than `indent`.
        .{
            .reindent = .{ .to = .theirs },
            .file = spaces_2_directive ++ pinned ++ " base-indent spaces 4 begin\n" ++ two_edited ++ end,
            .expected = spaces_2_directive ++ pinned ++ " our-indent theirs base-indent spaces 4 begin\n" ++ four_edited ++ end,
        },
        .{
            .reindent = .{ .to = .auto },
            .file = spaces_2_directive ++ pinned ++ " indent theirs begin\n" ++ four_edited ++ end,
            .expected = spaces_2_directive ++ pinned ++ " indent auto begin\n" ++ four_edited ++ end,
        },
        // `--indent` reaches only the slices a run creates, and gives way to
        // a tag's own setting but not to a directive.
        .{
            .new_slice_indent = .theirs,
            .file = two_space_file ++ pinned ++ "\n" ++ pinned ++ " begin\n" ++ two_edited ++ end ++ pinned ++ " indent tabs\n",
            .expected = two_space_file ++ pinned ++ " indent theirs begin\n" ++ four ++ end ++
                pinned ++ " begin\n" ++ two_edited ++ end ++ pinned ++ " indent tabs begin\n" ++ tabbed ++ end,
        },
        // `--freeze` expands a pending tag at the revision it names, resolving
        // a branch to its commit, and leaves an existing slice behind HEAD.
        .{
            .new_slice_indent = .theirs,
            .freeze = true,
            .head = changed_sha,
            .file = spaces_2_directive ++ pinned ++ "\n" ++ pinned ++ " begin\n" ++ two_edited ++ end,
            .expected = spaces_2_directive ++ pinned ++ " indent theirs freeze\n" ++ four ++ end ++ pinned ++ " begin\n" ++ two_edited ++ end,
        },
        .{
            .freeze = true,
            .head = changed_sha,
            .file = "// copyv: https://github.com/example/repo/blob/release/f.js#L1-L2 get\n",
            .expected = pinned ++ "#L1-L2 freeze\nfunction f() {\n    start();\n" ++ end,
        },
        // A slice created under `ours` in a file that shows no style takes
        // the style of the file's other slices, then the file type default.
        .{
            .new_slice_indent = .ours,
            .file = pinned ++ "\n",
            .expected = pinned ++ " indent ours begin\n" ++ two ++ end,
        },
        .{
            .new_slice_indent = .ours,
            .file = pinned ++ " freeze\n" ++ tabbed ++ end ++ pinned ++ "\n",
            .expected = pinned ++ " freeze\n" ++ tabbed ++ end ++ pinned ++ " indent ours begin\n" ++ tabbed ++ end,
        },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        ctx.migrate = case.migrate;
        ctx.reindent = case.reindent;
        ctx.new_slice_indent = case.new_slice_indent;
        ctx.pinned = case.pinned;
        ctx.freeze = case.freeze;
        try sha_cache.put(head, case.head);
        try tmp.dir.writeFile(io, .{ .sub_path = "destination.js", .data = case.file });
        // A second run finds nothing left to do.
        for (0..2) |_| {
            try updateFile(ctx, tmp.dir, "destination.js");
            const result = try tmp.dir.readFileAlloc(io, "destination.js", std.testing.allocator, .limited(8192));
            defer std.testing.allocator.free(result);
            try std.testing.expectEqualStrings(case.expected, result);
        }
    }
}

test "migration preserves local edits and the bytes surrounding a tag" {
    const io = std.testing.io;
    var harness: TestHarness = undefined;
    harness.init();
    defer harness.deinit();
    const tmp = &harness.tmp;
    var ctx = harness.context();
    ctx.migrate = true;

    const sha = "1234567890123456789012345678901234567890";
    const github = "https://github.com/org/repo/blob/" ++ sha ++ "/src";
    const codeberg = "https://codeberg.org/org/repo/src/commit/" ++ sha ++ "/src#L1-L4";
    const gitlab = "https://gitlab.com/org/repo/-/blob/" ++ sha ++ "/src#L1-1";
    const pinned = "// copyv: " ++ github ++ " indent 4 base-indent 4 begin\n";
    const edited = "function f() {\n    if (ready) {\n        if (a) {\n            one(local);\n        }\n" ++
        "        if (b) {\n            two(local);\n        }\n        if (c) {\n            three(local);\n        }\n    }\n}\n";
    const yaml = "# copyv: " ++ github ++ " begin\nmessage: |\n  header\n        body\n  footer\n# copyv: end\n";
    const python = "# copyv: " ++ github ++ " begin\ndef f():\n    if x:\n        a()\n        b()\n# copyv: end\n";
    const wrapped = "# copyv: " ++ github ++ " begin\ndef f():\n    if cond:\n        a()\n        b()\n        c()\n        d()\n# copyv: end\n";
    const unwrapped = "# copyv: " ++ github ++ " begin\ndef f():\n    a()\n    b()\n    c()\n# copyv: end\n";
    const json_tag = "{\n  \"$copyv\":   \"" ++ gitlab;
    const json_tail = "  \" ,\n  \"value\": 1\n  ,\"$$copyv\": \"end\"\n}";
    const no_indent = "// copyv: " ++ github ++ " indent off freeze";
    const short_range = "// copyv: " ++ github ++ "#L1-L4 freeze\n";
    const table = "table = {\n    first,\n    second,\n};\n";
    const table_file = table ++ repeat("f() {\n  body();\n}\n", 6);
    const grammar_range = "% copyv: " ++ github ++ "#L1-L4 begin\n";
    const aligned_tag = "! copyv: " ++ github ++ " begin\n";
    const aligned = "root\n    nested\n         continuation\n" ++ repeat("root\n    nested\n", 6);
    const old_aligned = "root\n  nested\n     continuation\n" ++ repeat("root\n  nested\n", 6);
    const regex_tag = "outside\n  child\noutside\n// copyv: " ++ github ++ " begin\n";
    const offsets = "root\n  a\nroot\n   b\n";
    const regex = offsets ++ "regex\n      call\n             argument\n" ++ repeat("root\n      nested\n", 6);
    const old_regex = offsets ++ "regex\n  call\n     argument\n" ++ repeat("root\n  nested\n", 6);
    const ada_tag = "-- copyv: " ++ github ++ " begin\n";
    const ada = repeat("root\n aligned\n", 6) ++ repeat("root\n  nested\n", 6);
    const old_ada = repeat("root\n  aligned\n", 6) ++ repeat("root\n    nested\n", 6);
    // Golden bodies from the slice-only (d5908489) and whole-file (078014dd) detectors.
    const range_tag = "// copyv: " ++ github ++ "#L1-L3 indent 4 freeze\nroot\n";
    const range_source = "root\n      call\n             argument\n" ++ repeat("r\n      a\n", 6) ++ repeat("r\n    b\n", 6);
    const slice_only = range_tag ++ "            call\n                   argument\n// copyv: end\n";
    const whole_file = range_tag ++ "    call\n           argument\n// copyv: end\n";
    const fresh = range_tag ++ "      call\n             argument\n// copyv: end\n";
    const Case = struct {
        migrate: bool = true,
        file: []const u8,
        source: []const u8,
        before: []const u8,
        after: []const u8,
        reindent: ?Reindent = null,
        force_eol: ?Eol = null,
    };
    const cases = [_]Case{
        .{ .file = "dst.c", .source = range_source, .before = slice_only, .after = fresh },
        .{ .file = "dst.c", .source = range_source, .before = whole_file, .after = fresh, .reindent = .{ .to = .{ .spaces = 4 } } },
        .{ .file = "dst.c", .source = range_source, .before = whole_file, .after = whole_file, .migrate = false, .reindent = .{ .to = .{ .spaces = 4 } } },
        // With f476310 the range alone decided the source width. Its closing
        // deindent settled a tie with the destination file type's default.
        .{
            .file = "dst.c",
            .source = table_file,
            .before = short_range ++ "table = {\n  first,\n  second,\n};\n// copyv: end\n",
            .after = short_range ++ table ++ "// copyv: end\n",
        },
        .{
            .file = "dst.yrl",
            .source = "rules\n  first\n  second\nend\n" ++ repeat("rule\n               expression\n", 6),
            .before = grammar_range ++ "rules\n    first\n    second\nend\n% copyv: end\n",
            .after = grammar_range ++ "rules\n  first\n  second\nend\n% copyv: end\n",
        },
        // A nine-space continuation became two levels of two plus one.
        // Converting that five-space line back using today's rules yields seven.
        .{
            .file = "dst.factor",
            .source = aligned,
            .before = aligned_tag ++ old_aligned ++ "! copyv: end\n",
            .after = aligned_tag ++ aligned ++ "! copyv: end\n",
        },
        // The source already contains two- and three-space steps, so those
        // steps alone cannot identify the old six-to-two conversion.
        .{
            .file = "dst.zig",
            .source = regex,
            .before = regex_tag ++ old_regex ++ "// copyv: end\n",
            .after = regex_tag ++ regex ++ "// copyv: end\n",
        },
        // The populated destination shows two spaces. Its empty directives
        // alone would give the Ada default of three for the historical copy.
        .{
            .file = "dst.adb",
            .source = ada,
            .before = ada_tag ++ old_ada ++ "-- copyv: end\n",
            .after = ada_tag ++ ada ++ "-- copyv: end\n",
        },
        // A single locally positioned row prevents a historical match, even
        // when every line has the same content as the pinned range.
        .{
            .file = "dst.c",
            .source = table_file,
            .before = short_range ++ "table = {\n  first,\n   second,\n};\n// copyv: end\n",
            .after = short_range ++ "table = {\n  first,\n   second,\n};\n// copyv: end\n",
        },
        .{ .file = "dst.yaml", .source = "message: |\n  header\n      body\n  footer\n", .before = yaml, .after = yaml },
        .{ .file = "dst.py", .source = "def f():\n    if x:\n        a()\n    b()\n", .before = python, .after = python },
        // Lines wrapped in a new block, or taken out of one, sit where another
        // width would have put them. The slice is still in its own style.
        .{ .file = "dst.py", .source = "def f():\n    a()\n    b()\n    c()\n    d()\n", .before = wrapped, .after = wrapped },
        .{ .file = "dst.py", .source = "def f():\n    if x:\n        a()\n        b()\n        c()\n", .before = unwrapped, .after = unwrapped },
        .{
            .file = "dst.c",
            .source = "f();\n",
            .before = "  // copyv: " ++ github ++ " begin\nf();\n  // copyv: end",
            .after = "  // copyv: " ++ github ++ " begin\n  f();\n  // copyv: end",
        },
        .{
            .file = "dst.js",
            .source = "function f() {\n    old();\n    if (a) {\n        one();\n    }\n}\n",
            .before = pinned ++ edited ++ "// copyv: end\n",
            .after = pinned ++ edited ++ "// copyv: end\n",
        },
        .{
            .file = "dst.c",
            .source = "f() {\n  one();\n  two();\n}\n",
            .before = "/* copyv: " ++ codeberg ++ " indent   3 freeze */ // local note\r\nf() {\r\n   one();\r\n   two(local);\r\n}\r\n/* copyv: end */",
            .after = "/* copyv: " ++ codeberg ++ " indent 4 freeze */ // local note\r\nf() {\r\n    one();\r\n    two(local);\r\n}\r\n/* copyv: end */",
            .reindent = .{ .to = .{ .spaces = 4 } },
        },
        .{
            .file = "dst.json",
            .source = "  \"value\": 1\n",
            .before = json_tag ++ " begin" ++ json_tail,
            .after = json_tag ++ " indent theirs begin" ++ json_tail,
            .reindent = .{ .to = .theirs },
        },
        .{
            .file = "dst.c",
            .source = "",
            .before = "header\r\n" ++ no_indent ++ "\r\n// copyv: end\r\nfooter\r\n",
            .after = "header\r\n" ++ no_indent ++ "\n// copyv: end\nfooter\r\n",
            .force_eol = .lf,
        },
        .{
            .file = "dst.js",
            .source = "f();\n",
            .before = "// copyv: " ++ github ++ " begin\nf();\n// copyv: end",
            .after = "// copyv: " ++ github ++ " indent 2 begin\r\nf();\r\n// copyv: end",
            .reindent = .{ .to = .{ .spaces = 2 } },
            .force_eol = .crlf,
        },
    };
    const dir = "files/org/repo/src/1";
    try tmp.dir.createDirPath(io, dir);
    for (cases) |case| {
        ctx.migrate = case.migrate;
        ctx.reindent = case.reindent;
        ctx.force_eol = case.force_eol;
        try tmp.dir.writeFile(io, .{ .sub_path = dir ++ "/" ++ sha[1..], .data = case.source });
        try tmp.dir.writeFile(io, .{ .sub_path = case.file, .data = case.before });
        for (0..2) |_| {
            try updateFile(ctx, tmp.dir, case.file);
            const result = try tmp.dir.readFileAlloc(io, case.file, std.testing.allocator, .limited(4096));
            defer std.testing.allocator.free(result);
            try std.testing.expectEqualStrings(case.after, result);
        }
    }
}

test {
    _ = indent_module;
    _ = eol_module;
}

const package_version = @import("build_options").version;

/// Identifies the stored slice format. Bump the package major when existing
/// tags or bodies need conversion at their current source revisions and ranges.
/// Fixes to relocation between revisions keep the same migration version.
const migration_version = (std.SemanticVersion.parse(package_version) catch unreachable).major;
const migration_version_file = ".copyv-version";

/// The version the repository's slices were last migrated to. It is recorded
/// in a file at the repository's root, outside the cache, so that it can be
/// committed and every checkout agrees on it. Null when there is no record.
fn recordedMigrationVersion(io: std.Io, allocator: std.mem.Allocator, repo_root: std.Io.Dir) ?usize {
    const bytes = repo_root.readFileAlloc(io, migration_version_file, allocator, .limited(64)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return 0,
    };
    defer allocator.free(bytes);
    return std.fmt.parseUnsigned(usize, std.mem.trim(u8, bytes, &std.ascii.whitespace), 10) catch 0;
}

fn writeMigrationVersion(io: std.Io, repo_root: std.Io.Dir) !void {
    var buffer: [20]u8 = undefined;
    const version = std.mem.print(&buffer, "{d}\n", .{migration_version}) catch unreachable;
    try repo_root.writeFile(io, .{ .sub_path = migration_version_file, .data = version });
}

const indent_setting_values = "auto, ours, theirs, tabs or a number of spaces";

/// Reads the value of `--indent` or `--reindent`: one word of what `indent`
/// takes in a tag.
fn parseIndentSetting(value: []const u8) ?IndentSetting {
    if (policyWord(value)) |policy| return policy;
    if (std.mem.eql(u8, value, "tab") or std.mem.eql(u8, value, "tabs")) return .{ .tabs = null };
    const width = std.fmt.parseUnsigned(usize, value, 10) catch return null;
    if (width == 0 or width > 16) return null;
    return .{ .spaces = width };
}

test "an indent setting on the command line is a policy, tabs, or a number of spaces" {
    try std.testing.expectEqual(IndentSetting.theirs, parseIndentSetting("theirs").?);
    try std.testing.expectEqual(IndentSetting{ .tabs = null }, parseIndentSetting("tabs").?);
    try std.testing.expectEqual(IndentSetting{ .spaces = 4 }, parseIndentSetting("4").?);
    try std.testing.expectEqual(@as(?IndentSetting, null), parseIndentSetting("spaces"));
    try std.testing.expectEqual(@as(?IndentSetting, null), parseIndentSetting("src"));
    try std.testing.expectEqual(@as(?IndentSetting, null), parseIndentSetting("0"));
}

const usage_text =
    \\Usage: copyv [options] [<path>...]
    \\
    \\Updates every copyv slice in the given files and directories, pulling in the
    \\latest changes from each slice's source. Directories are searched
    \\recursively, so `copyv .` updates every slice under the current directory.
    \\A `sha-only` tag copies nothing, and only its commit is updated, when the
    \\file, directory or repository it names changes.
    \\
    \\Options:
    \\  -h, --help                    Print this help and exit
    \\      --version                 Print the version number and exit
    \\      --pinned                  Keep existing slices at their commits and
    \\                                leave pending URL and get tags unexpanded, so
    \\                                that only what other options ask for changes,
    \\                                such as --force-lf or --reindent. Leave every
    \\                                sha-only tag as it is
    \\      --rerange [SOURCE:]START-END FILE
    \\                                Resize the one pinned slice overlapping these
    \\                                upstream lines. SOURCE is a path or filename
    \\      --freeze                  Expand pending URLs at the revisions they name
    \\                                as frozen slices, and pin pending sha-only
    \\                                tags there as `sha-only freeze`. Skip existing
    \\                                slices and sha-only tags that already name a
    \\                                commit
    \\      --changed                 Rewrite only slices whose source content
    \\                                changed, leaving a slice untouched when only
    \\                                its commit SHA or line numbers changed
    \\      --changed-or-moved        Also rewrite slices whose source moved to
    \\                                different line numbers
    \\      --indent=<style>          Indent the slices this run creates as if their
    \\                                tags said `indent <style>`, and write that on
    \\                                them. A tag's own `indent` takes precedence
    \\      --reindent[=<style>]      Reindent every existing slice visited to match
    \\                                its tag's indent setting, at its current
    \\                                commit. With <style>, first replace that
    \\                                setting. Implies --pinned. With --migrate,
    \\                                migrates slices to that setting. A style must
    \\                                be attached with `=`
    \\      --migrate                 Only bring existing slices up to date with
    \\                                this version of copyv. Implies --pinned.
    \\                                Required once after an upgrade that changes
    \\                                their stored format at the current pin
    \\      --skip-migrate            Update even though the slices have not been
    \\                                migrated to this version of copyv
    \\      --force-lf                Write every visited slice with LF endings
    \\      --force-crlf              Write every visited slice with CRLF endings
    \\      --force-sha               Move every visited sha-only tag to the latest
    \\                                commit, even when the file or directory it
    \\                                names has not changed. Slices are unaffected,
    \\                                and `sha-only freeze` tags stay put
    \\      --platform=<host>         Update only slices from <host> (repeatable)
    \\      --no-platform=<host>      Skip slices from <host> (repeatable)
    \\      --verbose                 Log each file and slice as it is visited
    \\      --debug-indent[=<level>]  Log indent detection, where <level> is
    \\                                `basic` (the default) or `verbose`
    \\
    \\<host> is one of: github.com, gitlab.com, codeberg.org
    \\
    \\<style> is one of:
    \\  auto     the file's style where its lines outside slices show one, and
    \\           otherwise the source's (the default)
    \\  ours     the file's style, and otherwise the style the slice is already in
    \\  theirs   the source's style
    \\  tabs     tabs
    \\  <n>      <n> spaces
    \\
    \\Options may appear before or after paths; `--` ends option parsing.
    \\
;

/// Names the option that leaves pinned `sha-only` tags alone, which
/// `--force-sha` would otherwise be given beside to no effect.
fn forceShaConflict(options: struct {
    pinned: bool = false,
    freeze: bool = false,
    migrate: bool = false,
    reindent: bool = false,
    rerange: bool = false,
}) ?[]const u8 {
    if (options.pinned) return "--pinned";
    if (options.freeze) return "--freeze";
    if (options.migrate) return "--migrate";
    if (options.reindent) return "--reindent";
    if (options.rerange) return "--rerange";
    return null;
}

test "--force-sha is rejected beside an option that leaves pinned sha-only tags alone" {
    try std.testing.expectEqual(null, forceShaConflict(.{}));
    try std.testing.expectEqualStrings("--pinned", forceShaConflict(.{ .pinned = true }).?);
    try std.testing.expectEqualStrings("--freeze", forceShaConflict(.{ .freeze = true }).?);
    try std.testing.expectEqualStrings("--migrate", forceShaConflict(.{ .migrate = true }).?);
    try std.testing.expectEqualStrings("--reindent", forceShaConflict(.{ .reindent = true }).?);
    try std.testing.expectEqualStrings("--rerange", forceShaConflict(.{ .rerange = true }).?);
}

fn printUsage(io: std.Io, file: std.Io.File) void {
    var buffer: [256]u8 = undefined;
    var file_writer = file.writerStreaming(io, &buffer);
    file_writer.interface.writeAll(usage_text) catch {};
    file_writer.interface.flush() catch {};
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.log.err(fmt, args);
    std.process.exit(1);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena;
    const io = init.io;
    const cwd = std.Io.Dir.cwd();

    // `updateFile` resets the arena after every file, so argument memory that
    // has to outlive the update loop comes from the general purpose allocator.
    const gpa = init.gpa;

    var arg_it = try init.minimal.args.iterateAllocator(gpa);
    defer arg_it.deinit();
    _ = arg_it.next();

    var blacklist = PlatformFilter.blacklist_default;
    var whitelist = PlatformFilter.whitelist_default;
    var current_filter: *PlatformFilter = &blacklist;
    var debug_indent: DebugIndent = .off;
    var verbose = false;
    var update_mode: UpdateMode = .all;
    var force_eol: ?Eol = null;
    var force_sha = false;
    var pinned = false;
    var freeze = false;
    var migrate = false;
    var skip_migrate = false;
    var reindent: ?Reindent = null;
    var new_slice_indent: ?IndentSetting = null;
    var rerange: ?Rerange = null;
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(gpa);
    var options_ended = false;

    while (arg_it.next()) |arg| {
        if (options_ended or !std.mem.startsWith(u8, arg, "-")) {
            try paths.append(gpa, arg);
            continue;
        }

        const is_platform = std.mem.startsWith(u8, arg, "--platform");
        const is_no_platform = !is_platform and std.mem.startsWith(u8, arg, "--no-platform");
        const is_reindent = std.mem.startsWith(u8, arg, "--reindent=");
        const is_indent = std.mem.eql(u8, arg, "--indent") or std.mem.startsWith(u8, arg, "--indent=");

        if (std.mem.eql(u8, arg, "--")) {
            options_ended = true;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            printUsage(io, std.Io.File.stdout());
            return;
        } else if (std.mem.eql(u8, arg, "--version")) {
            try std.Io.File.stdout().writeStreamingAll(io, package_version ++ "\n");
            return;
        } else if (is_platform or is_no_platform) {
            const enable = is_platform;
            if (enable) current_filter = &whitelist;

            const host = if (std.mem.find(u8, arg, "=")) |eq_idx|
                arg[eq_idx + 1 ..]
            else
                arg_it.next() orelse fatal("{s} requires a value", .{arg});

            const platform = Platform.parse(host) catch {
                fatal("Unknown platform: {s}", .{host});
            };
            current_filter.setPlatform(platform, enable);
        } else if (std.mem.eql(u8, arg, "--debug-indent")) {
            debug_indent = .basic;
        } else if (std.mem.startsWith(u8, arg, "--debug-indent=")) {
            const value = arg["--debug-indent=".len..];
            if (std.mem.eql(u8, value, "verbose")) {
                debug_indent = .verbose;
            } else if (std.mem.eql(u8, value, "basic")) {
                debug_indent = .basic;
            } else {
                fatal("Unknown --debug-indent value: {s}", .{value});
            }
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            verbose = true;
        } else if (std.mem.eql(u8, arg, "--changed") or
            std.mem.eql(u8, arg, "--changes"))
        {
            update_mode = .changed;
        } else if (std.mem.eql(u8, arg, "--changed-or-moved") or
            std.mem.eql(u8, arg, "--changes-or-moves"))
        {
            update_mode = .changed_or_moved;
        } else if (std.mem.eql(u8, arg, "--rerange") or std.mem.startsWith(u8, arg, "--rerange=")) {
            if (rerange != null) fatal("--rerange selects one slice at a time", .{});
            const value = if (std.mem.cutPrefix(u8, arg, "--rerange=")) |v| v else arg_it.next() orelse fatal("--rerange requires START-END", .{});
            rerange = Rerange.parse(value) catch fatal("Invalid --rerange selector '{s}'. Expected [SOURCE:]START-END, for example lexer.hpp:2401-2592.", .{value});
        } else if (std.mem.eql(u8, arg, "--reindent")) {
            reindent = .as_tagged;
        } else if (is_reindent or is_indent) {
            const name = if (is_reindent) "--reindent" else "--indent";
            const value = if (std.mem.find(u8, arg, "=")) |eq_idx|
                arg[eq_idx + 1 ..]
            else
                arg_it.next() orelse fatal("{s} requires a value: " ++ indent_setting_values, .{name});
            const setting = parseIndentSetting(value) orelse {
                fatal("Unknown {s} value: {s} (expected " ++ indent_setting_values ++ ")", .{ name, value });
            };
            if (is_reindent) reindent = .{ .to = setting } else new_slice_indent = setting;
        } else if (std.mem.eql(u8, arg, "--freeze")) {
            freeze = true;
        } else if (std.mem.eql(u8, arg, "--pinned")) {
            pinned = true;
        } else if (std.mem.eql(u8, arg, "--migrate")) {
            migrate = true;
        } else if (std.mem.eql(u8, arg, "--skip-migrate")) {
            skip_migrate = true;
        } else if (std.mem.eql(u8, arg, "--force-lf")) {
            force_eol = .lf;
        } else if (std.mem.eql(u8, arg, "--force-crlf")) {
            force_eol = .crlf;
        } else if (std.mem.eql(u8, arg, "--force-sha")) {
            force_sha = true;
        } else {
            fatal("Unknown option: {s}", .{arg});
        }
    }

    if (paths.items.len == 0) {
        printUsage(io, std.Io.File.stdout());
        std.process.exit(1);
    }

    if (force_eol != null and update_mode != .all) {
        fatal(
            "--force-lf/--force-crlf cannot be combined with --changed or " ++
                "--changed-or-moved: those modes leave unchanged slices untouched, " ++
                "so stale line endings would not be rewritten",
            .{},
        );
    }

    if (force_sha) {
        if (forceShaConflict(.{
            .pinned = pinned,
            .freeze = freeze,
            .migrate = migrate,
            .reindent = reindent != null,
            .rerange = rerange != null,
        })) |option| {
            fatal("--force-sha moves pinned sha-only tags and cannot be combined with {s}, which leaves them alone", .{option});
        }
    }

    if (rerange != null) {
        if (paths.items.len != 1) fatal("--rerange requires one destination file", .{});
        if (migrate or reindent != null or freeze or new_slice_indent != null or force_eol != null or update_mode != .all)
            fatal("Run --rerange separately from refresh and formatting options", .{});
    }

    // `--reindent <style>` used to name a style. It now reads the word as a
    // path, so catch that before any other path is reindented.
    if (reindent != null and reindent.? == .as_tagged) {
        for (paths.items) |path| {
            if (parseIndentSetting(path) == null) continue;
            _ = cwd.statFile(io, path, .{}) catch
                fatal("Cannot open {s}. To reindent to a style, attach it: --reindent={s}", .{ path, path });
        }
    }

    const pinned_only = pinned or migrate or reindent != null;
    if (freeze and pinned_only) {
        fatal("--freeze expands pending URLs and cannot be combined with --pinned, --migrate or --reindent", .{});
    }
    if (pinned_only and new_slice_indent != null) {
        fatal("--indent applies to the slices an update creates, and --pinned, --migrate and --reindent create none", .{});
    }

    // Find repo root by walking up parent directories looking for .git
    var repo_root = cwd;
    var search_dir = cwd;
    var repo_root_found = false;
    var current_path_buffer: [4096]u8 = undefined;
    var parent_path_buffer: [4096]u8 = undefined;
    var current_path_len = cwd.realPathFile(io, ".", &current_path_buffer) catch 0;
    while (true) {
        if (search_dir.statFile(io, ".git", .{})) |_| {
            repo_root = search_dir;
            repo_root_found = true;
            break;
        } else |_| {}
        const parent = search_dir.openDir(io, "..", .{}) catch break;
        const parent_path_len = parent.realPathFile(io, ".", &parent_path_buffer) catch 0;
        // At the filesystem root ".." resolves to the same directory forever
        const at_root = std.mem.eql(
            u8,
            current_path_buffer[0..current_path_len],
            parent_path_buffer[0..parent_path_len],
        );
        if (search_dir.handle != cwd.handle) search_dir.close(io);
        if (at_root) {
            parent.close(io);
            break;
        }
        search_dir = parent;
        current_path_len = parent_path_len;
        @memcpy(current_path_buffer[0..current_path_len], parent_path_buffer[0..current_path_len]);
    }

    const cache_dir_name = ".copyv-cache";
    var cache_is_new = true;
    repo_root.createDir(io, cache_dir_name, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => cache_is_new = false,
        else => return err,
    };
    const cache_dir = try repo_root.openDir(io, cache_dir_name, .{});

    const recorded_version: usize = recordedMigrationVersion(io, gpa, repo_root) orelse unrecorded: {
        // With no record and no cache either, this is taken to be the first
        // use of copyv here, with nothing to migrate. A cache without a
        // record was left by a version from before the record existed.
        if (!cache_is_new or migrate) break :unrecorded 0;
        try writeMigrationVersion(io, repo_root);
        break :unrecorded migration_version;
    };
    // What a newer version writes is unknown here, and writing slices the old
    // way beside it would leave them behind a record that says they are
    // current. No option overrides this, a migration included.
    if (recorded_version > migration_version) {
        fatal(
            "This repository's slices were last written by a newer version of copyv " ++
                "({s} says {d}, and this copyv is at {d}). Upgrade copyv to use it here.",
            .{ migration_version_file, recorded_version, migration_version },
        );
    }
    const needs_migration = recorded_version < migration_version;
    if (needs_migration and !migrate and !skip_migrate) {
        fatal(
            "This repository's slices were last written by an older version of copyv.\n" ++
                "Run `copyv --migrate <path>...` first. It moves no slice to a newer version, so the " ++
                "result can be reviewed and committed on its own. Add --reindent=<style> to choose how " ++
                "the slices are indented as they are migrated.\n" ++
                "To continue without migrating, pass --skip-migrate.",
            .{},
        );
    }

    var sha_cache = ShaCache.init(std.heap.page_allocator);
    defer sha_cache.deinit();
    var hosts: Hosts = .{ .client = .{ .allocator = gpa, .io = io } };
    defer hosts.client.deinit();
    var unmigrated: usize = 0;

    const ctx = GlobalContext{
        .arena = arena,
        .io = io,
        .environ = init.environ_map,
        .cache_dir = cache_dir,
        .sha_cache = &sha_cache,
        .hosts = &hosts,
        .platform_filter = current_filter.*,
        .debug_indent = debug_indent,
        .verbose = verbose,
        .use_gitignore = repo_root_found,
        .update_mode = update_mode,
        .pinned = pinned,
        .rerange = rerange,
        .freeze = freeze,
        .force_eol = force_eol,
        .force_sha = force_sha,
        .migrate = migrate,
        .reindent = reindent,
        .new_slice_indent = new_slice_indent,
        .unmigrated = &unmigrated,
    };

    for (paths.items) |path| {
        const stat = cwd.statFile(io, path, .{}) catch |err| {
            fatal("Cannot open {s}: {t}", .{ path, err });
        };

        if (rerange) |request| {
            if (stat.kind != .file) fatal("--rerange requires one destination file", .{});
            updateFile(ctx, cwd, path) catch |err| switch (err) {
                error.NoMatchingSlice => fatal("{s}: no matching pinned slice overlaps upstream lines {d}-{d}", .{ path, request.range.start, request.range.end }),
                error.AmbiguousSlices => fatal("{s}: multiple slices match. Narrow the source path or range to select one slice.", .{path}),
                error.RangeOutsideSource => fatal("Requested range exceeds the pinned source in {s}", .{path}),
                error.EditedEdge => fatal("{s}: the new range would remove local edits. Move or resolve those edits first. The file was left untouched.", .{path}),
                else => return err,
            };
        } else try recursivelyUpdate(ctx, cwd, path, stat.kind);
    }

    if (unmigrated > 0) {
        fatal(
            "Left {d} slice(s) untouched because their pinned source could not be fetched (see the " ++
                "warnings above). Restore access to those sources and rerun.{s}",
            .{ unmigrated, if (migrate) " Until then the migration is not recorded." else "" },
        );
    }

    // Whatever paths were given, a migration marks the repository up to date:
    // the user decides which directories hold slices worth visiting.
    if (migrate and needs_migration) try writeMigrationVersion(io, repo_root);
}
