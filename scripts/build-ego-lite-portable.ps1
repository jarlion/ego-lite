<#
.SYNOPSIS
    从 Citro Labs 官方 Omaha 更新服务在线获取 ego (lite) 安装包，并构建免安装便携版 zip。

.DESCRIPTION
    流程：
      1) POST Omaha update2 接口，取最新版本号、下载 URL、SHA256；
      2) 下载 ego-<ver>-x64.crx3 并校验 SHA256；
      3) 解析 CRX3 容器（Cr24 + version + header_len + zip），提取 mini_installer_uncompressed.exe；
      4) 运行安装器做用户级安装（--do-not-launch-chrome），安装到 %LOCALAPPDATA%\Citro Labs\ego lite；
      5) 复制安装目录为便携目录，写入 Start-ego-lite.bat / README.txt；
      6) 打包为 ego-lite-portable-<ver>.zip，输出 SHA256。

.NOTES
    仅用于在 GitHub Actions (windows-latest) 或本机 PowerShell 7 上复现便携包。
    官方安装器本身不提供桌面安装包下载页，桌面版只能走 Omaha 更新通道。
#>
[CmdletBinding()]
param(
    [string]$OutDir   = 'artifacts',
    [string]$WorkDir  = 'work',
    [string]$Version  = '0.0.0.0',                                # 0.0.0.0 = 取最新版本
    [string]$AppId    = '{712B23BF-E734-4038-BE42-D5736B6D9570}', # ego lite 应用 GUID
    [string]$OmahaUrl = 'https://update.citrolabs.ai/service/update2',
    [string]$InstallRoot,                                          # 安装后目录，默认自动定位
    [switch]$SkipInstall                                           # 仅下载/解包，不跑安装器
)

$ErrorActionPreference = 'Stop'

function Write-Step([string]$msg) { Write-Host "==> $msg" -ForegroundColor Cyan }

# ---------------------------------------------------------------- Omaha 查询
function Get-OmahaUpdate {
    param([string]$Url, [string]$AppId, [string]$Version)

    $economy = [ordered]@{
        '@os'          = 'win'
        '@updater'     = 'EgoUpdater'
        acceptformat   = 'crx3,download,puff,run,xz,zucc'
        apps           = @([ordered]@{
            appid        = $AppId
            enabled      = $true
            installdate  = -1
            ping         = @{ rd = -1 }
            updatecheck  = @{}
            version      = $Version
        })
        arch           = 'x64'
        dedup          = 'cr'
        hw             = @{ avx = $true; physmemory = 12; sse = $true; sse2 = $true; sse3 = $true
                            sse41 = $true; sse42 = $true; ssse3 = $true }
        ismachine      = $false
        os             = @{ arch = 'x86_64'; deviceformfactor = 'desktop'
                            platform = 'Windows'; version = '10.0.26300.9550' }
        prodversion    = '158.0.8127.89'
        protocol       = '4.0'
        requestid      = '{' + [guid]::NewGuid().ToString() + '}'
        sessionid      = '{' + [guid]::NewGuid().ToString() + '}'
        updaterversion = '158.0.8127.89'
    }
    $body = @{ request = $economy } | ConvertTo-Json -Depth 12 -Compress

    $raw = Invoke-WebRequest -Uri $Url -Method Post -Body $body -TimeoutSec 120 `
        -ContentType 'application/json' -Headers @{ 'User-Agent' = 'EgoUpdater/158.0.8127.89' } -UseBasicParsing
    $text = [string]$raw.Content
    # Omaha 响应带 JSON 防劫持前缀 ")]}'" ，需剥离后再解析
    if ($text.StartsWith(")]}'")) {
        $idx = $text.IndexOf("`n")
        $text = if ($idx -ge 0) { $text.Substring($idx + 1) } else { $text.Substring(4) }
    }
    $resp = $text | ConvertFrom-Json

    $app = @($resp.response.apps)[0]
    $uc  = $app.updatecheck
    if ($uc.status -ne 'ok') { throw "Omaha 返回状态异常: status=$($uc.status) (可能已是最新版本)" }

    $nextVer = $uc.nextversion
    $ops      = @(@($uc.pipelines)[0].operations)
    $dlOp     = $ops | Where-Object { $_.type -eq 'download' } | Select-Object -First 1
    $crxOp    = $ops | Where-Object { $_.type -eq 'crx3' }    | Select-Object -First 1
    if (-not $dlOp) { throw 'Omaha 响应中缺少 download 步骤' }
    $download  = @($dlOp.urls)[0].url
    $sha256    = $dlOp.out.sha256
    $target    = if ($crxOp -and $crxOp.path) { $crxOp.path } else { 'mini_installer_uncompressed.exe' }
    $arguments = if ($crxOp) { $crxOp.arguments } else { $null }

    [pscustomobject]@{
        Version  = $nextVer
        Url      = $download
        Sha256   = $sha256
        Size      = $dlOp.size
        Entry    = $target
        Arguments = $arguments
    }
}

