//! Merkel tree library root
//! This library provides merkle tree-based file system indexing functionality

const std = @import("std");

pub const merkle_tree = @import("merkle_tree.zig");
pub const file_scanner = @import("file_scanner.zig");
pub const file_watcher = @import("file_watcher.zig");
pub const persistence = @import("persistence.zig");

pub const MerkleTree = merkle_tree.MerkleTree;
pub const MerkleNode = merkle_tree.MerkleNode;
pub const NodeType = merkle_tree.NodeType;
pub const FileScanner = file_scanner.FileScanner;
pub const FileWatcher = file_watcher.FileWatcher;
pub const TreePersistence = persistence.TreePersistence;
