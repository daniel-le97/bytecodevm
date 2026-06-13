//! Runtime value types for the Lox VM
const std = @import("std");
const Chunk = @import("chunk.zig").Chunk;

pub const MAX_PARAMS = 16;
pub const MAX_UPVALUES = 256;

pub const Value = union(enum) {
    number: f64,
    boolean: bool,
    string: []const u8,
    obj: *Obj,
    nil,

    pub fn format(
        self: Value,
        comptime fmt: []const u8,
        options: std.fmt.FormatOptions,
        writer: anytype,
    ) !void {
        _ = fmt;
        _ = options;
        switch (self) {
            .number => try writer.print("{d}", .{self.number}),
            .boolean => try writer.print("{}", .{self.boolean}),
            .string => try writer.print("\"{s}\"", .{self.string}),
            .obj => |obj| try obj.format(writer),
            .nil => try writer.writeAll("nil"),
        }
    }

    pub fn isTruthy(self: Value) bool {
        return switch (self) {
            .nil => false,
            .boolean => |b| b,
            .number, .string, .obj => true,
        };
    }

    pub fn isEqual(self: Value, other: Value) bool {
        const left_tag = std.meta.activeTag(self);
        const right_tag = std.meta.activeTag(other);
        if (left_tag != right_tag) return false;

        return switch (left_tag) {
            .number => self.number == other.number,
            .boolean => self.boolean == other.boolean,
            .string => std.mem.eql(u8, self.string, other.string),
            .obj => self.obj == other.obj,
            .nil => true,
        };
    }
};

pub const ObjType = enum {
    function,
    closure,
    upvalue,
    record,
    native,
    module,
    process,
};

pub const Obj = struct {
    obj_type: ObjType,
    next: ?*Obj,

    pub fn format(self: *Obj, writer: anytype) !void {
        switch (self.obj_type) {
            .function => {
                const func: *ObjFunction = @fieldParentPtr("obj", self);
                try writer.print("<fn {s}>", .{func.name});
            },
            .closure => {
                const closure: *ObjClosure = @fieldParentPtr("obj", self);
                try writer.print("<closure {s}>", .{closure.func.name});
            },
            .upvalue => try writer.writeAll("<upvalue>"),
            .record => try writer.writeAll("<record>"),
            .native => try writer.writeAll("<native fn>"),
            .module => try writer.writeAll("<module>"),
            .process => {
                const proc: *ObjProcess = @fieldParentPtr("obj", self);
                try writer.print("<process {d}>", .{proc.id});
            },
        }
    }
};

pub const ObjFunction = struct {
    obj: Obj,
    arity: u8,
    upvalue_count: u8,
    num_registers: u8,
    chunk: Chunk,
    name: []const u8,

    pub fn init(allocator: std.mem.Allocator, name: []const u8) ObjFunction {
        return .{
            .obj = .{ .obj_type = .function, .next = null },
            .arity = 0,
            .upvalue_count = 0,
            .num_registers = 1,
            .chunk = Chunk.init(allocator),
            .name = name,
        };
    }

    pub fn deinit(self: *ObjFunction) void {
        self.chunk.deinit();
    }
};

pub const ObjClosure = struct {
    obj: Obj,
    func: *ObjFunction,
    upvalues: []?*ObjUpvalue,

    pub fn init(allocator: std.mem.Allocator, func: *ObjFunction) !*ObjClosure {
        const closure = try allocator.create(ObjClosure);
        closure.obj = .{ .obj_type = .closure, .next = null };
        closure.func = func;

        const upvalues = try allocator.alloc(?*ObjUpvalue, func.upvalue_count);
        @memset(upvalues, null);
        closure.upvalues = upvalues;

        return closure;
    }

    pub fn deinit(self: *ObjClosure, allocator: std.mem.Allocator) void {
        allocator.free(self.upvalues);
    }
};

pub const ObjUpvalue = struct {
    obj: Obj,
    location: *Value,
    closed: Value = .nil,
    next: ?*ObjUpvalue = null,

    pub fn init(allocator: std.mem.Allocator, slot: *Value) !*ObjUpvalue {
        const upvalue = try allocator.create(ObjUpvalue);
        upvalue.obj = .{ .obj_type = .upvalue, .next = null };
        upvalue.location = slot;
        return upvalue;
    }
};

pub const ObjRecord = struct {
    obj: Obj,
    fields: std.StringHashMap(Value),

    pub fn init(allocator: std.mem.Allocator) ObjRecord {
        return .{
            .obj = .{ .obj_type = .record, .next = null },
            .fields = std.StringHashMap(Value).init(allocator),
        };
    }

    pub fn deinit(self: *ObjRecord) void {
        self.fields.deinit();
    }
};

pub const ObjNative = struct {
    obj: Obj,
    function: NativeFn,
};

pub const NativeFn = *const fn (*VM, []const Value) Value;

pub const ObjModule = struct {
    obj: Obj,
    name: []const u8,
    exports: std.StringHashMap(Value),

    pub fn init(allocator: std.mem.Allocator, name: []const u8) ObjModule {
        return .{
            .obj = .{ .obj_type = .module, .next = null },
            .name = name,
            .exports = std.StringHashMap(Value).init(allocator),
        };
    }

    pub fn deinit(self: *ObjModule) void {
        self.exports.deinit();
    }
};

pub const ProcessStatus = enum(u8) {
    ready,
    running,
    blocked_receive,
    blocked_await,
    blocked_io,
    crashed,
    done,
};

pub const RestartPolicy = enum { permanent, temporary, transient };

pub const ObjProcess = struct {
    obj: Obj,
    id: u64,
    closure: *ObjClosure,
    status: ProcessStatus,
    result: Value,
    error_msg: ?[]const u8,

    // Mailbox for message passing
    mailbox: std.ArrayList(Value),

    // Process linking
    links: std.ArrayList(u64),
    trap_exit: bool,

    // Supervision
    supervisor_id: ?u64,
    restart_policy: RestartPolicy,
    max_restarts: u8,
    restarts_remaining: u8,

    // Executor — process has its own VM execution context
    // (registers, frames, etc. live in the scheduler)

    allocator: std.mem.Allocator,

    // Saved spawn arguments for supervision restart
    spawn_args: std.ArrayList(Value),

    pub fn init(allocator: std.mem.Allocator, id: u64, closure: *ObjClosure) ObjProcess {
        return .{
            .obj = .{ .obj_type = .process, .next = null },
            .id = id,
            .closure = closure,
            .status = .ready,
            .result = .nil,
            .error_msg = null,
            .mailbox = .{ .items = &.{}, .capacity = 0 },
            .links = .{ .items = &.{}, .capacity = 0 },
            .spawn_args = .{ .items = &.{}, .capacity = 0 },
            .trap_exit = false,
            .supervisor_id = null,
            .restart_policy = .permanent,
            .max_restarts = 3,
            .restarts_remaining = 3,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *ObjProcess) void {
        self.mailbox.deinit(self.allocator);
        self.links.deinit(self.allocator);
        self.spawn_args.deinit(self.allocator);
    }
};

// Forward declare for native functions
const VM = @import("vm.zig").VM;
