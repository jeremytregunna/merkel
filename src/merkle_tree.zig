const std = @import("std");
const ArrayList = std.ArrayList;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const NodeType = enum {
    file,
    directory,
};

pub const MerkleNode = struct {
    hash: [32]u8,
    node_type: NodeType,
    path: []const u8,
    children: ArrayList(*MerkleNode),
    allocator: Allocator,

    const Self = @This();

    pub fn init(allocator: Allocator, node_type: NodeType, path: []const u8) !*Self {
        const node = try allocator.create(Self);
        node.* = Self{
            .hash = std.mem.zeroes([32]u8),
            .node_type = node_type,
            .path = try allocator.dupe(u8, path),
            .children = ArrayList(*MerkleNode).init(allocator),
            .allocator = allocator,
        };
        return node;
    }

    pub fn deinit(self: *Self) void {
        self.allocator.free(self.path);
        for (self.children.items) |child| {
            child.deinit();
            self.allocator.destroy(child);
        }
        self.children.deinit();
    }

    pub fn add_child(self: *Self, child: *MerkleNode) !void {
        try self.children.append(child);
    }

    pub fn calculate_hash_from_file(self: *Self, file_path: []const u8) !void {
        std.debug.assert(self.node_type == .file);
        
        const file = std.fs.cwd().openFile(file_path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                self.hash = std.mem.zeroes([32]u8);
                return;
            },
            else => return err,
        };
        defer file.close();

        var hasher = Sha256.init(.{});
        var buffer: [4096]u8 = undefined;
        
        while (true) {
            const bytes_read = try file.readAll(buffer[0..]);
            if (bytes_read == 0) break;
            hasher.update(buffer[0..bytes_read]);
        }

        hasher.final(&self.hash);
    }

    pub fn calculate_hash_from_children(self: *Self) !void {
        std.debug.assert(self.node_type == .directory);
        
        if (self.children.items.len == 0) {
            self.hash = std.mem.zeroes([32]u8);
            return;
        }

        const sort_context = struct {
            fn lessThan(context: void, a: *MerkleNode, b: *MerkleNode) bool {
                _ = context;
                return std.mem.lessThan(u8, a.path, b.path);
            }
        };
        
        std.mem.sort(*MerkleNode, self.children.items, {}, sort_context.lessThan);

        var hasher = Sha256.init(.{});
        for (self.children.items) |child| {
            hasher.update(&child.hash);
        }
        hasher.final(&self.hash);
    }

    pub fn hash_equals(self: *const Self, other: *const MerkleNode) bool {
        return std.mem.eql(u8, &self.hash, &other.hash);
    }
};

pub const MerkleTree = struct {
    root: ?*MerkleNode,
    allocator: Allocator,

    const Self = @This();

    pub fn init(allocator: Allocator) Self {
        return Self{
            .root = null,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Self) void {
        if (self.root) |root| {
            root.deinit();
            self.allocator.destroy(root);
        }
    }

    pub fn set_root(self: *Self, root: *MerkleNode) void {
        if (self.root) |old_root| {
            old_root.deinit();
            self.allocator.destroy(old_root);
        }
        self.root = root;
    }


    pub fn calculate_all_hashes(self: *Self) !void {
        if (self.root) |root| {
            try self.calculate_hashes_recursive(root);
        }
    }

    fn calculate_hashes_recursive(self: *Self, node: *MerkleNode) !void {
        
        switch (node.node_type) {
            .file => {
                try node.calculate_hash_from_file(node.path);
            },
            .directory => {
                for (node.children.items) |child| {
                    try self.calculate_hashes_recursive(child);
                }
                try node.calculate_hash_from_children();
            },
        }
    }
};