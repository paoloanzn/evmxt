cmake_minimum_required(VERSION 3.10)

project(evmxt LANGUAGES C)

# The kernel is built by `zig build` (build.zig). CMake builds the Lua C bindings.
add_subdirectory(lua-lib/c-bindings)
