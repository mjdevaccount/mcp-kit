using System.Text;
using System.Text.Json.Nodes;

// A scriptable stand-in for the gateway's serve role. Its BUILD is the name of the directory it
// runs from, exactly as a real Gateway/bin/live/<build>/ child. Behaviour switches come from env,
// which is how the tests also prove the front re-reads env per spawn:
//   FAKE_FAIL_INIT=1   answer initialize with an error
//   FAKE_HANG_INIT=1   never answer initialize
//   FAKE_PROTO=<v>     answer initialize with this protocolVersion instead of the client's
// Tools (tools/call name): echo, slow {ms}, env {name}, crash, ask (sends roots/list to the client),
// stop-reading (answers, then never reads stdin again: a hung child).
var build = new DirectoryInfo(AppContext.BaseDirectory.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar)).Name;
var stdin = new StreamReader(Console.OpenStandardInput(), new UTF8Encoding(false));
var stdout = new StreamWriter(Console.OpenStandardOutput(), new UTF8Encoding(false));
var outLock = new SemaphoreSlim(1, 1);
var asks = new Dictionary<string, TaskCompletionSource<JsonNode?>>();
var askSeq = 0;

async Task Send(JsonObject o)
{
    await outLock.WaitAsync();
    try { await stdout.WriteAsync(o.ToJsonString() + "\n"); await stdout.FlushAsync(); }
    finally { outLock.Release(); }
}

JsonObject Result(JsonNode? id, JsonNode result) => new() { ["jsonrpc"] = "2.0", ["id"] = id?.DeepClone(), ["result"] = result };

JsonObject Text(string s) => new() { ["content"] = new JsonArray(new JsonObject { ["type"] = "text", ["text"] = s }) };

async Task Handle(JsonObject msg)
{
    var id = msg["id"];
    var method = (string?)msg["method"];
    switch (method)
    {
        case "initialize":
            if (Environment.GetEnvironmentVariable("FAKE_HANG_INIT") == "1") return;
            if (Environment.GetEnvironmentVariable("FAKE_FAIL_INIT") == "1")
            {
                await Send(new JsonObject { ["jsonrpc"] = "2.0", ["id"] = id?.DeepClone(),
                    ["error"] = new JsonObject { ["code"] = -32603, ["message"] = "fake init failure" } });
                return;
            }
            var proto = Environment.GetEnvironmentVariable("FAKE_PROTO") ?? (string?)msg["params"]?["protocolVersion"];
            await Send(Result(id, new JsonObject
            {
                ["protocolVersion"] = proto,
                ["capabilities"] = new JsonObject { ["tools"] = new JsonObject { ["listChanged"] = false } },
                ["serverInfo"] = new JsonObject { ["name"] = "fake", ["version"] = build },
            }));
            return;
        case "tools/list":
            await Send(Result(id, new JsonObject { ["tools"] = new JsonArray(new JsonObject { ["name"] = "echo-" + build }) }));
            return;
        case "tools/call":
            var name = (string?)msg["params"]?["name"];
            var args = msg["params"]?["arguments"];
            switch (name)
            {
                case "slow":
                    await Task.Delay((int?)args?["ms"] ?? 1000);
                    await Send(Result(id, Text("slow-done:" + build)));
                    return;
                case "env":
                    var v = Environment.GetEnvironmentVariable((string?)args?["name"] ?? "");
                    await Send(Result(id, Text(v is null ? "(unset)" : "value:" + v)));
                    return;
                case "crash":
                    Environment.Exit(3);
                    return;
                case "ask":
                    var askId = askSeq++;   // deliberately 0, 1, ... in EVERY child: ids collide across children
                    var tcs = new TaskCompletionSource<JsonNode?>();
                    lock (asks) asks[askId.ToString()] = tcs;
                    await Send(new JsonObject { ["jsonrpc"] = "2.0", ["id"] = askId, ["method"] = "roots/list" });
                    var got = await tcs.Task;
                    await Send(Result(id, Text("asked:" + build + ":" + got?["roots"]?.ToJsonString())));
                    return;
                default:
                    await Send(Result(id, Text("echo:" + build)));
                    return;
            }
        case null when id is not null:
            TaskCompletionSource<JsonNode?>? waiter;
            lock (asks) asks.Remove(id.ToJsonString(), out waiter);
            waiter?.TrySetResult(msg["result"]);
            return;
        default:
            if (id is not null) await Send(Result(id, new JsonObject()));
            return;
    }
}

var running = new List<Task>();
string? line;
while ((line = await stdin.ReadLineAsync()) is not null)
{
    if (JsonNode.Parse(line) is not JsonObject m) continue;
    if ((string?)m["method"] == "tools/call" && (string?)m["params"]?["name"] == "stop-reading")
    {
        // A HUNG child: answers this call, then never reads stdin again (and never exits on EOF,
        // which it can no longer see). The front's writes to it fill the pipe and then block.
        await Send(Result(m["id"], Text("stopped-reading:" + build)));
        await Task.Delay(Timeout.Infinite);
    }
    running.Add(Task.Run(() => Handle(m)));
}
// stdin EOF: like the SDK's single-session host, stop -- after finishing what is in hand.
await Task.WhenAll(running);
return 0;
