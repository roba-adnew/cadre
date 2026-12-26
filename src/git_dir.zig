//! Finds the git repository a directory belongs to by reading `.git` on disk
//! (no `git` subprocess).
const std = @import("std");

const log = std.log.scoped(.git_dir);

pub const GitContext = struct {
    gitdir: []const u8,
    /// The main repo's .git directory: the same for all its worktrees.
    commondir: []const u8,
    /// The checkout's top folder: a worktree's own.
    top: []const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *GitContext) void {
        self.allocator.free(self.gitdir);
        self.allocator.free(self.commondir);
        self.allocator.free(self.top);
    }
};

pub fn readTrimmedFile(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const file = try std.fs.openFileAbsolute(path, .{});
    defer file.close();
    const contents = try file.readToEndAlloc(allocator, 4096);
    defer allocator.free(contents);
    const trimmed = std.mem.trim(u8, contents, " \t\r\n");
    return allocator.dupe(u8, trimmed);
}

/// The git directory `cwd` is in, looking up through its parents. Null outside a repo.
pub fn find(allocator: std.mem.Allocator, cwd: []const u8) !?GitContext {
    var current = try allocator.dupe(u8, cwd);
    errdefer allocator.free(current);

    while (true) {
        const candidate = std.fs.path.join(allocator, &.{ current, ".git" }) catch |err| {
            log.warn("failed to join .git path: {}", .{err});
            break;
        };
        defer allocator.free(candidate);

        if (std.fs.openDirAbsolute(candidate, .{})) |dir| {
            var owned_dir = dir;
            owned_dir.close();
            const gitdir = try allocator.dupe(u8, candidate);
            errdefer allocator.free(gitdir);
            const commondir = try resolveCommonDir(allocator, gitdir);
            return GitContext{ .gitdir = gitdir, .commondir = commondir, .top = current, .allocator = allocator };
        } else |_| {
            // .git file case
            if (std.fs.openFileAbsolute(candidate, .{})) |file| {
                defer file.close();
                const gitdir_line = readTrimmedFile(allocator, candidate) catch |err| {
                    log.warn("failed to read .git file: {}", .{err});
                    break;
                };
                defer allocator.free(gitdir_line);
                if (!std.mem.startsWith(u8, gitdir_line, "gitdir:")) {
                    break;
                }
                const path_part = std.mem.trim(u8, gitdir_line["gitdir:".len..], " \t");
                const base_dir = std.fs.path.dirname(candidate) orelse ".";
                const resolved = std.fs.path.resolve(allocator, &.{ base_dir, path_part }) catch |err| {
                    log.warn("failed to resolve gitdir path: {}", .{err});
                    break;
                };
                errdefer allocator.free(resolved);
                const commondir = try resolveCommonDir(allocator, resolved);
                return GitContext{ .gitdir = resolved, .commondir = commondir, .top = current, .allocator = allocator };
            } else |_| {}
        }

        // climb up
        const parent = std.fs.path.dirname(current) orelse break;
        const parent_copy = try allocator.dupe(u8, parent);
        allocator.free(current);
        current = parent_copy;
    }

    allocator.free(current);
    return null;
}

fn resolveCommonDir(allocator: std.mem.Allocator, gitdir: []const u8) ![]const u8 {
    const commondir_path = std.fs.path.join(allocator, &.{ gitdir, "commondir" }) catch {
        return allocator.dupe(u8, gitdir);
    };
    defer allocator.free(commondir_path);

    const commondir_rel = readTrimmedFile(allocator, commondir_path) catch {
        return allocator.dupe(u8, gitdir);
    };
    defer allocator.free(commondir_rel);

    if (commondir_rel.len == 0) {
        return allocator.dupe(u8, gitdir);
    }

    if (std.fs.path.isAbsolute(commondir_rel)) {
        return allocator.dupe(u8, commondir_rel);
    }

    return std.fs.path.resolve(allocator, &.{ gitdir, commondir_rel });
}

/// The repository a directory is in, and where in it.
pub const Place = struct {
    /// A number naming the repository, equal for its subfolders and all its worktrees.
    key: u64,
    /// The main checkout's folder name.
    repo: []const u8,
    /// A worktree's folder name, else the branch; empty on main (or master),
    /// a commit's first seven characters when no branch is checked out.
    branch: []const u8,

    pub fn deinit(self: Place, allocator: std.mem.Allocator) void {
        allocator.free(self.repo);
        allocator.free(self.branch);
    }

    pub fn eql(a: Place, b: Place) bool {
        return a.key == b.key and std.mem.eql(u8, a.repo, b.repo) and std.mem.eql(u8, a.branch, b.branch);
    }
};