# ---------------------------------------------------------------- CRX3 解包
function Expand-Crx3Entry {
    param([string]$CrxPath, [string]$DestDir, [string]$EntryName)

    if (-not (Test-Path $DestDir)) { New-Item -ItemType Directory -Path $DestDir -Force | Out-Null }

    $fs = [System.IO.File]::OpenRead($CrxPath)
    try {
        $magic = New-Object byte[] 4
        $null = $fs.Read($magic, 0, 4)
        $magicText = [System.Text.Encoding]::ASCII.GetString($magic)
        if ($magicText -ne 'Cr24') { throw "不是 CRX 容器: magic=$magicText" }

        $buf = New-Object byte[] 8
        $fs.Position = 4
        $null = $fs.Read($buf, 0, 8)
        $ver      = [BitConverter]::ToUInt32($buf, 0)
        $headerLen = [BitConverter]::ToUInt32($buf, 4)
        if ($ver -ne 3) { throw "不支持的 CRX 版本: $ver" }

        $dataStart = 12 + $headerLen
        Write-Host "    CRX3 header: $headerLen bytes, payload 起点 $dataStart, 总大小 $($fs.Length)"

        $zipPath = Join-Path $DestDir 'payload.zip'
        $out = [System.IO.File]::Open($zipPath, 'Create', 'Write')
        try {
            $fs.Position = $dataStart
            $fs.CopyTo($out)
        } finally { $out.Dispose() }
    } finally { $fs.Dispose() }

    # 校验 zip 头
    $zipHead = New-Object byte[] 4
    $zfs = [System.IO.File]::OpenRead($zipPath)
    try { $null = $zfs.Read($zipHead, 0, 4) } finally { $zfs.Dispose() }
    if ([System.Text.Encoding]::ASCII.GetString($zipHead) -ne 'PK' + [char]3 + [char]4) {
        throw '解出的 payload 不是有效 zip'
    }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
    try {
        $entry = if ($EntryName) { $zip.Entries | Where-Object { $_.Name -eq $EntryName } | Select-Object -First 1 }
                 else { $zip.Entries | Sort-Object Length -Descending | Select-Object -First 1 }
        if (-not $entry) { throw "payload.zip 中找不到 $EntryName" }
        $target = Join-Path $DestDir $entry.Name
        Write-Host "    提取 $($entry.Name) ($([math]::Round($entry.Length/1MB,1)) MB, 压缩 $([math]::Round($entry.CompressedLength/1MB,1)) MB)"
        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $true)
    } finally { $zip.Dispose() }

    Remove-Item $zipPath -Force -ErrorAction SilentlyContinue
    return $target
}

# ---------------------------------------------------------------- 主流程
$repoRoot = if ($PSScriptRoot) { Split-Path -Parent $PSScriptRoot } else { (Get-Location).Path }
if (-not [System.IO.Path]::IsPathRooted($OutDir))  { $OutDir  = Join-Path $repoRoot $OutDir }
if (-not [System.IO.Path]::IsPathRooted($WorkDir)) { $WorkDir = Join-Path $repoRoot $WorkDir }
New-Item -ItemType Directory -Path $OutDir, $WorkDir -Force | Out-Null

