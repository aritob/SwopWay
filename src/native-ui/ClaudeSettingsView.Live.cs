using System.Text.Json;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace ModelProviderSwitch.NativeUi;

public sealed partial class ClaudeSettingsView
{
    private bool reviewOffered;
    private SettingsClient? liveClient;
    private BridgeReply? lastSaveReply;
    private readonly CancellationTokenSource liveLifetime = new();
    private DispatcherQueueTimer? healthTimer;
    private bool liveLoaded;
    private bool liveInitialized = true;
    private bool liveBusy;
    private bool liveCommitPending;
    private bool healthRunning;
    private bool liveClosed;
    private bool hasValidHealth;
    private bool claudeRunning;
    private bool claudeCanControl = true;
    private string claudeMode = "api";
    private string claudeModeReason = "";
    private bool modeSwitchBusy;
    private string desktopSyncPreview = "";
    private string desktopSyncEntryId = "";
    private string desktopSyncFingerprint = "";
    private bool desktopSyncNeeded;
    private string desktopSyncReason = "";

    public Action<UiMessage>? StatusUpdated;

    private void InitializeLiveSettings()
    {
        HeaderDescription.Text = "管理 Claude Code 的模型连接与本地网关。";
        GatewayStatus.Text = "正在检查网关…";
        StatusHint.Text = "";
        HealthyIcon.Visibility = Visibility.Collapsed;
        StoppedIcon.Visibility = Visibility.Collapsed;
        WarningIcon.Visibility = Visibility.Collapsed;
        hasValidHealth = false;
        ModelCount.Text = "正在读取模型…";
        liveClient = App.HasBridge ? new SettingsClient() : null;
        UpdateLiveAvailability();
    }

    public bool IsCommitPending => liveCommitPending || modeSwitchBusy;
    public void ShowCommitWarning() => Notify("正在完成 Claude Code 配置写入，请稍后关闭。");
    public void OnWindowClosed()
    {
        liveClosed = true;
        healthTimer?.Stop();
        liveLifetime.Cancel();
    }

    private void UpdateLiveAvailability()
    {
        if (liveClosed)
            return;
        if (App.IsPreview && !App.IsSelfTest)
        {
            AddModelButton.IsEnabled = !liveBusy;
            ModelList.IsEnabled = !liveBusy;
            RefreshButton.IsEnabled = !liveBusy;
            LogsButton.IsEnabled = !liveBusy;
            RestartButton.IsEnabled = !liveBusy;
            MasterKeyMenuItem.IsEnabled = !liveBusy;
            SyncDesktopMenuItem.IsEnabled = !liveBusy;
            return;
        }
        AddModelButton.IsEnabled = liveLoaded && liveInitialized && !liveBusy;
        MasterKeyMenuItem.Text = liveInitialized ? "修改主口令" : "初始化主口令";
        MasterKeyMenuItem.IsEnabled = liveLoaded && !liveBusy;
        SyncDesktopMenuItem.IsEnabled = !liveBusy && !modeSwitchBusy;
        ModelList.IsEnabled = liveLoaded && liveInitialized && !liveBusy;
        RefreshButton.IsEnabled = !liveBusy;
        LogsButton.IsEnabled = !liveBusy;
        RestartButton.IsEnabled = !liveBusy && !modeSwitchBusy && claudeCanControl &&
            ((liveLoaded && liveInitialized && claudeMode == "api") || (claudeMode == "official" && claudeRunning));
    }

    private void SetLiveBusy(bool value, bool committing = false)
    {
        liveBusy = value;
        liveCommitPending = value && committing;
        UpdateLiveAvailability();
    }

