using System.Runtime.InteropServices;
using System.Text;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation.Provider;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Windows.Graphics;

namespace ModelProviderSwitch.NativeUi;

/// <summary>
/// A resident, invisible owner window for the native tray menu. The window is
/// one logical pixel and fully transparent; the flyout keeps its own popup.
/// </summary>
public sealed class TrayMenuWindow : Window
{
    private readonly Grid anchor = new()
    {
        Width = 1,
        Height = 1,
        HorizontalAlignment = HorizontalAlignment.Left,
        VerticalAlignment = VerticalAlignment.Top
    };
    private MenuFlyout? menu;
    private MenuFlyoutSubItem? menuSubmenu;
    private MenuFlyoutSubItem? menuClaudeSubmenu;
    private MenuFlyoutSubItem? menuClaudeModeSubmenu;
    private MenuFlyoutSubItem? menuCodexModeSubmenu;
    private bool menuOpen;
    private bool anchorReady;
    private bool commandSent;
    private int activeRequest;
    private UiMessage? pendingShow;
    private DispatcherQueueTimer? hideWatchdog;
    private DispatcherQueueTimer? promoteTimer;
    private readonly Action<UiMessage> send;
    private static TrayMenuWindow? hookOwner;
    private static MenuFlyout? hookFlyout;
    private static MenuFlyoutSubItem? hookSubmenu;
    private static MenuFlyoutSubItem? hookClaudeSubmenu;
    private static MenuFlyoutSubItem? hookClaudeModeSubmenu;
    private static MenuFlyoutSubItem? hookCodexModeSubmenu;
    private static IntPtr mouseHook;
    private static LowLevelMouseProc? mouseProc;
    private static IntPtr keyboardHook;
    private static LowLevelKeyboardProc? keyboardProc;
    private static int hookRequestId;

    public TrayMenuWindow(Action<UiMessage> send)
    {
        this.send = send;
        Content = anchor;
        AppWindow.IsShownInSwitchers = false;
        if (AppWindow.Presenter is OverlappedPresenter presenter)
        {
            presenter.SetBorderAndTitleBar(false, false);
            presenter.IsAlwaysOnTop = true;
            presenter.IsResizable = false;
        }
        nint hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
        nint extendedStyle = GetWindowLongPtr(hwnd, -20);
        // Layered transparent owner plus a topmost, non-taskbar tool window so
        // the flyout can sit above the Windows 11 notification overflow panel.
        SetWindowLongPtr(hwnd, -20, extendedStyle | (nint)(0x00080000 | 0x00000080 | 0x00000008));
        if (!SetLayeredWindowAttributes(hwnd, 0, 0, 0x00000002)) // LWA_ALPHA
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        AppWindow.MoveAndResize(new RectInt32(0, 0, 1, 1));
        anchor.Loaded += (_, _) =>
        {
            anchorReady = true;
            send(new UiMessage { Type = "trayReady" });
            // Cold start may have queued several requests; only the newest
            // survives, and none is replayed after the fallback handled it.
            UiMessage? next = pendingShow;
            pendingShow = null;
            if (next is not null) ShowNow(next);
        };
    }

    public void ShowMenu(UiMessage message)
    {
        if (!anchorReady)
        {
            pendingShow = message;
            return;
        }
        // A second right-click never replaces a live flyout in place: remember
        // the newest request and wait for the old instance's Closed callback.
        if (menuOpen)
        {
            pendingShow = message;
            if (menu is null)
            {
                menuOpen = false;
                UninstallDismissHook();
                ShowNow(message);
                return;
            }
            StartHideWatchdog();
            try { menu.Hide(); }
            catch { OnHideWatchdogTimeout(); }
            return;
        }
        ShowNow(message);
    }