Write-Step '查询 Omaha 更新通道'
$upd = Get-OmahaUpdate -Url $OmahaUrl -AppId $AppId -Version $Version
Write-Host "    版本: $($upd.Version)"
Write-Host "    大小: $([math]::Round($upd.Size/1MB,1)) MB"
Write-Host "    SHA256: $($upd.Sha256)"
Write-Host "    URL: $($upd.Url.Split('?')[0])"

$crx = Join-Path $WorkDir "ego-$($upd.Version)-x64.crx3"

Write-Step "下载 $([System.IO.Path]::GetFileName($crx))"
if (Test-Path $crx) { Remove-Item $crx -Force }
# curl.exe 在 Windows 10/11 与 windows-latest runner 上均自带，比 Invoke-WebRequest 快
& curl.exe -sS -L --retry 3 --retry-delay 5 -o $crx $upd.Url
if ($LASTEXITCODE -ne 0) { throw "curl 下载失败，退出码 $LASTEXITCODE" }

Write-Step '校验 SHA256'
$actual = (Get-FileHash -Path $crx -Algorithm SHA256).Hash.ToLowerInvariant()
if ($actual -ne $upd.Sha256.ToLowerInvariant()) {
    throw "SHA256 不匹配：期望 $($upd.Sha256)，实际 $actual"
}
Write-Host "    OK: $actual"

Write-Step '解 CRX3 取得 mini_installer'
$extractDir = Join-Path $WorkDir 'extract'
$mini = Expand-Crx3Entry -CrxPath $crx -DestDir $extractDir -EntryName $upd.Entry
Write-Host "    $mini"

if (-not $InstallRoot) { $InstallRoot = Join-Path $env:LOCALAPPDATA 'Citro Labs\ego lite' }

if (-not $SkipInstall) {
    Write-Step '运行安装器（用户级安装，不启动应用）'
    if (Test-Path $InstallRoot) { Write-Host "    已有安装目录，先记录：$InstallRoot" }
    $proc = Start-Process -FilePath $mini -ArgumentList '--do-not-launch-chrome', '--ego-lite' -Wait -PassThru
    Write-Host "    安装器退出码: $($proc.ExitCode)"

    if (-not (Test-Path $InstallRoot)) {
        # 兜底：在常见位置搜索 ego.exe
        $cand = Get-ChildItem -Path (Join-Path $env:LOCALAPPDATA 'Citro Labs') -Recurse -Filter 'ego.exe' -ErrorAction SilentlyContinue |
                Where-Object { $_.FullName -match '\\Application\\ego\.exe$' } | Select-Object -First 1
        if ($cand) { $InstallRoot = Split-Path -Parent (Split-Path -Parent $cand.FullName) }
    }
    if (-not (Test-Path (Join-Path $InstallRoot 'Application\ego.exe'))) {
        $log = Get-ChildItem $env:TEMP -Filter '*installer*.log' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($log) { Write-Host "---- 安装日志尾部 ----"; Get-Content $log.FullName -Tail 40 }
        throw "安装失败：$InstallRoot\Application\ego.exe 不存在"
    }
    Write-Host "    安装目录: $InstallRoot"
}

Write-Step '组装便携目录'
$portableName = 'ego-lite-portable'
$staging = Join-Path $WorkDir $portableName
if (Test-Path $staging) { Remove-Item $staging -Recurse -Force }
New-Item -ItemType Directory -Path $staging -Force | Out-Null

# robocopy 比 Copy-Item 稳（长路径、大量文件）；退出码 < 8 视为成功
& robocopy $InstallRoot $staging /E /NFL /NDL /NJH /NJS /R:1 /W:1 | Out-Null
$rc = $LASTEXITCODE
if ($rc -ge 8) { throw "robocopy 复制失败，退出码 $rc" }

# 去掉可能残留的用户数据/日志，保证干净初始状态
foreach ($rel in 'debug.log', 'Application\debug.log', 'User Data') {
    $p = Join-Path $staging $rel
    if (Test-Path $p) { Remove-Item $p -Recurse -Force -ErrorAction SilentlyContinue }
}
New-Item -ItemType Directory -Path (Join-Path $staging 'User Data') -Force | Out-Null

