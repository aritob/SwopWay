using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using System.Runtime.InteropServices;
using Windows.Graphics;
using Windows.UI;

namespace ModelProviderSwitch.NativeUi;

public sealed partial class MainWindow : Window
{
    private readonly HomeView home;
    private readonly ClaudeSettingsView claude;
    private readonly CodexSettingsView codex;
    private readonly Action<UiMessage> send;
    private bool forceClose;
    private bool closePrompt;
    private int titleBarDarkValue = -1;

    public MainWindow(Action<UiMessage> send)
    {
        this.send = send;
        InitializeComponent();
        home = new HomeView(NavigateToTab);
        claude = new ClaudeSettingsView();
        codex = new CodexSettingsView(send) { Visibility = Visibility.Collapsed };
        Pages.Children.Add(home);
        Pages.Children.Add(claude);
        Pages.Children.Add(codex);
        home.ClaudeStatusChanged += result => claude.ApplyExternalStatus(result);
        home.CodexStatusChanged += result => codex.ApplyCodexStatus(result);
        claude.StatusUpdated = result => home.ApplyClaudeStatus(result);
        codex.CodexStatusUpdated = result => home.ApplyCodexState(result);
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(AppTitleBar);
        RootGrid.ActualThemeChanged += (_, _) => UpdateTitleBarTheme();
        RootGrid.Loaded += (_, _) => UpdateTitleBarTheme();
        Navigation.SelectionChanged += (_, _) => SelectPage();
        Navigation.SelectedItem = HomeTab;
        AppWindow.Closing += (sender, args) =>
        {
            if (forceClose) return;
            args.Cancel = true;
            _ = RequestCloseAsync();
        };
        Closed += (_, _) => { claude.OnWindowClosed(); codex.OnWindowClosed(); };
        try
        {
            var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
            nint hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
            double scale = Math.Max(1.0, GetDpiForWindow(hwnd) / 96.0);
            bool compact = Environment.GetCommandLineArgs().Contains("--preview-size=compact");
            int margin = (int)(32 * scale);
            int width = Math.Min((int)((compact ? 940 : 1160) * scale), Math.Max(320, area.Width - margin));
            int height = Math.Min((int)((compact ? 680 : 780) * scale), Math.Max(320, area.Height - margin));
            if (AppWindow.Presenter is OverlappedPresenter presenter)
            {
                presenter.PreferredMinimumWidth = Math.Min((int)(900 * scale), width);
                presenter.PreferredMinimumHeight = Math.Min((int)(560 * scale), height);
            }
            AppWindow.Resize(new SizeInt32(width, height));
            AppWindow.Move(new PointInt32(area.X + (area.Width - width) / 2, area.Y + (area.Height - height) / 2));
            string icon = Path.Combine(AppContext.BaseDirectory, "Assets", "app.ico");
            if (File.Exists(icon)) AppWindow.SetIcon(icon);
            AppWindow.Changed += (_, _) => UpdateTitleBarInset();
        }
        catch { }
        UpdateTitleBarTheme();
    }

