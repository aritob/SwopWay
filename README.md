# SwopWay

面向 Windows 的统一桌面托盘与 WinUI 3 设置中心（原名 Lite Gateway for AI Agent），在一个本地应用中独立管理 **Claude Code** 与 **Codex** 两套回环网关。

[![Latest Release](https://img.shields.io/github/v/release/aritob/SwopWay)](https://github.com/aritob/SwopWay/releases/latest)
![Windows 10/11 x64](https://img.shields.io/badge/Windows-10%2F11%20x64-blue)
[![MIT License](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)
[![Windows CI](https://github.com/aritob/SwopWay/actions/workflows/ci.yml/badge.svg)](https://github.com/aritob/SwopWay/actions/workflows/ci.yml)

**v3.0 下载**：[安装包](https://github.com/aritob/SwopWay/releases/download/v3.0/SwopWay-Setup-v3.0-x64.exe) · [便携包](https://github.com/aritob/SwopWay/releases/download/v3.0/SwopWay-Portable-v3.0-win-x64.zip) · [SHA-256 校验清单](https://github.com/aritob/SwopWay/releases/download/v3.0/SHA256SUMS-v3.0.txt) · [全部发布版本](https://github.com/aritob/SwopWay/releases)

## 界面预览

以下深色界面使用内置虚构预览数据。

![主页](assets/screenshots/home.png)
![Claude Code](assets/screenshots/claude.png)
![Codex](assets/screenshots/codex.png)

## 双引擎能力对照

| 能力 | Claude Code | Codex |
|---|---|---|
| 默认监听地址 | `127.0.0.1:4100` | `127.0.0.1:4200` |
| 上游协议 | Anthropic `/v1/messages` | OpenAI Responses `/v1/responses` |
| 运行模式 | Claude账号登录 / API接入 | ChatGPT账号登录 / API接入 |
| 配置单位 | 模型 | 提供商及其模型 |
| 测试连接 | 当前模型，发送前提示计费 | 所选模型（多模型可在确认框下拉选择），发送前提示计费 |
| 运行中网关更新 | 重载不可变运行快照 | 配置代次热切换 |
| 客户端配置 | 桌面推理条目，可预览差异并显式同步（自动轮转保留最近 3 份备份） | 受管提供商配置段，部分切换需确认状态 |
| 配置保护 | 企业策略与外部推理条目保护 | 非托管配置段保护与登录态保留 |
| 网关凭据库 | Windows DPAPI | Windows DPAPI |
| 故障诊断与恢复官方默认 | 支持 | 支持 |

## 核心特性

- **双引擎独立运行与配置隔离**：两套网关采用独立进程、端口、配置文件与 Windows DPAPI 凭据库，分别管理配置和生命周期。
- **运行模式切换**：
  - **Claude Code**：在「Claude账号登录」与「API接入」之间切换，管理本机网关与 Claude 桌面应用的第三方推理选择，保留已有条目并尊重企业策略和外部配置；账号登录下若存在受管残留网关会统一提示并提供停止入口。
  - **Codex**：在「ChatGPT账号登录」与「API接入」之间切换，管理本机网关与受管提供商配置，保留已有登录数据与非托管配置段；账号登录下若存在受管残留网关同样统一提示并提供停止入口。
- **运行中网关免重启更新**：
  - **Claude Code**：网关运行中时，新增/编辑/删除/排序模型、确认旧 Key 关联及修改主口令可经 `/control/reload` 重载不可变快照；涉及桌面应用条目差异或主口令变更时，仍需按提示显式同步条目或重启客户端。
  - **Codex**：配置保存后通过配置代次热切换加载；切换到「API接入」或「ChatGPT账号登录」以及部分客户端变更后，需按界面状态提示核对是否已加载并完成客户端切换。
- **连接测试与写后保护**：双端均支持后台发送真实请求（发送前提示可能计费），并对 HTTP 2xx 响应执行有界正文校验与中文错误分类；Claude 桌面条目同步采用预览指纹校验、写后复查分级反馈（含目标 `entry_id` 核对）与同条目最近 3 份备份轮转。
- **原生 Windows 11 体验**：全新原创扁平图标、Mica 深浅色主题自适应、左侧导航设置中心（`主页` / `Claude Code` / `Codex`）、对称右键托盘菜单（两侧均含三级「运行模式」子菜单、置顶与 `Esc` 收起）以及可在设置中静音的桌面通知；提供免管理员安装的 Inno Setup 安装包与便携包，支持 Claude Code 首次启动零命令行初始化主口令及主页一键管理开机自启动与快捷方式。
- **统一的界面与后台控制架构**：WinUI 3 负责界面展示、交互、等待超时提示与状态刷新，托盘宿主统一调度配置读写、日志打开与网关控制。

## 从 Lite Gateway v2.x 升级到 SwopWay v3.0

- **覆盖安装平滑替换**：安装包保留原 `AppId`，在「已安装的应用」中平滑替换为 `SwopWay`，并自动清理旧快捷方式与旧可执行文件；便携版用户请先退出旧托盘再解压运行 `SwopWay.exe`。
- **凭据与配置自动安全迁移**：首次启动时自动将 `%LOCALAPPDATA%\LiteGateway` 复制迁移至 `%LOCALAPPDATA%\SwopWay`，将 `%CODEX_HOME%\lite-gateway` 与 `model_provider = "lite_gateway"` 迁移/升级为 `swopway`（逐字节校验 SHA-256、原子更新配置指针，**保留原目录备份不删除**）。
- **无中断兼容保护**：若存在未完成 `.pending`/挂起事务或旧网关仍在监听，会安全中止迁移并保留原现场；若升级时 Codex 桌面端正在运行，绝不强杀客户端，而是兼容识别历史 `lite_gateway` 并在下次安全保存、切换或恢复官方默认时平滑升级。

## 系统架构概览

```text
SwopWay.exe                     C# 5 极薄宿主（单实例、托盘启动与路径防护）
 └─ src/tray/                   PowerShell 5.1 宿主控制层
     ├─ tray.ps1                公共托盘壳、菜单与 UiBridge 消息路由
     ├─ claude_ctl.ps1          Claude Code 异步控制器（含自动热重载）
     ├─ codex_ctl.ps1           Codex 异步控制器（含模式切换与双阶段刷新）
     ├─ diagnostics.ps1         脱敏诊断、手动更新与安全恢复
     └─ settings.ps1            Codex 配置事务、DPAPI 凭据与无损迁移逻辑

tools/Restore-OfficialDefaults.ps1  独立恢复官方默认配置（双兼容 swopway / lite_gateway）

runtime/ui/SwopWay.NativeUi.exe
 └─ src/native-ui/              WinUI 3 设置窗口与原生托盘菜单（纯展示层，经单一 UiBridge stdio 与宿主通信）

runtime/gateway/swopway-gateway.exe
 └─ src/gateway/                Python + FastAPI + Uvicorn + httpx
     ├─ common/                 共用 dpapi / win32_lock / process / fs / server
     ├─ claude/                 Claude Code 网关（含 /control/* 控制面）
     └─ codex/                  Codex 网关（含代次热切换与控制面）
```

## 快速开始（普通用户）

### 系统要求

- Windows 10（2004 及以上）/ Windows 11（x64）

### 下载与安装

从 [GitHub Releases](https://github.com/aritob/SwopWay/releases) 下载对应版本的发布包（当前 `v3.0`）：

- **安装包（推荐）**：`SwopWay-Setup-v3.0-x64.exe`（默认安装至用户目录，无需管理员权限）
- **便携包**：`SwopWay-Portable-v3.0-win-x64.zip`（解压后直接运行 `SwopWay.exe`）
- **校验清单**：`SHA256SUMS-v3.0.txt`（用于核对下载文件的 SHA-256）

### 首次配置流程

两侧遵循同一条配置主线：**进入设置 → 必要初始化 → 新增并保存 → 可选测试连接 → 切换 API 接入 → 核对状态 → 恢复账号**。

- **Claude Code**：
  1. 进入设置中心 **Claude Code** 页；
  2. 点击右上角 `…` → **初始化主口令**，完成首次凭据库与配置初始化；
  3. 点击 **新增模型**，填写别名、上游地址、上游模型名与 API Key 并保存；
  4. （可选）点击模型行操作测试连接；测试会发送真实上游请求并可能产生计费；
  5. 在右上角 `…` 或托盘右键「运行模式」选择 **API接入**，自动启动网关并复用/创建桌面推理条目；若桌面条目存在差异，可预览差异后显式同步；
  6. 分别核对三层状态：本机网关运行中、上游连接测试结果、以及客户端实际接入情况。在其他 Claude Code 环境中可通过 `ANTHROPIC_BASE_URL=http://127.0.0.1:4100` 与对应主口令接入；
  7. 需要切回时选择 **Claude账号登录**（保留第三方条目并停止受管本机网关）。
- **Codex**：
  1. 进入设置中心 **Codex** 页（无需单独初始化主口令）；
  2. 点击 **新增提供商**，在弹窗内配置提供商地址、API Key 并添加其下属模型，保存后等待配置状态更新；
  3. （可选）点击测试连接（多模型提供商可在确认框内下拉选择待测模型）；测试会发送真实上游请求并可能产生计费；
  4. 在右上角 `…` 或托盘右键「运行模式」选择 **API接入**，核对「配置已保存 / 网关已运行 / 客户端已切换」三项状态；
  5. 需要切回时选择 **ChatGPT账号登录**（保留登录态与非托管配置段，并停止受管本机网关）。

### 常用文件路径

| 文件用途 | Claude Code | Codex |
|---|---|---|
| 配置文件 | 安装目录下的 `config/config.thin.yaml`（示例见 [config/config.thin.example.yaml](config/config.thin.example.yaml)） | `%CODEX_HOME%\config.toml` |
| 凭据库 | `%LOCALAPPDATA%\SwopWay\secrets.dpapi` | `%CODEX_HOME%\swopway\secure.json` |
| 网关日志 / 输出 | `%LOCALAPPDATA%\SwopWay\logs\claude-gateway.log` | `%CODEX_HOME%\swopway\gateway.out.log`、`gateway.err.log` |
| 托盘运行日志 | 无独立文件 | `%CODEX_HOME%\tray.log` |
| 桌面条目备份 | `%LOCALAPPDATA%\SwopWay\backups\claude-3p`（同条目轮转保留最近 3 份，含本机主口令，请勿分享） | 无对应的 Claude 条目备份 |

说明：`%CODEX_HOME%` 默认为 `%USERPROFILE%\.codex`。Codex 设置页主按钮「查看日志」打开 `%CODEX_HOME%\tray.log`；点击顶部 `…` →「查看网关输出日志」可打开 `gateway.out.log` / `gateway.err.log`。从旧版升级时，历史 `%LOCALAPPDATA%\LiteGateway` 与 `%CODEX_HOME%\lite-gateway` 会被保留为只读备份。

## 安全与凭据边界

- **严格本机回环**：两个网关仅绑定 `127.0.0.1`，禁用代理头转发与上游重定向，统一 `128 MiB` 请求体与非流式响应体上限。
- **DPAPI 加密隔离**：网关凭据库中的第三方 API Key、主口令与控制令牌使用当前用户 Windows DPAPI 加密存储，不进入命令行参数、日志或 Git。为供 Claude 桌面应用访问本机网关，自动创建的桌面推理条目及其原文备份按其配置格式保存本机主口令，请勿分享该条目或 `%LOCALAPPDATA%\SwopWay\backups\claude-3p` 目录。
- **本机控制面与进程核验**：`/control/*` 控制接口使用独立控制令牌（与业务口令隔离）；停止或重启网关前核验 PID、启动时间、用户 SID、可执行文件路径与命令行，网关进程身份无法核验时停止操作并提示核对。
- **回环令牌说明**：Codex 桌面客户端需要读取本机回环令牌以访问 `http://127.0.0.1:4200/v1`，该随机令牌在 `config.toml` 内仅写入 `[model_providers.swopway].experimental_bearer_token`（同时以 DPAPI 保存），绝不发送至外部上游。
- **非托管段与官方模式保护**：Codex 严格区分托管与非托管 `[model_providers.*]` 配置段；Claude 桌面应用的企业策略或外部第三方推理配置不会被覆盖。已有本机条目原样复用，修改主口令后需按提示同步条目或更新口令。
- **事务、客户端与退出保护**：退出前会保护正在进行的配置写入并确认未保存草稿；切换模式或保存配置关闭客户端时若 12 秒内未退出或无主窗口可温和关闭，会安全取消操作（`CLIENT_TIMEOUT`）并保留原配置与草稿，不强杀客户端进程。异常中断可通过 DPAPI 保护的事务备份恢复。

## 常见故障与安全卸载

遇到问题时，可在主页点击「故障诊断」，预览并复制脱敏报告后提交 Issue。请检查报告内容，切勿上传 `secrets.dpapi`、`secure.json`、`auth.json`、真实配置文件或桌面条目备份。

卸载或迁移前，可在主页选择「恢复官方默认」：受管配置切回官方登录并补检停止残留本地网关，登录态、自定义条目及外部配置保留。也可先退出托盘，再运行 `tools/Restore-OfficialDefaults.ps1`；工具会拒绝与运行中的托盘并发操作（同时检查新旧单实例互斥锁）。真正的非静默卸载会提供可选恢复提示，覆盖升级不会触发该卸载钩子。

## 从源码构建与验证（开发者）

### 前置依赖

- Windows PowerShell 5.1
- Python 3.12 及构建依赖（[requirements/gateway.txt](requirements/gateway.txt)）
- .NET 10 SDK 与 Windows App SDK 依赖缓存
- Inno Setup 6（可选，仅在打包安装程序时需要）

### 构建

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\build.ps1
```

可选参数：`-NoRestore` 跳过已完成的 NuGet 还原；`-Python <python.exe>` 指定 Python 解释器。构建脚本先在 `build/` 下生成并校验 `SwopWay.exe`、`runtime/ui/SwopWay.NativeUi.exe` 与 `runtime/gateway/swopway-gateway.exe`，再替换目录版产物（上一版本备份于 `build/release-backup-*`）。

### 打包安装包与便携包

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\tools\Build-Installer.ps1 -SkipBuild -PortableZip
```

产物输出至 `dist/`（已被 `.gitignore` 排除，不入库）：
- `dist\SwopWay-Setup-v3.0-x64.exe`
- `dist\SwopWay-Portable-v3.0-win-x64.zip`
- `dist\SHA256SUMS-v3.0.txt`

### 运行全量测试

运行前请先退出当前用户会话中正在运行的 SwopWay 托盘（`T19`、`T40`、`T42` 包含单实例与防并发恢复互斥校验）。

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\tests\Run-AllTests.ps1 -Python <python.exe>
```

测试使用临时目录、虚构凭据和非生产回环端口，涵盖 PowerShell 编码与语法、Codex 凭据策略、Claude / Codex Python 单元测试、隔离哨兵、宿主回归（`T01–T43`，含无损迁移与双兼容校验）、独立恢复、桌面生命周期、桌面重载与热切换自测、Claude 控制器安全与代理绕过、WinUI 3 三档自测、`Verify-NativeUi.py` 协议握手与 `Verify-Packaged.py` 打包版双进程集成。

只读检查 Claude Code 配置示例命令（切勿将真实密钥或主口令放入命令行）：

```powershell
.\runtime\gateway\swopway-gateway.exe claude --config <配置路径> --check
```

### 辅助脚本与开发记录

- `scripts/import-claude-config.ps1`：从旧版目录无覆盖导入 Claude Code 配置并执行 `--check` 校验。
- `scripts/install-shortcuts.ps1`：创建开始菜单快捷方式及可选开机自启动项（旧项默认保留）。
- 版本演进与主要变更见 [CHANGELOG.md](CHANGELOG.md)。

## 致谢

本项目在需求探讨、架构设计、代码实现与测试验证过程中得到了以下 AI 模型与 Agent 工具的协作支持：

- **模型**：ChatGPT、Gemini、Claude、DeepSeek
- **Agent**：Codex、Antigravity、Claude Code、Hermes Agent

## 许可证与免责声明

- 本项目基于 [MIT License](LICENSE) 开源（`Copyright (c) 2026 aritob`）。
- 本项目为独立开源工具，与 Anthropic（Claude Code）及 OpenAI（Codex）无官方隶属或背书关系；相关产品名称、商标与图标版权归其各自所有者所有。