$launcher = @"
@echo off
setlocal
set "ROOT=%~dp0"
start "" "%ROOT%Application\ego.exe" --user-data-dir="%ROOT%User Data" --no-first-run --no-default-browser-check
endlocal
"@
[System.IO.File]::WriteAllText((Join-Path $staging 'Start-ego-lite.bat'), ($launcher -replace "`r?`n", "`r`n"), [System.Text.Encoding]::GetEncoding(936))

$readme = @"
ego (lite) 便携版 $($upd.Version)
=====================================

构建方式：官方 Omaha 更新通道 ego-$($upd.Version)-x64.crx3（SHA256 $($upd.Sha256)）解出 mini_installer，
用户级安装后复制目录制作。构建时间：$(Get-Date -Format 'yyyy-MM-dd HH:mm')

【目录说明】
- Application\ego.exe            主程序入口
- Application\$($upd.Version)\   程序主体（Chromium 内核 + ego 业务组件）
- User Data\                     便携配置目录，缓存与登录态都写在这里，不碰系统盘
- Start-ego-lite.bat             启动器（带 --user-data-dir 指向包内 User Data）

【使用方法】
1. 把整个 ego-lite-portable 文件夹拷到目标 Win 电脑任意位置（建议非 C:\Program Files，避免权限问题）。
2. 双击 Start-ego-lite.bat 启动。
3. 想放 U 盘：连着文件夹一起拷，路径可随意变，User Data 跟随文件夹。

【注意】
- 无需安装、不写注册表、不需要管理员权限。
- 若目标机报缺少 vcruntime140.dll，装一下微软 VC++ 2015-2022 x64 运行库即可。
- 自动更新器（EgoUpdater）未随包安装，本便携版不会自动升级；需要新版本时重新从 Omaha 拉包制作。
- User Data 内为空的初始配置，未登录任何账号；如需重置配置，删除 User Data 文件夹内容后重启。
"@
$readmePath = Join-Path $staging 'README.txt'
# 用 UTF-8 带 BOM，Windows 记事本与 PowerShell 都能正确显示
[System.IO.File]::WriteAllText($readmePath, $readme, (New-Object System.Text.UTF8Encoding $true))

Write-Step '打包 zip'
$zipPath = Join-Path $OutDir "ego-lite-portable-$($upd.Version).zip"
if (Test-Path $zipPath) { Remove-Item $zipPath -Force }
Add-Type -AssemblyName System.IO.Compression.FileSystem
[System.IO.Compression.ZipFile]::CreateFromDirectory($staging, $zipPath, [System.IO.Compression.CompressionLevel]::Optimal, $true)

$zipInfo = Get-Item $zipPath
$zipSha  = (Get-FileHash $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
Write-Host "    产出: $zipPath"
Write-Host "    大小: $([math]::Round($zipInfo.Length/1MB,1)) MB"
Write-Host "    SHA256: $zipSha"

# 供 GitHub Actions 后续步骤使用
if ($env:GITHUB_OUTPUT) {
    "version=$($upd.Version)" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
    "zip=$zipPath"            | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
    "sha256=$zipSha"          | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8
}
if ($env:GITHUB_STEP_SUMMARY) {
    @"
## ego (lite) 便携版构建结果

| 项目 | 值 |
|---|---|
| 版本 | $($upd.Version) |
| 官方安装包 | ego-$($upd.Version)-x64.crx3（$([math]::Round($upd.Size/1MB,1)) MB） |
| 安装包 SHA256 | ``$($upd.Sha256)`` |
| 便携包 | $(Split-Path -Leaf $zipPath)（$([math]::Round($zipInfo.Length/1MB,1)) MB） |
| 便携包 SHA256 | ``$zipSha`` |
"@ | Out-File -FilePath $env:GITHUB_STEP_SUMMARY -Append -Encoding utf8
}

Write-Step '完成'
