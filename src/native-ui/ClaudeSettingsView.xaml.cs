using System.Collections.ObjectModel;
using System.Runtime.InteropServices;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Windows.Graphics;

namespace ModelProviderSwitch.NativeUi;

public sealed partial class ClaudeSettingsView : UserControl
{
    private bool editorOpen;
    public ObservableCollection<PreviewModel> Models { get; } =
        new(App.IsPreview ? PreviewFixtures.CreateModels() : Array.Empty<PreviewModel>());

    public ClaudeSettingsView()
    {
        InitializeComponent();
        ModelList.ItemsSource = Models;
        Models.CollectionChanged += (_, _) => ModelCount.Text = $"{Models.Count} 个{(App.IsPreview ? "示例" : "")}模型";
        if (App.IsPreview) ModelCount.Text = $"{Models.Count} 个示例模型";
        if (!App.IsPreview)
            InitializeLiveSettings();
    }

    private bool liveStarted;
    private async void OnLoaded(object sender, RoutedEventArgs e)
    {
        if (!App.IsPreview && !liveStarted)
        {
            liveStarted = true;
            await StartLiveSettingsAsync();
        }
    }

    internal static void Require(bool condition, string description)
    {
        if (!condition)
            throw new InvalidOperationException(description);
    }

    internal static bool TemplateHasTestConnection(DependencyObject node)
    {
        if (node is Button button && button.Flyout is MenuFlyout flyout &&
            flyout.Items.OfType<MenuFlyoutItem>().Any(item => item.Text == "测试连接")) return true;
        int count = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChildrenCount(node);
        for (int i = 0; i < count; i++)
            if (TemplateHasTestConnection(Microsoft.UI.Xaml.Media.VisualTreeHelper.GetChild(node, i))) return true;
        return false;
    }

    internal void VerifySelfTest()
    {
        Require(Models.Count == 3 && ModelList.Items.Count == 3, "three fixture models");
        Require(Models.All(m => Uri.TryCreate(m.ApiBase, UriKind.Absolute, out var u) && u.Host.EndsWith(".example.test", StringComparison.Ordinal)), "fixture models use reserved domains");
        var create = new ModelEditorDialog(null);
        create.VerifyDefaults(null);
        var edit = new ModelEditorDialog(Models[0]);
        edit.VerifyDefaults(Models[0]);
        var credentials = new MasterKeyDialog();
        credentials.VerifyDefaults();
        var initCredentials = new MasterKeyDialog(initializeMode: true);
        initCredentials.VerifyDefaults();
        SettingsClient.VerifyDeserialization();
        Require(create.Style is not null && credentials.Style is not null && initCredentials.Style is not null && Dialog("test", "test").Style is not null,
            "default dialog styles");
        Require(Feedback.Visibility == Visibility.Collapsed, "Claude hidden InfoBar collapses");
        Require(GatewayActions.Children.Count == 4, "Claude top card has 4 action controls including more menu");
        Require(ClaudeModeOfficialItem is not null && ClaudeModeApiItem is not null, "Claude mode menu items loaded");
        Require(SyncDesktopMenuItem?.Text == "同步到 Claude 桌面应用" && DesktopSyncBar is not null, "Claude desktop sync controls loaded");
        Require(ModelList.ItemTemplate.LoadContent() is DependencyObject modelTemplate && TemplateHasTestConnection(modelTemplate), "Claude model menu includes connection test");
        using (var syncData = System.Text.Json.JsonDocument.Parse("{\"status\":\"out_of_sync\",\"summary\":\"fixture\",\"models_added\":[\"new\"],\"models_removed\":[]}"))
            ApplyDesktopSyncState(syncData.RootElement);
        Require(DesktopSyncBar!.IsOpen && desktopSyncPreview.Contains("new"), "Claude desktop sync bar shows differences");
        using (var syncData = System.Text.Json.JsonDocument.Parse("{\"status\":\"in_sync\"}"))
            ApplyDesktopSyncState(syncData.RootElement);
        Require(!DesktopSyncBar.IsOpen, "Claude desktop sync bar closes when synchronized");
        liveLoaded = true;
        ApplyHealthResult(new UiMessage { Ok = true, ClaudeMode = "api", ClaudeSummary = "网关运行中", ClaudeRunning = true, ClaudeCanControl = true });
        Require(GatewayStatus.Text == "网关运行中" && StatusHint.Text == "API接入" && RestartButton.IsEnabled, "Claude API online card");
        Require(RefreshButton.IsEnabled && LogsButton.IsEnabled && AddModelButton.IsEnabled && ModelList.IsEnabled,
            "Claude preview controls can be enabled with fixture models");
        ApplyHealthResult(new UiMessage { Ok = true, ClaudeMode = "api", ClaudeSummary = "网关已停止", ClaudeCanControl = true });
        Require(GatewayStatus.Text == "网关已停止" && RestartButton.IsEnabled, "Claude API stopped card");
        ApplyHealthResult(new UiMessage { Ok = true, ClaudeMode = "official", ClaudeSummary = "Claude账号登录" });
        OnClaudeMoreOpening(this, EventArgs.Empty);
        Require(GatewayStatus.Text == "Claude账号登录" && !RestartButton.IsEnabled && ClaudeModeOfficialItem?.IsChecked == true, "Claude official mode card and menu");
        ApplyHealthResult(new UiMessage { Ok = true, ClaudeMode = "official", ClaudeSummary = "账号登录，网关仍在运行", ClaudeRunning = true, ClaudeCanControl = true });
        Require(WarningIcon.Visibility == Visibility.Visible && GatewayStatus.Text == "账号登录，网关仍在运行" &&
            Equals(RestartButton.Content, "停止网关") && RestartButton.IsEnabled, "Claude account mode exposes residual gateway stop");
        ApplyHealthResult(new UiMessage { Ok = true, ClaudeMode = "unmanaged", ClaudeSummary = "外部推理配置", ClaudeModeReason = "受保护" });
        OnClaudeMoreOpening(this, EventArgs.Empty);
        Require(WarningIcon.Visibility == Visibility.Visible && !RestartButton.IsEnabled && ClaudeModeApiItem?.IsEnabled == false, "Claude unmanaged card and disabled menu");
        Require(RootLayout.ActualWidth > 0 && RootLayout.ActualHeight > 0, "Claude layout loaded");
    }

