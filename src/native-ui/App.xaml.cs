using Microsoft.UI.Xaml;

namespace ModelProviderSwitch.NativeUi;

public partial class App : Application
{
    private Window? window;
    private UiBridge? bridge;
    private TrayMenuWindow? tray;
    private MainWindow? settings;
    private bool quitDialogOpen;
    private bool quitting;
    private int quitRequestId;
    private int claudeRequestId;
    private readonly Dictionary<int, TaskCompletionSource<UiMessage>> claudePending = [];
    private int claudeSettingsRequestId;
    private readonly Dictionary<int, TaskCompletionSource<UiMessage>> claudeSettingsPending = [];
    private int claudeModeRequestId;
    private readonly Dictionary<int, TaskCompletionSource<UiMessage>> claudeModePending = [];
    private int claudeSyncRequestId;
    private readonly Dictionary<int, TaskCompletionSource<UiMessage>> claudeSyncPending = [];
    private int codexTestRequestId;
    private readonly Dictionary<int, TaskCompletionSource<UiMessage>> codexTestPending = [];
    private int maintenanceRequestId;
    private readonly Dictionary<int, TaskCompletionSource<UiMessage>> maintenancePending = [];
    private int codexStatusRequestId;
    private readonly Dictionary<int, TaskCompletionSource<UiMessage>> codexStatusPending = [];
    private int codexManageRequestId;
    private readonly Dictionary<int, TaskCompletionSource<UiMessage>> codexManagePending = [];
    private int prefsRequestId;
    private readonly Dictionary<int, TaskCompletionSource<UiMessage>> prefsPending = [];
    private int startupRequestId;
    private readonly Dictionary<int, TaskCompletionSource<UiMessage>> startupPending = [];
    private int shortcutRequestId;
    private readonly Dictionary<int, TaskCompletionSource<UiMessage>> shortcutPending = [];
    private int codexModeRequestId;
    private readonly Dictionary<int, TaskCompletionSource<UiMessage>> codexModePending = [];
    private TaskCompletionSource<UiMessage>? codexSavePending;
    private string codexSaveSessionId = "";
    private static App? instance;

    public static bool IsTrayMode { get; } = Environment.GetCommandLineArgs().Contains("--tray");
    public static bool IsSelfTest { get; } = Environment.GetCommandLineArgs().Contains("--self-test");
    public static bool IsPreview { get; } = IsSelfTest || Environment.GetCommandLineArgs().Contains("--preview");
    public static bool IsProtocolTest { get; } = Environment.GetCommandLineArgs().Contains("--ui-protocol-test");
    public static string GatewayExe { get; private set; } = "";
    public static string ClaudeConfigPath { get; private set; } = "";
    public static string CurrentTheme { get; private set; } = "system";
    public static ElementTheme CurrentElementTheme =>
        CurrentTheme == "dark" ? ElementTheme.Dark
        : CurrentTheme == "light" ? ElementTheme.Light
        : ElementTheme.Default;
    public static string? StartupError => null;
    public static nint SettingsHwnd
    {
        get
        {
            try { return instance?.settings is { } s ? WinRT.Interop.WindowNative.GetWindowHandle(s) : 0; }
            catch { return 0; }
        }
    }

