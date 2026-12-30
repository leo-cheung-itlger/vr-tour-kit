#requires -Version 5.1
param([string]$GameDir,[string]$UevrDir,[string]$DataDir)
$ErrorActionPreference='Stop'
$expected=Join-Path $GameDir 'b1\Binaries\Win64\b1-Win64-Shipping.exe'
$games=@(Get-Process -Name b1-Win64-Shipping -ErrorAction SilentlyContinue)
if ($games.Count -ne 1 -or $games[0].Path -ne $expected) {throw '请先打开已安装观佛的游戏，读档后在大雄宝殿内站稳。只保留一个游戏实例。'}
$game=$games[0]
$birth=$game.StartTime.ToUniversalTime()
$token=[string]$birth.Ticks
$hwnd=$game.MainWindowHandle.ToInt64()
$probe=Join-Path $PSScriptRoot 'session.exe'
$api=Join-Path $UevrDir 'openvr_api.dll'
$ticket=Join-Path $DataDir 'fp_flight_ok.txt'
$cmd=Join-Path $DataDir 'cmd.txt'
$ascii=[Text.Encoding]::ASCII
$script:session=''
$script:guard=$null
$script:comfort=$null

$script:pendingReturn=$false
$script:report=Join-Path (Split-Path $PSScriptRoot) ("验收-"+[guid]::NewGuid().ToString('N')+".txt")
function Save-Event([string]$Event) {
    if ($Event -cnotmatch '\A(?:alpha2-rc2|eyes-(?:pico|oculus)|frames-[1-9]\d{0,8}|callbacks-[1-9]\d{0,8}|view-[123]|speed-(?:350|910|1200)|restored|failed|overlay-(?:ok|unknown)|game-exited)\z') {return}
    try {
        Assert-RegularPath $script:report
        [IO.File]::AppendAllText($script:report,$Event+[Environment]::NewLine,$ascii)
    } catch {Write-Warning '无法写入验收记录。'}
}
function Assert-Game {
    $game.Refresh()
    if ($game.HasExited -or !$hwnd -or $game.MainWindowHandle.ToInt64() -ne $hwnd -or
        $game.StartTime.ToUniversalTime() -ne $birth -or $game.Path -ne $expected) {
        throw '游戏或窗口已变化，请重新打开观佛面板。'
    }
    $modules=$game.Modules.ModuleName
    if (!$modules -or $modules -contains 'openxr_loader.dll' -or $modules -contains 'picostreaming-openxr.dll') {
        throw '无法确认 OpenVR 环境，或游戏正在使用 OpenXR。已保留当前会话。'
    }
}
function Read-Sample($Name) {
    $path=Join-Path $DataDir $Name
    if (![IO.File]::Exists($path)) {return}
    try {
        $t=[IO.File]::GetLastWriteTimeUtc($path)
        $age=([datetime]::UtcNow-$t).TotalSeconds
        if ($t -lt $birth -or $age -gt 3 -or $age -lt 0) {return}
        $raw=[IO.File]::ReadAllText($path)
        if ($raw.EndsWith([char]10) -and $t -eq [IO.File]::GetLastWriteTimeUtc($path)) {
            ConvertFrom-StringData -StringData $raw
        }
    } catch { return }
}
function Read-Helper {
    $s=Read-Sample 'live_player_pos.txt'
    if ($s.tour_id -notmatch '^\d+_\d+$' -or ($script:session -and $s.tour_id -ne $script:session) -or
        $s.map -ne 'LYS_PersistentLevel') {throw '未收到本局殿内状态。请确认 UE4SS 已加载助手，进入第三章小雷音寺后再试。'}
    $s
}
function Send-Request($Line) {
    Assert-Game
    $s=Read-Helper
    $nonce=[guid]::NewGuid().ToString('N')
    $time=[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $old=Get-FileDigest $cmd
    if ($old -and [IO.File]::ReadAllText($cmd).Trim() -and
        ([DateTime]::UtcNow-[IO.File]::GetLastWriteTimeUtc($cmd)).TotalSeconds -lt 5) {
        throw '上一条操作尚未处理，请稍候。'
    }
    Write-Atomic $cmd $ascii.GetBytes("$($s.tour_id) $time $nonce $Line") $old
    foreach ($i in 1..45) {
        Start-Sleep -Milliseconds 130
        if ($game.HasExited) {throw '游戏已退出。'}
        $r=Read-Sample 'live_player_pos.txt'
        if ($r.tour_id -eq $s.tour_id -and $r.last_cmd -like "$nonce*") {
            if ($r.last_cmd -notmatch "^$nonce\:(OK:|OK_SAME_MAP:)") { throw "助手未完成操作 $($r.last_cmd.Split(':')[-1])。请核对位置，必要时点击返回。" }
            return $r
        }
    }
    throw '未收到助手回执。请查看实际画面，勿连续点击。'
}
function Test-Locks($State) {
    foreach ($field in 'viewguard','input_disabled','controller_disabled','movement_locked','freefly','hidewukong','hidehud','autoclear','hideenemies','guard_marker') {
        if ($State[$field] -ne 'true') {return $false}
    }
    return ($State.session_mode -eq '1' -and $State.purecam -eq 'false' -and [int]$State.wukong_hidden_parts -gt 0)
}
function Read-Headset([switch]$Eyes) {
    if (!(Get-Process vrserver -ErrorAction SilentlyContinue) -or !(Get-Process vrcompositor -ErrorAction SilentlyContinue)) {
        throw '请先连接头显并进入 SteamVR。'
    }
    $arg=if ($Eyes) {'--pixels'} else {'4'}
    $lines=@(& $probe $api $arg)
    if ($LASTEXITCODE) {throw '读取 SteamVR 失败。请检查头显串流与 SteamVR。'}
    $frames=@($lines | Where-Object {$_ -like 'scene=*'})
    if ($frames.Count -lt 4) {throw '未取得连续的头显样本。'}
    $driver=''
    $first=0
    $last=0
    foreach ($line in $frames) {
        if ($line -notmatch '^scene=(\d+) renderer=(\d+) activity=[12] tracking=200 valid=1 .* frame=(\d+) .* dashboard=0 connected=1 driver=(oculus|pico)$') {
            throw '请佩戴并唤醒头显，关闭 SteamVR 仪表盘，等待追踪稳定。'
        }
        if ($driver -and $driver -ne $Matches[4]) {throw '头显驱动已变化。'}
        $driver=$Matches[4]
        if ($Eyes) {
            if ($Matches[1] -ne [string]$game.Id -or $Matches[2] -ne [string]$game.Id -or [long]$Matches[3] -le $last) {
                throw '未确认本局游戏持续提交画面。请检查头显，不要重复注入。'
            }
            $last=[long]$Matches[3]
            if (!$first) {$first=$last}
        }
    }
    if ($Eyes) {
        $pairs=@{}
        foreach ($line in $lines) {
            if ($line -match '^pixels ([0-4]) ([01]) ([0-9a-f]{18432})$') {
                $pairs[$Matches[1]+$Matches[2]]=$Matches[3]
            }
        }
        if ($pairs.Count -ne 10) {throw '无法读取双眼采样。'}
        $changes=@(0,0)
        for ($n=0;$n -lt 5;$n++) {
            $diff=0
            for ($eye=0;$eye -lt 2;$eye++) {
                $image=$pairs["$n$eye"]
                $prev=$pairs["$($n-1)$eye"]
                $sum=0.0; $squares=0.0; $moving=0
                for ($j=0;$j -lt 18432;$j+=2) {
                    $v=[Convert]::ToInt32($image.Substring($j,2),16)
                    $sum+=$v; $squares+=$v*$v
                    if ($n -and $moving -lt 12 -and $prev.Substring($j,2) -ne $image.Substring($j,2)) {$moving++}
                    if ($eye -and $diff -lt 12 -and $left.Substring($j,2) -ne $image.Substring($j,2)) {$diff++}
                }
                if ($squares/9216-($sum/9216)*($sum/9216) -le 1) {throw '眼端画面对比度不足。'}
                if ($moving -ge 12) {$changes[$eye]++}
                if (!$eye) {$left=$image}
            }
            if ($diff -lt 12) {throw '暂未确认左右眼差异。'}
        }
        if ($changes[0] -lt 2 -or $changes[1] -lt 2) {throw '暂未确认双眼持续更新。请轻微转头后重新检查。'}
    }
    if ($Eyes) { $script:frameDelta=$last-$first }
    $driver
}
function Start-Input {
    if (!$script:guard -or $script:guard.HasExited) {
        $argsList=@('-NoProfile','-ExecutionPolicy','Bypass','-File',('"{0}\BuddhaInputGuard.ps1"' -f $PSScriptRoot),
            '-Run','-RelativeMouse','-PlayerPid',$game.Id,'-PlayerWindow',$hwnd,'-DataDir',('"{0}"' -f $DataDir))
        $script:guard=Start-Process -FilePath "$PSHOME\powershell.exe" -ArgumentList $argsList -PassThru -WindowStyle Hidden
    }
    $prev=0
    foreach ($i in 1..60) {
        Start-Sleep -Milliseconds 130
        if ($script:guard.HasExited) {break}
        try {
            $raw=[IO.File]::ReadAllText("$DataDir\fp_guard_state.txt").Trim().Split(' ')
            if ($raw.Count -ne 9 -or $raw[0] -ne $raw[8] -or
                [math]::Abs([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()-[long]$raw[1]) -gt 1) {continue}
            if ($prev -gt 0 -and [long]$raw[0] -gt $prev) {return}
            $prev=[long]$raw[0]
        } catch {continue}
    }
    throw '输入状态没有更新。请检查是否已有其他面板。'
}
function Start-Tour {
    Assert-Game
    $state=Read-Helper
    if ($script:pendingReturn) {throw '上次恢复未确认，请先点击返回。'}
    $script:session=$state.tour_id
    $null=Read-FlightSpeed "$DataDir\fp_config.txt"
    if ($state.session_mode -ne '1' -and $state.grounded -ne 'true') { throw '请在大雄宝殿中央安全地面站稳，等待两秒后再试。' }
    $driver=Read-Headset
    Assert-Game
    $sessionPath=Join-Path $DataDir 'fp_capsule_session.txt'
    if ($game.Modules.ModuleName -contains 'UEVRBackend.dll') {
        if (![IO.File]::Exists($sessionPath) -or [IO.File]::ReadAllText($sessionPath) -ne $token) {throw '本局已由其他入口加载 UEVR，保留现场。'}
    } else {
        [IO.File]::WriteAllText($sessionPath,$token,$ascii)
        [IO.File]::WriteAllText($ticket,'',$ascii)
        $stamp=if ($driver -eq 'pico') {[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()} else {0}
        [IO.File]::WriteAllText("$DataDir\fp_pico_start.txt",[string]$stamp,$ascii)
    }
    Start-Input
    Assert-Game
    $params=@{Runtime='OpenVR';Bootstrap=$true;TargetPid=$game.Id;ExpectedStartUtcTicks=$birth.Ticks;
        WaitAfterInjectSec=45;WaitForRuntimeRecovery=$true;InjectorPath="$UevrDir\UEVRInjector.exe"}
    $r=& "$PSScriptRoot\InjectUEVR.ps1" @params
    if (!$r.verified -or !$r.backend -or $r.runtime -ne 'OpenVR' -or $r.pid -ne $game.Id) {throw '未确认本局 OpenVR 相机。'}
    $state=Read-Helper
    if ($state.session_mode -ne '1') {
        if ($r.tour -notin 'STAGED','DISABLED') {throw '当前相机状态异常，请先确认游戏画面。'}
        $script:pendingReturn=$true
        $state=Send-Request 'purefp 1'
        $script:pendingReturn=$false
    }
    if (!(Test-Locks $state)) {throw '未确认悟空隐藏和输入锁。请点击返回。'}
    if ($r.tour -in 'STAGED','DISABLED') {
        $ok=$false
        foreach ($i in 1..40) {
            Start-Sleep -Milliseconds 100
            $f=Read-Sample 'uevr_fp_status.txt'
            if ($f.reason -eq 'waiting_for_purefp' -and $f.runtime -eq 'OpenVR' -and $f.tracking -eq 'true' -and $f.staged -eq 'true') { $ok=$true;break }
        }
        Assert-Game
        if (!$ok -or !(Test-Locks (Read-Helper)) -or [IO.File]::ReadAllText($sessionPath) -ne $token -or
            $script:guard.HasExited) {throw '第一人称接管未确认，请点击返回。'}
        [IO.File]::WriteAllText($ticket,$token,$ascii)
    }
    Start-Sleep -Milliseconds 900
    $params.WaitForRuntimeRecovery=$false
    $params.WaitAfterInjectSec=10
    $check=& "$PSScriptRoot\InjectUEVR.ps1" @params
    if (!$check.verified -or $check.tour -notin 'ACTIVE','SUSPENDED') {throw '相机未完成接管。请点击返回。'}
    $baseline=Read-Sample 'uevr_fp_status.txt'
    if ((Read-Headset -Eyes) -ne $driver) { throw '头显已切换。' }
    Assert-Game
    if ($script:guard.HasExited -or !(Test-Locks (Read-Helper))) {throw '控制状态已变化，请点击返回。'}
    $latest=Read-Sample 'uevr_fp_status.txt'
    $delta=[long]$latest.callbacks-[long]$baseline.callbacks
    if (!$baseline -or !$latest -or $delta -le 0 -or $delta -ne ([long]$latest.applied-[long]$baseline.applied) -or
        $latest.flight_owner -ne 'true' -or $latest.errors -ne $baseline.errors) {throw '双眼采样时相机回调未同步，请点击返回。'}
    Save-Event "eyes-$driver"
    Save-Event "frames-$script:frameDelta"
    Save-Event "callbacks-$delta"
    if (!$script:comfort -or $script:comfort.HasExited) {
        $argsList=@($game.Id,$hwnd,$game.StartTime.ToFileTimeUtc(),('"{0}"' -f $DataDir),('"{0}"' -f $api))
        $script:comfort=Start-Process "$PSScriptRoot\comfort.exe" -ArgumentList $argsList -WindowStyle Hidden -PassThru
    }
    foreach ($i in 1..20) {
        $overlay=Read-Sample 'comfort_status.txt'
        if ($overlay.pid -eq [string]$game.Id -and $overlay.client -eq [string]$script:comfort.Id -and
            $overlay.enabled -eq '1' -and !$script:comfort.HasExited) {
            Save-Event 'overlay-ok'
            return '双眼画面持续更新，动态黑圈已连接。切回游戏，先松开所有移动键。'
        }
        if ($script:comfort.HasExited) {break}
        Start-Sleep -Milliseconds 125
    }
    Save-Event 'overlay-unknown'
    '双眼画面持续更新，动态黑圈未确认。切回游戏，先松开所有移动键。'
}
function Test-Released($State) {
    foreach ($field in 'viewguard','input_disabled','controller_disabled','movement_locked','freefly','hidewukong','hidehud','autoclear','hideenemies','tp_hold') {
        if ($State[$field] -ne 'false') {return $false}
    }
    return ($State.session_mode -eq '0' -and $State.wukong_hidden_parts -eq '0' -and
        $State.guard_marker -eq 'true' -and $State.last_cmd -match '^[a-f0-9]+:OK:purefp=false:')
}
function Return-Tour {
    Assert-Game
    $s=Read-Helper
    if ($s.session_mode -notin '1','0') {throw '本局尚未确认开始，请核对画面。'}
    $script:pendingReturn=$true
    if ($s.session_mode -eq '1') {
        $null=Send-Request 'safeback'
        $s=Send-Request 'purefp 0'
    } elseif ($s.last_cmd -match '^[a-f0-9]+:PARTIAL:purefp=false:') {
        $s=Send-Request 'purefp 0'
    }
    [IO.File]::WriteAllText($ticket,'',$ascii)
    if (!(Test-Released $s)) {throw '角色、输入或 HUD 恢复未确认，请核对游戏画面。'}
    $tick=0
    foreach ($i in 1..40) {
        Start-Sleep -Milliseconds 125
        $f=Read-Sample 'uevr_fp_status.txt'
        if ($f.reason -eq 'disabled' -and $f.active -eq 'false' -and $f.flight_owner -eq 'false' -and
            $f.restored -eq 'true' -and $f.moving -eq 'false') {
            if ($tick -gt 0 -and [long]$f.tick_count -gt $tick) {
                Assert-Game
                if (!(Test-Released (Read-Helper))) {break}
                $script:pendingReturn=$false
                Save-Event 'restored'
                return '已停止观佛。请核对角色、视角和移动。'
            }
            $tick=[long]$f.tick_count
        } else {$tick=0}
    }
    throw '相机或运行时参数恢复未确认，请检查画面并重试返回。'
}
function Set-TourSpeed([int]$Speed) {
    Assert-Game
    if ($Speed -notin 350,910,1200 -or !(Test-Locks (Read-Helper))) {throw '请先开始观佛。'}
    $path=Join-Path $DataDir 'fp_config.txt'
    Assert-RegularPath $path
    $old=Get-FileDigest $path
    $null=Read-FlightSpeed $path
    $base=Read-Sample 'uevr_fp_status.txt'
    if (!$base -or $base.flight_owner -ne 'true') {throw '未确认相机正在接管。'}
    $next=[IO.File]::ReadAllText("$PSScriptRoot\flight.txt").Replace('fly_speed=350',"fly_speed=$Speed")
    Write-Atomic $path $ascii.GetBytes($next) $old
    foreach ($i in 1..24) {
        Start-Sleep -Milliseconds 125
        $f=Read-Sample 'uevr_fp_status.txt'
        if ($f.flight_owner -eq 'true' -and [long]$f.tick_count -gt [long]$base.tick_count -and
            $f.fly_speed -match "^$Speed(?:\.0+)?$") {
            Assert-Game
            if (!(Test-Locks (Read-Helper))) {break}
            Save-Event "speed-$Speed"
            return "相机已确认速度 $Speed 厘米/秒。"
        }
    }
    throw '已写入速度，相机未确认。请暂停移动并检查面板。'
}

Assert-Game
Save-Event 'alpha2-rc2'
Add-Type -AssemblyName System.Windows.Forms,System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()
$form=[Windows.Forms.Form]::new()
$form.Text='悟空 VR 观佛   /   小雷音寺'
$form.ClientSize=[Drawing.Size]::new(544,407)
$form.FormBorderStyle='FixedDialog'
$form.MaximizeBox=$false
$form.StartPosition='CenterScreen'
$form.AutoScaleMode='Dpi'
$form.Font=[Drawing.Font]::new('Microsoft YaHei UI',10)
$form.BackColor=[Drawing.Color]::FromArgb(24,34,40)
$form.ForeColor=[Drawing.Color]::WhiteSmoke
function New-Label($Text,$Top,$Height) {
    $l=[Windows.Forms.Label]::new()
    $l.Text=$Text; $l.Location=[Drawing.Point]::new(22,$Top)
    $l.Size=[Drawing.Size]::new(500,$Height); $form.Controls.Add($l)
    $l
}
$heading=New-Label '大雄宝殿   ·   第一人称观佛' 20 30
$heading.ForeColor=[Drawing.Color]::Wheat
$null=New-Label '请先在殿内站稳。连接时请稍候，不要重复点击。' 56 26
$notice=New-Label '等待开始。结束时请先点击「返回并暂停」。' 272 75
$notice.ForeColor=[Drawing.Color]::Wheat
$null=New-Label 'WASD 移动    空格上升    Ctrl 下降    Shift 加速    鼠标水平转向' 357 36
function Add-Action($Title,$Code,$X,$Y,$W) {
    $b=[Windows.Forms.Button]::new()
    $b.Text=$Title; $b.Tag=$Code
    $b.Location=[Drawing.Point]::new($X,$Y); $b.Size=[Drawing.Size]::new($W,44)
    $b.FlatStyle='Flat'; $b.BackColor=[Drawing.Color]::FromArgb(47,69,76)
    if ($Code -eq 'back') { $b.BackColor=[Drawing.Color]::FromArgb(122,74,48) }
    $b.Add_Click({
        param($sender,$eventArgs)
        $code=$sender.Tag
        $notice.Text='正在核对游戏和头显，请稍候…'
        $notice.Refresh()
        try {
            if ($code -eq 'start') { $notice.Text=Start-Tour }
            elseif ($code -eq 'back') { $notice.Text=Return-Tour }
            elseif ($code -like 'speed*') {
                $notice.Text=Set-TourSpeed ($code.Split(' ')[1])
            } else {
                if (!(Test-Locks (Read-Helper))) {throw '请先开始观佛。'}
                $reply=Send-Request $code
                $view=$code.Split(' ')[1]
                if ($reply.last_cmd -notlike "*:OK_SAME_MAP:$view") {throw '机位回执不符。'}
                Save-Event "view-$view"
                $notice.Text='已切换机位。请松键，等待画面稳定。'
            }
        } catch { Save-Event 'failed'; $notice.Text=$_.Exception.Message; Write-Host $notice.Text }
    })
    $form.Controls.Add($b)
}
Add-Action '开始 / 恢复观佛' start 22 92 243
Add-Action '返回并暂停' back 278 92 243
foreach ($i in 0..2) {
    Add-Action (@('群佛与殿柱','栏杆与悬塑','门廊与石板地')[$i]) "tpview $($i+1)" (22+169*$i) 151 161
    Add-Action (@('精细','正常','快速')[$i]) "speed $(@(350,910,1200)[$i])" (22+169*$i) 208 161
}
$timer=[Windows.Forms.Timer]::new()
$timer.Interval=750
$timer.Add_Tick({
    if ($game.HasExited) {$heading.Text='游戏已退出，可关闭面板。'; $timer.Stop(); return}
    try {
        $f=Read-Sample 'uevr_fp_status.txt'
        $h=Read-Helper
        if ($script:pendingReturn) {$heading.Text='恢复待确认，请点击返回'}
        elseif ($h.session_mode -eq '1' -and (Test-Locks $h) -and $f.flight_owner -eq 'true' -and
            $f.fly_speed -match '^(350|910|1200)(?:\.0+)?$') {
            $heading.Text="观佛中   ·   相机速度 $($Matches[1]) 厘米/秒"
        } elseif ($h.session_mode -eq '1') {$heading.Text='相机与角色状态不一致，请返回'}
        elseif ($h.session_mode -eq '0' -and $f.restored -eq 'true' -and (Test-Released $h)) {$heading.Text='已暂停   ·   请核对游戏画面'}
        else {$heading.Text='大雄宝殿   ·   等待开始或恢复确认'}
    } catch {$heading.Text='未收到本局实时状态，请暂停操作'}
})
$timer.Start()
$form.Add_FormClosing({
    param($sender,$eventArgs)
    if ($game.HasExited) {Save-Event 'game-exited'; return}
    $busy=$script:pendingReturn
    if ($script:session) {
        try {$busy=$busy -or (Read-Helper).session_mode -eq '1'} catch {$busy=$true}
    }
    if ($busy -or ([IO.File]::Exists("$DataDir\fp_viewguard.enabled") -and
        [IO.File]::ReadAllText("$DataDir\fp_viewguard.enabled") -eq '1')) {
        $eventArgs.Cancel=$true
        $notice.Text='请先返回并暂停。如无法返回，请从游戏菜单退出游戏，再关闭面板。'
    }
})
try { [void]$form.ShowDialog() }
finally {
    if ($script:guard -and !$script:guard.HasExited) {
        try {
            $stop=[Threading.EventWaitHandle]::OpenExisting("Local\BuddhaInputGuard.Stop.$($script:guard.Id)")
            [void]$stop.Set(); $stop.Dispose()
        } catch {}
    }
    $timer.Dispose()
    $form.Dispose()
}
