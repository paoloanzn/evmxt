# AGENTS.md

## Design

- An abstraction must be stated in a few plain sentences that hold for every chain. If it cannot, it is the wrong abstraction.
- Do not add helpers that only wrap plain data. They hide what the code does and add no meaning.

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

## Chains

- The kernel is multichain. Nothing chain-neutral is named after a chain: tests, operations, configuration and docs are organized by capability.
- Each chain is a Machine in `kernel/<chain>/Machine.zig`. `main.zig` puts every chain in one `runtime.Set`.
- Lua sees one list of operations named `<chain>.<operation>`. The kernel runs each operation on its own chain's Machine; Lua never handles chains.
- `config.lua` gives each chain its own table in `global_config`, read into that Machine's `Config`.
- Lua code for one chain lives in `lua-lib/<chain>/`, matching `kernel/<chain>/`. Chain-neutral Lua stays in `lua-lib/`.

## Calls

- A call is the bytes a program reads: a fixed prefix, then its arguments in the chain's format.
- `Call.compile` fixes the prefix and the argument layout once, at program startup. A call then supplies only values.
- Where a call goes is not part of the call: it is the chain's target, given with the Op.
- The kernel encodes from compiled descriptors and never parses type strings per call. This is what makes calls fast; keep it for every chain.
- A new argument type needs a new kernel encoder, not a Lua-side extension.

## Plugins

- The core gives primitives: `Call.compile`, Ops and their targets. It knows nothing about any specific program or protocol.
- A plugin in `plugins/<protocol>/` holds what one protocol needs: its prefixes, argument types, targets and addresses.
- A plugin function builds its calls from plain data, so every byte and account sent is visible in the plugin file.
