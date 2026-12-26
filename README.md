# Lite Gateway for AI Agent

面向 Windows 10/11 的统一桌面托盘与 WinUI 3 设置中心，以「单壳、共底座、双引擎」方式在同一套本地应用内独立管理 **Claude Code** 与 **Codex** 两套本机回环网关（当前版本 `v2.23`）。

| 引擎 | 默认监听地址 | 协议接口 | 凭据存储位置 |
|---|---|---|---|
| **Claude Code** | `127.0.0.1:4100` | Anthropic `/v1/messages` | `%LOCALAPPDATA%\LiteGateway\secrets.dpapi` |
| **Codex** | `127.0.0.1:4200` | OpenAI Responses `/v1/responses` | `%CODEX_HOME%\lite-gateway\secure.json`（默认 `%USERPROFILE%\.codex`） |

## 核心特性

- **零配置分离冲突**：Claude Code 与 Codex 采用双进程、双端口、双配置、双 Windows DPAPI 凭据库严格隔离，一侧修改、重启或停机均不影响另一侧。
- **保存即免重启热重载**：
  - **Claude Code**：保存/删除/排序模型、确认旧 Key 关联或修改主口令后，通过 `/control/reload` 与不可变运行快照自动热重载生效，无需重启网关或弹窗确认。
  - **Codex**：通过代次热切换机制实时生效，支持在「API接入」与「ChatGPT账号登录」之间快速切换。
- **Claude 模式切换**：在「Claude账号登录」与「API接入」之间切换；自动管理本机网关和 Claude 桌面应用的第三方推理选择，保留已有条目并保护策略托管与外部配置。
- **原生 Windows 11 体验**：Mica 深浅色主题自适应、左侧导航设置中心（`主页` / `Claude Code` / `Codex`）、对称右键托盘菜单（两侧均含三级「运行模式」子菜单、置顶与 `Esc` 收起）以及可在设置中静音的桌面通知。
- **新电脑开箱即用**：提供用户目录免管理员安装的 Inno Setup 安装包与绿色便携包；支持 Claude Code 首次启动零命令行初始化主口令，以及在主页一键管理开机自启动、开始菜单与桌面快捷方式。
- **UI 与宿主单通道收口**：WinUI 3 进程仅作为纯粹展示与交互层，全部配置读写、日志打开与网关控制均经单一 `UiBridge` stdio 通道交由托盘宿主串行调度。

## 系统架构概览

```text
LiteGateway.exe                 C# 5 极薄宿主（单实例、托盘启动与路径防护）
 └─ src/tray/                   PowerShell 5.1 宿主控制层
     ├─ tray.ps1                公共托盘壳、菜单与 UiBridge 消息路由
     ├─ claude_ctl.ps1          Claude Code 异步控制器（含自动热重载）
     ├─ codex_ctl.ps1           Codex 异步控制器（含模式切换）
     └─ settings.ps1            Codex 配置事务与 DPAPI 凭据逻辑

runtime/ui/LiteGateway.NativeUi.exe
 └─ src/native-ui/              WinUI 3 设置窗口与原生托盘菜单（纯展示层）

runtime/gateway/lite-gateway.exe
 └─ src/gateway/                Python + FastAPI + Uvicorn + httpx
     ├─ common/                 共用 dpapi / win32_lock / process / fs / server
     ├─ claude/                 Claude Code 网关（含 /control/* 控制面）
     └─ codex/                  Codex 网关（含代次热切换与控制面）
```

## 快速开始（普通用户）

### 系统要求

- Windows 10（2004 及以上）/ Windows 11（x64）

### 下载与安装

从 GitHub Releases 下载对应版本的发布包（如 `v2.23`）：

- **安装包（推荐）**：`LiteGateway-Setup-v2.23-x64.exe`（默认安装至用户目录，无需管理员权限）
- **便携包**：`LiteGateway-Portable-v2.23-win-x64.zip`（解压后直接运行 `LiteGateway.exe`）

### 首次配置

