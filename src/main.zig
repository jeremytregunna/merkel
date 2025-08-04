//! Merkel - Merkle tree-based file system indexer
//! A Unix philosophy tool for tracking file system changes using merkle trees.

const cli = @import("cli.zig");
const Cli = cli.Cli;

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const args = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, args);

    var cli_instance = Cli.init(allocator, args);
    try cli_instance.run();
}

test "merkle node creation and hash calculation" {
    const merkle_tree = @import("merkle_tree.zig");
    const allocator = std.testing.allocator;
    
    var node = try merkle_tree.MerkleNode.init(allocator, .file, "test.txt");
    defer {
        node.deinit();
        allocator.destroy(node);
    }
    
    try std.testing.expect(node.node_type == .file);
    try std.testing.expect(std.mem.eql(u8, node.path, "test.txt"));
    try std.testing.expect(node.children.items.len == 0);
}

test "file scanner initialization" {
    const file_scanner = @import("file_scanner.zig");
    const allocator = std.testing.allocator;
    
    const options = file_scanner.ScanOptions{};
    const scanner = file_scanner.FileScanner.init(allocator, options);
    
    try std.testing.expect(scanner.options.ignore_hidden == true);
    try std.testing.expect(std.mem.eql(u8, scanner.options.merkel_dir_name, ".merkel"));
}

test "merkle tree initialization" {
    const merkle_tree = @import("merkle_tree.zig");
    const allocator = std.testing.allocator;
    
    var tree = merkle_tree.MerkleTree.init(allocator);
    defer tree.deinit();
    
    try std.testing.expect(tree.root == null);
}

const std = @import("std");
