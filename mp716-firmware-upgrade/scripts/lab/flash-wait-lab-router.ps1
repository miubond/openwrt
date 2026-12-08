# 等待实验室路由器上线并刷入 1.0.30（保留配置）
param(
    [string]$RouterHost = '192.168.199.1',
    [string]$PackagePath = (Resolve-Path "$PSScriptRoot\..\..\build\MP716-1.0.30-release\MP716-1.0.30.bin").Path,
    [string]$ExpectedVersion = '1.0.30',
    [int]$WaitMinutes = 25,
    [string]$WifiSsid = 'MP716-4353',
    [string]$WifiFallback = 'MP716-3CF6',
    [string]$Password = $(if ($env:ROUTER_SSH_PASSWORD) { $env:ROUTER_SSH_PASSWORD } elseif ($env:ROUTER_ROOT_PASSWORD) { $env:ROUTER_ROOT_PASSWORD } else { 'admin' })
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $PackagePath)) { throw "Missing package: $PackagePath" }
$env:ROUTER_SSH_PASSWORD = $Password
$env:ROUTER_ROOT_PASSWORD = $Password
$flashScript = Join-Path $PSScriptRoot '..\run-release-flash-e2e.ps1'

function Test-RouterHttp {
    try {
        $pre = Invoke-RestMethod -Uri "http://${RouterHost}/cgi-bin/mp716/auth/prelogin" -TimeoutSec 6
        if ($pre.ok) { return $pre.data }
        return $null
    } catch { return $null }
}

function Try-Wifi($ssid) {
    $adapter = 'WLAN'
    $profiles = (netsh wlan show profiles | Select-String 'All User Profile\s*:\s*(.+)$').Matches | ForEach-Object { $_.Groups[1].Value.Trim() }
    if ($profiles -notcontains $ssid) { return $false }
    $orig = (netsh wlan show interfaces | Select-String '^\s*Profile\s*:\s*(.+)$').Matches.Groups[1].Value.Trim()
    if ($orig -ne $ssid) {
        netsh wlan connect "name=$ssid" "interface=$adapter" | Out-Null
        Start-Sleep -Seconds 8
    }
    $deadline = (Get-Date).AddSeconds(40)
    while ((Get-Date) -lt $deadline) {
        $ip = Get-NetIPAddress -InterfaceAlias $adapter -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -match '^192\.168\.199\.' } | Select-Object -First 1 -ExpandProperty IPAddress
        if ($ip -and (Test-RouterHttp)) { Write-Host "Wi-Fi $ssid OK on $ip"; return $true }
        Start-Sleep -Seconds 3
    }
    return $false
}

# 有线静态（若已设则跳过）
& (Join-Path $PSScriptRoot 'fix-lab-lan-ethernet.ps1') 2>$null | Out-Null

$deadline = (Get-Date).AddMinutes($WaitMinutes)
$wifiTried = $false
while ((Get-Date) -lt $deadline) {
    $data = Test-RouterHttp
    if ($data) {
        Write-Host "Router up firmware=$($data.firmwareVersion) boot=$($data.firmwareBoot.state)"
        if ($data.firmwareVersion -eq $ExpectedVersion -and $data.firmwareBoot.state -eq 'SUCCESS') {
            Write-Host 'ALREADY_ON_TARGET'
            exit 0
        }
        $env:CONFIRM_RELEASE_FLASH = 'YES'
        & $flashScript -PackagePath $PackagePath -RouterHost $RouterHost -Flash -ExpectedVersion $ExpectedVersion
        Write-Host 'FLASH_SUBMITTED waiting reboot...'
        Start-Sleep -Seconds 90
        $post = Test-RouterHttp
        if ($post -and $post.firmwareVersion -eq $ExpectedVersion) { Write-Host 'FLASH_OK'; exit 0 }
        throw 'Flash submitted but post-reboot check failed'
    }
    if (-not $wifiTried) {
        $wifiTried = $true
        if (Try-Wifi $WifiSsid) { continue }
        if ($WifiFallback -and (Try-Wifi $WifiFallback)) { continue }
    }
    Write-Host "waiting... $(Get-Date -Format 'HH:mm:ss')"
    Start-Sleep -Seconds 15
}
throw "Router not reachable at ${RouterHost} within ${WaitMinutes} minutes"