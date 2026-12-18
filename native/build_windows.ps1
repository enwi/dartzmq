# Builds the bundled libzmq.dll including libsodium and the C runtime.
#
# Usage: native/build_windows.ps1 [build directory]
#
# Requires Visual Studio with C++ support and CMake.
param([string]$Build = (Join-Path ([IO.Path]::GetTempPath()) 'dartzmq-build'))
$ErrorActionPreference = 'Stop'

$root = Split-Path $PSScriptRoot
$versions = @{}
Get-Content "$PSScriptRoot/versions.env" | Where-Object { $_ -match '^(\w+)=(.*)$' } |
  ForEach-Object { $versions[$Matches[1]] = $Matches[2].Trim() }
$zmq = $versions.ZMQ_VERSION
$sodium = $versions.SODIUM_VERSION

function Get-Source($url, $hash, $file) {
  if (-not (Test-Path $file)) { Invoke-WebRequest $url -OutFile $file }
  if ((Get-FileHash $file -Algorithm SHA256).Hash -ne $hash) { throw "Wrong checksum: $file" }
}

function Invoke-Checked($command) {
  & $command @args
  if ($LASTEXITCODE -ne 0) { throw "$command failed with exit code $LASTEXITCODE" }
}

New-Item -ItemType Directory -Force $Build | Out-Null
Get-Source "https://github.com/zeromq/libzmq/releases/download/v$zmq/zeromq-$zmq.tar.gz" `
  $versions.ZMQ_SHA256 "$Build/zeromq.tar.gz"
Get-Source "https://github.com/jedisct1/libsodium/releases/download/$sodium-RELEASE/libsodium-$sodium-msvc.zip" `
  $versions.SODIUM_MSVC_SHA256 "$Build/libsodium.zip"
Invoke-Checked cmake -E chdir $Build cmake -E tar xzf zeromq.tar.gz
Invoke-Checked cmake -E chdir $Build cmake -E tar xf libsodium.zip

# Static library built with the newest toolset
$library = Get-ChildItem "$Build/libsodium/x64/Release" -Recurse -Filter libsodium.lib |
  Where-Object { $_.Directory.Name -eq 'static' } | Sort-Object FullName | Select-Object -Last 1
if (-not $library) { throw 'libsodium.lib not found' }
Write-Host "Using $($library.FullName)"

Invoke-Checked cmake -S "$Build/zeromq-$zmq" -B "$Build/out" -A x64 `
  -DCMAKE_POLICY_VERSION_MINIMUM="3.5" -DCMAKE_POLICY_DEFAULT_CMP0091=NEW `
  -DCMAKE_MSVC_RUNTIME_LIBRARY=MultiThreaded `
  -DBUILD_SHARED=ON -DBUILD_STATIC=OFF -DBUILD_TESTS=OFF -DWITH_PERF_TOOL=OFF `
  -DWITH_DOCS=OFF -DENABLE_CPACK=OFF -DENABLE_DRAFTS=ON -DENABLE_CURVE=ON `
  -DWITH_LIBSODIUM=ON -DWITH_LIBSODIUM_STATIC=ON `
  "-DSODIUM_INCLUDE_DIRS=$("$Build/libsodium/include" -replace '\\', '/')" `
  "-DSODIUM_LIBRARIES=$($library.FullName -replace '\\', '/')"
Invoke-Checked cmake --build "$Build/out" --config Release --target libzmq --parallel

$dll = Get-ChildItem "$Build/out/bin/Release" -Filter 'libzmq*.dll' | Select-Object -First 1
if (-not $dll) { throw 'libzmq.dll was not built' }
# The name is used by the plugin and does not depend on the actual toolset
Copy-Item $dll.FullName "$root/native/win_x64/libzmq-v142-mt-4_3_5.dll" -Force
Write-Host "Copied $($dll.Name)"
