[CmdletBinding()]
param(
    [switch]$FullRebuild,
    [switch]$Scheduled
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:Root = $PSScriptRoot
$script:DataPath = Join-Path $script:Root 'data.json'
$script:HtmlPath = Join-Path $script:Root 'index.html'
$script:TplPath = Join-Path $script:Root 'extension\media\template.html'
$script:LogDir = Join-Path $script:Root 'logs'
$script:LogPath = Join-Path $script:LogDir 'run.log'
$script:ApiUrl = 'https://api.trae.cn/trae/api/v1/pay/query_user_usage_group_by_session'
$script:FirstUseDate = '2026-09-10'
$script:CreditToCny = 0.025
$script:Cache06Data = Join-Path (Split-Path -Parent $script:Root) '06#token tracker\data.json'
$script:Cst = [TimeSpan]::FromHours(8)
$script:Inv = [System.Globalization.CultureInfo]::InvariantCulture
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# Trae 登录态解密的固定密钥表（与客户端一致）
$script:Nme = [byte[]](82,9,106,213,48,54,165,56,191,64,163,158,129,243,215,251,124,227,57,130,155,47,255,135,52,142,67,68,196,222,233,203,84,123,148,50,166,194,35,61,238,76,149,11,66,250,195,78,8,46,161,102,40,217,36,178,118,91,162,73,109,139,209,37)
$script:Lme = [byte[]](31,221,168,51,136,7,199,49,177,18,16,89,39,128,236,95,96,81,127,169,25,181,74,13,45,229,122,159,147,201,156,239,160,224,59,77,174,42,245,176,200,235,187,60,131,83,153,97,23,43,4,126,186,119,214,38,225,105,20,99,85,33,12,125)

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch { }

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '[{0}] [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    try {
        Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8
    } catch { }
    if (-not $Scheduled) { Write-Host $line }
}

function Get-Sha512 {
    param([byte[]]$Data)
    $sha = [System.Security.Cryptography.SHA512]::Create()
    try { return $sha.ComputeHash($Data) } finally { $sha.Dispose() }
}

function Compare-Bytes {
    param([byte[]]$A, [byte[]]$B)
    if ($A.Length -ne $B.Length) { return $false }
    for ($i = 0; $i -lt $A.Length; $i++) {
        if ($A[$i] -ne $B[$i]) { return $false }
    }
    return $true
}

function ConvertFrom-TraeBlob {
    param([byte[]]$Blob)
    $header = [byte[]](116,99,5,16,0,0)
    if ($Blob.Length -lt 100) { throw '登录态数据长度异常' }
    for ($i = 0; $i -lt 6; $i++) {
        if ($Blob[$i] -ne $header[$i]) { throw '登录态格式已变化（header 不匹配），请更新脚本' }
    }
    $r = New-Object byte[] 32
    [Array]::Copy($Blob, 6, $r, 0, 32)
    $a = New-Object byte[] 64
    for ($i = 0; $i -lt 64; $i++) { $a[$i] = $script:Nme[$i] -bxor $script:Lme[$i] }
    $n = New-Object byte[] 128
    [Array]::Copy((Get-Sha512 $r), 0, $n, 0, 64)
    [Array]::Copy($a, 0, $n, 64, 64)
    $buf = New-Object byte[] 128
    [Array]::Copy((Get-Sha512 $n), 0, $buf, 0, 64)
    [Array]::Copy($n, 64, $buf, 64, 64)
    $key = New-Object byte[] 16
    $iv = New-Object byte[] 16
    [Array]::Copy($buf, 0, $key, 0, 16)
    [Array]::Copy($buf, 16, $iv, 0, 16)

    $ctLen = $Blob.Length - 38
    $ct = New-Object byte[] $ctLen
    [Array]::Copy($Blob, 38, $ct, 0, $ctLen)

    $aes = [System.Security.Cryptography.Aes]::Create()
    try {
        $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
        $aes.Padding = [System.Security.Cryptography.PaddingMode]::None
        $aes.Key = $key
        $aes.IV = $iv
        $dec = $aes.CreateDecryptor()
        try {
            $pt = $dec.TransformFinalBlock($ct, 0, $ct.Length)
        } finally {
            $dec.Dispose()
        }
    } finally {
        $aes.Dispose()
    }

    $pad = [int]$pt[$pt.Length - 1]
    if ($pad -lt 1 -or $pad -gt 16 -or $pad -gt $pt.Length) { throw '登录态解密填充异常' }
    $bodyLen = $pt.Length - $pad
    if ($bodyLen -lt 65) { throw '登录态解密长度异常' }
    $body = New-Object byte[] $bodyLen
    [Array]::Copy($pt, 0, $body, 0, $bodyLen)

    $expect = New-Object byte[] 64
    [Array]::Copy($body, 0, $expect, 0, 64)
    $payload = New-Object byte[] ($bodyLen - 64)
    [Array]::Copy($body, 64, $payload, 0, $payload.Length)
    if (-not (Compare-Bytes $expect (Get-Sha512 $payload))) { throw '登录态校验失败（Trae 可能升级了加密格式）' }
    return [System.Text.Encoding]::UTF8.GetString($payload)
}

function Get-TraeToken {
    $path = Join-Path $env:APPDATA 'Trae CN\User\globalStorage\storage.json'
    if (-not (Test-Path -LiteralPath $path)) { throw "未找到 Trae 登录态文件：$path" }
    $raw = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
    $obj = $raw | ConvertFrom-Json
    $prop = $obj.PSObject.Properties['iCubeAuthInfo://icube.cloudide']
    if ($null -eq $prop -or [string]::IsNullOrWhiteSpace([string]$prop.Value)) {
        throw '登录态中缺少 iCubeAuthInfo://icube.cloudide，请先登录 Trae CN'
    }
    $blob = [Convert]::FromBase64String([string]$prop.Value)
    $user = (ConvertFrom-TraeBlob $blob) | ConvertFrom-Json
    $token = [string]$user.token
    if ([string]::IsNullOrWhiteSpace($token)) { throw '登录态解密后未找到 token，请重新登录 Trae CN' }
    return $token
}

