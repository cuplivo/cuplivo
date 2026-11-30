# Lua plugin kernel

`assets/plugins/lua.wasm` is Lua 5.4.7 plus `c/bridge.c`, compiled for
`wasm32-wasi`. It is a **generated binary**: never edit it by hand, and never
commit a change to it without the recipe below.

## What it is

| Piece | Where |
| --- | --- |
| Lua 5.4.7 sources (vendored, no network) | `src/` |
| The bridge: host-call import, alloc/free, dispatch, JSON in/out | `c/bridge.c` |
| The prelude embedded into the binary (JSON encoder/decoder, `cuplivo.*`, the GenUI serializer) | `lua/bootstrap.lua`, embedded by `gen_embed.py` into `c/bootstrap_lua.h` |
| Build script | `build.ps1` |

## Reproducing it

Requires wasi-sdk 25.0 (the build is reproducible: the same sources produce the
same hash):

```powershell
pwsh tool/lua-plugin-runtime/build.ps1 -WasiSdk '<path to wasi-sdk-25.0-x86_64-windows>'
```

The script regenerates `c/bootstrap_lua.h` from `lua/bootstrap.lua`, compiles,
and prints the sha256 of the output. A build that does not print the hash below
is not the binary this app was tested against.

## The shipped binary

```
sha256  3347ddda381de79dfb461c1ef2a68fac166fa2597a1f06013e34a547045583cf
bytes   588880
```

`test/core/services/plugins/plugin_kernel_test.dart` asserts both, so a rebuilt
kernel cannot land without someone looking at this file.

## Limits worth knowing

- **Host-call reply buffer is 64 KiB** (`c/bridge.c`, `g_host_resp`). A plugin
  `store.get` larger than that returns `code -2`; `PluginDataStore` therefore
  caps a value at 60 KiB. Raising the buffer means rebuilding this binary.
- **Guest memory has no declared maximum** (18 pages minimum, no max). Nothing
  in the app bounds it today; the dispatch timeout is the only stop.
- The module imports eight WASI functions. The host stubs them with `0`, which
  is honest for `proc_exit` and wrong for `clock_time_get` — `math.randomseed`
  reaches it.
