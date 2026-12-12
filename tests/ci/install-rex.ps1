# Install just the native CLI from the release manifest, without the MSI or a service.
$ErrorActionPreference = 'Stop'
$channel = if ($env:REX_CHANNEL) { $env:REX_CHANNEL } else { 'stable' }
$release = Invoke-RestMethod "https://blob.superlogical.com/api/releases/rex/$channel"
$arch = switch ([System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture) {
    'X64' { 'amd64' }
    'Arm64' { 'arm64' }
    default { throw "Unsupported architecture: $_" }
}
$name = "rex-windows-$arch.zip"
$archive = @($release.artifacts | Where-Object {
    $_.os -eq 'windows' -and $_.arch -eq $arch -and $_.filename -eq $name
})
if ($archive.Count -ne 1) { throw "Expected one $name in $channel" }
Write-Host "Installing Rex $($release.version) ($channel) from $name"
$dir = Join-Path $env:RUNNER_TEMP "rex-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path $dir | Out-Null
$zip = Join-Path $dir $name
Invoke-WebRequest $archive[0].downloadUrl -OutFile $zip -MaximumRetryCount 3
if ((Get-FileHash -Algorithm SHA256 $zip).Hash -ne $archive[0].sha256) {
    throw "Checksum mismatch for $name"
}
Expand-Archive -LiteralPath $zip -DestinationPath $dir
$cli = @(Get-ChildItem -LiteralPath $dir -Recurse -File -Filter rex.exe)
if ($cli.Count -ne 1) { throw "Expected one rex.exe in $name" }
$cli[0].DirectoryName | Add-Content -LiteralPath $env:GITHUB_PATH -Encoding utf8
