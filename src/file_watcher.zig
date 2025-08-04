const std = @import("std");
const ArrayList = std.ArrayList;
const Allocator = std.mem.Allocator;
const linux = std.os.linux;

pub const WatchEvent = struct {
    path: []const u8,
    event_type: EventType,

    pub fn deinit(self: *WatchEvent, allocator: Allocator) void {
        allocator.free(self.path);
    }
};

pub const EventType = enum {
    created,
    modified,
    deleted,
    moved,
};

pub const FileWatcher = struct {
    allocator: Allocator,
    inotify_fd: i32,
    watch_descriptors: std.HashMap([]const u8, i32, std.hash_map.StringContext, std.hash_map.default_max_load_percentage),
    watched_paths: std.HashMap(i32, []const u8, std.hash_map.AutoContext(i32), std.hash_map.default_max_load_percentage),
    event_buffer: [4096]u8,
    is_running: bool,

    const Self = @This();

    pub fn init(allocator: Allocator) !Self {
        const inotify_fd = linux.inotify_init1(linux.IN.CLOEXEC);
        if (inotify_fd < 0) {
            return error.InotifyInitFailed;
        }

        return Self{
            .allocator = allocator,
            .inotify_fd = @intCast(inotify_fd),
            .watch_descriptors = std.HashMap([]const u8, i32, std.hash_map.StringContext, std.hash_map.default_max_load_percentage).init(allocator),
            .watched_paths = std.HashMap(i32, []const u8, std.hash_map.AutoContext(i32), std.hash_map.default_max_load_percentage).init(allocator),
            .event_buffer = undefined,
            .is_running = false,
        };
    }

    pub fn deinit(self: *Self) void {
        self.stop();
        _ = linux.close(self.inotify_fd);
        
        var path_iterator = self.watched_paths.valueIterator();
        while (path_iterator.next()) |path| {
            self.allocator.free(path.*);
        }
        
        self.watch_descriptors.deinit();
        self.watched_paths.deinit();
    }

    pub fn add_watch(self: *Self, path: []const u8) !void {
        const mask = linux.IN.CREATE | linux.IN.DELETE | linux.IN.MODIFY | linux.IN.MOVE | linux.IN.DELETE_SELF | linux.IN.MOVE_SELF;
        
        const path_cstr = try self.allocator.dupeZ(u8, path);
        defer self.allocator.free(path_cstr);
        
        const wd = linux.inotify_add_watch(self.inotify_fd, path_cstr.ptr, mask);
        if (wd < 0) {
            return error.AddWatchFailed;
        }

        const owned_path = try self.allocator.dupe(u8, path);
        try self.watch_descriptors.put(owned_path, @intCast(wd));
        try self.watched_paths.put(@intCast(wd), owned_path);
    }

    pub fn remove_watch(self: *Self, path: []const u8) !void {
        if (self.watch_descriptors.get(path)) |wd| {
            _ = linux.inotify_rm_watch(self.inotify_fd, wd);
            
            if (self.watched_paths.get(wd)) |watched_path| {
                self.allocator.free(watched_path);
                _ = self.watched_paths.remove(wd);
            }
            
            _ = self.watch_descriptors.remove(path);
        }
    }

    pub fn add_recursive_watch(self: *Self, root_path: []const u8) !void {
        try self.add_watch(root_path);
        try self.add_recursive_watch_helper(root_path);
    }

    fn add_recursive_watch_helper(self: *Self, dir_path: []const u8) !void {
        var dir = std.fs.cwd().openDir(dir_path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.AccessDenied => return,
            else => return err,
        };
        defer dir.close();

        var iterator = dir.iterate();
        while (try iterator.next()) |entry| {
            if (entry.kind != .directory) continue;
            if (entry.name[0] == '.' and std.mem.eql(u8, entry.name, ".merkel")) continue;
            if (entry.name[0] == '.') continue;

            const full_path = try std.fs.path.join(self.allocator, &.{ dir_path, entry.name });
            defer self.allocator.free(full_path);

            try self.add_watch(full_path);
            try self.add_recursive_watch_helper(full_path);
        }
    }

    pub fn start(self: *Self) void {
        self.is_running = true;
    }

    pub fn stop(self: *Self) void {
        self.is_running = false;
    }

    pub fn wait_for_events(self: *Self, events: *ArrayList(WatchEvent), timeout_ms: u32) !bool {
        if (!self.is_running) return false;

        var fds = [_]std.posix.pollfd{
            std.posix.pollfd{
                .fd = self.inotify_fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            },
        };

        const ready = std.posix.poll(&fds, @intCast(timeout_ms)) catch |err| {
            return err;
        };

        if (ready == 0) {
            return true;
        }

        if (fds[0].revents & std.posix.POLL.IN != 0) {
            const bytes_read = linux.read(self.inotify_fd, &self.event_buffer, self.event_buffer.len);
            if (bytes_read <= 0) {
                return true;
            }

            var offset: usize = 0;
            while (offset < bytes_read) {
                const event_ptr = @as(*align(1) const linux.inotify_event, @ptrCast(&self.event_buffer[offset]));
                
                if (self.watched_paths.get(event_ptr.wd)) |base_path| {
                    var full_path: []u8 = undefined;
                    
                    if (event_ptr.len > 0) {
                        const name_start = offset + @sizeOf(linux.inotify_event);
                        const name_end = name_start + event_ptr.len;
                        const name_slice = self.event_buffer[name_start..name_end];
                        const name_len = std.mem.indexOfScalar(u8, name_slice, 0) orelse name_slice.len;
                        const name = name_slice[0..name_len];
                        
                        full_path = try std.fs.path.join(self.allocator, &.{ base_path, name });
                    } else {
                        full_path = try self.allocator.dupe(u8, base_path);
                    }

                    const event_type = self.map_inotify_event_to_event_type(event_ptr.mask);
                    if (event_type) |et| {
                        try events.append(WatchEvent{
                            .path = full_path,
                            .event_type = et,
                        });
                    } else {
                        self.allocator.free(full_path);
                    }
                }

                offset += @sizeOf(linux.inotify_event) + event_ptr.len;
            }
        }

        return true;
    }

    fn map_inotify_event_to_event_type(self: *Self, mask: u32) ?EventType {
        _ = self;
        
        if (mask & linux.IN.CREATE != 0) return .created;
        if (mask & linux.IN.MODIFY != 0) return .modified;
        if (mask & linux.IN.DELETE != 0) return .deleted;
        if (mask & linux.IN.DELETE_SELF != 0) return .deleted;
        if (mask & linux.IN.MOVE != 0) return .moved;
        if (mask & linux.IN.MOVED_FROM != 0) return .deleted;
        if (mask & linux.IN.MOVED_TO != 0) return .created;
        if (mask & linux.IN.MOVE_SELF != 0) return .moved;
        
        return null;
    }
};