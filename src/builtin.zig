//! Built-in native functions for the Lox VM
const std = @import("std");
const xev = @import("xev");
const Value = @import("value.zig").Value;
const ObjClosure = @import("value.zig").ObjClosure;
const ObjString = @import("value.zig").ObjString;
const ObjArray = @import("value.zig").ObjArray;
const ObjRecord = @import("value.zig").ObjRecord;
const ProcessStatus = @import("value.zig").ProcessStatus;
const RestartPolicy = @import("value.zig").RestartPolicy;
const VM = @import("vm.zig").VM;

/// Register all built-in native functions in the VM's global scope.
pub fn register(vm: *VM) !void {
    try vm.defineNative("clock", clockNative);
    try vm.defineNative("spawn", spawnNative);
    try vm.defineNative("await", awaitNative);
    try vm.defineNative("receive", receiveNative);
    try vm.defineNative("tryReceive", tryReceiveNative);
    try vm.defineNative("send", sendNative);
    try vm.defineNative("self", selfNative);
    try vm.defineNative("yield", yieldNative);
    try vm.defineNative("abort", abortNative);
    try vm.defineNative("isError", isErrorNative);
    try vm.defineNative("process_flag", processFlagNative);
    try vm.defineNative("link", linkNative);
    try vm.defineNative("supervise_opt", superviseOptNative);
    try vm.defineNative("sleep", sleepNative);
    try vm.defineNative("tcpListen", tcpListenNative);
    try vm.defineNative("tcpAccept", tcpAcceptNative);
    try vm.defineNative("tcpConnect", tcpConnectNative);
    try vm.defineNative("tcpRead", tcpReadNative);
    try vm.defineNative("tcpWrite", tcpWriteNative);
    try vm.defineNative("tcpClose", tcpCloseNative);
    try vm.defineNative("print", printNative);
    try vm.defineNative("len", lenNative);
}

/// Heap-allocated context for a libxev timer callback.
/// Freed by the callback after waking the sleeping process.
const SleepContext = struct {
    vm: *VM,
    pid: u64,
    completion: xev.Completion,
};

fn printNative(vm: *VM, args: []const Value) Value {
    if (args.len > 0) vm.printValue(args[0]);
    return .nil;
}

/// len(value) — returns the length of an array, record, or string.
fn lenNative(vm: *VM, args: []const Value) Value {
    _ = vm;
    if (args.len < 1) return .nil;
    const v = args[0];
    if (v == .string) return .{ .number = @as(f64, @floatFromInt(v.string.len)) };
    if (v == .obj) {
        switch (v.obj.obj_type) {
            .string => {
                const s = ObjString.cast(v.obj);
                return .{ .number = @as(f64, @floatFromInt(s.chars.len)) };
            },
            .array => {
                const arr: *ObjArray = @ptrCast(v.obj);
                return .{ .number = @as(f64, @floatFromInt(arr.items.items.len)) };
            },
            .record => {
                const rec: *ObjRecord = @ptrCast(v.obj);
                var count: f64 = 0;
                var iter = rec.fields.iterator();
                while (iter.next()) |_| count += 1;
                return .{ .number = count };
            },
            else => {},
        }
    }
    return .nil;
}

fn clockNative(vm: *VM, args: []const Value) Value {
    _ = args;
    const ts = std.Io.Clock.Timestamp.now(vm.io, .real);
    const secs = @as(f64, @floatFromInt(ts.raw.toSeconds()));
    const ns = @as(f64, @floatFromInt(ts.raw.toNanoseconds()));
    const subsec = @mod(ns, 1_000_000_000.0);
    return .{ .number = secs + subsec / 1_000_000_000.0 };
}

// ─────────────────────────────────────
// Helpers
// ─────────────────────────────────────

/// Find the current process's info.
/// If `vm` is a sub-VM, we search the parent VM's process list.
fn currentProcess(vm: *VM) ?VM.ProcessInfo {
    // Determine which VM owns the process tracking
    const owner = vm.parent_vm orelse vm;

    for (owner.process_objs.items, owner.sub_vms.items, 0..) |p, sub_vm, i| {
        if (sub_vm == vm) {
            return .{ .index = i, .vm = sub_vm, .obj = p };
        }
    }
    return null;
}

// ─────────────────────────────────────
// spawn & await
// ─────────────────────────────────────