    private void ApplyMutationOutcome(BridgeReply reply, string baseSuccess, string? aliasSuffix = null)
    {
        _ = RefreshDesktopSyncAsync();
        if (reply.StatusUpdate is not null)
        {
            ApplyHealthResult(reply.StatusUpdate);
            StatusUpdated?.Invoke(reply.StatusUpdate);
        }
        if (liveClosed) return;
        string suffix = string.IsNullOrEmpty(aliasSuffix) ? "" : aliasSuffix;
        if (claudeMode == "official")
            Notify($"{baseSuccess}，切换至 API接入 后生效。", InfoBarSeverity.Informational);
        else if (reply.Reloaded)
            Notify($"{baseSuccess}并热重载生效。{suffix}", InfoBarSeverity.Success);
        else if (reply.NeedsRestart)
            Notify($"{baseSuccess}，但热重载未完成：{reply.ReloadMessage}", InfoBarSeverity.Warning);
        else
            Notify($"{baseSuccess}，启动网关后生效。{suffix}", InfoBarSeverity.Informational);
    }

    private async Task StartLiveSettingsAsync()
    {
        SetLiveBusy(true);
        try
        {
            await LoadLiveModelsAsync();
            await RefreshDesktopSyncAsync();
            await CheckLiveHealthAsync();
        }
        finally { SetLiveBusy(false); }
        if (liveClosed)
            return;
        healthTimer = DispatcherQueue.CreateTimer();
        healthTimer.Interval = TimeSpan.FromSeconds(5);
        healthTimer.Tick += async (_, _) => await CheckLiveHealthAsync();
        healthTimer.Start();
    }

    private async Task<bool> LoadLiveModelsAsync()
    {
        try
        {
            if (liveClient is null)
                throw new InvalidOperationException(App.StartupError ?? "界面适配层尚未就绪。");
            BridgeReply reply = await liveClient.CallAsync("list", new { }, cancellation: liveLifetime.Token);
            if (liveClosed)
                return false;
            if (!reply.Ok)
                throw new InvalidOperationException(reply.Message);
            var snapshot = reply.Data.Deserialize<SettingsSnapshot>(SettingsClient.JsonOptions)
                ?? throw new InvalidOperationException("无法解析模型配置。");
            liveInitialized = snapshot.Initialized;
            liveClient.Version = snapshot.Version;
            Models.Clear();
            if (!snapshot.Initialized)
            {
                liveLoaded = true;
                ModelCount.Text = "尚未初始化";
                UpdateLiveAvailability();
                Notify("当前电脑尚未初始化 Claude Code 本地凭据库，请点击右上角“…”→“初始化主口令”完成首次配置。", InfoBarSeverity.Warning);
                return true;
            }
            foreach (var model in snapshot.Models)
                Models.Add(model.ToRow());
            liveLoaded = true;
            UpdateLiveAvailability();
            var pending = snapshot.Models.Where(row => row.Pending).ToArray();
            if (pending.Length > 0 && !reviewOffered)
            {
                reviewOffered = true;
                var review = Dialog("确认旧 Key 均属于以下地址？", new ScrollViewer
                {
                    MaxHeight = 320,
                    Content = new TextBlock
                    {
                        TextWrapping = TextWrapping.Wrap,
                        Text = string.Join("\n", pending.Select(row => $"{row.Alias}  {row.ApiBase}"))
                    }
                }, "逐项重填");
                review.PrimaryButtonText = "确认关联";
                review.DefaultButton = ContentDialogButton.Close;
                var choice = await review.ShowAsync();
                if (liveClosed)
                    return false;
                if (choice == ContentDialogResult.Primary)
                {
                    var (prevBusy, prevCommit) = (liveBusy, liveCommitPending);
                    SetLiveBusy(true, committing: true);
                    BridgeReply result;
                    try
                    {
                        result = await liveClient.CallAsync("confirm", new { }, mutation: true);
                        if (liveClosed)
                            return false;
                        if (!result.Ok)
                        {
                            reviewOffered = false;
                            Notify("无法确认关联：" + result.Message, InfoBarSeverity.Error);
                            return false;
                        }
                    }
                    catch (Exception exception)
                    {
                        reviewOffered = false;
                        if (!liveClosed)
                            Notify("无法确认关联：" + exception.Message, InfoBarSeverity.Error);
                        return false;
                    }
                    finally { SetLiveBusy(prevBusy, committing: prevCommit); }
                    bool reloaded = await LoadLiveModelsAsync();
                    ApplyMutationOutcome(result, "旧 Key 关联已确认");
                    return reloaded;
                }
            }
            return true;
        }
        catch (Exception exception)
        {
            liveLoaded = false;
            if (!liveClosed)
                Notify("无法读取模型配置：" + exception.Message, InfoBarSeverity.Error);
            return false;
        }
        finally { UpdateLiveAvailability(); }
    }

