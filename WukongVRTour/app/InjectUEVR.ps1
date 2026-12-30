#requires -Version 5.1
param(
    [ValidateSet('OpenVR')]
    [string]$Runtime = 'OpenVR',
    [ValidateSet('b1-Win64-Shipping')]
    [string]$TargetProcess = 'b1-Win64-Shipping',
    [ValidateRange(1,90)][int]$WaitAfterInjectSec = 30,
    [switch]$Bootstrap,
    [switch]$WaitForRuntimeRecovery,
    [ValidateRange(1,2147483647)][int]$TargetPid,
    [long]$ExpectedStartUtcTicks,
    [string]$InjectorPath,
    [string]$RestrictedGate,
    [int]$ResumeInjectorPid,
    [long]$ResumeInjectorTicks,
    [long]$ResumeInjectorHwnd
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

function Resolve-GameProcess([int]$RequestedId) {
    if ($RequestedId) {
        $proc = Get-Process -Id $RequestedId -ErrorAction SilentlyContinue
        if (!$proc -or $proc.ProcessName -ne 'b1-Win64-Shipping') {
            throw "Missing or incorrect game process for PID $RequestedId."
        }
        return $proc
    }
    $games = @(Get-Process -Name 'b1-Win64-Shipping' -ErrorAction SilentlyContinue)
    if ($games.Count -ne 1) { throw "Found $($games.Count) game processes. Specify -TargetPid for a running instance." }
    return $games[0]
}
function Get-ItemLabel($Item) {
    $name = $item.Current.Name
    if (-not $name) {
        $txt = $item.FindFirst([System.Windows.Automation.TreeScope]::Descendants, (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Text)))
        if ($txt) { $name = $txt.Current.Name }
    }
    return $name
}
function Test-GameLabel([string]$Label,[int]$GameId) {
    $exe = '(?<![\w.-])b1-Win64-Shipping(?:\.exe)?(?![\w.-])'
    if ($GameId -le 0 -or $Label -match '[\r\n]' -or
        [regex]::Matches($Label,"(?i)$exe").Count -ne 1 -or
        [regex]::Matches($Label,'(?i)\.exe\b').Count -gt 1) { return $false }
    # Count fields independently of the executable so overlapping prefixes and
    # suffixes cannot hide conflicting IDs. Bare prefix must start the label.
    $number = '\(\s*(?<id>[0-9]+)\s*\)'
    $named = '(?<![\w.-])PID(?:\s*[:=]\s*|\s+)(?<id>[0-9]+)(?![\w.-])'
    $fields = [regex]::Matches($Label,"(?i)$number|$named")
    if ($fields.Count -ne 1 -or $fields[0].Groups['id'].Value -cne [string]$GameId) { return $false }
    return ($Label -match "^\s*$number\s*$exe" -or $Label -match "$exe\s*$number" -or
        $Label -match "^\s*\(?$named\)?\s*[-:]?\s*$exe" -or
        $Label -match "$exe\s*[-:]?\s*[\[(]?\s*$named")
}
function Assert-GameIdentity($Game,[long]$StartedTicks,[int]$RequestedId) {
    $current = Resolve-GameProcess $RequestedId
    if ($Game.HasExited -or $current.HasExited -or $current.Id -ne $Game.Id -or
        !$current.StartTime -or $current.StartTime.ToUniversalTime().Ticks -ne $StartedTicks) {
        throw 'Game identity changed or PID reused.'
    }
    return $current
}
function Resolve-InjectorPath([string]$Override) {
    $paths = @($env:UEVR_INJECTOR, (Join-Path $PSScriptRoot 'UEVR-nightly\UEVRInjector.exe'),
        (Join-Path $PSScriptRoot 'UEVR\UEVRInjector.exe'))
    if ($Override) { $paths = @($Override) }
    foreach ($path in $paths) {
        if ($path -and (Test-Path -LiteralPath $path -PathType Leaf)) {
            return (Get-Item -LiteralPath $path).FullName
        }
    }
    throw 'Missing UEVRInjector.exe. Set -InjectorPath or UEVR_INJECTOR.'
}
function Assert-RuntimeSelection($Radio,$Selection,[string]$Name) {
    if (!$Radio -or $Radio.Current.Name -ne $Name -or !$Selection -or $Selection.Current.IsSelected -ne $true) {
        throw "Runtime selection not confirmed: $Name"
    }
}
function Select-RequiredRuntime($Radio,[string]$Name,$Pattern) {
    if (!$Radio -or $Radio.Current.Name -ne $Name) { throw "Runtime missing: $Name" }
    $selection = $Radio.GetCurrentPattern($Pattern)
    if (!$selection) { throw "Runtime selector unavailable: $Name" }
    $selection.Select()
    Assert-RuntimeSelection $Radio $selection $Name
    return $selection
}
function Test-BackendLoaded($Game) {
    $modules = @($Game.Modules | Where-Object { $_.ModuleName })
    if (!$modules.Count) { throw 'Cannot verify process modules.' }
    if ($modules.ModuleName -contains 'openxr_loader.dll') { throw 'OpenXR loader found' }
    return ($modules.ModuleName -contains 'UEVRBackend.dll')
}
function Read-TourTelemetry {
    $path = Join-Path $env:APPDATA 'UnrealVRMod\b1-Win64-Shipping\data\WVT\uevr_fp_status.txt'
    $file = Get-Item -LiteralPath $path
    if (!$file.Length -or $file.Length -gt 16384) { throw 'Invalid telemetry length.' }
    $data = ConvertFrom-StringData -StringData ([IO.File]::ReadAllText($file.FullName))
    $data.writtenUtc = $file.LastWriteTimeUtc
    return $data
}
function Assert-TourTelemetry($Data,[datetime]$StartedUtc,[string]$Name,[long]$PreviousTick) {
    $now = [datetime]::UtcNow
    if (!$Data -or $Data.writtenUtc -isnot [datetime] -or $Data.writtenUtc -lt $StartedUtc -or
        $Data.writtenUtc -gt $now -or ($now-$Data.writtenUtc).TotalSeconds -gt 3 -or
        $Data.timestamp -notmatch '^[0-9]+$' -or
        [math]::Abs([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()-[long]$Data.timestamp) -gt 3 -or
        $Data.tick_count -notmatch '^[0-9]+$' -or [long]$Data.tick_count -le $PreviousTick) {
        throw 'Telemetry stale, stalled or predates target.'
    }
    if ($Data.runtime -ne $Name) { throw "Runtime mismatch or unknown: $($Data.runtime)" }
    $historicalErrorRecovered = $Data.errors -eq '0'
    if ($Data.errors -match '^[1-9]\d*$' -and $Data.health_state -eq 'recovered' -and
        $Data.last_error_tick -match '^\d+$' -and $Data.healthy_ticks -match '^\d+$' -and
        [long]$Data.tick_count - [long]$Data.last_error_tick -ge 30 -and [long]$Data.healthy_ticks -ge 30) {
        $historicalErrorRecovered = $true
    }
    if ($Data.version -notin '4.1','4.2','4.3' -or $Data.active -notin 'true','false' -or
        $Data.paused -ne 'false' -or $Data.health_state -eq 'degraded' -or !$historicalErrorRecovered -or !$Data.reason) {
        throw 'Tour camera telemetry incomplete, paused, current error, or not recovered.'
    }
    if ($Data.active -eq 'false') {
        # A live launcher may arm the helper after two advancing passive views.
        # STAGED is neither an applied camera nor an input-ready receipt.
        if ($Bootstrap -and $WaitForRuntimeRecovery -and $Name -eq 'OpenVR' -and
            $Data.reason -eq 'waiting_for_purefp' -and $Data.staged -eq 'true' -and
            $Data.player_input -eq 'true' -and $Data.relative_mouse -eq 'true' -and
            $Data.quest_75_72 -eq 'true' -and $Data.fly_enabled -eq 'true' -and
            $Data.tracking -eq 'true' -and $Data.flight_owner -eq 'false' -and
            $Data.moving -eq 'false' -and $Data.ready -eq 'false' -and $Data.keysMask -eq '-' -and
            $Data.control_synced -eq 'false' -and $Data.observed -match '^[1-9]\d*$') {
            return 'STAGED'
        }
        if ($Data.reason -ne 'disabled') { throw 'Tour inactive without explicit disable.' }
        return 'DISABLED'
    }
    # A suspended camera is a distinct backend receipt, never an active-input pass.
    if ($Data.reason -eq 'unfocused_or_guard_off' -and $Data.tracking -eq 'true' -and
        $Data.ready -eq 'false' -and $Data.moving -eq 'false' -and $Data.keysMask -eq '-' -and
        [long]$Data.applied -gt 0 -and [long]$Data.callbacks -gt 0) { return 'SUSPENDED' }
    if ($Data.tracking -ne 'true'  -or $Data.ready -ne 'true' -or $Data.control_synced -ne 'true' -or
        $Data.reason -notin 'applied','sliding','blocked_wall','blocked_vertical') {
        throw 'Tour not ready or control not synchronized.'
    }
    return 'ACTIVE'
}
function Get-TourVerification($Game,[long]$StartedTicks,[int]$RequestedId,[string]$Name,[bool]$Already) {
    $result = [ordered]@{pid=$Game.Id; process_started_utc_ticks=$StartedTicks; already_loaded=$Already
        requested_runtime=$Name; runtime=$null; backend=$false; tour='UNKNOWN'; verified=$false; reason=$null}
    try {
        $current = Assert-GameIdentity $Game $StartedTicks $RequestedId
        $result.backend = Test-BackendLoaded $current
        if (!$result.backend) { throw 'Backend not loaded.' }
        # The profile file is shared. Refuse attribution if there is a second writer.
        $tick = 0
        foreach ($sampleIndex in 1,2) {
            if ($sampleIndex -eq 2) { Start-Sleep -Milliseconds 250 }
            foreach ($other in @(Get-Process -Name 'b1-Win64-Shipping' -ErrorAction Stop)) {
                if ($other.Id -ne $Game.Id -and (Test-BackendLoaded $other)) { throw 'Ambiguous profile writers.' }
            }
            $data = Read-TourTelemetry
            $result.runtime = $data.runtime
            $earliest = $current.StartTime.ToUniversalTime()
            if ($verificationStart -and $verificationStart -gt $earliest) { $earliest = $verificationStart }
            $tour = Assert-TourTelemetry $data $earliest $Name $tick
            $progress = if ($tour -eq 'STAGED') { $data.observed } else { $data.applied }
            if ($sampleIndex -eq 2) {
                if ($data.errors -ne $previous.errors -or $tour -ne $previous.tour) {
                    throw 'Tour state or error count changed during verification.'
                }
                if ($tour -ne 'DISABLED' -and ($data.callbacks -notmatch '^\d+$' -or $progress -notmatch '^\d+$' -or
                    $previous.callbacks -notmatch '^\d+$' -or $previous.progress -notmatch '^\d+$' -or
                    [long]$data.callbacks -le [long]$previous.callbacks -or
                    [long]$data.callbacks - [long]$previous.callbacks -ne [long]$progress - [long]$previous.progress)) {
                    throw 'Stereo callbacks or applied camera stalled or diverged.'
                }
            }
            $previous = @{errors=$data.errors;tour=$tour;callbacks=$data.callbacks;progress=$progress}
            $tick = [long]$data.tick_count
        }
        $current = Assert-GameIdentity $Game $StartedTicks $RequestedId
        if (!(Test-BackendLoaded $current)) { throw 'Backend disappeared.' }
        $result.tour = $tour
        $result.verified = $true
        $result.reason = $data.reason
    } catch { $result.reason = $_.Exception.Message }
    return [pscustomobject]$result
}
function Confirm-TourBackend($Game,[long]$StartedTicks,[int]$RequestedId,[string]$Name,[bool]$Already) {
    $result = Get-TourVerification $Game $StartedTicks $RequestedId $Name $Already
    $result
    if (!$result.verified) { throw ($result | ConvertTo-Json -Compress) }
}
function Wait-TourBackend([bool]$Already) {
    $verificationStart = [datetime]::UtcNow
    $deadline = $verificationStart.AddSeconds($WaitAfterInjectSec)
    $recovering = $false
    do {
        $result = Get-TourVerification $game $started $TargetPid $Runtime $Already
        if ($result.verified) { return $result }
        if ($game.HasExited -or $result.runtime -eq 'OpenXR' -or $result.reason -match 'Ambiguous|PID reused|OpenXR loader found') { break }
        # Keep the same live target while SteamVR recovers. Never inject a second time.
        if ($WaitForRuntimeRecovery -and !$recovering -and $result.backend -and
            $result.runtime -in 'unready','OpenVR') {
            $recovering = $true
            # Keep the original timeout for the synchronous panel.
            Write-Host '正在等待 OpenVR 回调，请保持头显连接。'
        }
        if ($recovering) { Start-Sleep -Milliseconds 750 }
        else { Start-Sleep -Milliseconds 200 }
    } while ([datetime]::UtcNow -lt $deadline)
    throw ($result | ConvertTo-Json -Compress)
}
function Get-InjectorWindow([int]$ProcessId) {
    # The expanded WPF process list can become Process.MainWindowHandle.
    $filter = [Windows.Automation.PropertyCondition]::new(
        [Windows.Automation.AutomationElement]::ProcessIdProperty, $ProcessId)
    $windows = [Windows.Automation.AutomationElement]::RootElement.FindAll(
        [Windows.Automation.TreeScope]::Children, $filter)
    $main = @($windows | Where-Object { $_.Current.Name -eq 'UEVR' })
    if ($main.Count -eq 1) { return [long]$main[0].Current.NativeWindowHandle }
    return 0
}
function Assert-InjectorIdentity {
    if ($ResumeInjectorPid) {
        $instances = @(Get-Process UEVRInjector -ErrorAction SilentlyContinue)
        if ($instances.Count -ne 1 -or $instances[0].Id -ne $ResumeInjectorPid -or
            $instances[0].StartTime.ToUniversalTime().Ticks -ne $ResumeInjectorTicks -or
            (Get-InjectorWindow $ResumeInjectorPid) -ne $ResumeInjectorHwnd -or
            $instances[0].Path -ne $injectorExe) {
            throw 'Resumed injector identity changed.'
        }
    }
}
if (($ResumeInjectorPid -or $ResumeInjectorTicks -or $ResumeInjectorHwnd) -and
    (!$ResumeInjectorPid -or !$ResumeInjectorTicks -or !$ResumeInjectorHwnd)) {
    throw 'Resuming requires full injector identity.'
}
if ($RestrictedGate) {
    if (!$Bootstrap -or !$TargetPid -or !$ExpectedStartUtcTicks -or
        ![Environment]::Is64BitProcess -or !(Test-Path -LiteralPath $RestrictedGate -PathType Container)) {
        throw 'Incomplete restricted admission.'
    }
}

# Hold only while this invocation is active. An abandoned mutex is recoverable.
$mutex = [Threading.Mutex]::new($false, 'Global\WukongVR_InjectUEVR')
$owned = $false
try {
    try { $owned = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owned = $true }
    if (!$owned) { throw 'Another UEVR injection is in progress. Retry when it finishes.' }
$game = Resolve-GameProcess $TargetPid
if (!$game.StartTime -or $game.HasExited) { throw 'Cannot verify game start time.' }
$started = $game.StartTime.ToUniversalTime().Ticks
if ($ExpectedStartUtcTicks -and $started -ne $ExpectedStartUtcTicks) { throw 'Panel target PID reused.' }
if (Test-BackendLoaded $game) {
    Wait-TourBackend $true
    return
}
$injectorExe = Resolve-InjectorPath $InjectorPath
# Reuse the existing UI on retry. Never close an injector or select between
# multiple instances, and never use an unexpected image path.
$existing = @(Get-Process UEVRInjector -ErrorAction SilentlyContinue)
if (!$ResumeInjectorPid -and $existing.Count) {
    if ($existing.Count -ne 1 -or $existing[0].Path -ne $injectorExe) {
        throw 'Ambiguous or different injector already running. Left untouched.'
    }
    $ResumeInjectorPid = $existing[0].Id
    $ResumeInjectorTicks = $existing[0].StartTime.ToUniversalTime().Ticks
    $ResumeInjectorHwnd = Get-InjectorWindow $ResumeInjectorPid
}
if (Test-BackendLoaded (Assert-GameIdentity $game $started $TargetPid)) {
    Wait-TourBackend $true
    return
}
Assert-InjectorIdentity
$injProc = if ($ResumeInjectorPid) { Get-Process -Id $ResumeInjectorPid } else {
    Start-Process -WindowStyle Minimized -FilePath $injectorExe -WorkingDirectory (Split-Path $injectorExe) -PassThru
}
for ($i = 0; $i -lt 100; $i++) {
    Start-Sleep -Milliseconds 300
    $injProc.Refresh()
    $mainWindow = Get-InjectorWindow $injProc.Id
    if ($mainWindow) { break }
}
if (!$mainWindow) { throw "UEVRInjector window did not appear." }
$ResumeInjectorPid = $injProc.Id
$ResumeInjectorTicks = $injProc.StartTime.ToUniversalTime().Ticks
$ResumeInjectorHwnd = $mainWindow
Assert-InjectorIdentity
Write-Verbose "INJECTOR_PID=$($injProc.Id)"

$root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$ResumeInjectorHwnd)
if (-not $root) { throw "Failed to attach UIA to UEVRInjector (possibly elevated?)." }

# Select runtime radio button
$radioCond = New-Object System.Windows.Automation.AndCondition(
    (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::RadioButton)),
    (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, $Runtime))
)
$radio = $root.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $radioCond)
$selPat = Select-RequiredRuntime $radio $Runtime ([System.Windows.Automation.SelectionItemPattern]::Pattern)

