# AGENTS.md

## Code organization

- A file whose main job is one type is that type (`const Name = @This();`), named after it in uppercase.
- Any other file, including one exporting a generic type function, is a namespace named in lowercase.
- A namespace with sub-files is a folder whose namespace file is `main.zig` inside it.
- A namespace re-exports its sub-files' types, and its `test` block references each sub-file.

## Memory

- `Static`, `Scratch` and `gpa: std.mem.Allocator` are the only allowed allocators. Any other allocator is forbidden; CI enforces it.
- A function's parameters declare the memory it may allocate: none means stack only.
- Only startup code receives a `gpa`. Operations receive `Scratch` only.

## Generic interfaces

- Inject a swappable dependency as a comptime type parameter: `fn Name(comptime T: type) type`.
- Only when there are two real implementations, or a test needs a fake.
- Export the concrete instance next to the generic.
- Document T's required and optional declarations.
- Check required declarations at comptime with `@hasDecl` and their exact type, failing with `@compileError`.
- Detect optional capabilities with `@hasDecl` and give each a default.
