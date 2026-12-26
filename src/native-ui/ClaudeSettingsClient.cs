using System.Text.Json;
using System.Text.Json.Serialization;

namespace ModelProviderSwitch.NativeUi;

public sealed class BridgeError
{
    public string Code { get; set; } = "";
    public string Message { get; set; } = "";
    [JsonPropertyName("config_written")]
    public bool ConfigWritten { get; set; }
}

public sealed class BridgeReply
{
    public int Protocol { get; set; }
    public bool Ok { get; set; }
    public JsonElement Data { get; set; }
    public BridgeError? Error { get; set; }
    public string Message => Error?.Message ?? "操作未完成。";

    [JsonIgnore]
    public bool Reloaded { get; set; }
    [JsonIgnore]
    public bool NeedsRestart { get; set; }
    [JsonIgnore]
    public string ReloadMessage { get; set; } = "";
    [JsonIgnore]
    public UiMessage? StatusUpdate { get; set; }
}

public sealed class SettingsSnapshot
{
    public bool Initialized { get; set; } = true;
    public string Version { get; set; } = "";
    public List<ModelData> Models { get; set; } = [];
}

public sealed class ModelData
{
    public string Alias { get; set; } = "";
    public string Provider { get; set; } = "";
    [JsonPropertyName("upstream_model")]
    public string UpstreamModel { get; set; } = "";
    [JsonPropertyName("api_base")]
    public string ApiBase { get; set; } = "";
    [JsonPropertyName("timeout_seconds")]
    public string Timeout { get; set; } = "";
    [JsonPropertyName("has_key")]
    public bool HasKey { get; set; }
    [JsonPropertyName("pending")]
    public bool Pending { get; set; }
    public PreviewModel ToRow() => new(Alias, Provider, UpstreamModel, ApiBase, Timeout, HasKey, Pending);
}

public sealed record ModelInput(string Alias, string OriginalAlias, string Provider, string Upstream, string Endpoint, string Timeout, string Key);

public sealed class SettingsClient
{
    public string Version { get; set; } = "";
    public static JsonSerializerOptions JsonOptions { get; } = new() { PropertyNameCaseInsensitive = true };

    internal static void VerifyDeserialization()
    {
        const string json = """
            {"protocol":1,"ok":true,"data":{"version":"fixture-version","models":[
                {"alias":"claude-bound","provider":"Bound","upstream_model":"model-a","api_base":"https://example.com/a","timeout_seconds":"300.0","has_key":true,"pending":false},
                {"alias":"claude-pending","provider":"Pending","upstream_model":"model-b","api_base":"https://example.com/b","timeout_seconds":"120.0","has_key":false,"pending":true},
                {"alias":"claude-missing","provider":"Missing","upstream_model":"model-c","api_base":"https://example.com/c","timeout_seconds":"60.0","has_key":false,"pending":false}
            ],"presets":[]}}
            """;
        var reply = JsonSerializer.Deserialize<BridgeReply>(json, JsonOptions);
        ClaudeSettingsView.Require(reply is { Protocol: 1, Ok: true }, "list bridge reply");
        var snapshot = reply!.Data.Deserialize<SettingsSnapshot>(JsonOptions);
        ClaudeSettingsView.Require(snapshot is { Initialized: true, Version: "fixture-version", Models.Count: 3 }, "list snapshot version and count");
        var expected = new[]
        {
            ("claude-bound", "Bound", "model-a", "https://example.com/a", "300.0", true, false, "API Key 已配置"),
            ("claude-pending", "Pending", "model-b", "https://example.com/b", "120.0", false, true, "请核对接口地址"),
            ("claude-missing", "Missing", "model-c", "https://example.com/c", "60.0", false, false, "请重填 API Key")
        };
        for (int i = 0; i < expected.Length; i++)
        {
            var model = snapshot!.Models[i];
            var actual = (model.Alias, model.Provider, model.UpstreamModel, model.ApiBase, model.Timeout,
                model.HasKey, model.Pending, model.ToRow().KeyDescription);
            ClaudeSettingsView.Require(actual == expected[i], $"list model JSON contract: {expected[i].Item1}");
        }
        const string uninitJson = """
            {"protocol":1,"ok":true,"data":{"initialized":false,"version":"","models":[],"presets":[]}}
            """;
        var uninitReply = JsonSerializer.Deserialize<BridgeReply>(uninitJson, JsonOptions);
        var uninitSnapshot = uninitReply!.Data.Deserialize<SettingsSnapshot>(JsonOptions);
        ClaudeSettingsView.Require(uninitSnapshot is { Initialized: false, Version: "", Models.Count: 0 },
            "uninitialized snapshot JSON contract");
    }

    public async Task<BridgeReply> CallAsync(string action, object arguments, bool mutation = false,
                                             CancellationToken cancellation = default)
    {
        var fields = JsonSerializer.SerializeToElement(arguments).EnumerateObject()
            .ToDictionary(field => field.Name, field => field.Value);
        if (mutation && action != "init_store")
            fields["version"] = JsonSerializer.SerializeToElement(Version);
        string request = JsonSerializer.Serialize(new { protocol = 1, action, args = fields });
        UiMessage envelope = await App.CallClaudeSettingsAsync(action, request, mutation, cancellation);
        if (!envelope.Ok)
            throw new InvalidOperationException(string.IsNullOrEmpty(envelope.Message) ? "界面适配层未完成操作。" : envelope.Message);
        string json = envelope.Payload ?? "";
        if (string.IsNullOrEmpty(json) || json.Length > 1024 * 1024)
            throw new InvalidOperationException("界面适配层响应无效，请重新打开设置窗口。");
        try
        {
            var reply = JsonSerializer.Deserialize<BridgeReply>(json, JsonOptions);
            if (reply is null || reply.Protocol != 1)
                throw new JsonException();
            reply.Reloaded = envelope.Reloaded;
            reply.NeedsRestart = envelope.NeedsRestart;
            reply.ReloadMessage = envelope.ReloadMessage;
            if (!string.IsNullOrEmpty(envelope.ClaudeSummary))
                reply.StatusUpdate = envelope;
            return reply;
        }
        catch (JsonException)
        {
            throw new InvalidOperationException("界面适配层响应无效，请重新打开设置窗口。");
        }
    }
}
