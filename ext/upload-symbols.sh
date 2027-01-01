#!/usr/bin/env bash
# Upload the debug files of a Godot export template or of the crash GDExtension, so minidump
# frames resolve. wtctl detects ELF (.so, .debug), PDB and Mach-O (dylib, inside a .dSYM) itself.
#   ./upload-symbols.sh <release> <path>...
# Needs WT_API, WT_KEY (an API key that may upload artifacts) and WT_PROJECT in the environment.
# Upload the copy built WITH symbols, not the stripped one you ship.
set -euo pipefail
rel=${1:?release}
shift
exec wtctl debug-files upload "$@" --api "${WT_API:?}" --key "${WT_KEY:?}" --project "${WT_PROJECT:?}" --release "$rel"
