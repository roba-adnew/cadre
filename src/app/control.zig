const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const atomic = std.atomic;

const log = std.log.scoped(.control);

pub const max_message_bytes: usize = 64 * 1024;
/// A state reply lists every terminal, so it gets more room than a request.
const max_state_bytes: usize = 1024 * 1024;
const max_cwd_bytes: usize = 4096;
const max_command_bytes: usize = 16 * 1024;
/// The longest command `run_at_start` takes: what fits CADRE_RESUME_CMD's
/// buffers in shell.zig (512 bytes with the terminator, 560 with the name).
pub const max_start_command_bytes: usize = 511;
const discovery_file_prefix = "cadre_control_";
const discovery_file_suffix = ".json";
const control_request_read_timeout_ms: i64 = 2000;
const control_write_timeout_ms: i32 = 5000;

pub const SpawnErrorCode = enum {
    invalid_request,
    app_not_running,
    full_grid,
    invalid_cwd,
    spawn_failed,
    not_found, // ponytail: shared error enum across spawn + close; only close uses this one.

    pub fn jsonString(self: SpawnErrorCode) []const u8 {
        return switch (self) {
            .invalid_request => "invalid_request",
            .app_not_running => "app_not_running",
            .full_grid => "full_grid",
            .invalid_cwd => "invalid_cwd",
            .spawn_failed => "spawn_failed",
            .not_found => "not_found",
        };
    }

    pub fn fromString(value: []const u8) ?SpawnErrorCode {
        if (std.mem.eql(u8, value, "invalid_request")) return .invalid_request;
        if (std.mem.eql(u8, value, "app_not_running")) return .app_not_running;
        if (std.mem.eql(u8, value, "full_grid")) return .full_grid;
        if (std.mem.eql(u8, value, "invalid_cwd")) return .invalid_cwd;
        if (std.mem.eql(u8, value, "spawn_failed")) return .spawn_failed;
        if (std.mem.eql(u8, value, "not_found")) return .not_found;
        return null;
    }
};

pub const SpawnRequest = struct {
    cwd: []const u8,
    command: ?[]const u8 = null,
    display_name: ?[]const u8 = null,
    /// Run `command` from the shell's startup, once its rc has loaded, as a
    /// restored terminal's resume command is, instead of typing it into the
    /// terminal: nothing shows as typed, and no reply the terminal sends the
    /// shell meanwhile can end up in front of it. zsh only.
    run_at_start: bool = false,

    pub fn deinit(self: *SpawnRequest, allocator: std.mem.Allocator) void {
        allocator.free(self.cwd);
        if (self.command) |command| allocator.free(command);
        if (self.display_name) |display_name| allocator.free(display_name);
        self.* = undefined;
    }
};

pub const SpawnSuccess = struct {
    session_id: usize,
    slot_index: usize,
    /// Index of the window the session was placed in (the focused one).
    window_index: usize = 0,
};

pub const SpawnFailure = struct {
    code: SpawnErrorCode,
    message: []const u8,
};

pub const SpawnResponse = union(enum) {
    success: SpawnSuccess,
    failure: SpawnFailure,
};

pub const OwnedSpawnResponse = struct {
    response: SpawnResponse,
    owned_message: ?[]const u8 = null,

    pub fn deinit(self: *OwnedSpawnResponse, allocator: std.mem.Allocator) void {
        if (self.owned_message) |message| {
            allocator.free(message);
            self.owned_message = null;
        }
    }
};

pub const RuntimeWake = struct {
    context: ?*anyopaque,
    callback: *const fn (?*anyopaque) void,

    pub fn notify(self: RuntimeWake) void {
        self.callback(self.context);
    }
};

pub const SpawnCompletion = struct {
    mutex: std.Thread.Mutex = .{},
    condition: std.Thread.Condition = .{},
    completed: bool = false,
    response: SpawnResponse = undefined,

    pub fn complete(self: *SpawnCompletion, response: SpawnResponse) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.response = response;
        self.completed = true;
        self.condition.signal();
    }

    pub fn wait(self: *SpawnCompletion) SpawnResponse {
        self.mutex.lock();
        defer self.mutex.unlock();

        while (!self.completed) {
            self.condition.wait(&self.mutex);
        }
        return self.response;
    }
};

pub const PendingSpawn = struct {
    request: SpawnRequest,
    completion: *SpawnCompletion,
};

pub const SpawnQueue = struct {
    mutex: std.Thread.Mutex = .{},
    items: std.ArrayListUnmanaged(PendingSpawn) = .empty,

    pub fn deinit(self: *SpawnQueue, allocator: std.mem.Allocator) void {
        self.items.deinit(allocator);
    }

    pub fn push(self: *SpawnQueue, allocator: std.mem.Allocator, item: PendingSpawn) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.items.append(allocator, item);
    }

    pub fn drainAll(self: *SpawnQueue) std.ArrayListUnmanaged(PendingSpawn) {
        self.mutex.lock();
        defer self.mutex.unlock();
        const items = self.items;
        self.items = .empty;
        return items;
    }
};

pub const CloseRequest = struct {
    session_id: ?usize = null,
    slot_index: ?usize = null,
    /// `op:"reveal"`: show the session in the grid instead of closing it.
    // ponytail: reveal rides the close request/queue/response, since all three
    // are "one identifier in, session_id out"; split it out if the shapes diverge.
    reveal: bool = false,
};

pub const CloseSuccess = struct {
    session_id: usize,
};

pub const CloseResponse = union(enum) {
    success: CloseSuccess,
    failure: SpawnFailure,
};

pub const OwnedCloseResponse = struct {
    response: CloseResponse,
    owned_message: ?[]const u8 = null,

    pub fn deinit(self: *OwnedCloseResponse, allocator: std.mem.Allocator) void {
        if (self.owned_message) |message| {
            allocator.free(message);
            self.owned_message = null;
        }
    }
};

// ponytail: deliberately parallel to SpawnCompletion/SpawnQueue rather than a
// generic Completion(T)/Queue(T) — the lint pass rejects type-returning fns.
pub const CloseCompletion = struct {
    mutex: std.Thread.Mutex = .{},
    condition: std.Thread.Condition = .{},
    completed: bool = false,
    response: CloseResponse = undefined,

    pub fn complete(self: *CloseCompletion, response: CloseResponse) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.response = response;
        self.completed = true;
        self.condition.signal();
    }

    pub fn wait(self: *CloseCompletion) CloseResponse {
        self.mutex.lock();
        defer self.mutex.unlock();

        while (!self.completed) {
            self.condition.wait(&self.mutex);
        }
        return self.response;
    }
};

pub const PendingClose = struct {
    request: CloseRequest,
    completion: *CloseCompletion,
};

pub const CloseQueue = struct {
    mutex: std.Thread.Mutex = .{},
    items: std.ArrayListUnmanaged(PendingClose) = .empty,

    pub fn deinit(self: *CloseQueue, allocator: std.mem.Allocator) void {
        self.items.deinit(allocator);
    }

    pub fn push(self: *CloseQueue, allocator: std.mem.Allocator, item: PendingClose) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.items.append(allocator, item);
    }

    pub fn drainAll(self: *CloseQueue) std.ArrayListUnmanaged(PendingClose) {
        self.mutex.lock();
        defer self.mutex.unlock();
        const items = self.items;
        self.items = .empty;
        return items;
    }
};