function Invoke-TraeApi {
    param([string]$Token, [hashtable]$Payload)
    $json = $Payload | ConvertTo-Json -Compress
    $body = [System.Text.Encoding]::UTF8.GetBytes($json)
    $headers = @{
        'Authorization' = 'Cloud-IDE-JWT ' + $Token
        'X-User-Region' = 'CN'
    }
    # PS5 对没有声明 charset 的响应默认按 ISO-8859-1 解码，中文预览会乱码；这里按原始 UTF-8 字节解码
    $resp = Invoke-WebRequest -Uri $script:ApiUrl -Method Post -Headers $headers -ContentType 'application/json; charset=utf-8' -Body $body -TimeoutSec 60 -UseBasicParsing
    $ms = New-Object System.IO.MemoryStream
    $stream = $resp.RawContentStream
    $stream.Position = 0
    $stream.CopyTo($ms)
    $text = [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
    return $text | ConvertFrom-Json
}

function Get-UsageRows {
    param([string]$Token, [long]$StartTime, [long]$EndTime)
    $all = New-Object System.Collections.ArrayList
    $page = 1
    while ($page -le 500) {
        $payload = @{
            start_time = $StartTime
            end_time = $EndTime
            page_size = 20
            page_num = $page
            usage_type = @(7)
        }
        $resp = $null
        $lastErr = $null
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            try {
                $resp = Invoke-TraeApi -Token $Token -Payload $payload
                $lastErr = $null
                break
            } catch {
                $lastErr = $_
                if ($attempt -lt 3) { Start-Sleep -Seconds 2 }
            }
        }
        if ($null -ne $lastErr) { throw $lastErr }

        $total = 0
        if ($null -ne $resp.PSObject.Properties['total']) { $total = [int]$resp.total }
        $chunk = @()
        if ($null -ne $resp.PSObject.Properties['user_usage_group_by_sessions']) {
            $chunk = @($resp.user_usage_group_by_sessions)
        }
        if ($chunk.Count -gt 0) { [void]$all.AddRange($chunk) }
        Write-Log ('第 {0} 页：{1} 条，累计 {2}/{3}' -f $page, $chunk.Count, $all.Count, $total)
        if ($chunk.Count -eq 0 -or $all.Count -ge $total) { break }
        $page++
    }
    return $all
}

function ConvertTo-CstDate {
    param([long]$Epoch)
    return [DateTimeOffset]::FromUnixTimeSeconds($Epoch).ToOffset($script:Cst).ToString('yyyy-MM-dd')
}

function Get-ModelLabel {
    param($Row)
    $name = [string]$Row.model_name
    if (-not [string]::IsNullOrWhiteSpace($name)) { return $name.Trim() }
    $mode = [string]$Row.mode
    if ($mode -eq 'Auto') { return 'Auto（自动选择）' }
    return '未标注模型'
}

function Add-RowsToAgg {
    param($Rows, [hashtable]$Agg)
    foreach ($r in $Rows) {
        if ($null -eq $r) { continue }
        $t = 0L
        try { $t = [long]$r.usage_time } catch { continue }
        if ($t -le 0) { continue }
        $date = ConvertTo-CstDate $t
        $credits = 0.0
        if ($null -ne $r.credits_float) { $credits = [double]$r.credits_float }
        $cost = 0.0
        if ($null -ne $r.cost_money_float) { $cost = [double]$r.cost_money_float }
        $sid = [string]$r.session_id
        $model = Get-ModelLabel $r
        $tok = 0L; $inp = 0L; $outp = 0L; $crd = 0L; $cwr = 0L
        if ($null -ne $r.tokens) { try { $tok = [long]$r.tokens } catch { } }
        if ($null -ne $r.input) { try { $inp = [long]$r.input } catch { } }
        if ($null -ne $r.output) { try { $outp = [long]$r.output } catch { } }
        if ($null -ne $r.cache_read) { try { $crd = [long]$r.cache_read } catch { } }
        if ($null -ne $r.cache_creation) { try { $cwr = [long]$r.cache_creation } catch { } }
        $hasTok = ($tok -gt 0)

        if (-not $Agg.ContainsKey($date)) {
            $Agg[$date] = @{
                credits = 0.0
                cost = 0.0
                tokens = 0L
                input = 0L
                output = 0L
                cache_read = 0L
                cache_creation = 0L
                token_requests = 0
                sessions = New-Object 'System.Collections.Generic.HashSet[string]'
                models = @{}
            }
        }
        $d = $Agg[$date]
        $d.credits += $credits
        $d.cost += $cost
        $d.tokens += $tok
        $d.input += $inp
        $d.output += $outp
        $d.cache_read += $crd
        $d.cache_creation += $cwr
        if ($hasTok) { $d.token_requests += 1 }
        if ($sid) { [void]$d.sessions.Add($sid) }

        if (-not $d.models.ContainsKey($model)) {
            $d.models[$model] = @{
                credits = 0.0
                cost = 0.0
                tokens = 0L
                input = 0L
                output = 0L
                cache_read = 0L
                cache_creation = 0L
                token_requests = 0
                sessions = New-Object 'System.Collections.Generic.HashSet[string]'
            }
        }
        $m = $d.models[$model]
        $m.credits += $credits
        $m.cost += $cost
        $m.tokens += $tok
        $m.input += $inp
        $m.output += $outp
        $m.cache_read += $crd
        $m.cache_creation += $cwr
        if ($hasTok) { $m.token_requests += 1 }
        if ($sid) { [void]$m.sessions.Add($sid) }
    }
}

