#!/bin/bash
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/../.." && pwd)"
clang++ -std=c++17 -O2 -Wall -Wextra -Wno-unused-parameter \
    -I"$ROOT/daemon" \
    "$ROOT/daemon/TritonDecoder.cpp" \
    "$DIR/decodertest.cpp" \
    -o "$DIR/decodertest"
echo "Built: $DIR/decodertest"