    public App()
    {
        instance = this;
        InitializeComponent();
        if (IsPreview && Environment.GetCommandLineArgs().Contains("--preview-theme=dark")) RequestedTheme = ApplicationTheme.Dark;
        if (IsPreview && Environment.GetCommandLineArgs().Contains("--preview-theme=light")) RequestedTheme = ApplicationTheme.Light;
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        if (IsTrayMode)
        {
            tray = new TrayMenuWindow(HandleOutgoing);
            window = tray;
            bridge = new UiBridge(Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread(), HandleIncoming);
            bridge.Start();
            window.Activate();
            bridge.Send(new UiMessage { Type = "ready" });
            return;
        }
        settings = new MainWindow(HandleOutgoing);
        window = settings;
        settings.Closed += (_, _) => settings = null;
        if (IsPreview && !IsSelfTest)
        {
            string initialTab = Environment.GetCommandLineArgs().Contains("--preview-tab=codex") ? "codex"
                : Environment.GetCommandLineArgs().Contains("--preview-tab=claude") ? "claude" : "home";
            settings.LoadSession(new UiMessage
            {
                SessionId = "preview", CurrentProvider = "lite_gateway",
                InitialTab = initialTab,
                GatewayOnline = true,
                ClaudeStatus = "healthy", ClaudeSummary = "网关运行中",
                ClaudePort = 4100, ClaudeRunning = true, ClaudeCanControl = true,
                ClaudeMode = "api",
                StartupEnabled = false,
                UiTheme = Environment.GetCommandLineArgs().Contains("--preview-theme=dark") ? "dark"
                    : Environment.GetCommandLineArgs().Contains("--preview-theme=light") ? "light" : "system",
                NotificationsEnabled = true,
                AutoStartGateways = true,
                Levels = ["low", "medium", "high"],
                Rows = CreateCodexPreviewRows()
            });
            if (Environment.GetCommandLineArgs().Contains("--preview-detail")) settings.OpenPreviewDetail();
        }
        settings.Activate();
    }

    internal static List<SettingsRow> CreateCodexPreviewRows() =>
    [
        new SettingsRow { RowId = "preview-a", Label = "提供商 A", Provider = "provider-a",
            BaseUrl = "https://provider-a.example.test/v1", Preset = "model-a1", HasKey = true,
            Models = [new ModelEntry { Slug = "model-a1", Display = "模型 A1", Levels = ["low", "high"], Default = "high" },
                      new ModelEntry { Slug = "model-a2", Display = "模型 A2", Levels = ["low"], Default = "low" }] },
        new SettingsRow { RowId = "preview-b", Label = "提供商 B", Provider = "provider-b",
            BaseUrl = "https://provider-b.example.test/v1", Preset = "model-b", HasKey = true,
            Models = [new ModelEntry { Slug = "model-b", Display = "模型 B", Levels = ["low"], Default = "low" }] },
        new SettingsRow { RowId = "preview-c", Label = "提供商 C", Provider = "provider-c",
            BaseUrl = "https://provider-c.example.test/v1", Preset = "model-c", HasKey = true,
            Models = [new ModelEntry { Slug = "model-c", Display = "模型 C", Levels = ["low"], Default = "low" }] }
    ];

