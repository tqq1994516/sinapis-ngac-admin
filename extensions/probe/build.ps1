#requires -Version 7
<#
.SYNOPSIS
    Build the probe extension end to end: wasm32-wasip2 component -> strip the
    component-level `init` export -> stage -> .surli archive + digest.

.DESCRIPTION
    The three failure modes this script exists to avoid:
      * cargo picking up a different rustc than the one that has the
        wasm32-wasip2 target installed  ->  `can't find crate for 'core'`;
      * a stale `target/` built by another toolchain  ->  E0514;
      * leaving the `init` export in place  ->  host refuses the component.

.PARAMETER WasmTools
    Path to the wasm-tools executable. Defaults to `wasm-tools` on PATH.

.EXAMPLE
    pwsh extensions/probe/build.ps1 -WasmTools C:\tools\wasm-tools.exe
#>
param(
    [string]$WasmTools = "wasm-tools"
)

$ErrorActionPreference = "Stop"
$here = $PSScriptRoot
$crate = Join-Path $here "Cargo.toml"

# The rustup-managed toolchain, not whatever rustc happens to be on PATH.
$rustc = (& rustup which rustc).Trim()
$env:RUSTC = $rustc
Write-Host "rustc: $rustc"

& rustup target add wasm32-wasip2 | Out-Null

# A `target/` produced by another toolchain poisons the build (E0514).
if (Test-Path (Join-Path $here "target")) {
    Remove-Item (Join-Path $here "target") -Recurse -Force
}
& rustup run stable cargo build --release --target wasm32-wasip2 --manifest-path $crate
if ($LASTEXITCODE -ne 0) { throw "cargo build failed" }

$artifact = Join-Path $here "target/wasm32-wasip2/release/ngac_ext_probe.wasm"
$wat = Join-Path $here "mod.wat"
$staged = Join-Path $here "mod_stripped.wasm"

& $WasmTools print $artifact -o $wat
if ($LASTEXITCODE -ne 0) { throw "wasm-tools print failed" }

python (Join-Path $here "strip_init.py") --wat $wat --wasm $staged --wasm-tools $WasmTools
if ($LASTEXITCODE -ne 0) { throw "strip_init.py failed" }

$stage = Join-Path $here "pkg/surrealism"
New-Item -ItemType Directory -Force -Path $stage | Out-Null
Copy-Item $staged (Join-Path $stage "mod.wasm") -Force
Copy-Item (Join-Path $here "package.toml") (Join-Path $stage "package.toml") -Force
Copy-Item (Join-Path $here "exports.toml") (Join-Path $stage "exports.toml") -Force

python (Join-Path $here "pack_surli.py")