/// How long a state or snapshot request waits for the runtime to answer.
const query_wait_ns: u64 = 2 * std.time.ns_per_s;

/// What a `QuerySlot` asks the runtime for.
pub const Query = union(enum) {
    /// `op:"state"`: windows and terminals (`cadre state`, list_sessions).
    state,
    /// `op:"snapshot"`: a window's next frame saved as a PNG (`cadre snapshot`);
    /// null = the focused window.
    snapshot: ?usize,
};

/// The state/snapshot hand-off: the control thread asks, the runtime answers
/// with a JSON reply line on its next frame. One slot is enough, since the
/// control thread serves one connection at a time.
pub const QuerySlot = struct {
    mutex: std.Thread.Mutex = .{},
    condition: std.Thread.Condition = .{},
    wanted: ?Query = null,
    /// The reply line, allocated by the runtime, freed by the control thread.
    json: ?[]u8 = null,

    /// Runtime: the query being waited for, if any.
    pub fn pending(self: *QuerySlot) ?Query {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.wanted;
    }

    /// Runtime: hand the reply over (null when none could be made).
    pub fn fulfil(self: *QuerySlot, allocator: std.mem.Allocator, json: ?[]u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.wanted == null) {
            // The asker timed out and left.
            if (json) |bytes| allocator.free(bytes);
            return;
        }
        self.json = json;
        self.wanted = null;
        self.condition.signal();
    }

    /// Control thread: ask and wait for the reply; null on timeout.
    fn take(self: *QuerySlot, query: Query, runtime_wake: ?RuntimeWake) ?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.wanted = query;
        if (runtime_wake) |waker| waker.notify();
        while (self.wanted != null) {
            self.condition.timedWait(&self.mutex, query_wait_ns) catch {
                self.wanted = null;
                return null;
            };
        }
        const json = self.json;
        self.json = null;
        return json;
    }
};

pub const ParseSpawnRequestError = error{
    ExpectedObject,
    MissingCwd,
    InvalidCwd,
    InvalidCommand,
    InvalidDisplayName,
    InvalidRunAtStart,
    StartCommandTooLong,
    UnknownField,
    OutOfMemory,
};

pub fn parseSpawnRequestFromValue(
    allocator: std.mem.Allocator,
    value: std.json.Value,
) ParseSpawnRequestError!SpawnRequest {
    if (value != .object) return error.ExpectedObject;
    const object = value.object;

    var request = SpawnRequest{
        .cwd = undefined,
    };
    var have_cwd = false;
    var have_command = false;
    var have_display_name = false;
    errdefer {
        if (have_cwd) allocator.free(request.cwd);
        if (request.command) |command| allocator.free(command);
        if (request.display_name) |display_name| allocator.free(display_name);
    }

    var iter = object.iterator();
    while (iter.next()) |entry| {
        const key = entry.key_ptr.*;
        const field_value = entry.value_ptr.*;

        if (std.mem.eql(u8, key, "cwd")) {
            if (have_cwd) return error.InvalidCwd;
            if (field_value != .string) return error.InvalidCwd;
            request.cwd = duplicateValidatedString(allocator, field_value.string, max_cwd_bytes, true) catch |err| switch (err) {
                error.EmptyString, error.StringTooLong, error.NulByte => return error.InvalidCwd,
                error.OutOfMemory => return error.OutOfMemory,
            };
            have_cwd = true;
            continue;
        }

        if (std.mem.eql(u8, key, "command")) {
            if (have_command) return error.InvalidCommand;
            have_command = true;
            if (field_value == .null) {
                request.command = null;
                continue;
            }
            if (field_value != .string) return error.InvalidCommand;
            request.command = duplicateValidatedString(allocator, field_value.string, max_command_bytes, true) catch |err| switch (err) {
                error.EmptyString, error.StringTooLong, error.NulByte => return error.InvalidCommand,
                error.OutOfMemory => return error.OutOfMemory,
            };
            continue;
        }

        if (std.mem.eql(u8, key, "display_name")) {
            if (have_display_name) return error.InvalidDisplayName;
            have_display_name = true;
            if (field_value == .null) {
                request.display_name = null;
                continue;
            }
            if (field_value != .string) return error.InvalidDisplayName;
            request.display_name = duplicateValidatedString(allocator, field_value.string, 512, true) catch |err| switch (err) {
                error.EmptyString, error.StringTooLong, error.NulByte => return error.InvalidDisplayName,
                error.OutOfMemory => return error.OutOfMemory,
            };
            continue;
        }

        if (std.mem.eql(u8, key, "run_at_start")) {
            if (field_value != .bool) return error.InvalidRunAtStart;
            request.run_at_start = field_value.bool;
            continue;
        }

        return error.UnknownField;
    }

    if (!have_cwd) return error.MissingCwd;
    if (request.run_at_start) {
        if (request.command) |command| {
            if (command.len > max_start_command_bytes) return error.StartCommandTooLong;
        }
    }
    return request;
}

const DuplicateStringError = error{
    EmptyString,
    StringTooLong,
    NulByte,
    OutOfMemory,
};

fn duplicateValidatedString(
    allocator: std.mem.Allocator,
    value: []const u8,
    max_len: usize,
    reject_empty: bool,
) DuplicateStringError![]const u8 {
    if (reject_empty and value.len == 0) return error.EmptyString;
    if (value.len > max_len) return error.StringTooLong;
    if (std.mem.indexOfScalar(u8, value, 0) != null) return error.NulByte;
    return try allocator.dupe(u8, value);
}

pub fn getControlSocketPath(allocator: std.mem.Allocator) ![:0]u8 {
    var base = try controlRuntimeDirAlloc(allocator);
    defer base.deinit(allocator);
    try ensureControlRuntimeDir(base);

    const pid = std.c.getpid();
    const socket_name = try std.fmt.allocPrint(allocator, "cadre_control_{d}.sock", .{pid});
    defer allocator.free(socket_name);
    return try std.fs.path.joinZ(allocator, &.{ base.path, socket_name });
}

pub fn getControlDiscoveryPath(allocator: std.mem.Allocator) ![]u8 {
    var base = try controlRuntimeDirAlloc(allocator);
    defer base.deinit(allocator);
    try ensureControlRuntimeDir(base);

    const file_name = try controlDiscoveryFileNameAlloc(allocator);
    defer allocator.free(file_name);
    return try std.fs.path.join(allocator, &.{ base.path, file_name });
}

const ControlRuntimeDir = struct {
    path: []u8,
    managed: bool,

    fn deinit(self: *ControlRuntimeDir, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        self.* = undefined;
    }
};

fn controlRuntimeDirAlloc(allocator: std.mem.Allocator) !ControlRuntimeDir {
    if (std.posix.getenv("XDG_RUNTIME_DIR")) |runtime_dir| {
        return .{
            .path = try allocator.dupe(u8, runtime_dir),
            .managed = false,
        };
    }

    return .{
        .path = try fallbackControlRuntimeDirAlloc(allocator),
        .managed = true,
    };
}

