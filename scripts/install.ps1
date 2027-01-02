# Installs cin.exe for the current user, and updates it when run again:
#   irm https://raw.githubusercontent.com/mintychochip/sairen/main/scripts/install.ps1 | iex
# $env:SAIREN_VERSION picks a release such as v0.1.0; $env:SAIREN_INSTALL_DIR picks the folder.
& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    if (-not [Environment]::Is64BitOperatingSystem) { throw 'cinnamon: needs 64-bit Windows' }
    $programs = Join-Path $env:LOCALAPPDATA 'Programs'
    # v1.0.0 installed in Programs\sairen; update it there, so PATH never has two.
    $bin = if ($env:SAIREN_INSTALL_DIR) { $env:SAIREN_INSTALL_DIR } elseif (Test-Path "$programs\sairen\cin.exe") { "$programs\sairen" } else { "$programs\cinnamon" }
    $tag = $env:SAIREN_VERSION
    if ($tag -and $tag -notmatch '^v[0-9][a-zA-Z0-9._-]*$') { throw 'cinnamon: SAIREN_VERSION must look like v0.1.0' }
    $base = 'https://github.com/mintychochip/sairen/releases'
    $url = if ($tag) { "$base/download/$tag" } else { "$base/latest/download" }
    # The machine's own value: an emulated x64 PowerShell on ARM calls itself AMD64.
    $arm = [Environment]::GetEnvironmentVariable('PROCESSOR_ARCHITECTURE', 'Machine') -eq 'ARM64'
    $tmp = Join-Path ([IO.Path]::GetTempPath()) "sairen-install-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory $tmp | Out-Null
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -UseBasicParsing "$url/SHA256SUMS" -OutFile "$tmp\SHA256SUMS"
        $sums = Get-Content "$tmp\SHA256SUMS"
        # v1.0.0 was called Sairen, and had no ARM64 build.
        $names = @(if ($arm) { 'cinnamon-windows-arm64.zip' }) + 'cinnamon-windows-x64.zip', 'sairen-windows-x64.zip'
        $line = $null
        foreach ($archive in $names) {
            $line = $sums | Where-Object { ($_ -split '\s+\*?', 2)[1] -eq $archive }
            if ($line) { break }
        }
        if (-not $line) { throw 'cinnamon: this release has no Windows build' }
        if ($arm -and $archive -notlike '*arm64*') { Write-Host 'This release has no ARM64 build, so this is the x64 one, which Windows 11 emulates.' }
        Invoke-WebRequest -UseBasicParsing "$url/$archive" -OutFile "$tmp\$archive"
        if ((Get-FileHash "$tmp\$archive" -Algorithm SHA256).Hash -ne ($line -split '\s+')[0]) { throw "cinnamon: checksum mismatch for $archive" }
        Expand-Archive "$tmp\$archive" "$tmp\files"
        & "$tmp\files\cin.exe" --version
        if ($LASTEXITCODE -ne 0) { throw 'cinnamon: the downloaded cin.exe does not run' }
        New-Item -ItemType Directory -Force $bin | Out-Null
        # A running program can be renamed but not replaced.
        Remove-Item "$bin\cin.exe.old" -ErrorAction SilentlyContinue
        if (Test-Path "$bin\cin.exe") { Rename-Item "$bin\cin.exe" "cin.exe.old" -Force }
        Get-ChildItem -File "$tmp\files" | Copy-Item -Destination $bin -Force
        Remove-Item "$bin\cin.exe.old" -ErrorAction SilentlyContinue
    } finally {
        Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
    }
    $path = [Environment]::GetEnvironmentVariable('Path', 'User')
    if (($path -split ';') -notcontains $bin) {
        [Environment]::SetEnvironmentVariable('Path', (@($path, $bin) | Where-Object { $_ }) -join ';', 'User')
        Write-Host "Added $bin to your PATH; open a new terminal to use cin."
    }
    Write-Host "Installed in $bin"
    if (-not $env:SAIREN_BASH -and -not (Test-Path "$env:ProgramFiles\Git\bin\bash.exe") -and -not (Get-Command git.exe -ErrorAction SilentlyContinue)) {
        Write-Host 'Commands run in Bash: install Git for Windows from https://gitforwindows.org'
    }
}