function Convert-AggToDays {
    param([hashtable]$Agg)
    $out = @{}
    foreach ($date in $Agg.Keys) {
        $d = $Agg[$date]
        $models = @{}
        foreach ($mn in $d.models.Keys) {
            $m = $d.models[$mn]
            $models[$mn] = @{
                credits = [Math]::Round($m.credits, 4)
                cost = [Math]::Round($m.cost, 4)
                tokens = [long]$m.tokens
                input = [long]$m.input
                output = [long]$m.output
                cache_read = [long]$m.cache_read
                cache_creation = [long]$m.cache_creation
                token_requests = [int]$m.token_requests
                sessions = $m.sessions.Count
            }
        }
        $out[$date] = @{
            credits = [Math]::Round($d.credits, 4)
            cost = [Math]::Round($d.cost, 4)
            tokens = [long]$d.tokens
            input = [long]$d.input
            output = [long]$d.output
            cache_read = [long]$d.cache_read
            cache_creation = [long]$d.cache_creation
            token_requests = [int]$d.token_requests
            sessions = $d.sessions.Count
            models = $models
        }
    }
    return $out
}

function ConvertFrom-ExistingDays {
    param($OldData)
    $result = @{}
    if ($null -eq $OldData) { return $result }
    if ($null -eq $OldData.PSObject.Properties['days']) { return $result }
    foreach ($p in $OldData.days.PSObject.Properties) {
        $v = $p.Value
        $models = @{}
        if ($null -ne $v.PSObject.Properties['models']) {
            foreach ($mp in $v.models.PSObject.Properties) {
                $mt = 0L; $mcr = 0L; $minp = 0L; $mout = 0L; $mcw = 0L; $mtr = 0
                if ($null -ne $mp.Value.PSObject.Properties['tokens']) { $mt = [long]$mp.Value.tokens }
                if ($null -ne $mp.Value.PSObject.Properties['input']) { $minp = [long]$mp.Value.input }
                if ($null -ne $mp.Value.PSObject.Properties['output']) { $mout = [long]$mp.Value.output }
                if ($null -ne $mp.Value.PSObject.Properties['cache_read']) { $mcr = [long]$mp.Value.cache_read }
                if ($null -ne $mp.Value.PSObject.Properties['cache_creation']) { $mcw = [long]$mp.Value.cache_creation }
                if ($null -ne $mp.Value.PSObject.Properties['token_requests']) { $mtr = [int]$mp.Value.token_requests }
                $models[$mp.Name] = @{
                    credits = [Math]::Round([double]$mp.Value.credits, 4)
                    cost = [Math]::Round([double]$mp.Value.cost, 4)
                    tokens = $mt
                    input = $minp
                    output = $mout
                    cache_read = $mcr
                    cache_creation = $mcw
                    token_requests = $mtr
                    sessions = [int]$mp.Value.sessions
                }
            }
        }
        $dt = 0L; $dcr = 0L; $dinp = 0L; $dout = 0L; $dcw = 0L; $dtr = 0
        if ($null -ne $v.PSObject.Properties['tokens']) { $dt = [long]$v.tokens }
        if ($null -ne $v.PSObject.Properties['input']) { $dinp = [long]$v.input }
        if ($null -ne $v.PSObject.Properties['output']) { $dout = [long]$v.output }
        if ($null -ne $v.PSObject.Properties['cache_read']) { $dcr = [long]$v.cache_read }
        if ($null -ne $v.PSObject.Properties['cache_creation']) { $dcw = [long]$v.cache_creation }
        if ($null -ne $v.PSObject.Properties['token_requests']) { $dtr = [int]$v.token_requests }
        $result[$p.Name] = @{
            credits = [Math]::Round([double]$v.credits, 4)
            cost = [Math]::Round([double]$v.cost, 4)
            tokens = $dt
            input = $dinp
            output = $dout
            cache_read = $dcr
            cache_creation = $dcw
            token_requests = $dtr
            sessions = [int]$v.sessions
            models = $models
        }
    }
    return $result
}

function Get-LogCutoff {
    # 保留全部历史明细（从首次使用日起），与每日汇总一样完整，不再只留近 7 天
    return [datetime]::ParseExact($script:FirstUseDate, 'yyyy-MM-dd', $script:Inv)
}

function Get-UsageLogs {
    param($Rows, [datetime]$Cutoff)
    $list = New-Object System.Collections.ArrayList
    foreach ($r in $Rows) {
        if ($null -eq $r) { continue }
        $t = 0L
        try { $t = [long]$r.usage_time } catch { continue }
        if ($t -le 0) { continue }
        $dto = [DateTimeOffset]::FromUnixTimeSeconds($t).ToOffset($script:Cst)
        if ($dto.DateTime -lt $Cutoff) { continue }
        $credits = 0.0
        if ($null -ne $r.credits_float) { $credits = [double]$r.credits_float }
        $cost = 0.0
        if ($null -ne $r.cost_money_float) { $cost = [double]$r.cost_money_float }
        $tok = $null; $inp = $null; $outp = $null; $crd = $null; $cwr = $null
        if ($null -ne $r.tokens) { try { $tok = [long]$r.tokens; $inp = [long]$r.input; $outp = [long]$r.output; $crd = [long]$r.cache_read; $cwr = [long]$r.cache_creation } catch { } }
        [void]$list.Add([ordered]@{
            time = $dto.ToString('yyyy-MM-dd HH:mm:ss')
            agent = 'Trae'
            model = Get-ModelLabel $r
            task = [string]$r.user_input_preview
            tokens = $tok
            input = $inp
            output = $outp
            cache_read = $crd
            cache_creation = $cwr
            credits = [Math]::Round($credits, 4)
            cost_cny = [Math]::Round($cost, 4)
            latency_ms = $null
            sid = [string]$r.session_id
        })
    }
    return $list
}

