# AGENTS.md

## Code organization

Zig files are either a struct or a namespace, and the file name says which.

- **Uppercase file = one struct.** When a file's main job is one type, the
  file *is* that type: its fields sit at the top level and it names itself
  with `const Name = @This();`. The file name is the type name
  (`datastruct/Ring.zig`, `rpc/Client.zig`, `crypto/Secp256k1.zig`).
  Helpers and tests that only serve the type live in the same file.
- **Lowercase file = namespace.** A file that groups functions, small types
  or other files is lowercase (`hex.zig`, `mem.zig`, `crypto.zig`). A
  namespace with sub-files has a folder of the same name next to it
  (`crypto.zig` and `crypto/`), or a `main.zig` inside the folder
  (`datastruct/main.zig`). It re-exports its types, so callers keep writing
  `crypto.Secp256k1` and `lua.Lua`, and its `test` block references each
  sub-file so their tests run.
- **Generic types stay lowercase.** A function that returns a type, such as
  `Channel(T)` or `Store(keys)`, cannot be a file-as-struct, so its file is
  lowercase (`datastruct/channel.zig`, `datastruct/store.zig`).
