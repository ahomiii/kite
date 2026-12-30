#!/bin/bash
# Checks with the ObjC runtime that the WebKit SPI Kite uses still exists in the
# installed WebKit (private headers are not in the SDK). Run after OS updates.
source "$(dirname "$0")/bench/common.sh"
clang -fobjc-arc -framework WebKit -framework Foundation "$ROOT/scripts/bench/webkit-spi.m" -o "$SCRATCH/webkit-spi"
"$SCRATCH/webkit-spi"
