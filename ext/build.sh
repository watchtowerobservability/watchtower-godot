#!/usr/bin/env bash
# Build the crash library for one target and copy it where watchtower.gdextension expects it.
#   ./build.sh x86_64-unknown-linux-gnu | x86_64-pc-windows-msvc | aarch64-linux-android
#   ./build.sh macos            (universal: arm64 + x86_64, needs lipo)
# Android needs the NDK on PATH as cargo-ndk (`cargo install cargo-ndk`).
set -euo pipefail
cd "$(dirname "$0")"
OUT=../addons/watchtower/bin
mkdir -p "$OUT" "$OUT/../dsym"
cp watchtower.gdextension ../addons/watchtower/
case "${1:?target}" in
macos)
	for t in aarch64-apple-darwin x86_64-apple-darwin; do cargo build --release --target "$t"; done
	lipo -create -output "$OUT/libwatchtower_godot_crash.macos.dylib" \
		target/aarch64-apple-darwin/release/libwatchtower_godot_crash.dylib \
		target/x86_64-apple-darwin/release/libwatchtower_godot_crash.dylib
	dsymutil "$OUT/libwatchtower_godot_crash.macos.dylib" -o "$OUT/../dsym/libwatchtower_godot_crash.macos.dSYM" 2>/dev/null || true ;;
aarch64-linux-android)
	cargo ndk -t arm64-v8a build --release
	cp target/aarch64-linux-android/release/libwatchtower_godot_crash.so "$OUT/libwatchtower_godot_crash.android.so" ;;
x86_64-pc-windows-msvc)
	cargo build --release --target "$1"
	cp target/$1/release/watchtower_godot_crash.dll "$OUT/"
	cp target/$1/release/watchtower_godot_crash.pdb "$OUT/../dsym/" 2>/dev/null || true ;;
*)
	cargo build --release --target "$1"
	cp target/$1/release/libwatchtower_godot_crash.so "$OUT/" ;;
esac