    private void HandleIncoming(UiMessage message)
    {
        switch (message.Type)
        {
            case "init":
                GatewayExe = message.GatewayExe;
                ClaudeConfigPath = message.ClaudeConfigPath;
                if (!string.IsNullOrEmpty(message.UiTheme)) ApplyTheme(message.UiTheme);
                break;
            case "showMenu":
                if (!string.IsNullOrEmpty(message.UiTheme)) ApplyTheme(message.UiTheme);
                tray?.ShowMenu(message);
                break;
            case "hideMenu": tray?.Dismiss(); break;
            case "openSettings":
                if (!string.IsNullOrEmpty(message.UiTheme)) ApplyTheme(message.UiTheme);
                if (settings is null)
                {
                    settings = new MainWindow(HandleOutgoing);
                    settings.Closed += (_, _) => settings = null;
                }
                settings.LoadSession(message);
                break;
            case "settingsKey": settings?.OnKey(message); break;
            case "settingsResult":
                if (codexSavePending is not null && message.SessionId == codexSaveSessionId)
                    codexSavePending.TrySetResult(message);
                settings?.OnResult(message);
                break;
            case "claudeManageResult":
                if (claudePending.Remove(message.RequestId, out var completion)) completion.TrySetResult(message);
                break;
            case "claudeSettingsResult":
                if (claudeSettingsPending.Remove(message.RequestId, out var settingsCompletion)) settingsCompletion.TrySetResult(message);
                break;
            case "claudeModeResult":
                if (claudeModePending.Remove(message.RequestId, out var claudeModeCompletion)) claudeModeCompletion.TrySetResult(message);
                break;
            case "claudeSyncDesktopResult":
                if (claudeSyncPending.Remove(message.RequestId, out var syncCompletion)) syncCompletion.TrySetResult(message);
                break;
            case "codexTestProviderResult":
                if (codexTestPending.Remove(message.RequestId, out var testCompletion)) testCompletion.TrySetResult(message);
                break;
            case "diagnosticsResult":
            case "updateCheckResult":
            case "restoreOfficialResult":
                if (maintenancePending.Remove(message.RequestId, out var maintenanceCompletion)) maintenanceCompletion.TrySetResult(message);
                break;
            case "claudeStatusPush":
                settings?.OnClaudeStatusPush(message);
                break;
            case "codexStatusResult":
                if (codexStatusPending.Remove(message.RequestId, out var codexCompletion)) codexCompletion.TrySetResult(message);
                break;
            case "codexManageResult":
                if (codexManagePending.Remove(message.RequestId, out var codexManageCompletion)) codexManageCompletion.TrySetResult(message);
                break;
            case "setStartupResult":
                if (startupPending.Remove(message.RequestId, out var startupCompletion)) startupCompletion.TrySetResult(message);
                break;
            case "createShortcutResult":
                if (shortcutPending.Remove(message.RequestId, out var shortcutCompletion)) shortcutCompletion.TrySetResult(message);
                break;
            case "setUiPrefsResult":
                if (prefsPending.Remove(message.RequestId, out var prefsCompletion)) prefsCompletion.TrySetResult(message);
                break;
            case "codexModeResult":
                if (codexModePending.Remove(message.RequestId, out var modeCompletion)) modeCompletion.TrySetResult(message);
                break;
            case "codexStatusPush":
                settings?.OnCodexStatusPush(message);
                break;
            case "uiTestCommand":
                if (IsProtocolTest) settings?.HandleTestCommand(message.Text);
                break;
            case "quit": _ = HandleQuitAsync(message); break;
        }
    }

    public static void RequestSettingsClose()
    {
        if (instance?.settings is { } s) _ = s.RequestCloseAsync();
    }

    private static async Task<UiMessage> MaintenanceAsync(string action)
    {
        App app = instance ?? throw new InvalidOperationException("应用未初始化。");
        if (IsPreview) return new UiMessage { Ok = true, Text = "预览诊断信息", Message = "操作完成（预览）。", CurrentVersion = "2.22", LatestVersion = "2.22" };
        if (app.bridge is null) return new UiMessage { Ok = false, Message = "托盘未连接。" };
        int id = ++app.maintenanceRequestId;
        var completion = new TaskCompletionSource<UiMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        app.maintenancePending[id] = completion;
        app.bridge.Send(new UiMessage { Type = action, RequestId = id });
        try {
            if (action == "restoreOfficial") return await completion.Task;
            return await Task.WhenAny(completion.Task, Task.Delay(TimeSpan.FromSeconds(75))) == completion.Task ? await completion.Task : new UiMessage { Ok = false, Message = "操作超时，请重试。" };
        } finally { app.maintenancePending.Remove(id); }
    }

    public static Task<UiMessage> CollectDiagnosticsAsync() => MaintenanceAsync("collectDiagnostics");
    public static Task<UiMessage> CheckUpdateAsync() => MaintenanceAsync("checkUpdate");
    public static Task<UiMessage> RestoreOfficialAsync() => MaintenanceAsync("restoreOfficial");
    public static void OpenReleaseUrl(string url) { if (!IsPreview) instance?.bridge?.Send(new UiMessage { Type = "openUrl", Url = url }); }

    internal const string OperationTimeoutMessage = "操作等待超时，正在刷新状态，请核对后重试。";