# Find ComboBox and select target process
$comboCond = [System.Windows.Automation.PropertyCondition]::new(
    [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'm_processListBox')
function Get-SelectedGameLabel {
    # A collapsed WPF popup can discard the original ListItem peer.
    $list = $root.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $comboCond)
    $selected = $list.GetCurrentPattern([System.Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
    if ($selected.Count -eq 1) { return Get-ItemLabel $selected[0] }
}
$itemCond = [System.Windows.Automation.PropertyCondition]::new(
    [System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::ListItem)
$timer = [Diagnostics.Stopwatch]::StartNew()
$matched = $null
$alreadySelected = $existing.Count -and (Test-GameLabel (Get-SelectedGameLabel) $game.Id)
if (!$alreadySelected) {
while ($timer.Elapsed.TotalSeconds -lt 10) {
    Assert-InjectorIdentity
    if (Test-BackendLoaded (Assert-GameIdentity $game $started $TargetPid)) {
        Wait-TourBackend $true
        return
    }
    if ($injProc.HasExited) { throw 'Injector exited during selection.' }
    try {
        $combo = $root.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $comboCond)
        if ($combo -and $combo.Current.IsEnabled) {
            $expPat = $combo.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
            # UEVR populates the process list asynchronously. Reopening it
            # every 200 ms can repeatedly discard the pending game entry.
            $available = $combo.FindAll([System.Windows.Automation.TreeScope]::Descendants, $itemCond)
            if (!$available.Count -and $expPat.Current.ExpandCollapseState -ne 'Expanded') {
                $expPat.Expand()
                Start-Sleep -Milliseconds 1500
            }
            foreach ($item in $combo.FindAll([System.Windows.Automation.TreeScope]::Descendants, $itemCond)) {
                if (Test-GameLabel (Get-ItemLabel $item) $game.Id) {
                    if ($matched) { throw 'Ambiguous injector process list.' }
                    $matched = $item
                }
            }
            if ($matched) { break }
        }
    } catch [System.Windows.Automation.ElementNotAvailableException] { $matched = $null }
    Start-Sleep -Milliseconds 100
}
if (Test-BackendLoaded (Assert-GameIdentity $game $started $TargetPid)) {
    Wait-TourBackend $true
    return
}
if (!$matched) { throw "Process '$TargetProcess' (PID $($game.Id)) not found within ten seconds." }

for ($attempt = 1; $attempt -le 3; $attempt++) {
    Assert-InjectorIdentity
    $matched.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Start-Sleep -Milliseconds 300
    if ($expPat.Current.ExpandCollapseState -eq 'Expanded') { $expPat.Collapse() }
    Start-Sleep -Milliseconds 300
    $label = Get-SelectedGameLabel
    if (Test-GameLabel $label $game.Id) { break }
    if ($attempt -eq 3) { throw "Injector selection did not persist for PID $($game.Id)." }
    $combo = $root.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $comboCond)
    $expPat = $combo.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expPat.Expand()
    Start-Sleep -Milliseconds 1500
    $candidates = @($combo.FindAll([System.Windows.Automation.TreeScope]::Descendants, $itemCond) |
        Where-Object { Test-GameLabel (Get-ItemLabel $_) $game.Id })
    if ($candidates.Count -ne 1) { throw 'No unique game on injector selection retry.' }
    $matched = $candidates[0]
}
}

if (Test-BackendLoaded (Assert-GameIdentity $game $started $TargetPid)) {
    Wait-TourBackend $true
    return
}
# Click Inject button
$btnCond = New-Object System.Windows.Automation.AndCondition(
    (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)),
    (New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::NameProperty, 'Inject'))
)
$btn = $root.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $btnCond)
if (-not $btn -or !$btn.Current.IsEnabled) { throw "Inject button missing or disabled in UEVRInjector." }