    private async Task CheckLiveHealthAsync()
    {
        if (healthRunning || liveClosed)
            return;
        healthRunning = true;
        UiMessage result;
        try { result = await App.ManageClaudeAsync("status"); }
        catch (Exception exception) { result = new UiMessage { Ok = false, Message = exception.Message }; }
        finally { healthRunning = false; }
        if (liveClosed) return;
        // A transient busy/timeout reply without a summary must not replace
        // an already valid status text or icon.
        if (!result.Ok && string.IsNullOrEmpty(result.ClaudeSummary))
        {
            if (!hasValidHealth)
            {
                GatewayStatus.Text = "状态不可用";
                HealthyIcon.Visibility = Visibility.Collapsed;
                StoppedIcon.Visibility = Visibility.Visible;
            }
            StatusUpdated?.Invoke(result);
            return;
        }
        ApplyHealthResult(result);
        StatusUpdated?.Invoke(result);
    }

    private void ApplyHealthResult(UiMessage result)
    {
        if (result is null || (!result.Ok && string.IsNullOrEmpty(result.ClaudeSummary)))
            return;
        if (string.IsNullOrEmpty(result.ClaudeSummary))
            return;
        hasValidHealth = true;
        claudeRunning = result.ClaudeRunning;
        claudeMode = string.IsNullOrEmpty(result.ClaudeMode) ? "api" : result.ClaudeMode;
        claudeModeReason = result.ClaudeModeReason ?? "";
        claudeCanControl = string.IsNullOrEmpty(result.ClaudeMode) || result.ClaudeCanControl;
        HealthyIcon.Visibility = Visibility.Collapsed;
        StoppedIcon.Visibility = Visibility.Collapsed;
        WarningIcon.Visibility = Visibility.Collapsed;
        if (claudeMode == "official" && claudeRunning)
        {
            WarningIcon.Visibility = Visibility.Visible;
            GatewayStatus.Text = "账号登录，网关仍在运行"; StatusHint.Text = "残留本地网关";
            GatewayAddress.Text = $"127.0.0.1:{(result.ClaudePort > 0 ? result.ClaudePort : 4100)} · 仅限本机访问";
            RestartButton.Content = "停止网关";
            ToolTipService.SetToolTip(RestartButton, "停止残留的 Claude Code 本地网关");
        }
        else if (claudeMode == "official")
        {
            HealthyIcon.Visibility = Visibility.Visible;
            GatewayStatus.Text = "Claude账号登录"; StatusHint.Text = "";
            GatewayAddress.Text = "由 Claude 原生管理"; RestartButton.Content = "启动网关";
            ToolTipService.SetToolTip(RestartButton, "Claude账号登录无需本地网关");
        }
        else if (claudeMode is "policy" or "unmanaged" or "corrupt")
        {
            WarningIcon.Visibility = Visibility.Visible;
            GatewayStatus.Text = result.ClaudeSummary; StatusHint.Text = claudeModeReason;
            GatewayAddress.Text = "由 Claude 桌面应用管理"; RestartButton.Content = "启动网关";
            ToolTipService.SetToolTip(RestartButton, claudeModeReason);
        }
        else
        {
            GatewayStatus.Text = result.ClaudeSummary; StatusHint.Text = "API接入";
            GatewayAddress.Text = $"127.0.0.1:{(result.ClaudePort > 0 ? result.ClaudePort : 4100)} · 仅限本机访问";
            HealthyIcon.Visibility = claudeRunning ? Visibility.Visible : Visibility.Collapsed;
            StoppedIcon.Visibility = claudeRunning ? Visibility.Collapsed : Visibility.Visible;
            RestartButton.Content = claudeRunning ? "重启网关" : "启动网关";
            ToolTipService.SetToolTip(RestartButton, claudeRunning ? "重启 Claude Code 本地网关" : "启动 Claude Code 本地网关");
        }
        UpdateLiveAvailability();
    }

