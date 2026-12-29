using System.Collections.ObjectModel;
using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace ModelProviderSwitch.NativeUi;

public sealed class ModelDraft : INotifyPropertyChanged
{
    public string Slug { get; set; } = "";
    public string Display { get; set; } = "";
    public List<string> Levels { get; set; } = [];
    public string Default { get; set; } = "";
    public string LevelsText => Levels.Count == 0 ? "—" : string.Join(", ", Levels);
    public string DefaultText => string.IsNullOrEmpty(Default) ? "—" : Default;
    public event PropertyChangedEventHandler? PropertyChanged;
    public void Raise(string? name = null) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
}

public sealed class ProviderDraft : INotifyPropertyChanged
{
    public string RowId { get; set; } = "";
    public string Label { get; set; } = "";
    public string ProviderId { get; set; } = "";
    public string Preset { get; set; } = "";
    public bool Builtin { get; set; }
    public bool IsNew { get; set; }
    public string BaseUrl { get; set; } = "";
    public string WireApi { get; set; } = "responses";
    public bool HasKey { get; set; }
    public string KeyMode { get; set; } = "keep";
    public string Key { get; set; } = "";
    public ObservableCollection<ModelDraft> Models { get; } = [];
    public string Badge { get; set; } = "";
    public string DisplayLabel => Label;
    public Visibility BadgeVisibility => string.IsNullOrEmpty(Badge) ? Visibility.Collapsed : Visibility.Visible;
    public string ProviderMeta => $"{ProviderId} · {WireApi}";
    public string KeyDescription => KeyMode == "replace" ? "API Key 将替换"
        : KeyMode == "clear" ? "API Key 保存时清空"
        : HasKey ? "API Key 已配置" : "API Key 未配置";
    public string ModelsDescription => $"{Models.Count} 个模型";
    public string Summary => $"{ProviderMeta} · {ModelsDescription} · {KeyDescription}";
    public string EditAutomationName => "编辑 " + Label;
    public string MoreAutomationName => Label + " 的更多操作";

    public event PropertyChangedEventHandler? PropertyChanged;
    public void Raise(string? name = null) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
    public void RaiseDisplay()
    {
        Raise(nameof(DisplayLabel));
        Raise(nameof(EditAutomationName));
        Raise(nameof(MoreAutomationName));
    }
    public void RaiseSummary()
    {
        Raise(nameof(ProviderMeta));
        Raise(nameof(BaseUrl));
        Raise(nameof(KeyDescription));
        Raise(nameof(ModelsDescription));
        Raise(nameof(Summary));
    }

    public SettingsRow ToRow() => new()
    {
        RowId = RowId,
        Label = Label,
        Provider = ProviderId,
        Preset = Preset,
        Builtin = Builtin,
        BaseUrl = BaseUrl,
        WireApi = WireApi,
        HasKey = HasKey,
        KeyMode = KeyMode,
        Key = Key,
        Models = Models.Select(m => new ModelEntry
        {
            Slug = m.Slug,
            Display = m.Display,
            Levels = [.. m.Levels],
            Default = m.Default
        }).ToList()
    };

    public static ProviderDraft FromRow(SettingsRow row)
    {
        var draft = new ProviderDraft
        {
            RowId = row.RowId,
            Label = row.Label,
            ProviderId = row.Provider,
            Preset = row.Preset,
            Builtin = row.Builtin,
            IsNew = row.RowId.StartsWith("new", StringComparison.Ordinal),
            BaseUrl = row.BaseUrl,
            WireApi = string.IsNullOrEmpty(row.WireApi) ? "responses" : row.WireApi,
            HasKey = row.HasKey
        };
        foreach (ModelEntry model in row.Models ?? [])
        {
            draft.Models.Add(new ModelDraft
            {
                Slug = model.Slug,
                Display = model.Display,
                Levels = [.. model.Levels],
                Default = model.Default
            });
        }
        return draft;
    }
}

public sealed partial class CodexSettingsView : UserControl
{
    private readonly Action<UiMessage> send;
    private readonly ObservableCollection<ProviderDraft> providers = [];
    private readonly List<string> allLevels = [];
    private ProviderEditorDialog? activeDialog;
    private bool saving;
    private bool providerDialogOpen;
    private bool codexStatusBusy;
    private bool codexManageBusy;
    private bool modeSwitchBusy;
    private string sessionId = "";
    private string currentProvider = "";
    private string pendingProvider = "";
    private string pendingReason = "";
    private bool gatewayOnline;
    private string gatewayStatusReason = "";

