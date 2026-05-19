#!/bin/bash
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
swiftc -O "$DIR/hidprobe.swift" \
  -framework Foundation \
  -framework IOKit \
  -o "$DIR/hidprobe"
echo "Built: $DIR/hidprobe"
