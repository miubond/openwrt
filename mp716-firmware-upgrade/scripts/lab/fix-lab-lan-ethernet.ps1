# 实验室：有线接 MP716 LAN 时无法识别路由器（169.254 / ping 走错 Wi-Fi 默认路由）
# 用法：
#   .\fix-lab-lan-ethernet.ps1           # 提权后设静态 192.168.199.100 并探测
#   .\fix-lab-lan-ethernet.ps1 -RenewDhcpOnly
#   .\fix-lab-lan-ethernet.ps1 -Restore    # 恢复 DHCP
param(
    [string]$RouterHost = '192.168.199.1',
    [string]$PcAddress = '192.168.199.100',
    [string]$Mask = '255.255.255.0',
    [string[]]$InterfacePatterns = @('Realtek PCIe GbE', 'Ethernet', '以太网'),
    [switch]$RenewDhcpOnly,
    [switch]$Restore
)

$ErrorActionPreference = 'Stop'

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = [Security.Principal.WindowsPrincipal]$id
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Find-LabEthernet {
    $adapters = Get-NetAdapter -Physical -ErrorAction SilentlyContinue |
        Where-Object { $_.Status -eq 'Up' -and $_.MediaType -match '802\.3' }
    foreach ($pat in $InterfacePatterns) {
        $hit = $adapters | Where-Object { $_.InterfaceDescription -like "*$pat*" -or $_.Name -like "*$pat*" } | Select-Object -First 1
        if ($hit) { return $hit }
    }
    $adapters | Where-Object { $_.Name -notmatch 'vEthernet|Virtual|Hyper-V' } | Select-Object -First 1
}

if (-not (Test-Admin)) {
    $argList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $MyInvocation.MyCommand.Path
    )
    if ($RenewDhcpOnly) { $argList += '-RenewDhcpOnly' }
    if ($Restore) { $argList += '-Restore' }
  if ($RouterHost -ne '192.168.199.1') { $argList += '-RouterHost'; $argList += $RouterHost }
    Write-Host '需要管理员权限以修改有线 IPv4 / 路由，正在请求 UAC…'
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argList -Wait
    exit $LASTEXITCODE
}

$nic = Find-LabEthernet
if (-not $nic) {
    throw '未找到已连接的有线网卡（802.3 Up）。请插好网线后重试。'
}

$name = $nic.Name
Write-Host "使用网卡: $name ($($nic.InterfaceDescription), $($nic.LinkSpeed))"

if ($Restore) {
    netsh interface ipv4 set address name="$name" dhcp | Out-Null
    netsh interface ipv4 set dns name="$name" dhcp | Out-Null
    Write-Host '已恢复 DHCP。'
    exit 0
}

if ($RenewDhcpOnly) {
    ipconfig /release "$name" | Out-Null
    Start-Sleep -Seconds 2
    ipconfig /renew "$name" | Out-Null
    $ip = (Get-NetIPAddress -InterfaceAlias $name -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notlike '169.254.*' } | Select-Object -First 1).IPAddress
    if ($ip) {
        Write-Host "DHCP 成功: $ip"
    } else {
        Write-Warning 'DHCP 仍未拿到 192.168.199.x，请改插 LAN1–LAN4（勿插 WAN）或去掉 -RenewDhcpOnly 使用静态 IP。'
    }
} else {
    netsh interface ipv4 set address name="$name" static $PcAddress $Mask $RouterHost 1 | Out-Null
    Write-Host "已设静态: $PcAddress -> 网关 $RouterHost"
}

# 强制 192.168.199.0/24 走有线，避免 Wi-Fi 默认路由抢走
$ifIndex = $nic.ifIndex
route delete $RouterHost 2>$null | Out-Null
route add $RouterHost mask 255.255.255.255 0.0.0.0 IF $ifIndex metric 1 | Out-Null

$ping = Test-Connection -ComputerName $RouterHost -Count 2 -Quiet -ErrorAction SilentlyContinue
Write-Host "Ping ${RouterHost}: $(if ($ping) { 'OK' } else { '失败' })"

if ($ping) {
    try {
        $pre = Invoke-RestMethod -Uri "http://${RouterHost}/cgi-bin/mp716/auth/prelogin" -TimeoutSec 8
        if ($pre.ok) {
            $v = $pre.data.firmwareVersion
            Write-Host "MP716 prelogin OK, firmwareVersion=$v"
            Write-Host "浏览器: http://${RouterHost}/"
            exit 0
        }
    } catch {
        Write-Warning "HTTP prelogin 失败: $($_.Exception.Message)"
    }
}

Write-Host @'

若仍失败，请逐项检查：
  1) 网线插在 LAN1–LAN4（机箱从左到右 LAN4…LAN1，最右是 WAN），勿插 WAN
  2) 路由器已上电且链路灯亮
  3) 实验室 LAN 一般为 192.168.199.1/24；新刷机未设密码时先打开 Web 完成 LAN 向导

'@
exit 1