    public Action<UiMessage>? CodexStatusUpdated { get; set; }

    public CodexSettingsView(Action<UiMessage> send)
    {
        this.send = send;
        InitializeComponent();
        ProviderList.ItemsSource = providers;
        providers.CollectionChanged += (_, _) => RefreshProviderListState();
        RefreshProviderListState();
    }

    public bool IsCommitPending => saving;
    public void ShowSavingWarning() => ShowBar(InfoBarSeverity.Warning, "正在保存", "正在保存 Codex 配置，请稍后关闭。");
    public void OnNavigatedAway() => activeDialog?.ClearSensitiveInput();
    public void OnWindowClosed() => send(new UiMessage { Type = "settingsClosed", SessionId = sessionId });
    internal int ProviderCount => providers.Count;

    public void LoadSession(UiMessage message)
    {
        sessionId = message.SessionId;
        allLevels.Clear();
        allLevels.AddRange(message.Levels ?? []);
        ApplyCodexStatus(message);
        ApplyRows(message.Rows);
        HideBar();
        SetBlockedBar(message.BlockedReason);
        BtnAddProvider.IsEnabled = !BlockedBar.IsOpen && !saving;
    }

    private void ApplyRows(List<SettingsRow>? rows)
    {
        providers.Clear();
        foreach (SettingsRow row in rows ?? [])
        {
            if (row.Builtin || string.Equals(row.Provider, "openai", StringComparison.Ordinal))
                continue;
            providers.Add(ProviderDraft.FromRow(row));
        }
        RefreshBadges();
        RefreshProviderListState();
    }

    internal void ApplyCodexStatus(UiMessage message)
    {
        currentProvider = message.CurrentProvider ?? "";
        pendingProvider = message.PendingProvider ?? "";
        pendingReason = message.PendingReason ?? "";
        gatewayOnline = message.GatewayOnline;
        gatewayStatusReason = message.GatewayStatusReason ?? "";
        RefreshBadges();
        UpdateGatewayCard();
    }

    private void UpdateGatewayCard()
    {
        CodexHealthyIcon.Visibility = Visibility.Collapsed;
        CodexStoppedIcon.Visibility = Visibility.Collapsed;
        CodexWarningIcon.Visibility = Visibility.Collapsed;
        bool pending = !string.IsNullOrEmpty(pendingProvider) ||
            (!string.IsNullOrEmpty(pendingReason) && pendingReason.Contains("待"));
        if (pending)
        {
            CodexWarningIcon.Visibility = Visibility.Visible;
            CodexGatewayStatus.Text = "状态待确认";
            CodexStatusHint.Text = string.IsNullOrEmpty(pendingReason) ? "存在待确认的配置切换" : pendingReason;
            CodexGatewayAddress.Text = "127.0.0.1:4200 · 仅限本机访问";
            CodexManageButton.Content = "重启网关";
            CodexManageButton.IsEnabled = false;
            ToolTipService.SetToolTip(CodexManageButton, "存在待确认配置切换，暂不支持操作网关");
            return;
        }
        if (currentProvider == "lite_gateway")
        {
            if (gatewayOnline)
            {
                CodexHealthyIcon.Visibility = Visibility.Visible;
                CodexGatewayStatus.Text = "网关运行中";
                CodexStatusHint.Text = "API接入";
                CodexManageButton.Content = "重启网关";
            }
            else
            {
                CodexStoppedIcon.Visibility = Visibility.Visible;
                CodexGatewayStatus.Text = "网关已停止";
                CodexStatusHint.Text =
                    string.IsNullOrEmpty(gatewayStatusReason) ||
                    gatewayStatusReason is "网关已停止" or "网关离线"
                        ? "API接入"
                        : gatewayStatusReason;
                CodexManageButton.Content = "启动网关";
            }
            CodexGatewayAddress.Text = "127.0.0.1:4200 · 仅限本机访问";
            CodexManageButton.IsEnabled = !codexManageBusy && !codexStatusBusy && !saving;
            ToolTipService.SetToolTip(CodexManageButton, gatewayOnline ? "重启 Codex 本地网关" : "启动 Codex 本地网关");
            return;
        }
        if (currentProvider == "openai" && gatewayOnline)
        {
            CodexWarningIcon.Visibility = Visibility.Visible;
            CodexGatewayStatus.Text = "账号登录，网关仍在运行";
            CodexStatusHint.Text = "残留本地网关";
            CodexGatewayAddress.Text = "127.0.0.1:4200 · 仅限本机访问";
            CodexManageButton.Content = "停止网关";
            CodexManageButton.IsEnabled = !codexManageBusy && !codexStatusBusy && !saving;
            ToolTipService.SetToolTip(CodexManageButton, "停止 Codex 本地网关");
            return;
        }
        CodexHealthyIcon.Visibility = Visibility.Visible;
        CodexGatewayStatus.Text = "ChatGPT账号登录";
        CodexStatusHint.Text = string.IsNullOrEmpty(currentProvider) ? "未配置" : "";
        CodexGatewayAddress.Text = "由 Codex 原生管理";
        CodexManageButton.Content = "启动网关";
        CodexManageButton.IsEnabled = false;
        ToolTipService.SetToolTip(CodexManageButton, "ChatGPT账号登录无需本地网关");
    }

