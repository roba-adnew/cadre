//! Finds the git repository a directory belongs to by reading `.git` on disk
//! (no `git` subprocess).
const std = @import("std");

const log = std.log.scoped(.git_dir);

pub const GitContext = struct {
    gitdir: []const u8,
    /// The main repo's .git directory: the same for all its worktrees.
    commondir: []const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *GitContext) void {
        self.allocator.free(self.gitdir);
        self.allocator.free(self.commondir);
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
            const commondir = try resolveCommonDir(allocator, gitdir);
            allocator.free(current);
            return GitContext{ .gitdir = gitdir, .commondir = commondir, .allocator = allocator };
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
                const commondir = try resolveCommonDir(allocator, resolved);
                allocator.free(current);
                return GitContext{ .gitdir = resolved, .commondir = commondir, .allocator = allocator };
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

/// A number naming the repository `cwd` is in, equal for its subfolders and all
/// its worktrees. Null outside a repo.
pub fn repoKey(allocator: std.mem.Allocator, cwd: []const u8) ?u64 {
    if (!std.fs.path.isAbsolute(cwd)) return null;
    var ctx = (find(allocator, cwd) catch |err| {
        log.warn("failed to find the repo of {s}: {}", .{ cwd, err });
        return null;
    }) orelse return null;
    defer ctx.deinit();
    return std.hash.Wyhash.hash(0, ctx.commondir);
}

test "repoKey matches subfolders and worktrees, not other repos" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makePath("one/.git/worktrees/wt");
    try tmp.dir.makePath("one/src/deep");
    try tmp.dir.makePath("two/.git");
    try tmp.dir.makePath("wt");
    try tmp.dir.writeFile(.{ .sub_path = "one/.git/worktrees/wt/commondir", .data = "../..\n" });
    try tmp.dir.writeFile(.{ .sub_path = "wt/.git", .data = "gitdir: ../one/.git/worktrees/wt\n" });

    const root = try tmp.dir.realpathAlloc(allocator, ".");
    defer allocator.free(root);
    var keys: [4]?u64 = undefined;
    for ([_][]const u8{ "one", "one/src/deep", "wt", "two" }, &keys) |sub, *key| {
        const path = try std.fs.path.join(allocator, &.{ root, sub });
        defer allocator.free(path);
        key.* = repoKey(allocator, path);
        try std.testing.expect(key.* != null);
    }
    try std.testing.expectEqual(keys[0], keys[1]);
    try std.testing.expectEqual(keys[0], keys[2]);
    try std.testing.expect(keys[0].? != keys[3].?);
    try std.testing.expectEqual(@as(?u64, null), repoKey(allocator, "/"));
}