fn fallbackControlRuntimeDirAlloc(allocator: std.mem.Allocator) ![]u8 {
    if (std.posix.getenv("HOME")) |home| {
        if (builtin.os.tag == .macos) {
            return try std.fs.path.join(allocator, &.{ home, "Library", "Caches", "Cadre", "runtime" });
        }
        return try std.fs.path.join(allocator, &.{ home, ".cache", "cadre", "runtime" });
    }

    return try std.fmt.allocPrint(allocator, "/tmp/cadre-{d}", .{posix.getuid()});
}

fn ensureControlRuntimeDir(runtime_dir: ControlRuntimeDir) !void {
    if (!runtime_dir.managed) return;

    try std.fs.cwd().makePath(runtime_dir.path);
    try posix.fchmodat(posix.AT.FDCWD, runtime_dir.path, 0o700, 0);
}

fn controlDiscoveryFileNameAlloc(allocator: std.mem.Allocator) ![]u8 {
    return try std.fmt.allocPrint(
        allocator,
        "{s}{d}_{d}{s}",
        .{ discovery_file_prefix, posix.getuid(), std.c.getpid(), discovery_file_suffix },
    );
}

fn controlDiscoveryFilePrefixAlloc(allocator: std.mem.Allocator) ![]u8 {
    return try std.fmt.allocPrint(allocator, "{s}{d}_", .{ discovery_file_prefix, posix.getuid() });
}

fn isOwnControlDiscoveryFileName(file_name: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, file_name, prefix) and std.mem.endsWith(u8, file_name, discovery_file_suffix);
}

const ControlContext = struct {
    allocator: std.mem.Allocator,
    socket_path: [:0]const u8,
    discovery_path: []const u8,
    spawn_queue: *SpawnQueue,
    close_queue: *CloseQueue,
    query_slot: *QuerySlot,
    stop: *atomic.Value(bool),
    runtime_wake: ?RuntimeWake,
};

pub fn startControlThread(
    allocator: std.mem.Allocator,
    socket_path: [:0]const u8,
    discovery_path: []const u8,
    spawn_queue: *SpawnQueue,
    close_queue: *CloseQueue,
    query_slot: *QuerySlot,
    stop: *atomic.Value(bool),
    runtime_wake: ?RuntimeWake,
) std.Thread.SpawnError!std.Thread {
    _ = std.posix.unlink(socket_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => log.warn("failed to unlink control socket: {}", .{err}),
    };

    const ctx = ControlContext{
        .allocator = allocator,
        .socket_path = socket_path,
        .discovery_path = discovery_path,
        .spawn_queue = spawn_queue,
        .close_queue = close_queue,
        .query_slot = query_slot,
        .stop = stop,
        .runtime_wake = runtime_wake,
    };
    return try std.Thread.spawn(.{}, controlThreadMain, .{ctx});
}

pub fn cleanupControlFiles(socket_path: [:0]const u8, discovery_path: []const u8) void {
    _ = std.posix.unlink(socket_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => log.warn("failed to unlink control socket during cleanup: {}", .{err}),
    };
    std.fs.deleteFileAbsolute(discovery_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => log.warn("failed to delete control discovery file: {}", .{err}),
    };
}

pub fn failPending(
    queue: *SpawnQueue,
    allocator: std.mem.Allocator,
    code: SpawnErrorCode,
    message: []const u8,
) void {
    var pending = queue.drainAll();
    defer pending.deinit(allocator);
    for (pending.items) |*item| {
        item.completion.complete(.{ .failure = .{ .code = code, .message = message } });
        item.request.deinit(allocator);
    }
}

pub fn failPendingClose(
    queue: *CloseQueue,
    allocator: std.mem.Allocator,
    code: SpawnErrorCode,
    message: []const u8,
) void {
    var pending = queue.drainAll();
    defer pending.deinit(allocator);
    for (pending.items) |*item| {
        item.completion.complete(.{ .failure = .{ .code = code, .message = message } });
    }
}

fn controlThreadMain(ctx: ControlContext) !void {
    const addr = try std.net.Address.initUnix(ctx.socket_path);
    const fd = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
    defer posix.close(fd);

    try posix.bind(fd, &addr.any, addr.getOsSockLen());
    try posix.listen(fd, 16);

    const sock_path = std.mem.sliceTo(ctx.socket_path, 0);
    std.posix.fchmodat(posix.AT.FDCWD, sock_path, 0o600, 0) catch |err| {
        log.warn("failed to chmod control socket: {}", .{err});
    };
    writeDiscoveryFile(ctx.allocator, ctx.discovery_path, sock_path) catch |err| {
        log.warn("failed to write control discovery file: {}", .{err});
    };

    setFdNonBlocking(fd, "control socket");

    while (!ctx.stop.load(.seq_cst)) {
        const conn_fd = posix.accept(fd, null, null, 0) catch |err| switch (err) {
            error.WouldBlock => {
                std.Thread.sleep(std.time.ns_per_ms * 10);
                continue;
            },
            else => {
                log.debug("control accept error: {}", .{err});
                continue;
            },
        };
        setFdNonBlocking(conn_fd, "control connection");
        handleControlConnection(ctx.allocator, conn_fd, ctx.spawn_queue, ctx.close_queue, ctx.query_slot, ctx.runtime_wake);
        posix.close(conn_fd);
    }
}

fn setFdNonBlocking(fd: posix.fd_t, context: []const u8) void {
    const flags = posix.fcntl(fd, posix.F.GETFL, 0) catch |err| {
        log.warn("failed to get {s} flags: {}", .{ context, err });
        return;
    };

    var o_flags: posix.O = @bitCast(@as(u32, @intCast(flags)));
    o_flags.NONBLOCK = true;
    if (posix.fcntl(fd, posix.F.SETFL, @as(u32, @bitCast(o_flags)))) |_| {} else |err| {
        log.warn("failed to set {s} non-blocking: {}", .{ context, err });
    }
}

/// True when the parsed request carries `op:"close"` or `op:"reveal"`; spawn requests never do.
fn isCloseRequest(value: std.json.Value) bool {
    if (value != .object) return false;
    const op_value = value.object.get("op") orelse return false;
    if (op_value != .string) return false;
    return std.mem.eql(u8, op_value.string, "close") or std.mem.eql(u8, op_value.string, "reveal");
}

/// The query an `op:"state"` or `op:"snapshot"` request asks for, else null.
/// A snapshot takes an optional `"window"` index.
fn queryOf(value: std.json.Value) ?Query {
    if (value != .object) return null;
    const op_value = value.object.get("op") orelse return null;
    if (op_value != .string) return null;
    if (std.mem.eql(u8, op_value.string, "state")) return .state;
    if (!std.mem.eql(u8, op_value.string, "snapshot")) return null;
    const window = value.object.get("window") orelse return .{ .snapshot = null };
    // ponytail: a window that isn't a non-negative integer reads as the focused one.
    return .{ .snapshot = if (window == .integer and window.integer >= 0) @intCast(window.integer) else null };
}

