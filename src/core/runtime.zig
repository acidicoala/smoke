//! The process-lifetime allocator of the core: config strings, fetched DLC lists, and other
//! data that lives until the process exits.

const std = @import("std");

// Never freed: the core lives as long as the process that loaded it.
var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

pub fn allocator() std.mem.Allocator {
    return arena_state.allocator();
}
