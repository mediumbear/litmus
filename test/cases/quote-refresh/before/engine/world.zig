const std = @import("std");

pub const World = struct {
    ids: Ids,

    /// Makes an entity of the kind, at a place.
    pub fn spawn(self: *World, kind: Kind, at: Vec) !Entity {
        const id = try self.ids.next();
        try self.add(id, kind);
        self.place(id, at);
        return .{ .id = id };
    }

    pub fn despawn(self: *World, e: Entity) void {
        self.ids.free(e.id);
        self.count -= 1;
    }
};