/// spawn(fn, arg1, arg2, ...) — creates a new process.
/// Returns the process ID as a number.
fn spawnNative(vm: *VM, args: []const Value) Value {
    if (args.len < 1) return .nil;
    const callable = args[0];

    const closure: *ObjClosure = if (callable == .obj) blk: {
        const obj = callable.obj;
        if (obj.obj_type == .closure) break :blk @ptrCast(obj);
        if (obj.obj_type == .function) {
            const cl = ObjClosure.init(vm.allocator, @ptrCast(obj)) catch return .nil;
            break :blk cl;
        }
        return .nil;
    } else return .nil;

    const spawn_args = if (args.len > 1) args[1..] else &.{};
    const result = vm.spawnProcess(closure, spawn_args) catch return .nil;
    return result;
}

/// await(pid) — waits for a process to finish.
/// Returns the process's result, or the error message if it crashed.
/// Drives the scheduler while waiting.
fn awaitNative(vm: *VM, args: []const Value) Value {
    if (args.len < 1 or args[0] != .number) return .nil;
    const pid = @as(u64, @intFromFloat(args[0].number));

    while (true) {
        if (vm.findProcess(pid)) |info| {
            if (info.obj.status == .done) return info.obj.result;
            if (info.obj.status == .crashed) return .{ .string = info.obj.error_msg orelse "crashed" };
            vm.schedulerTick();
        } else {
            return .nil;
        }
    }
}

// ─────────────────────────────────────
// Message passing
// ─────────────────────────────────────

/// receive() — blocking receive.
/// If the mailbox has a message, returns it immediately.
/// If empty, the process blocks and yields control to the scheduler.
/// The process is woken up when send() delivers a message to it.
fn receiveNative(vm: *VM, args: []const Value) Value {
    _ = args;
    if (currentProcess(vm)) |info| {
        if (info.obj.mailbox.items.len > 0) {
            return info.obj.mailbox.orderedRemove(0);
        }
        // No messages — block this process
        info.obj.status = .blocked_receive;
        vm.yield_requested = true;
    }
    return .nil;
}

/// tryReceive() — non-blocking receive.
/// Returns the next message or nil if empty.
fn tryReceiveNative(vm: *VM, args: []const Value) Value {
    _ = args;
    if (currentProcess(vm)) |info| {
        if (info.obj.mailbox.items.len > 0) {
            return info.obj.mailbox.orderedRemove(0);
        }
    }
    return .nil;
}

/// send(pid, msg) — send a message to a process's mailbox.
/// If the target process was blocked on receive, it is woken up.
fn sendNative(vm: *VM, args: []const Value) Value {
    if (args.len < 2 or args[0] != .number) return .nil;
    const pid = @as(u64, @intFromFloat(args[0].number));
    const msg = args[1];

    if (vm.findProcess(pid)) |info| {
        info.obj.mailbox.append(info.obj.allocator, msg) catch return .{ .boolean = false };
        // Wake target if it was blocked on receive
        if (info.obj.status == .blocked_receive) {
            info.obj.status = .ready;
            vm.ready_queue.append(vm.allocator, info.index) catch {};
        }
        return .{ .boolean = true };
    }
    return .{ .boolean = false };
}

// ─────────────────────────────────────
// Process identity & control
// ─────────────────────────────────────

/// self() — returns the current process's PID.
fn selfNative(vm: *VM, args: []const Value) Value {
    _ = args;
    if (currentProcess(vm)) |info| {
        return .{ .number = @as(f64, @floatFromInt(info.obj.id)) };
    }
    return .nil;
}

/// yield() — voluntarily give up the remainder of the current timeslice.
fn yieldNative(vm: *VM, args: []const Value) Value {
    _ = args;
    vm.yield_requested = true;
    return .nil;
}

/// libxev timer callback — wakes the process that called sleep().
fn sleepCallback(ud: ?*SleepContext, loop: *xev.Loop, c: *xev.Completion, result: xev.Timer.RunError!void) xev.CallbackAction {
    _ = loop;
    _ = c;
    _ = result catch return .disarm;

    const ctx = ud.?;
    const root: *VM = ctx.vm.parent_vm orelse ctx.vm;

    // Wake the sleeping process
    for (root.process_objs.items, 0..) |p, i| {
        if (p.id == ctx.pid and p.status == .blocked_io) {
            p.status = .ready;
            root.ready_queue.append(root.allocator, i) catch {};
            break;
        }
    }

    root.io_pending -|= 1;
    root.allocator.destroy(ctx);
    return .disarm;
}

