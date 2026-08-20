#!/bin/bash
set -e

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CPP_DIR="$ROOT_DIR/src/cpp"
ZIG_DIR="$ROOT_DIR/src/zig"
RUST_DIR="$ROOT_DIR/src/rust"
OCAML_DIR="$ROOT_DIR/src/ocaml"
OCAML_ZIG_DIR="$ROOT_DIR/src/ocaml_zig"

echo "========================================================="
echo "  COMPILING OPTIMIZED BENCHMARK SUITE"
echo "  (C++23, Zig 0.16, Rust, OCaml+C, OCaml+Zig)"
echo "========================================================="

echo "[1/5] Compiling C++23 (Apple Clang -std=c++23 -O3 -march=native -flto=thin)..."
clang++ -std=c++23 -O3 -march=native -flto=thin "$CPP_DIR/main.cpp" -o "$CPP_DIR/bench_cpp"

echo "[2/5] Compiling Zig 0.16 (-O ReleaseFast)..."
zig build-exe -O ReleaseFast -lc "$ZIG_DIR/main.zig" -femit-bin="$ZIG_DIR/bench_zig"

echo "[3/5] Compiling Rust (cargo build --release with native target)..."
cargo build --release --manifest-path "$RUST_DIR/Cargo.toml"

echo "[4/5] Compiling OCaml 5 + C Stubs (ocamlopt -O3)..."
ocamlopt -O3 "$OCAML_DIR/c_stubs.c" "$OCAML_DIR/main.ml" -o "$OCAML_DIR/bench_ocaml"

echo "[5/5] Compiling OCaml 5 + Zig FFI (zig build-obj + ocamlopt -O3)..."
zig build-obj -O ReleaseFast -fPIC "$OCAML_ZIG_DIR/zig_stubs.zig" -femit-bin="$OCAML_ZIG_DIR/zig_stubs.o"
ocamlopt -O3 "$OCAML_ZIG_DIR/zig_stubs.o" "$OCAML_ZIG_DIR/main.ml" -o "$OCAML_ZIG_DIR/bench_ocaml_zig"

echo ""
echo "========================================================="
echo "  1. RUNNING C++23 OPTIMIZED BENCHMARK"
echo "========================================================="
"$CPP_DIR/bench_cpp"

echo ""
echo "========================================================="
echo "  2. RUNNING ZIG 0.16 OPTIMIZED BENCHMARK"
echo "========================================================="
"$ZIG_DIR/bench_zig"

echo ""
echo "========================================================="
echo "  3. RUNNING RUST OPTIMIZED BENCHMARK"
echo "========================================================="
"$RUST_DIR/target/release/bench_rust"

echo ""
echo "========================================================="
echo "  4. RUNNING OCAML 5 + C FFI BENCHMARK"
echo "========================================================="
"$OCAML_DIR/bench_ocaml"

echo ""
echo "========================================================="
echo "  5. RUNNING OCAML 5 + ZIG FFI BENCHMARK"
echo "========================================================="
"$OCAML_ZIG_DIR/bench_ocaml_zig"

echo ""
echo "========================================================="
echo "  ALL BENCHMARKS COMPLETE"
echo "========================================================="