    private void ShowNow(UiMessage message)
    {
        StopHideWatchdog();
        activeRequest = message.RequestId;
        commandSent = false;
        nint hwnd = WinRT.Interop.WindowNative.GetWindowHandle(this);
        SetWindowPos(hwnd, HWND_TOPMOST, message.X, message.Y, 1, 1, SWP_SHOWWINDOW);
        Activate();
        // Foreground activation can be refused; dismissal must not depend on it.
        SetForegroundWindow(hwnd);

        MenuFlyout flyout = BuildMenu(message, activeRequest);
        menu = flyout;
        menuOpen = true;
        flyout.Opened += (_, _) => SchedulePromotePopups();
        flyout.Closed += (_, _) =>
        {
            // An old instance may only clean up its own state.
            if (!ReferenceEquals(menu, flyout)) return;
            StopHideWatchdog();
            UninstallDismissHook();
            menu = null;
            menuOpen = false;
            send(new UiMessage { Type = "menuClosed", RequestId = activeRequest });
            UiMessage? next = pendingShow;
            pendingShow = null;
            if (next is not null) ShowNow(next);
        };
        try
        {
            flyout.ShowAt(anchor, new FlyoutShowOptions { Placement = FlyoutPlacementMode.BottomEdgeAlignedLeft });
            InstallDismissHook(flyout, activeRequest);
            SchedulePromotePopups();
        }
        catch
        {
            StopHideWatchdog();
            UninstallDismissHook();
            menu = null;
            menuOpen = false;
            throw;
        }
    }

    public void Dismiss()
    {
        pendingShow = null;
        StopHideWatchdog();
        if (menuOpen) menu?.Hide();
    }

    private void StartHideWatchdog()
    {
        if (hideWatchdog is null)
        {
            hideWatchdog = DispatcherQueue.CreateTimer();
            hideWatchdog.Interval = TimeSpan.FromMilliseconds(400);
            hideWatchdog.IsRepeating = false;
            hideWatchdog.Tick += (_, _) => OnHideWatchdogTimeout();
        }
        hideWatchdog.Stop();
        hideWatchdog.Start();
    }

    private void StopHideWatchdog() => hideWatchdog?.Stop();

    private void OnHideWatchdogTimeout()
    {
        if (!menuOpen) return;
        // A stale flyout never raised Closed. Drop its state and serve the
        // newest pending request instead of leaving the tray unresponsive.
        UninstallDismissHook();
        menu = null;
        menuOpen = false;
        UiMessage? next = pendingShow;
        pendingShow = null;
        if (next is not null) ShowNow(next);
    }

    private void DismissFromHook(MenuFlyout flyout, int requestId)
    {
        if (!ReferenceEquals(menu, flyout) || !menuOpen) return;
        // Only clear the request this flyout belongs to; a newer right-click
        // may already be queued and must survive the old menu's dismissal.
        if (pendingShow is not null && pendingShow.RequestId <= requestId)
            pendingShow = null;
        flyout.Hide();
    }

    private void PromoteMenuPopupsTopmost()
    {
        try
        {
            nint self = WinRT.Interop.WindowNative.GetWindowHandle(this);
            nint settings = App.SettingsHwnd;
            uint processId = (uint)Environment.ProcessId;
            EnumWindows((hwnd, _) =>
            {
                if (!IsWindowVisible(hwnd)) return true;
                uint pid;
                GetWindowThreadProcessId(hwnd, out pid);
                if (pid != processId) return true;
                if (hwnd == self || (settings != 0 && hwnd == settings)) return true;
                SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
                return true;
            }, IntPtr.Zero);
        }
        catch { }
    }

    private void SchedulePromotePopups()
    {
        try
        {
            DispatcherQueue.TryEnqueue(PromoteMenuPopupsTopmost);
            if (promoteTimer is null)
            {
                promoteTimer = DispatcherQueue.CreateTimer();
                promoteTimer.Interval = TimeSpan.FromMilliseconds(60);
                promoteTimer.IsRepeating = false;
                promoteTimer.Tick += (_, _) => PromoteMenuPopupsTopmost();
            }
            promoteTimer.Stop();
            promoteTimer.Start();
        }
        catch { }
    }

