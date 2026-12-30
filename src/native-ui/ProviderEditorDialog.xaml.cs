using System.Text.RegularExpressions;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Windows.UI.ViewManagement;

namespace SwopWay.NativeUi;

public sealed partial class ProviderEditorDialog : ContentDialog
{
    private static readonly Regex ProviderIdPattern = new("^[a-z0-9][a-z0-9_-]*$");
    private static readonly Regex SlugPattern = new("^[A-Za-z0-9][A-Za-z0-9._:/-]*$");
    private readonly ProviderDraft? original;
    private readonly HashSet<string> existingIds;
    private readonly List<string> allLevels;
    private readonly List<ModelDraft> models = [];
    private readonly List<(string Level, CheckBox Box)> levelBoxes = [];
    private ModelDraft? editingModel;
    private bool inModelSubview;
    private bool saving;
    private bool refreshingKey;
    private Storyboard? activeTransition;
    private string keyMode = "keep";
    private string keyDraft = "";
    private string revealedKey = "";
    private int pendingKeySeq;
    private bool hasKey;
    private string rowId;

    public ProviderDraft? Result { get; private set; }
    private Action<string, int>? revealRequested;
    public Func<ProviderDraft, Task<UiMessage>>? SaveRequested { get; set; }
    public Action<string, int>? RevealRequested
    {
        get => revealRequested;
        set
        {
            revealRequested = value;
            RefreshKeyUi();
        }
    }
    internal bool CanRevealStoredKeyForTest => hasKey && revealRequested is not null && keyMode == "keep";

    public ProviderEditorDialog(
        IEnumerable<string> existingProviderIds,
        ProviderDraft? existing = null,
        IEnumerable<string>? availableLevels = null)
    {
        InitializeComponent();
        original = existing;
        rowId = existing?.RowId ?? ("new" + Guid.NewGuid().ToString("N")[..8]);
        hasKey = existing?.HasKey == true;
        existingIds = new HashSet<string>(
            existingProviderIds
                .Where(id => !string.IsNullOrWhiteSpace(id))
                .Select(id => id.Trim()),
            StringComparer.OrdinalIgnoreCase);
        if (existing is not null && !string.IsNullOrWhiteSpace(existing.ProviderId))
            existingIds.Remove(existing.ProviderId.Trim());

        allLevels = (availableLevels ?? [])
            .Where(l => !string.IsNullOrWhiteSpace(l))
            .Distinct(StringComparer.Ordinal)
            .ToList();
        if (allLevels.Count == 0)
            allLevels.AddRange((string[])["low", "medium", "high", "max"]);

        WireBox.ItemsSource = new[] { "responses", "chat" };
        WireBox.SelectedItem = existing?.WireApi is "chat" ? "chat" : "responses";

        Title = existing is null ? "新增提供商" : "编辑提供商";
        PrimaryButtonText = App.IsPreview ? "保存（预览）" : (existing is null ? "新增" : "保存");
        if (existing is not null)
        {
            LabelBox.Text = existing.Label;
            IdBox.Text = existing.ProviderId;
            IdBox.IsReadOnly = !existing.IsNew;
            UrlBox.Text = existing.BaseUrl;
            DescriptionText.Text = "修改提供商参数与模型列表。确认后立即写入配置。";
            foreach (ModelDraft m in existing.Models)
            {
                models.Add(new ModelDraft
                {
                    Slug = m.Slug,
                    Display = m.Display,
                    Levels = [.. m.Levels],
                    Default = m.Default
                });
            }
        }
        else
        {
            DescriptionText.Text = "配置第三方 API 提供商参数与模型列表。确认后立即写入配置。";
        }

        foreach (string level in allLevels)
        {
            var box = new CheckBox { Content = level, MinWidth = 0 };
            box.Checked += (_, _) => RefreshModelDefaultOptions(autoPick: false);
            box.Unchecked += (_, _) => RefreshModelDefaultOptions(autoPick: false);
            levelBoxes.Add((level, box));
            ModelLevelsPanel.Children.Add(box);
        }

        RefreshModelsView(existing?.Preset ?? "");
        RefreshKeyUi();

        Closing += (_, args) =>
        {
            if (saving) { args.Cancel = true; return; }
            StopTransition();
            ClearSensitiveInput();
        };
    }

