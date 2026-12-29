using System.Reflection;
using System.Text.RegularExpressions;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace ModelProviderSwitch.NativeUi;

public sealed partial class HomeView : UserControl
{
    private readonly Action<string> navigate;
    private bool hasValidClaudeStatus;
    private bool claudeBusy;
    private bool claudeRunning;
    private bool claudeCanControl;
    private string claudeMode = "api";
    private bool codexBusy;
    private bool syncingPrefs;
    private string codexCurrentProvider = "";
    private string codexPendingProvider = "";
    private string codexPendingReason = "";
    private bool codexGatewayOnline;
    private string codexGatewayReason = "";
    private string lastTheme = "system";
    private bool restorePending;
    internal bool IsCommitPending => restorePending;
    internal void ShowCommitWarning() => ShowFeedback("正在恢复官方配置，请稍后关闭。", InfoBarSeverity.Warning);

    public event Action<UiMessage>? ClaudeStatusChanged;
    public event Action<UiMessage>? CodexStatusChanged;

    public HomeView(Action<string> navigate)
    {
        this.navigate = navigate;
        InitializeComponent();
        AppVersionText.Text = ResolveAppVersionText();
        syncingPrefs = true;
        ThemeCombo.SelectedIndex = 0;
        syncingPrefs = false;
    }

    private static string ResolveAppVersionText()
    {
        var asm = typeof(App).Assembly;
        string? info = asm.GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion;
        string raw = !string.IsNullOrWhiteSpace(info)
            ? info.Split('+')[0].Trim()
            : asm.GetName().Version?.ToString() ?? "";
        return string.IsNullOrEmpty(raw)
            ? ""
            : (raw.StartsWith("v", StringComparison.OrdinalIgnoreCase) ? raw : "v" + raw);
    }

    public void LoadSession(UiMessage message)
    {
        ApplyCodexState(message);
        if (!string.IsNullOrEmpty(message.ClaudeSummary) || message.ClaudePort > 0 ||
            message.ClaudeRunning || !string.IsNullOrEmpty(message.ClaudeStatus))
        {
            ApplyClaudeStatus(message);
        }
        syncingPrefs = true;
        try
        {
            if (message.StartupEnabled.HasValue)
                StartupToggle.IsOn = message.StartupEnabled.Value;
            if (message.AutoStartGateways.HasValue)
                AutoStartGatewaysToggle.IsOn = message.AutoStartGateways.Value;
            if (message.NotificationsEnabled.HasValue)
                NotificationsToggle.IsOn = message.NotificationsEnabled.Value;
            string theme = string.IsNullOrEmpty(message.UiTheme) ? App.CurrentTheme : message.UiTheme;
            if (theme is not ("system" or "light" or "dark")) theme = "system";
            lastTheme = theme;
            ThemeCombo.SelectedIndex = theme == "light" ? 1 : theme == "dark" ? 2 : 0;
        }
        finally { syncingPrefs = false; }
    }

