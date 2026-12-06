# Copyright 2026 Marcelo Cantos
# SPDX-License-Identifier: Apache-2.0

param([Parameter(Mandatory = $true)][string] $Executable)

$ErrorActionPreference = 'Stop'
$name = 'LoadmonCollectorSmoke' + [Guid]::NewGuid().ToString('N')
$guest = [Guid]::NewGuid().ToString()
$exe = Join-Path $env:TEMP "$name.exe"
Copy-Item -LiteralPath $Executable -Destination $exe
function Read-Frame {
    for ($attempt = 0; $attempt -lt 30; $attempt++) {
        $frame = & $exe --latest $guest
        if ($LASTEXITCODE -eq 0) { return ($frame | ConvertFrom-Json) }
        Start-Sleep -Milliseconds 100
    }
    throw 'No readable sample'
}
try {
    New-Service -Name $name -BinaryPathName ('"{0}" --service {1} 1' -f $exe, $guest) -StartupType Manual | Out-Null
    Start-Service $name
    $first = Read-Frame
    Start-Sleep -Milliseconds 1250
    $next = Read-Frame
    if ($next.version -ne 1 -or $next.guest_id -ne $guest -or $first.session_id -ne $next.session_id -or
        $next.sampled_at_unix_ms -le $first.sampled_at_unix_ms -or $next.processes.Count -lt 1) {
        throw 'Invalid sampled frames'
    }
    Stop-Service $name
    & $exe --latest $guest
    if ($LASTEXITCODE -ne 3) { throw 'Stopped service still published a frame' }
    Start-Service $name
    $restarted = Read-Frame
    if ($restarted.session_id -eq $first.session_id) { throw 'Session ID survived service restart' }
    $stdout = & $exe $guest 1 1 | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0 -or $stdout.guest_id -ne $guest) { throw 'Stdout mode failed' }
    @{processes=$next.processes.Count; sql_server=@($next.processes | Where-Object { $_.name -eq 'sqlservr' }).Count;
      service_restart_verified=$true; stopped_read_exit=3; stdout_mode_verified=$true} | ConvertTo-Json -Compress
} finally {
    if (Get-Service $name -ErrorAction SilentlyContinue) {
        Stop-Service $name -ErrorAction SilentlyContinue
        & sc.exe delete $name | Out-Null
    }
    Remove-Item $exe -ErrorAction SilentlyContinue
}