/// Null outside a repo. The caller owns the result.
pub fn placeOf(allocator: std.mem.Allocator, cwd: []const u8) ?Place {
    if (!std.fs.path.isAbsolute(cwd)) return null;
    return findPlace(allocator, cwd) catch |err| {
        log.warn("failed to find the repo of {s}: {}", .{ cwd, err });
        return null;
    };
}

fn findPlace(allocator: std.mem.Allocator, cwd: []const u8) !?Place {
    var ctx = (try find(allocator, cwd)) orelse return null;
    defer ctx.deinit();
    const common_name = std.fs.path.basename(ctx.commondir);
    const repo = if (std.mem.eql(u8, common_name, ".git"))
        std.fs.path.basename(std.fs.path.dirname(ctx.commondir) orelse "/")
    else // a bare repo, or a submodule's directory
        std.mem.trimRight(u8, if (std.mem.endsWith(u8, common_name, ".git")) common_name[0 .. common_name.len - 4] else common_name, "/");
    var head_buf: [512]u8 = undefined;
    const branch = if (!std.mem.eql(u8, ctx.gitdir, ctx.commondir))
        std.fs.path.basename(ctx.top)
    else
        try readBranch(allocator, ctx.gitdir, &head_buf);

    const repo_owned = try allocator.dupe(u8, repo);
    errdefer allocator.free(repo_owned);
    return .{ .key = std.hash.Wyhash.hash(0, ctx.commondir), .repo = repo_owned, .branch = try allocator.dupe(u8, branch) };
}

/// The branch HEAD names, for show; "" for main, or when HEAD can't be read.
fn readBranch(allocator: std.mem.Allocator, gitdir: []const u8, buf: *[512]u8) ![]const u8 {
    const path = try std.fs.path.join(allocator, &.{ gitdir, "HEAD" });
    defer allocator.free(path);
    const raw = std.fs.cwd().readFile(path, buf) catch |err| {
        log.debug("no HEAD in {s}: {}", .{ gitdir, err });
        return "";
    };
    const head = std.mem.trim(u8, raw, " \t\r\n");
    const prefix = "ref: refs/heads/";
    if (!std.mem.startsWith(u8, head, prefix)) return head[0..@min(7, head.len)];
    const branch = head[prefix.len..];
    for ([_][]const u8{ "main", "master" }) |usual| {
        if (std.mem.eql(u8, branch, usual)) return "";
    }
    return branch;
}

test "placeOf: one repo for subfolders and worktrees, named with its branch or worktree" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makePath("one/.git/worktrees/wt1");
    try tmp.dir.makePath("one/src/deep");
    try tmp.dir.makePath("two/.git");
    try tmp.dir.makePath("three/.git");
    try tmp.dir.makePath("wt");
    try tmp.dir.writeFile(.{ .sub_path = "one/.git/HEAD", .data = "ref: refs/heads/main\n" });
    try tmp.dir.writeFile(.{ .sub_path = "one/.git/worktrees/wt1/commondir", .data = "../..\n" });
    try tmp.dir.writeFile(.{ .sub_path = "wt/.git", .data = "gitdir: ../one/.git/worktrees/wt1\n" });
    try tmp.dir.writeFile(.{ .sub_path = "two/.git/HEAD", .data = "ref: refs/heads/feat/fast-search\n" });
    try tmp.dir.writeFile(.{ .sub_path = "three/.git/HEAD", .data = "0123456789abcdef0123456789abcdef01234567\n" });

    const root = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(root);
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "one", "one", "" },
        .{ "one/src/deep", "one", "" },
        .{ "wt", "one", "wt" },
        .{ "two", "two", "feat/fast-search" },
        .{ "three", "three", "0123456" },
    };
    var keys: [cases.len]u64 = undefined;
    for (cases, &keys) |case, *key| {
        const path = try std.fs.path.join(allocator, &.{ root, case[0] });
        defer allocator.free(path);
        const place = placeOf(allocator, path) orelse return error.TestUnexpectedNull;
        defer place.deinit(allocator);
        key.* = place.key;
        try std.testing.expectEqualStrings(case[1], place.repo);
        try std.testing.expectEqualStrings(case[2], place.branch);
    }
    try std.testing.expectEqual(keys[0], keys[1]);
    try std.testing.expectEqual(keys[0], keys[2]);
    try std.testing.expect(keys[0] != keys[3]);
    try std.testing.expect(placeOf(allocator, "/") == null);
}
