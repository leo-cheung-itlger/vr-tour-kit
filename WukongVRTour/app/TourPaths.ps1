function Find-TourGame($Root) {
    if (!$Root) {
        $Root = Get-ItemPropertyValue -LiteralPath 'HKCU:\Software\Valve\Steam' -Name SteamPath
    }
    $libraries = @($Root)
    $vdf = Join-Path $Root 'steamapps\libraryfolders.vdf'
    if ([IO.File]::Exists($vdf)) {
        foreach ($m in [regex]::Matches([IO.File]::ReadAllText($vdf),'(?im)^\s*"(?:path|\d+)"\s*"([^"]+)"')) {
            $libraries += $m.Groups[1].Value.Replace('\\','\')
        }
    }
    foreach ($lib in ($libraries | Select-Object -Unique)) {
        $apps = Join-Path $lib 'steamapps'
        $acf = Join-Path $apps 'appmanifest_2358720.acf'
        if (![IO.File]::Exists($acf)) { continue }
        if ([IO.File]::ReadAllText($acf) -match '"installdir"\s*"([^"\\/:]+)"') {
            $dir = Join-Path $apps "common\$($Matches[1])"
            if ([IO.File]::Exists((Join-Path $dir $gameExe))) {
                (Get-Item -LiteralPath $dir).FullName
            }
        }
    }
}