fn handleControlConnection(
    allocator: std.mem.Allocator,
    conn_fd: posix.fd_t,
    spawn_queue: *SpawnQueue,
    close_queue: *CloseQueue,
    query_slot: *QuerySlot,
    runtime_wake: ?RuntimeWake,
) void {
    const bytes = readLineFromFdWithTimeout(allocator, conn_fd, max_message_bytes, control_request_read_timeout_ms) catch |err| {
        log.debug("failed to read control request: {}", .{err});
        writeControlResponse(conn_fd, .{ .failure = .{
            .code = .invalid_request,
            .message = "invalid control request",
        } }) catch |write_err| {
            log.debug("failed to write invalid control request response: {}", .{write_err});
        };
        return;
    };
    defer allocator.free(bytes);

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch {
        writeControlResponse(conn_fd, .{ .failure = .{
            .code = .invalid_request,
            .message = "request is not valid JSON",
        } }) catch |write_err| {
            log.debug("failed to write invalid JSON control response: {}", .{write_err});
        };
        return;
    };
    defer parsed.deinit();

    if (isCloseRequest(parsed.value)) {
        handleCloseConnection(allocator, conn_fd, parsed.value, close_queue, runtime_wake);
        return;
    }

    if (queryOf(parsed.value)) |query| {
        const json = query_slot.take(query, runtime_wake) orelse {
            writeControlResponse(conn_fd, .{ .failure = .{
                .code = .app_not_running,
                .message = "Cadre did not answer in time",
            } }) catch |err| {
                log.debug("failed to write query failure response: {}", .{err});
            };
            return;
        };
        defer allocator.free(json);
        writeAllFd(conn_fd, json) catch |err| {
            log.debug("failed to write query response: {}", .{err});
        };
        return;
    }

    var request = parseSpawnRequestFromValue(allocator, parsed.value) catch |err| {
        writeControlResponse(conn_fd, .{ .failure = .{
            .code = .invalid_request,
            .message = parseErrorMessage(err),
        } }) catch |write_err| {
            log.debug("failed to write invalid spawn request response: {}", .{write_err});
        };
        return;
    };
    errdefer request.deinit(allocator);

    var completion = SpawnCompletion{};
    spawn_queue.push(allocator, .{
        .request = request,
        .completion = &completion,
    }) catch |err| {
        log.warn("failed to queue control request: {}", .{err});
        request.deinit(allocator);
        writeControlResponse(conn_fd, .{ .failure = .{
            .code = .spawn_failed,
            .message = "failed to queue spawn request",
        } }) catch |write_err| {
            log.debug("failed to write queue failure response: {}", .{write_err});
        };
        return;
    };

    if (runtime_wake) |waker| {
        waker.notify();
    }

    const response = completion.wait();
    writeControlResponse(conn_fd, response) catch |err| {
        log.debug("failed to write control response: {}", .{err});
    };
}

fn handleCloseConnection(
    allocator: std.mem.Allocator,
    conn_fd: posix.fd_t,
    value: std.json.Value,
    close_queue: *CloseQueue,
    runtime_wake: ?RuntimeWake,
) void {
    const request = parseCloseRequestFromValue(value) catch |err| {
        writeControlCloseResponse(conn_fd, .{ .failure = .{
            .code = .invalid_request,
            .message = parseCloseErrorMessage(err),
        } }) catch |write_err| {
            log.debug("failed to write invalid close request response: {}", .{write_err});
        };
        return;
    };

    var completion = CloseCompletion{};
    close_queue.push(allocator, .{
        .request = request,
        .completion = &completion,
    }) catch |err| {
        log.warn("failed to queue close request: {}", .{err});
        writeControlCloseResponse(conn_fd, .{ .failure = .{
            .code = .spawn_failed,
            .message = "failed to queue close request",
        } }) catch |write_err| {
            log.debug("failed to write close queue failure response: {}", .{write_err});
        };
        return;
    };

    if (runtime_wake) |waker| {
        waker.notify();
    }

    const response = completion.wait();
    writeControlCloseResponse(conn_fd, response) catch |err| {
        log.debug("failed to write close control response: {}", .{err});
    };
}

pub fn parseErrorMessage(err: ParseSpawnRequestError) []const u8 {
    return switch (err) {
        error.ExpectedObject => "spawn_session arguments must be an object",
        error.MissingCwd => "cwd is required",
        error.InvalidCwd => "cwd must be a non-empty string",
        error.InvalidCommand => "command must be a non-empty string when provided",
        error.InvalidDisplayName => "display_name must be a non-empty string when provided",
        error.InvalidRunAtStart => "run_at_start must be true or false",
        error.StartCommandTooLong => "command is too long to run at start (511 bytes at most); send it without run_at_start",
        error.UnknownField => "spawn_session contains an unsupported field",
        error.OutOfMemory => "out of memory while parsing spawn_session arguments",
    };
}

pub const ParseCloseRequestError = error{
    ExpectedObject,
    MissingIdentifier,
    InvalidSessionId,
    InvalidSlotIndex,
    InvalidOp,
    UnknownField,
};

/// Parses close_session arguments. Accepts an optional `op:"close"` so the same
/// parser handles both the MCP tool arguments and the on-wire control request.
pub fn parseCloseRequestFromValue(value: std.json.Value) ParseCloseRequestError!CloseRequest {
    if (value != .object) return error.ExpectedObject;

    var request = CloseRequest{};
    var have_session = false;
    var have_slot = false;

    var iter = value.object.iterator();
    while (iter.next()) |entry| {
        const key = entry.key_ptr.*;
        const field_value = entry.value_ptr.*;

        if (std.mem.eql(u8, key, "session_id")) {
            if (have_session) return error.InvalidSessionId;
            if (field_value != .integer or field_value.integer < 0) return error.InvalidSessionId;
            request.session_id = @intCast(field_value.integer);
            have_session = true;
            continue;
        }

        if (std.mem.eql(u8, key, "slot_index")) {
            if (have_slot) return error.InvalidSlotIndex;
            if (field_value != .integer or field_value.integer < 0) return error.InvalidSlotIndex;
            request.slot_index = @intCast(field_value.integer);
            have_slot = true;
            continue;
        }

        if (std.mem.eql(u8, key, "op")) {
            if (field_value != .string) return error.InvalidOp;
            if (std.mem.eql(u8, field_value.string, "reveal")) {
                request.reveal = true;
            } else if (!std.mem.eql(u8, field_value.string, "close")) return error.InvalidOp;
            continue;
        }

        return error.UnknownField;
    }

    if (!have_session and !have_slot) return error.MissingIdentifier;
    return request;
}

pub fn parseCloseErrorMessage(err: ParseCloseRequestError) []const u8 {
    return switch (err) {
        error.ExpectedObject => "close_session arguments must be an object",
        error.MissingIdentifier => "session_id or slot_index is required",
        error.InvalidSessionId => "session_id must be a non-negative integer",
        error.InvalidSlotIndex => "slot_index must be a non-negative integer",
        error.InvalidOp => "op must be \"close\" or \"reveal\"",
        error.UnknownField => "close_session contains an unsupported field",
    };
}

fn writeDiscoveryFile(allocator: std.mem.Allocator, path: []const u8, socket_path: []const u8) !void {
    const payload = try discoveryPayloadAlloc(allocator, socket_path);
    defer allocator.free(payload);

    const dir_path = std.fs.path.dirname(path) orelse return error.InvalidDiscoveryPath;
    const base_name = std.fs.path.basename(path);

    var dir = try std.fs.openDirAbsolute(dir_path, .{});
    defer dir.close();

    const temp_name = try std.fmt.allocPrint(
        allocator,
        ".{s}.{x}.tmp",
        .{ base_name, std.crypto.random.int(u64) },
    );
    defer allocator.free(temp_name);

    var file = try dir.createFile(temp_name, .{
        .exclusive = true,
        .mode = 0o600,
    });
    var file_open = true;
    errdefer if (file_open) file.close();
    errdefer deleteTempDiscoveryFile(&dir, temp_name);

    try posix.fchmod(file.handle, 0o600);
    try file.writeAll(payload);
    try file.sync();
    file.close();
    file_open = false;

    try dir.rename(temp_name, base_name);
    log.info("wrote control discovery file {s} for socket {s}", .{ path, socket_path });
}

