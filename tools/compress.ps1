# =============================================================================
#  tools\compress.ps1 —— 下载完成的视频交给 video_compressor 联动压缩（就地替换）
#
#  由 run_all.ps1 dot-source 使用。接口与 ITS ↔ 压缩器一致：POST /api/handoff 入队，
#  按 job_id 轮询 /api/handoff/<job_id> 取结果。
#  区别：settings_override.inplace=true —— 压缩器把产物写到同目录临时文件，
#  校验通过且压小了才原子替换原文件；位置/文件名保持不变，不进回收站、不搬家；
#  压不小/失败则原文件保持不动。
#
#  设计目标（用户要求）：
#    · 边下边压缩：run_all 里每个视频下载完成即提交，压缩与后续下载并行；
#    · 产物位置和原先保持一致：仍然是 <OutDir>\<画廊>\video_NN.mp4。
# =============================================================================

$script:CompressJobs = @()       # @{ JobId; Path }
$script:CompressorFlag = $null   # 本进程内缓存压缩器是否可用

function Get-CompressorBase {
    $u = [string]$Cfg['CompressorUrl']
    if (-not $u) { return '' }
    return $u.TrimEnd('/')
}

function Test-CompressorHealth {
    $base = Get-CompressorBase
    if (-not $base) { return $false }
    try {
        $h = Invoke-RestMethod -Uri ($base + '/api/health') -TimeoutSec 2
        return [bool]$h.ok
    } catch { return $false }
}

