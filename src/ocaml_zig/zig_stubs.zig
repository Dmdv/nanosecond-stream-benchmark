const std = @import("std");
const builtin = @import("builtin");

const c = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("unistd.h");
    @cInclude("fcntl.h");
    @cInclude("time.h");
});

extern fn pthread_set_qos_class_self_np(qos_class: c_uint, relative_priority: c_int) c_int;
extern fn mach_thread_self() c_uint;
extern fn thread_policy_set(thread: c_uint, flavor: c_uint, policy_info: [*]const c_int, count: c_uint) c_int;

export fn caml_zig_pin_to_p_cores(v_affinity_tag: usize) callconv(.c) usize {
    if (comptime builtin.os.tag == .macos) {
        const QOS_CLASS_USER_INTERACTIVE: c_uint = 0x21;
        _ = pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        const policy: [1]c_int = .{@as(c_int, @intCast(v_affinity_tag >> 1))};
        const THREAD_AFFINITY_POLICY: c_uint = 4;
        _ = thread_policy_set(
            mach_thread_self(),
            THREAD_AFFINITY_POLICY,
            &policy,
            1,
        );
    }
    return 1;
}

extern fn caml_alloc_tuple(wosize: usize) usize;

export fn caml_zig_get_time_ns(_: usize) callconv(.c) usize {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    const ns = @as(u64, @intCast(ts.tv_sec)) * 1_000_000_000 + @as(u64, @intCast(ts.tv_nsec));
    return (ns << 1) + 1;
}

// First-class SIMD in Zig: native @Vector(16, u8) and @reduce
export fn caml_zig_fast_sum_64(v_bytes: usize, v_offset: usize) callconv(.c) usize {
    const raw_ptr = @as([*]const u8, @ptrFromInt(v_bytes));
    const offset = v_offset >> 1;
    const ptr = raw_ptr + offset;

    const V = @Vector(16, u8);
    const v0: V = ptr[0..16].*;
    const v1: V = ptr[16..32].*;
    const v2: V = ptr[32..48].*;
    const v3: V = ptr[48..64].*;

    const s0: u32 = @reduce(.Add, @as(@Vector(16, u16), v0));
    const s1: u32 = @reduce(.Add, @as(@Vector(16, u16), v1));
    const s2: u32 = @reduce(.Add, @as(@Vector(16, u16), v2));
    const s3: u32 = @reduce(.Add, @as(@Vector(16, u16), v3));

    const total = s0 + s1 + s2 + s3;
    return (total << 1) + 1;
}

export fn caml_zig_socketpair_init(_: usize) callconv(.c) usize {
    var sv: [2]c_int = undefined;
    if (c.socketpair(c.AF_UNIX, c.SOCK_STREAM, 0, &sv) != 0) {
        return @as(usize, @bitCast(@as(isize, -1)));
    }
    const buf_size: c_int = 1024 * 1024;
    _ = c.setsockopt(sv[0], c.SOL_SOCKET, c.SO_RCVBUF, &buf_size, @sizeOf(c_int));
    _ = c.setsockopt(sv[1], c.SOL_SOCKET, c.SO_SNDBUF, &buf_size, @sizeOf(c_int));

    const pair = caml_alloc_tuple(2);
    const ptr = @as([*]usize, @ptrFromInt(pair));
    ptr[0] = (@as(usize, @intCast(sv[0])) << 1) + 1;
    ptr[1] = (@as(usize, @intCast(sv[1])) << 1) + 1;
    return pair;
}

export fn caml_zig_sock_write(v_fd: usize, v_bytes: usize, v_off: usize, v_len: usize) callconv(.c) usize {
    const fd = @as(c_int, @intCast(v_fd >> 1));
    const raw_ptr = @as([*]const u8, @ptrFromInt(v_bytes));
    const off = v_off >> 1;
    const len = v_len >> 1;
    const n = c.write(fd, @as(?*const anyopaque, @ptrCast(raw_ptr + off)), len);
    return (@as(usize, @bitCast(n)) << 1) + 1;
}

export fn caml_zig_sock_read(v_fd: usize, v_bytes: usize, v_off: usize, v_len: usize) callconv(.c) usize {
    const fd = @as(c_int, @intCast(v_fd >> 1));
    const raw_ptr = @as([*]u8, @ptrFromInt(v_bytes));
    const off = v_off >> 1;
    const len = v_len >> 1;
    const n = c.read(fd, @as(?*anyopaque, @ptrCast(raw_ptr + off)), len);
    return (@as(usize, @bitCast(n)) << 1) + 1;
}

export fn caml_zig_sock_close(v_fd: usize) callconv(.c) usize {
    const fd = @as(c_int, @intCast(v_fd >> 1));
    _ = c.close(fd);
    return 1;
}

export fn caml_zig_fast_memmove(v_bytes: usize, v_dst_off: usize, v_src_off: usize, v_len: usize) callconv(.c) usize {
    const raw_ptr = @as([*]u8, @ptrFromInt(v_bytes));
    const dst_off = v_dst_off >> 1;
    const src_off = v_src_off >> 1;
    const len = v_len >> 1;
    @memmove(raw_ptr[dst_off .. dst_off + len], raw_ptr[src_off .. src_off + len]);
    return 1;
}

export fn caml_zig_read_u32(v_bytes: usize, v_off: usize) callconv(.c) usize {
    const raw_ptr = @as([*]const u8, @ptrFromInt(v_bytes));
    const off = v_off >> 1;
    const val = @as(*const align(1) u32, @ptrCast(raw_ptr + off)).*;
    return (@as(usize, val) << 1) + 1;
}

export fn caml_zig_read_u64(v_bytes: usize, v_off: usize) callconv(.c) usize {
    const raw_ptr = @as([*]const u8, @ptrFromInt(v_bytes));
    const off = v_off >> 1;
    const val = @as(*const align(1) u64, @ptrCast(raw_ptr + off)).*;
    return (val << 1) + 1;
}

export fn caml_zig_write_packet_header(v_bytes: usize, v_off: usize, v_magic: usize, v_len: usize, v_time: usize) callconv(.c) usize {
    const raw_ptr = @as([*]u8, @ptrFromInt(v_bytes));
    const off = v_off >> 1;
    const magic = @as(u32, @intCast(v_magic >> 1));
    const len = @as(u32, @intCast(v_len >> 1));
    const time_ns = @as(u64, @intCast(v_time >> 1));

    const ptr = raw_ptr + off;
    @as(*align(1) u32, @ptrCast(ptr)).* = magic;
    @as(*align(1) u32, @ptrCast(ptr + 4)).* = len;
    @as(*align(1) u64, @ptrCast(ptr + 8)).* = time_ns;

    var i: usize = 8;
    while (i < 64) : (i += 1) {
        ptr[8 + i] = @as(u8, @intCast(i & 0xFF));
    }

    const V = @Vector(16, u8);
    const v0: V = (ptr + 8)[0..16].*;
    const v1: V = (ptr + 8)[16..32].*;
    const v2: V = (ptr + 8)[32..48].*;
    const v3: V = (ptr + 8)[48..64].*;

    const s0: u32 = @reduce(.Add, @as(@Vector(16, u16), v0));
    const s1: u32 = @reduce(.Add, @as(@Vector(16, u16), v1));
    const s2: u32 = @reduce(.Add, @as(@Vector(16, u16), v2));
    const s3: u32 = @reduce(.Add, @as(@Vector(16, u16), v3));
    const sum = s0 + s1 + s2 + s3;

    @as(*align(1) u32, @ptrCast(ptr + 72)).* = sum;
    return 1;
}