/// sleep(ms) — suspend the current process for `ms` milliseconds.
/// Uses libxev's async timer so the VM can run other processes while sleeping.
/// The sleeping process is woken up automatically by the event loop callback.
fn sleepNative(vm: *VM, args: []const Value) Value {
    if (args.len < 1 or args[0] != .number) return .nil;
    const ms = @as(u64, @intFromFloat(args[0].number));

    if (currentProcess(vm)) |info| {
        // Allocate a context that will outlive this call
        const ctx = vm.allocator.create(SleepContext) catch return .nil;
        ctx.* = .{
            .vm = vm,
            .pid = info.obj.id,
            .completion = .{},
        };

        // Use the root VM's loop and timer for all IO
        const root: *VM = vm.parent_vm orelse vm;
        root.io_pending += 1;
        root.xev_timer.run(&root.xev_loop, &ctx.completion, ms, SleepContext, ctx, sleepCallback);

        // Block this process — the callback will wake it
        info.obj.status = .blocked_io;
        vm.yield_requested = true;
    }
    return .nil;
}

/// abort(pid) — forcefully terminate a process.
fn abortNative(vm: *VM, args: []const Value) Value {
    if (args.len < 1 or args[0] != .number) return .nil;
    const pid = @as(u64, @intFromFloat(args[0].number));

    if (vm.findProcess(pid)) |info| {
        info.obj.status = .crashed;
        info.obj.error_msg = "aborted";

        if (std.mem.indexOfScalar(usize, vm.ready_queue.items, info.index)) |qi| {
            _ = vm.ready_queue.orderedRemove(qi);
        }

        // Propagate exit signals
        vm.deliverExitSignals(info.index);
        return .{ .boolean = true };
    }
    return .{ .boolean = false };
}

/// isError(value) — returns true if the value is an error string.
fn isErrorNative(vm: *VM, args: []const Value) Value {
    _ = vm;
    if (args.len < 1) return .{ .boolean = false };
    return .{ .boolean = args[0].getString() != null };
}

// ─────────────────────────────────────
// Process flags & linking
// ─────────────────────────────────────

/// process_flag(flag, value) — set process flags.
/// Supported flags: "trap_exit" — when true, exit signals become messages instead of crashing.
fn processFlagNative(vm: *VM, args: []const Value) Value {
    if (args.len < 1) return .nil;
    const flag = args[0].getString() orelse return .nil;

    if (currentProcess(vm)) |info| {
        if (std.mem.eql(u8, flag, "trap_exit")) {
            info.obj.trap_exit = if (args.len > 1) args[1].isTruthy() else true;
        }
    }
    return .nil;
}

/// link(pid) — link the current process to another process.
/// When a linked process crashes, an exit signal is delivered.
/// If trap_exit is true, the signal becomes a message; otherwise the linked process also crashes.
fn linkNative(vm: *VM, args: []const Value) Value {
    if (args.len < 1 or args[0] != .number) return .nil;
    const pid = @as(u64, @intFromFloat(args[0].number));

    if (vm.findProcess(pid)) |target_info| {
        if (currentProcess(vm)) |info| {
            // Bidirectional link
            info.obj.links.append(info.obj.allocator, pid) catch return .{ .boolean = false };
            target_info.obj.links.append(target_info.obj.allocator, info.obj.id) catch return .{ .boolean = false };
            return .{ .boolean = true };
        }
    }
    return .{ .boolean = false };
}

// ─────────────────────────────────────
// Supervision
// ─────────────────────────────────────