$invPat = $btn.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
$current = Assert-GameIdentity $game $started $TargetPid
Assert-RuntimeSelection $radio $selPat $Runtime
if (Test-BackendLoaded (Assert-GameIdentity $game $started $TargetPid)) {
    Wait-TourBackend $true
    return
}
$label = Get-SelectedGameLabel
if (!(Test-GameLabel $label $game.Id)) { throw 'Injector target selection changed.' }
Write-Host "Inject target confirmed: $label ($Runtime)"
if ($RestrictedGate) {
    # The supervisor gets a fresh request for each run. Elapsed time is diagnostic.
    $request = Join-Path $RestrictedGate 'probe.request'
    $grant = Join-Path $RestrictedGate 'probe.granted'
    if ([IO.File]::Exists($grant) -or [IO.File]::Exists($request)) {
        throw 'Use a new evidence folder for this probe to avoid consuming stale measurements.'
    }
    Assert-InjectorIdentity
    $gateClock = [Diagnostics.Stopwatch]::StartNew()
    [IO.File]::WriteAllText("$request.tmp", [string]$PID)
    [IO.File]::Move("$request.tmp", $request)
    while (![IO.File]::Exists($grant)) {
        if ($gateClock.Elapsed.TotalSeconds -ge 60) { throw 'Probe unavailable after 60 seconds. Retry on the same game.' }
        Start-Sleep -Milliseconds 5
    }
    $current = Assert-GameIdentity $game $started $TargetPid
    $bin = Split-Path -Parent $current.Path
    if ([IO.Directory]::GetFileSystemEntries($bin, 'openxr_loader.dll').Length -or
        (Test-BackendLoaded $current)) { throw 'Game directory, loader or attachment changed.' }
    $modules = @($current.Modules)
    if (!$modules.Count -or $modules.ModuleName -contains 'openxr_loader.dll') { throw 'Module gate.' }
    Assert-RuntimeSelection $radio $selPat $Runtime
    if (!(Test-GameLabel (Get-SelectedGameLabel) $game.Id) -or !$btn.Current.IsEnabled) { throw 'Target changed.' }
    $proof = [ordered]@{game_dir=$bin;pid=$current.Id;ticks=$started;module_count=$modules.Count
        loader_in_game_dir=$false;loader_loaded=$false;backend_loaded=$false;injector_pid=$injProc.Id
        elapsed_ms=$gateClock.Elapsed.TotalMilliseconds;utc=[datetime]::UtcNow.ToString('o')}
    [IO.File]::WriteAllText((Join-Path $RestrictedGate 'preclick.json'),($proof | ConvertTo-Json -Compress))
    Assert-InjectorIdentity
    $clickMs = $gateClock.Elapsed.TotalMilliseconds
}
$invPat.Invoke()
if ($RestrictedGate) {
    [IO.File]::WriteAllText((Join-Path $RestrictedGate 'invoked.json'),(@{elapsed_ms=$clickMs} | ConvertTo-Json))
}
Wait-TourBackend $false
} finally {
    if ($owned) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
