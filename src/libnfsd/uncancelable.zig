//! Allocating and starting tasks with cancelation blocked, so an allocator
//! can't swallow a cancelation.
//!
//! In Zig 0.17.1, `DebugAllocator` on macOS can wait on a cancelable lock
//! while it captures a stack trace and drop the cancelation it gets there,
//! after which `std.Io` reports none to that task again, every later wait
//! being uncancelable, so a task serving until canceled serves on for good.
//! A task canceled while serving therefore allocates and frees, its own
//! memory and that of the tasks it starts, which `std.Io` allocates, with
//! cancelation blocked: a cancelation arriving meanwhile then waits for its
//! next cancelable wait. Needless from the Zig release after 0.17.1, which
//! has https://codeberg.org/ziglang/zig/pulls/36010.

const std = @import("std");
const Io = std.Io;

/// `child`, with cancelation blocked in each call; for allocations made
/// between a task's cancelable waits, as an arena's.
pub const Allocator = struct {
    io: Io,
    child: std.mem.Allocator,

    pub fn allocator(u: *Allocator) std.mem.Allocator {
        return .{ .ptr = u, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const u: *Allocator = @ptrCast(@alignCast(ptr));
        const protection = u.io.swapCancelProtection(.blocked);
        defer _ = u.io.swapCancelProtection(protection);
        return u.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const u: *Allocator = @ptrCast(@alignCast(ptr));
        const protection = u.io.swapCancelProtection(.blocked);
        defer _ = u.io.swapCancelProtection(protection);
        return u.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const u: *Allocator = @ptrCast(@alignCast(ptr));
        const protection = u.io.swapCancelProtection(.blocked);
        defer _ = u.io.swapCancelProtection(protection);
        return u.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const u: *Allocator = @ptrCast(@alignCast(ptr));
        const protection = u.io.swapCancelProtection(.blocked);
        defer _ = u.io.swapCancelProtection(protection);
        u.child.rawFree(memory, alignment, ret_addr);
    }
};

/// `group.concurrent`, with cancelation blocked while `std.Io` allocates
/// the task; the task itself starts unblocked.
pub fn groupConcurrent(group: *Io.Group, io: Io, function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) Io.ConcurrentError!void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    return group.concurrent(io, function, args);
}

/// For tests: an allocator that, once armed, waits a while in its next
/// allocation or free, swallowing a cancelation as `DebugAllocator` can.
/// Given to a task as its allocator, or to an `Io.Threaded` as the one its
/// tasks are allocated with.
pub const Swallowing = struct {
    io: Io = undefined,
    child: std.mem.Allocator,
    armed: std.atomic.Value(bool) = .init(false),
    entered: Io.Event = .unset,
    done: Io.Event = .unset,

    pub fn allocator(s: *Swallowing) std.mem.Allocator {
        return .{ .ptr = s, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn swallow(s: *Swallowing) void {
        if (!s.armed.swap(false, .acq_rel)) return;
        s.entered.set(s.io);
        s.io.sleep(.fromMilliseconds(100), .awake) catch {};
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const s: *Swallowing = @ptrCast(@alignCast(ptr));
        s.swallow();
        return s.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const s: *Swallowing = @ptrCast(@alignCast(ptr));
        return s.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const s: *Swallowing = @ptrCast(@alignCast(ptr));
        return s.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const s: *Swallowing = @ptrCast(@alignCast(ptr));
        s.swallow();
        s.child.rawFree(memory, alignment, ret_addr);
    }

    /// Starts a task that cancels `future` (a pointer to an `Io.Future`)
    /// once the allocator swallows, then arms it; `expectEnded` awaits the
    /// task. Start it before arming anything else that allocates, as its
    /// own allocation would otherwise swallow.
    pub fn cancelWhenEntered(s: *Swallowing, future: anytype) Io.ConcurrentError!Io.Future(void) {
        const Canceler = struct {
            fn run(sw: *Swallowing, f: @TypeOf(future)) void {
                sw.entered.waitUncancelable(sw.io);
                ignore(f.cancel(sw.io));
                sw.done.set(sw.io);
            }
        };
        const canceler = try s.io.concurrent(Canceler.run, .{ s, future });
        s.armed.store(true, .release);
        return canceler;
    }

    /// Ignores a canceled task's result, an error union or not.
    fn ignore(result: anytype) void {
        if (@typeInfo(@TypeOf(result)) == .error_union) {
            if (result) |_| {} else |_| {}
        }
    }

    /// Fails unless the canceled task ends within 5 s, rather than going on
    /// for good, which would leave the test waiting too.
    pub fn expectEnded(s: *Swallowing, canceler: *Io.Future(void)) Io.Cancelable!void {
        s.done.waitTimeout(s.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch |err| switch (err) {
            // Unrecoverable: the task would never end, nor the test.
            error.Timeout => @panic("a task went on after its cancelation"),
            error.Canceled => return error.Canceled,
        };
        canceler.await(s.io);
    }
};