fn deleteTempDiscoveryFile(dir: *std.fs.Dir, temp_name: []const u8) void {
    dir.deleteFile(temp_name) catch |err| switch (err) {
        error.FileNotFound => {},
        else => log.warn("failed to delete temporary control discovery file {s}: {}", .{ temp_name, err }),
    };
}

fn discoveryPayloadAlloc(allocator: std.mem.Allocator, socket_path: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };

    try json.beginObject();
    try json.objectField("pid");
    try json.write(std.c.getpid());
    try json.objectField("socket_path");
    try json.write(socket_path);
    try json.endObject();
    try out.writer.writeByte('\n');

    return try allocator.dupe(u8, out.written());
}

fn readLineFromFdWithTimeout(
    allocator: std.mem.Allocator,
    fd: posix.fd_t,
    max_bytes: usize,
    timeout_ms: ?i64,
) ![]u8 {
    var buffer: std.ArrayList(u8) = .empty;
    errdefer buffer.deinit(allocator);

    const deadline_ms = if (timeout_ms) |ms| std.time.milliTimestamp() + ms else null;
    var tmp: [512]u8 = undefined;
    while (true) {
        if (deadline_ms) |deadline| {
            const now = std.time.milliTimestamp();
            if (now >= deadline) return error.TimedOut;

            const remaining_ms = deadline - now;
            const poll_timeout: i32 = @intCast(@min(remaining_ms, std.math.maxInt(i32)));
            var fds = [_]posix.pollfd{.{
                .fd = fd,
                .events = posix.POLL.IN,
                .revents = 0,
            }};
            const ready = try posix.poll(&fds, poll_timeout);
            if (ready == 0) return error.TimedOut;
        }

        const n = posix.read(fd, &tmp) catch |err| switch (err) {
            error.WouldBlock => continue,
            else => return err,
        };
        if (n == 0) break;

        for (tmp[0..n]) |byte| {
            if (byte == '\n') {
                return try buffer.toOwnedSlice(allocator);
            }
            if (byte == '\r') continue;
            if (buffer.items.len >= max_bytes) return error.MessageTooLarge;
            try buffer.append(allocator, byte);
        }
    }

    if (buffer.items.len == 0) return error.EndOfStream;
    return try buffer.toOwnedSlice(allocator);
}

/// Connections are non-blocking, and a Unix socket's send buffer holds 8 KB on
/// macOS: a longer reply (`state` with many terminals) fills it before the
/// client reads, so wait for room instead of giving up mid-reply (which sent
/// exactly 8192 bytes of JSON).
fn writeAllFd(fd: posix.fd_t, bytes: []const u8) !void {
    var written: usize = 0;
    while (written < bytes.len) {
        const n = posix.write(fd, bytes[written..]) catch |err| switch (err) {
            error.WouldBlock => {
                var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
                // A client that stops reading must not hold the control thread for good.
                if (try posix.poll(&fds, control_write_timeout_ms) == 0) return error.WriteTimeout;
                continue;
            },
            else => return err,
        };
        if (n == 0) return error.WriteFailed;
        written += n;
    }
}

fn writeControlResponse(fd: posix.fd_t, response: SpawnResponse) !void {
    var buffer: [512]u8 = undefined;
    var fbs = std.heap.FixedBufferAllocator.init(&buffer);
    const allocator = fbs.allocator();
    const payload = try controlResponseAlloc(allocator, response);
    try writeAllFd(fd, payload);
}

fn writeControlCloseResponse(fd: posix.fd_t, response: CloseResponse) !void {
    var buffer: [512]u8 = undefined;
    var fbs = std.heap.FixedBufferAllocator.init(&buffer);
    const allocator = fbs.allocator();
    const payload = try controlCloseResponseAlloc(allocator, response);
    try writeAllFd(fd, payload);
}

pub fn controlRequestAlloc(allocator: std.mem.Allocator, request: SpawnRequest) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };

    try json.beginObject();
    try json.objectField("cwd");
    try json.write(request.cwd);
    if (request.command) |command| {
        try json.objectField("command");
        try json.write(command);
    }
    if (request.display_name) |display_name| {
        try json.objectField("display_name");
        try json.write(display_name);
    }
    if (request.run_at_start) {
        try json.objectField("run_at_start");
        try json.write(true);
    }
    try json.endObject();
    try out.writer.writeByte('\n');

    return try allocator.dupe(u8, out.written());
}

pub fn controlResponseAlloc(allocator: std.mem.Allocator, response: SpawnResponse) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };

    try json.beginObject();
    switch (response) {
        .success => |success| {
            try json.objectField("ok");
            try json.write(true);
            try json.objectField("session_id");
            try json.write(success.session_id);
            try json.objectField("slot_index");
            try json.write(success.slot_index);
            try json.objectField("window_index");
            try json.write(success.window_index);
        },
        .failure => |failure| {
            try json.objectField("ok");
            try json.write(false);
            try json.objectField("code");
            try json.write(failure.code.jsonString());
            try json.objectField("message");
            try json.write(failure.message);
        },
    }
    try json.endObject();
    try out.writer.writeByte('\n');

    return try allocator.dupe(u8, out.written());
}

pub fn controlCloseRequestAlloc(allocator: std.mem.Allocator, request: CloseRequest) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };

    try json.beginObject();
    try json.objectField("op");
    try json.write(if (request.reveal) "reveal" else "close");
    if (request.session_id) |session_id| {
        try json.objectField("session_id");
        try json.write(session_id);
    }
    if (request.slot_index) |slot_index| {
        try json.objectField("slot_index");
        try json.write(slot_index);
    }
    try json.endObject();
    try out.writer.writeByte('\n');

    return try allocator.dupe(u8, out.written());
}

pub fn controlCloseResponseAlloc(allocator: std.mem.Allocator, response: CloseResponse) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };

    try json.beginObject();
    switch (response) {
        .success => |success| {
            try json.objectField("ok");
            try json.write(true);
            try json.objectField("session_id");
            try json.write(success.session_id);
        },
        .failure => |failure| {
            try json.objectField("ok");
            try json.write(false);
            try json.objectField("code");
            try json.write(failure.code.jsonString());
            try json.objectField("message");
            try json.write(failure.message);
        },
    }
    try json.endObject();
    try out.writer.writeByte('\n');

    return try allocator.dupe(u8, out.written());
}

pub fn connectAndSendSpawnRequest(
    allocator: std.mem.Allocator,
    request: SpawnRequest,
) !OwnedSpawnResponse {
    var connection = connectToNewestControlSocket(allocator) catch |err| switch (err) {
        error.NoControlDiscoveryFile => return staticFailure(.app_not_running, "Cadre is not running"),
        error.NoLiveControlSocket => return staticFailure(.app_not_running, "Cadre is not accepting control requests"),
        else => return err,
    };
    defer connection.deinit(allocator);

    const payload = try controlRequestAlloc(allocator, request);
    defer allocator.free(payload);
    try writeAllFd(connection.fd, payload);

    const response_bytes = try readLineFromFdWithTimeout(allocator, connection.fd, max_message_bytes, null);
    defer allocator.free(response_bytes);
    return try parseControlResponse(allocator, response_bytes);
}