    private void OnClaudeMoreOpening(object sender, object e)
    {
        ClaudeModeOfficialItem.IsChecked = claudeMode == "official";
        ClaudeModeApiItem.IsChecked = claudeMode == "api";
        bool allowed = (claudeMode is "official" or "api") && !modeSwitchBusy && !liveBusy;
        ClaudeModeOfficialItem.IsEnabled = allowed;
        ClaudeModeApiItem.IsEnabled = allowed;
        ToolTipService.SetToolTip(ClaudeModeOfficialItem, claudeModeReason);
        ToolTipService.SetToolTip(ClaudeModeApiItem, claudeModeReason);
    }

    private async void OnSwitchClaudeModeOfficial(object sender, RoutedEventArgs e) => await SwitchClaudeModeAsync("official");
    private async void OnSwitchClaudeModeApi(object sender, RoutedEventArgs e) => await SwitchClaudeModeAsync("api");

    private async Task SwitchClaudeModeAsync(string modeId)
    {
        if (modeSwitchBusy || liveBusy) return;
        modeSwitchBusy = true;
        UpdateLiveAvailability();
        try
        {
            UiMessage result = await App.SwitchClaudeModeAsync(modeId);
            if (!string.IsNullOrEmpty(result.ClaudeSummary))
            {
                ApplyHealthResult(result);
                StatusUpdated?.Invoke(result);
            }
            Notify(string.IsNullOrEmpty(result.Message) ? (result.Ok ? "模式切换完成。" : "模式切换失败。") : result.Message,
                result.Ok ? InfoBarSeverity.Informational : InfoBarSeverity.Error);
            if (result.Message == App.OperationTimeoutMessage) { _ = CheckLiveHealthAsync(); _ = RefreshDesktopSyncAsync(); }
            else await RefreshDesktopSyncAsync();
        }
        catch (Exception exception) { Notify(exception.Message, InfoBarSeverity.Error); }
        finally { modeSwitchBusy = false; UpdateLiveAvailability(); }
    }

    public void ApplyExternalStatus(UiMessage result)
    {
        if (liveClosed) return;
        if (!result.Ok && string.IsNullOrEmpty(result.ClaudeSummary)) return;
        ApplyHealthResult(result);
    }

    private async Task RefreshLiveAsync()
    {
        if (liveBusy || liveClosed)
            return;
        SetLiveBusy(true);
        try
        {
            bool ok = await LoadLiveModelsAsync();
            await RefreshDesktopSyncAsync();
            await CheckLiveHealthAsync();
            if (ok && !liveClosed)
                Notify("已刷新模型配置与网关状态。");
        }
        finally { SetLiveBusy(false); }
    }

    private async Task<BridgeReply> SaveLiveModelAsync(ModelInput input)
    {
        if (liveClient is null)
            throw new InvalidOperationException("界面适配层尚未就绪。");
        lastSaveReply = null;
        SetLiveBusy(true, committing: true);
        try
        {
            BridgeReply reply = await liveClient.CallAsync("save_model", new
            {
                alias = input.Alias,
                original_alias = input.OriginalAlias,
                provider_name = input.Provider,
                upstream_model = input.Upstream,
                api_base = input.Endpoint,
                timeout_seconds = input.Timeout,
                api_key = input.Key
            }, mutation: true);
            lastSaveReply = reply;
            if (reply.Ok || reply.Error?.ConfigWritten == true) {
                await LoadLiveModelsAsync();
                await RefreshDesktopSyncAsync();
            }
            return reply;
        }
        finally { SetLiveBusy(false); }
    }

