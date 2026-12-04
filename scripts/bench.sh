#!/bin/sh
# Renderer micro-benchmark and correctness check (no WindowServer needed): ./scripts/bench.sh [W H]
set -e
cd "$(dirname "$0")/.."
mkdir -p .build/bench
clang -O3 -c Sources/CGVirtualDisplayPrivate/CGVirtualDisplayPrivate.m -I Sources/CGVirtualDisplayPrivate/include -o .build/bench/cgvd.o
swiftc -O -I Sources/CGVirtualDisplayPrivate/include .build/bench/cgvd.o scripts/bench.swift -o .build/bench/bench -framework Accelerate -framework CoreGraphics -framework Foundation
.build/bench/bench "$@"