pub fn connectAndSendCloseRequest(
    allocator: std.mem.Allocator,
    request: CloseRequest,
) !OwnedCloseResponse {
    var connection = connectToNewestControlSocket(allocator) catch |err| switch (err) {
        error.NoControlDiscoveryFile => return staticCloseFailure(.app_not_running, "Cadre is not running"),
        error.NoLiveControlSocket => return staticCloseFailure(.app_not_running, "Cadre is not accepting control requests"),
        else => return err,
    };
    defer connection.deinit(allocator);

    const payload = try controlCloseRequestAlloc(allocator, request);
    defer allocator.free(payload);
    try writeAllFd(connection.fd, payload);

    const response_bytes = try readLineFromFdWithTimeout(allocator, connection.fd, max_message_bytes, null);
    defer allocator.free(response_bytes);
    return try parseControlCloseResponse(allocator, response_bytes);
}

/// Ask the running Cadre for its state; returns the reply line (`ok` plus the
/// snapshot, or `ok:false` with a code and message). Caller frees.
pub fn connectAndRequestState(allocator: std.mem.Allocator) ![]u8 {
    var connection = connectToNewestControlSocket(allocator) catch |err| switch (err) {
        error.NoControlDiscoveryFile => return controlResponseAlloc(allocator, .{ .failure = .{ .code = .app_not_running, .message = "Cadre is not running" } }),
        error.NoLiveControlSocket => return controlResponseAlloc(allocator, .{ .failure = .{ .code = .app_not_running, .message = "Cadre is not accepting control requests" } }),
        else => return err,
    };
    defer connection.deinit(allocator);

    try writeAllFd(connection.fd, "{\"op\":\"state\"}\n");
    return try readLineFromFdWithTimeout(allocator, connection.fd, max_state_bytes, null);
}

const ControlConnection = struct {
    fd: posix.fd_t,
    socket_path: []const u8,

    fn deinit(self: *ControlConnection, allocator: std.mem.Allocator) void {
        posix.close(self.fd);
        allocator.free(self.socket_path);
        self.* = undefined;
    }
};

const DiscoveryCandidate = struct {
    socket_path: []const u8,
    mtime: i128,

    fn deinit(self: *DiscoveryCandidate, allocator: std.mem.Allocator) void {
        allocator.free(self.socket_path);
        self.* = undefined;
    }
};

fn connectToNewestControlSocket(allocator: std.mem.Allocator) !ControlConnection {
    var candidates = try discoverControlCandidates(allocator);
    defer {
        for (candidates.items) |*candidate| candidate.deinit(allocator);
        candidates.deinit(allocator);
    }

    if (candidates.items.len == 0) return error.NoControlDiscoveryFile;

    while (candidates.items.len > 0) {
        const idx = newestDiscoveryCandidateIndex(candidates.items);
        const candidate = candidates.items[idx];
        const fd = connectControlSocket(candidate.socket_path) catch |err| {
            log.debug("failed to connect to discovered control socket {s}: {}", .{ candidate.socket_path, err });
            var removed = candidates.swapRemove(idx);
            removed.deinit(allocator);
            continue;
        };
        errdefer posix.close(fd);
        return .{
            .fd = fd,
            .socket_path = try allocator.dupe(u8, candidate.socket_path),
        };
    }

    return error.NoLiveControlSocket;
}

fn discoverControlCandidates(allocator: std.mem.Allocator) !std.ArrayListUnmanaged(DiscoveryCandidate) {
    var candidates: std.ArrayListUnmanaged(DiscoveryCandidate) = .empty;
    errdefer {
        for (candidates.items) |*candidate| candidate.deinit(allocator);
        candidates.deinit(allocator);
    }

    var runtime_dir = try controlRuntimeDirAlloc(allocator);
    defer runtime_dir.deinit(allocator);

    var dir = std.fs.openDirAbsolute(runtime_dir.path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return candidates,
        else => return err,
    };
    defer dir.close();

    const prefix = try controlDiscoveryFilePrefixAlloc(allocator);
    defer allocator.free(prefix);

    var iter = dir.iterate();
    while (try iter.next()) |entry| {
        if (entry.kind != .file) continue;
        if (!isOwnControlDiscoveryFileName(entry.name, prefix)) continue;

        const stat = dir.statFile(entry.name) catch |err| {
            log.debug("failed to stat control discovery file {s}: {}", .{ entry.name, err });
            continue;
        };
        const discovery = dir.readFileAlloc(allocator, entry.name, max_message_bytes) catch |err| {
            log.debug("failed to read control discovery file {s}: {}", .{ entry.name, err });
            continue;
        };
        defer allocator.free(discovery);

        const socket_path = parseDiscoverySocketPath(allocator, discovery) catch |err| {
            log.debug("failed to parse control discovery file {s}: {}", .{ entry.name, err });
            continue;
        };

        candidates.append(allocator, .{
            .socket_path = socket_path,
            .mtime = stat.mtime,
        }) catch |err| {
            allocator.free(socket_path);
            return err;
        };
    }

    return candidates;
}

fn newestDiscoveryCandidateIndex(candidates: []const DiscoveryCandidate) usize {
    var newest_idx: usize = 0;
    for (candidates[1..], 1..) |candidate, idx| {
        if (candidate.mtime > candidates[newest_idx].mtime) {
            newest_idx = idx;
        }
    }
    return newest_idx;
}

fn connectControlSocket(socket_path: []const u8) !posix.fd_t {
    const fd = try posix.socket(posix.AF.UNIX, posix.SOCK.STREAM, 0);
    errdefer posix.close(fd);

    const addr = try std.net.Address.initUnix(socket_path);
    try posix.connect(fd, &addr.any, addr.getOsSockLen());
    return fd;
}

fn staticFailure(code: SpawnErrorCode, message: []const u8) OwnedSpawnResponse {
    return .{
        .response = .{ .failure = .{ .code = code, .message = message } },
    };
}

fn staticCloseFailure(code: SpawnErrorCode, message: []const u8) OwnedCloseResponse {
    return .{
        .response = .{ .failure = .{ .code = code, .message = message } },
    };
}

fn parseDiscoverySocketPath(allocator: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidDiscovery;
    const socket_value = parsed.value.object.get("socket_path") orelse return error.InvalidDiscovery;
    if (socket_value != .string or socket_value.string.len == 0) return error.InvalidDiscovery;
    return try allocator.dupe(u8, socket_value.string);
}

