const std = @import("std");
const ArrayList = std.ArrayList;
const Allocator = std.mem.Allocator;
const merkle_tree = @import("merkle_tree.zig");
const MerkleNode = merkle_tree.MerkleNode;
const MerkleTree = merkle_tree.MerkleTree;
const NodeType = merkle_tree.NodeType;

pub const PersistenceError = error{
    DirectoryCreationFailed,
    FileWriteFailed,
    FileReadFailed,
    JsonParseFailed,
    InvalidFormat,
};

const JsonNodeData = struct {
    hash: [64]u8,
    type: []const u8,
    path: []const u8,
    children: []JsonNodeData,
};

const JsonData = struct {
    version: []const u8,
    timestamp: i64,
    root: ?JsonNodeData,
};

const SerializedTree = struct {
    allocator: Allocator,
    data: JsonData,
    allocated_children: ArrayList([]JsonNodeData),
    
    pub fn init(allocator: Allocator) SerializedTree {
        return SerializedTree{
            .allocator = allocator,
            .data = JsonData{
                .version = "1.0",
                .timestamp = std.time.timestamp(),
                .root = null,
            },
            .allocated_children = ArrayList([]JsonNodeData).init(allocator),
        };
    }
    
    pub fn deinit(self: *SerializedTree) void {
        for (self.allocated_children.items) |children| {
            self.allocator.free(children);
        }
        self.allocated_children.deinit();
    }
};

pub const TreePersistence = struct {
    allocator: Allocator,
    base_path: []const u8,
    merkel_dir: []const u8,
    index_file: []const u8,

    const Self = @This();

    pub fn init(allocator: Allocator, target_path: []const u8) !Self {
        const merkel_dir = try std.fs.path.join(allocator, &.{ target_path, ".merkel" });
        const index_file = try std.fs.path.join(allocator, &.{ merkel_dir, "index.json" });

        return Self{
            .allocator = allocator,
            .base_path = try allocator.dupe(u8, target_path),
            .merkel_dir = merkel_dir,
            .index_file = index_file,
        };
    }

    pub fn deinit(self: *Self) void {
        self.allocator.free(self.base_path);
        self.allocator.free(self.merkel_dir);
        self.allocator.free(self.index_file);
    }

    pub fn ensure_merkel_directory(self: *Self) !void {
        std.fs.cwd().makeDir(self.merkel_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return PersistenceError.DirectoryCreationFailed,
        };
    }

    pub fn save_tree(self: *Self, tree: *MerkleTree) !void {
        try self.ensure_merkel_directory();

        const temp_file_path = try std.fmt.allocPrint(self.allocator, "{s}.tmp", .{self.index_file});
        defer self.allocator.free(temp_file_path);

        const file = std.fs.cwd().createFile(temp_file_path, .{}) catch {
            return PersistenceError.FileWriteFailed;
        };
        defer file.close();

        var serialized = SerializedTree.init(self.allocator);
        defer serialized.deinit();
        
        if (tree.root) |root| {
            serialized.data.root = try self.serialize_node_to_serialized(root, &serialized);
        }

        std.json.stringify(serialized.data, .{}, file.writer()) catch {
            return PersistenceError.FileWriteFailed;
        };

        std.fs.cwd().rename(temp_file_path, self.index_file) catch {
            return PersistenceError.FileWriteFailed;
        };
    }

    pub fn load_tree(self: *Self) !MerkleTree {
        const file = std.fs.cwd().openFile(self.index_file, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                return MerkleTree.init(self.allocator);
            },
            else => return PersistenceError.FileReadFailed,
        };
        defer file.close();

        const file_size = try file.getEndPos();
        const contents = try self.allocator.alloc(u8, file_size);
        defer self.allocator.free(contents);

        _ = try file.readAll(contents);

        const parsed = std.json.parseFromSlice(JsonData, self.allocator, contents, .{}) catch {
            return PersistenceError.JsonParseFailed;
        };
        defer parsed.deinit();

        var tree = MerkleTree.init(self.allocator);

        if (parsed.value.root) |root_data| {
            const root_node = try self.deserialize_node_simple(root_data);
            tree.set_root(root_node);
        }

        return tree;
    }

    fn serialize_node_to_serialized(self: *Self, node: *MerkleNode, serialized: *SerializedTree) !JsonNodeData {
        var hash_array: [64]u8 = undefined;
        _ = try std.fmt.bufPrint(&hash_array, "{}", .{std.fmt.fmtSliceHexLower(&node.hash)});
        
        const type_str = switch (node.node_type) {
            .file => "file",
            .directory => "directory",
        };
        
        var children_data = try serialized.allocator.alloc(JsonNodeData, node.children.items.len);
        try serialized.allocated_children.append(children_data);
        
        for (node.children.items, 0..) |child, i| {
            children_data[i] = try self.serialize_node_to_serialized(child, serialized);
        }
        
        return JsonNodeData{
            .hash = hash_array,
            .type = type_str,
            .path = node.path,
            .children = children_data,
        };
    }

    fn deserialize_node_simple(self: *Self, json_data: JsonNodeData) !*MerkleNode {
        const node_type: NodeType = if (std.mem.eql(u8, json_data.type, "file")) .file else .directory;
        const node = try MerkleNode.init(self.allocator, node_type, json_data.path);

        var i: usize = 0;
        while (i < json_data.hash.len and i < 63) : (i += 2) {
            const high_nibble = std.fmt.charToDigit(json_data.hash[i], 16) catch 0;
            const low_nibble = std.fmt.charToDigit(json_data.hash[i + 1], 16) catch 0;
            node.hash[i / 2] = (high_nibble << 4) | low_nibble;
        }

        for (json_data.children) |child_data| {
            const child_node = try self.deserialize_node_simple(child_data);
            try node.add_child(child_node);
        }

        return node;
    }

    pub fn get_last_scan_timestamp(self: *Self) !?i64 {
        const file = std.fs.cwd().openFile(self.index_file, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return PersistenceError.FileReadFailed,
        };
        defer file.close();

        const file_size = try file.getEndPos();
        const contents = try self.allocator.alloc(u8, file_size);
        defer self.allocator.free(contents);

        _ = try file.readAll(contents);

        const parsed = std.json.parseFromSlice(JsonData, self.allocator, contents, .{}) catch {
            return null;
        };
        defer parsed.deinit();

        return parsed.value.timestamp;
    }

    pub fn index_exists(self: *Self) bool {
        std.fs.cwd().access(self.index_file, .{}) catch {
            return false;
        };
        return true;
    }

    pub fn remove_index(self: *Self) !void {
        std.fs.cwd().deleteFile(self.index_file) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }
};