    [DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(nint hwnd);
    [DllImport("dwmapi.dll", SetLastError = true)]
    private static extern int DwmSetWindowAttribute(nint hwnd, int attribute, ref int value, int size);
    [DllImport("dwmapi.dll", SetLastError = true)]
    private static extern int DwmGetWindowAttribute(nint hwnd, int attribute, out int value, int size);

    private void NavigateToTab(string tab)
    {
        if (tab == "claude") Navigation.SelectedItem = ClaudeTab;
        else if (tab == "codex") Navigation.SelectedItem = CodexTab;
        else Navigation.SelectedItem = HomeTab;
    }

    private void SelectPage()
    {
        bool showHome = ReferenceEquals(Navigation.SelectedItem, HomeTab);
        bool showClaude = ReferenceEquals(Navigation.SelectedItem, ClaudeTab);
        bool showCodex = ReferenceEquals(Navigation.SelectedItem, CodexTab);
        if (!showCodex) codex.OnNavigatedAway();
        home.Visibility = showHome ? Visibility.Visible : Visibility.Collapsed;
        claude.Visibility = showClaude ? Visibility.Visible : Visibility.Collapsed;
        codex.Visibility = showCodex ? Visibility.Visible : Visibility.Collapsed;
    }

    public void ApplyTheme(string theme)
    {
        ElementTheme target = theme == "dark" ? ElementTheme.Dark
            : theme == "light" ? ElementTheme.Light
            : ElementTheme.Default;
        RootGrid.RequestedTheme = target;
        UpdateTitleBarTheme();
    }

    private void UpdateTitleBarTheme()
    {
        try
        {
            bool dark = RootGrid.ActualTheme == ElementTheme.Dark;
            nint hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
            int value = dark ? 1 : 0;
            try
            {
                if (DwmSetWindowAttribute(hwnd, 20, ref value, sizeof(int)) == 0)
                    titleBarDarkValue = value;
            }
            catch { }
            if (AppWindowTitleBar.IsCustomizationSupported())
            {
                AppWindowTitleBar bar = AppWindow.TitleBar;
                bar.ButtonBackgroundColor = Colors.Transparent;
                bar.ButtonInactiveBackgroundColor = Colors.Transparent;
                if (dark)
                {
                    bar.ButtonForegroundColor = Color.FromArgb(255, 255, 255, 255);
                    bar.ButtonInactiveForegroundColor = Color.FromArgb(138, 255, 255, 255);
                    bar.ButtonHoverForegroundColor = Colors.White;
                    bar.ButtonHoverBackgroundColor = Color.FromArgb(21, 255, 255, 255);
                    bar.ButtonPressedForegroundColor = Colors.White;
                    bar.ButtonPressedBackgroundColor = Color.FromArgb(15, 255, 255, 255);
                }
                else
                {
                    bar.ButtonForegroundColor = Color.FromArgb(255, 26, 26, 26);
                    bar.ButtonInactiveForegroundColor = Color.FromArgb(138, 26, 26, 26);
                    bar.ButtonHoverForegroundColor = Colors.Black;
                    bar.ButtonHoverBackgroundColor = Color.FromArgb(21, 0, 0, 0);
                    bar.ButtonPressedForegroundColor = Colors.Black;
                    bar.ButtonPressedBackgroundColor = Color.FromArgb(15, 0, 0, 0);
                }
            }
            UpdateTitleBarInset();
        }
        catch { }
    }

    private void UpdateTitleBarInset()
    {
        try
        {
            if (TitleBarRightPadding is null) return;
            double width = 0;
            try { width = AppWindow.TitleBar.RightInset; } catch { }
            if (width <= 0) width = 138;
            TitleBarRightPadding.Width = new GridLength(width);
        }
        catch { }
    }

    public void LoadSession(UiMessage message)
    {
        home.LoadSession(message);
        claude.ApplyExternalStatus(message);
        codex.LoadSession(message);
        if (message.InitialTab == "codex") Navigation.SelectedItem = CodexTab;
        else if (message.InitialTab == "claude") Navigation.SelectedItem = ClaudeTab;
        else if (message.InitialTab == "home") Navigation.SelectedItem = HomeTab;
        ActivateWindow();
    }

    public void OpenPreviewDetail()
    {
        Navigation.SelectedItem = CodexTab;
    }

    internal void HandleTestCommand(string action)
    {
        if (action == "homeClaudeManage") _ = home.TriggerClaudeManageForTest();
        else if (action == "homeCodexManage") _ = home.TriggerCodexManageForTest();
        else if (action == "codexStatus") _ = TestCodexStatusAsync();
        else if (action == "codexEditBusyOn" || action == "codexEditBusyOff")
        {
            codex.SetProviderEditingForTest(action == "codexEditBusyOn");
            send(new UiMessage { Type = "uiTestEvent", Action = action, Ok = true });
        }
        else if (action == "codexManage") _ = codex.TriggerCodexManageForTest();
        else if (action == "codexOpenLog") codex.TriggerOpenLogsForTest();
        else if (action == "codexOpenGatewayLog") codex.TriggerOpenGatewayLogsForTest();
        else if (action == "homeSetStartup") _ = App.SetStartupAsync(true);
        else if (action == "homeSetUiPrefs") _ = App.SetUiPrefsAsync("dark", false, false);
        else if (action == "homeOpenDir") App.OpenDir("codex");
        else if (action == "homeCreateShortcut") _ = App.CreateShortcutAsync("desktop");
        else if (action == "codexSwitchMode") _ = TestCodexModeSwitchAsync();
        else if (action == "claudeSwitchMode") _ = TestClaudeModeSwitchAsync();
        else if (action == "claudeSyncDesktop") _ = TestClaudeSyncAsync();
        else if (action == "codexTestProvider") _ = TestCodexProviderAsync();
        else if (action == "collectDiagnostics") _ = TestMaintenanceAsync("collectDiagnostics");
        else if (action == "checkUpdate") _ = TestMaintenanceAsync("checkUpdate");
        else if (action == "restoreOfficial") _ = TestMaintenanceAsync("restoreOfficial");
        else if (action == "codexImmediateSave") _ = codex.TriggerImmediateSaveForTest();
        else if (action == "claudeSettingsList") _ = App.CallClaudeSettingsAsync("list", "{\"protocol\":1,\"action\":\"list\",\"args\":{}}", false);
        else if (action == "claudeOpenLog") App.OpenClaudeLog();
    }

    public void OnKey(UiMessage message) => codex.OnKey(message);
    public void OnResult(UiMessage message) => codex.OnResult(message);
    public void OnClaudeStatusPush(UiMessage message)
    {
        home.ApplyClaudeStatus(message);
        claude.ApplyExternalStatus(message);
        if (App.IsProtocolTest)
        {
            var (status, enabled) = home.ClaudeCardForTest();
            send(new UiMessage { Type = "uiTestEvent", Action = "claudeStatusPush", ClaudeMode = message.ClaudeMode, Text = status, Enabled = enabled });
        }
    }
    private async Task TestClaudeModeSwitchAsync()
    {
        UiMessage result = await App.SwitchClaudeModeAsync("api");
        send(new UiMessage { Type = "uiTestEvent", Action = "claudeModeResult", Ok = result.Ok, ClaudeMode = result.ClaudeMode, Message = result.Message });
    }
    private async Task TestCodexStatusAsync()
    {
        await codex.TriggerStatusRefreshForTest();
        var (count, first) = codex.ProvidersForTest();
        send(new UiMessage { Type = "uiTestEvent", Action = "codexRefreshResult", Text = first, RequestSeq = count });
    }
    private async Task TestCodexModeSwitchAsync()
    {
        UiMessage result = await App.SwitchCodexModeAsync("api");
        send(new UiMessage { Type = "uiTestEvent", Action = "codexModeResult", Ok = result.Ok, Message = result.Message });
    }
    private async Task TestClaudeSyncAsync()
    {
        UiMessage result = await App.SyncClaudeDesktopAsync("fixture-entry", new string('a', 64));
        send(new UiMessage { Type = "uiTestEvent", Action = "claudeSyncDesktopResult", Ok = result.Ok, Message = result.Message });
    }
    private async Task TestCodexProviderAsync()
    {
        UiMessage result = await App.TestCodexProviderAsync("fixture", "fixture-model");
        send(new UiMessage { Type = "uiTestEvent", Action = "codexTestProviderResult", Ok = result.Ok });
    }
    private async Task TestMaintenanceAsync(string action)
    {
        UiMessage result = action == "collectDiagnostics" ? await App.CollectDiagnosticsAsync() :
            action == "checkUpdate" ? await App.CheckUpdateAsync() : await App.RestoreOfficialAsync();
        send(new UiMessage { Type = "uiTestEvent", Action = action + "Result", Ok = result.Ok });
    }
    public void OnCodexStatusPush(UiMessage message)
    {
        home.ApplyCodexState(message);
        codex.ApplyCodexStatus(message);
    }
    public void ActivateWindow() { try { Activate(); } catch { } }

    public async Task<bool> ConfirmExitAsync()
    {
        if (home.IsCommitPending)
        {
            Navigation.SelectedItem = HomeTab;
            home.ShowCommitWarning();
            return false;
        }
        if (claude.IsCommitPending)
        {
            Navigation.SelectedItem = ClaudeTab;
            claude.ShowCommitWarning();
            return false;
        }
        if (codex.IsCommitPending)
        {
            Navigation.SelectedItem = CodexTab;
            codex.ShowSavingWarning();
            return false;
        }
        return true;
    }

    public async Task RequestCloseAsync()
    {
        if (closePrompt) return;
        closePrompt = true;
        try
        {
            if (!await ConfirmExitAsync()) return;
            ForceClose();
        }
        finally { closePrompt = false; }
    }

    public void ForceClose()
    {
        forceClose = true;
        Close();
    }

    private async void OnLoaded(object sender, RoutedEventArgs args)
    {
        if (!App.IsSelfTest) return;
        try
        {
            await Task.Delay(250);
            ClaudeSettingsView.Require(Navigation.PaneDisplayMode == NavigationViewPaneDisplayMode.Left,
                "left navigation pane");
            var items = Navigation.MenuItems.OfType<NavigationViewItem>().ToList();
            ClaudeSettingsView.Require(items.Count == 3 &&
                (string)items[0].Content == "主页" &&
                (string)items[1].Content == "Claude Code" &&
                (string)items[2].Content == "Codex",
                "three navigation items");
            ClaudeSettingsView.Require(ExtendsContentIntoTitleBar, "extended content title bar");
            int expectedDark = RootGrid.ActualTheme == ElementTheme.Dark ? 1 : 0;
            int dwmValue = -1;
            int hr = DwmGetWindowAttribute(WinRT.Interop.WindowNative.GetWindowHandle(this), 20, out dwmValue, sizeof(int));
            ClaudeSettingsView.Require(hr == 0 && dwmValue == expectedDark,
                "DWM title bar dark mode follows theme");
            ClaudeSettingsView.Require(Navigation.PaneHeader is null, "no redundant navigation PaneHeader");
            ClaudeSettingsView.Require(File.Exists(Path.Combine(AppContext.BaseDirectory, "Assets", "claude-icon.png")) &&
                File.Exists(Path.Combine(AppContext.BaseDirectory, "Assets", "codex-icon.png")),
                "official transparent icon assets bundled");
            home.VerifySelfTest();
            Navigation.SelectedItem = ClaudeTab;
            await Task.Delay(150);
            claude.VerifySelfTest();
            Navigation.SelectedItem = CodexTab;
            codex.LoadSession(new UiMessage
            {
                SessionId = "test",
                Rows =
                [
                    new SettingsRow { Provider = "openai" },
                    new SettingsRow { Provider = "legacy", Builtin = true },
                    new SettingsRow
                    {
                        RowId = "fixture", Provider = "fixture", Label = "Fixture",
                        Preset = "fixture-model", BaseUrl = "https://fixture.example.test/v1",
                        HasKey = true,
                        Models = [new ModelEntry { Slug = "fixture-model", Display = "Fixture Model", Levels = ["low", "high"], Default = "low" }]
                    }
                ]
            });
            ClaudeSettingsView.Require(codex.ProviderCount == 1, "Codex filters builtin rows");
            codex.VerifyStatusCardAndProviderDialog();
            OnCodexStatusPush(new UiMessage { Ok = true, CurrentProvider = "openai", GatewayOnline = false });
            OnCodexStatusPush(new UiMessage { Ok = true, CurrentProvider = "lite_gateway", GatewayOnline = true });
            codex.LoadSession(new UiMessage { SessionId = "empty", Rows = [] });
            ClaudeSettingsView.Require(codex.ProviderCount == 0, "Codex empty list");
            codex.VerifyEmptyListState();
            TrayMenuWindow.VerifyMenuStructureForTest();
            ApplyTheme("dark");
            ClaudeSettingsView.Require(RootGrid.RequestedTheme == ElementTheme.Dark, "dynamic dark theme applied");
            ApplyTheme("light");
            ClaudeSettingsView.Require(RootGrid.RequestedTheme == ElementTheme.Light, "dynamic light theme applied");
            ApplyTheme("system");
            Navigation.SelectedItem = ClaudeTab;
            await Task.Delay(100);
            Console.WriteLine("PASS: unified left navigation with home general settings and official icons; dynamic theme; symmetric bottom-free Claude and Codex pages with 4-button top cards; unified ProviderEditorDialog with inline model subview and immediate save.");
            Environment.Exit(0);
        }
        catch (Exception exception)
        {
            Console.Error.WriteLine("FAIL: " + exception);
            Environment.Exit(1);
        }
    }
}
