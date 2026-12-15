const std = @import("std");
const builtin = @import("builtin");

const flac_type = @import("type.zig");
const simd = @import("simd.zig");
const SampleVariant = flac_type.SampleVariant;

// -- CONSTANT --

pub const MAX_ORDER = 4;

/// Check if the residual is in range
inline fn inRange(num: u64) bool {
    return num <= std.math.maxInt(i32);
}

/// Find the best fixed prediction order by looking for smallest residuals sum \
/// return `null` if any residual is out of i32 range
pub fn bestOrder(
    comptime sv: SampleVariant,
    comptime wide_accumulator: bool,
    samples: []const sv.T(),
) ?u8 {
    if (sv == .wide and !wide_accumulator) @compileError("non wide accumulator shouldn't compile.");
    std.debug.assert(samples.len > MAX_ORDER);

    const INVALID_ORDER = std.math.maxInt(u64);

    // u64 is sufficient to store sum of all (65535) abs(i33) number <- i32 sample side channel
    // by the calculation: 33 + log2(65535) = 33 + 15.999 ~= 49
    var total_error: [5]u64 = @splat(0);
    var abs_or_all:  [5]u64 = @splat(0);

    var prev_error: [4] i64 = @splat (0);

    for (0..4) |i| {
        const err0: i64 = samples[i];
        const err1: i64 = if (i < 1) 0 else err0 - prev_error[0];
        const err2: i64 = if (i < 2) 0 else err1 - prev_error[1];
        const err3: i64 = if (i < 3) 0 else err2 - prev_error[2];

        const abs0: u64 = @abs(err0);
        const abs1: u64 = @abs(err1);
        const abs2: u64 = @abs(err2);
        const abs3: u64 = @abs(err3);

        prev_error[0] = err0;
        prev_error[1] = err1;
        prev_error[2] = err2;
        prev_error[3] = err3;

        total_error[0] += @abs(abs0);
        total_error[1] += @abs(abs1);
        total_error[2] += @abs(abs2);
        total_error[3] += @abs(abs3);

        if (wide_accumulator) abs_or_all[0] |= abs0;
        if (wide_accumulator) abs_or_all[1] |= abs1;
        if (wide_accumulator) abs_or_all[2] |= abs2;
        if (wide_accumulator) abs_or_all[3] |= abs3;
    }

    for (4..samples.len) |i| {
        const err0: i64 = samples[i];
        const err1: i64 = err0 - prev_error[0];
        const err2: i64 = err1 - prev_error[1];
        const err3: i64 = err2 - prev_error[2];
        const err4: i64 = err3 - prev_error[3];

        const abs0: u64 = @abs(err0);
        const abs1: u64 = @abs(err1);
        const abs2: u64 = @abs(err2);
        const abs3: u64 = @abs(err3);
        const abs4: u64 = @abs(err4);

        prev_error[0] = err0;
        prev_error[1] = err1;
        prev_error[2] = err2;
        prev_error[3] = err3;

        total_error[0] += @abs(abs0);
        total_error[1] += @abs(abs1);
        total_error[2] += @abs(abs2);
        total_error[3] += @abs(abs3);
        total_error[4] += @abs(abs4);

        if (wide_accumulator) abs_or_all[0] |= abs0;
        if (wide_accumulator) abs_or_all[1] |= abs1;
        if (wide_accumulator) abs_or_all[2] |= abs2;
        if (wide_accumulator) abs_or_all[3] |= abs3;
        if (wide_accumulator) abs_or_all[4] |= abs4;
    }

    inline for (&total_error, abs_or_all) |*err, orall| {
        if (wide_accumulator and !inRange(orall)) err.* = INVALID_ORDER;
    }

    const best_order: u8 = @intCast(std.mem.indexOfMin(u64, &total_error));

    return if (!wide_accumulator or total_error[best_order] != INVALID_ORDER) best_order else null;
}