function Merge-UsageLogs {
    param($OldLogs, $NewLogs, [datetime]$Cutoff)
    $map = @{}
    foreach ($l in (@($NewLogs) + @($OldLogs))) {
        if ($null -eq $l) { continue }
        $time = [string]$l.time
        if ([string]::IsNullOrWhiteSpace($time)) { continue }
        try {
            if ([datetime]::ParseExact($time, 'yyyy-MM-dd HH:mm:ss', $script:Inv) -lt $Cutoff) { continue }
        } catch { continue }
        $sid = ''
        if ($l -is [System.Collections.IDictionary]) {
            if ($l.Contains('sid')) { $sid = [string]$l['sid'] }
        } elseif ($null -ne $l.PSObject.Properties['sid']) { $sid = [string]$l.sid }
        $tok = $null; $inp = $null; $outp = $null; $crd = $null; $cwr = $null
        if ($l -is [System.Collections.IDictionary]) {
            if ($l.Contains('tokens')) { $tok = $l['tokens'] }
            if ($l.Contains('input')) { $inp = $l['input'] }
            if ($l.Contains('output')) { $outp = $l['output'] }
            if ($l.Contains('cache_read')) { $crd = $l['cache_read'] }
            if ($l.Contains('cache_creation')) { $cwr = $l['cache_creation'] }
        } else {
            if ($null -ne $l.PSObject.Properties['tokens']) { $tok = $l.tokens }
            if ($null -ne $l.PSObject.Properties['input']) { $inp = $l.input }
            if ($null -ne $l.PSObject.Properties['output']) { $outp = $l.output }
            if ($null -ne $l.PSObject.Properties['cache_read']) { $crd = $l.cache_read }
            if ($null -ne $l.PSObject.Properties['cache_creation']) { $cwr = $l.cache_creation }
        }
        # 同一消息（sid）的消耗可能随生成继续变化，按 sid 覆盖旧值，避免日志里出现重复行
        if ($sid) {
            $key = 'sid:' + $sid
        } else {
            $key = $time + '|' + [string]$l.model + '|' + [string]$l.credits + '|' + [string]$l.cost_cny
        }
        if (-not $map.ContainsKey($key)) {
            $map[$key] = [ordered]@{
                time = $time
                agent = 'Trae'
                model = [string]$l.model
                task = [string]$l.task
                tokens = $tok
                input = $inp
                output = $outp
                cache_read = $crd
                cache_creation = $cwr
                credits = $l.credits
                cost_cny = $l.cost_cny
                latency_ms = $null
                sid = $sid
            }
        }
    }
    $out = @($map.Values | Sort-Object { $_.time } -Descending)
    if ($out.Count -gt 5000) { $out = @($out[0..4999]) }
    return $out
}

function Get-LocalCacheSnapshot {
    # 本机 Codex/Claude 会话的缓存命中（近 7 天），用于没有 06 汇总时的兜底
    param([datetime]$Cutoff)
    $read = 0L
    $prompt = 0L

    $codexRoot = Join-Path $env:USERPROFILE '.codex\sessions'
    if (Test-Path -LiteralPath $codexRoot) {
        $files = @(Get-ChildItem -LiteralPath $codexRoot -Recurse -Filter '*.jsonl' -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -ge $Cutoff.AddDays(-1) })
        foreach ($f in $files) {
            $fs = $null
            try { $fs = [System.IO.File]::Open($f.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite) } catch { continue }
            try {
                $reader = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
                try {
                    while ($true) {
                        $line = $reader.ReadLine()
                        if ($null -eq $line) { break }
                        if ($line.IndexOf('"token_usage_record"', [StringComparison]::Ordinal) -lt 0) { continue }
                        $o = $null
                        try { $o = $line | ConvertFrom-Json } catch { continue }
                        if ($o.type -ne 'token_usage_record' -or $null -eq $o.payload) { continue }
                        $ts = $null
                        try { $ts = [DateTimeOffset]::Parse([string]$o.timestamp).ToOffset($script:Cst).DateTime } catch { continue }
                        if ($ts -lt $Cutoff) { continue }
                        $u = $o.payload.usage
                        if ($null -eq $u) { continue }
                        $inp = 0L; $cached = 0L
                        if ($null -ne $u.input_tokens) { $inp = [long]$u.input_tokens }
                        if ($null -ne $u.cached_input_tokens) { $cached = [long]$u.cached_input_tokens }
                        $prompt += $inp
                        $read += $cached
                    }
                } finally { $reader.Dispose() }
            } finally { if ($null -ne $fs) { $fs.Dispose() } }
        }
    }

    $claudeRoot = Join-Path $env:USERPROFILE '.claude\projects'
    if (Test-Path -LiteralPath $claudeRoot) {
        $files = @(Get-ChildItem -LiteralPath $claudeRoot -Recurse -Filter '*.jsonl' -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -ge $Cutoff.AddDays(-1) })
        foreach ($f in $files) {
            $seen = New-Object 'System.Collections.Generic.HashSet[string]'
            $fs = $null
            try { $fs = [System.IO.File]::Open($f.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite) } catch { continue }
            try {
                $reader = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
                try {
                    while ($true) {
                        $line = $reader.ReadLine()
                        if ($null -eq $line) { break }
                        if ($line.IndexOf('"type":"assistant"', [StringComparison]::Ordinal) -lt 0) { continue }
                        $o = $null
                        try { $o = $line | ConvertFrom-Json } catch { continue }
                        if ($o.type -ne 'assistant' -or $null -eq $o.message) { continue }
                        $ts = $null
                        try { $ts = [DateTimeOffset]::Parse([string]$o.timestamp).ToOffset($script:Cst).DateTime } catch { continue }
                        if ($ts -lt $Cutoff) { continue }
                        $mid = [string]$o.message.id
                        if ([string]::IsNullOrWhiteSpace($mid)) { $mid = [string]$o.uuid }
                        if ($mid -and -not $seen.Add($mid)) { continue }
                        $u = $o.message.usage
                        if ($null -eq $u) { continue }
                        $inp = 0L; $cr = 0L; $cc = 0L
                        if ($null -ne $u.input_tokens) { $inp = [long]$u.input_tokens }
                        if ($null -ne $u.cache_read_input_tokens) { $cr = [long]$u.cache_read_input_tokens }
                        if ($null -ne $u.cache_creation_input_tokens) { $cc = [long]$u.cache_creation_input_tokens }
                        $prompt += $inp + $cr + $cc
                        $read += $cr
                    }
                } finally { $reader.Dispose() }
            } finally { if ($null -ne $fs) { $fs.Dispose() } }
        }
    }

    if ($prompt -le 0) { return $null }
    $now = ([DateTimeOffset]::UtcNow.ToOffset($script:Cst)).ToString('yyyy-MM-dd HH:mm:ss')
    return @{ read = $read; prompt = $prompt; generated_at = $now; source = 'local-7d' }
}

