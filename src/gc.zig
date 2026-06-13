//! Mark-sweep garbage collector for the Lox VM.
//!
//! GC-tracks all Obj-typed heap allocations via the VM's intrusive linked list.
//! Strings are tracked when stored as Value.obj with ObjType.string;
//! Value.string slices that point into source buffers are not GC-managed.
//!
//! Triggered automatically in allocObject when bytes_allocated exceeds gc_threshold.

const std = @import("std");
const Value = @import("value.zig").Value;
const Obj = @import("value.zig").Obj;
const ObjType = @import("value.zig").ObjType;
const ObjString = @import("value.zig").ObjString;
const ObjFunction = @import("value.zig").ObjFunction;
const ObjClosure = @import("value.zig").ObjClosure;
const ObjUpvalue = @import("value.zig").ObjUpvalue;
const ObjRecord = @import("value.zig").ObjRecord;
const ObjModule = @import("value.zig").ObjModule;
const ObjProcess = @import("value.zig").ObjProcess;
const ObjArray = @import("value.zig").ObjArray;
const ObjNative = @import("value.zig").ObjNative;

const VM = @import("vm.zig").VM;

/// Mark bit is stored in the low bit of the `next` pointer.
/// During mark phase, we set it; during sweep, we check it.
/// Using bit 0 of the pointer (safe: allocations are aligned).
const MARK_BIT: usize = 1;

fn isMarked(obj: *Obj) bool {
    return (@intFromPtr(obj.next) & MARK_BIT) != 0;
}

fn setMarked(obj: *Obj) void {
    const ptr = @intFromPtr(obj.next) & ~MARK_BIT;
    obj.next = @ptrFromInt(ptr | MARK_BIT);
}

fn clearMarked(obj: *Obj) void {
    const ptr = @intFromPtr(obj.next) & ~MARK_BIT;
    obj.next = @ptrFromInt(ptr);
}

fn realNext(obj: *Obj) ?*Obj {
    const ptr = @intFromPtr(obj.next) & ~MARK_BIT;
    return @ptrFromInt(ptr);
}

/// Mark a single value. If it's an Obj pointer, mark the object and its children.
pub fn markValue(vm: *VM, value: Value) void {
    if (value != .obj) return;
    markObject(vm, value.obj);
}

/// Mark an object and recursively mark everything it references.
pub fn markObject(vm: *VM, obj: *Obj) void {
    if (isMarked(obj)) return;
    setMarked(obj);

    switch (obj.obj_type) {
        .string => {
            // Strings reference nothing else — leaf node
        },
        .function => {
            const func: *ObjFunction = @fieldParentPtr("obj", obj);
            // Function references nothing GC-tracked (constants are Values, name is a slice)
            for (func.chunk.constants.items) |c| markValue(vm, c);
        },
        .closure => {
            const closure: *ObjClosure = @fieldParentPtr("obj", obj);
            markObject(vm, &closure.func.obj);
            for (closure.upvalues) |uv| {
                if (uv) |up| markObject(vm, &up.obj);
            }
        },
        .upvalue => {
            const up: *ObjUpvalue = @fieldParentPtr("obj", obj);
            markValue(vm, up.closed);
        },
        .record => {
            const rec: *ObjRecord = @fieldParentPtr("obj", obj);
            var it = rec.fields.iterator();
            while (it.next()) |entry| markValue(vm, entry.value_ptr.*);
        },
        .array => {
            const a: *ObjArray = @fieldParentPtr("obj", obj);
            for (a.items.items) |item| markValue(vm, item);
        },
        .native => {
            // Native functions reference nothing GC-tracked
        },
        .module => {
            const mod: *ObjModule = @fieldParentPtr("obj", obj);
            var it = mod.exports.iterator();
            while (it.next()) |entry| markValue(vm, entry.value_ptr.*);
        },
        .process => {
            const proc: *ObjProcess = @fieldParentPtr("obj", obj);
            markValue(vm, proc.result);
            for (proc.mailbox.items) |msg| markValue(vm, msg);
            markObject(vm, &proc.closure.obj);
        },
    }
}

