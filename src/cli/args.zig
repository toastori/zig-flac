const std = @import("std");
const Allocator = std.mem.Allocator;
const ArgIter = std.process.Args.Iterator;
const Io = std.Io;

pub const Config = struct {
    input_files         : std.ArrayList([]const u8) = .empty,
    // General
    version             : bool          = false,
    help                : bool          = false,
    overwrite           : bool          = false,
    output              : ?[]const u8   = null,
    output_prefix       : ?[]const u8   = null,
    silent_total        : bool          = false,
    // Encoding
    comp_level          : u8            = 2,
    pred_order_max      : ?u8           = null,
    blocksize           : ?u16          = null,
    mid_side            : ?bool         = null,
    rice_part_order_max : ?u4           = null,
    rice_parm_order_max : ?u5           = null,
    waste_bits          : ?bool         = null,
};

const VERSION = "toastori flac 0.0.2";

const HELP =
\\Usage:
\\flac [<general/encoding>] [INPUTFILE [...]]
\\
\\General options:
\\  -v, --version                       Show the program's version number
\\  -h, --help                          Show this screen
\\  -f, --force                         Force overwriting of output files
\\  -o, --output-name=FILENAME          Force the output file name
\\      --output-prefix=STRING          Prepend STRING to output name
\\      --totally-silent                Do not print anything, including errors
\\
\\Encoding options, defaulting to -2 and one CPU thread:
\\  -0, --compression-level-0, --fast   Synonymous with -l 0 -b 1152 -r 3
\\  -1, --compression-level-1,          Synonymous with -l 0 -b 4096 -m -r 6
\\  -2, --compression-level-2,          Synonymous with -l 0 -b 4096 -m -r 8
\\  -l, --max-lpc-order=#               Max LPC order, 0 => only fixed predictors
\\  -b, --blocksize=#                   Specify blocksize in samples
\\  -m, --mid-side                      Try mid-side coding for each frame
\\  -M, --adaptive-mid-side             Same as --mid-side, for compatibility
\\  -r, --rice-partition-order=#        Set max residual partition order
\\      --rice-param-order=#            Set max rice param order (default to max)
\\  -w, --waste-bits                    Enable waste bits deletion
\\
;

pub fn printVersion(io: Io) Io.Writer.Error!void {
    var stdout_w = Io.File.stdout().writer(io, &.{});
    try stdout_w.interface.print("{s}\n", .{ VERSION });
}

pub fn printHelp(io: Io) Io.Writer.Error!void {
    var stdout_w = Io.File.stdout().writer(io, &.{});
    try stdout_w.interface.print("{s}\n\n{s}", .{ VERSION, HELP });
}

const ParseError = error { HadError } || Allocator.Error || Io.Writer.Error;

pub fn parseArgs(args: std.process.Args, arena: Allocator, io: Io) ParseError!?Config {
    var config: Config = .{};

    var had_err: bool = false;
    var stderr_buf: [1024]u8 = undefined;
    var stderr_w = Io.File.stderr().writer(io, &stderr_buf);
    const stderr = &stderr_w.interface;

    var arg_iter = try args.iterateAllocator(arena);
    _ = arg_iter.next(); // exe name

    while (arg_iter.next()) |arg| {
        if (std.mem.eql(u8, arg, "--")) {
            try config.input_files.append(arena, "");
        } else if (std.mem.startsWith(u8, arg, "--")) { // full name
            const split_pos = std.mem.findScalar(u8, arg[2..], '=');
            const key = if (split_pos) |pos| arg[2..][0..pos]  else arg[2..];
            const val = if (split_pos) |pos| arg[2..][pos+1..] else &.{};

            fullArgs(stderr, &config, key, val, split_pos) catch |e| switch (e) {
                error.InvalidArgument => had_err = true,
                else => |err| return err,
            };
        } else if (std.mem.startsWith(u8, arg, "-")) { // short flag
            shortArgs(stderr, &config, arg[1..], &arg_iter) catch |e| switch (e) {
                error.InvalidArgument => had_err = true,
                else => |err| return err,
            };
        } else { // input file names
            try config.input_files.append(arena, arg);
        }
    }

    if (config.help) {
        printHelp(io) catch std.process.exit(1);
        return null;
    } else if (config.version) {
        printVersion(io) catch std.process.exit(1);
        return null;
    }

    checkArgs(stderr, config) catch |e| switch (e) {
        error.InvalidArgument => had_err = true,
        else => |err| return err,
    };

    try stderr.flush();

    if (had_err) return ParseError.HadError;
    return config;
}

