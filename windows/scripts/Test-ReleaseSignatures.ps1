param(
    [Parameter(Mandatory = $true)] [string] $PublishDirectory,
    [Parameter(Mandatory = $true)] [string] $ReleaseDirectory,
    [string] $Version = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../VERSION') -Raw).Trim()
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Assert-ValidSignature([string] $Path) {
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    if ($signature.Status -ne 'Valid') {
        throw "Invalid Authenticode signature for ${Path}: $($signature.Status)"
    }
    return $signature
}

function Assert-CompanySignature([string] $Path) {
    $signature = Assert-ValidSignature $Path
    if ($signature.SignerCertificate.Subject -notmatch '(^|,\s*)CN=Fands Software LLC(,|$)') {
        throw "Unexpected publisher for ${Path}: $($signature.SignerCertificate.Subject)"
    }
    if ($null -eq $signature.TimeStamperCertificate) {
        throw "Missing Authenticode timestamp for ${Path}"
    }
    Write-Host "Verified ${Path}: $($signature.SignerCertificate.Subject), timestamp present"
}

function Assert-AllBinariesSigned([string] $RootDirectory, [string] $Label) {
    $binaries = @(Get-ChildItem -LiteralPath $RootDirectory -Recurse -File | Where-Object {
        $_.Extension -in '.exe', '.dll'
    })
    if ($binaries.Count -eq 0) {
        throw "No executables or DLLs found in ${Label} (${RootDirectory})."
    }
    $invalid = @()
    foreach ($binary in $binaries) {
        $signature = Get-AuthenticodeSignature -LiteralPath $binary.FullName
        if ($signature.Status -ne 'Valid') {
            $relative = [IO.Path]::GetRelativePath($RootDirectory, $binary.FullName)
            $invalid += "${relative} ($($signature.Status))"
        }
    }
    if ($invalid.Count -gt 0) {
        throw "Unsigned or invalid binaries in ${Label}: $($invalid -join ', ')"
    }
    Write-Host "Verified all $($binaries.Count) executables/DLLs have valid Authenticode signatures in ${Label}"
}

function Assert-RuntimeDirectorySigned([string] $RuntimeDirectory, [string[]] $RequiredNames) {
    if (-not (Test-Path -LiteralPath $RuntimeDirectory)) {
        throw "Missing native runtime directory: $RuntimeDirectory"
    }
    $binaries = @(Get-ChildItem -LiteralPath $RuntimeDirectory -Recurse -File | Where-Object {
        $_.Extension -in '.exe', '.dll'
    })
    foreach ($name in $RequiredNames) {
        if (@($binaries | Where-Object { $_.Name -eq $name }).Count -eq 0) {
            throw "Missing required native runtime binary '${name}' in ${RuntimeDirectory}"
        }
    }
    if (@($binaries | Where-Object { $_.Name -like 'ggml-cpu-*.dll' }).Count -eq 0) {
        throw "Missing ggml-cpu-*.dll modules in ${RuntimeDirectory}"
    }
    foreach ($binary in $binaries) {
        Assert-CompanySignature $binary.FullName
    }
}

$payloadPaths = @('Amanu.exe', 'Amanu.dll', 'Amanu.Core.dll')
foreach ($relativePath in $payloadPaths) {
    Assert-CompanySignature (Join-Path $PublishDirectory $relativePath)
}
Assert-RuntimeDirectorySigned (Join-Path $PublishDirectory 'local-runtime') @('transcribe-cli.exe', 'transcribe.dll', 'ggml.dll', 'ggml-base.dll')
Assert-RuntimeDirectorySigned (Join-Path $PublishDirectory 'local-runtime-gpu') @('transcribe-cli.exe', 'transcribe.dll', 'ggml.dll', 'ggml-base.dll', 'ggml-vulkan.dll')
Assert-RuntimeDirectorySigned (Join-Path $PublishDirectory 'live-runtime') @('transcribe.dll', 'ggml.dll', 'ggml-base.dll')
Assert-AllBinariesSigned $PublishDirectory 'publish directory'
Assert-CompanySignature (Join-Path $ReleaseDirectory "Amanu-$Version-Setup.exe")

$packages = @(Get-ChildItem -LiteralPath $ReleaseDirectory -File | Where-Object {
    $_.Name -like '*-full.nupkg' -or $_.Name -like '*-Portable.zip'
})
if ($packages.Count -ne 2) {
    throw "Expected one full update package and one portable ZIP; found $($packages.Count)"
}

foreach ($package in $packages) {
    $extractPath = Join-Path $env:RUNNER_TEMP "amanu-signature-check-$($package.Name)"
    if (Test-Path -LiteralPath $extractPath) {
        Remove-Item -LiteralPath $extractPath -Recurse -Force
    }
    [IO.Compression.ZipFile]::ExtractToDirectory($package.FullName, $extractPath)
    $requiredNames = @('Amanu.exe', 'Amanu.dll', 'Amanu.Core.dll', 'transcribe-cli.exe', 'transcribe.dll', 'ggml.dll', 'ggml-base.dll', 'ggml-vulkan.dll')
    if ($package.Extension -eq '.nupkg') {
        $requiredNames += @('Squirrel.exe', 'Amanu_ExecutionStub.exe')
    } else {
        $requiredNames += 'Update.exe'
    }
    $files = @(Get-ChildItem -LiteralPath $extractPath -Recurse -File | Where-Object {
        $_.Name -in $requiredNames
    })
    foreach ($name in $requiredNames) {
        if (@($files | Where-Object { $_.Name -eq $name }).Count -eq 0) {
            throw "Missing ${name} in $($package.Name)"
        }
    }
    foreach ($file in $files) {
        Assert-CompanySignature $file.FullName
    }
    Assert-AllBinariesSigned $extractPath $package.Name
}