    public static async Task<UiMessage> SyncClaudeDesktopAsync(string entryId, string fingerprint)
    {
        App app = instance ?? throw new InvalidOperationException("应用未初始化。");
        if (IsPreview) return new UiMessage { Ok = true, Message = "同步完成（预览）。" };
        if (app.bridge is null) return new UiMessage { Ok = false, Message = "托盘未连接。" };
        int id = ++app.claudeSyncRequestId;
        var completion = new TaskCompletionSource<UiMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        app.claudeSyncPending[id] = completion;
        app.bridge.Send(new UiMessage { Type = "claudeSyncDesktop", RequestId = id, EntryId = entryId, PreviewFingerprint = fingerprint });
        try { return await Task.WhenAny(completion.Task, Task.Delay(TimeSpan.FromSeconds(45))) == completion.Task ? await completion.Task : new UiMessage { Ok = false, Message = OperationTimeoutMessage }; }
        finally { app.claudeSyncPending.Remove(id); }
    }

    public static async Task<UiMessage> TestCodexProviderAsync(string providerId, string modelName)
    {
        App app = instance ?? throw new InvalidOperationException("应用未初始化。");
        if (IsPreview) return new UiMessage { Ok = true, Message = "连接正常（预览）。" };
        if (app.bridge is null) return new UiMessage { Ok = false, Message = "托盘未连接。" };
        int id = ++app.codexTestRequestId;
        var completion = new TaskCompletionSource<UiMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        app.codexTestPending[id] = completion;
        app.bridge.Send(new UiMessage { Type = "codexTestProvider", RequestId = id, ProviderId = providerId, ModelName = modelName });
        try { return await Task.WhenAny(completion.Task, Task.Delay(TimeSpan.FromSeconds(75))) == completion.Task ? await completion.Task : new UiMessage { Ok = false, Message = "连接测试超时。" }; }
        finally { app.codexTestPending.Remove(id); }
    }

    public static async Task<UiMessage> ManageClaudeAsync(string action)
    {
        App app = instance ?? throw new InvalidOperationException("应用未初始化。");
        if (IsPreview) return new UiMessage { Ok = true, ClaudeRunning = true, ClaudeSummary = "网关运行中" };
        if (app.bridge is null) return new UiMessage { Ok = false, Message = "托盘未连接。" };
        int id = ++app.claudeRequestId;
        var completion = new TaskCompletionSource<UiMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        app.claudePending[id] = completion;
        app.bridge.Send(new UiMessage { Type = "claudeManage", RequestId = id, Action = action });
        try
        {
            if (await Task.WhenAny(completion.Task, Task.Delay(TimeSpan.FromSeconds(35))) != completion.Task)
                return new UiMessage { Ok = false, Message = "网关操作超时，请刷新状态。" };
            return await completion.Task;
        }
        finally { app.claudePending.Remove(id); }
    }

    public static async Task<UiMessage> RequestCodexStatusAsync(string sessionId = "", bool refreshRows = false)
    {
        App app = instance ?? throw new InvalidOperationException("应用未初始化。");
        if (IsPreview)
        {
            return new UiMessage
            {
                Ok = true,
                CurrentProvider = "lite_gateway",
                GatewayOnline = true,
                GatewayStatusReason = ""
            };
        }
        if (app.bridge is null) return new UiMessage { Ok = false, Message = "托盘未连接。" };
        int id = ++app.codexStatusRequestId;
        var completion = new TaskCompletionSource<UiMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        app.codexStatusPending[id] = completion;
        app.bridge.Send(new UiMessage { Type = "codexStatus", RequestId = id, SessionId = sessionId, RefreshRows = refreshRows });
        try
        {
            if (await Task.WhenAny(completion.Task, Task.Delay(TimeSpan.FromSeconds(30))) != completion.Task)
                return new UiMessage { Ok = false, Message = "读取 Codex 状态超时，请重试。" };
            return await completion.Task;
        }
        finally { app.codexStatusPending.Remove(id); }
    }

