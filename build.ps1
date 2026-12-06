<#
.SYNOPSIS
    打包 Fika服务端配置.exe（内嵌 Fika 服务端本体）。
.DESCRIPTION
    需要 PowerShell 5.1、ps2exe 模块。
    默认以本仓库根目录作为 SptRoot，把 BepInEx\plugins\Fika、fika-server、网页汉化文件
    打成 zip 并 base64 内嵌到 exe 里，方便没有网络的队友直接安装。
.PARAMETER SptRoot
    已经装好 Fika 服务端的 SPT 根目录（包含 SPT_Runtime），默认当前仓库根目录。
.PARAMETER OutDir
    exe 输出目录，默认当前仓库根目录。
#>
[CmdletBinding()]
param(
    [string]$SptRoot = $PSScriptRoot,
    [string]$OutDir = $PSScriptRoot
)

$ErrorActionPreference = 'Stop'
Import-Module ps2exe -Force

$root = $SptRoot
$serverDir = Join-Path $root 'SPT_Runtime\user\mods\fika-server'
if (-not (Test-Path -LiteralPath $serverDir)) {
    throw ('找不到 ' + $serverDir + '，请用 -SptRoot 指定已安装 Fika 服务端的 SPT 根目录。')
}
if (-not (Test-Path -LiteralPath $OutDir)) {
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
}

$stage = Join-Path $env:TEMP 'fikapayload_stage'
Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Path (Join-Path $stage 'BepInEx\plugins') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $stage 'SPT_Runtime\user\mods') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $stage 'SPT_Runtime\SPT_Data\database\locales\web') -Force | Out-Null

$pluginDir = Join-Path $root 'BepInEx\plugins\Fika'
if (Test-Path -LiteralPath $pluginDir) {
    Copy-Item -LiteralPath $pluginDir -Destination (Join-Path $stage 'BepInEx\plugins\Fika') -Recurse -Force
}
Copy-Item -LiteralPath $serverDir -Destination (Join-Path $stage 'SPT_Runtime\user\mods\fika-server') -Recurse -Force
Get-ChildItem -LiteralPath (Join-Path $stage 'SPT_Runtime\user\mods\fika-server') -Recurse -File -Filter '*.bak*' | Remove-Item -Force

$webSrc = Join-Path $root 'SPT_Runtime\SPT_Data\database\locales\web'
foreach ($f in @('ch.json', 'zh-cn.json')) {
    $p = Join-Path $webSrc $f
    if (Test-Path -LiteralPath $p) {
        Copy-Item -LiteralPath $p -Destination (Join-Path $stage 'SPT_Runtime\SPT_Data\database\locales\web') -Force
    }
}

$zip = Join-Path $env:TEMP 'fika_payload.zip'
Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $zip -CompressionLevel Optimal

$b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($zip))
Write-Host ('payload ' + [math]::Round((Get-Item $zip).Length / 1MB, 2) + ' MB -> base64 ' + [math]::Round($b64.Length / 1MB, 2) + ' MB')

$source = Join-Path $PSScriptRoot 'Fika服务端配置.ps1'
$dest = Join-Path $OutDir 'Fika服务端配置.exe'

$text = [IO.File]::ReadAllText($source, [Text.Encoding]::UTF8)
$needle = '$script:FikaPayloadBase64 = ' + "''"
$repl = '$script:FikaPayloadBase64 = ' + "'" + $b64 + "'"
$count = ([regex]::Matches($text, [regex]::Escape($needle))).Count
if ($count -ne 1) { throw ('payload placeholder count=' + $count + ' in ' + $source) }
$text = $text.Replace($needle, $repl)

$build = Join-Path $env:TEMP ('build_' + [guid]::NewGuid().ToString('N') + '.ps1')
[IO.File]::WriteAllText($build, $text, (New-Object System.Text.UTF8Encoding($true)))

if (Test-Path -LiteralPath $dest) { Copy-Item -LiteralPath $dest -Destination ($dest + '.old') -Force }
Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue

Invoke-PS2EXE -inputFile $build -outputFile $dest -x64 `
    -title 'Fika 服务端配置' -description 'Fika 服务端配置' -company 'Fika' -product (Split-Path $dest -Leaf) -version '4.4.1.0' | Out-Null

Remove-Item -LiteralPath $build -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
Write-Host ('built ' + $dest + ' (' + [math]::Round((Get-Item $dest).Length / 1MB, 2) + ' MB)')