    private void OnCodexMoreOpening(object sender, object e)
    {
        bool pending = !string.IsNullOrEmpty(pendingProvider) ||
            (!string.IsNullOrEmpty(pendingReason) && pendingReason.Contains("待"));
        ModeOfficialItem.IsChecked = !pending && currentProvider == "openai";
        ModeApiItem.IsChecked = !pending && currentProvider == "lite_gateway";
        bool canSwitch = !pending && !modeSwitchBusy && !codexManageBusy && !saving;
        ModeOfficialItem.IsEnabled = canSwitch;
        ModeApiItem.IsEnabled = canSwitch;
    }

    private async void OnSwitchModeOfficial(object sender, RoutedEventArgs e) => await SwitchModeAsync("official");

    private async void OnSwitchModeApi(object sender, RoutedEventArgs e) => await SwitchModeAsync("api");

    private async Task SwitchModeAsync(string modeId)
    {
        if (modeSwitchBusy) return;
        modeSwitchBusy = true;
        try
        {
            UiMessage result = await App.SwitchCodexModeAsync(modeId);
            if (!string.IsNullOrEmpty(result.CurrentProvider) || !string.IsNullOrEmpty(result.PendingProvider))
            {
                ApplyCodexStatus(result);
                CodexStatusUpdated?.Invoke(result);
            }
            if (!result.Ok)
                ShowBar(InfoBarSeverity.Error, "未能切换模式", string.IsNullOrEmpty(result.Message) ? "模式切换失败。" : result.Message);
            else if (!string.IsNullOrEmpty(result.Message))
                ShowBar(InfoBarSeverity.Informational, "操作状态", result.Message);
            if (result.Message == App.OperationTimeoutMessage) _ = RefreshCodexStatusAsync();
        }
        finally { modeSwitchBusy = false; }
    }

    public void OnKey(UiMessage message)
    {
        if (activeDialog is null || message.SessionId != sessionId) return;
        activeDialog.ApplyRevealedKey(message.RequestSeq, message.Key);
    }

    public void OnResult(UiMessage message)
    {
        if (message.SessionId != sessionId) return;
        if (message.Rows is not null)
            ApplyRows(message.Rows);
        if (!string.IsNullOrEmpty(message.CurrentProvider) || !string.IsNullOrEmpty(message.PendingProvider))
        {
            ApplyCodexStatus(message);
            CodexStatusUpdated?.Invoke(message);
        }
    }

    private async void OnRefreshCodexStatus(object sender, RoutedEventArgs e) => await RefreshCodexStatusAsync();
    internal Task TriggerStatusRefreshForTest() => RefreshCodexStatusAsync();
    internal Task TriggerCodexManageForTest() => ManageCodexAsync();
    internal void TriggerOpenLogsForTest() => App.OpenCodexLog();
    internal void TriggerOpenGatewayLogsForTest() => App.OpenCodexGatewayLog();
    internal (int Count, string First) ProvidersForTest() => (providers.Count, providers.Count > 0 ? providers[0].Label : "");
    internal void SetProviderEditingForTest(bool editing) => providerDialogOpen = editing;
    internal Task<UiMessage> TriggerImmediateSaveForTest() => App.SaveCodexSettingsAsync(sessionId, providers.Select(p => p.ToRow()).ToList());