    public void ApplyClaudeStatus(UiMessage result)
    {
        if (result is null) return;
        if (!result.Ok && string.IsNullOrEmpty(result.ClaudeSummary))
        {
            if (!hasValidClaudeStatus)
            {
                ClaudeStatusText.Text = "状态不可用";
                ClaudeHealthyIcon.Visibility = Visibility.Collapsed;
                ClaudeStoppedIcon.Visibility = Visibility.Visible;
            }
            return;
        }
        if (string.IsNullOrEmpty(result.ClaudeSummary)) return;
        hasValidClaudeStatus = true;
        claudeRunning = result.ClaudeRunning;
        claudeMode = string.IsNullOrEmpty(result.ClaudeMode) ? "api" : result.ClaudeMode;
        claudeCanControl = string.IsNullOrEmpty(result.ClaudeMode) || result.ClaudeCanControl;
        ClaudeHealthyIcon.Visibility = Visibility.Collapsed;
        ClaudeStoppedIcon.Visibility = Visibility.Collapsed;
        ClaudeWarningIcon.Visibility = Visibility.Collapsed;
        if (claudeMode == "official" && claudeRunning)
        {
            ClaudeWarningIcon.Visibility = Visibility.Visible;
            ClaudeStatusText.Text = "账号登录，网关仍在运行";
            ClaudeStatusHint.Text = "残留本地网关";
            ClaudePortText.Text = $"127.0.0.1:{(result.ClaudePort > 0 ? result.ClaudePort : 4100)} · 仅限本机访问";
            ClaudeManageButton.Content = "停止网关";
            ToolTipService.SetToolTip(ClaudeManageButton, "停止残留的 Claude Code 本地网关");
        }
        else if (claudeMode == "official")
        {
            ClaudeHealthyIcon.Visibility = Visibility.Visible;
            ClaudeStatusText.Text = "Claude账号登录";
            ClaudeStatusHint.Text = "";
            ClaudePortText.Text = "由 Claude 原生管理";
            ClaudeManageButton.Content = "启动网关";
            ToolTipService.SetToolTip(ClaudeManageButton, "Claude账号登录无需本地网关");
        }
        else if (claudeMode is "policy" or "unmanaged" or "corrupt")
        {
            ClaudeWarningIcon.Visibility = Visibility.Visible;
            ClaudeStatusText.Text = result.ClaudeSummary;
            ClaudeStatusHint.Text = result.ClaudeModeReason;
            ClaudePortText.Text = "由 Claude 桌面应用管理";
            ClaudeManageButton.Content = "启动网关";
            ToolTipService.SetToolTip(ClaudeManageButton, result.ClaudeModeReason);
        }
        else
        {
            ClaudeStatusText.Text = result.ClaudeSummary;
            ClaudeStatusHint.Text = "API接入";
            ClaudeHealthyIcon.Visibility = claudeRunning ? Visibility.Visible : Visibility.Collapsed;
            ClaudeStoppedIcon.Visibility = claudeRunning ? Visibility.Collapsed : Visibility.Visible;
            ClaudePortText.Text = $"127.0.0.1:{(result.ClaudePort > 0 ? result.ClaudePort : 4100)} · 仅限本机访问";
            ClaudeManageButton.Content = claudeRunning ? "重启网关" : "启动网关";
            ToolTipService.SetToolTip(ClaudeManageButton, claudeRunning ? "重启 Claude Code 本地网关" : "启动 Claude Code 本地网关");
        }
        ClaudeManageButton.IsEnabled = (claudeMode == "api" || (claudeMode == "official" && claudeRunning)) && claudeCanControl && !claudeBusy;
    }

    public void ApplyCodexState(UiMessage message)
    {
        codexCurrentProvider = message.CurrentProvider ?? "";
        codexPendingProvider = message.PendingProvider ?? "";
        codexPendingReason = message.PendingReason ?? "";
        codexGatewayOnline = message.GatewayOnline;
        codexGatewayReason = message.GatewayStatusReason ?? "";
        UpdateCodexCard();
    }

