<#
  从 ../src 和 ../Adguardhome/tools/dnsjson 重新编译 Windows 版。

  用法：
    .\build.ps1
    .\build.ps1 -Version v2026-12-02-pc

  产物：
    windows\AdGuardHome.exe
    windows\dnsjson.exe
#>

param(
    [string]$Version = 'v2026-12-02-pc'
)

$ErrorActionPreference = 'Stop'

$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$Repo = Split-Path -Parent $Here
$Src  = Join-Path $Repo 'src'
$Dns  = Join-Path $Repo 'Adguardhome\tools\dnsjson'

if (-not (Get-Command go -ErrorAction SilentlyContinue)) {
    throw '没找到 go，先装 Go 1.27+ 并把它加进 PATH'
}

$env:GOOS = 'windows'
$env:GOARCH = 'amd64'
$env:CGO_ENABLED = '0'
$env:GOFLAGS = '-mod=mod'
if (-not $env:GOPROXY) { $env:GOPROXY = 'https://goproxy.cn,direct' }

Write-Host "[*] 编译 AdGuardHome.exe ($Version)" -ForegroundColor Cyan
Push-Location $Src
try {
    $ldflags = "-s -w -X github.com/AdguardTeam/AdGuardHome/internal/version.version=$Version"
    & go build -trimpath -ldflags $ldflags -o (Join-Path $Here 'AdGuardHome.exe') .
    if ($LASTEXITCODE -ne 0) { throw "AdGuardHome 编译失败，exit=$LASTEXITCODE" }
} finally {
    Pop-Location
}

Write-Host '[*] 编译 dnsjson.exe' -ForegroundColor Cyan
Push-Location $Dns
try {
    & go build -trimpath -ldflags '-s -w' -o (Join-Path $Here 'dnsjson.exe') main.go
    if ($LASTEXITCODE -ne 0) { throw "dnsjson 编译失败，exit=$LASTEXITCODE" }
} finally {
    Pop-Location
}

Write-Host '[*] 重新生成 AdGuardHome.yaml' -ForegroundColor Cyan
Push-Location $Here
try {
    if (Get-Command python -ErrorAction SilentlyContinue) {
        & python _gen_yaml.py
    } else {
        Write-Host '[!] 没装 python，跳过 yaml 生成（用现有的）' -ForegroundColor Yellow
    }
} finally {
    Pop-Location
}

Get-ChildItem $Here -Filter *.exe | Select-Object Length, Name | Format-Table -AutoSize
Write-Host '[+] 完成。装之前先跑 install.ps1（管理员）' -ForegroundColor Green
