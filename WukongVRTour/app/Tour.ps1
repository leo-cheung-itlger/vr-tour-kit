#requires -Version 5.1
param(
    [Parameter(Mandatory)][ValidateSet('Install','Uninstall','Check','Play')][string]$Action,
    [string]$GameDir, [string]$UevrDir, [string]$SteamRoot=$env:WUKONG_STEAM_ROOT,
    [switch]$Offline
)
$ErrorActionPreference='Stop'
$package=Split-Path $PSScriptRoot
$profileDir=Join-Path $env:APPDATA 'UnrealVRMod\b1-Win64-Shipping'
$dataDir=Join-Path $profileDir 'data\WVT'
$homeDir=Join-Path $env:LOCALAPPDATA 'WukongVRTour\Portable'
$receipt=Join-Path $homeDir 'install.json'
$gameExe='b1\Binaries\Win64\b1-Win64-Shipping.exe'
$utf=[Text.UTF8Encoding]::new($false,$true)
$catalog=[IO.File]::ReadAllText("$PSScriptRoot\catalog.json",$utf) | ConvertFrom-Json
. "$PSScriptRoot\TourPaths.ps1"

function Get-Digest([byte[]]$Bytes) {
    $sha=[Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($sha.ComputeHash($Bytes)).Replace('-','') }
    finally { $sha.Dispose() }
}
function Get-FileDigest($Path) {
    if (![IO.File]::Exists($Path)) { return }
    $file=[IO.File]::OpenRead($Path)
    $sha=[Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($sha.ComputeHash($file)).Replace('-','') }
    finally { $sha.Dispose(); $file.Dispose() }
}
function Assert-Idle {
    if (Get-Process -Name b1-Win64-Shipping,UEVRInjector -ErrorAction SilentlyContinue) {
        throw '请先正常退出游戏和 UEVR 注入器。Steam 可保持运行。'
    }
    if ([IO.File]::Exists("$profileDir\data\BuddhaInputGuard.pid") -or
        [IO.File]::Exists("$dataDir\BuddhaInputGuard.pid")) { throw '检测到观佛控制程序，请等待它退出。' }
}
function Assert-RegularPath($Path) {
    $p=[IO.Path]::GetFullPath($Path)
    while ($p) {
        if ([IO.File]::Exists($p) -or [IO.Directory]::Exists($p)) {
            if ([IO.File]::GetAttributes($p) -band [IO.FileAttributes]::ReparsePoint) {
                throw "为避免写入其他目录，暂不支持链接或联接点 $p"
            }
        }
        $p=[IO.Path]::GetDirectoryName($p)
    }
}
function Write-Atomic($Path,[byte[]]$Bytes,$Expected) {
    $temp="$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllBytes($temp,$Bytes)
        if ($Expected) {
            if ((Get-FileDigest $Path) -ne $Expected) {throw "文件已变化 $Path"}
            [IO.File]::Replace($temp,$Path,[Management.Automation.Language.NullString]::Value)
        } else { [IO.File]::Move($temp,$Path) }
    } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}
