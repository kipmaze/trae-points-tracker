$ErrorActionPreference = 'Stop'

$src = Join-Path $PSScriptRoot 'extension'
$extRoot = Join-Path $env:USERPROFILE '.trae-cn\extensions'
$dest = Join-Path $extRoot 'local.points-tracker-0.1.0'

if (-not (Test-Path -LiteralPath (Join-Path $src 'package.json'))) {
    throw "未找到扩展目录：$src"
}

New-Item -ItemType Directory -Force -Path $extRoot | Out-Null
if (Test-Path -LiteralPath $dest) {
    Remove-Item -LiteralPath $dest -Recurse -Force
}
Copy-Item -LiteralPath $src -Destination $dest -Recurse

# 记录项目根目录，扩展按此路径调用 run.ps1 / 读取 data.json
[System.IO.File]::WriteAllText((Join-Path $dest 'root.txt'), $PSScriptRoot, (New-Object System.Text.UTF8Encoding($false)))

Write-Host "已安装扩展：$dest"
Write-Host '下一步：在 Trae 中按 Ctrl+Shift+P，执行“开发人员: 重新加载窗口”，右侧栏和状态栏会出现入口。'
