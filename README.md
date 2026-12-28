# Trae Points Tracker

记录并可视化 Trae CN 的积分消耗：每天自动汇总总积分、金额、会话数与模型明细，并在 Trae IDE 内查看交互式看板。

## 功能

- 每日 `00:05` 自动汇总前一天用量，开机后 2 分钟补跑，避免漏记
- 首次运行可从首次使用日回填全部历史
- 深色 GitHub 风格热力图：总览卡片、五档着色、悬停提示、点击查看单日明细
- 模型汇总：按模型拆分积分、金额、会话数与占比
- Trae 扩展：右侧栏「积分」图标 + 右下角状态栏「今日 xx 积分」，看板在 Trae 窗口内打开
- 纯本地运行：只读取本机 Trae 登录态并调用官方用量接口，不上传任何数据

## 目录结构

```
.
├─ run.ps1                  # 采集 + 汇总 + 生成数据/页面
├─ install-task.ps1         # 注册每日计划任务
├─ uninstall-task.ps1       # 移除计划任务
├─ install-extension.ps1    # 安装 Trae 扩展
├─ uninstall-extension.ps1  # 卸载 Trae 扩展
└─ extension/
   ├─ package.json          # 扩展清单（右侧栏视图、状态栏、命令）
   ├─ extension.js          # 扩展主体
   └─ media/
      ├─ template.html      # 看板模板（深色热力图）
      └─ icon.svg
```

运行后会生成 `data.json`（日汇总数据）、`index.html`（可选离线页面）与 `logs/run.log`，这些文件已加入 `.gitignore`。

## 环境要求

- Windows 10/11
- PowerShell 5.1（系统自带）
- 桌面版 Trae CN，且已登录

## 快速开始

1. 克隆或下载本仓库到任意目录。
2. 首次全量回填历史数据：

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\run.ps1 -FullRebuild
   ```

3. 注册每日任务（可加 `-RunNow` 立即跑一次）：

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\install-task.ps1 -RunNow
   ```

4. 安装 Trae 扩展：

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\install-extension.ps1
   ```

   安装脚本会自动记录当前仓库目录，克隆位置随意；然后在 Trae 中执行「开发人员: 重新加载窗口」。

5. 在 Trae IDE 模式查看：右下角状态栏「今日 xx 积分」，或右侧栏的柱状图「积分」图标；点击打开完整看板。

## 配置

安装脚本会把仓库目录写入扩展安装目录的 `root.txt`，扩展优先按它读取 `data.json`、调用 `run.ps1`，因此仓库可以放在任意目录。

如果手动复制扩展（没有运行 `install-extension.ps1`），请把设置 `pointsTracker.dataDir` 指向本仓库目录（即 `data.json` 与 `run.ps1` 所在目录）。两者都没有时才会回退到 `%USERPROFILE%\TraePointsTracker`。移动仓库后请重新运行一次 `install-extension.ps1`。

## 数据与隐私

- 仅在本机读取 Trae 登录态 `%APPDATA%\Trae CN\User\globalStorage\storage.json`，用于获取访问 token。
- 用量数据来自 Trae 官方接口，只保存在本地 `data.json`。
- 缓存命中率来自本机 Codex/Claude 会话记录（优先使用同目录 Token Tracker 的汇总，缺失时按近 7 天计算）；没有相关会话时显示 `—`，不影响积分统计。
- 仓库不包含任何个人用量数据、日志或访问凭据。

## 已知限制

- Trae 的 SOLO / Agent 模式不加载第三方扩展，入口只在 IDE 模式下显示。
- 用量接口为非公开接口，Trae 客户端更新后可能失效，需要相应调整。
- 登录态解密参数与接口调用方式来自客户端实现，仅供本地个人统计使用。

## 许可证

[MITNC-1.1](LICENSE)（MIT + No Capture，非 OSI 开源）
