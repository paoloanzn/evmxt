# AGENTS.md

## Code organization

Zig files are either a struct or a namespace, and the file name says which.

- **Uppercase file = one struct.** When a file's main job is one type, the
  file *is* that type: its fields sit at the top level and it names itself
  with `const Name = @This();`. The file name is the type name
  (`datastruct/Ring.zig`, `rpc/Http.zig`, `crypto/Secp256k1.zig`).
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

## Generic interfaces and dependency injection

A dependency that can be swapped is a type parameter, as in ghostty's
`Renderer(GraphicsAPI)`: `rpc.Client(Transport)` runs on `rpc.Http` in the
kernel and on a fake in tests. Calls stay direct, with no vtable.

- **Only for a real need.** Make code generic when there are two real
  implementations, or a fake that tests something the real one can't.
  Otherwise use the concrete type, and change it later when the need comes.
- **Name the concrete type.** Next to the generic, export what the kernel
  runs with (`rpc.HttpClient = Client(Http)`), so callers don't repeat the
  parameter.
- **Write the contract down.** The generic's doc comment lists each
  declaration the type parameter must have, with its signature, and the
  optional ones.
- **Check it at comptime.** The generic calls a check that compares each
  declaration with `@hasDecl` and its exact function type, and fails with a
  `@compileError` that names the type and what it lacks
  (`checkTransport` in `rpc/client.zig`).
- **Optional capabilities use `@hasDecl`.** A missing optional declaration
  has a sensible default (no `configured` means always configured), and the
  check still verifies its type when it is there.
- **Test with a fake.** A small fake in the generic's own file tests its
  logic without the real dependency.