    private void UpdateCodexCard()
    {
        CodexHealthyIcon.Visibility = Visibility.Collapsed;
        CodexStoppedIcon.Visibility = Visibility.Collapsed;
        CodexWarningIcon.Visibility = Visibility.Collapsed;

        bool pending = !string.IsNullOrEmpty(codexPendingProvider) ||
            (!string.IsNullOrEmpty(codexPendingReason) && codexPendingReason.Contains("待"));
        if (pending)
        {
            CodexWarningIcon.Visibility = Visibility.Visible;
            CodexStatusText.Text = "状态待确认";
            CodexStatusHint.Text = string.IsNullOrEmpty(codexPendingReason) ? "存在待确认配置切换" : codexPendingReason;
            CodexAddressText.Text = "127.0.0.1:4200 · 仅限本机访问";
            CodexManageButton.Content = "重启网关";
            CodexManageButton.IsEnabled = false;
            ToolTipService.SetToolTip(CodexManageButton, "存在待确认配置切换，暂不支持操作网关");
            return;
        }
        if (codexCurrentProvider == "lite_gateway")
        {
            if (codexGatewayOnline)
            {
                CodexHealthyIcon.Visibility = Visibility.Visible;
                CodexStatusText.Text = "网关运行中";
                CodexStatusHint.Text = "API接入";
                CodexManageButton.Content = "重启网关";
            }
            else
            {
                CodexStoppedIcon.Visibility = Visibility.Visible;
                CodexStatusText.Text = "网关已停止";
                CodexStatusHint.Text =
                    string.IsNullOrEmpty(codexGatewayReason) ||
                    codexGatewayReason is "网关已停止" or "网关离线"
                        ? "API接入"
                        : codexGatewayReason;
                CodexManageButton.Content = "启动网关";
            }
            CodexAddressText.Text = "127.0.0.1:4200 · 仅限本机访问";
            CodexManageButton.IsEnabled = !codexBusy;
            ToolTipService.SetToolTip(CodexManageButton, codexGatewayOnline ? "重启 Codex 本地网关" : "启动 Codex 本地网关");
            return;
        }
        if (codexCurrentProvider == "openai" && codexGatewayOnline)
        {
            CodexWarningIcon.Visibility = Visibility.Visible;
            CodexStatusText.Text = "账号登录，网关仍在运行";
            CodexStatusHint.Text = "残留本地网关";
            CodexAddressText.Text = "127.0.0.1:4200 · 仅限本机访问";
            CodexManageButton.Content = "停止网关";
            CodexManageButton.IsEnabled = !codexBusy;
            ToolTipService.SetToolTip(CodexManageButton, "停止 Codex 本地网关");
            return;
        }
        CodexHealthyIcon.Visibility = Visibility.Visible;
        CodexStatusText.Text = "ChatGPT账号登录";
        CodexStatusHint.Text = "";
        CodexAddressText.Text = "由 Codex 原生管理";
        CodexManageButton.Content = "启动网关";
        CodexManageButton.IsEnabled = false;
        ToolTipService.SetToolTip(CodexManageButton, "ChatGPT账号登录无需本地网关");
    }

    private async void OnClaudeManage(object sender, RoutedEventArgs e) => await ManageClaudeAsync();

    private async void OnCodexManage(object sender, RoutedEventArgs e) => await ManageCodexAsync();

    internal Task TriggerClaudeManageForTest() => ManageClaudeAsync();

    internal (string Status, bool Enabled) ClaudeCardForTest() => (ClaudeStatusText.Text, ClaudeManageButton.IsEnabled);

    internal Task TriggerCodexManageForTest() => ManageCodexAsync();

    private async Task ManageClaudeAsync()
    {
        if (claudeBusy) return;
        claudeBusy = true;
        ClaudeManageButton.IsEnabled = false;
        string action = claudeMode == "official" && claudeRunning ? "stop" : claudeRunning ? "restart" : "start";
        try
        {
            UiMessage result = await App.ManageClaudeAsync(action);
            ApplyClaudeStatus(result);
            ClaudeStatusChanged?.Invoke(result);
            if (!result.Ok && !string.IsNullOrEmpty(result.Message))
                ShowFeedback(result.Message, InfoBarSeverity.Error);
            else if (!App.IsPreview && !string.IsNullOrEmpty(result.ClaudeSummary))
                ShowFeedback("Claude Code 网关：" + result.ClaudeSummary, InfoBarSeverity.Informational);
        }
        catch (Exception exception)
        {
            ShowFeedback(exception.Message, InfoBarSeverity.Error);
        }
        finally
        {
            claudeBusy = false;
            ClaudeManageButton.IsEnabled = (claudeMode == "api" || (claudeMode == "official" && claudeRunning)) && claudeCanControl;
        }
    }

    private async Task ManageCodexAsync()
    {
        if (codexBusy) return;
        codexBusy = true;
        CodexManageButton.IsEnabled = false;
        string action = codexCurrentProvider == "openai" && codexGatewayOnline ? "stop" : codexGatewayOnline ? "restart" : "start";
        try
        {
            UiMessage result = await App.ManageCodexAsync(action);
            if (!string.IsNullOrEmpty(result.CurrentProvider) || !string.IsNullOrEmpty(result.PendingProvider))
            {
                ApplyCodexState(result);
                CodexStatusChanged?.Invoke(result);
            }
            if (!result.Ok && !string.IsNullOrEmpty(result.Message))
                ShowFeedback(result.Message, InfoBarSeverity.Error);
            else if (!App.IsPreview && !string.IsNullOrEmpty(result.Message))
                ShowFeedback(result.Message, InfoBarSeverity.Informational);
        }
        catch (Exception exception)
        {
            ShowFeedback(exception.Message, InfoBarSeverity.Error);
        }
        finally
        {
            codexBusy = false;
            UpdateCodexCard();
        }
    }