fn parseControlResponse(allocator: std.mem.Allocator, bytes: []const u8) !OwnedSpawnResponse {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidControlResponse;
    const object = parsed.value.object;
    const ok_value = object.get("ok") orelse return error.InvalidControlResponse;
    if (ok_value != .bool) return error.InvalidControlResponse;

    if (ok_value.bool) {
        const session_id_value = object.get("session_id") orelse return error.InvalidControlResponse;
        const slot_index_value = object.get("slot_index") orelse return error.InvalidControlResponse;
        if (session_id_value != .integer or slot_index_value != .integer) return error.InvalidControlResponse;
        if (session_id_value.integer < 0 or slot_index_value.integer < 0) return error.InvalidControlResponse;
        // window_index is optional for responses from a single-window build.
        const window_index: usize = if (object.get("window_index")) |v|
            (if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0)
        else
            0;
        return .{ .response = .{ .success = .{
            .session_id = @intCast(session_id_value.integer),
            .slot_index = @intCast(slot_index_value.integer),
            .window_index = window_index,
        } } };
    }

    const code_value = object.get("code") orelse return error.InvalidControlResponse;
    const message_value = object.get("message") orelse return error.InvalidControlResponse;
    if (code_value != .string or message_value != .string) return error.InvalidControlResponse;
    const code = SpawnErrorCode.fromString(code_value.string) orelse return error.InvalidControlResponse;
    const message = try allocator.dupe(u8, message_value.string);
    return .{
        .response = .{ .failure = .{ .code = code, .message = message } },
        .owned_message = message,
    };
}

fn parseControlCloseResponse(allocator: std.mem.Allocator, bytes: []const u8) !OwnedCloseResponse {
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidControlResponse;
    const object = parsed.value.object;
    const ok_value = object.get("ok") orelse return error.InvalidControlResponse;
    if (ok_value != .bool) return error.InvalidControlResponse;

    if (ok_value.bool) {
        const session_id_value = object.get("session_id") orelse return error.InvalidControlResponse;
        if (session_id_value != .integer or session_id_value.integer < 0) return error.InvalidControlResponse;
        return .{ .response = .{ .success = .{
            .session_id = @intCast(session_id_value.integer),
        } } };
    }

    const code_value = object.get("code") orelse return error.InvalidControlResponse;
    const message_value = object.get("message") orelse return error.InvalidControlResponse;
    if (code_value != .string or message_value != .string) return error.InvalidControlResponse;
    const code = SpawnErrorCode.fromString(code_value.string) orelse return error.InvalidControlResponse;
    const message = try allocator.dupe(u8, message_value.string);
    return .{
        .response = .{ .failure = .{ .code = code, .message = message } },
        .owned_message = message,
    };
}

test "parseSpawnRequestFromValue accepts cwd with optional metadata" {
    const allocator = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"cwd\":\"/tmp\",\"command\":\"pwd\",\"display_name\":\"Task\"}", .{});
    defer parsed.deinit();

    var request = try parseSpawnRequestFromValue(allocator, parsed.value);
    defer request.deinit(allocator);

    try std.testing.expectEqualStrings("/tmp", request.cwd);
    try std.testing.expectEqualStrings("pwd", request.command.?);
    try std.testing.expectEqualStrings("Task", request.display_name.?);
}

test "spawn request: run_at_start round-trips, and only takes a command that fits" {
    const allocator = std.testing.allocator;
    const payload = try controlRequestAlloc(allocator, .{ .cwd = "/tmp", .command = "claude --name 'design'", .run_at_start = true });
    defer allocator.free(payload);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, payload, .{});
    defer parsed.deinit();
    var request = try parseSpawnRequestFromValue(allocator, parsed.value);
    defer request.deinit(allocator);
    try std.testing.expect(request.run_at_start);
    try std.testing.expectEqualStrings("claude --name 'design'", request.command.?);

    // Off unless asked for, and left out on the wire then.
    const plain = try controlRequestAlloc(allocator, .{ .cwd = "/tmp", .command = "pwd" });
    defer allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "run_at_start") == null);

    const long = "x" ** (max_start_command_bytes + 1);
    const cases = [_]struct { json: []const u8, err: ParseSpawnRequestError }{
        .{ .json = "{\"cwd\":\"/tmp\",\"command\":\"pwd\",\"run_at_start\":\"yes\"}", .err = error.InvalidRunAtStart },
        .{ .json = "{\"cwd\":\"/tmp\",\"run_at_start\":true,\"command\":\"" ++ long ++ "\"}", .err = error.StartCommandTooLong },
    };
    for (cases) |case| {
        var bad = try std.json.parseFromSlice(std.json.Value, allocator, case.json, .{});
        defer bad.deinit();
        try std.testing.expectError(case.err, parseSpawnRequestFromValue(allocator, bad.value));
    }
    // The same long command is fine typed.
    var typed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"cwd\":\"/tmp\",\"command\":\"" ++ long ++ "\"}", .{});
    defer typed.deinit();
    var typed_request = try parseSpawnRequestFromValue(allocator, typed.value);
    typed_request.deinit(allocator);
}

test "parseSpawnRequestFromValue rejects invalid shapes" {
    const allocator = std.testing.allocator;

    const cases = [_][]const u8{
        "{}",
        "{\"cwd\":\"\"}",
        "{\"cwd\":7}",
        "{\"cwd\":\"/tmp\",\"command\":\"\"}",
        "{\"cwd\":\"/tmp\",\"extra\":true}",
    };

    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, case, .{});
        defer parsed.deinit();
        if (parseSpawnRequestFromValue(allocator, parsed.value)) |request| {
            var req = request;
            req.deinit(allocator);
            try std.testing.expect(false);
        } else |_| {}
    }
}

test "control response round-trips success and failure" {
    const allocator = std.testing.allocator;

    const success_payload = try controlResponseAlloc(allocator, .{ .success = .{
        .session_id = 42,
        .slot_index = 3,
    } });
    defer allocator.free(success_payload);

    var success = try parseControlResponse(allocator, success_payload);
    defer success.deinit(allocator);
    switch (success.response) {
        .success => |result| {
            try std.testing.expectEqual(@as(usize, 42), result.session_id);
            try std.testing.expectEqual(@as(usize, 3), result.slot_index);
        },
        .failure => try std.testing.expect(false),
    }

    const failure_payload = try controlResponseAlloc(allocator, .{ .failure = .{
        .code = .full_grid,
        .message = "all terminals are in use",
    } });
    defer allocator.free(failure_payload);

    var failure = try parseControlResponse(allocator, failure_payload);
    defer failure.deinit(allocator);
    switch (failure.response) {
        .failure => |result| {
            try std.testing.expectEqual(SpawnErrorCode.full_grid, result.code);
            try std.testing.expectEqualStrings("all terminals are in use", result.message);
        },
        .success => try std.testing.expect(false),
    }
}

test "control discovery file names are scoped to the current user and process" {
    const allocator = std.testing.allocator;

    const prefix = try controlDiscoveryFilePrefixAlloc(allocator);
    defer allocator.free(prefix);

    const file_name = try controlDiscoveryFileNameAlloc(allocator);
    defer allocator.free(file_name);

    try std.testing.expect(isOwnControlDiscoveryFileName(file_name, prefix));
    try std.testing.expect(!isOwnControlDiscoveryFileName("cadre_control.json", prefix));
    try std.testing.expect(!isOwnControlDiscoveryFileName("not_cadre_control_1_2.json", prefix));
}

fn testQueryOf(text: []const u8) !?Query {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{});
    defer parsed.deinit();
    return queryOf(parsed.value);
}

