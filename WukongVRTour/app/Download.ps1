# Windows PowerShell 5.1. Validate every hop before following GitHub's asset redirect.
function Save-ReleaseAsset($Spec,$Path) {
    $uri=[uri]$Spec.url
    $timer=[Diagnostics.Stopwatch]::StartNew()
    $allowed=@('github.com','release-assets.githubusercontent.com','objects.githubusercontent.com','github-releases.githubusercontent.com')
    for ($hop=0; $hop -le 5; $hop++) {
        if (!$uri.IsAbsoluteUri -or $uri.Scheme -ne 'https' -or !$uri.IsDefaultPort -or $uri.UserInfo -or
            $uri.Host -notin $allowed -or (!$hop -and $uri.Host -ne 'github.com')) {
            throw '下载地址不属于受支持的 GitHub 发布渠道'
        }
        $req=[Net.HttpWebRequest]::Create($uri)
        $req.UserAgent="WukongVRTour/$($catalog.version)"
        $req.AllowAutoRedirect=$false
        $req.Timeout=30000
        $req.ReadWriteTimeout=30000
        try { $response=$req.GetResponse() }
        catch [Net.WebException] {
            $failure=$_.Exception
            if ($failure.Response) {
                $status=[int]$failure.Response.StatusCode
                $failure.Response.Dispose()
                throw "GitHub 返回 HTTP $status"
            }
            throw "连接 GitHub 失败 $($failure.Status)"
        }
        try {
            if ([int]$response.StatusCode -in 301,302,303,307,308) {
                $location=$response.Headers['Location']
                if (!$location) { throw '下载跳转缺少地址' }
                $uri=[uri]::new($uri,$location)
                continue
            }
            if ([int]$response.StatusCode -ne 200 -or
                ($response.ContentLength -ge 0 -and $response.ContentLength -ne $Spec.size)) {
                throw '下载响应或文件大小与指定版本不符'
            }
            $stream=$response.GetResponseStream()
            $output=[IO.File]::Open($Path,'CreateNew','Write','None')
            try {
                $buffer=[byte[]]::new(65536)
                $total=0
                $lastReport=0
                while (($count=$stream.Read($buffer,0,$buffer.Length)) -gt 0) {
                    $total+=$count
                    if ($total -gt $Spec.size) { throw '下载文件超过预期大小' }
                    if ($timer.Elapsed.TotalMinutes -gt 30) { throw '下载超时' }
                    $output.Write($buffer,0,$count)
                    if ($timer.Elapsed.TotalSeconds -ge $lastReport+5) {
                        Write-Host ('  {0:N1} / {1:N1} MiB' -f ($total/1MB),($Spec.size/1MB))
                        $lastReport=$timer.Elapsed.TotalSeconds
                    }
                }
                if ($total -ne $Spec.size) { throw '下载未完成' }
            } finally { $output.Dispose() }
            return
        } finally { $response.Dispose() }
    }
    throw 'GitHub 跳转次数过多'
}

function Get-ReleaseZip($Spec,$Label,$Path) {
    Assert-RegularPath $Path
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    [Net.ServicePointManager]::SecurityProtocol=[Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    for ($attempt=1; $attempt -le 2; $attempt++) {
        $temp="$Path.$([guid]::NewGuid().ToString('N')).part"
        try {
            Write-Host ("正在从 GitHub 下载 {0}（{1:N1} MiB）" -f $Label,($Spec.size/1MB))
            Save-ReleaseAsset $Spec $temp
            if ((Get-FileDigest $temp) -ne $Spec.hash) {throw 'SHA-256 校验失败'}
            if ([IO.File]::Exists($Path)) {
                [IO.File]::Replace($temp,$Path,[Management.Automation.Language.NullString]::Value)
            } else { [IO.File]::Move($temp,$Path) }
            Write-Host "$Label 校验通过。"
            return $Path
        } catch {
            if ($attempt -eq 2) {
                throw "$Label 下载失败（$($_.Exception.Message)）。未写入游戏。可重新运行一键安装，或打开「下载依赖.html」手动下载原始 ZIP 放入「依赖包」。"
            }
            Write-Host '下载未成功，稍后自动重试一次。'
            Start-Sleep -Seconds 2
        } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
    }
}
