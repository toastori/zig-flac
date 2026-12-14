const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;

const args = @import("args.zig");

pub const FilePair = struct {
    in : File,
    out: File,

    pub fn close(self: FilePair, io: Io) void {
        if (self.in.handle != File.stdin().handle) self.in.close(io);
        if (self.out.handle != File.stdout().handle) self.out.close(io);
    }
};

pub const OpenError = error { InputError, OutputError, OutputExistError };

pub fn open(io: Io, input_subpath: []const u8, config: args.Config, diag: *[]const u8) OpenError!FilePair {
    var result: FilePair = undefined;

    const cwd = Io.Dir.cwd();

    const input_basename = Dir.path.basename(input_subpath);
    const input_ext_len = Dir.path.extension(input_basename).len;

    const input_subpath_no_ext = input_subpath[0..input_subpath.len - input_ext_len];
    const input_name_no_ext = input_basename[0..input_basename.len - input_ext_len];

    result.in =
        if (std.mem.eql(u8, input_subpath, "--")) File.stdin()
        else cwd.openFile(io, input_subpath, .{}) catch |e| {
            diag.* = @errorName(e);
            return OpenError.InputError;
        };
    errdefer if (result.in.handle != File.stdin().handle) result.in.close(io);

    if (config.output) |subpath| {
        result.out = cwd.createFile(io, subpath, .{ .exclusive = !config.overwrite }) catch |e| switch (e) {
            error.PathAlreadyExists => return OpenError.OutputExistError,
            else => {
                diag.* = @errorName(e);
                return OpenError.OutputError;
            },
        };
    } else {
        var print_buf: [Dir.max_path_bytes]u8 = undefined;
        const subpath = (
            if (config.output_prefix) |prefix| std.mem.print(&print_buf, "{s}{s}.flac", .{ prefix, input_name_no_ext })
            else std.mem.print(&print_buf, "{s}.flac", .{ input_subpath_no_ext })
        ) catch {
            diag.* = @errorName(Dir.PathNameError.NameTooLong);
            return OpenError.OutputError;
        };
        result.out = cwd.createFile(io, subpath, .{ .exclusive = !config.overwrite }) catch |e| switch (e) {
            error.PathAlreadyExists => return OpenError.OutputExistError,
            else => {
                diag.* = @errorName(e);
                return OpenError.OutputError;
            },
        };
    }
    errdefer if (result.out.handle != File.stdout().handle) result.out.close(io);

    return result;
}