- **Claude Code**：
  1. 打开设置中心 → 左侧进入 **Claude Code** 页；
  2. 点击右上角 `…` → **初始化主口令**，设置你的本地主口令；
  3. 点击 **新增模型**，填写模型别名、上游地址、上游模型名与 API Key 并保存；
  4. 在右上角 `…` 或托盘右键「运行模式」中选择 **API接入**，自动启动网关并选择或创建 Claude 桌面应用条目；选择 **Claude账号登录** 可停用该条目并停止网关；
  5. 如在其他 Claude Code 运行环境中使用，可设置 `ANTHROPIC_BASE_URL=http://127.0.0.1:4100` 及对应主口令。
- **Codex**：
  1. 打开设置中心 → 左侧进入 **Codex** 页；
  2. 新增第三方提供商与模型并填入 API Key（保存即生效）；
  3. 在右上角 `…` 或托盘右键「运行模式」中切换 **API接入** 或 **ChatGPT账号登录**。

常用路径：
- Claude Code 配置：`config/config.thin.yaml`（示例见 [config/config.thin.example.yaml](config/config.thin.example.yaml)）
- Claude Code 日志：`%LOCALAPPDATA%\LiteGateway\logs\thin-gateway.log`
- Codex 配置与日志：位于 `%CODEX_HOME%`（默认 `%USERPROFILE%\.codex`）

## 安全与凭据边界

- **严格本机回环**：两个网关仅绑定 `127.0.0.1`，禁用代理头转发与上游重定向，统一 `128 MiB` 请求体与非流式响应体上限。
- **DPAPI 加密隔离**：网关凭据库中的第三方 API Key、主口令与控制令牌使用当前用户 Windows DPAPI 加密存储，不进入命令行参数、日志或 Git。为供 Claude 桌面应用访问本机网关，自动创建的桌面推理条目按其配置格式保存本机主口令；请勿分享该配置条目。
- **本机控制面隔离**：`/control/*` 控制接口使用独立控制令牌（与业务口令隔离）；停止或重启进程前严格核验 PID、启动时间、用户 SID、可执行文件路径与命令行，绝不误杀未知监听进程。
- **回环令牌说明**：Codex 桌面客户端需要读取本机回环令牌以访问 `http://127.0.0.1:4200/v1`，该随机令牌在 `config.toml` 内仅写入 `[model_providers.lite_gateway].experimental_bearer_token`（同时以 DPAPI 保存），绝不发送至外部上游。
- **非托管段与官方模式保护**：Codex 严格区分托管与非托管 `[model_providers.*]` 配置段；Claude 桌面应用的企业策略或外部第三方推理配置不会被覆盖。已有本机条目原样复用，修改主口令后需在该条目中同步更新口令。
- **事务与退出保护**：退出前会保护正在进行的配置写入并确认未保存草稿；发生异常中断时可通过 DPAPI 保护的事务备份恢复。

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

可选参数：`-NoRestore` 跳过已完成的 NuGet 还原；`-Python <python.exe>` 指定 Python 解释器。构建脚本先在 `build/` 下生成并校验 `LiteGateway.exe`、`runtime/ui/LiteGateway.NativeUi.exe` 与 `runtime/gateway/lite-gateway.exe`，再替换目录版产物（上一版本备份于 `build/release-backup-*`）。

### 打包安装包与便携包

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\tools\Build-Installer.ps1 -SkipBuild -PortableZip
```

产物输出至 `dist/`（已被 `.gitignore` 排除，不入库）：
- `dist\LiteGateway-Setup-v2.23-x64.exe`
- `dist\LiteGateway-Portable-v2.23-win-x64.zip`

### 运行全量测试

```powershell
powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File .\tests\Run-AllTests.ps1 -Python <python.exe>
```

测试全部在临时目录、虚构凭据和非生产回环端口下运行，涵盖 PowerShell 编码与语法、Codex 凭据策略、Claude / Codex Python 单元测试、宿主回归（`T01–T38`）、桌面重载与热切换自测、Claude 控制器安全与代理绕过、WinUI 3 三档自测、`Verify-NativeUi.py` 协议握手与 `Verify-Packaged.py` 打包版双进程集成。

只读检查 Claude Code 配置示例命令（切勿将真实密钥或主口令放入命令行）：

```powershell
.\runtime\gateway\lite-gateway.exe claude --config <配置路径> --check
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