    public bool IsInModelSubview => inModelSubview;

    public void ApplyRevealedKey(int requestSeq, string key)
    {
        if (requestSeq != pendingKeySeq || pendingKeySeq == 0 || keyMode != "keep")
            return;
        pendingKeySeq = 0;
        revealedKey = key ?? "";
        refreshingKey = true;
        try
        {
            ApiKeyBox.Password = revealedKey;
            ApiKeyBox.PasswordRevealMode = PasswordRevealMode.Visible;
        }
        finally { refreshingKey = false; }
        RefreshRevealButton();
        KeyHintText.Text = "已显示；关闭弹窗后自动隐藏";
    }

    private void RefreshKeyUi()
    {
        refreshingKey = true;
        try
        {
            ApiKeyBox.PasswordRevealMode = PasswordRevealMode.Hidden;
            if (keyMode == "replace")
            {
                ApiKeyBox.Password = keyDraft;
                ApiKeyBox.PlaceholderText = "将替换为新 API Key";
                KeyHintText.Text = "将替换为新 API Key";
                BtnReveal.IsEnabled = true;
            }
            else if (keyMode == "clear")
            {
                ApiKeyBox.Password = "";
                ApiKeyBox.PlaceholderText = "保存时清空";
                KeyHintText.Text = "保存时清空";
                BtnReveal.IsEnabled = false;
            }
            else
            {
                ApiKeyBox.Password = "";
                ApiKeyBox.PlaceholderText = hasKey ? "已配置，留空保留" : "可选，留空稍后填写";
                KeyHintText.Text = hasKey ? "已配置" : "未配置";
                BtnReveal.IsEnabled = hasKey && revealRequested is not null && !App.IsPreview;
            }
        }
        finally { refreshingKey = false; }
        RefreshRevealButton();
    }

    private void RefreshRevealButton()
    {
        if (pendingKeySeq != 0) BtnReveal.Content = "取消显示";
        else if (ApiKeyBox.PasswordRevealMode == PasswordRevealMode.Visible) BtnReveal.Content = "隐藏";
        else BtnReveal.Content = "显示";
    }

    private void OnApiKeyPasswordChanged(object sender, RoutedEventArgs e)
    {
        if (refreshingKey) return;
        string val = ApiKeyBox.Password;
        if (keyMode == "keep" && val.Length > 0 && val == revealedKey) return;
        revealedKey = "";
        pendingKeySeq = 0;
        if (val.Length > 0)
        {
            keyMode = "replace";
            keyDraft = val;
            KeyHintText.Text = "将替换为新 API Key";
            BtnReveal.IsEnabled = true;
        }
        else if (keyMode == "replace")
        {
            keyMode = "keep";
            keyDraft = "";
            KeyHintText.Text = hasKey ? "已配置" : "未配置";
            BtnReveal.IsEnabled = hasKey && RevealRequested is not null && !App.IsPreview;
        }
        RefreshRevealButton();
    }

    private int revealSeq;
    private void OnRevealClick(object sender, RoutedEventArgs e)
    {
        if (pendingKeySeq != 0 || ApiKeyBox.PasswordRevealMode == PasswordRevealMode.Visible)
        {
            pendingKeySeq = 0;
            revealedKey = "";
            refreshingKey = true;
            try
            {
                ApiKeyBox.PasswordRevealMode = PasswordRevealMode.Hidden;
                if (keyMode != "replace") ApiKeyBox.Password = "";
            }
            finally { refreshingKey = false; }
            KeyHintText.Text = keyMode == "replace" ? "将替换为新 API Key" : (hasKey ? "已配置" : "未配置");
            RefreshRevealButton();
            return;
        }
        if (keyMode == "replace")
        {
            ApiKeyBox.PasswordRevealMode = PasswordRevealMode.Visible;
            RefreshRevealButton();
            return;
        }
        if (!hasKey || revealRequested is null) return;
        revealSeq++;
        pendingKeySeq = revealSeq;
        KeyHintText.Text = "正在读取已配置的 API Key…";
        RefreshRevealButton();
        revealRequested(rowId, pendingKeySeq);
    }

    private void OnClearKeyClick(object sender, RoutedEventArgs e)
    {
        keyMode = "clear";
        keyDraft = "";
        revealedKey = "";
        pendingKeySeq = 0;
        RefreshKeyUi();
    }