test "queryOf reads state and snapshot requests and leaves the rest" {
    try std.testing.expectEqual(@as(?Query, .state), try testQueryOf("{\"op\":\"state\"}"));
    try std.testing.expectEqual(@as(?Query, .{ .snapshot = null }), try testQueryOf("{\"op\":\"snapshot\"}"));
    try std.testing.expectEqual(@as(?Query, .{ .snapshot = 2 }), try testQueryOf("{\"op\":\"snapshot\",\"window\":2}"));
    try std.testing.expectEqual(@as(?Query, null), try testQueryOf("{\"op\":\"close\",\"session_id\":1}"));
    try std.testing.expectEqual(@as(?Query, null), try testQueryOf("{\"cwd\":\"/tmp\"}"));
}

test "fallback control runtime directory does not use TMPDIR" {
    const allocator = std.testing.allocator;

    const path = try fallbackControlRuntimeDirAlloc(allocator);
    defer allocator.free(path);

    // "Cadre" on macOS (~/Library/Caches/Cadre), "cadre" elsewhere.
    try std.testing.expect(std.ascii.indexOfIgnoreCase(path, "cadre") != null);
    try std.testing.expect(std.mem.indexOf(u8, path, "nix-shell.") == null);
}

test "newestDiscoveryCandidateIndex picks the highest mtime" {
    const candidates = [_]DiscoveryCandidate{
        .{ .socket_path = "/tmp/old.sock", .mtime = 10 },
        .{ .socket_path = "/tmp/new.sock", .mtime = 30 },
        .{ .socket_path = "/tmp/mid.sock", .mtime = 20 },
    };

    try std.testing.expectEqual(@as(usize, 1), newestDiscoveryCandidateIndex(&candidates));
}

test "SpawnQueue drains queued requests" {
    const allocator = std.testing.allocator;
    var queue = SpawnQueue{};
    defer queue.deinit(allocator);

    var completion = SpawnCompletion{};
    try queue.push(allocator, .{
        .request = .{ .cwd = try allocator.dupe(u8, "/tmp") },
        .completion = &completion,
    });

    var pending = queue.drainAll();
    defer pending.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), pending.items.len);
    pending.items[0].request.deinit(allocator);

    var empty = queue.drainAll();
    defer empty.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), empty.items.len);
}

test "parseCloseRequestFromValue accepts session_id, slot_index, and op" {
    const allocator = std.testing.allocator;

    {
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"session_id\":7}", .{});
        defer parsed.deinit();
        const request = try parseCloseRequestFromValue(parsed.value);
        try std.testing.expectEqual(@as(?usize, 7), request.session_id);
        try std.testing.expectEqual(@as(?usize, null), request.slot_index);
    }
    {
        // Wire form carries op:"close" alongside the identifier.
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"op\":\"close\",\"slot_index\":2}", .{});
        defer parsed.deinit();
        const request = try parseCloseRequestFromValue(parsed.value);
        try std.testing.expectEqual(@as(?usize, null), request.session_id);
        try std.testing.expectEqual(@as(?usize, 2), request.slot_index);
    }
}

test "parseCloseRequestFromValue rejects invalid shapes" {
    const allocator = std.testing.allocator;

    const cases = [_][]const u8{
        "{}", // no identifier
        "{\"op\":\"close\"}", // op alone is not an identifier
        "{\"session_id\":-1}",
        "{\"session_id\":\"3\"}",
        "{\"slot_index\":1.5}",
        "{\"op\":\"spawn\",\"session_id\":1}",
        "{\"session_id\":1,\"extra\":true}",
    };

    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, allocator, case, .{});
        defer parsed.deinit();
        if (parseCloseRequestFromValue(parsed.value)) |_| {
            try std.testing.expect(false);
        } else |_| {}
    }
}

test "close control response round-trips success and failure" {
    const allocator = std.testing.allocator;

    const success_payload = try controlCloseResponseAlloc(allocator, .{ .success = .{ .session_id = 12 } });
    defer allocator.free(success_payload);

    var success = try parseControlCloseResponse(allocator, success_payload);
    defer success.deinit(allocator);
    switch (success.response) {
        .success => |result| try std.testing.expectEqual(@as(usize, 12), result.session_id),
        .failure => try std.testing.expect(false),
    }

    const failure_payload = try controlCloseResponseAlloc(allocator, .{ .failure = .{
        .code = .not_found,
        .message = "no session matches that id",
    } });
    defer allocator.free(failure_payload);

    var failure = try parseControlCloseResponse(allocator, failure_payload);
    defer failure.deinit(allocator);
    switch (failure.response) {
        .failure => |result| {
            try std.testing.expectEqual(SpawnErrorCode.not_found, result.code);
            try std.testing.expectEqualStrings("no session matches that id", result.message);
        },
        .success => try std.testing.expect(false),
    }
}

test "controlCloseRequestAlloc emits op close and identifier" {
    const allocator = std.testing.allocator;

    const payload = try controlCloseRequestAlloc(allocator, .{ .session_id = 5 });
    defer allocator.free(payload);

    try std.testing.expect(std.mem.indexOf(u8, payload, "\"op\":\"close\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"session_id\":5") != null);

    // Round-trips back through the parser the control thread uses.
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, std.mem.trim(u8, payload, "\n"), .{});
    defer parsed.deinit();
    try std.testing.expect(isCloseRequest(parsed.value));
    const request = try parseCloseRequestFromValue(parsed.value);
    try std.testing.expectEqual(@as(?usize, 5), request.session_id);
}

test "reveal request round-trips as op reveal on the close path" {
    const allocator = std.testing.allocator;

    const payload = try controlCloseRequestAlloc(allocator, .{ .session_id = 131, .reveal = true });
    defer allocator.free(payload);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"op\":\"reveal\"") != null);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, std.mem.trim(u8, payload, "\n"), .{});
    defer parsed.deinit();
    try std.testing.expect(isCloseRequest(parsed.value));
    const request = try parseCloseRequestFromValue(parsed.value);
    try std.testing.expect(request.reveal);
    try std.testing.expectEqual(@as(?usize, 131), request.session_id);

    // A plain close never reveals.
    var close_parsed = try std.json.parseFromSlice(std.json.Value, allocator, "{\"op\":\"close\",\"session_id\":1}", .{});
    defer close_parsed.deinit();
    try std.testing.expect(!(try parseCloseRequestFromValue(close_parsed.value)).reveal);
}

test "writeAllFd sends a reply longer than the socket buffer to a late reader" {
    var fds: [2]posix.fd_t = undefined;
    if (std.c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds) != 0) return error.SocketPairFailed;
    setFdNonBlocking(fds[0], "test writer");
    const payload = try std.testing.allocator.alloc(u8, 64 * 1024);
    defer std.testing.allocator.free(payload);
    @memset(payload, 'x');

    const Reader = struct {
        fn run(fd: posix.fd_t, got: *usize) void {
            std.Thread.sleep(50 * std.time.ns_per_ms); // the buffer fills first
            var buf: [4096]u8 = undefined;
            while (true) {
                const n = posix.read(fd, &buf) catch return;
                if (n == 0) return;
                got.* += n;
            }
        }
    };
    var got: usize = 0;
    const reader = try std.Thread.spawn(.{}, Reader.run, .{ fds[1], &got });
    const result = writeAllFd(fds[0], payload);
    posix.close(fds[0]); // EOF for the reader
    reader.join();
    posix.close(fds[1]);
    try result;
    try std.testing.expectEqual(payload.len, got);
}