function Get-CacheSnapshot {
    param([string]$Path)
    $snap = $null
    if (Test-Path -LiteralPath $Path) {
        try {
            $o = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            $m = $o.meta
            if ($null -ne $m) {
                $read = 0L
                $prompt = 0L
                if ($null -ne $m.PSObject.Properties['cache_read']) { $read = [long]$m.cache_read }
                if ($null -ne $m.PSObject.Properties['cache_prompt']) { $prompt = [long]$m.cache_prompt }
                if ($prompt -gt 0) {
                    $gen = ''
                    if ($null -ne $m.PSObject.Properties['generated_at']) { $gen = [string]$m.generated_at }
                    $snap = @{ read = $read; prompt = $prompt; generated_at = $gen; source = 'token-tracker' }
                }
            }
        } catch { }
    }

    $fresh = $false
    if ($null -ne $snap -and -not [string]::IsNullOrWhiteSpace([string]$snap.generated_at)) {
        try {
            $fresh = (((Get-Date) - [datetime]::ParseExact([string]$snap.generated_at, 'yyyy-MM-dd HH:mm:ss', $script:Inv)).TotalHours -le 48)
        } catch { }
    }
    if ($fresh) { return $snap }

    $local = Get-LocalCacheSnapshot -Cutoff ((Get-Date).Date.AddDays(-6))
    if ($null -ne $local) { return $local }
    return $snap
}

function Build-Data {
    param(
        [hashtable]$DaysMap,
        [string]$GeneratedAt,
        $LastSuccess,
        $LastError,
        [string]$LastAttempt,
        $Cache = $null,
        $Logs = $null
    )
    $keys = @($DaysMap.Keys | Sort-Object)
    $totalCredits = 0.0
    $totalCost = 0.0
    $totalSessions = 0
    $activeDays = 0
    $maxDay = $null
    $modelTotals = @{}
    $orderedDays = [ordered]@{}

    foreach ($k in $keys) {
        $d = $DaysMap[$k]
        $orderedDays[$k] = $d
        $c = [double]$d.credits
        if ($c -gt 0) { $activeDays++ }
        $totalCredits += $c
        $totalCost += [double]$d.cost
        $totalSessions += [int]$d.sessions
        if ($null -eq $maxDay -or $c -gt [double]$maxDay.credits) {
            $maxDay = @{ date = $k; credits = [Math]::Round($c, 4); cost = [Math]::Round([double]$d.cost, 4) }
        }
        foreach ($mn in $d.models.Keys) {
            if (-not $modelTotals.ContainsKey($mn)) {
                $modelTotals[$mn] = @{ credits = 0.0; cost = 0.0; sessions = 0 }
            }
            $modelTotals[$mn].credits += [double]$d.models[$mn].credits
            $modelTotals[$mn].cost += [double]$d.models[$mn].cost
            $modelTotals[$mn].sessions += [int]$d.models[$mn].sessions
        }
    }

    $modelsOut = @{}
    foreach ($mn in $modelTotals.Keys) {
        $modelsOut[$mn] = @{
            credits = [Math]::Round($modelTotals[$mn].credits, 4)
            cost = [Math]::Round($modelTotals[$mn].cost, 4)
            sessions = [int]$modelTotals[$mn].sessions
        }
    }

    $avg = 0.0
    if ($activeDays -gt 0) { $avg = [Math]::Round($totalCredits / $activeDays, 4) }
    $today = ([DateTimeOffset]::UtcNow.ToOffset($script:Cst)).ToString('yyyy-MM-dd')

    $meta = [ordered]@{
        version = 1
        generated_at = $GeneratedAt
        first_use_date = $script:FirstUseDate
        credit_to_cny = $script:CreditToCny
        range_start = $script:FirstUseDate
        range_end = $today
        active_days = $activeDays
        total_credits = [Math]::Round($totalCredits, 4)
        total_cost = [Math]::Round($totalCost, 4)
        total_sessions = $totalSessions
        avg_daily_credits = $avg
        max_day = $maxDay
        models = $modelsOut
        cache = $Cache
        last_success = $LastSuccess
        last_error = $LastError
        last_attempt = $LastAttempt
    }
    return [ordered]@{ meta = $meta; days = $orderedDays; logs = @($Logs) }
}

function Save-Data {
    param($Data)
    $json = $Data | ConvertTo-Json -Depth 12
    [System.IO.File]::WriteAllText($script:DataPath, $json, $script:Utf8NoBom)
}

function Write-Dashboard {
    param($Data)
    if (-not (Test-Path -LiteralPath $script:TplPath)) { throw "缺少模板文件：$($script:TplPath)" }
    $tpl = [System.IO.File]::ReadAllText($script:TplPath, [System.Text.Encoding]::UTF8)
    $json = $Data | ConvertTo-Json -Depth 12 -Compress
    $json = $json.Replace('<', '\u003c')
    $json = $json.Replace([string][char]0x2028, '\u2028').Replace([string][char]0x2029, '\u2029')
    $html = $tpl.Replace('/*__DATA__*/', $json)
    [System.IO.File]::WriteAllText($script:HtmlPath, $html, $script:Utf8NoBom)
}

