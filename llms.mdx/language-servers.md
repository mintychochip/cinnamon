# Language servers (/language-servers)

<a id="language-servers" className="command-anchor" />

Sairen integrates with language servers for semantic diff highlighting, edit diagnostics, automatic quick fixes, and safe symbol renaming.

```bash
cin lsp                       # list installed servers
cin lsp install               # install missing servers
cin lsp install zig go        # install specific servers only
```

Sairen searches for `zls`, `rust-analyzer`, `gopls`, `typescript-language-server`, `basedpyright`, and `clangd` on your `PATH` first, then in its state directory.

Nothing is installed until you run `cin lsp install`. It invokes each server's toolchain (`zig`, `rustup`, `go`, `npm`, or `uv`), skipping any toolchain you don't have. `rust-analyzer` installs into your Rust toolchain; the rest install into Sairen's state directory. The `zls` build matches your Zig version.

## Rename a symbol [#rename-a-symbol]

With the relevant server installed, run `cin lsp rename` from the project root to rename a symbol and all its references. Line numbers and UTF-8 byte columns are both **1-based** (line 42, column 7 in this example):

```bash
cin lsp rename src/config.zig 42 7 newName
cin lsp rename --apply src/config.zig 42 7 newName
```

- The first command previews the edits; `--apply` requests them again and writes them.
- Only text edits to existing workspace files are supported—file creation, moves, and deletions are rejected.
- Applying a rename is not a multi-file transaction.
- Inside `execute`, use `m.rename` with the same arguments. It uses a separate server from highlighting and works in headless scripts too.

## Automatic language servers [#automatic-language-servers]

Automatic servers run only in unsandboxed interactive terminal sessions—not in ACP, `-p`, `--json`, `--serve`, or subagents. A server starts when a script first touches a matching file and stops when the session exits.

| Feature | Behavior |
| --- | --- |
| **Highlighting** | Colours lines added by `edit` or `write`, distinguishing parameters from locals and types from values. Removed lines and lines without a response use the built-in highlighter. |
| **Errors** | Reports [type errors and diagnostics caused by edits](./task-runtime.mdx#edit-warnings-and-diagnostics) back to the model. |
| **Fixes** | Automatically applies a server's preferred quick fix or organises imports in files edited by the tool. Accepts inline edits only, not server commands. |

A card waits up to `0.4s` for startup and `0.25s` for a response. After a miss, cards stop waiting for `3s`.

<Callout type="info">
Set `SAIREN_LSP=0` to disable automatic highlighting, fixes, and error reporting. Explicit renames still work.
</Callout>