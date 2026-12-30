#requires -Version 5.1
# No hooks. Without a game identity only a neutral automation heartbeat is produced. NoMouseSync is retained for older launchers.
# Run in a dedicated powershell.exe -NoProfile -File ... -Run. -Stop signals that instance.
[CmdletBinding(DefaultParameterSetName='Test')]
param(
    [Parameter(ParameterSetName='Test')][switch]$SelfTest,
    [Parameter(Mandatory,ParameterSetName='Run')][switch]$Run,
    [Parameter(Mandatory,ParameterSetName='Stop')][switch]$Stop,
    [Parameter(ParameterSetName='Run')][switch]$NoMouseSync,
    [Parameter(ParameterSetName='Run')][int]$ReplacePid,
    [Parameter(ParameterSetName='Run')][int]$PlayerPid,
    [Parameter(ParameterSetName='Run')][long]$PlayerWindow,
    [Parameter(ParameterSetName='Run')][switch]$RelativeMouse,
    [string]$DataDir = (Join-Path $env:APPDATA 'UnrealVRMod\b1-Win64-Shipping\data')
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$pidPath = Join-Path $DataDir 'BuddhaInputGuard.pid'
function Stop-Heartbeat([int]$ExpectedPid) {
    # Share both write and delete with the owner's DeleteOnClose handle.
    $stream = [IO.FileStream]::new($pidPath,[IO.FileMode]::Open,[IO.FileAccess]::Read,
        ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    try {
        $reader = [IO.StreamReader]::new($stream)
        try { $guardPid = [int]$reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $stream.Dispose() }
    if ($ExpectedPid -and $ExpectedPid -ne $guardPid) { throw 'Heartbeat owner changed' }
    $event = [Threading.EventWaitHandle]::OpenExisting("Local\BuddhaInputGuard.Stop.$guardPid")
    try { [void]$event.Set() } finally { $event.Dispose() }
}
if ($Stop) { Stop-Heartbeat 0; return }
function New-Heartbeat([long]$Sequence,[long]$Timestamp,[long]$Epoch,[int]$Focus=1,[int]$Mask=0,[long]$Delta=0) {
    # Lua reads Unix seconds, an epoch stable across this run, then
    # focus, enabled, dx, dy, keysMask and the duplicate sequence.
    $line = "$Sequence $Timestamp $Epoch $Focus 1 $Delta 0 $Mask $Sequence`n"
    if ($line.Length -gt 128) { throw 'Heartbeat overflow' }
    return ,([Text.Encoding]::ASCII.GetBytes($line.PadRight(128)))
}
if (!$Run) {
    $sample = New-Heartbeat 42 1700000000 100
    if ($sample.Length -ne 128 -or [Text.Encoding]::ASCII.GetString($sample) -cne "42 1700000000 100 1 1 0 0 0 42`n".PadRight(128)) {
        throw 'Invalid heartbeat'
    }
    'PASS 128-byte heartbeat with 9 fields'
    return
}
# Keep the existing mutex for the live profile, including older running writers.
# A separate data directory can run an isolated test without touching that profile.
$name = 'Local\BuddhaInputGuard'
$live = Join-Path $env:APPDATA 'UnrealVRMod\b1-Win64-Shipping\data'
if ([IO.Path]::GetFullPath($pidPath) -ne [IO.Path]::GetFullPath((Join-Path $live 'BuddhaInputGuard.pid'))) {
    $name += '.' + [IO.Path]::GetFullPath($pidPath).ToUpperInvariant().Replace('\','_')
}
if ($PlayerPid) {
    $player = Get-Process -Id $PlayerPid
    if ($player.ProcessName -ne 'b1-Win64-Shipping' -or !$PlayerWindow -or
        $player.MainWindowHandle.ToInt64() -ne $PlayerWindow) { throw 'Wrong game identity' }
    Add-Type -ReferencedAssemblies System.Windows.Forms,System -Path (Join-Path $PSScriptRoot 'FlightKeys.cs')
    $keys = [FlightKeys]::new($PlayerPid,[IntPtr]$PlayerWindow)
}
$mutex = [Threading.Mutex]::new($false,$name)
try {
    try { $owned = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owned = $true }
    if (!$owned -and $ReplacePid) {
        Stop-Heartbeat $ReplacePid
        try { $owned = $mutex.WaitOne(5000) } catch [Threading.AbandonedMutexException] { $owned = $true }
        if (!$owned) { throw 'Existing writer did not release its lock' }
    }
    if (!$owned) { Write-Verbose 'Heartbeat already running'; return }
    try {
        $stopEvent = [Threading.EventWaitHandle]::new($false,[Threading.EventResetMode]::ManualReset,"Local\BuddhaInputGuard.Stop.$PID")
        $version = [Threading.EventWaitHandle]::new($false,[Threading.EventResetMode]::ManualReset,"Local\BuddhaInputGuard.Heartbeat.$PID")
        try {
            $pidFile = [IO.FileStream]::new($pidPath,[IO.FileMode]::Create,[IO.FileAccess]::Write,
                ([IO.FileShare]::Read -bor [IO.FileShare]::Delete),1,[IO.FileOptions]::DeleteOnClose)
            try {
                $bytes = [Text.Encoding]::ASCII.GetBytes([string]$PID)
                $pidFile.Write($bytes,0,$bytes.Length)
                $pidFile.Flush()
                $state = [IO.FileStream]::new((Join-Path $DataDir 'fp_guard_state.txt'),
                    [IO.FileMode]::Create,[IO.FileAccess]::Write,[IO.FileShare]::ReadWrite,1)
                try {
                    $epoch = [datetime]::UtcNow.Ticks
                    [long]$serial = 0
                    do {
                        $serial++
                        $stamp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                        if ($PlayerPid) {
                            if ($player.HasExited) { break }
                            $keys.Sample()
                            if ($keys.Changed) { $epoch++ }
                            $snapshot = New-Heartbeat $serial $stamp $epoch $keys.Focus $keys.Mask $keys.X
                        } else { $snapshot = New-Heartbeat $serial $stamp $epoch }
                        $state.Position = 0
                        $state.Write($snapshot,0,$snapshot.Length)
                        $state.Flush()
                    } while (!$stopEvent.WaitOne(8))
                } finally { $state.Dispose() }
            } finally { $pidFile.Dispose() }
        } finally { $version.Dispose(); $stopEvent.Dispose() }
    } finally { $mutex.ReleaseMutex() }
} finally { $mutex.Dispose() }
