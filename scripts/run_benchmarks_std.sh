#!/bin/bash
set -e

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CPP_STD_DIR="$ROOT_DIR/src/cpp_std"
ZIG_STD_DIR="$ROOT_DIR/src/zig_std"
RUST_STD_DIR="$ROOT_DIR/src/rust_std"
OCAML_STD_DIR="$ROOT_DIR/src/ocaml_std"

echo "========================================================="
echo "  COMPILING STANDARD BENCHMARK SUITE (NO INTRINSICS)"
echo "  Relying purely on Compiler Auto-Vectorization & Release Flags"
echo "========================================================="

echo "[1/4] Compiling C++23 (clang++ -std=c++23 -O3 -march=native)..."
clang++ -std=c++23 -O3 -march=native "$CPP_STD_DIR/main.cpp" -o "$CPP_STD_DIR/bench_cpp_std"

echo "[2/4] Compiling Zig 0.16 (zig build-exe -O ReleaseFast)..."
zig build-exe -O ReleaseFast -lc "$ZIG_STD_DIR/main.zig" -femit-bin="$ZIG_STD_DIR/bench_zig_std"

echo "[3/4] Compiling Rust (cargo build --release with -C target-cpu=native)..."
cargo build --release --manifest-path "$RUST_STD_DIR/Cargo.toml"

echo "[4/4] Compiling OCaml 5 Standard (ocamlopt -O3 unix.cmxa)..."
ocamlopt -O3 -I +unix unix.cmxa "$OCAML_STD_DIR/main.ml" -o "$OCAML_STD_DIR/bench_ocaml_std"

echo ""
echo "========================================================="
echo "  1. RUNNING C++23 (STANDARD / AUTO-VECTORIZED)"
echo "========================================================="
"$CPP_STD_DIR/bench_cpp_std"

echo ""
echo "========================================================="
echo "  2. RUNNING ZIG 0.16 (STANDARD / AUTO-VECTORIZED)"
echo "========================================================="
"$ZIG_STD_DIR/bench_zig_std"

echo ""
echo "========================================================="
echo "  3. RUNNING RUST (STANDARD / AUTO-VECTORIZED)"
echo "========================================================="
"$RUST_STD_DIR/target/release/bench_rust_std"

echo ""
echo "========================================================="
echo "  4. RUNNING OCAML 5 (STANDARD PURE OCAML)"
echo "========================================================="
"$OCAML_STD_DIR/bench_ocaml_std"

echo ""
echo "========================================================="
echo "  STANDARD BENCHMARK SUITE COMPLETE"
echo "========================================================="