const ArgError = error { InvalidArgument } || Io.Writer.Error;

fn fullArgs(err_writer: *Io.Writer, config: *Config, key: []const u8, val: []const u8, split_pos: ?usize) ArgError!void {
    const FullNames = enum {
        // General
        @"version",
        @"help",
        @"force",
        @"output-name",
        @"output-prefix",
        @"totally-silent",
        // Encoding
        @"fast",
        @"compression-level-0",
        @"compression-level-1",
        @"compression-level-2",
        @"max-lpc-order",
        @"blocksize",
        @"mid-side",
        @"adaptive-mid-side",
        @"rice-partition-order",
        @"rice-param-order",
        @"waste-bits",
    };
    switch (std.meta.stringToEnum(FullNames, key) orelse {
        try err_writer.print("flac: unrecognized option `{s}'\n", .{key});
        return ArgError.InvalidArgument;
    }) {
        // General
        .@"version"                 => config.version               = try fullCheckBool(err_writer, key, split_pos),
        .@"help"                    => config.help                  = try fullCheckBool(err_writer, key, split_pos),
        .@"force"                   => config.overwrite             = try fullCheckBool(err_writer, key, split_pos),
        .@"output-name"             => config.output                = try fullCheckStr(err_writer, key, val, split_pos),
        .@"output-prefix"           => config.output_prefix         = try fullCheckStr(err_writer, key, val, split_pos),
        .@"totally-silent"          => config.silent_total          = try fullCheckBool(err_writer, key, split_pos),
        // Encoding
        .@"fast",
        .@"compression-level-0"     => {
            _ = try fullCheckBool(err_writer, key, split_pos);
            config.comp_level = 0;
        },
        .@"compression-level-1"     => {
            _ = try fullCheckBool(err_writer, key, split_pos);
            config.comp_level = 1;
        },
        .@"compression-level-2"     => {
            _ = try fullCheckBool(err_writer, key, split_pos);
            config.comp_level = 2;
        },
        .@"max-lpc-order"           => config.pred_order_max        = try fullCheckInt(u8 , err_writer, key, val, split_pos, 32, 0),
        .@"blocksize"               => config.blocksize             = try fullCheckInt(u16, err_writer, key, val, split_pos, 65535, 16),
        .@"mid-side",
        .@"adaptive-mid-side"       => config.mid_side              = try fullCheckBool(err_writer, key, split_pos),
        .@"rice-partition-order"    => config.rice_part_order_max   = try fullCheckInt(u4 , err_writer, key, val, split_pos, 15, 0),
        .@"rice-param-order"        => config.rice_parm_order_max   = try fullCheckInt(u5 , err_writer, key, val, split_pos, 30, 0),
        .@"waste-bits"              => config.waste_bits            = try fullCheckBool(err_writer, key, split_pos),
    }
}

fn shortArgs(err_writer: *Io.Writer, config: *Config, token: []const u8, arg_iter: *ArgIter) ArgError!void {
    for (token, 0..) |c, i| {
        switch (c) {
            // General
            'v' =>   config.version               = true,
            'h' =>   config.help                  = true,
            'f' =>   config.overwrite             = true,
            'o' => { config.output                = try shortCheckValue(err_writer, token[i..], arg_iter)               ; break; },
            //Encoding
            '0' =>   config.comp_level            = 0,
            '1' =>   config.comp_level            = 1,
            '2' =>   config.comp_level            = 2,
            'l' => { config.pred_order_max        = try shortCheckInt(u8, err_writer, token[i..], arg_iter, 32, 0)      ; break; },
            'b' => { config.blocksize             = try shortCheckInt(u16, err_writer, token[i..], arg_iter, 65535, 16)  ; break; },
            'm',
            'M' => config.mid_side              = true,
            'r' => { config.rice_part_order_max   = try shortCheckInt(u4, err_writer, token[i..], arg_iter, 15, 0)      ; break; },
            'w' =>   config.waste_bits            = true,
            else => {
                try err_writer.print("flac: unrecognized option `-{c}'\n", .{c});
                return ArgError.InvalidArgument;
            }
        }
    }
}

