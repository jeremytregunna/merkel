const std = @import("std");
const ArrayList = std.ArrayList;
const Allocator = std.mem.Allocator;
const merkle_tree = @import("merkle_tree.zig");
const MerkleNode = merkle_tree.MerkleNode;
const MerkleTree = merkle_tree.MerkleTree;
const NodeType = merkle_tree.NodeType;

pub const ScanOptions = struct {
    ignore_hidden: bool = true,
    ignore_patterns: []const []const u8 = &.{},
    merkel_dir_name: []const u8 = ".merkel",
};

pub const FileScanner = struct {
    allocator: Allocator,
    options: ScanOptions,

    const Self = @This();

    pub fn init(allocator: Allocator, options: ScanOptions) Self {
        return Self{
            .allocator = allocator,
            .options = options,
        };
    }

    pub fn scan_directory(self: *Self, path: []const u8) !MerkleTree {
        var tree = MerkleTree.init(self.allocator);
        
        const root_node = try self.scan_directory_recursive(path);
        tree.set_root(root_node);
        
        try tree.calculate_all_hashes();
        
        return tree;
    }

    fn scan_directory_recursive(self: *Self, dir_path: []const u8) !*MerkleNode {
        const dir_node = try MerkleNode.init(self.allocator, .directory, dir_path);
        
        var dir = std.fs.cwd().openDir(dir_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {
                return dir_node;
            },
            else => return err,
        };
        defer dir.close();

        var iterator = dir.iterate();
        while (try iterator.next()) |entry| {
            if (self.should_ignore_entry(entry.name)) continue;

            const full_path = try std.fs.path.join(self.allocator, &.{ dir_path, entry.name });
            defer self.allocator.free(full_path);

            switch (entry.kind) {
                .file => {
                    const file_node = try MerkleNode.init(self.allocator, .file, full_path);
                    try dir_node.add_child(file_node);
                },
                .directory => {
                    const child_dir_node = try self.scan_directory_recursive(full_path);
                    try dir_node.add_child(child_dir_node);
                },
                else => {
                    continue;
                },
            }
        }

        return dir_node;
    }

    fn should_ignore_entry(self: *Self, name: []const u8) bool {
        if (self.options.ignore_hidden and name[0] == '.') {
            return true;
        }

        if (std.mem.eql(u8, name, self.options.merkel_dir_name)) {
            return true;
        }

        for (self.options.ignore_patterns) |pattern| {
            if (matches_pattern(name, pattern)) {
                return true;
            }
        }

        return false;
    }

    fn matches_pattern(name: []const u8, pattern: []const u8) bool {
        return std.mem.indexOf(u8, name, pattern) != null;
    }


    pub fn compare_trees(self: *Self, old_tree: *MerkleTree, new_tree: *MerkleTree) !ArrayList(ChangeRecord) {
        
        var changes = ArrayList(ChangeRecord).init(self.allocator);
        
        if (old_tree.root == null and new_tree.root == null) {
            return changes;
        }
        
        if (old_tree.root == null) {
            try self.collect_all_additions(new_tree.root.?, &changes);
            return changes;
        }
        
        if (new_tree.root == null) {
            try self.collect_all_deletions(old_tree.root.?, &changes);
            return changes;
        }
        
        try self.compare_nodes_recursive(old_tree.root.?, new_tree.root.?, &changes);
        return changes;
    }

    fn compare_nodes_recursive(self: *Self, old_node: *MerkleNode, new_node: *MerkleNode, changes: *ArrayList(ChangeRecord)) !void {
        if (!old_node.hash_equals(new_node)) {
            if (old_node.node_type != new_node.node_type) {
                try changes.append(ChangeRecord{
                    .change_type = .deleted,
                    .path = try self.allocator.dupe(u8, old_node.path),
                });
                try changes.append(ChangeRecord{
                    .change_type = .added,
                    .path = try self.allocator.dupe(u8, new_node.path),
                });
                return;
            }

            if (old_node.node_type == .file) {
                try changes.append(ChangeRecord{
                    .change_type = .modified,
                    .path = try self.allocator.dupe(u8, new_node.path),
                });
                return;
            }

            var old_children_map = std.HashMap([]const u8, *MerkleNode, std.hash_map.StringContext, std.hash_map.default_max_load_percentage).init(self.allocator);
            defer old_children_map.deinit();

            for (old_node.children.items) |child| {
                try old_children_map.put(std.fs.path.basename(child.path), child);
            }

            for (new_node.children.items) |new_child| {
                const basename = std.fs.path.basename(new_child.path);
                if (old_children_map.get(basename)) |old_child| {
                    try self.compare_nodes_recursive(old_child, new_child, changes);
                    _ = old_children_map.remove(basename);
                } else {
                    try self.collect_all_additions(new_child, changes);
                }
            }

            var remaining_iterator = old_children_map.valueIterator();
            while (remaining_iterator.next()) |old_child| {
                try self.collect_all_deletions(old_child.*, changes);
            }
        }
    }

    fn collect_all_additions(self: *Self, node: *MerkleNode, changes: *ArrayList(ChangeRecord)) !void {
        try changes.append(ChangeRecord{
            .change_type = .added,
            .path = try self.allocator.dupe(u8, node.path),
        });

        for (node.children.items) |child| {
            try self.collect_all_additions(child, changes);
        }
    }

    fn collect_all_deletions(self: *Self, node: *MerkleNode, changes: *ArrayList(ChangeRecord)) !void {
        try changes.append(ChangeRecord{
            .change_type = .deleted,
            .path = try self.allocator.dupe(u8, node.path),
        });

        for (node.children.items) |child| {
            try self.collect_all_deletions(child, changes);
        }
    }
};


pub const ChangeType = enum {
    added,
    modified,
    deleted,
};

pub const ChangeRecord = struct {
    change_type: ChangeType,
    path: []const u8,

    pub fn deinit(self: *ChangeRecord, allocator: Allocator) void {
        allocator.free(self.path);
    }
};