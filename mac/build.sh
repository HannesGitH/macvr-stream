#!/bin/sh
set -e
cd "$(dirname "$0")"
mkdir -p build
swiftc -O -swift-version 5 streamer.swift -o build/streamer
swiftc -O -swift-version 5 -emit-library -module-name MacVR MacVRCore.swift -o build/libmacvr.dylib
swiftc -O -swift-version 5 fakequest.swift -o build/fakequest
echo "built mac/build/{streamer,libmacvr.dylib,fakequest}"