    public static void AcceptCodexRefresh(string sessionId, string refreshToken)
    {
        if (!IsPreview) instance?.bridge?.Send(new UiMessage { Type = "codexAcceptRefresh", SessionId = sessionId, RefreshToken = refreshToken });
    }

    public static async Task<UiMessage> ManageCodexAsync(string action)
    {
        App app = instance ?? throw new InvalidOperationException("应用未初始化。");
        if (IsPreview)
        {
            return new UiMessage
            {
                Ok = true,
                CurrentProvider = "lite_gateway",
                GatewayOnline = true,
                GatewayStatusReason = "",
                Message = action == "restart" ? "Codex 网关已重启。" : "Codex 网关已启动。"
            };
        }
        if (app.bridge is null) return new UiMessage { Ok = false, Message = "托盘未连接。" };
        int id = ++app.codexManageRequestId;
        var completion = new TaskCompletionSource<UiMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        app.codexManagePending[id] = completion;
        app.bridge.Send(new UiMessage { Type = "codexManage", RequestId = id, Action = action });
        try
        {
            if (await Task.WhenAny(completion.Task, Task.Delay(TimeSpan.FromSeconds(35))) != completion.Task)
                return new UiMessage { Ok = false, Message = "Codex 网关操作超时，请刷新状态。" };
            return await completion.Task;
        }
        finally { app.codexManagePending.Remove(id); }
    }

    public static void ApplyTheme(string theme)
    {
        if (theme is not ("system" or "light" or "dark")) theme = "system";
        CurrentTheme = theme;
        instance?.settings?.ApplyTheme(theme);
        instance?.tray?.ApplyTheme(theme);
    }

    public static async Task<UiMessage> SetStartupAsync(bool enabled)
    {
        App app = instance ?? throw new InvalidOperationException("应用未初始化。");
        if (IsPreview) return new UiMessage { Ok = true, Enabled = enabled, Message = enabled ? "已开启开机自启动（预览）。" : "已关闭开机自启动（预览）。" };
        if (app.bridge is null) return new UiMessage { Ok = false, Enabled = !enabled, Message = "托盘未连接。" };
        int id = ++app.startupRequestId;
        var completion = new TaskCompletionSource<UiMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        app.startupPending[id] = completion;
        app.bridge.Send(new UiMessage { Type = "setStartup", RequestId = id, Enabled = enabled });
        try
        {
            if (await Task.WhenAny(completion.Task, Task.Delay(TimeSpan.FromSeconds(15))) != completion.Task)
                return new UiMessage { Ok = false, Enabled = !enabled, Message = "更新开机自启动超时。" };
            return await completion.Task;
        }
        finally { app.startupPending.Remove(id); }
    }

    public static async Task<UiMessage> SetUiPrefsAsync(string? uiTheme = null, bool? notifications = null, bool? autoStartGateways = null)
    {
        App app = instance ?? throw new InvalidOperationException("应用未初始化。");
        if (IsPreview)
        {
            if (!string.IsNullOrEmpty(uiTheme)) ApplyTheme(uiTheme);
            return new UiMessage
            {
                Ok = true,
                UiTheme = uiTheme ?? CurrentTheme,
                NotificationsEnabled = notifications,
                AutoStartGateways = autoStartGateways,
                Message = "偏好设置已保存（预览）。"
            };
        }
        if (app.bridge is null) return new UiMessage { Ok = false, Message = "托盘未连接。" };
        int id = ++app.prefsRequestId;
        var completion = new TaskCompletionSource<UiMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        app.prefsPending[id] = completion;
        app.bridge.Send(new UiMessage
        {
            Type = "setUiPrefs",
            RequestId = id,
            UiTheme = uiTheme ?? "",
            NotificationsEnabled = notifications,
            AutoStartGateways = autoStartGateways
        });
        try
        {
            if (await Task.WhenAny(completion.Task, Task.Delay(TimeSpan.FromSeconds(15))) != completion.Task)
                return new UiMessage { Ok = false, Message = "保存偏好设置超时。" };
            return await completion.Task;
        }
        finally { app.prefsPending.Remove(id); }
    }