/// supervise_opt(fn, options_string) — spawn with supervision.
/// The supervisor automatically restarts the process if it crashes,
/// up to max_restarts times.
///
/// Options (encoded as a string — future: proper record syntax):
///   "permanent"  — always restart (default)
///   "temporary"  — never restart
///   "transient"  — restart only on crash
///   "max=N"      — max restarts (default 3)
fn superviseOptNative(vm: *VM, args: []const Value) Value {
    if (args.len < 1) return .nil;
    const callable = args[0];

    const closure: *ObjClosure = if (callable == .obj) blk: {
        const obj = callable.obj;
        if (obj.obj_type == .closure) break :blk @ptrCast(obj);
        if (obj.obj_type == .function) {
            const cl = ObjClosure.init(vm.allocator, @ptrCast(obj)) catch return .nil;
            break :blk cl;
        }
        return .nil;
    } else return .nil;

    const spawn_args = if (args.len > 1) args[1..] else &.{};
    const pid_val = vm.spawnProcess(closure, spawn_args) catch return .nil;
    const pid = @as(u64, @intFromFloat(pid_val.number));

    // Set up supervision on the spawned process
    if (vm.findProcess(pid)) |info| {
        // Determine policy from the options string
        var policy = RestartPolicy.permanent;
        var max_restarts: u8 = 3;

        if (args.len > 1) {
            if (args[1].getString()) |opts| {
                if (std.mem.eql(u8, opts, "temporary")) policy = .temporary;
                if (std.mem.eql(u8, opts, "transient")) policy = .transient;

                // Parse max=N prefix
                if (std.mem.startsWith(u8, opts, "max=")) {
                    const num_str = opts[4..];
                    max_restarts = std.fmt.parseInt(u8, num_str, 10) catch 3;
                }
            }
        }

        info.obj.restart_policy = policy;
        info.obj.max_restarts = max_restarts;
        info.obj.restarts_remaining = max_restarts;

        // Set supervisor: the current process
        if (currentProcess(vm)) |cur_info| {
            info.obj.supervisor_id = cur_info.obj.id;
        }
    }

    return pid_val;
}

// ─────────────────────────────────────
// Async TCP (using libxev)
// ─────────────────────────────────────

/// Helper: get the root VM that owns the event loop and handle storage.
fn rootVm(vm: *VM) *VM {
    return vm.parent_vm orelse vm;
}

/// Helper to deliver an IO result to a sleeping process's mailbox
/// and wake it up. Used by TCP operation callbacks.
fn wakeProcessWithResult(root: *VM, pid: u64, result: Value) void {
    for (root.process_objs.items, 0..) |p, i| {
        if (p.id == pid) {
            p.mailbox.append(p.allocator, result) catch {};
            if (p.status == .blocked_io or p.status == .blocked_receive) {
                p.status = .ready;
                root.ready_queue.append(root.allocator, i) catch {};
            }
            root.io_pending -|= 1;
            break;
        }
    }
}

/// Start an async IO operation and block the current process.
/// The callback will deliver the result to the process mailbox.
fn startAndBlock(vm: *VM) void {
    if (currentProcess(vm)) |info| {
        info.obj.status = .blocked_io;
        vm.yield_requested = true;
    }
}

/// Non-blocking busy-wait for IO completion.
/// Called from the ROOT VM only (e.g., in the main script).
fn ioWaitLoop(root: *VM, done: *bool) void {
    while (!done.*) {
        root.schedulerTick();
    }
}

/// Close a socket fd without linking libc.
fn closeSocket(fd: anytype) void {
    if (comptime @import("builtin").os.tag == .windows) {
        _ = std.os.windows.CloseHandle(@ptrCast(fd));
    } else {
        _ = std.posix.system.close(@intCast(fd));
    }
}

// ── TCP operation contexts & callbacks ──

/// Helper: store a new TCP connection and return its handle.
fn storeConn(root: *VM, tcp: xev.TCP) f64 {
    const ptr = root.allocator.create(xev.TCP) catch return -1;
    ptr.* = tcp;
    const handle = root.tcp_connections.items.len + 1;
    root.tcp_connections.append(root.allocator, ptr) catch {
        closeSocket(tcp.fd);
        root.allocator.destroy(ptr);
        return -1;
    };
    root.tcp_connection_closed.append(root.allocator, false) catch {
        closeSocket(tcp.fd);
        root.allocator.destroy(ptr);
        return -1;
    };
    return @floatFromInt(handle);
}

/// tcpListen(port) → handle (number) — synchronous, creates a TCP listener.
fn tcpListenNative(vm: *VM, args: []const Value) Value {
    if (args.len < 1 or args[0] != .number) return .nil;
    const port = @as(u16, @intFromFloat(args[0].number));

    const root = rootVm(vm);
    const ip = std.Io.net.IpAddress.parse("127.0.0.1", port) catch return .nil;

    const tcp = root.allocator.create(xev.TCP) catch return .nil;
    tcp.* = xev.TCP.init(ip) catch {
        root.allocator.destroy(tcp);
        return .nil;
    };
    tcp.bind(ip) catch {
        closeSocket(tcp.fd);
        root.allocator.destroy(tcp);
        return .nil;
    };
    tcp.listen(128) catch {
        closeSocket(tcp.fd);
        root.allocator.destroy(tcp);
        return .nil;
    };

    const handle = root.tcp_listeners.items.len + 1;
    root.tcp_listeners.append(root.allocator, tcp) catch {
        closeSocket(tcp.fd);
        root.allocator.destroy(tcp);
        return .nil;
    };
    root.tcp_listener_closed.append(root.allocator, false) catch {
        closeSocket(tcp.fd);
        root.allocator.destroy(tcp);
        return .nil;
    };
    return .{ .number = @as(f64, @floatFromInt(handle)) };
}