function Resolve-Game {
    if ($GameDir) { $chosen=$GameDir }
    else {
        try { $candidates=@(Find-TourGame $SteamRoot | Sort-Object -Unique) } catch { $candidates=@() }
        if ($candidates.Count -eq 1) { $chosen=$candidates[0] }
        elseif ($Action -eq 'Install' -and !$SteamRoot) {
            Add-Type -AssemblyName System.Windows.Forms
            $dialog=[Windows.Forms.FolderBrowserDialog]::new()
            $dialog.Description='选择黑神话游戏根目录（打开能看见 b1 文件夹）'
            $dialog.ShowNewFolderButton=$false
            try {
                if ($dialog.ShowDialog() -ne 'OK') {throw '已取消安装。'}
                $chosen=$dialog.SelectedPath
            } finally { $dialog.Dispose() }
        } else { throw '未找到唯一的 Steam 游戏。请运行一键安装并手动选择包含 b1 的目录。' }
    }
    if (![IO.File]::Exists((Join-Path $chosen $gameExe))) {throw '找不到游戏程序，请选择包含 b1 的目录。'}
    (Get-Item -LiteralPath $chosen).FullName
}
function Get-Targets($Game,$Vr) {
    # State holds only named keys. Never use a stored absolute deletion list.
    $targets=@{
        helper="$Game\b1\Binaries\Win64\ue4ss\Mods\BuddhaViewHelper\Scripts\main.lua"
        enabled="$Game\b1\Binaries\Win64\ue4ss\Mods\BuddhaViewHelper\enabled.txt"
        camera="$profileDir\scripts\first_person_buddha.lua"
        config="$profileDir\config.txt"
        flight="$dataDir\fp_config.txt"
    }
    foreach ($group in $catalog.archives.psobject.Properties) {
        $base=if ($group.Name -eq 'UEVR') { $Vr } else { $Game }
        foreach ($entry in $group.Value.files.psobject.Properties) {
            $n=$entry.Name
            if ($n -match '[:\\]|(^|/)\.\.?(/|$)|^/' -or
                ($group.Name -ne 'UEVR' -and !$n.StartsWith('b1/Binaries/Win64/'))) {throw '依赖目录清单无效。'}
            $targets[$n]=[IO.Path]::GetFullPath((Join-Path $base $n))
        }
    }
    $targets
}
function Get-SettingsBytes($Path) {
    $s=if ([IO.File]::Exists($Path)) { $utf.GetString([IO.File]::ReadAllBytes($Path)) } else { '' }
    if ($null -eq $s) { $s="" }
    if ($s.Contains([char]0)) { throw '现有 UEVR 配置编码不受支持。' }
    $bom=if ($s.StartsWith([string][char]0xfeff,[StringComparison]::Ordinal)) { [string][char]0xfeff } else { '' }
    $s=$s.Substring($bom.Length)
    if ($s -match '[\uFEFF\x00-\x08\x0B\x0C\x0E-\x1F]|\r(?!\n)') {throw 'UEVR 配置含异常字符。'}
    if ($s -match '[^\S \t\r\n]') {throw 'UEVR 配置包含异常空白。'}
    foreach ($row in ($s -split '\r?\n')) {
        if ($row -notmatch '^\s*(?:[#;].*|[^\s=]+\s*=.*)?$') {throw 'UEVR 配置存在无效行，请检查原文件。'}
    }
    foreach ($entry in $catalog.settings.psobject.Properties) {
        $pat='(?im)^[ \t]*'+[regex]::Escape($entry.Name)+'[ \t]*=[^\r\n]*'
        $count=[regex]::Matches($s,$pat).Count
        if ($count -gt 1) { throw "UEVR 配置项重复 $($entry.Name)" }
        $line=$entry.Name+'='+$entry.Value
        if ($count) { $s=[regex]::Replace($s,$pat,$line) }
        else {
            if ($s.Length -and !$s.EndsWith([char]10)) { $s+=[Environment]::NewLine }
            $s+=$line+[Environment]::NewLine
        }
    }
    ,$utf.GetBytes($bom+$s)
}
function Get-SourceZips($Needed) {
    $found=@{}
    $sizes=@(foreach ($spec in $Needed) { $spec.size })
    foreach ($dir in @("$package\依赖包",$package)) {
        if (![IO.Directory]::Exists($dir)) { continue }
        foreach ($file in Get-ChildItem -LiteralPath $dir -File -Filter '*.zip') {
            if ($file.Length -notin $sizes) {continue}
            $found[(Get-FileDigest $file.FullName)]=$file.FullName
        }
    }
    foreach ($spec in $Needed) {
        if ($found[$spec.hash]) {continue}
        $cache="$homeDir\cache\$($spec.hash).zip"
        Assert-RegularPath $cache
        if ((Get-FileDigest $cache) -eq $spec.hash) { $found[$spec.hash]=$cache }
    }
    $found
}
function Read-Dependency($Spec,$ZipPath,$Key) {
    $zip=[IO.Compression.ZipFile]::OpenRead($ZipPath)
    try {
        $source=if ($Key -ceq 'b1/Binaries/Win64/CSharpLoader/LICENSE.b1cs.txt') {'LICENSE'} else {$Key}
        $entry=$zip.GetEntry($source)
        if (!$entry -or $entry.Length -gt 64MB) {throw "压缩包缺项 $Key"}
        $stream=$entry.Open()
        $out=[IO.MemoryStream]::new()
        try { $stream.CopyTo($out); $bytes=$out.ToArray() }
        finally { $stream.Dispose(); $out.Dispose() }
        if ((Get-Digest $bytes) -ne $Spec.files.$Key) {throw "解压校验失败 $Key"}
        ,$bytes
    } finally { $zip.Dispose() }
}
function Add-FilePlan($Key,[byte[]]$Bytes) {
    $path=$targets[$Key]
    Assert-RegularPath $path
    if ([IO.Directory]::Exists($path)) {throw "目标被目录占用 $path"}
    # Windows PowerShell serializes an empty pipeline as {}, which is truthy on reload.
    $before=[string](Get-FileDigest $path)
    if ($before -and $Key -ne 'config') {throw "保留已存在的文件，取消安装 $path"}
    $after=Get-Digest $Bytes
    if ($before -ne $after -or $Key -eq 'config') {
        $plan.Add([pscustomobject]@{key=$Key;before=$before;after=$after})
        $payload[$Key]=$Bytes
    }
}
function Test-GameMods {
    $mods="$game\b1\Binaries\Win64\ue4ss\Mods"
    if ([IO.File]::Exists("$mods\mods.txt") -and
        [IO.File]::ReadAllText("$mods\mods.txt") -match '(?im)^\s*(BuddhaViewHelper|GiveMeEverythingBlackMythWukong)\s*:\s*0\b') {
        throw 'mods.txt 中观佛助手或 GME 已被禁用。请先处理冲突。'
    }
    if ([IO.File]::Exists("$profileDir\scripts\p1_lighting.lua") -or
        ([IO.Directory]::Exists("$profileDir\scripts") -and
        [IO.Directory]::GetFiles("$profileDir\scripts",'pure_resume*.lua').Length)) {
        throw '检测到旧实验相机，请勿混装。'
    }
}
function Test-Dependency($Key,$Hash,$ExpectedHash) {
    if (!$Hash) {return $false}
    if ($Hash -eq $ExpectedHash -or $Key.EndsWith('.ini') -or $Key.EndsWith('/load_order.txt')) {return $true}
    return $false
}
function Show-Compatibility {
    $acf=Join-Path (Split-Path (Split-Path $game)) 'appmanifest_2358720.acf'
    if (![IO.File]::Exists($acf) -or [IO.File]::ReadAllText($acf) -notmatch '"buildid"\s*"21393610"') {
        Write-Warning '未确认测试用 Steam 版本 21393610。游戏更新后可能不兼容。'
    }
    if (![IO.File]::Exists("$env:LOCALAPPDATA\openvr\openvrpaths.vrpath")) {
        Write-Warning '未找到 SteamVR 运行记录。观佛前请先进入 SteamVR。'
    }
    Write-Host '原版游戏的帧生成组件兼容性待验证。请在游戏内关闭帧生成，不要移动 DLL。'
}
function New-Plan {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $help=@{Loader='B1CSharpLoader 1.2.0';GME='Give Me Everything 3.9.3';UEVR='UEVR Nightly 01143'}
    if ([IO.File]::Exists("$env:LOCALAPPDATA\WukongVRTour\install.json") -or
        [IO.Directory]::Exists((Split-Path $targets.enabled)) -or [IO.File]::Exists($targets.camera) -or
        [IO.Directory]::Exists($dataDir)) { throw '已存在观佛助手、相机或 WVT 数据目录。请先核对旧版本，未覆盖文件。' }
    Test-GameMods
    $needs=[ordered]@{}
    foreach ($group in $catalog.archives.psobject.Properties) {
        $name=$group.Name
        $spec=$group.Value
        if ($spec.hash -notmatch '^[0-9a-f]{64}$' -or $spec.size -lt 1 -or $spec.size -gt 250MB) {
            throw "依赖清单无效 $name"
        }
        $need=@()
        foreach ($entry in $spec.files.psobject.Properties) {
            $key=$entry.Name
            $path=$targets[$key]
            if ([IO.Directory]::Exists($path)) {throw "目标被目录占用 $path"}
            $existing=Get-FileDigest $path
            if (!$existing) { $need+=$key; continue }
            if (Test-Dependency $key $existing $entry.Value) {continue}
            throw "已有文件与测试版本不同，未覆盖 $key"
        }
        if (!$need.Count) { Write-Host "复用 $($help[$name])"; continue }
        if ($name -eq 'UEVR' -and $vr -ne "$homeDir\UEVR") {
            throw '指定的外部 UEVR 不完整，未修改该目录。'
        }
        $needs[$name]=$need
    }
    Add-FilePlan 'helper' ([IO.File]::ReadAllBytes("$PSScriptRoot\helper.lua"))
    Add-FilePlan 'enabled' ([byte[]]@())
    Add-FilePlan 'camera' ([IO.File]::ReadAllBytes("$PSScriptRoot\camera.lua"))
    Add-FilePlan 'config' (Get-SettingsBytes $targets.config)
    Add-FilePlan 'flight' ([IO.File]::ReadAllBytes("$PSScriptRoot\flight.txt"))
    if (!$needs.Count) {return $true}
    $zips=Get-SourceZips @(foreach ($name in $needs.Keys) { $catalog.archives.$name })
    $missing=@(foreach ($name in $needs.Keys) {
        if (!$zips[$catalog.archives.$name.hash]) { $name }
    })
    if ($missing.Count) {
        $labels=($missing | ForEach-Object { $help[$_] }) -join '、'
        if ($Offline) {throw "离线缺少原始 ZIP 或校验不符。请放入「依赖包」后重试。$labels"}
        if ($Action -eq 'Check') {
            Write-Host "只读预检完成，未联网。双击「1 一键安装」将自动下载并校验 $labels"
            return $false
        }
        . "$PSScriptRoot\Download.ps1"
        foreach ($name in $missing) {
            $spec=$catalog.archives.$name
            $zips[$spec.hash]=Get-ReleaseZip $spec $help[$name] "$homeDir\cache\$($spec.hash).zip"
        }
    }
    foreach ($name in $needs.Keys) {
        $spec=$catalog.archives.$name
        foreach ($key in $needs[$name]) {
            $bytes=Read-Dependency $spec $zips[$spec.hash] $key
            if ($key -eq 'b1/Binaries/Win64/CSharpLoader/b1cs.ini') {
                # GME owns F10. Only change a newly extracted INI, never an existing player's file.
                $bytes=$utf.GetBytes($utf.GetString($bytes).Replace('OverlayKey=F10','OverlayKey=F9'))
            }
            Add-FilePlan $key $bytes
        }
        Write-Host "$($help[$name]) 将补充 $($needs[$name].Count) 个文件。"
    }
    return $true
}
function Read-Receipt {
    Assert-RegularPath $receipt
    $record=[IO.File]::ReadAllText($receipt,$utf) | ConvertFrom-Json
    if ($record.version -ne $catalog.version) {throw "请先用原版 $($record.version) 的「3 卸载还原」卸载，再安装新版。"}
    if ($record.id -notmatch '\A[a-f0-9]{32}\z') {throw '安装编号异常。'}
    $original="$homeDir\backups\$($record.id)\manifest.json"
    Assert-RegularPath $original
    if ((Get-FileDigest $original) -ne (Get-FileDigest $receipt)) {throw '安装记录与备份清单不符，已停止。'}
    Assert-RegularPath $record.game
    Assert-RegularPath $record.vr
    if (![IO.File]::Exists((Join-Path $record.game $gameExe))) {throw '游戏位置已变化。请使用原版安装包并核对游戏目录。'}
    $record
}
function Undo-Tour($Record) {
    Assert-Idle
    $backup="$homeDir\backups\$($Record.id)"
    $recent="$backup\changed"
    Assert-RegularPath $recent
    Assert-RegularPath "$backup\config.old"
    $completed=[IO.File]::Exists("$backup\complete")
    $dirs=@{}
    foreach ($item in $Record.items) {
        $path=$targets[$item.key]
        if (!$path -or [IO.Directory]::Exists($path) -or ($item.before -and $item.key -ne 'config') -or
            ($item.key -notlike 'b1/*' -and $item.key -match '\.' -and $vr -ne "$homeDir\UEVR")) {throw '安装清单无效。'}
        Assert-RegularPath $path
        if ($item.before -and (Get-FileDigest "$backup\config.old") -ne $item.before) {throw '配置备份损坏，未执行还原。'}
        $parent=Split-Path $path
        while ($parent -and $parent -notin @($game,$profileDir,$homeDir)) {
            $dirs[$parent]=$true
            $parent=Split-Path $parent
        }
    }
    foreach ($item in $Record.items) {
        $path=$targets[$item.key]
        $current=[string](Get-FileDigest $path)
        if ($current -eq $item.before) {continue}
        if ($current -and $current -ne $item.after) {
            if (!$completed) {
                Write-Warning "回滚时保留与安装内容不同的文件 $path"
                continue
            }
            if ($item.key -notin @('config','helper','camera','flight','enabled')) {
                Write-Warning "保留安装后有变化的依赖 $($item.key)"
                continue
            }
            [void][IO.Directory]::CreateDirectory($recent)
            $copy="$recent\$($item.key)-$current.bak"
            Assert-RegularPath $copy
            if (![IO.File]::Exists($copy)) { [IO.File]::Copy($path,$copy) }
            if ((Get-FileDigest $copy) -ne $current) {throw '保留修改版失败，停止还原。'}
            Write-Host "已另存安装后修改的文件 $copy"
        }
        if ($item.before) {
            Write-Atomic $path ([IO.File]::ReadAllBytes("$backup\config.old")) $current
        } elseif ($current -and (Get-FileDigest $path) -eq $current) {
            [IO.File]::Delete($path)
        } elseif ($current) {
            throw "还原期间文件发生变化，保留安装记录 $path"
        }
    }
    # Only housekeeping files in the private data directory created by this install.
    foreach ($leaf in @('fp_capsule_session.txt','fp_capsule_original.txt','fp_flight_ok.txt','fp_guard_state.txt',
            'fp_helper_state.txt','fp_viewguard.enabled','fp_pico_start.txt','uevr_fp_status.txt','live_player_pos.txt',
            'comfort_status.txt','cmd.txt','fp_test_cmd.txt','fp_spectator_retry.txt')) {
        $path=Join-Path $dataDir $leaf
        if ([IO.File]::Exists($path)) { Assert-RegularPath $path; [IO.File]::Delete($path) }
    }
    foreach ($dir in @($Record.created | Sort-Object Length -Descending)) {
        if ($dirs[$dir] -and [IO.Directory]::Exists($dir) -and ![IO.Directory]::GetFileSystemEntries($dir).Length) {
            [IO.Directory]::Delete($dir,$false)
        }
    }
    [IO.File]::Delete($receipt)
    Write-Host "卸载完成。原有依赖及存档未动。备份位于 $backup"
}
function Install-Tour {
    Assert-Idle
    $created=@{}
    foreach ($item in $plan) {
        $dir=Split-Path $targets[$item.key]
        while (![IO.Directory]::Exists($dir)) {
            $created[$dir]=$true
            $dir=Split-Path $dir
        }
    }
    $id=[guid]::NewGuid().ToString('N')
    $backup="$homeDir\backups\$id"
    [void][IO.Directory]::CreateDirectory($backup)
    $config=@($plan | Where-Object key -eq 'config')
    if ($config.Count -and $config[0].before) {
        [IO.File]::Copy($targets.config,"$backup\config.old")
        if ((Get-FileDigest "$backup\config.old") -ne $config[0].before) {throw '配置已变化，取消写入。'}
    }
    $state=[pscustomobject]@{game=$game;vr=$vr;version=$catalog.version;id=$id;items=$plan.ToArray();created=@($created.Keys)}
    $json=$utf.GetBytes(($state | ConvertTo-Json -Depth 5))
    Write-Atomic "$backup\manifest.json" $json $null
    Write-Atomic $receipt $json $null
    try {
        foreach ($item in $plan) {
            $path=$targets[$item.key]
            [void][IO.Directory]::CreateDirectory((Split-Path $path))
            Write-Atomic $path $payload[$item.key] $item.before
            if ((Get-FileDigest $path) -ne $item.after) {throw "写入校验失败 $path"}
        }
        Write-Atomic "$backup\complete" $utf.GetBytes($id) $null
    } catch {
        $reason=$_
        Write-Warning '安装未完成，正在回滚。若文件被占用，请退出游戏后运行卸载还原。'
        Undo-Tour $state
        throw $reason
    }
    Write-Host '安装完成。连接 SteamVR，进入大雄宝殿站稳，再双击「2 启动观佛」。'
}
function Read-FlightSpeed($Path) {
    $text=$utf.GetString([IO.File]::ReadAllBytes($Path))
    $template=[IO.File]::ReadAllText("$PSScriptRoot\flight.txt")
    foreach ($speed in 350,910,1200) {
        if ($text.Equals($template.Replace('fly_speed=350',"fly_speed=$speed"),[StringComparison]::Ordinal)) {return $speed}
    }
    throw '飞行配置异常，请先卸载后重新安装。'
}
function Confirm-Tour($Record) {
    if (![IO.File]::Exists("$homeDir\backups\$($Record.id)\complete")) {throw '上次安装中断，请先卸载还原。'}
    Test-GameMods
    foreach ($item in $Record.items) {
        if ($item.key -notin @('helper','camera','enabled')) {continue}
        if ((Get-FileDigest $targets[$item.key]) -ne $item.after) {throw "安装文件已变化 $($item.key)"}
    }
    foreach ($group in $catalog.archives.psobject.Properties) {
        foreach ($entry in $group.Value.files.psobject.Properties) {
            if (!(Test-Dependency $entry.Name (Get-FileDigest $targets[$entry.Name]) $entry.Value)) {
                throw "依赖缺失或版本已变化 $($entry.Name)"
            }
        }
    }
    foreach ($key in 'flight','config') {
        if (![IO.File]::Exists($targets[$key])) {throw "缺少配置 $key"}
    }
    $null=Read-FlightSpeed $targets.flight
    $merged=Get-SettingsBytes $targets.config
    if ((Get-Digest $merged) -ne (Get-FileDigest $targets.config)) {throw 'UEVR 立体配置已变化，请核对后重新安装。'}
    Write-Host '安装文件检查完成。实际加载和头显画面需在游戏中确认。'
}

