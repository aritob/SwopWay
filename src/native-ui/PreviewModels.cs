namespace ModelProviderSwitch.NativeUi;

// Display-only rows. Existing credentials are represented by a boolean, never a key.
public sealed class PreviewModel(
    string alias,
    string provider,
    string upstreamModel,
    string apiBase,
    string timeoutValue,
    bool hasKey, bool pending = false)
{
    public string Alias { get; } = alias;
    public string Provider { get; } = provider;
    public string UpstreamModel { get; } = upstreamModel;
    public string ApiBase { get; } = apiBase;
    public string TimeoutValue { get; } = timeoutValue;
    public bool HasKey { get; } = hasKey;
    public string ModelDescription => string.IsNullOrEmpty(Provider) ? UpstreamModel : $"{Provider} · {UpstreamModel}";
    public string TimeoutDescription => $"超时 {TimeoutValue} 秒";
    public string KeyDescription => HasKey ? "API Key 已配置" : pending ? "请核对接口地址" : "请重填 API Key";
    public string EditAutomationName => $"编辑 {Alias}";
    public string MoreAutomationName => $"{Alias} 的更多操作";

    public override string ToString() => $"{Alias}，{ModelDescription}，{KeyDescription}，{TimeoutDescription}";
}

public static class PreviewFixtures
{
    public static IReadOnlyList<PreviewModel> CreateModels() =>
    [
        new("claude-sonnet-5-5", "DeepSeek", "deepseek-flash",
            "https://api.deepseek.com/anthropic", "300", true),
        new("claude-haiku-5-5", "GLM", "glm-5.3-flash",
            "https://open.bigmodel.cn/api/anthropic", "300", true),
        new("claude-opus-5-5", "MiniMax", "MiniMax-M4",
            "https://api.minimax.cn/anthropic", "300", true)
    ];
}