    public static void OpenDir(string target)
    {
        if (IsPreview) return;
        instance?.bridge?.Send(new UiMessage { Type = "openDir", Target = target });
    }

    public static async Task<UiMessage> CreateShortcutAsync(string target)
    {
        App app = instance ?? throw new InvalidOperationException("应用未初始化。");
        if (IsPreview)
            return new UiMessage { Ok = true, Target = target, Message = "界面预览不创建外部快捷方式。" };
        if (app.bridge is null)
            return new UiMessage { Ok = false, Target = target, Message = "托盘未连接。" };
        int id = ++app.shortcutRequestId;
        var completion = new TaskCompletionSource<UiMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        app.shortcutPending[id] = completion;
        app.bridge.Send(new UiMessage { Type = "createShortcut", RequestId = id, Target = target });
        try
        {
            if (await Task.WhenAny(completion.Task, Task.Delay(TimeSpan.FromSeconds(15))) != completion.Task)
                return new UiMessage { Ok = false, Target = target, Message = "创建快捷方式超时。" };
            return await completion.Task;
        }
        finally { app.shortcutPending.Remove(id); }
    }

    public static async Task<UiMessage> SwitchClaudeModeAsync(string modeId)
    {
        App app = instance ?? throw new InvalidOperationException("应用未初始化。");
        if (IsPreview)
            return new UiMessage { Ok = true, ClaudeMode = modeId, ClaudeRunning = modeId == "api",
                ClaudeCanControl = modeId == "api", ClaudePort = 4100,
                ClaudeSummary = modeId == "api" ? "网关运行中" : "Claude账号登录",
                Message = modeId == "api" ? "已切换为 API接入（预览）。" : "已切换为 Claude账号登录（预览）。" };
        if (app.bridge is null) return new UiMessage { Ok = false, Message = "托盘未连接。" };
        int id = ++app.claudeModeRequestId;
        var completion = new TaskCompletionSource<UiMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        app.claudeModePending[id] = completion;
        app.bridge.Send(new UiMessage { Type = "claudeSwitchMode", RequestId = id, ModeId = modeId });
        try { return await Task.WhenAny(completion.Task, Task.Delay(TimeSpan.FromSeconds(45))) == completion.Task ? await completion.Task : new UiMessage { Ok = false, Message = OperationTimeoutMessage }; }
        finally { app.claudeModePending.Remove(id); }
    }

    public static async Task<UiMessage> SwitchCodexModeAsync(string modeId)
    {
        App app = instance ?? throw new InvalidOperationException("应用未初始化。");
        if (IsPreview)
        {
            return new UiMessage
            {
                Ok = true,
                CurrentProvider = modeId == "api" ? "lite_gateway" : "openai",
                GatewayOnline = modeId == "api",
                Message = modeId == "api" ? "已切换为 API接入（预览）。" : "已切换为 ChatGPT账号登录（预览）。"
            };
        }
        if (app.bridge is null) return new UiMessage { Ok = false, Message = "托盘未连接。" };
        int id = ++app.codexModeRequestId;
        var completion = new TaskCompletionSource<UiMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        app.codexModePending[id] = completion;
        app.bridge.Send(new UiMessage { Type = "codexSwitchMode", RequestId = id, ModeId = modeId });
        try
        {
            if (await Task.WhenAny(completion.Task, Task.Delay(TimeSpan.FromSeconds(45))) != completion.Task)
                return new UiMessage { Ok = false, Message = OperationTimeoutMessage };
            return await completion.Task;
        }
        finally { app.codexModePending.Remove(id); }
    }