    private async Task RefreshCodexStatusAsync()
    {
        if (codexStatusBusy) return;
        codexStatusBusy = true;
        bool refreshRows = !saving && !providerDialogOpen;
        if (refreshRows) { ProviderList.IsEnabled = false; BtnAddProvider.IsEnabled = false; }
        CodexRefreshButton.IsEnabled = false;
        UpdateGatewayCard();
        try
        {
            UiMessage result = await App.RequestCodexStatusAsync(sessionId, refreshRows);
            if (!result.Ok)
            {
                if (!string.IsNullOrEmpty(result.Message))
                    ShowBar(InfoBarSeverity.Error, "读取失败", result.Message);
                return;
            }
            ApplyCodexStatus(result);
            bool appliedRows = false;
            if (refreshRows && !saving && !providerDialogOpen && result.Rows is not null &&
                result.SessionId == sessionId && !string.IsNullOrEmpty(result.RefreshToken))
            {
                App.AcceptCodexRefresh(sessionId, result.RefreshToken);
                ApplyRows(result.Rows);
                SetBlockedBar(!string.IsNullOrEmpty(result.BlockedReason) ? result.BlockedReason :
                    result.WriteBlocked ? (string.IsNullOrEmpty(result.WriteBlockedReason) ? "写入已暂停。" : result.WriteBlockedReason) : "");
                appliedRows = true;
            }
            CodexStatusUpdated?.Invoke(result);
            if (!App.IsPreview) ShowBar(InfoBarSeverity.Informational, "操作状态", appliedRows ?
                "已刷新 Codex 状态与提供商列表。" : "已刷新 Codex 网关状态；编辑完成后可刷新提供商列表。");
        }
        catch (Exception exception)
        {
            ShowBar(InfoBarSeverity.Error, "读取失败", "读取 Codex 状态失败：" + exception.Message);
        }
        finally
        {
            codexStatusBusy = false;
            if (refreshRows) { ProviderList.IsEnabled = true; BtnAddProvider.IsEnabled = !BlockedBar.IsOpen && !saving && !providerDialogOpen; }
            CodexRefreshButton.IsEnabled = true;
            UpdateGatewayCard();
        }
    }

    private async void OnCodexManage(object sender, RoutedEventArgs e) => await ManageCodexAsync();

    private async Task ManageCodexAsync()
    {
        if (codexManageBusy) return;
        codexManageBusy = true;
        UpdateGatewayCard();
        string action = currentProvider == "openai" && gatewayOnline ? "stop" : gatewayOnline ? "restart" : "start";
        if (action == "stop") ShowBar(InfoBarSeverity.Informational, "操作状态", "正在停止网关…");
        try
        {
            UiMessage result = await App.ManageCodexAsync(action);
            if (!string.IsNullOrEmpty(result.CurrentProvider) || !string.IsNullOrEmpty(result.PendingProvider))
            {
                ApplyCodexStatus(result);
                CodexStatusUpdated?.Invoke(result);
            }
            if (!result.Ok && !string.IsNullOrEmpty(result.Message))
                ShowBar(InfoBarSeverity.Error, "操作未完成", result.Message);
            else if (!App.IsPreview && !string.IsNullOrEmpty(result.Message))
                ShowBar(InfoBarSeverity.Informational, "操作状态", result.Message);
        }
        catch (Exception exception)
        {
            ShowBar(InfoBarSeverity.Error, "操作未完成", exception.Message);
        }
        finally
        {
            codexManageBusy = false;
            UpdateGatewayCard();
        }
    }

    private void OnOpenCodexLogs(object sender, RoutedEventArgs e)
    {
        if (App.IsPreview)
        {
            ShowBar(InfoBarSeverity.Informational, "界面预览", "界面预览不打开外部日志。");
            return;
        }
        App.OpenCodexLog();
    }

    private void OnOpenCodexGatewayLog(object sender, RoutedEventArgs e)
    {
        if (App.IsPreview) { ShowBar(InfoBarSeverity.Informational, "界面预览", "界面预览不打开外部日志。"); return; }
        App.OpenCodexGatewayLog();
    }

    private async void OnAddProvider(object sender, RoutedEventArgs e) => await OpenProviderDialogAsync(null);