pub fn calcResiduals(
    comptime sv: SampleVariant,
    noalias samples: []const align(simd.VEC_ALIGN_OF(sv.T())) sv.T(),
    noalias dest: []align(simd.VEC_ALIGN32) i32,
    order: usize,
) void {
    std.debug.assert(order <= MAX_ORDER);

    const calcResidualsFn = switch (comptime simd.do_simd) {
        true => calcResiduals_vector,
        else => calcResiduals_scalar,
    };

    return calcResidualsFn(sv, samples, dest, order);
}

fn calcResiduals_scalar(
    comptime sv: SampleVariant,
    noalias samples: []const align(simd.VEC_ALIGN_OF(sv.T())) sv.T(),
    noalias dest: []align(simd.VEC_ALIGN32) i32,
    order: usize,
) void {
    switch (order) {
        0 => switch (sv) {
            .wide => for (samples, dest) |s, *d| { d.* = @intCast(s); },
            .normal => @memcpy(dest, samples),
        },
        1 => for (samples[1..], dest[1..], 1..) |s, *d, i| {
            d.* = @intCast(s -% samples[i-1]);
        },
        2 => for (samples[2..], dest[2..], 2..) |s, *d, i| {
            d.* = @intCast(s -% samples[i-1]*%2 +% samples[i-2]);
        },
        3 => for (samples[3..], dest[3..], 3..) |s, *d, i| {
            d.* = @intCast(s -% samples[i-1]*%3 +% samples[i-2]*%3 -% samples[i-3]);
        },
        4 => for (samples[4..], dest[4..], 4..) |s, *d, i| {
            d.* = @intCast(s -% samples[i-1]*%4 +% samples[i-2]*%6 -% samples[i-3]*%4 +% samples[i-4]);
        },
        else => unreachable,
    }
}

fn calcResiduals_vector(
    comptime sv: SampleVariant,
    noalias samples: []const align(simd.VEC_ALIGN_OF(sv.T())) sv.T(),
    noalias dest: []align(simd.VEC_ALIGN32) i32,
    order: usize,
) void {
    if (order == 0) return calcResiduals_scalar(sv, samples, dest, 0);

    const T = sv.T();
    const vlanes = std.simd.suggestVectorLength(T) orelse 1;
    const V = @Vector(vlanes, T);

    const COEFF: [4][4]i32 = .{
        .{ 1, 0, 0, 0 }, // 1
        .{ 2, 1, 0, 0 }, // 2
        .{ 3, 3, 1, 0 }, // 3
        .{ 4, 6, 4, 1 }, // 4
        // -  +  -  +
    };

    const OFFSET: [4][4]usize = .{
        .{ 1, 0, 0, 0 },
        .{ 1, 2, 0, 0 },
        .{ 1, 2, 3, 0 },
        .{ 1, 2, 3, 4 },
    };

    const c1: V = @splat(COEFF[order - 1][0]);
    const c2: V = @splat(COEFF[order - 1][1]);
    const c3: V = @splat(COEFF[order - 1][2]);
    const c4: V = @splat(COEFF[order - 1][3]);

    // parts that cannot be aligned
    calcResiduals_scalar(sv, samples[0..vlanes], dest[0..vlanes], order);

    var idx: usize = vlanes;
    while (idx < samples.len) : (idx += vlanes) {
        const s0: V = samples.ptr[idx..][0..vlanes].*;
        const s1: V = samples.ptr[idx - OFFSET[order - 1][0]..][0..vlanes].*;
        const s2: V = samples.ptr[idx - OFFSET[order - 1][1]..][0..vlanes].*;
        const s3: V = samples.ptr[idx - OFFSET[order - 1][2]..][0..vlanes].*;
        const s4: V = samples.ptr[idx - OFFSET[order - 1][3]..][0..vlanes].*;

        const result: @Vector(vlanes, i32) = @truncate(s0 -% s1*%c1 +% s2*%c2 -% s3*%c3 +% s4*%c4);
        dest.ptr[idx..][0..vlanes].* = result;
    }
}