    private void InstallDismissHook(MenuFlyout flyout, int requestId)
    {
        UninstallDismissHook();
        hookOwner = this;
        hookFlyout = flyout;
        hookRequestId = requestId;
        hookSubmenu = menuSubmenu;
        hookClaudeSubmenu = menuClaudeSubmenu;
        hookClaudeModeSubmenu = menuClaudeModeSubmenu;
        hookCodexModeSubmenu = menuCodexModeSubmenu;
        mouseProc = OnLowLevelMouse;
        mouseHook = SetWindowsHookEx(WH_MOUSE_LL, mouseProc, GetModuleHandle(null), 0);
        keyboardProc = OnLowLevelKeyboard;
        keyboardHook = SetWindowsHookExKeyboard(WH_KEYBOARD_LL, keyboardProc, GetModuleHandle(null), 0);
    }

    private static void UninstallDismissHook()
    {
        if (mouseHook != IntPtr.Zero)
        {
            UnhookWindowsHookEx(mouseHook);
            mouseHook = IntPtr.Zero;
        }
        if (keyboardHook != IntPtr.Zero)
        {
            UnhookWindowsHookEx(keyboardHook);
            keyboardHook = IntPtr.Zero;
        }
        hookOwner = null;
        hookFlyout = null;
        hookSubmenu = null;
        hookClaudeSubmenu = null;
        hookClaudeModeSubmenu = null;
        hookCodexModeSubmenu = null;
        hookRequestId = 0;
        mouseProc = null;
        keyboardProc = null;
    }