function Start-CompressorService {
    $dir = [string]$Cfg['CompressorDir']
    if (-not $dir) { return }
    $runner = Join-Path $dir 'web\run_web.py'
    if (-not [System.IO.File]::Exists($runner)) { return }
    $venvPy = Join-Path $dir 'web\backend\.venv\Scripts\python.exe'
    $py = if ([System.IO.File]::Exists($venvPy)) { $venvPy } else { 'python' }
    try {
        Start-Process -FilePath $py -ArgumentList @("`"$runner`"", '--no-browser') -WorkingDirectory $dir -WindowStyle Hidden | Out-Null
    } catch { return }
    for ($i = 0; $i -lt 40; $i++) {
        Start-Sleep -Milliseconds 500
        if (Test-CompressorHealth) { return }
    }
}

function Get-CompressorReady {
    if ($null -ne $script:CompressorFlag) { return $script:CompressorFlag }
    if (-not $Cfg['AutoCompress']) { $script:CompressorFlag = $false; return $false }
    if (Test-CompressorHealth) { $script:CompressorFlag = $true; return $true }
    if ($Cfg['AutoStartCompressor']) {
        Write-Host ("   [压缩] 压缩器未运行，尝试启动：{0}" -f $Cfg['CompressorDir']) -ForegroundColor DarkYellow
        Start-CompressorService
    }
    $script:CompressorFlag = Test-CompressorHealth
    if (-not $script:CompressorFlag) {
        Write-Host "   [压缩] 压缩器不可用（跳过联动压缩，视频保持原样）" -ForegroundColor Yellow
    }
    return $script:CompressorFlag
}

function Submit-CompressHandoff {
    param([string]$VideoPath)
    if (-not $Cfg['AutoCompress']) { return }
    if (-not [System.IO.File]::Exists($VideoPath)) { return }
    if (-not (Get-CompressorReady)) { return }
    $base = Get-CompressorBase
    if (-not $base) { return }
    $id = 'bdw-' + [guid]::NewGuid().ToString('N').Substring(0, 16)
    $size = (Get-Item -LiteralPath $VideoPath).Length
    $payload = @{
        job_id            = $id
        paths             = @($VideoPath)
        source_dir        = [string]$Cfg['OutDir']
        size              = [long]$size
        settings_override = @{ inplace = $true }
    } | ConvertTo-Json -Depth 6 -Compress
    $ok = $false
    try {
        $r = Invoke-WebRequest -Uri ($base + '/api/handoff') -Method Post -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($payload)) -TimeoutSec 15 -UseBasicParsing
        if ($r.StatusCode -eq 200 -or $r.StatusCode -eq 202) { $ok = $true }
    } catch {
        $resp = $_.Exception.Response
        if ($resp -and [int]$resp.StatusCode -eq 409) {
            $ok = $true   # 同一路径已在压缩队列里（active 去重）
        } else {
            Write-Host ("   [压缩] 提交失败：{0}" -f $_.Exception.Message) -ForegroundColor Yellow
        }
    }
    if ($ok) {
        $script:CompressJobs += @{ JobId = $id; Path = $VideoPath }
        Write-Host ("   [压缩] 已提交（就地压缩）: {0}" -f (Split-Path $VideoPath -Leaf)) -ForegroundColor DarkCyan
    }
}

function Format-CompressMb {
    param($n)
    if ($null -eq $n) { return '-' }
    return ('{0:N1} MB' -f ([double]$n / 1MB))
}

function Wait-CompressJobs {
    param([int]$TimeoutSec = 0)
    $jobs = @($script:CompressJobs)
    if ($jobs.Count -eq 0) { return }
    if ($TimeoutSec -le 0) {
        $TimeoutSec = [int]$Cfg['CompressorWaitSec']
        if ($TimeoutSec -le 0) { $TimeoutSec = 1800 }
    }
    $base = Get-CompressorBase
    $deadline = [DateTime]::Now.AddSeconds($TimeoutSec)
    Write-Host ("   [压缩] 等待 {0} 个压缩任务（最多 {1}s；压缩器串行处理）…" -f $jobs.Count, $TimeoutSec) -ForegroundColor DarkCyan
    $final = @{}
    $lastPrint = [DateTime]::MinValue
    while ($true) {
        $pending = @()
        foreach ($x in $jobs) {
            if ($final.ContainsKey($x.JobId)) { continue }
            try {
                $r = Invoke-RestMethod -Uri ($base + '/api/handoff/' + $x.JobId) -TimeoutSec 10
                $j = $r.job
                if ($j -and ($j.state -eq 'done' -or $j.state -eq 'failed' -or $j.state -eq 'canceled')) {
                    $final[$x.JobId] = $j
                } else { $pending += $x }
            } catch {
                $code = 0
                try { if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode } } catch { }
                if ($code -eq 404) {
                    # 压缩器队列里找不到这条 job（实测过：压缩器裁掉已完成记录会导致永久 404）。
                    # 不能死等到超时：记作 lost，让本批继续收尾，日志留提示。
                    $final[$x.JobId] = @{ state = 'lost'; error = '压缩器队列里找不到该任务（可能已完成但记录被裁掉）' }
                } else {
                    $pending += $x
                }
            }
        }
        if ($pending.Count -eq 0) { break }
        if ([DateTime]::Now -ge $deadline) { break }
        if (([DateTime]::Now - $lastPrint).TotalSeconds -ge 15) {
            $lastPrint = [DateTime]::Now
            Write-Host ("   .. 压缩队列：已完成 {0}/{1}，剩余 {2}" -f $final.Count, $jobs.Count, $pending.Count) -ForegroundColor DarkCyan
        }
        Start-Sleep -Seconds 2
    }
    # 结果汇总
    foreach ($x in $jobs) {
        $leaf = Split-Path $x.Path -Leaf
        $j = $final[$x.JobId]
        if (-not $j) {
            Write-Host ("   [压缩] 仍未完成: {0}（压缩器会继续处理）" -f $leaf) -ForegroundColor Yellow
            continue
        }
        if ($j.state -eq 'lost') {
            Write-Host ("   [压缩] 队列无记录（跳过等待）: {0}  {1}；文件可能已就地压完，可稍后在压缩器面板核对" -f $leaf, $j.error) -ForegroundColor Yellow
            continue
        }
        if ($j.state -ne 'done') {
            Write-Host ("   [压缩] 失败: {0}  state={1}  {2}" -f $leaf, $j.state, $j.error) -ForegroundColor Yellow
            continue
        }
        $r = $null
        if ($j.result -and @($j.result).Count -gt 0) { $r = $j.result[0] }
        if ($r) {
            if ($r.status -eq 'done') {
                Write-Host ("   [压缩] 完成 {0}: {1} -> {2}" -f $leaf, (Format-CompressMb $r.size), (Format-CompressMb $r.output_size)) -ForegroundColor Green
            } else {
                Write-Host ("   [压缩] 未压小 {0}: {1}" -f $leaf, $r.error_msg) -ForegroundColor DarkYellow
            }
        }
    }
    $script:CompressJobs = @()
}
