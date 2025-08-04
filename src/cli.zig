const std = @import("std");
const ArrayList = std.ArrayList;
const Allocator = std.mem.Allocator;
const merkle_tree = @import("merkle_tree.zig");
const file_scanner = @import("file_scanner.zig");
const file_watcher = @import("file_watcher.zig");
const persistence = @import("persistence.zig");

const MerkleTree = merkle_tree.MerkleTree;
const FileScanner = file_scanner.FileScanner;
const ScanOptions = file_scanner.ScanOptions;
const FileWatcher = file_watcher.FileWatcher;
const WatchEvent = file_watcher.WatchEvent;
const TreePersistence = persistence.TreePersistence;
const ChangeRecord = file_scanner.ChangeRecord;

pub const Command = enum {
    init,
    watch,
    check,
    status,
    help,
};

pub const CliError = error{
    InvalidCommand,
    MissingArgument,
    InvalidPath,
    InitializationFailed,
    WatchFailed,
};

pub const Cli = struct {
    allocator: Allocator,
    args: []const []const u8,

    const Self = @This();

    pub fn init(allocator: Allocator, args: []const []const u8) Self {
        return Self{
            .allocator = allocator,
            .args = args,
        };
    }

    pub fn run(self: *Self) !void {
        if (self.args.len < 2) {
            try print_help();
            return;
        }

        const command_str = self.args[1];
        const command = parse_command(command_str) orelse {
            std.debug.print("Unknown command: {s}\n", .{command_str});
            try print_help();
            return CliError.InvalidCommand;
        };

        switch (command) {
            .init => try self.run_init(),
            .watch => try self.run_watch(),
            .check => try self.run_check(),
            .status => try self.run_status(),
            .help => try print_help(),
        }
    }

    fn parse_command(command_str: []const u8) ?Command {
        
        if (std.mem.eql(u8, command_str, "init")) return .init;
        if (std.mem.eql(u8, command_str, "watch")) return .watch;
        if (std.mem.eql(u8, command_str, "check")) return .check;
        if (std.mem.eql(u8, command_str, "status")) return .status;
        if (std.mem.eql(u8, command_str, "help")) return .help;
        if (std.mem.eql(u8, command_str, "--help")) return .help;
        if (std.mem.eql(u8, command_str, "-h")) return .help;
        
        return null;
    }

    fn get_target_path(self: *Self) ![]const u8 {
        if (self.args.len < 3) {
            return ".";
        }
        return self.args[2];
    }

    fn run_init(self: *Self) !void {
        const target_path = try self.get_target_path();
        
        std.debug.print("Initializing merkel index for: {s}\n", .{target_path});

        var tree_persistence = try TreePersistence.init(self.allocator, target_path);
        defer tree_persistence.deinit();

        if (tree_persistence.index_exists()) {
            std.debug.print("Index already exists. Use 'merkel check' to update.\n", .{});
            return;
        }

        const scan_options = ScanOptions{};
        var scanner = FileScanner.init(self.allocator, scan_options);

        var tree = scanner.scan_directory(target_path) catch |err| {
            std.debug.print("Failed to scan directory: {}\n", .{err});
            return CliError.InitializationFailed;
        };
        defer tree.deinit();

        tree_persistence.save_tree(&tree) catch |err| {
            std.debug.print("Failed to save index: {}\n", .{err});
            return CliError.InitializationFailed;
        };

        std.debug.print("Index initialized successfully.\n", .{});
    }

    fn run_watch(self: *Self) !void {
        const target_path = try self.get_target_path();
        
        std.debug.print("Starting file watcher for: {s}\n", .{target_path});
        std.debug.print("Press Ctrl+C to stop.\n", .{});

        var tree_persistence = try TreePersistence.init(self.allocator, target_path);
        defer tree_persistence.deinit();

        if (!tree_persistence.index_exists()) {
            std.debug.print("No index found. Run 'merkel init' first.\n", .{});
            return CliError.WatchFailed;
        }

        var current_tree = tree_persistence.load_tree() catch |err| {
            std.debug.print("Failed to load existing index: {}\n", .{err});
            return CliError.WatchFailed;
        };
        defer current_tree.deinit();

        var watcher = FileWatcher.init(self.allocator) catch |err| {
            std.debug.print("Failed to initialize file watcher: {}\n", .{err});
            return CliError.WatchFailed;
        };
        defer watcher.deinit();

        watcher.add_recursive_watch(target_path) catch |err| {
            std.debug.print("Failed to add recursive watch: {}\n", .{err});
            return CliError.WatchFailed;
        };

        watcher.start();

        const scan_options = ScanOptions{};
        var scanner = FileScanner.init(self.allocator, scan_options);

        var events = ArrayList(WatchEvent).init(self.allocator);
        defer {
            for (events.items) |*event| {
                event.deinit(self.allocator);
            }
            events.deinit();
        }

        while (true) {
            events.clearRetainingCapacity();
            
            const has_events = watcher.wait_for_events(&events, 1000) catch |err| {
                std.debug.print("Error waiting for events: {}\n", .{err});
                continue;
            };

            if (!has_events) break;

            if (events.items.len > 0) {
                std.debug.print("Detected {} file system events, rescanning...\n", .{events.items.len});

                var new_tree = scanner.scan_directory(target_path) catch |err| {
                    std.debug.print("Failed to rescan directory: {}\n", .{err});
                    continue;
                };
                defer new_tree.deinit();

                var changes = scanner.compare_trees(&current_tree, &new_tree) catch |err| {
                    std.debug.print("Failed to compare trees: {}\n", .{err});
                    continue;
                };
                defer {
                    for (changes.items) |*change| {
                        change.deinit(self.allocator);
                    }
                    changes.deinit();
                }

                if (changes.items.len > 0) {
                    std.debug.print("Changes detected:\n", .{});
                    for (changes.items) |change| {
                        const change_type_str = switch (change.change_type) {
                            .added => "ADDED",
                            .modified => "MODIFIED",
                            .deleted => "DELETED",
                        };
                        std.debug.print("  {s}: {s}\n", .{ change_type_str, change.path });
                    }

                    tree_persistence.save_tree(&new_tree) catch |err| {
                        std.debug.print("Failed to save updated index: {}\n", .{err});
                    };

                    current_tree.deinit();
                    current_tree = try scanner.scan_directory(target_path);
                }

                for (events.items) |*event| {
                    event.deinit(self.allocator);
                }
            }
        }

        std.debug.print("File watcher stopped.\n", .{});
    }

    fn run_check(self: *Self) !void {
        const target_path = try self.get_target_path();
        
        std.debug.print("Checking for changes in: {s}\n", .{target_path});

        var tree_persistence = try TreePersistence.init(self.allocator, target_path);
        defer tree_persistence.deinit();

        var old_tree = tree_persistence.load_tree() catch |err| {
            std.debug.print("Failed to load existing index: {}\n", .{err});
            return;
        };
        defer old_tree.deinit();

        const scan_options = ScanOptions{};
        var scanner = FileScanner.init(self.allocator, scan_options);

        var new_tree = scanner.scan_directory(target_path) catch |err| {
            std.debug.print("Failed to scan directory: {}\n", .{err});
            return;
        };
        defer new_tree.deinit();

        var changes = scanner.compare_trees(&old_tree, &new_tree) catch |err| {
            std.debug.print("Failed to compare trees: {}\n", .{err});
            return;
        };
        defer {
            for (changes.items) |*change| {
                change.deinit(self.allocator);
            }
            changes.deinit();
        }

        if (changes.items.len == 0) {
            std.debug.print("No changes detected.\n", .{});
        } else {
            std.debug.print("Changes detected:\n", .{});
            for (changes.items) |change| {
                const change_type_str = switch (change.change_type) {
                    .added => "ADDED",
                    .modified => "MODIFIED",
                    .deleted => "DELETED",
                };
                std.debug.print("  {s}: {s}\n", .{ change_type_str, change.path });
            }

            tree_persistence.save_tree(&new_tree) catch |err| {
                std.debug.print("Failed to save updated index: {}\n", .{err});
                return;
            };

            std.debug.print("Index updated.\n", .{});
        }
    }

    fn run_status(self: *Self) !void {
        const target_path = try self.get_target_path();
        
        var tree_persistence = try TreePersistence.init(self.allocator, target_path);
        defer tree_persistence.deinit();

        if (!tree_persistence.index_exists()) {
            std.debug.print("No index found for: {s}\n", .{target_path});
            std.debug.print("Run 'merkel init {s}' to create an index.\n", .{target_path});
            return;
        }

        const timestamp = tree_persistence.get_last_scan_timestamp() catch null;
        if (timestamp) |ts| {
            std.debug.print("Index exists for: {s}\n", .{target_path});
            std.debug.print("Last updated: {}\n", .{ts});
        } else {
            std.debug.print("Index exists for: {s}\n", .{target_path});
            std.debug.print("Last updated: unknown\n", .{});
        }

        var tree = tree_persistence.load_tree() catch |err| {
            std.debug.print("Failed to load index: {}\n", .{err});
            return;
        };
        defer tree.deinit();

        const file_count = if (tree.root) |root| count_files_recursive(root) else 0;
        std.debug.print("Tracked files: {}\n", .{file_count});
    }

    fn count_files_recursive(node: *merkle_tree.MerkleNode) u32 {
        var count: u32 = 0;
        
        if (node.node_type == .file) {
            count += 1;
        }
        
        for (node.children.items) |child| {
            count += count_files_recursive(child);
        }
        
        return count;
    }

    fn print_help() !void {
        
        std.debug.print("merkel - Merkle tree-based file system indexer\n\n", .{});
        std.debug.print("USAGE:\n", .{});
        std.debug.print("    merkel <COMMAND> [PATH]\n\n", .{});
        std.debug.print("COMMANDS:\n", .{});
        std.debug.print("    init [PATH]     Initialize index for directory (default: current directory)\n", .{});
        std.debug.print("    watch [PATH]    Watch directory for changes and update index\n", .{});
        std.debug.print("    check [PATH]    Check for changes and update index\n", .{});
        std.debug.print("    status [PATH]   Show index status and information\n", .{});
        std.debug.print("    help            Show this help message\n\n", .{});
        std.debug.print("EXAMPLES:\n", .{});
        std.debug.print("    merkel init                 # Initialize index for current directory\n", .{});
        std.debug.print("    merkel init /path/to/code   # Initialize index for specific directory\n", .{});
        std.debug.print("    merkel watch                # Watch current directory for changes\n", .{});
        std.debug.print("    merkel check /path/to/code  # Check specific directory for changes\n", .{});
        std.debug.print("    merkel status               # Show status of current directory index\n", .{});
    }
};