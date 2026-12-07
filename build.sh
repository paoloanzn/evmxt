#!/bin/sh
set -eu
cd "$(dirname "$0")"
export CMAKE_TOOLCHAIN_FILE="${VCPKG_ROOT:-$HOME/.vcpkg}/scripts/buildsystems/vcpkg.cmake"

cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build --parallel
cmake -S . -B build/c-bindings -DCMAKE_BUILD_TYPE=Release \
    -DEVMXT_BUILD_C_BINDINGS_ONLY=ON -DVCPKG_INSTALLED_DIR="$PWD/build/vcpkg_installed"
cmake --build build/c-bindings --parallel