    public static async Task<UiMessage> SaveCodexSettingsAsync(string sessionId, List<SettingsRow> rows)
    {
        App app = instance ?? throw new InvalidOperationException("应用未初始化。");
        if (IsPreview)
        {
            return new UiMessage
            {
                SessionId = sessionId,
                Ok = true,
                Close = false,
                Message = "已在预览内存中更新（未写入磁盘）。",
                Rows = rows
            };
        }
        if (app.bridge is null) return new UiMessage { Ok = false, Close = false, Message = "托盘未连接。" };
        var completion = new TaskCompletionSource<UiMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        app.codexSavePending = completion;
        app.codexSaveSessionId = sessionId;
        app.bridge.Send(new UiMessage
        {
            Type = "settingsSave",
            SessionId = sessionId,
            Immediate = true,
            Rows = rows
        });
        try
        {
            if (await Task.WhenAny(completion.Task, Task.Delay(TimeSpan.FromSeconds(35))) != completion.Task)
                return new UiMessage { Ok = false, Close = false, Message = "保存超时，请刷新确认状态。" };
            return await completion.Task;
        }
        finally
        {
            if (ReferenceEquals(app.codexSavePending, completion))
            {
                app.codexSavePending = null;
                app.codexSaveSessionId = "";
            }
        }
    }

    public static bool HasBridge => instance?.bridge is not null;

    public static async Task<UiMessage> CallClaudeSettingsAsync(
        string action,
        string payloadJson,
        bool mutation,
        CancellationToken cancellation = default)
    {
        App app = instance ?? throw new InvalidOperationException("应用未初始化。");
        if (app.bridge is null)
            return new UiMessage { Ok = false, Message = "托盘未连接。" };
        int id = ++app.claudeSettingsRequestId;
        var completion = new TaskCompletionSource<UiMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        app.claudeSettingsPending[id] = completion;
        app.bridge.Send(new UiMessage
        {
            Type = "claudeSettings",
            RequestId = id,
            Action = action,
            Payload = payloadJson
        });
        try
        {
            if (mutation)
                return await completion.Task;
            using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
            timeout.CancelAfter(TimeSpan.FromSeconds(65));
            var cancelTask = Task.Delay(Timeout.InfiniteTimeSpan, timeout.Token);
            if (await Task.WhenAny(completion.Task, cancelTask) != completion.Task)
                return new UiMessage { Ok = false, Message = "操作已取消或超时，请重试。" };
            return await completion.Task;
        }
        finally
        {
            app.claudeSettingsPending.Remove(id);
        }
    }

    public static void OpenClaudeLog()
    {
        if (IsPreview) return;
        instance?.bridge?.Send(new UiMessage { Type = "openClaudeLog" });
    }

    public static void OpenCodexLog()
    {
        if (IsPreview) return;
        instance?.bridge?.Send(new UiMessage { Type = "openCodexLog" });
    }

    public static void OpenCodexGatewayLog()
    {
        instance?.bridge?.Send(new UiMessage { Type = "openCodexGatewayLog" });
    }

    private async Task HandleQuitAsync(UiMessage message)
    {
        quitRequestId = message.RequestId;
        bridge?.Send(new UiMessage { Type = "quitAcknowledged", RequestId = quitRequestId });
        if (quitting) { bridge?.Send(new UiMessage { Type = "bye", RequestId = quitRequestId }); return; }
        if (quitDialogOpen) { settings?.ActivateWindow(); return; }
        quitDialogOpen = true;
        bool allowed;
        try { allowed = settings is null || await settings.ConfirmExitAsync(); }
        catch { allowed = false; }
        finally { quitDialogOpen = false; }
        int requestId = quitRequestId;
        if (!allowed) { bridge?.Send(new UiMessage { Type = "quitCancelled", RequestId = requestId }); return; }
        quitting = true;
        bridge?.Send(new UiMessage { Type = "bye", RequestId = requestId });
        settings?.ForceClose();
        tray?.Close();
        Exit();
    }

    private void HandleOutgoing(UiMessage message) => bridge?.Send(message);
}