fn checkArgs(err_writer: *Io.Writer, config: Config) ArgError!void {
    var had_err: bool = false;

    if (config.input_files.items.len == 0) {
        try err_writer.writeAll("flac: no input files are specified\n");
        had_err = true;
    }
    if (config.output != null and config.output_prefix != null) {
        try err_writer.writeAll("flac: argument conflict of -o/--output= and --output-prefix=\n");
        had_err = true;
    }
    if (config.output != null and config.input_files.items.len > 1) {
        try err_writer.writeAll("flac: argument conflict of -o/--output= and multiple input files\n");
        had_err = true;
    }

    if (had_err) return ArgError.InvalidArgument;
}

fn fullCheckBool(err_writer: *Io.Writer, key: []const u8, split_pos: ?usize) ArgError!bool {
    if (split_pos == null) return true;
    try err_writer.print("flac: option `--{s}' doesn't allow an argument\n", .{key});
    return ArgError.InvalidArgument;
}

fn fullCheckInt(
    T: type, err_writer: *Io.Writer, key: []const u8, val: []const u8, split_pos: ?usize, max: u32, min: u32
) ArgError!T {
    switch (@typeInfo(T)) { .int => {}, else => @compileError("invalid type " ++ @typeName(T) ++ " for T")}
    try fullCheckValue(err_writer, key, split_pos);
    const num: ?T = std.fmt.parseInt(T, val, 10) catch null;
    if (num) |n| if (n >= min and n <= max) return n;
    try err_writer.print("flac: invalid value '{s}' for `--{s}', must be >= {d} and <= {d}\n", .{ val, key, min, max });
    return ArgError.InvalidArgument;
}

fn fullCheckStr(err_writer: *Io.Writer, key: []const u8, val: []const u8, split_pos: ?usize) ArgError![]const u8 {
    try fullCheckValue(err_writer, key, split_pos);
    return val;
}

fn fullCheckValue(err_writer: *Io.Writer, key: []const u8, split_pos: ?usize) ArgError!void {
    if (split_pos != null) return;
    try err_writer.print("flac: option `--{s}' requires an argument\n", .{key});
    return ArgError.InvalidArgument;
}

/// `token_left` includes key (the flag)
fn shortCheckInt(
    T: type, err_writer: *Io.Writer, token_left: []const u8, arg_iter: *ArgIter, max: u32, min: u32
) ArgError!T {
    switch (@typeInfo(T)) { .int => {}, else => @compileError("invalid type " ++ @typeName(T) ++ " for T")}
    std.debug.assert(token_left.len > 0);
    const key = token_left[0];
    const val: []const u8 = try shortCheckValue(err_writer, token_left, arg_iter);
    const num: ?T = std.fmt.parseInt(T, val, 10) catch null;
    if (num) |n| if (n >= min and n <= max) return n;
    try err_writer.print("flac: invalid value '{s}' for `-{c}', must be >= {d} and <= {d}\n", .{ val, key, min, max });
    return ArgError.InvalidArgument;
}

fn shortCheckValue(err_writer: *Io.Writer, token_left: []const u8, arg_iter: *ArgIter) ArgError![]const u8 {
    return switch (token_left.len) {
        0 => unreachable,
        1 => arg_iter.next() orelse {
            try err_writer.print("flac: option `-{c}' requires an argument\n", .{token_left[0]});
            return ArgError.InvalidArgument;
        },
        else => token_left[1..],
    };
}