    private async void OnStartupToggled(object sender, RoutedEventArgs e)
    {
        if (syncingPrefs) return;
        bool desired = StartupToggle.IsOn;
        StartupToggle.IsEnabled = false;
        try
        {
            UiMessage reply = await App.SetStartupAsync(desired);
            if (!reply.Ok)
            {
                syncingPrefs = true;
                StartupToggle.IsOn = reply.Enabled ?? !desired;
                syncingPrefs = false;
                ShowFeedback(string.IsNullOrEmpty(reply.Message) ? "更新开机自启动失败。" : reply.Message, InfoBarSeverity.Error);
            }
            else if (!string.IsNullOrEmpty(reply.Message))
            {
                ShowFeedback(reply.Message, InfoBarSeverity.Informational);
            }
        }
        finally { StartupToggle.IsEnabled = true; }
    }

    private async void OnAutoStartGatewaysToggled(object sender, RoutedEventArgs e)
    {
        if (syncingPrefs) return;
        bool desired = AutoStartGatewaysToggle.IsOn;
        AutoStartGatewaysToggle.IsEnabled = false;
        try
        {
            UiMessage reply = await App.SetUiPrefsAsync(autoStartGateways: desired);
            if (!reply.Ok)
            {
                syncingPrefs = true;
                AutoStartGatewaysToggle.IsOn = reply.AutoStartGateways ?? !desired;
                syncingPrefs = false;
                ShowFeedback(string.IsNullOrEmpty(reply.Message) ? "保存偏好设置失败。" : reply.Message, InfoBarSeverity.Error);
            }
        }
        finally { AutoStartGatewaysToggle.IsEnabled = true; }
    }

    private async void OnNotificationsToggled(object sender, RoutedEventArgs e)
    {
        if (syncingPrefs) return;
        bool desired = NotificationsToggle.IsOn;
        NotificationsToggle.IsEnabled = false;
        try
        {
            UiMessage reply = await App.SetUiPrefsAsync(notifications: desired);
            if (!reply.Ok)
            {
                syncingPrefs = true;
                NotificationsToggle.IsOn = reply.NotificationsEnabled ?? !desired;
                syncingPrefs = false;
                ShowFeedback(string.IsNullOrEmpty(reply.Message) ? "保存偏好设置失败。" : reply.Message, InfoBarSeverity.Error);
            }
        }
        finally { NotificationsToggle.IsEnabled = true; }
    }

    private async void OnThemeChanged(object sender, SelectionChangedEventArgs e)
    {
        if (syncingPrefs) return;
        string theme = (ThemeCombo.SelectedItem as ComboBoxItem)?.Tag as string ?? "system";
        if (theme == lastTheme) return;
        string previous = lastTheme;
        lastTheme = theme;
        App.ApplyTheme(theme);
        UiMessage reply = await App.SetUiPrefsAsync(uiTheme: theme);
        if (!reply.Ok)
        {
            lastTheme = previous;
            syncingPrefs = true;
            ThemeCombo.SelectedIndex = previous == "light" ? 1 : previous == "dark" ? 2 : 0;
            syncingPrefs = false;
            App.ApplyTheme(previous);
            ShowFeedback(string.IsNullOrEmpty(reply.Message) ? "保存主题设置失败。" : reply.Message, InfoBarSeverity.Error);
        }
    }

    private async void OnCreateStartMenuShortcut(object sender, RoutedEventArgs e) =>
        await CreateShortcutAsync("startMenu", CreateStartMenuShortcutButton);

    private async void OnCreateDesktopShortcut(object sender, RoutedEventArgs e) =>
        await CreateShortcutAsync("desktop", CreateDesktopShortcutButton);

