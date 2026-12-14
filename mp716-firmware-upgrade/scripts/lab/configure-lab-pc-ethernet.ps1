# 实验室 PC 有线网：静态 192.168.199.100/24，网关/DNS 192.168.199.1
# 必须以管理员运行。网卡 InterfaceAlias 一般为「以太网」，连接名可能显示 MP716-4353。
#Requires -RunAsAdministrator
param(
  [string]$InterfaceAlias = '以太网',
  [string]$Ip = '192.168.199.100',
  [string]$Gateway = '192.168.199.1'
)
$ErrorActionPreference = 'Stop'
if (-not (Get-NetAdapter -Name $InterfaceAlias -ErrorAction SilentlyContinue)) {
  Write-Host 'Available adapters:'
  Get-NetAdapter | Format-Table Name, Status, InterfaceDescription
  throw "Interface not found: $InterfaceAlias"
}
Remove-NetIPAddress -InterfaceAlias $InterfaceAlias -Confirm:$false -ErrorAction SilentlyContinue
Remove-NetRoute -InterfaceAlias $InterfaceAlias -Confirm:$false -ErrorAction SilentlyContinue
New-NetIPAddress -InterfaceAlias $InterfaceAlias -IPAddress $Ip -PrefixLength 24 -DefaultGateway $Gateway
Set-DnsClientServerAddress -InterfaceAlias $InterfaceAlias -ServerAddresses $Gateway
Set-NetConnectionProfile -InterfaceAlias $InterfaceAlias -NetworkCategory Private -ErrorAction SilentlyContinue
Write-Host 'IPv4:'
Get-NetIPAddress -InterfaceAlias $InterfaceAlias -AddressFamily IPv4 | Format-Table
Write-Host 'Ping router:'
ping -n 3 $Gateway
Write-Host "Open: http://$Gateway/"