    private void RefreshModelsView(string preferredPreset = "")
    {
        string currentPreset = string.IsNullOrEmpty(preferredPreset)
            ? (PresetBox.SelectedItem as string ?? "")
            : preferredPreset;
        ModelList.ItemsSource = models.ToList();
        ModelEmptyHint.Visibility = models.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        var slugs = models.Select(m => m.Slug).ToList();
        PresetBox.ItemsSource = slugs;
        int idx = slugs.FindIndex(s => string.Equals(s, currentPreset, StringComparison.Ordinal));
        PresetBox.SelectedIndex = idx >= 0 ? idx : (slugs.Count > 0 ? 0 : -1);
        RefreshModelButtons();
    }

    private void RefreshModelButtons()
    {
        bool hasSelection = ModelList.SelectedItem is ModelDraft;
        BtnEditModel.IsEnabled = hasSelection;
        BtnDeleteModel.IsEnabled = hasSelection;
    }

    private void OnModelSelectionChanged(object sender, SelectionChangedEventArgs e) => RefreshModelButtons();

    private void OnAddModelClick(object sender, RoutedEventArgs e) => EnterModelSubview(null);

    private void OnEditModelClick(object sender, RoutedEventArgs e)
    {
        if (ModelList.SelectedItem is ModelDraft selected)
            EnterModelSubview(selected);
    }

