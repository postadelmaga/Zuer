//! Allocatore con tetto di memoria per singolo decode (Fase A1).
//!
//! Avvolge l'`Allocator` dell'host passato a un plugin via ABI: ogni allocazione,
//! crescita o rilascio aggiorna un contatore atomico (thread-safe, anche per i
//! plugin che usano `HostServices.parallel_for`). Oltre `limit` restituisce
//! `null` (`error.OutOfMemory`) invece di lasciare che un file ostile o un
//! formato nuovo raggiunga l'OOM killer.
//!
//! Tutte le allocazioni fisiche vengono delegate direttamente a `child`: i buffer
//! restituiti nel `Decoded` appartengono quindi a `child` (`gpa` dell'host) e
//! restano validi e liberabili dall'host dopo che `CappedAllocator` esce di scope.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const CappedAllocator = struct {
    child: Allocator,
    limit: usize,
    used: std.atomic.Value(usize),

    pub fn init(child: Allocator, limit: usize, initial_used: usize) CappedAllocator {
        return .{
            .child = child,
            .limit = limit,
            .used = .init(initial_used),
        };
    }

    pub fn allocator(self: *CappedAllocator) Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    pub fn bytesUsed(self: *const CappedAllocator) usize {
        return self.used.load(.monotonic);
    }

    const vtable: Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn reserve(self: *CappedAllocator, add: usize) bool {
        if (add == 0) return true;
        var cur = self.used.load(.monotonic);
        while (true) {
            const next = std.math.add(usize, cur, add) catch return false;
            if (next > self.limit) return false;
            if (self.used.cmpxchgWeak(cur, next, .acq_rel, .monotonic)) |actual| {
                cur = actual;
            } else {
                return true;
            }
        }
    }

    fn release(self: *CappedAllocator, sub: usize) void {
        if (sub == 0) return;
        var cur = self.used.load(.monotonic);
        while (true) {
            const next = cur -| sub;
            if (self.used.cmpxchgWeak(cur, next, .acq_rel, .monotonic)) |actual| {
                cur = actual;
            } else {
                return;
            }
        }
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CappedAllocator = @ptrCast(@alignCast(ctx));
        if (!self.reserve(len)) return null;
        const ptr = self.child.rawAlloc(len, alignment, ret_addr);
        if (ptr == null) self.release(len);
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CappedAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) {
            const diff = new_len - memory.len;
            if (!self.reserve(diff)) return false;
            if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) {
                self.release(diff);
                return false;
            }
            return true;
        }
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.release(memory.len - new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CappedAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) {
            const diff = new_len - memory.len;
            if (!self.reserve(diff)) return null;
            const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr);
            if (ptr == null) self.release(diff);
            return ptr;
        }
        const ptr = self.child.rawRemap(memory, alignment, new_len, ret_addr);
        if (ptr != null) self.release(memory.len - new_len);
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *CappedAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
        self.release(memory.len);
    }
};

test "CappedAllocator: blocca oltre il tetto e recupera sui free" {
    var cap = CappedAllocator.init(std.testing.allocator, 1024, 0);
    const a = cap.allocator();

    const b1 = try a.alloc(u8, 600);
    try std.testing.expectEqual(@as(usize, 600), cap.bytesUsed());
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 500));
    try std.testing.expectEqual(@as(usize, 600), cap.bytesUsed());

    const b2 = try a.alloc(u8, 424);
    try std.testing.expectEqual(@as(usize, 1024), cap.bytesUsed());
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 1));

    a.free(b1);
    try std.testing.expectEqual(@as(usize, 424), cap.bytesUsed());
    const b3 = try a.alloc(u8, 500);
    a.free(b3);
    a.free(b2);
    try std.testing.expectEqual(@as(usize, 0), cap.bytesUsed());
}

test "CappedAllocator: realloc e passaggio possesso a child" {
    var cap = CappedAllocator.init(std.testing.allocator, 256, 0);
    const a = cap.allocator();

    var buf = try a.alloc(u8, 100);
    try std.testing.expectError(error.OutOfMemory, a.realloc(buf, 300));
    buf = try a.realloc(buf, 200);
    try std.testing.expectEqual(@as(usize, 200), cap.bytesUsed());
    // Il buffer allocato tramite CappedAllocator può essere liberato dal child.
    std.testing.allocator.free(buf);
}