    private void OnFeedbackClosed(InfoBar sender, InfoBarClosedEventArgs args)
    {
        Feedback.Visibility = Visibility.Collapsed;
    }

    private void Notify(string message, InfoBarSeverity severity = InfoBarSeverity.Informational)
    {
        Feedback.Title = App.IsPreview ? "界面预览" : severity == InfoBarSeverity.Error ? "操作未完成" : "操作状态";
        Feedback.Severity = severity;
        Feedback.Message = message;
        Feedback.Visibility = Visibility.Visible;
        Feedback.IsOpen = true;
    }

    private ContentDialog Dialog(string title, object content, string close = "关闭") => new()
    {
        XamlRoot = RootLayout.XamlRoot,
        RequestedTheme = App.CurrentElementTheme,
        Style = Application.Current.Resources.TryGetValue("DefaultContentDialogStyle", out object? style)
            ? style as Style
            : null,
        Title = title,
        Content = content,
        CloseButtonText = close
    };

    private async void OnRefresh(object sender, RoutedEventArgs e)
    {
        if (!App.IsPreview) { await RefreshLiveAsync(); return; }
        Notify("已刷新示例状态，未访问真实网关。");
    }

    private async void OnLogs(object sender, RoutedEventArgs e)
    {
        if (!App.IsPreview) { await OpenLiveLogAsync(); return; }
        var sample = new TextBox
        {
            Text = "这里是日志窗口的展示预览。\n\n[示例] 网关状态：运行中\n[示例] 已加载 3 个模型\n\n未读取项目日志文件。",
            IsReadOnly = true,
            AcceptsReturn = true,
            TextWrapping = TextWrapping.Wrap,
            MinWidth = 420,
            MinHeight = 180
        };
        await Dialog("日志预览", sample).ShowAsync();
    }

    private async void OnRestart(object sender, RoutedEventArgs e)
    {
        if (!App.IsPreview) { await RestartLiveAsync(); return; }
        var dialog = Dialog("重启网关 · 预览", "此处演示重启确认窗口。当前程序不会执行任何网关命令。", "取消");
        dialog.PrimaryButtonText = "确认（预览）";
        if (await dialog.ShowAsync() == ContentDialogResult.Primary)
            Notify("已演示重启确认，真实网关未重启。");
    }

    private async void OnAddModel(object sender, RoutedEventArgs e) => await EditModel(null);

