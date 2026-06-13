//! Runtime value types for the Lox VM
const std = @import("std");
const Chunk = @import("chunk.zig").Chunk;

pub const MAX_PARAMS = 16;
pub const MAX_UPVALUES = 256;

pub const Value = union(enum) {
    number: f64,
    boolean: bool,
    /// Heap-allocated string backed by ObjString (GC-tracked via .obj).
    /// Source-code string literals also use .string but point into source buffer (immortal).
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

        // String comparison: handle .string == .obj.string
        if ((left_tag == .string or (left_tag == .obj and self.obj.obj_type == .string)) and
            (right_tag == .string or (right_tag == .obj and other.obj.obj_type == .string)))
        {
            const a = if (left_tag == .string) self.string else ObjString.cast(self.obj).chars;
            const b = if (right_tag == .string) other.string else ObjString.cast(other.obj).chars;
            return std.mem.eql(u8, a, b);
        }

        if (left_tag != right_tag) return false;

        return switch (left_tag) {
            .number => self.number == other.number,
            .boolean => self.boolean == other.boolean,
            .string => unreachable, // handled above
            .obj => self.obj == other.obj,
            .nil => true,
        };
    }

    /// Get the string content regardless of whether it's stored as .string or .obj.string.
    pub fn getString(self: Value) ?[]const u8 {
        return switch (self) {
            .string => |s| s,
            .obj => |o| if (o.obj_type == .string) ObjString.cast(o).chars else null,
            else => null,
        };
    }
};

pub const ObjType = enum {
    string,
    function,
    closure,
    upvalue,
    record,
    array,
    native,
    module,
    process,
};

pub const Obj = struct {
    obj_type: ObjType,
    next: ?*Obj,

    pub fn format(self: *Obj, writer: anytype) !void {
        switch (self.obj_type) {
            .string => {
                const s: *ObjString = @fieldParentPtr("obj", self);
                try writer.print("\"{s}\"", .{s.chars});
            },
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
            .array => {
                const a: *ObjArray = @fieldParentPtr("obj", self);
                try writer.writeAll("[");
                for (a.items.items, 0..) |item, i| {
                    if (i > 0) try writer.writeAll(", ");
                    try item.format(writer);
                }
                try writer.writeAll("]");
            },
            .native => try writer.writeAll("<native fn>"),
            .module => try writer.writeAll("<module>"),
            .process => {
                const proc: *ObjProcess = @fieldParentPtr("obj", self);
                try writer.print("<process {d}>", .{proc.id});
            },
        }
    }
};

/// GC-tracked heap string. Created by string concatenation, tcpRead, etc.
/// Source-code string literals remain as Value.string (pointing into source buffer).
pub const ObjString = struct {
    obj: Obj,
    chars: []const u8,

    pub fn init(allocator: std.mem.Allocator, chars: []const u8) !*ObjString {
        const s = try allocator.create(ObjString);
        s.* = .{
            .obj = .{ .obj_type = .string, .next = null },
            .chars = chars,
        };
        return s;
    }

    pub fn cast(obj: *Obj) *ObjString {
        return @fieldParentPtr("obj", obj);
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

/// GC-tracked array. Elements are Values stored in a dynamic ArrayList.
pub const ObjArray = struct {
    obj: Obj,
    items: std.ArrayList(Value),

    pub fn init() ObjArray {
        return .{
            .obj = .{ .obj_type = .array, .next = null },
            .items = .{ .items = &.{}, .capacity = 0 },
        };
    }

    pub fn deinit(self: *ObjArray, allocator: std.mem.Allocator) void {
        self.items.deinit(allocator);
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
