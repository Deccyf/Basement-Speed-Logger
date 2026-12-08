<#
  Basement Speed Logger
  ---------------------
  Runs a broadband speed test, adds the result to speedlog.csv and rebuilds "Speed Report.html".

  Double-click instead of running this directly:
    Install.cmd        sets up the hourly test (asks Windows for admin once) and runs the first test
    Run test now.cmd   runs one test straight away and opens the report
    Uninstall.cmd      removes the hourly test (your results are kept)

  Phone alerts go through ntfy.sh, a free notification service: install the ntfy app on
  your phone and subscribe to the topic shown at install (it is also in settings.json).
#>
[CmdletBinding()]
param(
    [switch]$Install,
    [switch]$Uninstall,
    [switch]$Show,
    [int]$EveryMinutes = 60,
    [int]$TargetLow = 200,
    [int]$TargetHigh = 300,
    [string]$Server = 'https://speed.cloudflare.com',
    [switch]$NoAlerts
)

$ErrorActionPreference = 'Stop'
$TaskName = 'Basement Speed Logger'
$Here     = Split-Path -Parent $PSCommandPath
$Csv      = Join-Path $Here 'speedlog.csv'
$Pending  = Join-Path $Here 'speedlog-pending.csv'
$Report   = Join-Path $Here 'Speed Report.html'
$ErrLog   = Join-Path $Here 'errors.log'
$Utf8     = New-Object System.Text.UTF8Encoding($false)
$Columns  = @('Time','Status','DownloadMbps','UploadMbps','PingMs','JitterMs','RouterPingMs','Connection','Network','SignalPct','LinkMbps','Server','Note')
$Invariant = [Globalization.CultureInfo]::InvariantCulture
$SettingsFile = Join-Path $Here 'settings.json'
$AlertFile = Join-Path $Here 'alert-state.json'
$NtfyTopic = ''

# Targets chosen at install time are remembered, so every run draws the report the same way
if (Test-Path -LiteralPath $SettingsFile) {
    try {
        $saved = Get-Content -LiteralPath $SettingsFile -Raw | ConvertFrom-Json
        if (-not $PSBoundParameters.ContainsKey('TargetLow') -and $saved.TargetLow) { $TargetLow = [int]$saved.TargetLow }
        if (-not $PSBoundParameters.ContainsKey('TargetHigh') -and $saved.TargetHigh) { $TargetHigh = [int]$saved.TargetHigh }
        if (-not $PSBoundParameters.ContainsKey('EveryMinutes') -and $saved.EveryMinutes) { $EveryMinutes = [int]$saved.EveryMinutes }
        if ($saved.NtfyTopic) { $NtfyTopic = [string]$saved.NtfyTopic }
    } catch { }
}

function Say([string]$Message, [string]$Colour = 'Gray') {
    if ($script:Show) { Write-Host $Message -ForegroundColor $Colour }
}