    private async void OnEditModel(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: PreviewModel model })
            await EditModel(model);
    }

    private async void OnModelDoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (ModelList.SelectedItem is PreviewModel model)
            await EditModel(model);
    }

    private async Task EditModel(PreviewModel? model)
    {
        if (editorOpen || (!App.IsPreview && (!liveLoaded || !liveInitialized || liveBusy)))
            return;
        editorOpen = true;
        var dialog = new ModelEditorDialog(model) { XamlRoot = RootLayout.XamlRoot, RequestedTheme = App.CurrentElementTheme };
        if (!App.IsPreview)
            dialog.SaveRequested = SaveLiveModelAsync;
        try
        {
            var outcome = await dialog.ShowAsync();
            if (!App.IsPreview)
            {
                if (outcome == ContentDialogResult.Primary && dialog.LiveSaved)
                {
                    string? suffix = dialog.AliasRenamed ? "请在 Claude Code 中将原模型名改为新别名。" : null;
                    if (lastSaveReply is not null)
                        ApplyMutationOutcome(lastSaveReply, "模型配置已保存", suffix);
                    else
                        Notify("模型配置已保存。" + (suffix ?? ""));
                    lastSaveReply = null;
                }
                return;
            }
            if (outcome == ContentDialogResult.Primary && dialog.PreviewResult is { } result)
            {
                if (model is null)
                    Models.Add(result);
                else
                    Models[Models.IndexOf(model)] = result;
                Notify("示例模型已在内存中更新，关闭预览后即丢失；未保存真实配置或密钥。");
            }
        }
        finally
        {
            dialog.ClearSensitiveInput();
            editorOpen = false;
        }
    }

    private void OnModelMenuOpening(object sender, object args)
    {
        var menu = (MenuFlyout)sender;
        var up = (MenuFlyoutItem)menu.Items[0];
        var down = (MenuFlyoutItem)menu.Items[1];
        int index = up.Tag is PreviewModel model ? Models.IndexOf(model) : -1;
        up.IsEnabled = index > 0;
        down.IsEnabled = index >= 0 && index < Models.Count - 1;
    }

    private async void OnMoveUp(object sender, RoutedEventArgs e)
    {
        if (sender is MenuFlyoutItem { Tag: PreviewModel model })
            await MoveModelAsync(model, -1);
    }

    private async void OnMoveDown(object sender, RoutedEventArgs e)
    {
        if (sender is MenuFlyoutItem { Tag: PreviewModel model })
            await MoveModelAsync(model, 1);
    }

    private async Task MoveModelAsync(PreviewModel model, int offset)
    {
        int index = Models.IndexOf(model);
        int target = index + offset;
        if (index < 0 || target < 0 || target >= Models.Count || liveBusy)
            return;
        if (!App.IsPreview)
        {
            if (liveClient is null || !liveLoaded)
                return;
            SetLiveBusy(true, committing: true);
            try
            {
                var reply = await liveClient.CallAsync("move_model", new
                {
                    alias = model.Alias,
                    direction = offset < 0 ? "up" : "down",
                    expected = Models.Select(row => row.Alias).ToArray()
                }, mutation: true);
                if (!reply.Ok)
                    throw new InvalidOperationException(reply.Message);
                await LoadLiveModelsAsync();
                ApplyMutationOutcome(reply, "模型顺序已保存");
                return;
            }
            catch (Exception exception)
            {
                await LoadLiveModelsAsync();
                Notify("无法调整模型顺序：" + exception.Message, InfoBarSeverity.Error);
                return;
            }
            finally { SetLiveBusy(false); }
        }
        Models.Move(index, target);
        ModelList.SelectedItem = model;
        ModelList.ScrollIntoView(model);
    }

    private async void OnProviderTest(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: PreviewModel model })
        {
            if (!App.IsPreview) {
                var confirm = Dialog("测试连接", "测试将向目标提供商发送一条极短真实推理请求，可能产生极少量接口费用，是否继续？", "取消");
                confirm.PrimaryButtonText = "开始测试";
                if (await confirm.ShowAsync() == ContentDialogResult.Primary) await TestLiveProviderAsync(model);
                return;
            }
            await Dialog("提供商测试 · 预览",
                $"{model.Provider} 的连接测试结果将在此处显示。\n\n当前仅验证界面，不发起 API 请求，不消耗模型额度。").ShowAsync();
        }
    }

    private async void OnDeleteModel(object sender, RoutedEventArgs e)
    {
        if (sender is not FrameworkElement { Tag: PreviewModel model })
            return;
        if (!App.IsPreview) { await DeleteLiveModelAsync(model); return; }
        var dialog = Dialog("删除示例模型", $"确定从本次预览中移除 {model.Alias}？\n\n仅改变内存中的示例列表，真实配置不受影响。", "取消");
        dialog.PrimaryButtonText = "移除示例";
        if (await dialog.ShowAsync() == ContentDialogResult.Primary)
        {
            Models.Remove(model);
            Notify("已移除一个内存中的示例项，真实模型和密钥未改动。");
        }
    }

    private async void OnMasterKey(object sender, RoutedEventArgs e)
    {
        if (!App.IsPreview) { await ChangeLiveMasterAsync(); return; }
        var dialog = new MasterKeyDialog { XamlRoot = RootLayout.XamlRoot, RequestedTheme = App.CurrentElementTheme };
        if (await dialog.ShowAsync() == ContentDialogResult.Primary)
            Notify("已演示口令表单，输入已清空，真实主口令未修改。");
        dialog.ClearSensitiveInput();
    }
}
