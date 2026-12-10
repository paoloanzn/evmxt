# AGENTS.md

## Code organization

- A file whose main job is one type is that type (`const Name = @This();`) and is named uppercase: `Ring.zig`.
- Any other file is a namespace and is named lowercase: `hex.zig`. Generic type functions too: `store.zig`.
- A namespace re-exports its sub-files' types, and its `test` block references each sub-file.

## Generic interfaces

- Pass a swappable dependency as a comptime type parameter: `Client(Transport)`.
- Only when there are two real implementations, or a test fake needs it.
- Export the concrete type next to the generic: `HttpClient = Client(Http)`.
- Document the parameter's required and optional declarations.
- Check them at comptime with a clear `@compileError`; detect optional ones with `@hasDecl`.
