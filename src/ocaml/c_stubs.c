#include <caml/mlvalues.h>
#include <caml/memory.h>
#include <caml/alloc.h>
#include <sys/socket.h>
#include <unistd.h>
#include <fcntl.h>
#include <time.h>
#include <string.h>
#include <stdint.h>
#include <arm_neon.h>
#include <pthread.h>
#ifdef __APPLE__
#include <mach/mach.h>
#include <mach/thread_policy.h>
#endif

CAMLprim value caml_pin_to_p_cores(value v_affinity_tag) {
#ifdef __APPLE__
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    thread_affinity_policy_data_t policy = { (int)Long_val(v_affinity_tag) };
    thread_policy_set(mach_thread_self(), THREAD_AFFINITY_POLICY, (thread_policy_t)&policy, THREAD_AFFINITY_POLICY_COUNT);
#endif
    return Val_unit;
}

CAMLprim value caml_get_time_ns(value unit) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    uint64_t ns = (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
    return Val_long(ns);
}

// Hardware ARM NEON SIMD 64-byte Sum (Zero-alloc)
CAMLprim value caml_fast_sum_64(value v_bytes, value v_offset) {
    const uint8_t* ptr = (const uint8_t*)Bytes_val(v_bytes) + Long_val(v_offset);
    uint8x16_t v0 = vld1q_u8(ptr);
    uint8x16_t v1 = vld1q_u8(ptr + 16);
    uint8x16_t v2 = vld1q_u8(ptr + 32);
    uint8x16_t v3 = vld1q_u8(ptr + 48);

    uint16x8_t s0 = vpaddlq_u8(v0);
    uint16x8_t s1 = vpadalq_u8(s0, v1);
    uint16x8_t s2 = vpadalq_u8(s1, v2);
    uint16x8_t s3 = vpadalq_u8(s2, v3);

    uint32_t sum = vaddlvq_u16(s3);
    return Val_long(sum);
}

CAMLprim value caml_socketpair_init(value unit) {
    int sv[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
        return Val_int(-1);
    }
    int buf_size = 1024 * 1024;
    setsockopt(sv[0], SOL_SOCKET, SO_RCVBUF, &buf_size, sizeof(buf_size));
    setsockopt(sv[1], SOL_SOCKET, SO_SNDBUF, &buf_size, sizeof(buf_size));

    value pair = caml_alloc_tuple(2);
    Store_field(pair, 0, Val_int(sv[0]));
    Store_field(pair, 1, Val_int(sv[1]));
    return pair;
}

CAMLprim value caml_sock_write(value v_fd, value v_bytes, value v_off, value v_len) {
    int fd = Int_val(v_fd);
    const char* ptr = (const char*)Bytes_val(v_bytes) + Long_val(v_off);
    size_t len = Long_val(v_len);
    ssize_t n = write(fd, ptr, len);
    return Val_long(n);
}

CAMLprim value caml_sock_read(value v_fd, value v_bytes, value v_off, value v_len) {
    int fd = Int_val(v_fd);
    char* ptr = (char*)Bytes_val(v_bytes) + Long_val(v_off);
    size_t len = Long_val(v_len);
    ssize_t n = read(fd, ptr, len);
    return Val_long(n);
}

CAMLprim value caml_sock_close(value v_fd) {
    close(Int_val(v_fd));
    return Val_unit;
}

CAMLprim value caml_fast_memmove(value v_bytes, value v_dst_off, value v_src_off, value v_len) {
    char* base = (char*)Bytes_val(v_bytes);
    memmove(base + Long_val(v_dst_off), base + Long_val(v_src_off), Long_val(v_len));
    return Val_unit;
}

CAMLprim value caml_read_u32(value v_bytes, value v_off) {
    const uint8_t* ptr = (const uint8_t*)Bytes_val(v_bytes) + Long_val(v_off);
    uint32_t val;
    memcpy(&val, ptr, 4);
    return Val_long(val);
}

CAMLprim value caml_read_u64(value v_bytes, value v_off) {
    const uint8_t* ptr = (const uint8_t*)Bytes_val(v_bytes) + Long_val(v_off);
    uint64_t val;
    memcpy(&val, ptr, 8);
    return Val_long(val);
}

CAMLprim value caml_write_packet_header(value v_bytes, value v_off, value v_magic, value v_len, value v_time) {
    uint8_t* ptr = (uint8_t*)Bytes_val(v_bytes) + Long_val(v_off);
    uint32_t magic = (uint32_t)Long_val(v_magic);
    uint32_t len = (uint32_t)Long_val(v_len);
    uint64_t time_ns = (uint64_t)Long_val(v_time);

    memcpy(ptr, &magic, 4);
    memcpy(ptr + 4, &len, 4);
    memcpy(ptr + 8, &time_ns, 8);
    for (size_t i = 8; i < 64; ++i) {
        ptr[8 + i] = (uint8_t)(i & 0xFF);
    }
    
    // NEON sum
    uint8x16_t v0 = vld1q_u8(ptr + 8);
    uint8x16_t v1 = vld1q_u8(ptr + 24);
    uint8x16_t v2 = vld1q_u8(ptr + 40);
    uint8x16_t v3 = vld1q_u8(ptr + 56);
    uint16x8_t s0 = vpaddlq_u8(v0);
    uint16x8_t s1 = vpadalq_u8(s0, v1);
    uint16x8_t s2 = vpadalq_u8(s1, v2);
    uint16x8_t s3 = vpadalq_u8(s2, v3);
    uint32_t sum = vaddlvq_u16(s3);

    memcpy(ptr + 72, &sum, 4);
    return Val_unit;
}