// ── Accept (yield pattern) ──

const AcceptCtx = struct {
    root: *VM,
    pid: u64,
    completion: xev.Completion,
};

fn acceptCb(ud: ?*AcceptCtx, _: *xev.Loop, _: *xev.Completion, r: xev.AcceptError!xev.TCP) xev.CallbackAction {
    const ctx = ud.?;
    if (r) |conn| {
        const h = storeConn(ctx.root, conn);
        wakeProcessWithResult(ctx.root, ctx.pid, .{ .number = h });
    } else |_| {
        wakeProcessWithResult(ctx.root, ctx.pid, .nil);
    }
    ctx.root.allocator.destroy(ctx);
    return .disarm;
}

/// tcpAccept(listener_handle) → nil (result delivered via receive())
fn tcpAcceptNative(vm: *VM, args: []const Value) Value {
    if (args.len < 1 or args[0] != .number) return .nil;
    const h = @as(usize, @intFromFloat(args[0].number));
    if (h == 0) return .nil;
    const root = rootVm(vm);
    if (h - 1 >= root.tcp_listeners.items.len) return .nil;

    if (currentProcess(vm)) |info| {
        const ctx = root.allocator.create(AcceptCtx) catch return .nil;
        ctx.* = .{ .root = root, .pid = info.obj.id, .completion = .{} };
        root.io_pending += 1;
        root.tcp_listeners.items[h - 1].accept(&root.xev_loop, &ctx.completion, AcceptCtx, ctx, acceptCb);
        startAndBlock(vm);
    }
    return .nil;
}

// ── Connect (yield pattern) ──

const ConnectCtx = struct {
    root: *VM,
    pid: u64,
    tcp: *xev.TCP,
    completion: xev.Completion,
};

fn connectCb(ud: ?*ConnectCtx, _: *xev.Loop, _: *xev.Completion, _: xev.TCP, r: xev.ConnectError!void) xev.CallbackAction {
    const ctx = ud.?;
    if (r) |_| {
        const h = storeConn(ctx.root, ctx.tcp.*);
        wakeProcessWithResult(ctx.root, ctx.pid, .{ .number = h });
    } else |_| {
        closeSocket(ctx.tcp.fd);
        ctx.root.allocator.destroy(ctx.tcp);
        wakeProcessWithResult(ctx.root, ctx.pid, .nil);
    }
    ctx.root.allocator.destroy(ctx);
    return .disarm;
}

/// tcpConnect(host, port) → nil (result delivered via receive())
fn tcpConnectNative(vm: *VM, args: []const Value) Value {
    if (args.len < 2 or args[1] != .number) return .nil;
    const host = args[0].getString() orelse return .nil;
    const port = @as(u16, @intFromFloat(args[1].number));
    const root = rootVm(vm);
    const ip = std.Io.net.IpAddress.parse(host, port) catch return .nil;

    const tcp = root.allocator.create(xev.TCP) catch return .nil;
    tcp.* = xev.TCP.init(ip) catch {
        root.allocator.destroy(tcp);
        return .nil;
    };

    if (currentProcess(vm)) |info| {
        const ctx = root.allocator.create(ConnectCtx) catch {
            closeSocket(tcp.fd);
            root.allocator.destroy(tcp);
            return .nil;
        };
        ctx.* = .{ .root = root, .pid = info.obj.id, .tcp = tcp, .completion = .{} };
        root.io_pending += 1;
        tcp.connect(&root.xev_loop, &ctx.completion, ip, ConnectCtx, ctx, connectCb);
        startAndBlock(vm);
    }
    return .nil;
}

// ── Read (yield pattern) ──

const ReadCtx = struct {
    root: *VM,
    pid: u64,
    buf: [4096]u8,
    completion: xev.Completion,
};

