using Microsoft.UI.Xaml.Controls;

namespace ModelProviderSwitch.NativeUi;

public sealed partial class MasterKeyDialog : ContentDialog
{
    private readonly bool initializeMode;
    private bool saving;
    internal bool LiveSaved { get; private set; }
    internal Func<string, string, Task<BridgeReply>>? SaveRequested { get; set; }

    public MasterKeyDialog(bool initializeMode = false)
    {
        this.initializeMode = initializeMode;
        InitializeComponent();
        Closing += (_, args) =>
        {
            if (saving) { args.Cancel = true; return; }
            ClearSensitiveInput();
        };
        if (initializeMode)
        {
            Title = "初始化本地网关主口令";
            if (!App.IsPreview)
            {
                PrimaryButtonText = "初始化";
                DescriptionText.Text = "首次使用 Claude Code 网关前，请设置本机访问主口令（使用 Windows DPAPI 加密存储在当前账户下）。";
                HelpText.Text = "初始化完成后，请新增或编辑模型填入 API Key，再启动网关。";
            }
        }
        else if (!App.IsPreview)
        {
            PrimaryButtonText = "保存";
            DescriptionText.Text = "请输入可打印 ASCII 字符，首尾不能有空格。口令使用 DPAPI 加密。";
            HelpText.Text = "更新后需在 Claude Code 中填写相同口令，并完全重启应用。";
        }
    }

    private async void OnPrimaryButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        if (App.IsPreview)
            return;
        if (string.IsNullOrEmpty(FirstPassword.Password) || FirstPassword.Password != SecondPassword.Password)
        {
            args.Cancel = true;
            Validation.Message = "两次输入的口令必须非空且完全一致。";
            Validation.IsOpen = true;
            return;
        }
        var deferral = args.GetDeferral();
        saving = true;
        IsPrimaryButtonEnabled = false;
        try
        {
            if (SaveRequested is null)
                throw new InvalidOperationException("界面适配层尚未就绪。");
            var reply = await SaveRequested(FirstPassword.Password, SecondPassword.Password);
            if (!reply.Ok)
            {
                args.Cancel = true;
                Validation.Message = reply.Message;
                Validation.IsOpen = true;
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
            Validation.Message = exception.Message;
            Validation.IsOpen = true;
        }
        finally
        {
            saving = false;
            IsPrimaryButtonEnabled = true;
            deferral.Complete();
        }
    }

    internal void ClearSensitiveInput()
    {
        FirstPassword.Password = "";
        SecondPassword.Password = "";
    }

    internal void VerifyDefaults()
    {
        ClaudeSettingsView.Require(FirstPassword.Password.Length == 0 && SecondPassword.Password.Length == 0, "empty master key fields");
        ClaudeSettingsView.Require(FirstPassword.PasswordRevealMode == PasswordRevealMode.Hidden &&
                           SecondPassword.PasswordRevealMode == PasswordRevealMode.Hidden, "master key fields masked");
        if (initializeMode)
            ClaudeSettingsView.Require(Equals(Title, "初始化本地网关主口令"), "init mode dialog title");
    }
}
