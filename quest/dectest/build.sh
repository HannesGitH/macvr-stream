#!/bin/sh
# builds the decoder latency test for the Quest (arm64, Android 10+)
set -e
cd "$(dirname "$0")"
NDK=${ANDROID_NDK:-$HOME/Library/Android/sdk/ndk/28.2.13676358}
"$NDK/toolchains/llvm/prebuilt/darwin-x86_64/bin/aarch64-linux-android29-clang++" -O2 -std=c++17 -static-libstdc++ dectest.cpp -o dectest -lmediandk -landroid -llog
echo built quest/dectest/dectest
