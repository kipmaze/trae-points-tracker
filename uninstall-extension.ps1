$ErrorActionPreference = 'Stop'

$dest = Join-Path $env:USERPROFILE '.trae-cn\extensions\local.points-tracker-0.1.0'
if (Test-Path -LiteralPath $dest) {
    Remove-Item -LiteralPath $dest -Recurse -Force
    Write-Host "已卸载扩展：$dest（重新加载窗口后生效）"
} else {
    Write-Host "未找到已安装的扩展：$dest"
}
