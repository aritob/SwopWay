// Isolated process fixture for testing controller ownership checks.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

internal static class FakeClaudeServer
{
    private static string Arg(string[] args, string name)
    {
        int i = Array.IndexOf(args, name);
        return i >= 0 && i + 1 < args.Length ? args[i + 1] : "";
    }

    private static int Main(string[] args)
    {
        int port = int.Parse(Environment.GetEnvironmentVariable("LGA_TEST_PORT"));
        if (Array.IndexOf(args, "--print-port") >= 0) { Console.WriteLine(port); return 0; }
        string config = Path.GetFullPath(Arg(args, "--config"));
        string runtime = Path.GetFullPath(Arg(args, "--runtime-file"));
        string root = Path.GetFullPath(Environment.CurrentDirectory);
        var server = new TcpListener(IPAddress.Loopback, port);
        server.Start();
        Directory.CreateDirectory(Path.GetDirectoryName(runtime));
        var me = Process.GetCurrentProcess();
        var info = new Dictionary<string, object> {
            { "pid", me.Id }, { "startTicks", me.StartTime.ToUniversalTime().Ticks.ToString() },
            { "port", port }, { "configPath", config }, { "installRoot", root }
        };
        File.WriteAllText(runtime, new JavaScriptSerializer().Serialize(info), new UTF8Encoding(false));
        var watch = Stopwatch.StartNew();
        try
        {
            while (watch.Elapsed.TotalSeconds < 45)
            {
                if (!server.Pending()) { Thread.Sleep(50); continue; }
                using (TcpClient client = server.AcceptTcpClient())
                {
                    NetworkStream stream = client.GetStream();
                    byte[] request = new byte[4096];
                    stream.Read(request, 0, request.Length);
                    byte[] body = Encoding.UTF8.GetBytes("{\"status\":\"healthy\",\"gateway\":\"thin\",\"models\":1,\"available\":1,\"unavailable\":0}");
                    byte[] header = Encoding.ASCII.GetBytes("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: " + body.Length + "\r\nConnection: close\r\n\r\n");
                    stream.Write(header, 0, header.Length); stream.Write(body, 0, body.Length); stream.Flush();
                }
            }
        }
        finally { server.Stop(); }
        return 0;
    }
}