# ---------------- 新计费通道补充采集 ----------------
# 客户端新版本把每条消息的消耗放到新服务上：get_session_usage 按「用户消息 ID」查单条积分；
# 旧账单接口 query_user_usage_group_by_session 在 2026-12-22 16:56 之后不再返回新记录。
# 这里从 Trae 渲染日志里提取用户消息 ID，查新接口补齐，结果写入缓存，日志被清理后也能保留。
$script:CommercialBase = 'https://trae-api-cn.mchost.guru'
$script:TraeLogsRoot = Join-Path $env:APPDATA 'Trae CN\logs'
$script:SessionUsageCachePath = Join-Path $script:LogDir 'session_usage_cache.json'

function Invoke-CommercialApi {
    param([string]$Token, [string]$Path, [hashtable]$Body)
    $json = $Body | ConvertTo-Json -Compress -Depth 6
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $headers = @{
        'Authorization' = 'Cloud-IDE-JWT ' + $Token
        'X-User-Region' = 'CN'
    }
    $resp = Invoke-WebRequest -Uri ($script:CommercialBase + $Path) -Method Post -Headers $headers -ContentType 'application/json; charset=utf-8' -Body $bytes -TimeoutSec 30 -UseBasicParsing
    $ms = New-Object System.IO.MemoryStream
    $stream = $resp.RawContentStream
    $stream.Position = 0
    $stream.CopyTo($ms)
    $text = [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
    return $text | ConvertFrom-Json
}

function Get-SessionUsageCache {
    $empty = @{ messages = @{} }
    if (-not (Test-Path -LiteralPath $script:SessionUsageCachePath)) { return $empty }
    try {
        $obj = [System.IO.File]::ReadAllText($script:SessionUsageCachePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $map = @{}
        if ($null -ne $obj.PSObject.Properties['messages']) {
            foreach ($p in $obj.messages.PSObject.Properties) {
                $v = $p.Value
                $tries = 0
                if ($null -ne $v.PSObject.Properties['tries']) { $tries = [int]$v.tries }
                $tokFetched = 0
                if ($null -ne $v.PSObject.Properties['tok_fetched']) { $tokFetched = [int]$v.tok_fetched }
                $inTok = 0L; $outTok = 0L; $cacheTok = 0L; $cacheCreate = 0L
                if ($null -ne $v.PSObject.Properties['in_tok']) { $inTok = [long]$v.in_tok }
                if ($null -ne $v.PSObject.Properties['out_tok']) { $outTok = [long]$v.out_tok }
                if ($null -ne $v.PSObject.Properties['cache_tok']) { $cacheTok = [long]$v.cache_tok }
                if ($null -ne $v.PSObject.Properties['cache_create']) { $cacheCreate = [long]$v.cache_create }
                $map[$p.Name] = @{
                    created_at = [long]$v.created_at
                    credits = [double]$v.credits
                    model = [string]$v.model
                    preview = [string]$v.preview
                    fetched_at = [long]$v.fetched_at
                    tries = $tries
                    tok_fetched = $tokFetched
                    in_tok = $inTok
                    out_tok = $outTok
                    cache_tok = $cacheTok
                    cache_create = $cacheCreate
                }
            }
        }
        return @{ messages = $map }
    } catch { return $empty }
}

function Save-SessionUsageCache {
    param([hashtable]$Messages)
    $payload = [ordered]@{
        version = 1
        saved_at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        messages = $Messages
    }
    try {
        $json = $payload | ConvertTo-Json -Depth 6 -Compress
        [System.IO.File]::WriteAllText($script:SessionUsageCachePath, $json, $script:Utf8NoBom)
    } catch { }
}

function Get-TraeMessageIdsFromLogs {
    # 从 renderer.log 的 MetadataHandler 行里找 reply_to_message_id（即计费用的用户消息 ID）与发送时间
    param([datetime]$Cutoff)
    $found = @{}
    if (-not (Test-Path -LiteralPath $script:TraeLogsRoot)) { return $found }
    $files = @(Get-ChildItem -LiteralPath $script:TraeLogsRoot -Recurse -Filter 'renderer.log' -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -ge $Cutoff })
    foreach ($f in $files) {
        $text = ''
        try {
            $fs = [System.IO.File]::Open($f.FullName, 'Open', 'Read', 'ReadWrite')
            try {
                $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
                $text = $sr.ReadToEnd()
                $sr.Dispose()
            } finally { $fs.Dispose() }
        } catch { continue }
        foreach ($line in ($text -split "`n")) {
            if ($line.IndexOf('"reply_to_message_id"', [StringComparison]::Ordinal) -lt 0) { continue }
            $m = [regex]::Match($line, '"reply_to_message_id":"([0-9a-f]{24})"')
            if (-not $m.Success) { continue }
            $id = $m.Groups[1].Value
            if ($found.ContainsKey($id)) { continue }
            $ct = 0L
            $mc = [regex]::Match($line, '"created_at":(\d{13})')
            if ($mc.Success) { $ct = [long][Math]::Floor([double]$mc.Groups[1].Value / 1000) }
            if ($ct -le 0) { continue }
            $found[$id] = $ct
        }
    }
    return $found
}

function Get-TraeSessionUsageRows {
    # 返回与旧账单行同结构的“伪行”（usage_time / credits_float / cost_money_float / model_name / session_id / user_input_preview）
    param([string]$Token, [datetime]$WindowStart, $LedgerRows)
    $cutoffEpoch = [long]([datetimeoffset]::new($WindowStart, $script:Cst).ToUnixTimeSeconds())
    $cache = Get-SessionUsageCache
    $messages = $cache.messages
    $settled = @{}
    foreach ($r in $LedgerRows) {
        if ($null -eq $r) { continue }
        $sid = [string]$r.session_id
        if ($sid) { $settled[$sid] = $true }
    }
    $dirty = $false
    $fromLogs = Get-TraeMessageIdsFromLogs -Cutoff $WindowStart
    foreach ($id in $fromLogs.Keys) {
        if ($messages.ContainsKey($id)) {
            if ([long]$messages[$id].created_at -le 0) {
                $messages[$id].created_at = [long]$fromLogs[$id]
                $dirty = $true
            }
        } else {
            $messages[$id] = @{ created_at = [long]$fromLogs[$id]; credits = 0.0; model = ''; preview = ''; fetched_at = 0L; tries = 0; tok_fetched = 0; in_tok = 0L; out_tok = 0L; cache_tok = 0L; cache_create = 0L }
            $dirty = $true
        }
    }
    $nowEpoch = [long][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $rows = New-Object System.Collections.ArrayList
    foreach ($id in @($messages.Keys)) {
        $e = $messages[$id]
        $msgAge = $nowEpoch - [long]$e.created_at
        if ([long]$e.created_at -lt $cutoffEpoch) { continue }
        if ($settled.ContainsKey($id)) { continue }
        $tries = 0
        if ($null -ne $e.tries) { $tries = [int]$e.tries }
        # 刚发出几小时内的消息可能还在生成、消耗会继续涨，每次重查；已结束且积分大于 0 的只查一次
        # 多模型/视频生成类消息（模型名含逗号，或单条积分很高）的结算会持续数小时甚至更久：7 天内每 20 分钟复查一次
        $needFetch = $false
        $isMulti = ([string]$e.model).IndexOf(',') -ge 0
        $isHeavy = ([double]$e.credits -ge 200)
        if ($isMulti -or $isHeavy) {
            $needFetch = ($msgAge -lt 604800 -and ($nowEpoch - [long]$e.fetched_at) -ge 1200)
        }
        if (-not $needFetch) {
            if ([long]$e.fetched_at -le 0) { $needFetch = $true }
            elseif ([double]$e.credits -le 0) { $needFetch = ($msgAge -lt 10800 -and $tries -lt 20) }
            else { $needFetch = ($msgAge -lt 14400) }
        }
        # 老缓存里没有 token 明细（extra_info）的消息：近 7 天内补查一次
        $tokFetched = 0
        if ($null -ne $e.tok_fetched) { $tokFetched = [int]$e.tok_fetched }
        if (-not $needFetch -and $tokFetched -le 0 -and $msgAge -lt 604800) { $needFetch = $true }
        if ($needFetch) {
            $e.tries = $tries + 1
            $dirty = $true
            try {
                $resp = Invoke-CommercialApi -Token $Token -Path '/api/v1/commercial/get_session_usage' -Body @{ session_id = $id }
                $u = $null
                if ($null -ne $resp -and $null -ne $resp.PSObject.Properties['user_usage_group_by_session']) { $u = $resp.user_usage_group_by_session }
                if ($null -ne $u) {
                    $credits = 0.0
                    if ($null -ne $u.credits_float) { $credits = [double]$u.credits_float }
                    $e.credits = $credits
                    $e.model = [string]$u.model_name
                    $e.preview = [string]$u.user_input_preview
                    $e.fetched_at = $nowEpoch
                    $inTok = 0L; $outTok = 0L; $cacheTok = 0L; $cacheCreate = 0L
                    if ($null -ne $u.PSObject.Properties['extra_info'] -and $null -ne $u.extra_info) {
                        $ei = $u.extra_info
                        if ($null -ne $ei.PSObject.Properties['input_token']) { $inTok = [long]$ei.input_token }
                        if ($null -ne $ei.PSObject.Properties['output_token']) { $outTok = [long]$ei.output_token }
                        if ($null -ne $ei.PSObject.Properties['cache_read_token']) { $cacheTok = [long]$ei.cache_read_token }
                        if ($null -ne $ei.PSObject.Properties['cache_write_token']) { $cacheCreate = [long]$ei.cache_write_token }
                    }
                    $e.in_tok = $inTok
                    $e.out_tok = $outTok
                    $e.cache_tok = $cacheTok
                    $e.cache_create = $cacheCreate
                    $e.tok_fetched = 1
                }
            } catch {
                Write-Log ("新计费通道查询失败（{0}）：{1}" -f $id, $_.Exception.Message) 'WARN'
            }
        }
        if ([double]$e.credits -le 0) { continue }
        $modelName = [string]$e.model
        if ([string]::IsNullOrWhiteSpace($modelName)) { $modelName = '未标注模型' }
        $inT = 0L; $outT = 0L; $cRead = 0L; $cWrite = 0L
        if ($null -ne $e.in_tok) { $inT = [long]$e.in_tok }
        if ($null -ne $e.out_tok) { $outT = [long]$e.out_tok }
        if ($null -ne $e.cache_tok) { $cRead = [long]$e.cache_tok }
        if ($null -ne $e.cache_create) { $cWrite = [long]$e.cache_create }
        [void]$rows.Add(@{
            usage_time = [long]$e.created_at
            credits_float = [double]$e.credits
            cost_money_float = [Math]::Round([double]$e.credits * $script:CreditToCny, 5)
            model_name = $modelName
            session_id = $id
            user_input_preview = [string]$e.preview
            tokens = $(if (($inT + $outT) -gt 0) { $inT + $outT } else { $null })
            input = $(if (($inT + $outT) -gt 0) { $inT } else { $null })
            output = $(if (($inT + $outT) -gt 0) { $outT } else { $null })
            cache_read = $(if (($inT + $outT) -gt 0) { $cRead } else { $null })
            cache_creation = $(if (($inT + $outT) -gt 0) { $cWrite } else { $null })
        })
    }
    if ($dirty) { Save-SessionUsageCache -Messages $messages }
    return $rows
}

# ---------------- 主流程 ----------------
if (-not (Test-Path -LiteralPath $script:LogDir)) {
    New-Item -ItemType Directory -Path $script:LogDir -Force | Out-Null
}
if (Test-Path -LiteralPath $script:LogPath) {
    try {
        if ((Get-Item -LiteralPath $script:LogPath).Length -gt 2MB) {
            Move-Item -LiteralPath $script:LogPath -Destination (Join-Path $script:LogDir 'run.old.log') -Force
        }
    } catch { }
}

$mutex = New-Object System.Threading.Mutex($false, 'PointsTracker_Collector')
$hasLock = $false
try {
    try {
        $hasLock = $mutex.WaitOne(0)
    } catch [System.Threading.AbandonedMutexException] {
        $hasLock = $true
    }
    if (-not $hasLock) {
        Write-Log '已有采集实例正在运行，本次退出' 'WARN'
        return
    }

    $mode = '增量'
    if ($FullRebuild) { $mode = '全量重建' }
    Write-Log "===== Points Tracker 开始（$mode）====="

    $oldData = $null
    if (Test-Path -LiteralPath $script:DataPath) {
        try {
            $oldData = [System.IO.File]::ReadAllText($script:DataPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        } catch {
            Write-Log '旧 data.json 解析失败，将在本次重建' 'WARN'
            $oldData = $null
        }
    }
    $existingDays = ConvertFrom-ExistingDays $oldData
    $oldLogs = @()
    if ($null -ne $oldData -and $null -ne $oldData.PSObject.Properties['logs']) {
        $oldLogs = @($oldData.logs)
    }
    $logCutoff = Get-LogCutoff

    $prevSuccess = $null
    if ($null -ne $oldData -and $null -ne $oldData.PSObject.Properties['meta']) {
        $m = $oldData.meta
        if ($null -ne $m.PSObject.Properties['last_success']) { $prevSuccess = [string]$m.last_success }
    }

    $generatedAt = ([DateTimeOffset]::UtcNow.ToOffset($script:Cst)).ToString('yyyy-MM-dd HH:mm:ss')
    $today = ([DateTimeOffset]::UtcNow.ToOffset($script:Cst)).ToString('yyyy-MM-dd')

    try {
        $token = Get-TraeToken
        Write-Log '已读取本机 Trae 登录态'

        $windowStart = $script:FirstUseDate
        if (-not $FullRebuild -and $existingDays.Count -gt 0) {
            $lastDay = @($existingDays.Keys | Sort-Object)[-1]
            $gapStart = [datetime]::ParseExact($lastDay, 'yyyy-MM-dd', $script:Inv).AddDays(1)
            $threeDaysAgo = [datetime]::ParseExact($today, 'yyyy-MM-dd', $script:Inv).AddDays(-3)
            if ($gapStart -lt $threeDaysAgo) {
                $windowStart = $gapStart.ToString('yyyy-MM-dd')
            } else {
                $windowStart = $threeDaysAgo.ToString('yyyy-MM-dd')
            }
            if ($windowStart -lt $script:FirstUseDate) { $windowStart = $script:FirstUseDate }
        }

        $startDt = [datetime]::ParseExact($windowStart, 'yyyy-MM-dd', $script:Inv)
        $startEpoch = [long]([datetimeoffset]::new($startDt, $script:Cst).ToUnixTimeSeconds())
        $endEpoch = [long]([datetimeoffset]::UtcNow.ToUnixTimeSeconds())

        Write-Log ("采集范围：{0} 00:00 ~ 当前（epoch {1} ~ {2}）" -f $windowStart, $startEpoch, $endEpoch)
        $rows = @(Get-UsageRows -Token $token -StartTime $startEpoch -EndTime $endEpoch)
        Write-Log ("本次获取 {0} 条用量记录" -f $rows.Count)
        if ($rows.Count -eq 0) { Write-Log '该时间段没有用量记录' 'WARN' }

        $suppRows = @()
        try {
            $suppRows = @(Get-TraeSessionUsageRows -Token $token -WindowStart $startDt -LedgerRows $rows)
            Write-Log ("新计费通道补充 {0} 条记录" -f $suppRows.Count)
        } catch {
            Write-Log ("新计费通道补充失败：{0}" -f $_.Exception.Message) 'WARN'
        }
        $allRows = @($rows) + @($suppRows)

        $agg = @{}
        Add-RowsToAgg -Rows $allRows -Agg $agg
        $newDays = Convert-AggToDays $agg

        $allDays = @{}
        if (-not $FullRebuild) {
            foreach ($k in $existingDays.Keys) {
                if ($k -lt $windowStart) { $allDays[$k] = $existingDays[$k] }
            }
        }
        foreach ($k in $newDays.Keys) { $allDays[$k] = $newDays[$k] }

        $allLogs = Merge-UsageLogs -OldLogs $oldLogs -NewLogs (Get-UsageLogs -Rows $allRows -Cutoff $logCutoff) -Cutoff $logCutoff
        $data = Build-Data -DaysMap $allDays -GeneratedAt $generatedAt -LastSuccess $generatedAt -LastError $null -LastAttempt $generatedAt -Cache (Get-CacheSnapshot $script:Cache06Data) -Logs $allLogs
        Save-Data $data
        Write-Dashboard $data

        Write-Log ("完成：{0} 天有记录，总积分 {1}，总金额 ¥{2}，总会话 {3}" -f `
            $data.meta.active_days, $data.meta.total_credits, $data.meta.total_cost, $data.meta.total_sessions)
        Write-Log '===== Points Tracker 结束 ====='
    } catch {
        $err = $_.Exception.Message
        if ($err -match '401|403|Unauthorized|Forbidden') {
            $err = $err + '（登录可能已失效，请重新登录 Trae CN）'
        }
        Write-Log ("采集失败：{0}" -f $err) 'ERROR'

        try {
            $failLogs = Merge-UsageLogs -OldLogs $oldLogs -NewLogs @() -Cutoff $logCutoff
            $failData = Build-Data -DaysMap $existingDays -GeneratedAt $generatedAt -LastSuccess $prevSuccess -LastError $err -LastAttempt $generatedAt -Cache (Get-CacheSnapshot $script:Cache06Data) -Logs $failLogs
            Save-Data $failData
            Write-Dashboard $failData
            Write-Log '已保留上一次成功采集的数据，并在页面顶部标记错误'
        } catch {
            Write-Log ("写入失败状态时出错：{0}" -f $_.Exception.Message) 'ERROR'
        }
        exit 1
    }
} finally {
    if ($hasLock) { try { $mutex.ReleaseMutex() } catch { } }
    try { $mutex.Dispose() } catch { }
}