    private async Task RestartLiveAsync()
    {
        if (liveClient is null || liveBusy)
            return;
        string action = claudeMode == "official" && claudeRunning ? "stop" : claudeRunning ? "restart" : "start";
        SetLiveBusy(true, committing: true);
        Notify(action == "stop" ? "正在停止网关…" : claudeRunning ? "正在重启网关…" : "正在启动网关…");
        try
        {
            var result = await App.ManageClaudeAsync(action);
            if (!string.IsNullOrEmpty(result.ClaudeSummary))
            {
                ApplyHealthResult(result);
                StatusUpdated?.Invoke(result);
            }
            Notify(result.Ok ? "网关操作完成。" : result.Message,
                result.Ok ? InfoBarSeverity.Informational : InfoBarSeverity.Error);
            await CheckLiveHealthAsync();
        }
        catch (Exception exception) { Notify(exception.Message, InfoBarSeverity.Error); }
        finally { SetLiveBusy(false); }
    }

    private Task OpenLiveLogAsync()
    {
        if (!liveClosed)
            App.OpenClaudeLog();
        return Task.CompletedTask;
    }

    private async Task RefreshDesktopSyncAsync()
    {
        if (liveClient is null || liveClosed) return;
        try {
            var reply = await liveClient.CallAsync("get_desktop_sync", new { }, cancellation: liveLifetime.Token);
            if (liveClosed) return;
            if (!reply.Ok) { desktopSyncNeeded = false; desktopSyncReason = reply.Message; DesktopSyncBar.IsOpen = false; return; }
            ApplyDesktopSyncState(reply.Data);
        } catch { desktopSyncNeeded = false; desktopSyncReason = "无法读取桌面同步状态。"; if (!liveClosed) DesktopSyncBar.IsOpen = false; }
    }

    private void ApplyDesktopSyncState(JsonElement data)
    {
            bool outOfSync = data.TryGetProperty("status", out var status) && status.GetString() == "out_of_sync";
            desktopSyncNeeded = outOfSync;
            desktopSyncEntryId = outOfSync && data.TryGetProperty("entry_id", out var entryId) ? entryId.GetString() ?? "" : "";
            desktopSyncFingerprint = outOfSync && data.TryGetProperty("preview_fingerprint", out var fingerprint) ? fingerprint.GetString() ?? "" : "";
            desktopSyncReason = data.TryGetProperty("reason", out var reason) ? reason.GetString() ?? "" : "";
            DesktopSyncBar.IsOpen = outOfSync;
            DesktopSyncBar.Message = outOfSync && data.TryGetProperty("summary", out var summary) ? summary.GetString() ?? "" : "";
            desktopSyncPreview = DesktopSyncBar.Message;
            if (outOfSync && data.TryGetProperty("models_added", out var added) && added.GetArrayLength() > 0)
                desktopSyncPreview += "\n新增：" + string.Join("、", added.EnumerateArray().Select(x => x.GetString()));
            if (outOfSync && data.TryGetProperty("models_removed", out var removed) && removed.GetArrayLength() > 0)
                desktopSyncPreview += "\n移除：" + string.Join("、", removed.EnumerateArray().Select(x => x.GetString()));
    }

    private async void OnSyncDesktop(object sender, RoutedEventArgs e)
    {
        if (liveBusy || modeSwitchBusy) return;
        await RefreshDesktopSyncAsync();
        if (!desktopSyncNeeded || string.IsNullOrEmpty(desktopSyncEntryId) || string.IsNullOrEmpty(desktopSyncFingerprint)) { Notify(string.IsNullOrEmpty(desktopSyncReason) ? "请刷新桌面配置预览后重试。" : desktopSyncReason); return; }
        string entryId = desktopSyncEntryId, fingerprint = desktopSyncFingerprint;
        var confirm = Dialog("同步到 Claude 桌面应用", desktopSyncPreview + "\n\n将自动备份原条目并保留自定义字段；若 Claude 桌面应用正在运行将自动优雅重启。", "取消");
        confirm.PrimaryButtonText = "确认同步";
        if (await confirm.ShowAsync() != ContentDialogResult.Primary) return;
        SetLiveBusy(true, committing: true);
        try {
            var result = await App.SyncClaudeDesktopAsync(entryId, fingerprint);
            Notify(result.Message, result.Ok ? InfoBarSeverity.Success : InfoBarSeverity.Error);
            if (result.Message == App.OperationTimeoutMessage) { _ = RefreshDesktopSyncAsync(); _ = CheckLiveHealthAsync(); }
            else { await RefreshDesktopSyncAsync(); await CheckLiveHealthAsync(); }
        } catch (Exception exception) { Notify(exception.Message, InfoBarSeverity.Error); }
        finally { SetLiveBusy(false); }
    }