    private void OnModelDoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (ModelList.SelectedItem is ModelDraft selected)
            EnterModelSubview(selected);
    }

    private void OnDeleteModelClick(object sender, RoutedEventArgs e)
    {
        if (ModelList.SelectedItem is not ModelDraft selected) return;
        models.Remove(selected);
        RefreshModelsView();
    }

    internal void EnterModelSubview(ModelDraft? model)
    {
        editingModel = model;
        inModelSubview = true;
        ProviderFormScroll.Visibility = Visibility.Collapsed;
        ModelFormPanel.Visibility = Visibility.Visible;
        IsPrimaryButtonEnabled = false;
        ModelFormTitle.Text = model is null ? "新增模型" : "编辑模型";
        ModelSlugBox.Text = model?.Slug ?? "";
        ModelDisplayBox.Text = model?.Display ?? "";
        HideModelValidation();

        foreach (var (level, box) in levelBoxes)
        {
            box.IsChecked = model is not null
                ? model.Levels.Contains(level)
                : (level == "low" || level == "high" || level == "max");
        }
        RefreshModelDefaultOptions(autoPick: model is null);
        if (model is not null && ModelDefaultBox.ItemsSource is List<string> items && items.Contains(model.Default))
            ModelDefaultBox.SelectedItem = model.Default;
        PlayViewTransition(ModelFormPanel, ModelFormTransform, 28);
    }

    private void ExitModelSubview()
    {
        inModelSubview = false;
        editingModel = null;
        ModelFormPanel.Visibility = Visibility.Collapsed;
        ProviderFormScroll.Visibility = Visibility.Visible;
        IsPrimaryButtonEnabled = !saving;
        HideModelValidation();
        PlayViewTransition(ProviderFormScroll, ProviderFormTransform, -28);
    }

    private void StopTransition()
    {
        try { activeTransition?.Stop(); } catch { }
        activeTransition = null;
        ProviderFormScroll.Opacity = 1;
        ProviderFormTransform.X = 0;
        ModelFormPanel.Opacity = 1;
        ModelFormTransform.X = 0;
    }

    private void PlayViewTransition(UIElement incoming, TranslateTransform transform, double fromOffsetX)
    {
        StopTransition();
        if (App.IsSelfTest) return;
        bool animationsEnabled = true;
        try { animationsEnabled = new UISettings().AnimationsEnabled; }
        catch { }
        if (!animationsEnabled) return;
        try
        {
            var sb = new Storyboard();
            var ease = new CubicEase { EasingMode = EasingMode.EaseOut };

            var fade = new DoubleAnimation
            {
                From = 0,
                To = 1,
                Duration = new Duration(TimeSpan.FromMilliseconds(180)),
                EasingFunction = ease
            };
            Storyboard.SetTarget(fade, incoming);
            Storyboard.SetTargetProperty(fade, "Opacity");
            sb.Children.Add(fade);

            var slide = new DoubleAnimation
            {
                From = fromOffsetX,
                To = 0,
                Duration = new Duration(TimeSpan.FromMilliseconds(220)),
                EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut }
            };
            Storyboard.SetTarget(slide, transform);
            Storyboard.SetTargetProperty(slide, "X");
            sb.Children.Add(slide);

            sb.Completed += (_, _) =>
            {
                if (ReferenceEquals(activeTransition, sb))
                    activeTransition = null;
                incoming.Opacity = 1;
                transform.X = 0;
            };
            activeTransition = sb;
            sb.Begin();
        }
        catch
        {
            StopTransition();
        }
    }

    private void RefreshModelDefaultOptions(bool autoPick)
    {
        var selectedLevels = levelBoxes.Where(b => b.Box.IsChecked == true).Select(b => b.Level).ToList();
        string? prev = ModelDefaultBox.SelectedItem as string;
        ModelDefaultBox.ItemsSource = selectedLevels;
        if (prev is not null && selectedLevels.Contains(prev))
            ModelDefaultBox.SelectedItem = prev;
        else if (autoPick && selectedLevels.Contains("high"))
            ModelDefaultBox.SelectedItem = "high";
        else if (selectedLevels.Count > 0)
            ModelDefaultBox.SelectedItem = selectedLevels[0];
        else
            ModelDefaultBox.SelectedItem = null;
        ModelDefaultBox.IsEnabled = selectedLevels.Count > 0;
    }

    private string? ValidateModelInput()
    {
        string slug = ModelSlugBox.Text.Trim();
        string display = ModelDisplayBox.Text.Trim();
        var checkedLevels = levelBoxes.Where(b => b.Box.IsChecked == true).Select(b => b.Level).ToList();
        string defaultLevel = ModelDefaultBox.SelectedItem as string ?? "";
        if (slug.Length == 0) return "模型 ID 不能为空。";
        if (!SlugPattern.IsMatch(slug)) return "模型 ID 含有不支持的字符。";
        if (models.Any(m => !ReferenceEquals(m, editingModel) && string.Equals(m.Slug, slug, StringComparison.Ordinal)))
            return "模型 ID 重复：" + slug;
        if (display.Length == 0) return "显示名称不能为空。";
        if (checkedLevels.Count == 0) return "至少需要选择一个推理强度。";
        if (string.IsNullOrEmpty(defaultLevel) || !checkedLevels.Contains(defaultLevel))
            return "请选择有效的默认推理强度。";
        return null;
    }

    private void OnModelOkClick(object sender, RoutedEventArgs e)
    {
        string? error = ValidateModelInput();
        if (error is not null)
        {
            ShowModelValidation(error);
            return;
        }
        var draft = new ModelDraft
        {
            Slug = ModelSlugBox.Text.Trim(),
            Display = ModelDisplayBox.Text.Trim(),
            Levels = levelBoxes.Where(b => b.Box.IsChecked == true).Select(b => b.Level).ToList(),
            Default = ModelDefaultBox.SelectedItem as string ?? ""
        };
        if (editingModel is null)
        {
            models.Add(draft);
            RefreshModelsView(models.Count == 1 ? draft.Slug : "");
        }
        else
        {
            int idx = models.IndexOf(editingModel);
            string prevPreset = PresetBox.SelectedItem as string ?? "";
            string nextPreset = prevPreset == editingModel.Slug ? draft.Slug : prevPreset;
            if (idx >= 0) models[idx] = draft;
            RefreshModelsView(nextPreset);
        }
        ExitModelSubview();
    }

    private void OnModelCancelClick(object sender, RoutedEventArgs e) => ExitModelSubview();

    private void ShowValidation(string message)
    {
        Validation.Message = message;
        Validation.Visibility = Visibility.Visible;
        Validation.IsOpen = true;
        DispatcherQueue.TryEnqueue(() =>
        {
            UpdateLayout();
            Validation.StartBringIntoView();
        });
    }

    private void HideValidation()
    {
        Validation.IsOpen = false;
        Validation.Visibility = Visibility.Collapsed;
    }

    private void ShowModelValidation(string message)
    {
        ModelValidation.Message = message;
        ModelValidation.Visibility = Visibility.Visible;
        ModelValidation.IsOpen = true;
    }

    private void HideModelValidation()
    {
        ModelValidation.IsOpen = false;
        ModelValidation.Visibility = Visibility.Collapsed;
    }

    private string? ValidateProviderInput()
    {
        string label = LabelBox.Text.Trim();
        string providerId = IdBox.Text.Trim();
        string baseUrl = UrlBox.Text.Trim();

        if (label.Length == 0)
            return "请填写提供商名称。";
        if (providerId.Length == 0)
            return "请填写提供商 ID。";
        if (!ProviderIdPattern.IsMatch(providerId))
            return "提供商 ID 仅支持小写字母、数字、下划线和连字符，且须以小写字母或数字开头。";
        if (string.Equals(providerId, "openai", StringComparison.OrdinalIgnoreCase) ||
            string.Equals(providerId, "swopway", StringComparison.OrdinalIgnoreCase) ||
            string.Equals(providerId, "lite_gateway", StringComparison.OrdinalIgnoreCase))
            return $"提供商 ID 不能使用保留名称“{providerId}”。";
        if (existingIds.Contains(providerId))
            return $"提供商 ID“{providerId}”已存在，请换一个 ID。";
        if (baseUrl.Length == 0)
            return "请填写接口地址。";
        if (!IsValidEndpointUrl(baseUrl))
            return "接口地址须为有效的 https:// 地址（或本机回环 http:// 地址）。";
        return null;
    }

    private static bool IsValidEndpointUrl(string url)
    {
        if (!Uri.TryCreate(url, UriKind.Absolute, out Uri? uri))
            return false;
        if (string.Equals(uri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
            return true;
        if (string.Equals(uri.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase))
            return uri.IsLoopback;
        return false;
    }

    private ProviderDraft BuildDraft()
    {
        string preset = PresetBox.SelectedItem as string ?? (models.FirstOrDefault()?.Slug ?? "");
        var draft = new ProviderDraft
        {
            RowId = rowId,
            Label = LabelBox.Text.Trim(),
            ProviderId = IdBox.Text.Trim(),
            BaseUrl = UrlBox.Text.Trim(),
            WireApi = WireBox.SelectedItem as string ?? "responses",
            Preset = preset,
            IsNew = original?.IsNew ?? true,
            HasKey = hasKey,
            KeyMode = keyMode,
            Key = keyMode == "replace" ? keyDraft : ""
        };
        foreach (ModelDraft m in models)
        {
            draft.Models.Add(new ModelDraft
            {
                Slug = m.Slug,
                Display = m.Display,
                Levels = [.. m.Levels],
                Default = m.Default
            });
        }
        return draft;
    }

    private async void OnPrimaryButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        if (inModelSubview)
        {
            args.Cancel = true;
            return;
        }
        string? error = ValidateProviderInput();
        if (error is not null)
        {
            args.Cancel = true;
            ShowValidation(error);
            return;
        }
        HideValidation();
        ProviderDraft draft = BuildDraft();

        if (!App.IsPreview && SaveRequested is not null)
        {
            var deferral = args.GetDeferral();
            saving = true;
            IsPrimaryButtonEnabled = false;
            try
            {
                UiMessage reply = await SaveRequested(draft);
                if (!reply.Ok)
                {
                    args.Cancel = true;
                    string msg = string.IsNullOrEmpty(reply.Message) ? "保存失败，请检查输入。" : reply.Message;
                    if (reply.Errors is { Count: > 0 })
                        msg += "\n" + string.Join("\n", reply.Errors);
                    ShowValidation(msg);
                }
                else
                {
                    Result = draft;
                    ClearSensitiveInput();
                }
            }
            catch (Exception exception)
            {
                args.Cancel = true;
                ShowValidation(exception.Message);
            }
            finally
            {
                saving = false;
                IsPrimaryButtonEnabled = !inModelSubview;
                deferral.Complete();
            }
            return;
        }

        Result = draft;
        ClearSensitiveInput();
    }

    internal void ClearSensitiveInput()
    {
        pendingKeySeq = 0;
        revealedKey = "";
        keyDraft = "";
        refreshingKey = true;
        try
        {
            ApiKeyBox.Password = "";
            ApiKeyBox.PasswordRevealMode = PasswordRevealMode.Hidden;
        }
        finally { refreshingKey = false; }
    }

    internal void VerifyDefaultsAndValidation()
    {
        Style? expected = Application.Current.Resources.TryGetValue("DefaultContentDialogStyle", out object? value)
            ? value as Style : null;
        ClaudeSettingsView.Require(expected is not null && ReferenceEquals(Style, expected),
            "ProviderEditorDialog uses DefaultContentDialogStyle");
        ClaudeSettingsView.Require(Equals(WireBox.SelectedItem, "responses"),
            "ProviderEditorDialog defaults wire API to responses");
        ClaudeSettingsView.Require(ApiKeyBox.PasswordRevealMode == PasswordRevealMode.Hidden,
            "ProviderEditorDialog masks API key");
        ClaudeSettingsView.Require(
            (LabelBox.PlaceholderText ?? "").StartsWith("例如：") &&
            (IdBox.PlaceholderText ?? "").StartsWith("例如：") &&
            (UrlBox.PlaceholderText ?? "").StartsWith("例如：") &&
            (ModelSlugBox.PlaceholderText ?? "").StartsWith("例如：") &&
            (ModelDisplayBox.PlaceholderText ?? "").StartsWith("例如："),
            "ProviderEditorDialog placeholders use unified example prefix");

        // Empty form blocked
        ClaudeSettingsView.Require(ValidateProviderInput() is not null,
            "ProviderEditorDialog rejects empty form");

        // Uppercase provider ID blocked
        LabelBox.Text = "Test";
        IdBox.Text = "DeepSeek";
        UrlBox.Text = "https://api.example.com/v1";
        ClaudeSettingsView.Require(ValidateProviderInput() is not null,
            "ProviderEditorDialog rejects uppercase provider ID");

        // Reserved ID blocked
        IdBox.Text = "swopway";
        ClaudeSettingsView.Require(ValidateProviderInput() is not null,
            "ProviderEditorDialog rejects reserved ID");

        // Duplicate ID blocked
        if (existingIds.Count > 0)
        {
            IdBox.Text = existingIds.First();
            ClaudeSettingsView.Require(ValidateProviderInput() is not null,
                "ProviderEditorDialog rejects duplicate ID");
        }

        // Invalid URL blocked
        IdBox.Text = "fresh_provider";
        UrlBox.Text = "ftp://invalid.example.com";
        ClaudeSettingsView.Require(ValidateProviderInput() is not null,
            "ProviderEditorDialog rejects non-https URL");

        // Valid input passes
        UrlBox.Text = "https://api.example.com/v1";
        ClaudeSettingsView.Require(ValidateProviderInput() is null,
            "ProviderEditorDialog accepts valid input");

        // Inline model subview round-trip (no nested ContentDialog) + rapid toggle stability
        for (int i = 0; i < 3; i++)
        {
            EnterModelSubview(null);
            ClaudeSettingsView.Require(IsInModelSubview && !IsPrimaryButtonEnabled &&
                ModelFormPanel.Visibility == Visibility.Visible &&
                ModelFormPanel.Opacity == 1 && ModelFormTransform.X == 0,
                "model subview visible and settled");
            ExitModelSubview();
            ClaudeSettingsView.Require(!IsInModelSubview && IsPrimaryButtonEnabled &&
                ProviderFormScroll.Visibility == Visibility.Visible &&
                ProviderFormScroll.Opacity == 1 && ProviderFormTransform.X == 0,
                "provider view visible and settled after return");
        }
        EnterModelSubview(null);
        ModelSlugBox.Text = "demo-model";
        ModelDisplayBox.Text = "Demo Model";
        ClaudeSettingsView.Require(ValidateModelInput() is null,
            "model subview accepts valid model input");
        OnModelOkClick(this, new RoutedEventArgs());
        ClaudeSettingsView.Require(!IsInModelSubview && IsPrimaryButtonEnabled && models.Count == 1,
            "model subview returns to provider form and updates model list");

        // ClearSensitiveInput clears password box
        keyMode = "replace";
        keyDraft = "sk-secret";
        ApiKeyBox.Password = "sk-secret";
        ClearSensitiveInput();
        ClaudeSettingsView.Require(ApiKeyBox.Password.Length == 0 && keyDraft.Length == 0,
            "ClearSensitiveInput wipes password state");
    }
}
