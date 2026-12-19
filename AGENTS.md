# Project Blitzdenk

A coding harness written in Zig with vendored Lua, no dependencies.

Zig version: 0.17.0

## Commands

- `zig build` compile the binary
- `zig build gen` generate the lua meta file `src/meta.lua`
- `make test` run the blitzdenk suite
- `make check` verify formatting, generated meta, and tests

## Platform

Linux and macOS. Asset OS strings are `linux` and `macos`; derive them from the
target triple, not from `uname -s` (`darwin`). Browser open uses `open` on macOS
and `xdg-open` elsewhere. Clipboard images use `wl-paste` or `xclip` on Linux
and `osascript` on macOS. XDG variables are unset on macOS; `stateDir` and
`cacheDir` fall back under `$HOME`. Cross-compile check:
`zig build -Dtarget=aarch64-macos -Doptimize=ReleaseSmall`.

## Sub-agent flow

- Reserve, spawn, state: `src/agent_registry.zig`, `src/commands.zig`
- Tools and `<available_agents>` catalogue: `src/tools/subagents.zig`
- Run loop: `src/agent.zig`, `src/agent_run.zig`
- Result injection into the parent: `App.finishBackgroundAgent` in `src/app.zig`
- Lua surface: `src/lua.zig`, `src/blitz_default.lua`
- Tui render: `src/view/` (render-only state is `view.State` at `app.view`); input handling still in `src/app.zig`
- Folds: every collapsible (tool result, diff, tool run, handoff) goes through `src/view/folds.zig` (key, open and scroll state, body, click and wheel hits); calls of all tools render through `appendCall` in `src/view/tools.zig`
- Prompts: approvals, asks and `cmd.select` share `src/ask_session.zig` (`App.promptSession`, `App.applyPromptOutcome`, mouse targets in `Hits`)
- Lua UI: retained scene tree, layout, draw and hit testing in `src/view/scene.zig` (`app.scene`); `blitz.ui` bindings in `src/lua_ui.zig`; timeline, composer and Lua error strip are native nodes drawn by `NativeHost` in `src/view/root.zig`

## Tool execution and output

- Install, trampoline, nested runs: `src/tools/context.zig`
- Caps, spills, display limits: `src/tools/display.zig`
- SDK result copy: `blitz-sdk/src/generate.zig` (`executeOne`, `freeToolResults`)
- Lua tool VM: `src/lua.zig` (`luaToolTrampoline`, `interpretReturns`, `luaCtxCall`, `luaCtxBatch`)
- MCP tool bridge: `src/mcp.zig` (`toolTrampoline`, `flattenContent`)

## The skill file: blitzdenk-lua.md

- Keep up to date with changes.
- Short concise prose.
- Scope is Lua and Lua only! Zig internals are irrelevant.
- Don't include facts easily covered by meta.lua
