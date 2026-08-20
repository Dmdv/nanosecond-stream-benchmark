# Nanosecond Stream Benchmark

> High-throughput zero-copy ring buffer and low-latency socket stream processing in C++23, Rust, Zig 0.16, and OCaml 5.

[![C++23](https://img.shields.io/badge/C%2B%2B-23-00599C?style=flat-square)](https://en.cppreference.com/w/cpp/23)
[![Rust](https://img.shields.io/badge/Rust-2021-DEA584?style=flat-square)](https://www.rust-lang.org/)
[![Zig](https://img.shields.io/badge/Zig-0.16.0-F7A41D?style=flat-square)](https://ziglang.org/)
[![OCaml](https://img.shields.io/badge/OCaml-5.5.0-EE6A1A?style=flat-square)](https://ocaml.org/)
[![License: MIT](https://img.shields.io/badge/License-MIT-333333?style=flat-square)](LICENSE)

---

## 1. Overview

This benchmark investigates the performance limits of financial market data processing (e.g., ITCH/OUCH protocols) using zero-copy sliding-window ring buffers and SIMD-accelerated checksum validation.

Measurements evaluate two key workloads on Apple Silicon (ARM64):
1. **Kernel Socket Streaming (2,000,000 packets)**: Full-duplex `AF_UNIX` streaming throughput, bandwidth, and end-to-end tail latency percentiles ($p50$, $p90$, $p99$, $p99.9$).
2. **In-Memory Zero-Copy Parsing (10,000,000 packets)**: Memory bandwidth, throughput, and nanoseconds required per packet.

---

## 2. Benchmark Results

All benchmarks were executed on Apple Silicon Performance Cores (P-cores) using Darwin `QOS_CLASS_USER_INTERACTIVE` and Mach `THREAD_AFFINITY_POLICY` cache cluster pinning.

### 2.1 In-Memory Parsing Performance (10,000,000 Packets)

| Language / Configuration | Throughput | Bandwidth | Latency / Packet |
| :--- | :---: | :---: | :---: |
| **Rust Standard (LLVM-aided)** | **619.41 M pkt/s** | **43.84 GB/s** | **1.61 ns** |
| **Zig 0.16 Standard** | 543.09 M pkt/s | 38.44 GB/s | 1.84 ns |
| **C++23 Optimized (ARM NEON)** | 539.33 M pkt/s | 38.17 GB/s | 1.85 ns |
| **C++23 Standard** | 534.76 M pkt/s | 37.85 GB/s | 1.87 ns |
| **Zig 0.16 Optimized (@Vector)** | 529.60 M pkt/s | 37.49 GB/s | 1.89 ns |
| **Rust Optimized (ARM NEON)** | 503.42 M pkt/s | 35.63 GB/s | 1.99 ns |
| **OCaml 5 + C FFI (`[@@noalloc]`)** | 207.29 M pkt/s | 14.67 GB/s | 4.82 ns |
| **OCaml 5 + Zig FFI (`@Vector`)** | 193.59 M pkt/s | 13.70 GB/s | 5.17 ns |
| **OCaml 5 Standard (Pure)** | 31.47 M pkt/s | 2.23 GB/s | 31.78 ns |

### 2.2 Socket Streaming & Tail Latency (2,000,000 Packets)

| Language / Configuration | Throughput | Rate | $p50$ | $p90$ | $p99$ | $p99.9$ |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **Rust Optimized (ARM NEON)** | **97.20 M pkt/s** | **7.05 GB/s** | 5.45 µs | 8.46 µs | 18.2 µs | 28.8 µs |
| **OCaml 5 + C FFI** | **96.20 M pkt/s** | **6.97 GB/s** | 46.00 µs | 83.00 µs | 103.0 µs | 119.0 µs |
| **Rust Standard (LLVM-aided)** | **89.24 M pkt/s** | **6.47 GB/s** | **3.83 µs** | **6.75 µs** | **15.3 µs** | **35.8 µs** |
| **C++23 Standard** | 85.76 M pkt/s | 6.22 GB/s | 2.71 µs | 6.63 µs | 20.9 µs | 38.5 µs |
| **C++23 Optimized (ARM NEON)** | 78.94 M pkt/s | 5.72 GB/s | 2.96 µs | 7.25 µs | 54.0 µs | 193.4 µs |
| **OCaml 5 + Zig FFI** | 59.06 M pkt/s | 4.28 GB/s | 3.00 µs | 10.00 µs | 224.0 µs | 591.0 µs |
| **Zig 0.16 Standard** | 58.45 M pkt/s | 4.24 GB/s | 6.00 µs | 12.00 µs | 38.0 µs | 51.0 µs |
| **Zig 0.16 Optimized** | 52.69 M pkt/s | 3.82 GB/s | 7.00 µs | 100.0 µs | 322.0 µs | 366.0 µs |
| **OCaml 5 Standard (Pure)** | 11.53 M pkt/s | 0.84 GB/s | 11.78 µs | 16.90 µs | 29.1 µs | 74.2 µs |

---

## 3. Protocol Specification

Each binary message has a fixed size of 76 bytes:

```
 0                   1                   2                   3
 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                       Magic (0xAA55AA55)                      |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                       Payload Length (64)                     |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                    Client Timestamp (64-bit)                  |
|                                                               |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                   Payload Body (56 bytes)                     |
|                              ...                              |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|                     Checksum (32-bit SIMD)                    |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
```

### Processing Pipeline

```mermaid
flowchart LR
    A[Sender Thread] -->|AF_UNIX Write| B[Socket Buffer 1MB]
    B -->|Zero-Copy Read| C[FastRingBuffer 64KB]
    C -->|Compaction / Slide| D[PacketView Struct]
    D -->|SIMD Verification| E[Checksum Validation]
    E -->|Time Delta| F[Latency Histogram]
```

---

## 4. Key Optimization Techniques

### 4.1 Socket Buffer Sizing
The operating system default buffer for `AF_UNIX` sockets (32 KB - 64 KB) causes severe thread contention and blocking context switches. Setting `SO_RCVBUF` and `SO_SNDBUF` to 1 MB (`1024 * 1024`) reduces context switches by over 80% and allows continuous batch processing.

### 4.2 SIMD Vectorization
* **ARM NEON Intrinsics**: Uses 4 parallel 128-bit vector registers (`vld1q_u8`, `vpaddlq_u8`, `vpadalq_u8`, `vaddlvq_u16`).
* **Zig First-Class SIMD**: Implements `@Vector(16, u8)` and `@reduce(.Add, ...)`.
* Vectorization reduces checksum calculation from 31.78 ns down to 1.61 - 1.85 ns per packet.

### 4.3 Safe Rust Compile-Time Bounds (`&[u8; 64]`)
In safe Rust, indexing dynamic slices emits panic branches and scalar loops. Passing a fixed-size array reference:
```rust
let payload_ref: &[u8; 64] = slice[8..72].try_into().unwrap();
```
allows the LLVM LoopVectorizer to prove that the length is a multiple of the vector width at compile time, generating identical assembly to hand-written intrinsics while maintaining full memory safety.

### 4.4 OCaml 5 Zero-Allocation FFI
Using the `[@@noalloc]` annotation on C and Zig stubs bypasses the OCaml minor heap and garbage collector completely:
```ocaml
external fast_sum_64 : bytes -> int -> int = "caml_fast_sum_64" [@@noalloc]
```
This enables OCaml to reach 96.20 M pkt/s over sockets with sub-5 ns packet processing overhead.

### 4.5 Hardware P-Core Pinning & Cache Affinity
On asymmetric architectures (e.g., Apple Silicon big.LITTLE), threads can be scheduled onto low-frequency efficiency cores.
* `pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)` forces execution on Performance Cores at peak clock speed.
* Mach `THREAD_AFFINITY_POLICY` binds reader and writer threads to the same shared L2/L3 cache cluster, reducing tail latency ($p99$) to 15.3 µs.

---

## 5. Code Implementations

### C++23 (Auto-Vectorized + P-Core Pinning)
```cpp
inline uint32_t std_sum_64(const uint8_t* ptr) {
    uint32_t sum = 0;
    for (size_t i = 0; i < PAYLOAD_LEN; ++i) {
        sum += ptr[i];
    }
    return sum;
}
```

### Rust (Safe LLVM-Aided Vectorization)
```rust
#[inline(always)]
pub fn std_sum_64(payload: &[u8; 64]) -> u32 {
    let mut sum: u32 = 0;
    for &b in payload {
        sum = sum.wrapping_add(b as u32);
    }
    sum
}
```

### Zig (Native SIMD)
```zig
pub inline fn fastSum64(ptr: [*]const u8) u32 {
    const V = @Vector(16, u8);
    const v0: V = ptr[0..16].*;
    const v1: V = ptr[16..32].*;
    const v2: V = ptr[32..48].*;
    const v3: V = ptr[48..64].*;
    const s_total: @Vector(16, u16) = (@as(@Vector(16, u16), v0) + @as(@Vector(16, u16), v1)) +
                                      (@as(@Vector(16, u16), v2) + @as(@Vector(16, u16), v3));
    return @reduce(.Add, s_total);
}
```

### OCaml 5 (Zero-Allocation FFI)
```ocaml
external fast_sum_64 : bytes -> int -> int = "caml_zig_fast_sum_64" [@@noalloc]
external pin_to_p_cores : int -> unit = "caml_zig_pin_to_p_cores"
```

---

## 6. Project Structure

```
.
├── src/
│   ├── cpp/            # C++23 Optimized (ARM NEON + P-core pinning)
│   ├── cpp_std/        # C++23 Standard (Auto-vectorized + P-core pinning)
│   ├── zig/            # Zig 0.16 Optimized (@Vector SIMD + P-core pinning)
│   ├── zig_std/        # Zig 0.16 Standard (Auto-vectorized + P-core pinning)
│   ├── rust/           # Rust Optimized (std::arch::aarch64 + P-core pinning)
│   ├── rust_std/       # Rust Standard (LLVM fixed-array + P-core pinning)
│   ├── ocaml/          # OCaml 5 + C FFI (NEON + noalloc + P-core pinning)
│   ├── ocaml_zig/      # OCaml 5 + Zig FFI (@Vector + noalloc + P-core pinning)
│   └── ocaml_std/      # OCaml 5 Standard (Pure OCaml Bytes + Unix)
├── scripts/
│   ├── run_benchmarks.sh     # Runs all Optimized SIMD implementations
│   └── run_benchmarks_std.sh # Runs all Standard implementations
└── README.md
```

---

## 7. Build and Run Instructions

### Prerequisites
* **Operating System**: macOS (Apple Silicon) or Linux (x86_64 / ARM64)
* **C++ Compiler**: `clang++` supporting `-std=c++23`
* **Rust**: `cargo` / `rustc` 1.75+
* **Zig**: `zig` 0.13.0+ (tested with 0.16.0-dev)
* **OCaml**: `ocamlopt` 5.0+

### Execution

```bash
# Run the Optimized Benchmark Suite (SIMD NEON / C & Zig FFI)
./scripts/run_benchmarks.sh

# Run the Standard Benchmark Suite (Compiler Auto-Vectorization)
./scripts/run_benchmarks_std.sh
```

---

## 8. License

MIT License. Authored by [Dmdv](https://github.com/Dmdv).