    private async Task CreateShortcutAsync(string target, Button button)
    {
        if (App.IsPreview)
        {
            ShowFeedback("界面预览不创建外部快捷方式。", InfoBarSeverity.Informational);
            return;
        }
        button.IsEnabled = false;
        try
        {
            UiMessage reply = await App.CreateShortcutAsync(target);
            string fallback = reply.Ok
                ? (target == "startMenu" ? "已创建或更新开始菜单快捷方式。" : "已创建或更新桌面快捷方式。")
                : "创建快捷方式失败。";
            ShowFeedback(string.IsNullOrEmpty(reply.Message) ? fallback : reply.Message,
                reply.Ok ? InfoBarSeverity.Success : InfoBarSeverity.Error);
        }
        finally { button.IsEnabled = true; }
    }

    private void OnOpenClaudeDir(object sender, RoutedEventArgs e)
    {
        if (App.IsPreview)
        {
            ShowFeedback("界面预览不打开外部目录。", InfoBarSeverity.Informational);
            return;
        }
        App.OpenDir("claude");
    }

    private void OnOpenCodexDir(object sender, RoutedEventArgs e)
    {
        if (App.IsPreview)
        {
            ShowFeedback("界面预览不打开外部目录。", InfoBarSeverity.Informational);
            return;
        }
        App.OpenDir("codex");
    }

    private void OnClaudeConfig(object sender, RoutedEventArgs e) => navigate("claude");

    private void OnCodexConfig(object sender, RoutedEventArgs e) => navigate("codex");

    private async void OnDiagnostics(object sender, RoutedEventArgs e)
    {
        DiagnosticsButton.IsEnabled = false;
        try {
            UiMessage result = await App.CollectDiagnosticsAsync();
            if (!result.Ok) { ShowFeedback(result.Message, InfoBarSeverity.Error); return; }
            var box = new TextBox { Text = result.Text, IsReadOnly = true, AcceptsReturn = true,
                TextWrapping = TextWrapping.Wrap, FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Consolas"), MaxHeight = 400 };
            var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = "故障诊断", Content = box,
                PrimaryButtonText = "复制诊断信息", CloseButtonText = "关闭", DefaultButton = ContentDialogButton.Close };
            if (await dialog.ShowAsync() == ContentDialogResult.Primary) {
                var data = new Windows.ApplicationModel.DataTransfer.DataPackage(); data.SetText(result.Text);
                Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(data);
                ShowFeedback("诊断信息已复制。", InfoBarSeverity.Success);
            }
        } catch (Exception ex) { ShowFeedback(ex.Message, InfoBarSeverity.Error); }
        finally { DiagnosticsButton.IsEnabled = true; }
    }

    private async void OnRestoreOfficial(object sender, RoutedEventArgs e)
    {
        if (restorePending) return;
        var confirm = new ContentDialog { XamlRoot = XamlRoot, Title = "恢复官方默认",
            Content = "仅将仍指向本机网关的受管配置切回官方默认并停止本地网关；保留登录态、自定义条目与外部配置。",
            PrimaryButtonText = "确认恢复", CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close };
        if (await confirm.ShowAsync() != ContentDialogResult.Primary) return;
        restorePending = true; RestoreOfficialButton.IsEnabled = false;
        try {
            UiMessage result = await App.RestoreOfficialAsync();
            ShowFeedback(result.Message, result.Ok ? InfoBarSeverity.Success : InfoBarSeverity.Warning);
        } catch (Exception ex) { ShowFeedback(ex.Message, InfoBarSeverity.Error); }
        finally { restorePending = false; RestoreOfficialButton.IsEnabled = true; }
    }

    private async void OnCheckUpdate(object sender, RoutedEventArgs e)
    {
        CheckUpdateButton.IsEnabled = false;
        try {
            UiMessage result = await App.CheckUpdateAsync();
            if (!result.Ok || !result.HasUpdate) { ShowFeedback(result.Message, result.Ok ? InfoBarSeverity.Informational : InfoBarSeverity.Warning); return; }
            var dialog = new ContentDialog { XamlRoot = XamlRoot, Title = "发现新版本 " + result.LatestVersion,
                Content = result.Notes, PrimaryButtonText = "打开发布页", CloseButtonText = "关闭", DefaultButton = ContentDialogButton.Close };
            if (await dialog.ShowAsync() == ContentDialogResult.Primary) App.OpenReleaseUrl(result.ReleaseUrl);
        } catch (Exception ex) { ShowFeedback(ex.Message, InfoBarSeverity.Error); }
        finally { CheckUpdateButton.IsEnabled = true; }
    }