    private async void OnEditProviderCard(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: ProviderDraft draft })
            await OpenProviderDialogAsync(draft);
    }

    private async void OnProviderDoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (ProviderList.SelectedItem is ProviderDraft draft)
            await OpenProviderDialogAsync(draft);
    }

    private async Task OpenProviderDialogAsync(ProviderDraft? existing)
    {
        if (providerDialogOpen || saving || codexStatusBusy || BlockedBar.IsOpen) return;
        providerDialogOpen = true;
        BtnAddProvider.IsEnabled = false;
        var dialog = new ProviderEditorDialog(providers.Select(p => p.ProviderId), existing, allLevels)
        {
            XamlRoot = RootGrid.XamlRoot,
            RequestedTheme = App.CurrentElementTheme
        };
        activeDialog = dialog;
        dialog.RevealRequested = (rid, seq) =>
        {
            send(new UiMessage
            {
                Type = "settingsReveal",
                SessionId = sessionId,
                RowId = rid,
                RequestSeq = seq
            });
        };
        dialog.SaveRequested = async draft =>
        {
            List<SettingsRow> candidate = providers.Select(p => p.ToRow()).ToList();
            if (existing is null)
            {
                candidate.Add(draft.ToRow());
            }
            else
            {
                int idx = providers.IndexOf(existing);
                if (idx >= 0) candidate[idx] = draft.ToRow();
                else candidate.Add(draft.ToRow());
            }
            saving = true;
            UpdateGatewayCard();
            try
            {
                UiMessage reply = await App.SaveCodexSettingsAsync(sessionId, candidate);
                if (reply.Ok)
                {
                    if (reply.Rows is not null) ApplyRows(reply.Rows);
                    else ApplyRows(candidate);
                    if (!string.IsNullOrEmpty(reply.CurrentProvider) || !string.IsNullOrEmpty(reply.PendingProvider))
                    {
                        ApplyCodexStatus(reply);
                        CodexStatusUpdated?.Invoke(reply);
                    }
                    ShowBar(InfoBarSeverity.Success, "已保存", string.IsNullOrEmpty(reply.Message) ? "配置已保存。" : reply.Message);
                }
                return reply;
            }
            finally
            {
                saving = false;
                UpdateGatewayCard();
            }
        };
        try
        {
            ContentDialogResult outcome = await dialog.ShowAsync();
            if (App.IsPreview && outcome == ContentDialogResult.Primary && dialog.Result is { } saved)
            {
                if (existing is null)
                    providers.Add(saved);
                else
                {
                    int idx = providers.IndexOf(existing);
                    if (idx >= 0) providers[idx] = saved;
                }
                RefreshBadges();
                RefreshProviderListState();
                ShowBar(InfoBarSeverity.Informational, "界面预览", "示例提供商已在内存中更新（未写入磁盘）。");
            }
        }
        finally
        {
            dialog.ClearSensitiveInput();
            activeDialog = null;
            providerDialogOpen = false;
            BtnAddProvider.IsEnabled = !BlockedBar.IsOpen && !saving && !codexStatusBusy;
        }
    }

    private void OnProviderMenuOpening(object sender, object args)
    {
        if (sender is not MenuFlyout menu) return;
        var up = menu.Items[0] as MenuFlyoutItem;
        var down = menu.Items[1] as MenuFlyoutItem;
        var draft = up?.Tag as ProviderDraft;
        int index = draft is null ? -1 : providers.IndexOf(draft);
        if (up is not null) up.IsEnabled = !saving && !codexStatusBusy && index > 0;
        if (down is not null) down.IsEnabled = !saving && !codexStatusBusy && index >= 0 && index < providers.Count - 1;
        var test = menu.Items.OfType<MenuFlyoutItem>().FirstOrDefault(item => item.Text == "测试连接");
        if (test is not null) test.IsEnabled = !saving && !providerDialogOpen && !codexStatusBusy;
    }

    private async void OnProviderMoveUp(object sender, RoutedEventArgs e)
    {
        if (sender is MenuFlyoutItem { Tag: ProviderDraft draft })
            await MoveProviderImmediateAsync(draft, -1);
    }

    private async void OnProviderMoveDown(object sender, RoutedEventArgs e)
    {
        if (sender is MenuFlyoutItem { Tag: ProviderDraft draft })
            await MoveProviderImmediateAsync(draft, 1);
    }

    private static StackPanel BuildProviderTestContent(ProviderDraft draft, out ComboBox? modelPicker)
    {
        var content = new StackPanel { Spacing = 10 };
        content.Children.Add(new TextBlock { Text = "测试将发送一条极短真实推理请求，可能产生接口费用。", TextWrapping = TextWrapping.Wrap });
        content.Children.Add(new TextBlock { Text = "提供商：" + draft.Label, TextWrapping = TextWrapping.Wrap });
        modelPicker = null;
        if (draft.Models.Count > 1)
        {
            content.Children.Add(new TextBlock { Text = "选择测试模型：" });
            modelPicker = new ComboBox { HorizontalAlignment = HorizontalAlignment.Stretch };
            foreach (var model in draft.Models) modelPicker.Items.Add(model.Slug);
            modelPicker.SelectedIndex = 0;
            content.Children.Add(modelPicker);
        }
        else content.Children.Add(new TextBlock { Text = "模型：" + draft.Models[0].Slug, TextWrapping = TextWrapping.Wrap });
        return content;
    }

    private async void OnProviderTest(object sender, RoutedEventArgs e)
    {
        if (sender is not MenuFlyoutItem { Tag: ProviderDraft draft } || saving || providerDialogOpen || codexStatusBusy) return;
        if (!draft.HasKey || draft.Models.Count == 0 || draft.IsNew) {
            ShowBar(InfoBarSeverity.Warning, "无法测试", "请先保存该提供商的 API Key 并至少配置一个模型后再测试连接。"); return;
        }
        var content = BuildProviderTestContent(draft, out ComboBox? modelPicker);
        var confirm = new ContentDialog { XamlRoot = RootGrid.XamlRoot, Title = "测试连接",
            Content = content,
            PrimaryButtonText = "开始测试", CloseButtonText = "取消", DefaultButton = ContentDialogButton.Close };
        if (await confirm.ShowAsync() != ContentDialogResult.Primary) return;
        saving = true;
        try {
            UiMessage result = await App.TestCodexProviderAsync(draft.ProviderId, modelPicker?.SelectedItem as string ?? draft.Models[0].Slug);
            ShowBar(result.Ok ? InfoBarSeverity.Success : InfoBarSeverity.Error, "连接测试", result.Message);
            var dialog = new ContentDialog { XamlRoot = RootGrid.XamlRoot, Title = "连接测试", Content = result.Message, CloseButtonText = "关闭" };
            await dialog.ShowAsync();
        } catch (Exception ex) { ShowBar(InfoBarSeverity.Error, "连接测试", ex.Message); }
        finally { saving = false; }
    }

    private async Task MoveProviderImmediateAsync(ProviderDraft draft, int delta)
    {
        if (saving || codexStatusBusy || BlockedBar.IsOpen) return;
        int index = providers.IndexOf(draft);
        int target = index + delta;
        if (index < 0 || target < 0 || target >= providers.Count) return;
        List<SettingsRow> previous = providers.Select(p => p.ToRow()).ToList();
        providers.Move(index, target);
        if (App.IsPreview)
        {
            ProviderList.SelectedItem = draft;
            return;
        }
        saving = true;
        UpdateGatewayCard();
        try
        {
            UiMessage reply = await App.SaveCodexSettingsAsync(sessionId, providers.Select(p => p.ToRow()).ToList());
            if (!reply.Ok)
            {
                ApplyRows(previous);
                ShowBar(InfoBarSeverity.Error, "未能保存", string.IsNullOrEmpty(reply.Message) ? "调整顺序失败。" : reply.Message);
            }
            else
            {
                if (reply.Rows is not null) ApplyRows(reply.Rows);
                ShowBar(InfoBarSeverity.Success, "已保存", string.IsNullOrEmpty(reply.Message) ? "顺序已保存。" : reply.Message);
            }
        }
        finally
        {
            saving = false;
            UpdateGatewayCard();
        }
    }

    private async void OnProviderDelete(object sender, RoutedEventArgs e)
    {
        if (sender is not MenuFlyoutItem { Tag: ProviderDraft draft } || saving || codexStatusBusy || BlockedBar.IsOpen) return;
        var confirm = new ContentDialog
        {
            XamlRoot = RootGrid.XamlRoot,
            RequestedTheme = App.CurrentElementTheme,
            Style = Application.Current.Resources.TryGetValue("DefaultContentDialogStyle", out object? style) ? style as Style : null,
            Title = "删除提供商",
            Content = $"确定删除「{draft.Label}」？将同时移除它的配置段和模型条目。",
            PrimaryButtonText = "删除",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close
        };
        if (await confirm.ShowAsync() != ContentDialogResult.Primary) return;
        if (!providers.Contains(draft)) return;
        List<SettingsRow> previous = providers.Select(p => p.ToRow()).ToList();
        providers.Remove(draft);
        RefreshProviderListState();
        if (App.IsPreview)
        {
            ShowBar(InfoBarSeverity.Informational, "界面预览", "已移除示例提供商（未写入磁盘）。");
            return;
        }
        saving = true;
        UpdateGatewayCard();
        try
        {
            UiMessage reply = await App.SaveCodexSettingsAsync(sessionId, providers.Select(p => p.ToRow()).ToList());
            if (!reply.Ok)
            {
                ApplyRows(previous);
                ShowBar(InfoBarSeverity.Error, "未能删除", string.IsNullOrEmpty(reply.Message) ? "删除提供商失败。" : reply.Message);
            }
            else
            {
                if (reply.Rows is not null) ApplyRows(reply.Rows);
                ShowBar(InfoBarSeverity.Success, "已保存", string.IsNullOrEmpty(reply.Message) ? "提供商已删除。" : reply.Message);
            }
        }
        finally
        {
            saving = false;
            UpdateGatewayCard();
        }
    }

    private void RefreshProviderListState()
    {
        bool empty = providers.Count == 0;
        ProviderCountText.Text = providers.Count + " 个提供商";
        EmptyState.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
        ProviderList.Visibility = empty ? Visibility.Collapsed : Visibility.Visible;
    }

    private void RefreshBadges()
    {
        foreach (ProviderDraft draft in providers)
        {
            if (!string.IsNullOrEmpty(pendingProvider) && draft.ProviderId == pendingProvider)
                draft.Badge = "待确认";
            else
                draft.Badge = draft.ProviderId == currentProvider ? "使用中" : "";
            draft.Raise(nameof(ProviderDraft.Badge));
            draft.Raise(nameof(ProviderDraft.BadgeVisibility));
        }
    }

    private void OnBarClosed(InfoBar sender, InfoBarClosedEventArgs args) => Bar.Visibility = Visibility.Collapsed;

    private void ShowBar(InfoBarSeverity severity, string title, string message)
    {
        Bar.Severity = severity;
        Bar.Title = title;
        Bar.Message = message;
        Bar.Visibility = Visibility.Visible;
        Bar.IsOpen = true;
    }

    private void HideBar()
    {
        Bar.IsOpen = false;
        Bar.Visibility = Visibility.Collapsed;
    }

    private void SetBlockedBar(string? reason)
    {
        bool open = !string.IsNullOrEmpty(reason);
        BlockedBar.Message = reason ?? "";
        BlockedBar.Visibility = open ? Visibility.Visible : Visibility.Collapsed;
        BlockedBar.IsOpen = open;
    }

    internal void VerifyEmptyListState()
    {
        ClaudeSettingsView.Require(ProviderCount == 0 && EmptyState.Visibility == Visibility.Visible &&
            ProviderList.Visibility == Visibility.Collapsed, "Codex empty state visible");
    }

    internal void VerifyStatusCardAndProviderDialog()
    {
        ClaudeSettingsView.Require(CodexGatewayActions.Children.Count == 4,
            "Codex top card has 4 action controls including more menu");
        ClaudeSettingsView.Require(CodexGatewayLogMenuItem?.Text == "查看网关输出日志", "Codex gateway log menu exists");
        var previewRows = App.CreateCodexPreviewRows();
        ClaudeSettingsView.Require(previewRows.Count == 3 && previewRows[0].Models.Count == 2 &&
            previewRows.Skip(1).All(r => r.Models.Count == 1) &&
            previewRows.All(r => Uri.TryCreate(r.BaseUrl, UriKind.Absolute, out var u) && u.Host.EndsWith(".example.test", StringComparison.Ordinal)),
            "three reserved-domain Codex preview providers");
        ClaudeSettingsView.Require(ProviderList.ItemTemplate.LoadContent() is DependencyObject providerTemplate && ClaudeSettingsView.TemplateHasTestConnection(providerTemplate),
            "Codex provider menu includes connection test");

        var create = new ProviderEditorDialog((string[])["existing"]);
        create.VerifyDefaultsAndValidation();

        var existingDraft = new ProviderDraft
        {
            RowId = "p1",
            Label = "Existing",
            ProviderId = "existing",
            BaseUrl = "https://api.example.com/v1",
            WireApi = "responses",
            Preset = "m1",
            HasKey = true
        };
        existingDraft.Models.Add(new ModelDraft { Slug = "m1", Display = "M1", Levels = ["low", "high"], Default = "high" });
        var singleTestContent = BuildProviderTestContent(existingDraft, out var singlePicker);
        ClaudeSettingsView.Require(singlePicker is null && singleTestContent.Children.OfType<TextBlock>().Any(t => t.Text == "模型：m1"), "single model confirmation names model");
        existingDraft.Models.Add(new ModelDraft { Slug = "m2", Display = "M2", Levels = ["low"], Default = "low" });
        var multiTestContent = BuildProviderTestContent(existingDraft, out var multiPicker);
        ClaudeSettingsView.Require(multiPicker is not null && multiPicker.Items.Count == 2 && (string)multiPicker.SelectedItem == "m1" &&
            multiTestContent.Children.OfType<TextBlock>().Any(t => t.Text == "提供商：Existing"), "multi model confirmation defaults to first model");
        multiPicker!.SelectedIndex = 1;
        ClaudeSettingsView.Require((string)multiPicker.SelectedItem == "m2", "multi model confirmation selects requested model");
        existingDraft.Models.RemoveAt(1);
        var edit = new ProviderEditorDialog((string[])["existing"], existingDraft);
        ClaudeSettingsView.Require(edit.Title as string == "编辑提供商", "edit dialog title");
        ClaudeSettingsView.Require(!edit.CanRevealStoredKeyForTest, "reveal disabled before callback attached");
        edit.RevealRequested = (_, _) => { };
        ClaudeSettingsView.Require(edit.CanRevealStoredKeyForTest, "reveal enabled after callback attached");
        edit.ClearSensitiveInput();

        ApplyCodexStatus(new UiMessage { Ok = true, CurrentProvider = "openai", GatewayOnline = false });
        ClaudeSettingsView.Require((CodexGatewayStatus.Text ?? "") == "ChatGPT账号登录" &&
            !(CodexGatewayStatus.Text ?? "").Contains("模式"),
            "Codex status card shows concise ChatGPT login label");
        ClaudeSettingsView.Require(!CodexManageButton.IsEnabled && Equals(CodexManageButton.Content, "启动网关"),
            "Codex manage button disabled in ChatGPT login mode");
        ApplyCodexStatus(new UiMessage { Ok = true, CurrentProvider = "openai", GatewayOnline = true });
        ClaudeSettingsView.Require(CodexWarningIcon.Visibility == Visibility.Visible && CodexGatewayStatus.Text == "账号登录，网关仍在运行" &&
            CodexManageButton.IsEnabled && Equals(CodexManageButton.Content, "停止网关"), "Codex exposes residual stop");
        ApplyCodexStatus(new UiMessage { Ok = true, CurrentProvider = "lite_gateway", GatewayOnline = true });
        ClaudeSettingsView.Require((CodexGatewayStatus.Text ?? "") == "网关运行中" &&
            (CodexStatusHint.Text ?? "") == "API接入" &&
            !(CodexStatusHint.Text ?? "").Contains("模式") &&
            CodexManageButton.IsEnabled && Equals(CodexManageButton.Content, "重启网关"),
            "Codex status card shows online gateway");
        ApplyCodexStatus(new UiMessage { Ok = true, CurrentProvider = "lite_gateway", GatewayOnline = false, GatewayStatusReason = "" });
        ClaudeSettingsView.Require((CodexGatewayStatus.Text ?? "") == "网关已停止" &&
            (CodexStatusHint.Text ?? "") == "API接入" &&
            CodexManageButton.IsEnabled && Equals(CodexManageButton.Content, "启动网关"),
            "Codex status card shows stopped gateway with API hint");
        ApplyCodexStatus(new UiMessage { Ok = true, CurrentProvider = "lite_gateway", GatewayOnline = false, GatewayStatusReason = "网关已停止" });
        ClaudeSettingsView.Require((CodexGatewayStatus.Text ?? "") == "网关已停止" &&
            (CodexStatusHint.Text ?? "") == "API接入",
            "Codex status card deduplicates stopped reason into API hint");
        ApplyCodexStatus(new UiMessage { Ok = true, CurrentProvider = "lite_gateway", GatewayOnline = false, GatewayStatusReason = "网关路由待恢复" });
        ClaudeSettingsView.Require((CodexGatewayStatus.Text ?? "") == "网关已停止" &&
            (CodexStatusHint.Text ?? "") == "网关路由待恢复",
            "Codex status card preserves specific route recovery reason");
        ApplyCodexStatus(new UiMessage { Ok = true, PendingProvider = "lite_gateway", PendingReason = "待确认" });
        ClaudeSettingsView.Require((CodexGatewayStatus.Text ?? "") == "状态待确认" &&
            !CodexManageButton.IsEnabled,
            "Codex status card shows pending state");
        ClaudeSettingsView.Require(Bar.Visibility == Visibility.Collapsed && BlockedBar.Visibility == Visibility.Collapsed,
            "Codex hidden InfoBars collapse");
    }
}