fn readCb(ud: ?*ReadCtx, _: *xev.Loop, _: *xev.Completion, _: xev.TCP, _: xev.ReadBuffer, r: xev.ReadError!usize) xev.CallbackAction {
    const ctx = ud.?;
    const n = r catch 0;
    const result = if (n > 0) blk: {
        const data = ctx.root.allocator.dupe(u8, ctx.buf[0..n]) catch break :blk .nil;
        const obj_str = ctx.root.allocator.create(ObjString) catch break :blk .nil;
        obj_str.* = .{ .obj = .{ .obj_type = .string, .next = null }, .chars = data };
        // Manually link into objects list (can't use allocObject from callback)
        obj_str.obj.next = ctx.root.objects;
        ctx.root.objects = &obj_str.obj;
        break :blk Value{ .obj = &obj_str.obj };
    } else .nil;
    wakeProcessWithResult(ctx.root, ctx.pid, result);
    ctx.root.allocator.destroy(ctx);
    return .disarm;
}

/// tcpRead(conn_handle, n) → nil (result delivered via receive())
fn tcpReadNative(vm: *VM, args: []const Value) Value {
    if (args.len < 2 or args[0] != .number) return .nil;
    const h = @as(usize, @intFromFloat(args[0].number));
    if (h == 0) return .nil;
    const root = rootVm(vm);
    if (h - 1 >= root.tcp_connections.items.len) return .nil;
    const conn = root.tcp_connections.items[h - 1];

    if (currentProcess(vm)) |info| {
        const ctx = root.allocator.create(ReadCtx) catch return .nil;
        ctx.* = .{ .root = root, .pid = info.obj.id, .buf = undefined, .completion = .{} };
        root.io_pending += 1;
        conn.read(&root.xev_loop, &ctx.completion, .{ .slice = &ctx.buf }, ReadCtx, ctx, readCb);
        startAndBlock(vm);
    }
    return .nil;
}

// ── Write (yield pattern) ──

const WriteCtx = struct {
    root: *VM,
    pid: u64,
    completion: xev.Completion,
};

fn writeCb(ud: ?*WriteCtx, _: *xev.Loop, _: *xev.Completion, _: xev.TCP, _: xev.WriteBuffer, r: xev.WriteError!usize) xev.CallbackAction {
    const ctx = ud.?;
    const ok: bool = blk: {
        if (r) |_| {
            break :blk true;
        } else |_| {
            break :blk false;
        }
    };
    wakeProcessWithResult(ctx.root, ctx.pid, .{ .boolean = ok });
    ctx.root.allocator.destroy(ctx);
    return .disarm;
}

/// tcpWrite(conn_handle, data) → nil (result delivered via receive())
fn tcpWriteNative(vm: *VM, args: []const Value) Value {
    if (args.len < 2 or args[0] != .number) return .nil;
    const h = @as(usize, @intFromFloat(args[0].number));
    if (h == 0) return .nil;
    const root = rootVm(vm);
    if (h - 1 >= root.tcp_connections.items.len) return .nil;
    const conn = root.tcp_connections.items[h - 1];
    const data = args[1].getString() orelse return .{ .boolean = false };

    if (currentProcess(vm)) |info| {
        const ctx = root.allocator.create(WriteCtx) catch return .nil;
        ctx.* = .{ .root = root, .pid = info.obj.id, .completion = .{} };
        root.io_pending += 1;
        conn.write(&root.xev_loop, &ctx.completion, .{ .slice = data }, WriteCtx, ctx, writeCb);
        startAndBlock(vm);
    }
    return .nil;
}

/// tcpClose(handle) → nil
fn tcpCloseNative(vm: *VM, args: []const Value) Value {
    if (args.len < 1 or args[0] != .number) return .nil;
    const handle = @as(usize, @intFromFloat(args[0].number));
    if (handle == 0) return .nil;
    const idx = handle - 1;

    const root = rootVm(vm);

    // Try listeners first
    if (idx < root.tcp_listeners.items.len and !root.tcp_listener_closed.items[idx]) {
        const tcp = root.tcp_listeners.items[idx];
        closeSocket(tcp.fd);
        root.allocator.destroy(tcp);
        root.tcp_listener_closed.items[idx] = true;
        return .nil;
    }

    // Try connections
    if (idx < root.tcp_connections.items.len and !root.tcp_connection_closed.items[idx]) {
        const tcp = root.tcp_connections.items[idx];
        closeSocket(tcp.fd);
        root.allocator.destroy(tcp);
        root.tcp_connection_closed.items[idx] = true;
        return .nil;
    }

    return .nil;
}
//