    private void OnFeedbackClosed(InfoBar sender, InfoBarClosedEventArgs args)
    {
        Feedback.Visibility = Visibility.Collapsed;
    }

    private void ShowFeedback(string message, InfoBarSeverity severity)
    {
        Feedback.Severity = severity;
        Feedback.Title = severity == InfoBarSeverity.Error ? "操作未完成" : "操作状态";
        Feedback.Message = message;
        Feedback.Visibility = Visibility.Visible;
        Feedback.IsOpen = true;
    }

    internal void VerifySelfTest()
    {
        ClaudeSettingsView.Require(DiagnosticsButton is not null && RestoreOfficialButton is not null && CheckUpdateButton is not null &&
            DiagnosticsButton.IsEnabled && RestoreOfficialButton.IsEnabled && CheckUpdateButton.IsEnabled, "home maintenance controls loaded");
        ClaudeSettingsView.Require(ClaudeStatusText is not null && ClaudePortText is not null &&
            ClaudeManageButton is not null && CodexStatusText is not null && CodexManageButton is not null,
            "home cards and controls loaded");
        ClaudeSettingsView.Require(StartupToggle is not null && AutoStartGatewaysToggle is not null &&
            NotificationsToggle is not null && ThemeCombo is not null &&
            CreateStartMenuShortcutButton is not null && CreateDesktopShortcutButton is not null &&
            Equals(CreateStartMenuShortcutButton.Content, "开始菜单") &&
            Equals(CreateDesktopShortcutButton.Content, "桌面") &&
            OpenClaudeDirButton is not null && OpenCodexDirButton is not null &&
            Equals(OpenClaudeDirButton.Content, "Claude Code 目录"),
            "home general setting cards including shortcuts loaded");
        ApplyCodexState(new UiMessage { CurrentProvider = "lite_gateway", GatewayOnline = true });
        ClaudeSettingsView.Require((CodexStatusText?.Text ?? "") == "网关运行中" &&
            (CodexStatusHint?.Text ?? "") == "API接入" &&
            !(CodexStatusHint?.Text ?? "").Contains("模式") &&
            (CodexAddressText?.Text ?? "").Contains("4200") &&
            (CodexManageButton?.IsEnabled == true) &&
            Equals(CodexManageButton?.Content, "重启网关"),
            "home shows Codex API online state");
        ApplyCodexState(new UiMessage { CurrentProvider = "lite_gateway", GatewayOnline = false, GatewayStatusReason = "" });
        ClaudeSettingsView.Require((CodexStatusText?.Text ?? "") == "网关已停止" &&
            (CodexStatusHint?.Text ?? "") == "API接入" &&
            (CodexManageButton?.IsEnabled == true) &&
            Equals(CodexManageButton?.Content, "启动网关"),
            "home shows Codex API stopped state with API hint");
        ApplyCodexState(new UiMessage { CurrentProvider = "lite_gateway", GatewayOnline = false, GatewayStatusReason = "网关已停止" });
        ClaudeSettingsView.Require((CodexStatusText?.Text ?? "") == "网关已停止" &&
            (CodexStatusHint?.Text ?? "") == "API接入",
            "home deduplicates Codex stopped reason into API hint");
        ApplyCodexState(new UiMessage { CurrentProvider = "lite_gateway", GatewayOnline = false, GatewayStatusReason = "网关路由待恢复" });
        ClaudeSettingsView.Require((CodexStatusText?.Text ?? "") == "网关已停止" &&
            (CodexStatusHint?.Text ?? "") == "网关路由待恢复",
            "home preserves specific Codex route recovery reason");
        ApplyCodexState(new UiMessage { CurrentProvider = "openai", GatewayOnline = false });
        ClaudeSettingsView.Require((CodexStatusText?.Text ?? "") == "ChatGPT账号登录" &&
            !(CodexStatusText?.Text ?? "").Contains("模式") &&
            (CodexManageButton?.IsEnabled == false),
            "home disables Codex manage in official mode without redundant parenthetical");
        ApplyCodexState(new UiMessage { CurrentProvider = "openai", GatewayOnline = true });
        ClaudeSettingsView.Require(CodexWarningIcon?.Visibility == Visibility.Visible && CodexStatusText?.Text == "账号登录，网关仍在运行" &&
            CodexManageButton?.IsEnabled == true && Equals(CodexManageButton?.Content, "停止网关"), "home exposes Codex residual stop");
        ApplyCodexState(new UiMessage { PendingProvider = "lite_gateway", PendingReason = "待确认" });
        ClaudeSettingsView.Require((CodexStatusText?.Text ?? "") == "状态待确认" &&
            (CodexManageButton?.IsEnabled == false),
            "home disables Codex manage when pending");
        ApplyClaudeStatus(new UiMessage { Ok = true, ClaudeSummary = "网关运行中", ClaudePort = 4100, ClaudeRunning = true });
        ClaudeSettingsView.Require((ClaudeStatusText?.Text ?? "") == "网关运行中" &&
            Equals(ClaudeManageButton?.Content, "重启网关"),
            "home shows Claude running state without ratio");
        ApplyClaudeStatus(new UiMessage { Ok = false, Message = "busy" });
        ClaudeSettingsView.Require((ClaudeStatusText?.Text ?? "") == "网关运行中",
            "home keeps valid status on transient busy");
        ApplyClaudeStatus(new UiMessage { Ok = true, ClaudeSummary = "网关部分可用 (2/3)", ClaudePort = 4100, ClaudeRunning = true });
        ClaudeSettingsView.Require((ClaudeStatusText?.Text ?? "") == "网关部分可用 (2/3)",
            "home preserves Claude degraded ratio");
        ApplyClaudeStatus(new UiMessage { Ok = true, ClaudeMode = "api", ClaudeSummary = "网关已停止", ClaudeCanControl = true });
        ClaudeSettingsView.Require(ClaudeStatusText?.Text == "网关已停止" && ClaudeStatusHint.Text == "API接入" && ClaudeManageButton?.IsEnabled == true,
            "home enables stopped Claude API gateway");
        ApplyClaudeStatus(new UiMessage { Ok = true, ClaudeMode = "official", ClaudeSummary = "Claude账号登录" });
        ClaudeSettingsView.Require(ClaudeStatusText?.Text == "Claude账号登录" && ClaudePortText?.Text == "由 Claude 原生管理" && ClaudeManageButton?.IsEnabled == false,
            "home disables gateway in Claude account mode");
        ApplyClaudeStatus(new UiMessage { Ok = true, ClaudeMode = "official", ClaudeSummary = "账号登录，网关仍在运行", ClaudeRunning = true, ClaudeCanControl = true });
        ClaudeSettingsView.Require(ClaudeWarningIcon.Visibility == Visibility.Visible && ClaudeStatusText?.Text == "账号登录，网关仍在运行" &&
            Equals(ClaudeManageButton?.Content, "停止网关") && ClaudeManageButton?.IsEnabled == true,
            "home exposes a recoverable Claude gateway in account mode");
        ApplyClaudeStatus(new UiMessage { Ok = true, ClaudeMode = "unmanaged", ClaudeSummary = "外部推理配置", ClaudeModeReason = "受保护" });
        ClaudeSettingsView.Require(ClaudeWarningIcon.Visibility == Visibility.Visible && ClaudeStatusHint.Text == "受保护" && ClaudeManageButton?.IsEnabled == false,
            "home warns and disables gateway for unmanaged Claude configuration");
        ClaudeSettingsView.Require(Feedback.Visibility == Visibility.Collapsed,
            "home hidden InfoBar collapses");
        string ver = AppVersionText?.Text ?? "";
        ClaudeSettingsView.Require(
            ver.StartsWith("v") && !ver.Contains('+') &&
            Regex.IsMatch(ver, @"^v\d+\.\d+(?:\.\d+)?$"),
            $"home about card displays clean app version (got '{ver}')");
    }
}