function Invoke-Tour {
    Assert-RegularPath $homeDir
    if ($Action -ne 'Uninstall') {
        foreach ($file in $catalog.payload.psobject.Properties) {
            if ((Get-FileDigest (Join-Path $package $file.Name)) -ne $file.Value) {throw "解压文件不完整或有变化 $($file.Name)"}
        }
    }
    if ([IO.File]::Exists($receipt)) {
        $state=Read-Receipt
        $game=$state.game
        $vr=$state.vr
        $targets=Get-Targets $game $vr
        if ($Action -eq 'Uninstall') { Undo-Tour $state; return }
        Show-Compatibility
        Confirm-Tour $state
        if ($Action -eq 'Play') { & "$PSScriptRoot\Flight.ps1" -GameDir $game -UevrDir $vr -DataDir $dataDir }
        else { Write-Host '已安装，无需重复安装。' }
        return
    }
    if ($Action -eq 'Uninstall') { Write-Host '当前用户没有安装记录，未修改文件。'; return }
    if ($Action -eq 'Play') { throw '请先双击「1 一键安装」。' }
    if ($Action -eq 'Install') { Assert-Idle }
    $game=Resolve-Game
    $vr="$homeDir\UEVR"
    if ($UevrDir) { $vr=(Get-Item -LiteralPath $UevrDir).FullName }
    elseif ([IO.Directory]::Exists("$package\UEVR")) { $vr="$package\UEVR" }
    elseif ($env:UEVR_INJECTOR -and [IO.File]::Exists($env:UEVR_INJECTOR)) { $vr=Split-Path $env:UEVR_INJECTOR }
    $targets=Get-Targets $game $vr
    if (!$UevrDir -and $vr -ne "$homeDir\UEVR") {
        foreach ($entry in $catalog.archives.UEVR.files.psobject.Properties) {
            if ((Get-FileDigest $targets[$entry.Name]) -ne $entry.Value) {
                Write-Host '外部 UEVR 与测试版本不一致，将使用独立副本。'
                $vr="$homeDir\UEVR"
                $targets=Get-Targets $game $vr
                break
            }
        }
    }
    $payload=@{}
    $plan=[Collections.Generic.List[object]]::new()
    Write-Host "游戏目录 $game"
    Show-Compatibility
    if (!(New-Plan)) {return}
    Write-Host "预计写入 $($plan.Count) 个文件。将备份并设置本游戏的 UEVR 配置。不会改动原画质、存档或 SteamVR 设置。"
    if ($Action -eq 'Install') { Install-Tour }
    else { Write-Host '只读预检完成。请退出游戏和注入器后运行一键安装。' }
}
$mutex=[Threading.Mutex]::new($false,'Local\WukongVRTour.Portable')
$owner=$false
try {
    try { $owner=$mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owner=$true }
    if (!$owner) {throw '已有安装器或观佛面板在运行，请使用原窗口。'}
    Invoke-Tour
} catch { Write-Host $_.Exception.Message -ForegroundColor Yellow; exit 1 }
finally { if ($owner) { $mutex.ReleaseMutex() }; $mutex.Dispose() }