function Write-ErrLog([string]$Message) {
    try {
        if ((Test-Path -LiteralPath $ErrLog) -and ((Get-Item -LiteralPath $ErrLog).Length -gt 200KB)) { Remove-Item -LiteralPath $ErrLog -Force }
        [IO.File]::AppendAllText($ErrLog, ('[{0}] {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message) + "`r`n", $Utf8)
    } catch { }
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ---------------------------------------------------------------- network checks

function Get-RouteInfo {
    $route = $null
    try {
        $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop |
            Where-Object { $_.NextHop -and $_.NextHop -ne '0.0.0.0' } |
            Sort-Object { [int]$_.RouteMetric + [int]$_.InterfaceMetric } |
            Select-Object -First 1
    } catch { return $null }
    if (-not $route) { return $null }
    $type = 'Network'
    try {
        $ad = Get-NetAdapter -InterfaceIndex $route.InterfaceIndex -ErrorAction Stop
        if ($ad.PhysicalMediaType -match '802\.11|Wireless' -or $ad.InterfaceDescription -match 'Wi-?Fi|Wireless|802\.11|WLAN') { $type = 'Wi-Fi' }
        elseif ($ad.PhysicalMediaType -match '802\.3' -or $ad.InterfaceDescription -match 'Ethernet|GbE|Gigabit|PCIe|LAN') { $type = 'Ethernet' }
    } catch { }
    return [pscustomobject]@{ Gateway = [string]$route.NextHop; Type = $type }
}

function Get-WifiInfo {
    $ErrorActionPreference = 'Continue'
    $out = $null
    try { $out = & netsh.exe wlan show interfaces 2>$null } catch { return $null }
    if (-not $out) { return $null }
    $info = @{}
    foreach ($line in $out) {
        if ($line -match '^\s{2,}([^:]+?)\s+:\s(.*)$') {
            $k = $Matches[1].Trim()
            if (-not $info.ContainsKey($k)) { $info[$k] = $Matches[2].Trim() }
        }
    }
    if (-not $info['SSID']) { return $null }
    $signal = $null
    if ($info['Signal'] -match '(\d+)') { $signal = [int]$Matches[1] }
    $rx = $null
    foreach ($k in @('Receive rate (Mbps)', 'Receive rate')) {
        if ($info[$k] -match '([\d.]+)') { $rx = [double]$Matches[1]; break }
    }
    return [pscustomobject]@{ Ssid = $info['SSID']; Signal = $signal; Rx = $rx }
}

function Ping-Host([string]$Target, [int]$Count = 4) {
    $p = New-Object System.Net.NetworkInformation.Ping
    $times = New-Object System.Collections.Generic.List[double]
    for ($i = 0; $i -lt $Count; $i++) {
        try {
            $r = $p.Send($Target, 1000)
            if ($r.Status -eq [System.Net.NetworkInformation.IPStatus]::Success) { $times.Add([double]$r.RoundtripTime) }
        } catch { }
    }
    $p.Dispose()
    if ($times.Count -eq 0) { return $null }
    return [math]::Round(($times | Measure-Object -Average).Average, 1)
}

function Test-Tcp([string]$TargetHost, [int]$Port, [int]$TimeoutMs = 2500) {
    $c = New-Object System.Net.Sockets.TcpClient
    try {
        $ar = $c.BeginConnect($TargetHost, $Port, $null, $null)
        if ($ar.AsyncWaitHandle.WaitOne($TimeoutMs)) { $c.EndConnect($ar); return $true }
        return $false
    } catch { return $false } finally { $c.Close() }
}

function Test-Internet {
    return ((Test-Tcp '1.1.1.1' 443) -or (Test-Tcp '8.8.8.8' 443) -or (Test-Tcp '8.8.8.8' 53))
}

# ---------------------------------------------------------------- speed measurement

function New-SpeedClient {
    Add-Type -AssemblyName System.Net.Http
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
    [Net.ServicePointManager]::DefaultConnectionLimit = 64
    [Net.ServicePointManager]::Expect100Continue = $false
    $handler = New-Object System.Net.Http.HttpClientHandler
    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(60)
    [void]$client.DefaultRequestHeaders.UserAgent.TryParseAdd('BasementSpeedLogger/1.0')
    return $client
}

function Measure-Latency($client) {
    $samples = New-Object System.Collections.Generic.List[double]
    $colo = ''
    for ($i = 0; $i -lt 9; $i++) {
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $resp = $client.GetAsync("$Server/__down?bytes=0").GetAwaiter().GetResult()
        $sw.Stop()
        try {
            if (-not $resp.IsSuccessStatusCode) { throw ('Speed test server replied {0} {1}' -f [int]$resp.StatusCode, $resp.ReasonPhrase) }
            $ms = $sw.Elapsed.TotalMilliseconds
            $vals = $null
            if ($resp.Headers.TryGetValues('Server-Timing', [ref]$vals)) {
                $m = [regex]::Match(($vals -join ','), 'dur=([\d.]+)')
                if ($m.Success) { $ms -= [double]::Parse($m.Groups[1].Value, $Invariant) }
            }
            $vals = $null
            if (-not $colo -and $resp.Headers.TryGetValues('CF-RAY', [ref]$vals)) {
                $ray = @($vals)[0]
                if ($ray -match '-([A-Z]{3})$') { $colo = $Matches[1] }
            }
            # the first request includes setting up the connection, so it is left out
            if ($i -gt 0) { $samples.Add([math]::Max(0, $ms)) }
        } finally { $resp.Dispose() }
    }
    $sorted = $samples.ToArray()
    [Array]::Sort($sorted)
    $n = $sorted.Length
    if ($n % 2 -eq 1) { $median = $sorted[($n - 1) / 2] } else { $median = ($sorted[$n / 2 - 1] + $sorted[$n / 2]) / 2 }
    $jitter = 0.0
    for ($i = 1; $i -lt $samples.Count; $i++) { $jitter += [math]::Abs($samples[$i] - $samples[$i - 1]) }
    $jitter = $jitter / [math]::Max(1, $samples.Count - 1)
    return [pscustomobject]@{ Ping = [math]::Round($median, 1); Jitter = [math]::Round($jitter, 1); Colo = $colo }
}

function Measure-Download($client, [int]$Seconds = 8, [int]$Streams = 4) {
    # a small download first, to size the chunks so each takes about two seconds
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $warm = $client.GetByteArrayAsync("$Server/__down?bytes=2000000").GetAwaiter().GetResult()
    $sw.Stop()
    $bps = $warm.Length / [math]::Max($sw.Elapsed.TotalSeconds, 0.01)
    $chunk = [int][math]::Min(25MB, [math]::Max(1MB, $bps / $Streams * 2))
    $url = "$Server/__down?bytes=$chunk"

    $tasks = New-Object System.Collections.ArrayList
    $total = 0.0
    $sw = [Diagnostics.Stopwatch]::StartNew()
    for ($i = 0; $i -lt $Streams; $i++) { [void]$tasks.Add($client.GetByteArrayAsync($url)) }
    while ($tasks.Count -gt 0) {
        Start-Sleep -Milliseconds 20
        foreach ($t in @($tasks)) {
            if (-not $t.IsCompleted) { continue }
            [void]$tasks.Remove($t)
            if ($t.IsFaulted -or $t.IsCanceled) { throw $t.Exception.GetBaseException() }
            $total += $t.Result.Length
            if ($sw.Elapsed.TotalSeconds -lt $Seconds) { [void]$tasks.Add($client.GetByteArrayAsync($url)) }
        }
        if ($sw.Elapsed.TotalSeconds -gt ($Seconds + 50)) { throw 'The download test took too long' }
    }
    return [math]::Round($total * 8 / $sw.Elapsed.TotalSeconds / 1e6, 1)
}

function New-Body([byte[]]$Data) {
    $body = [System.Net.Http.ByteArrayContent]::new($Data)
    $body.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::new('application/octet-stream')
    return $body
}

function Measure-Upload($client, [int]$Seconds = 6, [int]$Streams = 4) {
    $rand = New-Object System.Random
    $probe = New-Object byte[] (1MB)
    $rand.NextBytes($probe)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = $client.PostAsync("$Server/__up", (New-Body $probe)).GetAwaiter().GetResult()
    $sw.Stop()
    $ok = $r.IsSuccessStatusCode; $code = [int]$r.StatusCode; $r.Dispose()
    if (-not $ok) { throw "Upload server replied $code" }
    $bps = $probe.Length / [math]::Max($sw.Elapsed.TotalSeconds, 0.01)
    $chunk = [int][math]::Min(8MB, [math]::Max(256KB, $bps / $Streams * 1.5))
    $data = New-Object byte[] ($chunk)
    $rand.NextBytes($data)

    $tasks = New-Object System.Collections.ArrayList
    $total = 0.0
    $sw = [Diagnostics.Stopwatch]::StartNew()
    for ($i = 0; $i -lt $Streams; $i++) { [void]$tasks.Add($client.PostAsync("$Server/__up", (New-Body $data))) }
    while ($tasks.Count -gt 0) {
        Start-Sleep -Milliseconds 20
        foreach ($t in @($tasks)) {
            if (-not $t.IsCompleted) { continue }
            [void]$tasks.Remove($t)
            if ($t.IsFaulted -or $t.IsCanceled) { throw $t.Exception.GetBaseException() }
            $resp = $t.Result
            $good = $resp.IsSuccessStatusCode; $code = [int]$resp.StatusCode; $resp.Dispose()
            if (-not $good) { throw "Upload server replied $code" }
            $total += $data.Length
            if ($sw.Elapsed.TotalSeconds -lt $Seconds) { [void]$tasks.Add($client.PostAsync("$Server/__up", (New-Body $data))) }
        }
        if ($sw.Elapsed.TotalSeconds -gt ($Seconds + 50)) { throw 'The upload test took too long' }
    }
    return [math]::Round($total * 8 / $sw.Elapsed.TotalSeconds / 1e6, 1)
}

function Measure-FallbackDownload($client) {
    # Used only if Cloudflare refuses the test: thinkbroadband's UK test files (download only)
    $base = 'http://ipv4.download.thinkbroadband.com'
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $warm = $client.GetByteArrayAsync("$base/5MB.zip").GetAwaiter().GetResult()
    $sw.Stop()
    $bps = $warm.Length / [math]::Max($sw.Elapsed.TotalSeconds, 0.01)
    $file = '5MB.zip'
    foreach ($f in @(@(10MB, '10MB.zip'), @(20MB, '20MB.zip'), @(50MB, '50MB.zip'), @(100MB, '100MB.zip'))) {
        if ($f[0] -le $bps * 2) { $file = $f[1] }
    }
    $tasks = @()
    $sw = [Diagnostics.Stopwatch]::StartNew()
    for ($i = 0; $i -lt 4; $i++) { $tasks += $client.GetByteArrayAsync("$base/$file") }
    $total = 0.0
    foreach ($t in $tasks) { $total += $t.GetAwaiter().GetResult().Length }
    return [math]::Round($total * 8 / $sw.Elapsed.TotalSeconds / 1e6, 1)
}

function Invoke-OneTest {
    $row = @{}
    foreach ($c in $Columns) { $row[$c] = '' }
    $row.Time = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')

    $route = Get-RouteInfo
    if (-not $route) {
        $row.Status = 'NO NETWORK'; $row.Note = 'This PC had no network connection'
        return $row
    }
    $row.Connection = $route.Type
    if ($route.Type -eq 'Wi-Fi') {
        $w = Get-WifiInfo
        if ($w) { $row.Network = $w.Ssid; $row.SignalPct = $w.Signal; $row.LinkMbps = $w.Rx }
    }

    $rp = Ping-Host $route.Gateway 4
    if ($null -ne $rp) { $row.RouterPingMs = $rp }
    $routerOk = ($null -ne $rp) -or (Test-Tcp $route.Gateway 53 1500) -or (Test-Tcp $route.Gateway 80 1500) -or (Test-Tcp $route.Gateway 443 1500)
    if ($routerOk) { Say ("  Router {0} answered{1}" -f $route.Gateway, $(if ($null -ne $rp) { " in $rp ms" } else { '' })) }
    else { Say ("  Router {0} did not answer" -f $route.Gateway) 'Yellow' }

    $client = $null
    try {
        $client = New-SpeedClient
        Say '  Measuring ping...'
        $lat = Measure-Latency $client
        $row.PingMs = $lat.Ping; $row.JitterMs = $lat.Jitter; $row.Server = $lat.Colo
        Say '  Measuring download (about 10 seconds)...'
        $row.DownloadMbps = Measure-Download $client
        Say '  Measuring upload (about 8 seconds)...'
        try { $row.UploadMbps = Measure-Upload $client }
        catch { $row.Note = 'Upload test failed: ' + $_.Exception.GetBaseException().Message }
        $row.Status = 'OK'
    } catch {
        $msg = $_.Exception.GetBaseException().Message
        if (-not $routerOk) {
            $row.Status = 'NO ROUTER'; $row.Note = "Could not reach the router at $($route.Gateway)"
        } elseif (-not (Test-Internet)) {
            $row.Status = 'NO INTERNET'; $row.Note = 'The router answered but the internet did not'
        } else {
            $fb = $null
            try { Say '  Cloudflare refused the test, trying thinkbroadband...' 'Yellow'; $fb = Measure-FallbackDownload $client } catch { }
            if ($fb) { $row.Status = 'OK'; $row.DownloadMbps = $fb; $row.Server = 'thinkbroadband'; $row.Note = "Cloudflare test failed ($msg). Download measured with thinkbroadband; no upload test." }
            else { $row.Status = 'TEST ERROR'; $row.Note = $msg }
        }
    } finally {
        if ($client) { $client.Dispose() }
    }
    return $row
}

function Invoke-SpeedTest {
    $row = Invoke-OneTest
    if ($row.Status -in @('NO NETWORK', 'NO ROUTER', 'NO INTERNET')) {
        # A PC waking from sleep can take a few seconds to reconnect, so check again before logging a failure
        Say "  $($row.Status.ToLower()), checking again in 30 seconds..." 'Yellow'
        Start-Sleep -Seconds 30
        $second = Invoke-OneTest
        if ($second.Status -eq 'OK') {
            $second.Time = $row.Time
            $second.Note = ("Connection was down at first ({0}) and back within 30 seconds. {1}" -f $row.Status.ToLower(), $second.Note).Trim()
            $row = $second
        }
    }
    return $row
}

# ---------------------------------------------------------------- saving results

function ConvertTo-CsvField($Value) {
    if ($null -eq $Value) { return '' }
    $s = if ($Value -is [double]) { $Value.ToString($Invariant) } else { [string]$Value }
    if ($s -match '[",\r\n]') { return '"' + $s.Replace('"', '""') + '"' }
    return $s
}

function Add-Row($row) {
    $line = ($Columns | ForEach-Object { ConvertTo-CsvField $row[$_] }) -join ','
    try {
        $text = ''
        if (-not (Test-Path -LiteralPath $Csv)) { $text += ($Columns -join ',') + "`r`n" }
        $merged = $false
        if (Test-Path -LiteralPath $Pending) { $text += [IO.File]::ReadAllText($Pending, $Utf8); $merged = $true }
        $text += $line + "`r`n"
        [IO.File]::AppendAllText($Csv, $text, $Utf8)
        if ($merged) { Remove-Item -LiteralPath $Pending -Force }
    } catch {
        [IO.File]::AppendAllText($Pending, $line + "`r`n", $Utf8)
        Write-ErrLog 'speedlog.csv was locked (open in Excel?). This result went into speedlog-pending.csv and will be added next time.'
    }
}

function Read-Shared([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return ,([byte[]]@()) }
    $fs = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try { $ms = New-Object IO.MemoryStream; $fs.CopyTo($ms); return ,$ms.ToArray() } finally { $fs.Dispose() }
}

function Update-Report {
    $bytes = Read-Shared $Csv
    $extra = Read-Shared $Pending
    if ($extra.Length -gt 0) { $bytes = [byte[]]($bytes + $extra) }
    $b64 = if ($bytes.Length -gt 0) { [Convert]::ToBase64String($bytes) } else { '' }
    $generated = (Get-Date).ToString('ddd d MMM yyyy, HH:mm', [Globalization.CultureInfo]::GetCultureInfo('en-GB'))
    $html = (Get-ReportTemplate).Replace('__CSV_BASE64__', $b64).Replace('__GENERATED__', $generated).Replace('__TARGET_LOW__', [string]$TargetLow).Replace('__TARGET_HIGH__', [string]$TargetHigh).Replace('__NTFY_TOPIC__', [string]$script:NtfyTopic)
    $tmp = $Report + '.tmp'
    [IO.File]::WriteAllText($tmp, $html, $Utf8)
    Move-Item -LiteralPath $tmp -Destination $Report -Force
}


# ---------------------------------------------------------------- phone alerts (ntfy.sh)

function New-AlertTopic {
    $chars = 'abcdefghijkmnpqrstuvwxyz23456789'.ToCharArray()
    $rng = New-Object System.Random
    return 'decs-speed-' + (-join (1..12 | ForEach-Object { $chars[$rng.Next($chars.Length)] }))
}

function Send-Alert([string]$Title, [string]$Message, [string]$Priority = 'default', [string]$Tags = '') {
    if (-not $script:NtfyTopic) { return $false }
    $c = $null
    try {
        $c = New-SpeedClient
        $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, "https://ntfy.sh/$($script:NtfyTopic)")
        $req.Content = New-Object System.Net.Http.StringContent($Message, [System.Text.Encoding]::UTF8, 'text/plain')
        [void]$req.Headers.TryAddWithoutValidation('Title', $Title)
        [void]$req.Headers.TryAddWithoutValidation('Priority', $Priority)
        if ($Tags) { [void]$req.Headers.TryAddWithoutValidation('Tags', $Tags) }
        $resp = $c.SendAsync($req).GetAwaiter().GetResult()
        $ok = $resp.IsSuccessStatusCode
        $resp.Dispose()
        if (-not $ok) { Write-ErrLog 'Phone alert was refused by ntfy.sh' }
        return $ok
    } catch {
        Write-ErrLog ('Phone alert failed: ' + $_.Exception.GetBaseException().Message)
        return $false
    } finally {
        if ($c) { $c.Dispose() }
    }
}

function Read-AlertState {
    $st = [pscustomobject]@{ DownSince = ''; DownStatus = ''; SlowCount = 0; SlowSum = 0.0; SlowAlerted = $false; LastWeekly = '' }
    if (Test-Path -LiteralPath $AlertFile) {
        try {
            $saved = Get-Content -LiteralPath $AlertFile -Raw | ConvertFrom-Json
            foreach ($name in @($st.PSObject.Properties | ForEach-Object { $_.Name })) {
                if ($null -ne $saved.$name) { $st.$name = $saved.$name }
            }
        } catch { }
    }
    return $st
}

function Save-AlertState($st) {
    try { [IO.File]::WriteAllText($AlertFile, ($st | ConvertTo-Json), $Utf8) } catch { }
}

function Get-RecentRows([int]$Days) {
    $bytes = Read-Shared $Csv
    if ($bytes.Length -eq 0) { return @() }
    $text = $Utf8.GetString($bytes)
    $from = (Get-Date).AddDays(-$Days)
    $rows = @(($text -split "`r?`n" | Where-Object { $_ }) | ConvertFrom-Csv | Where-Object {
        $t = [datetime]::MinValue
        [datetime]::TryParseExact($_.Time, 'yyyy-MM-dd HH:mm:ss', $Invariant, [Globalization.DateTimeStyles]::None, [ref]$t) -and $t -ge $from
    })
    return ,$rows
}

function Send-WeeklySummary {
    $rows = Get-RecentRows 7
    if ($rows.Count -eq 0) { return $false }
    $ok = @($rows | Where-Object { $_.Status -eq 'OK' -and $_.DownloadMbps -ne '' })
    $fails = @($rows | Where-Object { $_.Status -in @('NO NETWORK', 'NO ROUTER', 'NO INTERNET') }).Count
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add(('{0} tests this week.' -f $rows.Count))
    if ($ok.Count -gt 0) {
        $downs = @($ok | ForEach-Object { [double]::Parse($_.DownloadMbps, $Invariant) })
        $avg = ($downs | Measure-Object -Average).Average
        $min = ($downs | Measure-Object -Minimum).Minimum
        $hit = @($downs | Where-Object { $_ -ge $TargetLow }).Count
        $lines.Add(('Download: average {0:N0} Mbps, slowest {1:N0} Mbps.' -f $avg, $min))
        $lines.Add(('{0}% of tests reached {1} Mbps.' -f [math]::Round($hit * 100 / $downs.Count), $TargetLow))
    }
    if ($fails -eq 0) { $lines.Add('No connection failures.') }
    elseif ($fails -eq 1) { $lines.Add('1 connection failure. Details are in the report.') }
    else { $lines.Add(('{0} connection failures. Details are in the report.' -f $fails)) }
    return (Send-Alert 'Broadband this week' ($lines -join "`n") 'low' 'bar_chart')
}

function Update-Alerts($row) {
    if (-not $script:NtfyTopic) { return }
    $st = Read-AlertState
    $failed = $row.Status -in @('NO NETWORK', 'NO ROUTER', 'NO INTERNET')
    if ($failed) {
        # nothing can be sent while the connection is down: remember when it went, and say so once it's back
        if (-not $st.DownSince) { $st.DownSince = $row.Time; $st.DownStatus = $row.Status }
    } else {
        if ($st.DownSince) {
            $since = [datetime]::ParseExact($st.DownSince, 'yyyy-MM-dd HH:mm:ss', $Invariant)
            switch ($st.DownStatus) {
                'NO INTERNET' { $what = 'the broadband line (the router was still answering)' }
                'NO ROUTER'   { $what = 'the Wi-Fi between the PC and the router' }
                default       { $what = "the PC's own network connection" }
            }
            $msg = "Back online at {0:HH:mm}. The first failed test was {1:ddd d MMM, HH:mm}, and the problem was {2}." -f (Get-Date), $since, $what
            if (Send-Alert 'Broadband back on' $msg 'high' 'warning') { $st.DownSince = ''; $st.DownStatus = '' }
        }
        if ($row.Status -eq 'OK' -and $row.DownloadMbps -ne '') {
            $down = [double]$row.DownloadMbps
            if ($down -lt $TargetLow) {
                $st.SlowCount = [int]$st.SlowCount + 1
                $st.SlowSum = [double]$st.SlowSum + $down
                if ($st.SlowCount -ge 3 -and -not $st.SlowAlerted) {
                    $msg = 'The last {0} tests averaged {1:N0} Mbps, under your {2} Mbps target. Latest: {3:N0} Mbps.' -f $st.SlowCount, ($st.SlowSum / $st.SlowCount), $TargetLow, $down
                    if (Send-Alert 'Broadband slow' $msg 'default' 'turtle') { $st.SlowAlerted = $true }
                }
            } else {
                if ($st.SlowAlerted) { [void](Send-Alert 'Broadband back up to speed' ('Latest test: {0:N0} Mbps.' -f $down) 'low' 'white_check_mark') }
                $st.SlowCount = 0; $st.SlowSum = 0.0; $st.SlowAlerted = $false
            }
        }
        $now = Get-Date
        if ($now.DayOfWeek -eq [DayOfWeek]::Sunday -and $now.Hour -ge 18) {
            $last = [datetime]::MinValue
            if ($st.LastWeekly) { $last = [datetime]::ParseExact($st.LastWeekly, 'yyyy-MM-dd', $Invariant) }
            if (($now.Date - $last).TotalDays -ge 6) {
                if (Send-WeeklySummary) { $st.LastWeekly = $now.ToString('yyyy-MM-dd') }
            }
        }
    }
    Save-AlertState $st
}

# ---------------------------------------------------------------- install / uninstall

function Install-Logger {
    if (-not (Test-Admin)) {
        Write-Host 'Windows will ask for permission to set up the hourly test. Click Yes.'
        $argList = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Install -EveryMinutes $EveryMinutes -TargetLow $TargetLow -TargetHigh $TargetHigh"
        if ($NoAlerts) { $argList += ' -NoAlerts' }
        try { Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argList }
        catch { Write-Host 'Setup was cancelled, so nothing has been installed.' -ForegroundColor Yellow; Start-Sleep -Seconds 4 }
        return
    }
    $script:Show = $true
    Write-Host ''
    Write-Host 'Setting up the Basement Speed Logger' -ForegroundColor Cyan
    Write-Host "Folder: $Here"
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if ($NoAlerts) { $script:NtfyTopic = '' } elseif (-not $script:NtfyTopic) { $script:NtfyTopic = New-AlertTopic }
    $settingsJson = [pscustomobject]@{ TargetLow = $TargetLow; TargetHigh = $TargetHigh; EveryMinutes = $EveryMinutes; NtfyTopic = $script:NtfyTopic } | ConvertTo-Json
    [IO.File]::WriteAllText($SettingsFile, $settingsJson, $Utf8)
    $taskArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$PSCommandPath`""
    $action = New-ScheduledTaskAction -Execute $psExe -Argument $taskArgs -WorkingDirectory $Here
    $trigger = New-ScheduledTaskTrigger -Once -At ((Get-Date).AddMinutes(5)) -RepetitionInterval (New-TimeSpan -Minutes $EveryMinutes)
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -MultipleInstances IgnoreNew
    # Runs as the built-in SYSTEM account so no window pops up over games or full-screen apps
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal `
        -Description "Broadband speed test every $EveryMinutes minutes. Results: $Csv" -Force | Out-Null
    $next = (Get-ScheduledTaskInfo -TaskName $TaskName).NextRunTime
    if ($EveryMinutes -eq 60) { $every = 'every hour' } else { $every = "every $EveryMinutes minutes" }
    Write-Host ("Automatic test set up to run {0}. Next one: {1:HH:mm}." -f $every, $next) -ForegroundColor Green
    Write-Host ''
    Write-Host 'Running the first test now...' -ForegroundColor Cyan
    $first = Invoke-AndReport
    Write-Host ''
    if ($script:NtfyTopic) {
        if ($first -and $first.Status -eq 'OK') { $body = "Alerts from your speed logger will arrive here. First test: $($first.DownloadMbps) Mbps download." }
        else { $body = 'Alerts from your speed logger will arrive here.' }
        $sent = Send-Alert 'Speed logger set up' $body 'default' 'tada'
        Write-Host 'PHONE ALERTS' -ForegroundColor Cyan
        Write-Host '  1. Install the free ntfy app on your phone (Google Play or the App Store).'
        Write-Host '  2. Tap + and subscribe to this topic:'
        Write-Host "       $($script:NtfyTopic)" -ForegroundColor Yellow
        if ($sent) { Write-Host '  A test alert has been sent. Once subscribed, the next one will reach your phone.' }
        else { Write-Host "  The test alert couldn't be sent just now. Details are in errors.log." -ForegroundColor Yellow }
        Write-Host '  The topic is also saved in settings.json and shown at the bottom of the report.'
        Write-Host ''
    }
    Read-Host 'All set. Press Enter to close this window'
}

function Uninstall-Logger {
    if (-not (Test-Admin)) {
        try { Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Uninstall" }
        catch { Write-Host 'Cancelled, so nothing was removed.' -ForegroundColor Yellow; Start-Sleep -Seconds 4 }
        return
    }
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host 'The hourly test has been removed. Your results are still in this folder.' -ForegroundColor Green
    } else {
        Write-Host 'The hourly test was not set up, so there was nothing to remove.'
    }
    Read-Host 'Press Enter to close this window'
}

function Invoke-AndReport {
    $row = Invoke-SpeedTest
    Add-Row $row
    try { Update-Alerts $row } catch { Write-ErrLog ('Alert check failed: ' + ($_ | Out-String)) }
    Update-Report
    if ($script:Show) {
        Write-Host ''
        if ($row.Status -eq 'OK') {
            Write-Host ("  Download {0} Mbps   Upload {1} Mbps   Ping {2} ms" -f $row.DownloadMbps, $(if ($row.UploadMbps -ne '') { $row.UploadMbps } else { '-' }), $row.PingMs) -ForegroundColor Green
            if ($row.SignalPct -ne '') { Write-Host ("  Wi-Fi '{0}', signal {1}%" -f $row.Network, $row.SignalPct) }
            if ($row.Note) { Write-Host "  $($row.Note)" -ForegroundColor Yellow }
        } else {
            Write-Host ("  {0}: {1}" -f $row.Status, $row.Note) -ForegroundColor Red
        }
        Write-Host "  Saved to speedlog.csv. Opening the report..."
        try { Start-Process -FilePath $Report } catch { Write-Host "  Open '$Report' to see it." }
    }
    return $row
}

# ---------------------------------------------------------------- report page

function Get-ReportTemplate {
return @'
<!doctype html>
<html lang="en-GB">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Basement broadband</title>
<style>
.viz-root{
  color-scheme:light;
  --page:#f9f9f9; --surface-1:#ffffff; --text-primary:#191919; --text-secondary:#666666;
  --grid:#e7e7e7; --axis:#c2c2c2; --ring:rgba(11,11,11,.10); --band:#f0f0f0;
  --series-1:#257de0; --series-2:#f47230; --critical:#dc3c3d; --good-text:#006c10;
}
@media (prefers-color-scheme:dark){
  :root:where(:not([data-theme="light"])) .viz-root{
    color-scheme:dark;
    --page:#0b0b0b; --surface-1:#191919; --text-primary:#efefef; --text-secondary:#9c9c9c;
    --grid:#303030; --axis:#474747; --ring:rgba(255,255,255,.10); --band:#232323;
    --series-1:#338ced; --series-2:#e76624; --critical:#dc3c3d; --good-text:#53c556;
  }
}
*{box-sizing:border-box}
[hidden]{display:none!important}
body{margin:0;background:var(--page);color:var(--text-primary);font:15px/1.5 "Segoe UI Variable Text","Segoe UI",system-ui,sans-serif}
main{max-width:1080px;margin:0 auto;padding:28px 20px 48px}
h1{font:600 28px/1.2 "Segoe UI Variable Display","Segoe UI",system-ui,sans-serif;margin:0}
h2{font-size:17px;font-weight:600;margin:0 0 4px}
p{margin:0}
.sub{color:var(--text-secondary);margin-top:4px}
.card{background:var(--surface-1);border:1px solid var(--ring);border-radius:10px;padding:18px 20px;margin-top:16px}
.hero{display:flex;flex-wrap:wrap;gap:28px;align-items:flex-end}
.big{font:600 64px/1 "Segoe UI Variable Display","Segoe UI",system-ui,sans-serif;font-variant-numeric:tabular-nums;letter-spacing:-.02em}
.big small{font-size:20px;font-weight:500;color:var(--text-secondary);letter-spacing:0;margin-left:6px}
.herometa{display:grid;grid-template-columns:auto auto;gap:2px 14px;color:var(--text-secondary)}
.herometa b{color:var(--text-primary);font-weight:600;font-variant-numeric:tabular-nums}
.verdict{margin-top:12px;font-weight:500}
.flag{display:inline-flex;align-items:center;gap:6px;font-weight:600}
.flag svg{width:16px;height:16px;flex:none}
.flag.bad{color:var(--critical)} .flag.ok{color:var(--good-text)}
.filters{display:flex;gap:6px;margin-top:22px;flex-wrap:wrap;align-items:center}
.filters span{color:var(--text-secondary);margin-right:4px}
.filters button{font:inherit;border:1px solid var(--ring);background:var(--surface-1);color:var(--text-primary);border-radius:999px;padding:5px 14px;cursor:pointer}
.filters button[aria-pressed=true]{background:var(--text-primary);color:var(--surface-1);border-color:var(--text-primary)}
.tiles{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:12px;margin-top:16px}
.tile{background:var(--surface-1);border:1px solid var(--ring);border-radius:10px;padding:12px 14px}
.tile .v{font:600 26px/1.15 "Segoe UI Variable Display","Segoe UI",system-ui,sans-serif;font-variant-numeric:tabular-nums}
.tile .v small{font-size:14px;font-weight:500;color:var(--text-secondary);margin-left:3px}
.tile .l{color:var(--text-secondary);font-size:13px}
.legend{display:flex;gap:18px;color:var(--text-secondary);font-size:13px;margin:8px 0 4px;flex-wrap:wrap}
.legend i{display:inline-block;width:16px;height:2px;border-radius:1px;vertical-align:middle;margin-right:6px}
.legend .band{width:16px;height:10px;background:var(--band);border:1px solid var(--grid)}
.chart{position:relative;width:100%}
.chart svg{display:block;width:100%;overflow:visible}
.chart text{fill:var(--text-secondary);font-size:12px;font-family:inherit}
.tip{position:absolute;pointer-events:none;background:var(--surface-1);border:1px solid var(--ring);box-shadow:0 6px 18px rgba(0,0,0,.14);border-radius:8px;padding:8px 10px;font-size:13px;min-width:170px;z-index:2}
.tip .t{color:var(--text-secondary);margin-bottom:4px}
.tip .r{display:flex;align-items:center;gap:8px}
.tip .r i{width:12px;height:2px;border-radius:1px;flex:none}
.tip .r b{font-variant-numeric:tabular-nums}
.tip .r span{color:var(--text-secondary)}
.note{color:var(--text-secondary);font-size:13px;margin-top:4px}
table{border-collapse:collapse;width:100%;font-size:13px;font-variant-numeric:tabular-nums}
th{text-align:left;color:var(--text-secondary);font-weight:500;border-bottom:1px solid var(--axis);padding:6px 8px;white-space:nowrap}
td{border-bottom:1px solid var(--grid);padding:6px 8px;vertical-align:top}
td.n,th.n{text-align:right}
.tablewrap{overflow:auto;max-height:520px;margin-top:10px}
button.action{font:inherit;font-weight:600;border:0;border-radius:8px;background:var(--text-primary);color:var(--surface-1);padding:8px 14px;cursor:pointer}
textarea{width:100%;min-height:200px;margin-top:10px;font:13px/1.5 Consolas,"Cascadia Mono",monospace;background:var(--page);color:var(--text-primary);border:1px solid var(--ring);border-radius:8px;padding:10px}
details summary{cursor:pointer;font-weight:600}
footer{color:var(--text-secondary);font-size:13px;margin-top:24px;line-height:1.6}
:focus-visible{outline:2px solid var(--series-1);outline-offset:2px}
.empty{padding:30px 0;color:var(--text-secondary)}
@media print{.filters,button,textarea{display:none}.card{break-inside:avoid}}
</style>
</head>
<body class="viz-root">
<main>
  <header>
    <h1>Basement broadband</h1>
    <p class="sub">Automatic speed tests from this PC, about once an hour. Page updated <span id="gen">__GENERATED__</span>.</p>
  </header>

  <section class="card" id="heroCard"></section>

  <div class="filters" role="group" aria-label="Time range">
    <span>Show</span>
    <button data-r="1">Last 24 hours</button>
    <button data-r="7" aria-pressed="true">Last 7 days</button>
    <button data-r="30">Last 30 days</button>
    <button data-r="0">Everything</button>
  </div>

  <section class="tiles" id="tiles" aria-label="Summary for the chosen time range"></section>

  <section class="card">
    <h2>Download and upload speed</h2>
    <p class="note" id="c1note"></p>
    <div class="legend" id="legend1">
      <span><i style="background:var(--series-1)"></i>Download</span>
      <span><i style="background:var(--series-2)"></i>Upload</span>
      <span><i class="band"></i>Target range</span>
      <span class="flag bad" style="font-weight:500"><svg viewBox="0 0 16 16" aria-hidden="true"><path d="M4 4l8 8M12 4l-8 8" stroke="currentColor" stroke-width="2.4" stroke-linecap="round"/></svg>Connection lost</span>
    </div>
    <div class="chart" id="chart1"></div>
  </section>

  <section class="card">
    <h2>Average download by time of day</h2>
    <p class="note">Shows whether the connection slows down at busy times, such as evenings.</p>
    <div class="chart" id="chart2" style="margin-top:8px"></div>
  </section>

  <section class="card">
    <h2>Connection failures</h2>
    <p class="note">Each test checks the router first, so a failure shows which side dropped: the broadband line, or the Wi-Fi between this PC and the router.</p>
    <div id="drops"></div>
    <div style="margin-top:14px;display:flex;gap:10px;align-items:center;flex-wrap:wrap">
      <button class="action" id="copyBtn">Copy summary for Virgin Media</button>
      <span class="note" id="copyMsg" aria-live="polite"></span>
    </div>
    <textarea id="summary" readonly aria-label="Summary text"></textarea>
  </section>

  <section class="card">
    <details id="allDetails"><summary>Every test in this range</summary>
      <div class="tablewrap"><table id="allTable"></table></div>
    </details>
  </section>

  <footer>
    Each test checks the router, then measures ping, then downloads and uploads data to Cloudflare's speed test servers over four connections for about 8 seconds each way.
    Results are kept in <b>speedlog.csv</b> in the same folder, which opens in Excel.
    The PC has to be switched on and awake for a test to run.
    <span id="alertsNote" hidden><br>Phone alerts: in the free ntfy app, subscribe to the topic <b id="topicName"></b> to hear when the connection drops or slows, plus a summary on Sunday evenings.</span>
  </footer>
</main>

<script id="csvdata" type="text/plain">__CSV_BASE64__</script>
<script>
'use strict';
const TARGET_LOW = Number('__TARGET_LOW__') || 200, TARGET_HIGH = Number('__TARGET_HIGH__') || 300;
const TOPIC = '__NTFY_TOPIC__';
if (TOPIC && !TOPIC.startsWith('__')) { document.getElementById('topicName').textContent = TOPIC; document.getElementById('alertsNote').hidden = false; }
const $ = s => document.querySelector(s);
const el = (tag, attrs, text) => { const e = document.createElement(tag); if (attrs) for (const k in attrs) e.setAttribute(k, attrs[k]); if (text != null) e.textContent = text; return e; };
const SVGNS = 'http://www.w3.org/2000/svg';
const sv = (tag, attrs) => { const e = document.createElementNS(SVGNS, tag); for (const k in attrs || {}) e.setAttribute(k, attrs[k]); return e; };

/* ---- data ---- */
function decodeCsv() {
  const raw = $('#csvdata').textContent.trim();
  if (!raw || raw.startsWith('__')) return '';
  const bin = atob(raw); const bytes = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  return new TextDecoder('utf-8').decode(bytes).replace(/^﻿/, '');
}
function parseCsv(text) {
  const rows = []; let row = [], f = '', q = false;
  for (let i = 0; i < text.length; i++) {
    const c = text[i];
    if (q) { if (c === '"') { if (text[i + 1] === '"') { f += '"'; i++; } else q = false; } else f += c; }
    else if (c === '"') q = true;
    else if (c === ',') { row.push(f); f = ''; }
    else if (c === '\n' || c === '\r') { if (c === '\r' && text[i + 1] === '\n') i++; row.push(f); rows.push(row); row = []; f = ''; }
    else f += c;
  }
  if (f || row.length) { row.push(f); rows.push(row); }
  const head = rows.shift() || [];
  return rows.filter(r => r.length > 1).map(r => { const o = {}; head.forEach((h, k) => o[h] = r[k] ?? ''); return o; });
}
const num = v => (v === '' || v == null || isNaN(+v)) ? null : +v;
const ALL = parseCsv(decodeCsv()).map(r => ({
  time: new Date(r.Time.replace(' ', 'T')), status: r.Status || '', down: num(r.DownloadMbps), up: num(r.UploadMbps),
  ping: num(r.PingMs), jitter: num(r.JitterMs), router: num(r.RouterPingMs), conn: r.Connection || '', net: r.Network || '',
  signal: num(r.SignalPct), link: num(r.LinkMbps), server: r.Server || '', note: r.Note || ''
})).filter(r => !isNaN(r.time)).sort((a, b) => a.time - b.time);

const FAIL = {
  'NO INTERNET': 'Broadband down: the router answered but the internet did not',
  'NO ROUTER': 'Wi-Fi or eero problem: this PC could not reach the router',
  'NO NETWORK': 'This PC had no network connection at all',
  'TEST ERROR': 'The test server failed, but the internet was reachable'
};
const isDrop = r => r.status === 'NO INTERNET' || r.status === 'NO ROUTER' || r.status === 'NO NETWORK';
const isOk = r => r.status === 'OK' && r.down != null;

/* ---- formatting ---- */
const fmtN = (v, d = 0) => v == null ? '–' : v.toLocaleString('en-GB', {maximumFractionDigits: d, minimumFractionDigits: d});
const dayFmt = new Intl.DateTimeFormat('en-GB', {weekday: 'short', day: 'numeric', month: 'short'});
const timeFmt = new Intl.DateTimeFormat('en-GB', {hour: '2-digit', minute: '2-digit'});
const fullFmt = d => `${dayFmt.format(d)} ${timeFmt.format(d)}`;
const mean = a => a.length ? a.reduce((s, x) => s + x, 0) / a.length : null;
function median(a) { if (!a.length) return null; const s = a.slice().sort((x, y) => x - y), m = s.length >> 1; return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2; }
const ICON_X = '<svg viewBox="0 0 16 16" aria-hidden="true"><path d="M4 4l8 8M12 4l-8 8" stroke="currentColor" stroke-width="2.4" stroke-linecap="round"/></svg>';
const ICON_OK = '<svg viewBox="0 0 16 16" aria-hidden="true"><path d="M3 8.5l3.2 3L13 4.5" fill="none" stroke="currentColor" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"/></svg>';

/* ---- range ---- */
let rangeDays = 7;
function inRange() {
  if (!ALL.length) return [];
  if (!rangeDays) return ALL;
  const end = ALL[ALL.length - 1].time.getTime(), start = end - rangeDays * 864e5;
  return ALL.filter(r => r.time.getTime() > start);
}
document.querySelector('.filters').addEventListener('click', e => {
  const b = e.target.closest('button[data-r]'); if (!b) return;
  rangeDays = +b.dataset.r;
  for (const x of document.querySelectorAll('.filters button')) x.setAttribute('aria-pressed', x === b ? 'true' : 'false');
  render();
});

/* ---- hero ---- */
function renderHero() {
  const box = $('#heroCard'); box.innerHTML = '';
  if (!ALL.length) { box.append(el('p', {class: 'empty'}, 'No tests yet. The first result appears here after the logger runs.')); return; }
  const last = ALL[ALL.length - 1], lastOk = [...ALL].reverse().find(isOk);
  const hero = el('div', {class: 'hero'});
  const left = el('div');
  left.append(el('div', {class: 'sub', style: 'margin:0 0 6px'}, `Latest test, ${fullFmt(last.time)}`));
  if (isOk(last)) {
    const big = el('div', {class: 'big'}); big.textContent = fmtN(last.down); big.append(el('small', null, 'Mbps download'));
    left.append(big);
  } else {
    const f = el('div', {class: 'flag bad', style: 'font-size:22px'}); f.innerHTML = ICON_X; f.append(document.createTextNode(FAIL[last.status] || last.status));
    left.append(f);
  }
  hero.append(left);
  const meta = el('div', {class: 'herometa'});
  const add = (k, v) => { meta.append(el('span', null, k)); meta.append(el('b', null, v)); };
  if (isOk(last)) { add('Upload', `${fmtN(last.up)} Mbps`); add('Ping', `${fmtN(last.ping)} ms`); }
  if (last.conn) add('Connection', last.conn + (last.net ? ` (${last.net})` : ''));
  if (last.signal != null) add('Wi-Fi signal', `${last.signal}%` + (last.link ? `, link ${fmtN(last.link)} Mbps` : ''));
  if (last.server) add('Test server', last.server);
  hero.append(meta);
  box.append(hero);
  if (isOk(last)) {
    const v = el('p', {class: 'verdict'});
    const ok = last.down >= TARGET_LOW;
    const flag = el('span', {class: 'flag ' + (ok ? 'ok' : 'bad')}); flag.innerHTML = ok ? ICON_OK : ICON_X;
    flag.append(document.createTextNode(ok ? `Within the ${TARGET_LOW}–${TARGET_HIGH} Mbps target` : `Below the ${TARGET_LOW} Mbps target`));
    v.append(flag); box.append(v);
  } else if (lastOk) box.append(el('p', {class: 'verdict'}, `Last good test: ${fmtN(lastOk.down)} Mbps at ${fullFmt(lastOk.time)}.`));
}

/* ---- tiles ---- */
function tile(v, unit, label) {
  const t = el('div', {class: 'tile'}); const vv = el('div', {class: 'v'}, v); if (unit) vv.append(el('small', null, unit));
  t.append(vv, el('div', {class: 'l'}, label)); return t;
}
function renderTiles(rows) {
  const box = $('#tiles'); box.innerHTML = '';
  const ok = rows.filter(isOk), downs = ok.map(r => r.down), ups = ok.map(r => r.up).filter(v => v != null), pings = ok.map(r => r.ping).filter(v => v != null);
  const drops = rows.filter(isDrop).length;
  const atTarget = downs.length ? Math.round(downs.filter(v => v >= TARGET_LOW).length / downs.length * 100) : null;
  box.append(
    tile(fmtN(mean(downs)), 'Mbps', 'Average download'),
    tile(fmtN(downs.length ? Math.min(...downs) : null), 'Mbps', 'Slowest download'),
    tile(atTarget == null ? '–' : atTarget + '%', '', `Tests at ${TARGET_LOW} Mbps or more`),
    tile(fmtN(mean(ups)), 'Mbps', 'Average upload'),
    tile(fmtN(median(pings)), 'ms', 'Typical ping'),
    tile(String(drops), '', drops === 1 ? 'Connection failure' : 'Connection failures')
  );
}

/* ---- chart helpers ---- */
function niceMax(v) { const steps = [50, 100, 150, 200, 250, 300, 400, 500, 600, 800, 1000, 1200, 1500, 2000, 2500, 3000, 5000, 10000]; for (const s of steps) if (v <= s) return s; return Math.ceil(v / 1000) * 1000; }
function ticksFor(max) { const n = max <= 300 ? (max / 50 > 6 ? 100 : 50) : max <= 1000 ? (max <= 600 ? 100 : 200) : max / 5; const out = []; for (let v = 0; v <= max + 1e-9; v += n) out.push(v); return out; }
function makeTip(host) { let t = host.querySelector('.tip'); if (!t) { t = el('div', {class: 'tip', role: 'status'}); t.hidden = true; host.append(t); } return t; }
function placeTip(tip, host, x, y) {
  tip.hidden = false; const hw = host.clientWidth, tw = tip.offsetWidth;
  let left = x + 14; if (left + tw > hw) left = x - tw - 14; tip.style.left = Math.max(0, left) + 'px'; tip.style.top = Math.max(0, y - 10) + 'px';
}
function tipRow(tip, color, value, label) { const r = el('div', {class: 'r'}); const i = el('i'); i.style.background = color; r.append(i, el('b', null, value), el('span', null, label)); tip.append(r); }

/* ---- chart 1: speeds over time ---- */
function renderChart1(rows) {
  const host = $('#chart1'); host.innerHTML = '';
  const ok = rows.filter(isOk);
  if (!rows.length) { host.append(el('p', {class: 'empty'}, 'No tests in this range.')); $('#c1note').textContent = ''; return; }
  const W = Math.max(320, host.clientWidth), H = 312, m = {l: 44, r: 82, t: 26, b: 30}, iw = W - m.l - m.r, ih = H - m.t - m.b;
  const maxV = niceMax(Math.max(TARGET_HIGH * 1.07, ...ok.map(r => Math.max(r.down, r.up || 0))));
  const t0 = rows[0].time.getTime(), t1 = Math.max(rows[rows.length - 1].time.getTime(), t0 + 3600e3);
  const X = t => m.l + (t - t0) / (t1 - t0) * iw, Y = v => m.t + ih - v / maxV * ih;
  const svg = sv('svg', {viewBox: `0 0 ${W} ${H}`, height: H, role: 'img', 'aria-label': `Download and upload speeds, ${rows.length} tests`});
  // target band
  svg.append(sv('rect', {x: m.l, y: Y(TARGET_HIGH), width: iw, height: Y(TARGET_LOW) - Y(TARGET_HIGH), fill: 'var(--band)'}));
  // grid + y ticks
  for (const v of ticksFor(maxV)) {
    svg.append(sv('line', {x1: m.l, x2: m.l + iw, y1: Y(v), y2: Y(v), stroke: v === 0 ? 'var(--axis)' : 'var(--grid)', 'stroke-width': 1}));
    const tx = sv('text', {x: m.l - 8, y: Y(v) + 4, 'text-anchor': 'end'}); tx.textContent = v; svg.append(tx);
  }
  const yl = sv('text', {x: m.l - 8, y: m.t - 14, 'text-anchor': 'end'}); yl.textContent = 'Mbps'; svg.append(yl);
  const bl = sv('text', {x: m.l + iw - 6, y: Y(TARGET_HIGH) + 15, 'text-anchor': 'end'}); bl.textContent = `Target ${TARGET_LOW}–${TARGET_HIGH}`; svg.append(bl);
  // x ticks
  const span = t1 - t0; const day = 864e5;
  const step = span <= 1.5 * day ? 3 * 3600e3 : span <= 3 * day ? 12 * 3600e3 : span <= 16 * day ? day : span <= 60 * day ? 7 * day : 30 * day;
  let first = new Date(t0); first.setMinutes(0, 0, 0);
  if (step >= day) first.setHours(0); else first.setHours(Math.ceil(first.getHours() / (step / 3600e3)) * (step / 3600e3));
  for (let t = first.getTime(); t <= t1; t += step) {
    if (t < t0) continue;
    const d = new Date(t);
    if (step >= day && d.getHours() !== 0) { d.setHours(0, 0, 0, 0); }
    const x = X(t);
    svg.append(sv('line', {x1: x, x2: x, y1: m.t + ih, y2: m.t + ih + 4, stroke: 'var(--axis)'}));
    const tx = sv('text', {x, y: H - 8, 'text-anchor': 'middle'});
    tx.textContent = step < day ? (d.getHours() === 0 ? dayFmt.format(d).split(' ').slice(0, 2).join(' ') : timeFmt.format(d)) : step < 30 * day ? new Intl.DateTimeFormat('en-GB', step < 7 * day ? {weekday: 'short', day: 'numeric'} : {day: 'numeric', month: 'short'}).format(d) : new Intl.DateTimeFormat('en-GB', {month: 'short', year: '2-digit'}).format(d);
    svg.append(tx);
  }
  // lines (broken across failures)
  const gapMs = 3.5 * 3600e3;
  function path(key) {
    let d = '', prev = null;
    for (const r of rows) {
      if (!isOk(r) || r[key] == null) { prev = null; continue; }
      const t = r.time.getTime();
      d += (prev == null || t - prev > gapMs ? 'M' : 'L') + X(t).toFixed(1) + ',' + Y(r[key]).toFixed(1);
      prev = t;
    }
    return d;
  }
  const single = ok.length < 3;
  for (const [key, color] of [['up', 'var(--series-2)'], ['down', 'var(--series-1)']]) {
    svg.append(sv('path', {d: path(key), fill: 'none', stroke: color, 'stroke-width': 2, 'stroke-linejoin': 'round', 'stroke-linecap': 'round'}));
    if (single) for (const r of ok) if (r[key] != null) svg.append(sv('circle', {cx: X(r.time.getTime()), cy: Y(r[key]), r: 4, fill: color, stroke: 'var(--surface-1)', 'stroke-width': 2}));
  }
  // failures
  for (const r of rows.filter(isDrop)) {
    const x = X(r.time.getTime()), y = m.t + ih - 9;
    const g = sv('g', {stroke: 'var(--critical)', 'stroke-width': 2.4, 'stroke-linecap': 'round'});
    g.append(sv('path', {d: `M${x - 4},${y - 4}L${x + 4},${y + 4}M${x + 4},${y - 4}L${x - 4},${y + 4}`}));
    svg.append(g);
  }
  // direct labels at the right end
  const lastOk = ok[ok.length - 1];
  if (lastOk) {
    let yd = Y(lastOk.down), yu = lastOk.up != null ? Y(lastOk.up) : null;
    if (yu != null && Math.abs(yd - yu) < 16) { if (yd < yu) { yd -= 8; yu += 8; } else { yd += 8; yu -= 8; } }
    const ld = sv('text', {x: m.l + iw + 8, y: yd + 4}); ld.textContent = `Download ${fmtN(lastOk.down)}`; ld.style.fill = 'var(--text-primary)'; svg.append(ld);
    if (yu != null) { const lu = sv('text', {x: m.l + iw + 8, y: yu + 4}); lu.textContent = `Upload ${fmtN(lastOk.up)}`; lu.style.fill = 'var(--text-primary)'; svg.append(lu); }
  }
  // crosshair layer
  const cross = sv('line', {y1: m.t, y2: m.t + ih, stroke: 'var(--axis)', 'stroke-width': 1, visibility: 'hidden'});
  const dotD = sv('circle', {r: 4, fill: 'var(--series-1)', stroke: 'var(--surface-1)', 'stroke-width': 2, visibility: 'hidden'});
  const dotU = sv('circle', {r: 4, fill: 'var(--series-2)', stroke: 'var(--surface-1)', 'stroke-width': 2, visibility: 'hidden'});
  const hit = sv('rect', {x: m.l, y: m.t, width: iw, height: ih + 6, fill: 'transparent', tabindex: 0, 'aria-label': 'Chart: use left and right arrow keys to step through tests'});
  svg.append(cross, dotU, dotD, hit);
  host.append(svg);
  const tip = makeTip(host);
  const times = rows.map(r => r.time.getTime());
  let idx = -1;
  function show(i) {
    idx = clamp(i, 0, rows.length - 1); const r = rows[idx]; const x = X(times[idx]);
    const sx = host.clientWidth / W;
    cross.setAttribute('x1', x); cross.setAttribute('x2', x); cross.setAttribute('visibility', 'visible');
    for (const [dot, key] of [[dotD, 'down'], [dotU, 'up']]) {
      if (isOk(r) && r[key] != null) { dot.setAttribute('cx', x); dot.setAttribute('cy', Y(r[key])); dot.setAttribute('visibility', 'visible'); } else dot.setAttribute('visibility', 'hidden');
    }
    tip.innerHTML = ''; tip.append(el('div', {class: 't'}, fullFmt(r.time)));
    if (isOk(r)) {
      tipRow(tip, 'var(--series-1)', `${fmtN(r.down)} Mbps`, 'download');
      if (r.up != null) tipRow(tip, 'var(--series-2)', `${fmtN(r.up)} Mbps`, 'upload');
      if (r.ping != null) tip.append(el('div', {class: 'r'}, `Ping ${fmtN(r.ping)} ms`));
      if (r.signal != null) tip.append(el('div', {class: 'r'}, `Wi-Fi signal ${r.signal}%`));
    } else {
      const f = el('div', {class: 'flag bad'}); f.innerHTML = ICON_X; f.append(document.createTextNode(FAIL[r.status] || r.status)); tip.append(f);
    }
    placeTip(tip, host, x * sx, Y(isOk(r) ? r.down : 0) * sx);
  }
  function hide() { cross.setAttribute('visibility', 'hidden'); dotD.setAttribute('visibility', 'hidden'); dotU.setAttribute('visibility', 'hidden'); tip.hidden = true; }
  function nearest(px) { const t = t0 + (px - m.l) / iw * (t1 - t0); let lo = 0, hi = times.length - 1; while (lo < hi) { const mid = (lo + hi) >> 1; if (times[mid] < t) lo = mid + 1; else hi = mid; } if (lo > 0 && t - times[lo - 1] < times[lo] - t) lo--; return lo; }
  hit.addEventListener('pointermove', e => { const r = svg.getBoundingClientRect(); show(nearest((e.clientX - r.left) * W / r.width)); });
  hit.addEventListener('pointerleave', hide);
  hit.addEventListener('focus', () => show(rows.length - 1));
  hit.addEventListener('blur', hide);
  hit.addEventListener('keydown', e => { if (e.key === 'ArrowLeft') { e.preventDefault(); show(idx - 1); } else if (e.key === 'ArrowRight') { e.preventDefault(); show(idx + 1); } });
  const below = ok.filter(r => r.down < TARGET_LOW).length;
  $('#c1note').textContent = ok.length ? `${ok.length} successful test${ok.length === 1 ? '' : 's'} in this range; ${below} below ${TARGET_LOW} Mbps.` : 'No successful tests in this range.';
}
const clamp = (v, a, b) => Math.min(b, Math.max(a, v));

/* ---- chart 2: by hour of day ---- */
function renderChart2(rows) {
  const host = $('#chart2'); host.innerHTML = '';
  const ok = rows.filter(isOk);
  if (!ok.length) { host.append(el('p', {class: 'empty'}, 'No successful tests in this range.')); return; }
  const by = Array.from({length: 24}, () => []);
  for (const r of ok) by[r.time.getHours()].push(r.down);
  const avg = by.map(a => a.length ? mean(a) : null);
  const W = Math.max(320, host.clientWidth), H = 220, m = {l: 44, r: 70, t: 12, b: 28}, iw = W - m.l - m.r, ih = H - m.t - m.b;
  const maxV = niceMax(Math.max(TARGET_HIGH, ...avg.filter(v => v != null)));
  const Y = v => m.t + ih - v / maxV * ih, slot = iw / 24, bw = Math.max(4, slot - 2);
  const svg = sv('svg', {viewBox: `0 0 ${W} ${H}`, height: H, role: 'img', 'aria-label': 'Average download speed for each hour of the day'});
  for (const v of ticksFor(maxV)) {
    svg.append(sv('line', {x1: m.l, x2: m.l + iw, y1: Y(v), y2: Y(v), stroke: v === 0 ? 'var(--axis)' : 'var(--grid)'}));
    const tx = sv('text', {x: m.l - 8, y: Y(v) + 4, 'text-anchor': 'end'}); tx.textContent = v; svg.append(tx);
  }
  const tip = makeTip(host);
  avg.forEach((v, h) => {
    const x = m.l + h * slot + 1;
    if (h % 3 === 0) { const tx = sv('text', {x: x + bw / 2, y: H - 8, 'text-anchor': 'middle'}); tx.textContent = String(h).padStart(2, '0') + ':00'; svg.append(tx); }
    if (v == null) return;
    const top = Y(v), base = Y(0), r = Math.min(4, bw / 2, base - top);
    const p = sv('path', {d: `M${x},${base}V${top + r}Q${x},${top} ${x + r},${top}H${x + bw - r}Q${x + bw},${top} ${x + bw},${top + r}V${base}Z`, fill: 'var(--series-1)', tabindex: 0, 'aria-label': `${String(h).padStart(2, '0')}:00, average ${Math.round(v)} Mbps from ${by[h].length} tests`});
    const showTip = () => {
      const sx = host.clientWidth / W;
      tip.innerHTML = ''; tip.append(el('div', {class: 't'}, `${String(h).padStart(2, '0')}:00 to ${String((h + 1) % 24).padStart(2, '0')}:00`));
      tipRow(tip, 'var(--series-1)', `${fmtN(v)} Mbps`, 'average download');
      tip.append(el('div', {class: 'r'}, `${by[h].length} test${by[h].length === 1 ? '' : 's'}, slowest ${fmtN(Math.min(...by[h]))} Mbps`));
      placeTip(tip, host, (x + bw) * sx, top * sx);
      p.setAttribute('opacity', '.8');
    };
    const hideTip = () => { tip.hidden = true; p.removeAttribute('opacity'); };
    p.addEventListener('pointerenter', showTip); p.addEventListener('pointerleave', hideTip); p.addEventListener('focus', showTip); p.addEventListener('blur', hideTip);
    svg.append(p);
  });
  svg.append(sv('line', {x1: m.l, x2: m.l + iw, y1: Y(TARGET_LOW), y2: Y(TARGET_LOW), stroke: 'var(--text-secondary)', 'stroke-dasharray': '4 4'}));
  const tl = sv('text', {x: m.l + iw + 8, y: Y(TARGET_LOW) + 4}); tl.textContent = `${TARGET_LOW} Mbps`; svg.append(tl);
  host.append(svg);
}

/* ---- failures + summary ---- */
function renderDrops(rows) {
  const box = $('#drops'); box.innerHTML = '';
  const drops = rows.filter(r => isDrop(r) || r.status === 'TEST ERROR');
  if (!drops.length) { const p = el('p', {class: 'flag ok', style: 'margin-top:12px'}); p.innerHTML = ICON_OK; p.append(document.createTextNode('No connection failures in this range.')); box.append(p); }
  else {
    const t = el('table'); const hr = el('tr');
    for (const h of ['When', 'What happened', 'Router ping', 'Connection']) hr.append(el('th', null, h));
    t.append(hr);
    for (const r of drops.slice().reverse()) {
      const tr = el('tr');
      tr.append(el('td', null, fullFmt(r.time)));
      const td = el('td'); const f = el('span', {class: 'flag ' + (r.status === 'TEST ERROR' ? '' : 'bad')}); f.innerHTML = ICON_X; f.append(document.createTextNode(FAIL[r.status] || r.status)); td.append(f);
      if (r.note) td.append(el('div', {class: 'note'}, r.note));
      tr.append(td, el('td', null, r.router != null ? `${fmtN(r.router)} ms` : 'no reply'), el('td', null, r.conn || '–'));
      t.append(tr);
    }
    const wrap = el('div', {class: 'tablewrap'}); wrap.append(t); box.append(wrap);
  }
  $('#summary').value = summaryText(rows);
}
function summaryText(rows) {
  if (!rows.length) return 'No tests in this range yet.';
  const ok = rows.filter(isOk), downs = ok.map(r => r.down), ups = ok.map(r => r.up).filter(v => v != null), pings = ok.map(r => r.ping).filter(v => v != null);
  const drops = rows.filter(isDrop), first = rows[0].time, last = rows[rows.length - 1].time;
  const conns = [...new Set(rows.map(r => r.conn + (r.net ? ` (${r.net})` : '')).filter(Boolean))];
  const L = [];
  L.push(`Broadband speed log, ${dayFmt.format(first)} to ${dayFmt.format(last)} ${last.getFullYear()}`);
  L.push(`${rows.length} automatic tests, roughly hourly, from a PC in the basement${conns.length ? ' on ' + conns.join(', ') : ''}.`);
  L.push('');
  if (ok.length) {
    L.push(`Download: average ${fmtN(mean(downs))} Mbps, slowest ${fmtN(Math.min(...downs))} Mbps, fastest ${fmtN(Math.max(...downs))} Mbps.`);
    L.push(`Tests at ${TARGET_LOW} Mbps or more: ${Math.round(downs.filter(v => v >= TARGET_LOW).length / downs.length * 100)}% (${downs.filter(v => v >= TARGET_LOW).length} of ${downs.length}).`);
    if (ups.length) L.push(`Upload: average ${fmtN(mean(ups))} Mbps.`);
    if (pings.length) L.push(`Ping: typically ${fmtN(median(pings))} ms.`);
    const by = Array.from({length: 24}, () => []); for (const r of ok) by[r.time.getHours()].push(r.down);
    const hrs = by.map((a, h) => ({h, v: mean(a), n: a.length})).filter(x => x.n >= 2).sort((a, b) => a.v - b.v);
    if (hrs.length >= 6) L.push(`Slowest time of day: ${String(hrs[0].h).padStart(2, '0')}:00 to ${String((hrs[0].h + 1) % 24).padStart(2, '0')}:00, average ${fmtN(hrs[0].v)} Mbps.`);
  }
  L.push('');
  if (drops.length) {
    const net = drops.filter(r => r.status === 'NO INTERNET').length;
    L.push(`Connection failures: ${drops.length}${net ? `, of which ${net} had the router responding but no internet (broadband side)` : ''}.`);
    for (const r of drops) L.push(`  ${fullFmt(r.time)}: ${FAIL[r.status] || r.status}`);
  } else L.push('Connection failures: none.');
  L.push('');
  L.push(`Measured against Cloudflare speed test servers, four parallel connections, about 8 seconds each way.`);
  return L.join('\n');
}
$('#copyBtn').addEventListener('click', async () => {
  const txt = $('#summary').value;
  try { await navigator.clipboard.writeText(txt); $('#copyMsg').textContent = 'Copied. Paste it into your message or webchat.'; }
  catch { $('#summary').select(); document.execCommand && document.execCommand('copy'); $('#copyMsg').textContent = 'Selected. Press Ctrl+C to copy.'; }
});

/* ---- full table ---- */
function renderTable(rows) {
  const t = $('#allTable'); t.innerHTML = '';
  const hr = el('tr');
  for (const [h, n] of [['When'], ['Result'], ['Download', 1], ['Upload', 1], ['Ping', 1], ['Router', 1], ['Connection'], ['Signal', 1], ['Server'], ['Note']]) hr.append(el('th', n ? {class: 'n'} : null, h));
  t.append(hr);
  for (const r of rows.slice().reverse()) {
    const tr = el('tr');
    tr.append(el('td', null, fullFmt(r.time)), el('td', null, r.status === 'OK' ? 'OK' : (FAIL[r.status] ? r.status.toLowerCase() : r.status)),
      el('td', {class: 'n'}, r.down != null ? fmtN(r.down, 1) : '–'), el('td', {class: 'n'}, r.up != null ? fmtN(r.up, 1) : '–'),
      el('td', {class: 'n'}, r.ping != null ? fmtN(r.ping) + ' ms' : '–'), el('td', {class: 'n'}, r.router != null ? fmtN(r.router) + ' ms' : '–'),
      el('td', null, r.conn + (r.net ? ` (${r.net})` : '')), el('td', {class: 'n'}, r.signal != null ? r.signal + '%' : '–'), el('td', null, r.server), el('td', null, r.note));
    t.append(tr);
  }
}

function render() {
  const rows = inRange();
  renderTiles(rows); renderChart1(rows); renderChart2(rows); renderDrops(rows);
  if ($('#allDetails').open) renderTable(rows);
}
$('#allDetails').addEventListener('toggle', () => { if ($('#allDetails').open) renderTable(inRange()); });
let rt = 0; addEventListener('resize', () => { clearTimeout(rt); rt = setTimeout(render, 150); });
if (ALL.length) { const span = ALL[ALL.length - 1].time - ALL[0].time; if (span < 2 * 864e5) { rangeDays = 1; for (const b of document.querySelectorAll('.filters button')) b.setAttribute('aria-pressed', b.dataset.r === '1' ? 'true' : 'false'); } }
renderHero(); render();
</script>
</body>
</html>
'@
}

# ---------------------------------------------------------------- main

try {
    if ($Uninstall) { Uninstall-Logger }
    elseif ($Install) { Install-Logger }
    else {
        if ($Show) { Write-Host ''; Write-Host 'Basement speed test' -ForegroundColor Cyan }
        [void](Invoke-AndReport)
    }
} catch {
    Write-ErrLog ($_ | Out-String)
    if ($Show -or $Install -or $Uninstall) {
        Write-Host ''
        Write-Host "Something went wrong: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "Details were saved to errors.log in this folder."
        if ($Install -or $Uninstall) { Read-Host 'Press Enter to close this window' }
    }
    exit 1
}
