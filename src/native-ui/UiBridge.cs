using System.IO;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;

namespace ModelProviderSwitch.NativeUi;

public sealed class MenuEntry
{
    public string ModeId { get; set; } = "";
    public string Label { get; set; } = "";
    public string Provider { get; set; } = "";
    public bool Checked { get; set; }
    public bool Enabled { get; set; } = true;
    public string Reason { get; set; } = "";
}

public sealed class ModelEntry
{
    public string Slug { get; set; } = "";
    public string Display { get; set; } = "";
    public List<string> Levels { get; set; } = [];
    public string Default { get; set; } = "";
}

public sealed class SettingsRow
{
    public string RowId { get; set; } = "";
    public string Label { get; set; } = "";
    public string Provider { get; set; } = "";
    public string Preset { get; set; } = "";
    public bool Builtin { get; set; }
    public string BaseUrl { get; set; } = "";
    public string WireApi { get; set; } = "responses";
    public bool HasKey { get; set; }
    public string KeyMode { get; set; } = "keep";
    public string Key { get; set; } = "";
    public List<ModelEntry> Models { get; set; } = [];
}

public sealed class OfficialEntry
{
    public string Slug { get; set; } = "";
    public string Display { get; set; } = "";
}

public sealed class UiMessage
{
    public string Type { get; set; } = "";
    public int Protocol { get; set; }
    public int RequestId { get; set; }
    public int RequestSeq { get; set; }
    public int X { get; set; }
    public int Y { get; set; }
    public List<MenuEntry>? Items { get; set; }
    public List<MenuEntry>? Modes { get; set; }
    public bool GatewayOnline { get; set; }
    public string GatewayStatusReason { get; set; } = "";
    public string GatewayExe { get; set; } = "";
    public string ClaudeConfigPath { get; set; } = "";
    public string InitialTab { get; set; } = "";
    public string ClaudeStatus { get; set; } = "";
    public string ClaudeSummary { get; set; } = "";
    public int ClaudePort { get; set; }
    public bool ClaudeRunning { get; set; }
    public bool ClaudeCanControl { get; set; }
    public string ClaudeMode { get; set; } = "";
    public string ClaudeModeReason { get; set; } = "";
    public List<MenuEntry>? ClaudeModes { get; set; }
    public string Action { get; set; } = "";
    public string Provider { get; set; } = "";
    public string ProviderId { get; set; } = "";
    public string ModelName { get; set; } = "";
    public string EntryId { get; set; } = "";
    public string PreviewFingerprint { get; set; } = "";
    public string Label { get; set; } = "";
    public string Text { get; set; } = "";
    public string Url { get; set; } = "";
    public bool HasUpdate { get; set; }
    public string CurrentVersion { get; set; } = "";
    public string LatestVersion { get; set; } = "";
    public string ReleaseUrl { get; set; } = "";
    public string Notes { get; set; } = "";
    public string Message { get; set; } = "";
    public bool Ok { get; set; }
    public string SessionId { get; set; } = "";
    public string RowId { get; set; } = "";
    public string KeyMode { get; set; } = "";
    public string Key { get; set; } = "";
    public string CurrentProvider { get; set; } = "";
    public string PendingProvider { get; set; } = "";
    public string PendingReason { get; set; } = "";
    public string BlockedReason { get; set; } = "";
    public bool WriteBlocked { get; set; }
    public string WriteBlockedReason { get; set; } = "";
    public bool RefreshRows { get; set; }
    public string RefreshToken { get; set; } = "";
    public bool? StartupEnabled { get; set; }
    public string UiTheme { get; set; } = "";
    public bool? NotificationsEnabled { get; set; }
    public bool? AutoStartGateways { get; set; }
    public bool Immediate { get; set; }
    public bool? Enabled { get; set; }
    public string Target { get; set; } = "";
    public string ModeId { get; set; } = "";
    public string? Payload { get; set; }
    public bool Reloaded { get; set; }
    public bool NeedsRestart { get; set; }
    public string ReloadMessage { get; set; } = "";
    public List<SettingsRow>? Rows { get; set; }
    public List<OfficialEntry>? Official { get; set; }
    public List<string>? Levels { get; set; }
    public List<string>? Errors { get; set; }
    public bool Close { get; set; }
}

/// <summary>
/// Newline-delimited JSON over stdin/stdout. The tray process owns every
/// command; this bridge only moves data and never writes configuration.
/// </summary>
public sealed class UiBridge
{
    public const int ProtocolVersion = 1;
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        PropertyNameCaseInsensitive = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };
    private readonly object writeLock = new();
    private readonly DispatcherQueue dispatcher;
    private readonly Action<UiMessage> onMessage;
    private readonly StreamReader input = new(Console.OpenStandardInput(), new UTF8Encoding(false));
    private readonly StreamWriter output = new(Console.OpenStandardOutput(), new UTF8Encoding(false)) { AutoFlush = true };

    public UiBridge(DispatcherQueue dispatcher, Action<UiMessage> onMessage)
    {
        this.dispatcher = dispatcher;
        this.onMessage = onMessage;
    }

    public void Start()
    {
        _ = Task.Run(ReadLoop);
    }

    private async Task ReadLoop()
    {
        try
        {
            while (await input.ReadLineAsync() is { } line)
            {
                if (line.Length == 0 || line.Length > 1024 * 1024) continue;
                UiMessage? message;
                try
                {
                    message = JsonSerializer.Deserialize<UiMessage>(line, JsonOptions);
                }
                catch (JsonException)
                {
                    continue;
                }
                if (message is null || message.Protocol != ProtocolVersion) continue;
                dispatcher.TryEnqueue(() => onMessage(message));
            }
        }
        catch (Exception exception)
        {
            Console.Error.WriteLine("BRIDGE_READ " + exception.GetType().Name);
        }
        dispatcher.TryEnqueue(() => Application.Current.Exit());
    }

    public void Send(UiMessage message)
    {
        message.Protocol = ProtocolVersion;
        string line = JsonSerializer.Serialize(message, JsonOptions);
        lock (writeLock)
        {
            output.WriteLine(line);
        }
    }

    public void SendEvent(string type, string action = "", string provider = "", string label = "", string text = "")
    {
        Send(new UiMessage
        {
            Type = type,
            Action = action,
            Provider = provider,
            Label = label,
            Text = text
        });
    }
}
