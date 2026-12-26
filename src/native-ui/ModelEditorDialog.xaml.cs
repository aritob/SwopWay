using System.Globalization;
using Microsoft.UI.Xaml.Controls;

namespace ModelProviderSwitch.NativeUi;

public sealed partial class ModelEditorDialog : ContentDialog
{
    private readonly PreviewModel? original;
    private bool saving;
    public PreviewModel? PreviewResult { get; private set; }
    internal bool LiveSaved { get; private set; }
    internal bool AliasRenamed => original is not null && AliasBox.Text.Trim() != original.Alias;
    internal Func<ModelInput, Task<BridgeReply>>? SaveRequested { get; set; }

    public ModelEditorDialog(PreviewModel? model)
    {
        InitializeComponent();
        Closing += (_, args) =>
        {
            if (saving) { args.Cancel = true; return; }
            ClearSensitiveInput();
        };
        original = model;
        Title = model is null ? "新增模型" : "编辑模型";
        if (!App.IsPreview)
        {
            PrimaryButtonText = model is null ? "新增" : "保存";
            DescriptionText.Text = "设置模型连接参数。已有 API Key 不会在界面中回显。";
            KeyHintText.Text = "新增或更换接口地址必须输入 Key。同接口地址留空保留已关联的 Key。";
        }
        if (model is not null)
        {
            AliasBox.Text = model.Alias;
            ProviderBox.Text = model.Provider;
            UpstreamBox.Text = model.UpstreamModel;
            EndpointBox.Text = model.ApiBase;
            TimeoutBox.Text = model.TimeoutValue;
        }
        ApiKeyBox.PlaceholderText = model?.HasKey == true ? "已配置，留空保留" : "请输入 API Key";
    }

    private async void OnPrimaryButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        if (!App.IsPreview)
        {
            var deferral = args.GetDeferral();
            saving = true;
            IsPrimaryButtonEnabled = false;
            try
            {
                if (SaveRequested is null)
                    throw new InvalidOperationException("界面适配层尚未就绪。");
                var reply = await SaveRequested(new ModelInput(
                    AliasBox.Text, original?.Alias ?? "", ProviderBox.Text, UpstreamBox.Text, EndpointBox.Text,
                    TimeoutBox.Text, ApiKeyBox.Password));
                if (!reply.Ok)
                {
                    args.Cancel = true;
                    Validation.Title = reply.Error?.ConfigWritten == true ? "模型已保存，请检查 Key" : "无法保存模型";
                    Validation.Message = reply.Message;
                    Validation.IsOpen = true;
                    DispatcherQueue.TryEnqueue(() => { UpdateLayout(); Validation.StartBringIntoView(); });
                }
                else
                {
                    LiveSaved = true;
                    ClearSensitiveInput();
                }
            }
            catch (Exception exception)
            {
                args.Cancel = true;
                Validation.Title = "无法保存模型";
                Validation.Message = exception.Message;
                Validation.IsOpen = true;
                DispatcherQueue.TryEnqueue(() => { UpdateLayout(); Validation.StartBringIntoView(); });
            }
            finally
            {
                saving = false;
                IsPrimaryButtonEnabled = true;
                deferral.Complete();
            }
            return;
        }
        // This validates only an ephemeral preview fixture; Python remains authoritative later.
        if (string.IsNullOrWhiteSpace(AliasBox.Text) ||
            string.IsNullOrWhiteSpace(UpstreamBox.Text) ||
            string.IsNullOrWhiteSpace(EndpointBox.Text) ||
            !double.TryParse(TimeoutBox.Text, NumberStyles.Float, CultureInfo.InvariantCulture, out double timeout) ||
            !double.IsFinite(timeout) || timeout <= 0)
        {
            args.Cancel = true;
            Validation.Message = "请填写示例模型、接口地址和有效的超时秒数。";
            Validation.IsOpen = true;
            DispatcherQueue.TryEnqueue(() => { UpdateLayout(); Validation.StartBringIntoView(); });
            return;
        }

        PreviewResult = new PreviewModel(
            AliasBox.Text.Trim(),
            ProviderBox.Text.Trim(),
            UpstreamBox.Text.Trim(),
            EndpointBox.Text.Trim(),
            TimeoutBox.Text.Trim(),
            !string.IsNullOrWhiteSpace(ApiKeyBox.Password) || original?.HasKey == true);
        // Only a boolean is retained in the fixture; never retain the entered key.
        ClearSensitiveInput();
    }

    internal void ClearSensitiveInput() => ApiKeyBox.Password = "";

    internal void VerifyDefaults(PreviewModel? expected)
    {
        ClaudeSettingsView.Require(AliasBox.Text == (expected?.Alias ?? "claude-"), "alias default");
        ClaudeSettingsView.Require(AliasBox.IsEnabled && !AliasBox.IsReadOnly, "alias editable");
        ClaudeSettingsView.Require(ProviderBox.Text == (expected?.Provider ?? ""), "provider default");
        ClaudeSettingsView.Require(ProviderBox.IsEnabled && !ProviderBox.IsReadOnly, "provider editable");
        ClaudeSettingsView.Require(Equals(AliasBox.Header, "Claude Code 模型 ID") &&
            Equals(ProviderBox.Header, "提供商") && Equals(EndpointBox.Header, "接口地址") &&
            Equals(ApiKeyBox.Header, "API Key"), "field labels");
        ClaudeSettingsView.Require(ApiKeyBox.Password.Length == 0, "no old API key read");
        ClaudeSettingsView.Require(ApiKeyBox.PasswordRevealMode == PasswordRevealMode.Hidden, "API key masked");
        ClaudeSettingsView.Require(TimeoutBox.Text == (expected?.TimeoutValue ?? "300"), "timeout default");
        ClaudeSettingsView.Require(
            (AliasBox.PlaceholderText ?? "").StartsWith("例如：") &&
            (ProviderBox.PlaceholderText ?? "").StartsWith("例如：") &&
            (UpstreamBox.PlaceholderText ?? "").StartsWith("例如：") &&
            (EndpointBox.PlaceholderText ?? "").StartsWith("例如：") &&
            (TimeoutBox.PlaceholderText ?? "").StartsWith("例如："),
            "ModelEditorDialog placeholders use unified example prefix");
        string expectedKeyPlaceholder = expected?.HasKey == true ? "已配置，留空保留" : "请输入 API Key";
        ClaudeSettingsView.Require(ApiKeyBox.PlaceholderText == expectedKeyPlaceholder,
            "ModelEditorDialog API key placeholder matches key state");
        if (expected is not null)
        {
            ClaudeSettingsView.Require(UpstreamBox.Text == expected.UpstreamModel, "upstream fixture populated");
            ClaudeSettingsView.Require(EndpointBox.Text == expected.ApiBase, "endpoint fixture populated");
        }
    }

}