/// Mark all roots: registers, globals, process mailboxes, sub-VM frames.
pub fn markRoots(vm: *VM) void {
    // Main VM registers
    for (0..vm.reg_top) |i| markValue(vm, vm.registers[i]);

    // Main VM call frames — mark registers used by each frame
    for (0..vm.frame_count) |fi| {
        const frame = &vm.frames[fi];
        const num_regs = frame.closure.func.num_registers;
        for (0..num_regs) |ri| {
            markValue(vm, vm.registers[frame.reg_base + ri]);
        }
    }

    // Globals
    var it = vm.globals.iterator();
    while (it.next()) |entry| markValue(vm, entry.value_ptr.*);

    // Open upvalues
    var uv = vm.open_upvalues;
    while (uv) |u| {
        markObject(vm, &u.obj);
        uv = u.next;
    }

    // Sub-processes: their registers, mailboxes, results
    for (vm.sub_vms.items, vm.process_objs.items) |sub, proc_obj| {
        // Sub-process registers
        if (sub != vm) {
            for (0..sub.reg_top) |i| markValue(vm, sub.registers[i]);
            for (0..sub.frame_count) |fi| {
                const frame = &sub.frames[fi];
                const num_regs = frame.closure.func.num_registers;
                for (0..num_regs) |ri| {
                    markValue(vm, sub.registers[frame.reg_base + ri]);
                }
            }
        }
        // Process object
        markObject(vm, &proc_obj.obj);
    }
}

/// Sweep: walk the object list, free unmarked objects.
/// Returns number of bytes freed (estimate based on type sizes).
pub fn sweep(vm: *VM) usize {
    var bytes_freed: usize = 0;
    var prev: ?*Obj = null;
    var current = vm.objects;

    while (current) |obj| {
        const next = realNext(obj);

        if (isMarked(obj)) {
            // Clear mark bit for next GC cycle
            clearMarked(obj);
            prev = obj;
        } else {
            // Not reachable — free it
            // Detach from linked list
            if (prev) |p| {
                // Set p.next = next, preserving any mark bit on p
                const p_next = realNext(p);
                if (p_next == obj) {
                    // Simple case: p's real next is obj
                    const p_mark = @intFromPtr(p.next) & MARK_BIT;
                    p.next = @ptrFromInt(@intFromPtr(next) | p_mark);
                }
            } else {
                vm.objects = next;
            }

            bytes_freed += freeObject(vm, obj);
        }

        current = next;
    }

    return bytes_freed;
}

/// Free a single object. Returns estimated byte size freed.
fn freeObject(vm: *VM, obj: *Obj) usize {
    // First run type-specific deinit
    switch (obj.obj_type) {
        .string => {
            const s: *ObjString = @fieldParentPtr("obj", obj);
            vm.allocator.free(s.chars);
            vm.allocator.destroy(s);
            return @sizeOf(ObjString) + s.chars.len;
        },
        .function => {
            const f: *ObjFunction = @fieldParentPtr("obj", obj);
            f.deinit();
            vm.allocator.destroy(f);
            return @sizeOf(ObjFunction);
        },
        .closure => {
            const c: *ObjClosure = @fieldParentPtr("obj", obj);
            c.deinit(vm.allocator);
            vm.allocator.destroy(c);
            return @sizeOf(ObjClosure) + c.upvalues.len * @sizeOf(?*ObjUpvalue);
        },
        .upvalue => {
            vm.allocator.destroy(@as(*ObjUpvalue, @ptrCast(obj)));
            return @sizeOf(ObjUpvalue);
        },
        .record => {
            const r: *ObjRecord = @fieldParentPtr("obj", obj);
            r.deinit();
            vm.allocator.destroy(r);
            return @sizeOf(ObjRecord);
        },
        .array => {
            const a: *ObjArray = @fieldParentPtr("obj", obj);
            a.deinit(vm.allocator);
            vm.allocator.destroy(a);
            return @sizeOf(ObjArray);
        },
        .native => {
            vm.allocator.destroy(@as(*ObjNative, @ptrCast(obj)));
            return @sizeOf(ObjNative);
        },
        .module => {
            const m: *ObjModule = @fieldParentPtr("obj", obj);
            m.deinit();
            vm.allocator.destroy(m);
            return @sizeOf(ObjModule);
        },
        .process => {
            const p: *ObjProcess = @fieldParentPtr("obj", obj);
            // Don't deinit sub-VM here — it's owned by the root VM's sub_vms list
            p.deinit();
            vm.allocator.destroy(p);
            return @sizeOf(ObjProcess);
        },
    }
}

/// Run a full GC cycle. Call when bytes_allocated exceeds gc_threshold.
pub fn runGC(vm: *VM) void {
    markRoots(vm);
    const freed = sweep(vm);
    vm.bytes_allocated -|= freed;
    vm.gc_threshold = @max(vm.bytes_allocated * 2, 1024 * 1024);
}