    private async Task TestLiveProviderAsync(PreviewModel model)
    {
        if (liveClient is null || liveBusy)
            return;
        SetLiveBusy(true);
        Notify($"正在直接测试 {model.Alias} 的提供商连接…");
        string message;
        bool success;
        try
        {
            var reply = await liveClient.CallAsync("test_provider", new { alias = model.Alias },
                cancellation: liveLifetime.Token);
            success = reply.Ok && reply.Data.GetProperty("success").GetBoolean();
            message = reply.Ok ? reply.Data.GetProperty("message").GetString() ?? "" : reply.Message;
        }
        catch (Exception exception) { success = false; message = exception.Message; }
        finally { SetLiveBusy(false); }
        if (!liveClosed)
        {
            Notify(message, success ? InfoBarSeverity.Success : InfoBarSeverity.Error);
            await Dialog("提供商测试", message).ShowAsync();
        }
    }

    private async Task DeleteLiveModelAsync(PreviewModel model)
    {
        if (liveClient is null || liveBusy)
            return;
        var confirm = Dialog("删除模型", $"确定删除 {model.Alias}？", "取消");
        confirm.PrimaryButtonText = "删除";
        if (await confirm.ShowAsync() != ContentDialogResult.Primary)
            return;
        SetLiveBusy(true, committing: true);
        try
        {
            var reply = await liveClient.CallAsync("delete_model", new { alias = model.Alias }, mutation: true);
            if (reply.Ok || reply.Error?.ConfigWritten == true)
                await LoadLiveModelsAsync();
            if (reply.Ok)
                ApplyMutationOutcome(reply, $"{model.Alias} 已删除");
            else
                Notify(reply.Message, InfoBarSeverity.Error);
        }
        catch (Exception exception) { Notify(exception.Message, InfoBarSeverity.Error); }
        finally { SetLiveBusy(false); }
    }

    private async Task ChangeLiveMasterAsync()
    {
        if (liveClient is null || liveBusy)
            return;
        bool initializing = !liveInitialized;
        BridgeReply? savedReply = null;
        var dialog = new MasterKeyDialog(initializing) { XamlRoot = RootLayout.XamlRoot, RequestedTheme = App.CurrentElementTheme };
        dialog.SaveRequested = async (first, second) =>
        {
            SetLiveBusy(true, committing: true);
            try
            {
                var r = await liveClient.CallAsync(
                    initializing ? "init_store" : "set_master",
                    new { first, second },
                    mutation: true);
                savedReply = r;
                return r;
            }
            finally { SetLiveBusy(false); }
        };
        try
        {
            if (await dialog.ShowAsync() == ContentDialogResult.Primary && dialog.LiveSaved)
            {
                SetLiveBusy(true);
                try
                {
                    await LoadLiveModelsAsync();
                    await RefreshDesktopSyncAsync();
                    if (!liveClosed)
                    {
                        if (initializing)
                            Notify("本地凭据库已初始化。请新增或编辑模型填入 API Key 后启动网关。");
                        else if (savedReply is { Reloaded: true })
                            ApplyMutationOutcome(savedReply, "主口令已更新", "请在 Claude Code 中填写相同口令并重启应用。");
                        else if (savedReply is { NeedsRestart: true })
                            ApplyMutationOutcome(savedReply, "主口令已更新");
                        else
                            Notify("主口令已更新，启动网关后生效。请在 Claude Code 中填写相同口令并重启应用。");
                    }
                }
                finally { SetLiveBusy(false); }
            }
        }
        finally { dialog.ClearSensitiveInput(); }
    }
}