    private static IntPtr OnLowLevelKeyboard(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode >= 0 && (wParam == (IntPtr)WM_KEYDOWN || wParam == (IntPtr)WM_SYSKEYDOWN))
        {
            KBDLLHOOKSTRUCT info = Marshal.PtrToStructure<KBDLLHOOKSTRUCT>(lParam);
            TrayMenuWindow? owner = hookOwner;
            MenuFlyout? flyout = hookFlyout;
            if (info.vkCode == VK_ESCAPE && owner is not null && flyout is not null)
            {
                // Esc never reaches the flyout: WinUI closes the whole tree on
                // its own. Collapse the open submenu first, and close the root
                // only when there is no submenu left to return to.
                owner.DispatcherQueue.TryEnqueue(() =>
                {
                    if (!ReferenceEquals(hookOwner, owner) || !ReferenceEquals(hookFlyout, flyout)) return;
                    if (CollapseSubmenu(hookClaudeModeSubmenu) || CollapseSubmenu(hookCodexModeSubmenu) || CollapseSubmenu(hookSubmenu) || CollapseSubmenu(hookClaudeSubmenu)) return;
                    owner.DismissFromHook(flyout, hookRequestId);
                });
                return (IntPtr)1;
            }
        }
        return CallNextHookEx(keyboardHook, nCode, wParam, lParam);
    }

    private static bool CollapseSubmenu(MenuFlyoutSubItem? submenu)
    {
        if (submenu is null) return false;
        try
        {
            AutomationPeer? peer = FrameworkElementAutomationPeer.FromElement(submenu)
                ?? FrameworkElementAutomationPeer.CreatePeerForElement(submenu);
            if (peer?.GetPattern(PatternInterface.ExpandCollapse) is IExpandCollapseProvider pattern &&
                pattern.ExpandCollapseState == ExpandCollapseState.Expanded)
            {
                pattern.Collapse();
                return true;
            }
        }
        catch
        {
            // If automation is unavailable, fall through and close the root.
        }
        return false;
    }

    private static IntPtr OnLowLevelMouse(int nCode, IntPtr wParam, IntPtr lParam)
    {
        if (nCode >= 0 && (wParam == (IntPtr)WM_LBUTTONDOWN || wParam == (IntPtr)WM_RBUTTONDOWN || wParam == (IntPtr)WM_MBUTTONDOWN))
        {
            MSLLHOOKSTRUCT info = Marshal.PtrToStructure<MSLLHOOKSTRUCT>(lParam);
            TrayMenuWindow? owner = hookOwner;
            MenuFlyout? flyout = hookFlyout;
            if (owner is not null && flyout is not null && !owner.IsPointInsideMenu(info.pt))
            {
                owner.DispatcherQueue.TryEnqueue(() =>
                {
                    if (ReferenceEquals(hookOwner, owner) && ReferenceEquals(hookFlyout, flyout))
                        owner.DismissFromHook(flyout, hookRequestId);
                });
            }
        }
        return CallNextHookEx(mouseHook, nCode, wParam, lParam);
    }

    private bool IsPointInsideMenu(POINT pt)
    {
        IntPtr target = WindowFromPoint(pt);
        if (target == IntPtr.Zero) return false;
        IntPtr root = GetAncestor(target, GA_ROOT);
        uint pid;
        GetWindowThreadProcessId(root, out pid);
        if (pid != (uint)Environment.ProcessId) return false;
        if (root == WinRT.Interop.WindowNative.GetWindowHandle(this)) return false;
        // The actual settings HWND is outside the menu, regardless of its title.
        return root != App.SettingsHwnd;
    }

    internal void ApplyTheme(string theme)
    {
        try
        {
            if (Content is FrameworkElement fe)
            {
                fe.RequestedTheme = theme == "dark" ? ElementTheme.Dark
                    : theme == "light" ? ElementTheme.Light
                    : ElementTheme.Default;
            }
        }
        catch { }
    }

    private void SendOnce(MenuFlyout flyout, UiMessage message)
    {
        if (commandSent || !ReferenceEquals(menu, flyout)) return;
        commandSent = true;
        send(message);
        flyout.Hide();
    }

    private MenuFlyout BuildMenu(UiMessage message, int requestId)
    {
        MenuFlyout flyout = BuildMenuCore(
            message,
            requestId,
            SendOnce,
            SchedulePromotePopups,
            out MenuFlyoutSubItem claudeMenu,
            out MenuFlyoutSubItem codexMenu,
            out MenuFlyoutSubItem? codexModeMenu,
            out MenuFlyoutSubItem? claudeModeMenu);
        menuClaudeSubmenu = claudeMenu;
        menuSubmenu = codexMenu;
        menuCodexModeSubmenu = codexModeMenu;
        menuClaudeModeSubmenu = claudeModeMenu;
        return flyout;
    }

    private static MenuFlyout BuildMenuCore(
        UiMessage message,
        int requestId,
        Action<MenuFlyout, UiMessage> onCommand,
        Action onPromote,
        out MenuFlyoutSubItem claudeMenu,
        out MenuFlyoutSubItem codexMenu,
        out MenuFlyoutSubItem? codexModeMenu,
        out MenuFlyoutSubItem? claudeModeMenu)
    {
        var flyout = new MenuFlyout();

        claudeMenu = new MenuFlyoutSubItem { Text = "Claude Code" };
        AutomationProperties.SetName(claudeMenu, "Claude Code");
        claudeMenu.Loaded += (_, _) => onPromote();
        claudeMenu.PointerEntered += (_, _) => onPromote();
        bool claudeResidual = message.ClaudeMode == "official" && message.ClaudeRunning;
        string claudeSummary = claudeResidual ? "账号登录，网关仍在运行" : message.ClaudeMode == "official" ? "Claude账号登录"
            : string.IsNullOrEmpty(message.ClaudeSummary) ? "正在检查…" : message.ClaudeSummary;
        claudeMenu.Items.Add(new MenuFlyoutItem { Text = "状态：" + claudeSummary, IsEnabled = false });
        bool claudeRunning = message.ClaudeRunning;
        var claudeAction = new MenuFlyoutItem
        {
            Text = claudeResidual ? "停止网关" : claudeRunning ? "重启网关" : "启动网关",
            IsEnabled = (message.ClaudeMode != "official" || claudeResidual) && message.ClaudeCanControl
        };
        claudeAction.Click += (_, _) => onCommand(flyout, new UiMessage
        {
            Type = "menuCommand",
            RequestId = requestId,
            Action = claudeResidual ? "claudeStop" : claudeRunning ? "claudeRestart" : "claudeStart"
        });
        claudeMenu.Items.Add(claudeAction);
        claudeModeMenu = null;
        if ((message.ClaudeModes?.Count ?? 0) > 0)
        {
            claudeMenu.Items.Add(new MenuFlyoutSeparator());
            var modeMenu = new MenuFlyoutSubItem { Text = "运行模式" };
            AutomationProperties.SetName(modeMenu, "运行模式");
            modeMenu.Loaded += (_, _) => onPromote();
            modeMenu.PointerEntered += (_, _) => onPromote();
            foreach (MenuEntry entry in message.ClaudeModes!)
            {
                var item = new ToggleMenuFlyoutItem { Text = entry.Label, IsChecked = entry.Checked, IsEnabled = entry.Enabled };
                if (!string.IsNullOrEmpty(entry.Reason)) ToolTipService.SetToolTip(item, entry.Reason);
                AutomationProperties.SetName(item, string.IsNullOrEmpty(entry.Reason) ? entry.Label : entry.Label + "，" + entry.Reason);
                item.Click += (_, _) => onCommand(flyout, new UiMessage
                {
                    Type = "menuCommand", RequestId = requestId, Action = "claudeMode", Provider = entry.ModeId, Label = entry.Label
                });
                modeMenu.Items.Add(item);
            }
            claudeModeMenu = modeMenu;
            claudeMenu.Items.Add(modeMenu);
        }
        flyout.Items.Add(claudeMenu);

        codexMenu = new MenuFlyoutSubItem { Text = "Codex" };
        AutomationProperties.SetName(codexMenu, "Codex");
        codexMenu.Loaded += (_, _) => onPromote();
        codexMenu.PointerEntered += (_, _) => onPromote();
        bool codexPending = !string.IsNullOrEmpty(message.PendingProvider) ||
            (!string.IsNullOrEmpty(message.PendingReason) && message.PendingReason.Contains("待"));
        bool codexIsApi = message.CurrentProvider == "lite_gateway";
        bool codexResidual = !codexPending && message.CurrentProvider == "openai" && message.GatewayOnline;
        string codexState = codexPending ? "状态待确认"
            : codexIsApi && message.GatewayOnline ? "网关运行中"
            : codexIsApi ? "网关已停止"
            : codexResidual ? "账号登录，网关仍在运行" : "ChatGPT账号登录";
        codexMenu.Items.Add(new MenuFlyoutItem { Text = "状态：" + codexState, IsEnabled = false });
        bool codexRunning = codexIsApi && message.GatewayOnline;
        var codexAction = new MenuFlyoutItem
        {
            Text = codexResidual ? "停止网关" : codexRunning ? "重启网关" : "启动网关",
            IsEnabled = (codexIsApi || codexResidual) && !codexPending
        };
        codexAction.Click += (_, _) => onCommand(flyout, new UiMessage
        {
            Type = "menuCommand",
            RequestId = requestId,
            Action = codexResidual ? "codexStop" : codexRunning ? "codexRestart" : "codexStart"
        });
        codexMenu.Items.Add(codexAction);

        codexModeMenu = null;
        bool useModes = (message.Modes?.Count ?? 0) > 0;
        if (useModes || (message.Items?.Count ?? 0) > 0)
        {
            codexMenu.Items.Add(new MenuFlyoutSeparator());
            var modeMenu = new MenuFlyoutSubItem { Text = "运行模式" };
            AutomationProperties.SetName(modeMenu, "运行模式");
            modeMenu.Loaded += (_, _) => onPromote();
            modeMenu.PointerEntered += (_, _) => onPromote();
            IEnumerable<MenuEntry> entries = useModes ? message.Modes! : message.Items!;
            foreach (MenuEntry entry in entries)
            {
                var item = new ToggleMenuFlyoutItem
                {
                    Text = entry.Label,
                    IsChecked = entry.Checked,
                    IsEnabled = entry.Enabled
                };
                if (!string.IsNullOrEmpty(entry.Reason))
                {
                    ToolTipService.SetToolTip(item, entry.Reason);
                    AutomationProperties.SetName(item, entry.Label + "，" + entry.Reason);
                }
                else
                {
                    AutomationProperties.SetName(item, entry.Label);
                }
                item.Click += (_, _) =>
                {
                    onCommand(flyout, new UiMessage
                    {
                        Type = "menuCommand",
                        RequestId = requestId,
                        Action = useModes ? "mode" : "switch",
                        Provider = useModes ? entry.ModeId : entry.Provider,
                        Label = entry.Label
                    });
                };
                modeMenu.Items.Add(item);
            }
            codexModeMenu = modeMenu;
            codexMenu.Items.Add(modeMenu);
        }
        flyout.Items.Add(codexMenu);

        flyout.Items.Add(new MenuFlyoutSeparator());

        var settings = new MenuFlyoutItem { Text = "设置" };
        AutomationProperties.SetName(settings, "设置");
        settings.Click += (_, _) =>
        {
            onCommand(flyout, new UiMessage { Type = "menuCommand", RequestId = requestId, Action = "settings" });
        };
        flyout.Items.Add(settings);

        var exit = new MenuFlyoutItem { Text = "退出" };
        AutomationProperties.SetName(exit, "退出");
        exit.Click += (_, _) =>
        {
            onCommand(flyout, new UiMessage { Type = "menuCommand", RequestId = requestId, Action = "exit" });
        };
        flyout.Items.Add(exit);
        return flyout;
    }

    internal static void VerifyMenuStructureForTest()
    {
        var modes = new List<MenuEntry>
        {
            new() { ModeId = "official", Label = "ChatGPT账号登录", Checked = false, Enabled = true },
            new() { ModeId = "api", Label = "API接入", Checked = true, Enabled = true }
        };
        var apiOnline = new UiMessage
        {
            ClaudeSummary = "网关运行中", ClaudeRunning = true, ClaudeCanControl = true,
            ClaudeMode = "api", ClaudeModes = modes,
            CurrentProvider = "lite_gateway", GatewayOnline = true, Modes = modes
        };
        BuildMenuCore(apiOnline, 1, (_, _) => { }, () => { }, out var claudeOn, out var codexOn, out var modeOn, out var claudeModeOn);
        ClaudeSettingsView.Require(claudeOn.Items.Count == 4 &&
            ((MenuFlyoutItem)claudeOn.Items[0]).Text == "状态：网关运行中" &&
            ((MenuFlyoutItem)claudeOn.Items[1]).Text == "重启网关" &&
            claudeOn.Items[1].IsEnabled && claudeOn.Items.All(i => i is not ToggleMenuFlyoutItem) &&
            claudeOn.Items[2] is MenuFlyoutSeparator && claudeModeOn is not null &&
            ReferenceEquals(claudeOn.Items[3], claudeModeOn) && claudeModeOn.Text == "运行模式" &&
            claudeModeOn.Items.Count == 2 && claudeModeOn.Items.All(i => i is ToggleMenuFlyoutItem),
            "Claude tray submenu aligns top items and nests modes under 运行模式");
        ClaudeSettingsView.Require(codexOn.Items.Count == 4 &&
            ((MenuFlyoutItem)codexOn.Items[0]).Text == "状态：网关运行中" &&
            ((MenuFlyoutItem)codexOn.Items[1]).Text == "重启网关" &&
            codexOn.Items[1].IsEnabled &&
            codexOn.Items.All(i => i is not ToggleMenuFlyoutItem) &&
            codexOn.Items[2] is MenuFlyoutSeparator &&
            modeOn is not null && ReferenceEquals(codexOn.Items[3], modeOn) &&
            modeOn.Text == "运行模式" && modeOn.Items.Count == 2 &&
            modeOn.Items.All(i => i is ToggleMenuFlyoutItem),
            "Codex tray submenu aligns top items without toggle gutter and nests modes under 运行模式");

        var apiStopped = new UiMessage
        {
            ClaudeSummary = "网关已停止", ClaudeRunning = false, ClaudeCanControl = true,
            ClaudeMode = "api", ClaudeModes = modes,
            CurrentProvider = "lite_gateway", GatewayOnline = false, Modes = modes
        };
        BuildMenuCore(apiStopped, 2, (_, _) => { }, () => { }, out var claudeOff, out var codexOff, out var modeOff, out var claudeModeOff);
        ClaudeSettingsView.Require(claudeOff.Items.Count == 4 && claudeModeOff is not null &&
            ((MenuFlyoutItem)claudeOff.Items[0]).Text == "状态：网关已停止" &&
            ((MenuFlyoutItem)claudeOff.Items[1]).Text == "启动网关" &&
            claudeOff.Items[1].IsEnabled &&
            ((MenuFlyoutItem)codexOff.Items[0]).Text == "状态：网关已停止" &&
            ((MenuFlyoutItem)codexOff.Items[1]).Text == "启动网关" &&
            codexOff.Items[1].IsEnabled &&
            modeOff is not null,
            "Claude and Codex tray submenus show single 启动网关 action when stopped");

        var official = new UiMessage
        {
            ClaudeMode = "official", ClaudeSummary = "Claude账号登录", ClaudeRunning = false, ClaudeCanControl = false, ClaudeModes = modes,
            CurrentProvider = "openai", GatewayOnline = false, Modes = modes
        };
        BuildMenuCore(official, 3, (_, _) => { }, () => { }, out var claudeOfficial, out var codexOfficial, out var modeOfficial, out var claudeModeOfficial);
        ClaudeSettingsView.Require(((MenuFlyoutItem)claudeOfficial.Items[0]).Text == "状态：Claude账号登录" &&
            !claudeOfficial.Items[1].IsEnabled && claudeModeOfficial is not null &&
            ((MenuFlyoutItem)codexOfficial.Items[0]).Text == "状态：ChatGPT账号登录" &&
            ((MenuFlyoutItem)codexOfficial.Items[1]).Text == "启动网关" &&
            !codexOfficial.Items[1].IsEnabled &&
            modeOfficial is not null && modeOfficial.Items.Count == 2,
            "Codex tray submenu disables 启动网关 in ChatGPT login mode");

        var residual = new UiMessage
        {
            ClaudeMode = "official", ClaudeSummary = "账号登录，网关仍在运行", ClaudeRunning = true, ClaudeCanControl = true, ClaudeModes = modes
        };
        BuildMenuCore(residual, 4, (_, _) => { }, () => { }, out var claudeResidual, out _, out _, out var residualModes);
        ClaudeSettingsView.Require(claudeResidual.Items.Count == 4 &&
            ((MenuFlyoutItem)claudeResidual.Items[0]).Text == "状态：账号登录，网关仍在运行" &&
            ((MenuFlyoutItem)claudeResidual.Items[1]).Text == "停止网关" && claudeResidual.Items[1].IsEnabled &&
            claudeResidual.Items.All(i => i is not ToggleMenuFlyoutItem) && claudeResidual.Items[2] is MenuFlyoutSeparator &&
            residualModes is not null && ReferenceEquals(claudeResidual.Items[3], residualModes) && residualModes.Items.Count == 2,
            "Claude tray exposes residual gateway stop and preserves mode submenu");
        residual.CurrentProvider = "openai"; residual.GatewayOnline = true; residual.Modes = modes;
        BuildMenuCore(residual, 5, (_, _) => { }, () => { }, out _, out var codexResidualMenu, out _, out _);
        ClaudeSettingsView.Require(((MenuFlyoutItem)codexResidualMenu.Items[0]).Text == "状态：账号登录，网关仍在运行" &&
            ((MenuFlyoutItem)codexResidualMenu.Items[1]).Text == "停止网关" && codexResidualMenu.Items[1].IsEnabled,
            "Codex tray exposes residual gateway stop");
    }

    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetForegroundWindow(nint hwnd);
    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetWindowPos(nint hwnd, nint hwndInsertAfter, int x, int y, int cx, int cy, uint flags);
    private delegate bool EnumWindowsProc(nint hwnd, nint lParam);
    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool EnumWindows(EnumWindowsProc callback, nint lParam);
    [DllImport("user32.dll")]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool IsWindowVisible(nint hwnd);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW", SetLastError = true)]
    private static extern nint GetWindowLongPtr(nint hwnd, int index);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW", SetLastError = true)]
    private static extern nint SetWindowLongPtr(nint hwnd, int index, nint value);
    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetLayeredWindowAttributes(nint hwnd, uint colorKey, byte alpha, uint flags);

    private delegate IntPtr LowLevelMouseProc(int nCode, IntPtr wParam, IntPtr lParam);
    private delegate IntPtr LowLevelKeyboardProc(int nCode, IntPtr wParam, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    private struct KBDLLHOOKSTRUCT
    {
        public uint vkCode;
        public uint scanCode;
        public uint flags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct POINT
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MSLLHOOKSTRUCT
    {
        public POINT pt;
        public uint mouseData;
        public uint flags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    private const int WH_MOUSE_LL = 14;
    private const int WH_KEYBOARD_LL = 13;
    private const int WM_KEYDOWN = 0x0100;
    private const int WM_SYSKEYDOWN = 0x0104;
    private const uint VK_ESCAPE = 0x1B;
    private const int WM_LBUTTONDOWN = 0x0201;
    private const int WM_RBUTTONDOWN = 0x0204;
    private const int WM_MBUTTONDOWN = 0x0207;
    private const uint GA_ROOT = 2;
    private static readonly nint HWND_TOPMOST = new nint(-1);
    private const uint SWP_NOSIZE = 0x0001;
    private const uint SWP_NOMOVE = 0x0002;
    private const uint SWP_NOACTIVATE = 0x0010;
    private const uint SWP_SHOWWINDOW = 0x0040;

    [DllImport("user32.dll", SetLastError = true)]
    private static extern IntPtr SetWindowsHookEx(int idHook, LowLevelMouseProc callback, IntPtr module, uint threadId);
    [DllImport("user32.dll", EntryPoint = "SetWindowsHookExW", SetLastError = true)]
    private static extern IntPtr SetWindowsHookExKeyboard(int idHook, LowLevelKeyboardProc callback, IntPtr module, uint threadId);
    [DllImport("user32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool UnhookWindowsHookEx(IntPtr hook);
    [DllImport("user32.dll")]
    private static extern IntPtr CallNextHookEx(IntPtr hook, int nCode, IntPtr wParam, IntPtr lParam);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr GetModuleHandle(string? moduleName);
    [DllImport("user32.dll")]
    private static extern IntPtr WindowFromPoint(POINT point);
    [DllImport("user32.dll")]
    private static extern IntPtr GetAncestor(IntPtr hwnd, uint flags);
    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint processId);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetWindowText(IntPtr hwnd, StringBuilder text, int count);
}
