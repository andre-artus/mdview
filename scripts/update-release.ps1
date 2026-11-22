# Builds mdview (ReleaseSmall) into zig-out\test and updates zig-out\release\bin\mdview.exe,
# even while that copy is running: Windows lets you rename a running exe, so the old one is
# moved aside (mdview.<time>.old) and the new one copied in. The next launch uses the new one.
# Old copies are deleted on a later run, once nothing is using them.
param([string]$Root = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference = 'Stop'
Push-Location $Root
try {
    zig build -Doptimize=ReleaseSmall --prefix zig-out/test
    if ($LASTEXITCODE -ne 0) { throw 'build failed' }

    $dst = Join-Path $Root 'zig-out\release\bin'
    New-Item -ItemType Directory -Force $dst | Out-Null
    Get-ChildItem $dst -Filter 'mdview.*.old' | Remove-Item -ErrorAction SilentlyContinue

    $exe = Join-Path $dst 'mdview.exe'
    if (Test-Path $exe) {
        Move-Item $exe (Join-Path $dst ('mdview.{0}.old' -f (Get-Date -Format 'yyyyMMddHHmmss')))
    }
    Copy-Item (Join-Path $Root 'zig-out\test\bin\mdview.exe') $exe
    "updated $exe"
}
finally {
    Pop-Location
}
