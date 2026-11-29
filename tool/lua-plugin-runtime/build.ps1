# Build assets/plugins/lua.wasm (Lua 5.4.7 + bridge.c).
#
# Requires wasi-sdk 25.0. Point WASI_SDK at its root:
#   $env:WASI_SDK = 'D:\Tools\wasi-sdk-25.0-x86_64-windows'
#
# The Lua sources are vendored under src/ (5.4.7), so the build needs no network.
# Output: assets/plugins/lua.wasm, and its sha256 is printed for the pubspec note.
param(
  [string]$WasiSdk = $env:WASI_SDK
)
$ErrorActionPreference = 'Stop'

$root = $PSScriptRoot
$repo = (Resolve-Path (Join-Path $root '..\..')).Path
$outWasm = Join-Path $repo 'assets\plugins\lua.wasm'

if (-not $WasiSdk) {
  throw 'set WASI_SDK to the wasi-sdk 25.0 root (the directory containing bin\clang.exe)'
}
$clang = Join-Path $WasiSdk 'bin\clang.exe'
$sysroot = Join-Path $WasiSdk 'share\wasi-sysroot'
$luaSrc = Join-Path $root 'src'
foreach ($p in @($clang, $sysroot, $luaSrc)) {
  if (-not (Test-Path $p)) { throw "missing: $p" }
}

& python (Join-Path $root 'gen_embed.py')
if ($LASTEXITCODE -ne 0) { throw "gen_embed failed: $LASTEXITCODE" }

$names = @(
  'lapi','lcode','lctype','ldebug','ldo','ldump','lfunc','lgc','llex','lmem',
  'lobject','lopcodes','lparser','lstate','lstring','ltable','ltm','lundump',
  'lvm','lzio','lauxlib','lbaselib','lcorolib','lmathlib','lstrlib','ltablib',
  'lutf8lib'
)
$sources = @($names | ForEach-Object { Join-Path $luaSrc "$_.c" })
$sources += (Join-Path $root 'c\bridge.c')

$clangArgs = @(
  '--target=wasm32-wasip1',
  "--sysroot=$sysroot",
  '-O2',
  '-DNDEBUG',
  '-mexec-model=reactor',
  '-ffunction-sections', '-fdata-sections',
  '-Dl_signalT=lu_byte',
  '-Dl_randomizePivot()=(~0u)',
  '-mllvm', '-wasm-enable-sjlj',
  '-I', $luaSrc,
  '-I', (Join-Path $root 'c'),
  '-Wl,--gc-sections',
  '-Wl,--export-memory',
  '-Wl,--export=cuplivo_alloc',
  '-Wl,--export=cuplivo_free',
  '-Wl,--export=cuplivo_dispatch',
  '-Wl,--export=cuplivo_reset',
  '-Wl,--export=cuplivo_resp_len',
  '-Wl,--export=cuplivo_version',
  '-Wl,-z,stack-size=1048576',
  '-nostartfiles',
  '-Wl,--no-entry',
  '-o', $outWasm
) + $sources + @('-lsetjmp')

Write-Host "clang: $($sources.Count) translation units -> $outWasm"
& $clang @clangArgs
if ($LASTEXITCODE -ne 0) { throw "clang failed with exit code $LASTEXITCODE" }

$f = Get-Item $outWasm
$hash = (Get-FileHash $outWasm -Algorithm SHA256).Hash.ToLower()
Write-Host ("built {0} ({1:N0} bytes)" -f $f.FullName, $f.Length)
Write-Host "sha256: $hash"
