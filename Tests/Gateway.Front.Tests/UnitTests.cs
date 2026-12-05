using System.Collections;
using System.Diagnostics;
using System.Text.Json;

namespace Mcp.Gateway.Front.Tests;

public class ChildEnvironmentTests
{
    private static readonly string[] Names = ["APP_CONFIG_API_KEY", "GEMINI_API_KEY", "APP_MUTATE", "APP_OPS_KEY"];
    private static readonly string[] Gates = ["APP_MUTATE"];

    private static ChildEnvironment Env(Hashtable launch, Dictionary<string, string> user, Dictionary<string, string>? machine = null, string[]? add = null) =>
        new(launch, Names, add ?? [], n => user.GetValueOrDefault(n), n => (machine ?? []).GetValueOrDefault(n), Gates);

    [Fact]
    public void A_registered_secret_ROTATES_launch_value_equal_to_the_scope_at_launch_is_refreshed_later()
    {
        var user = new Dictionary<string, string> { ["APP_CONFIG_API_KEY"] = "v1" };
        var e = Env(new Hashtable { ["APP_CONFIG_API_KEY"] = "v1", ["PATH"] = "p" }, user);
        user["APP_CONFIG_API_KEY"] = "v2";
        var (env, rep) = e.Build(SpawnKind.Respawn);
        Assert.Equal("v2", env["APP_CONFIG_API_KEY"]);
        Assert.Equal("p", env["PATH"]);
        Assert.Equal(["APP_CONFIG_API_KEY"], rep.Reloaded);
    }

    [Fact]
    public void A_per_client_override_that_differs_from_the_scope_is_PINNED_never_replaced()
    {
        var user = new Dictionary<string, string> { ["APP_OPS_KEY"] = "user-value" };
        var e = Env(new Hashtable { ["APP_OPS_KEY"] = "project-value" }, user);
        var (env, rep) = e.Build(SpawnKind.Registered);
        Assert.Equal("project-value", env["APP_OPS_KEY"]);
        Assert.Equal(["APP_OPS_KEY"], rep.Pinned);
    }

    [Fact]
    public void The_register_marker_makes_every_launched_name_refreshable_a_stale_Desktop_block_included()
    {
        var user = new Dictionary<string, string> { ["GEMINI_API_KEY"] = "current" };
        var e = Env(new Hashtable { ["GEMINI_API_KEY"] = "stale", [ChildEnvironment.FromScopeEnv] = "1" }, user);
        Assert.Equal("current", e.Build(SpawnKind.Respawn).Env["GEMINI_API_KEY"]);
    }

    [Fact]
    public void A_name_absent_at_launch_is_never_ADDED_unless_listed_as_addable_and_Machine_is_the_fallback()
    {
        var user = new Dictionary<string, string> { ["GEMINI_API_KEY"] = "u" };
        Assert.False(Env([], user).Build(SpawnKind.Registered).Env.ContainsKey("GEMINI_API_KEY"));
        var e = Env([], [], new() { ["GEMINI_API_KEY"] = "m" }, add: ["GEMINI_API_KEY"]);
        Assert.Equal("m", e.Build(SpawnKind.Registered).Env["GEMINI_API_KEY"]);
    }

    [Fact]
    public void A_refreshable_name_gone_from_both_scopes_keeps_its_launch_value()
    {
        var user = new Dictionary<string, string> { ["APP_OPS_KEY"] = "k" };
        var e = Env(new Hashtable { ["APP_OPS_KEY"] = "k" }, user);
        user.Clear();
        var (env, rep) = e.Build(SpawnKind.Respawn);
        Assert.Equal("k", env["APP_OPS_KEY"]);
        Assert.Equal(["APP_OPS_KEY"], rep.Kept);
    }

    [Fact]
    public void A_gate_is_DISARMED_by_the_next_spawn_once_removed_from_the_scope_and_rearms_only_to_the_launch_level()
    {
        var user = new Dictionary<string, string> { ["APP_MUTATE"] = "1" };
        var e = Env(new Hashtable { ["APP_MUTATE"] = "1" }, user);
        Assert.Equal("1", e.Build(SpawnKind.Start).Env["APP_MUTATE"]);
        user.Clear();
        var (env, rep) = e.Build(SpawnKind.Respawn);
        Assert.False(env.ContainsKey("APP_MUTATE"));
        Assert.Equal(["APP_MUTATE"], rep.Unset);
        user["APP_MUTATE"] = "1";
        Assert.Equal("1", e.Build(SpawnKind.Respawn).Env["APP_MUTATE"]);
    }

    [Theory]
    [InlineData(null)]      // absent at launch
    [InlineData("0")]       // launched explicitly disarmed
    public void A_session_launched_UNARMED_is_never_armed_by_any_spawn_a_registered_swap_or_its_retry_included(string? launch)
    {
        // SECURITY (review 2026-11-14): arming the User scope and re-running register.ps1 used to
        // arm APP_MUTATE in every OPEN session through its registered swap. A retry of that
        // registration is also SpawnKind.Registered (Relay.TickAsync), so it is covered here too.
        var user = new Dictionary<string, string> { ["APP_MUTATE"] = "1" };
        var e = Env(launch is null ? [] : new Hashtable { ["APP_MUTATE"] = launch }, user, new() { ["APP_MUTATE"] = "1" });
        foreach (var kind in new[] { SpawnKind.Start, SpawnKind.Registered, SpawnKind.Registered, SpawnKind.Respawn, SpawnKind.Registered })
        {
            var (env, _) = e.Build(kind);
            Assert.False(env.ContainsKey("APP_MUTATE"), kind + " armed a gate the session was launched without");
        }
    }

    [Fact]
    public void A_session_launched_ARMED_stays_armed_across_a_registered_swap_while_the_scope_is_armed()
    {
        // The other direction: fail-closed must not mean "a swap always disarms".
        var user = new Dictionary<string, string> { ["APP_MUTATE"] = "1" };
        var e = Env(new Hashtable { ["APP_MUTATE"] = "1" }, user);
        Assert.Equal("1", e.Build(SpawnKind.Registered).Env["APP_MUTATE"]);
        user.Clear();
        var (env, rep) = e.Build(SpawnKind.Registered);
        Assert.False(env.ContainsKey("APP_MUTATE"));
        Assert.Equal(["APP_MUTATE"], rep.Unset);
        user["APP_MUTATE"] = "1";
        Assert.Equal("1", e.Build(SpawnKind.Registered).Env["APP_MUTATE"]);
    }

    [Theory]
    [InlineData("0")]
    [InlineData("false")]
    [InlineData("")]
    public void A_gate_value_that_is_not_an_arm_word_never_arms(string v)
    {
        var user = new Dictionary<string, string> { ["APP_MUTATE"] = "1" };
        var e = Env(new Hashtable { ["APP_MUTATE"] = v }, user);
        Assert.False(e.Build(SpawnKind.Respawn).Env.ContainsKey("APP_MUTATE"));
        Assert.False(ChildEnvironment.IsArmed(v));
    }

    [Fact]
    public void The_report_carries_names_only_never_a_value()
    {
        var user = new Dictionary<string, string> { ["APP_CONFIG_API_KEY"] = "s3cr3t-value", ["APP_MUTATE"] = "1" };
        var e = Env(new Hashtable { ["APP_CONFIG_API_KEY"] = "s3cr3t-value", ["APP_OPS_KEY"] = "s3cr3t-2" }, user);
        var (_, rep) = e.Build(SpawnKind.Registered);
        Assert.DoesNotContain("s3cr3t", JsonSerializer.Serialize(rep));
    }

    [Fact]
    public void The_name_lists_can_be_overridden()
    {
        Assert.Equal(["A", "B"], ChildEnvironment.NameList(n => n == ChildEnvironment.ReloadListEnv ? "A, B" : null, ChildEnvironment.ReloadListEnv, ChildEnvironment.DefaultReloadNames));
        Assert.Same(ChildEnvironment.DefaultReloadNames, ChildEnvironment.NameList(_ => null, ChildEnvironment.ReloadListEnv, ChildEnvironment.DefaultReloadNames));
        Assert.Equal(["G"], ChildEnvironment.NameList(n => n == ChildEnvironment.GateListEnv ? "G" : null, ChildEnvironment.GateListEnv, []));
    }

    [Fact]
    public void The_library_knows_no_name_a_default_config_reloads_nothing_and_arms_nothing()
    {
        Assert.Empty(new FrontConfig().ReloadNames);
        Assert.Empty(new FrontConfig().GateNames);
        Assert.Empty(ChildEnvironment.DefaultReloadNames);
        // the same name, configured as a reload name but NOT as a gate, is an ordinary name: a
        // respawn may refresh it from the scope (only a configured gate fails closed)
        var user = new Dictionary<string, string> { ["APP_MUTATE"] = "1" };
        var ordinary = new ChildEnvironment(new Hashtable { ["APP_MUTATE"] = "1" }, ["APP_MUTATE"], [],
            n => user.GetValueOrDefault(n), _ => null);
        Assert.False(ordinary.IsGate("APP_MUTATE"));
        var gated = new ChildEnvironment(new Hashtable { ["APP_MUTATE"] = "1" }, ["APP_MUTATE"], [],
            n => user.GetValueOrDefault(n), _ => null, ["APP_MUTATE"]);
        Assert.True(gated.IsGate("APP_MUTATE"));
        user["APP_MUTATE"] = "0";
        Assert.False(gated.Build(SpawnKind.Respawn).Env.ContainsKey("APP_MUTATE"));
    }
}

public class FrontInfoTests
{
    [Fact]
    public void FRONT_VERSION_txt_equals_the_compiled_version()
    {
        // The census reads the FILE, the front reports the CONSTANT: drift would hide an outdated front.
        var path = Path.Combine(AppContext.BaseDirectory, "FRONT-VERSION.txt");
        Assert.Equal(FrontInfo.Version.ToString(), File.ReadAllText(path).Trim());
    }

    [Fact]
    public void Serve_mode_is_the_flag_or_the_escape_hatch_and_the_flag_never_reaches_the_host()
    {
        Assert.True(FrontInfo.IsServeMode(["--serve"], _ => null));
        Assert.True(FrontInfo.IsServeMode([], n => n == FrontInfo.DisableEnv ? "0" : null));
        Assert.False(FrontInfo.IsServeMode([], _ => null));
        Assert.Equal(["--x=1"], FrontInfo.HostArgs(["--serve", "--x=1"]));
    }
}

public class GatewayPointerTests
{
    private static string NewDir()
    {
        var d = Path.Combine(Harness.TestRoot, "gwp-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(d);
        return d;
    }

    [Theory]
    [InlineData("live", "0123abcd")]
    [InlineData("Release", "net8.0")]
    public void Both_launch_shapes_find_bin_live_current_txt(string a, string b)
    {
        var root = Path.Combine(Harness.TestRoot, "gwp-" + Guid.NewGuid().ToString("N")[..8]);
        var baseDir = Path.Combine(root, "Gateway", "bin", a, b);
        var p = GatewayPointer.Discover(baseDir, _ => null);
        Assert.Equal(Path.Combine(root, "Gateway", "bin", "live", "current.txt"), p.PointerPath);
    }

    [Fact]
    public void Rewriting_the_same_content_moves_the_stamp()
    {
        var dir = NewDir();
        try
        {
            var dll = Path.Combine(dir, "x.dll");
            File.WriteAllText(dll, "");
            var ptr = Path.Combine(dir, "current.txt");
            File.WriteAllText(ptr, dll + "\n");
            File.SetLastWriteTimeUtc(ptr, new DateTime(2026, 11, 14, 10, 0, 0, DateTimeKind.Utc));
            var g = new GatewayPointer(ptr);
            var a = g.Read();
            File.WriteAllText(ptr, dll + "\n");
            File.SetLastWriteTimeUtc(ptr, new DateTime(2026, 11, 14, 10, 0, 5, DateTimeKind.Utc));
            var b = g.Read();
            Assert.Null(a.Error);
            Assert.NotEqual(a.Stamp, b.Stamp);
        }
        finally { Directory.Delete(dir, true); }
    }

    [Fact]
    public void The_pointer_is_read_with_full_sharing_so_a_writer_is_never_refused_and_never_refuses_it()
    {
        // ReadAllText asks FileShare.Read: it fails against an open writer, and a writer fails
        // against it -- register.ps1's write lost to a front's poll (stress run 2026-11-14).
        var dir = NewDir();
        try
        {
            var dll = Path.Combine(dir, "x.dll");
            File.WriteAllText(dll, "");
            var ptr = Path.Combine(dir, "current.txt");
            File.WriteAllText(ptr, dll + "\n");
            using (new FileStream(ptr, FileMode.Open, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete))
            {
                var r = new GatewayPointer(ptr).Read();
                Assert.Null(r.Error);
                Assert.Equal(dll, r.Dll);
            }
        }
        finally { Directory.Delete(dir, true); }
    }

    /// <summary>A pointer at <paramref name="dll"/> written at <paramref name="time"/>, and a reader of it.</summary>
    private static (string Ptr, GatewayPointer Reader) PointerAt(string dir, string dll, DateTime time)
    {
        var ptr = Path.Combine(dir, "current.txt");
        Harness.SwapPointer(ptr, dll, time);
        return (ptr, new GatewayPointer(ptr));
    }

    private static string NewDll(string dir, string name)
    {
        var dll = Path.Combine(dir, name + ".dll");
        File.WriteAllText(dll, "");
        return dll;
    }

    private static readonly DateTime TA = new(2026, 1, 1, 0, 0, 0, DateTimeKind.Utc);
    private static readonly DateTime TB = new(2026, 1, 2, 0, 0, 0, DateTimeKind.Utc);

    /// <summary>Two registrations, a.dll and b.dll, in a fresh dir; current.txt registers a.dll at TA.
    /// The body gets the pointer path, b.dll and the reader; the dir is gone afterwards.</summary>
    private static void WithPointerAtA(Action<string, string, GatewayPointer> body)
    {
        var dir = NewDir();
        try
        {
            var (a, b) = (NewDll(dir, "a"), NewDll(dir, "b"));
            var (ptr, g) = PointerAt(dir, a, TA);
            body(ptr, b, g);
        }
        finally { Directory.Delete(dir, true); }
    }

    /// <summary>
    /// A REGISTRATION LANDING MID-POLL: the whole-file swap lands after the reading
    /// took its write time and before it read the content -- placed there by the reader's seam, so
    /// it happens on every run. The reading is the registration it opened, whole: time AND dll of
    /// A. The old reader took the time by path, then opened the NEW file: "A's time | B's dll", a
    /// stamp nobody wrote, and the front swapped twice for one registration.
    /// </summary>
    [Fact]
    public void A_registration_landing_mid_poll_never_pairs_one_registrations_time_with_anothers_dll()
    {
        WithPointerAtA((ptr, b, g) =>
        {
            var landed = 0;
            g.AfterTimeTaken = () => { if (landed++ == 0) Harness.SwapPointer(ptr, b, TB); };
            var mid = g.Read();
            var next = g.Read();
            Assert.Equal(2, landed);
            Assert.Null(mid.Error);
            Assert.Equal((TA, "a.dll"), (mid.WrittenUtc, Path.GetFileName(mid.Dll)));
            Assert.Null(next.Error);
            Assert.Equal((TB, "b.dll"), (next.WrittenUtc, Path.GetFileName(next.Dll)));
        });
    }

    /// <summary>
    /// A WRITE IN PLACE LANDING MID-POLL (content, then the time, the way the test harness used to
    /// register): the reading saw the time move while it read, so it is an ERROR (read again next
    /// poll), never a stamp. The old reader returned "A's time | B's dll" as a registration.
    /// </summary>
    [Fact]
    public void A_write_in_place_landing_mid_poll_is_an_error_never_a_stamp()
    {
        WithPointerAtA((ptr, b, g) =>
        {
            var landed = 0;
            g.AfterTimeTaken = () =>
            {
                if (landed++ > 0) return;
                using (var w = new FileStream(ptr, FileMode.Open, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete))
                {
                    w.SetLength(0);
                    var bytes = System.Text.Encoding.UTF8.GetBytes(b + "\n");
                    w.Write(bytes);
                }
                File.SetLastWriteTimeUtc(ptr, TB);
            };
            var mid = g.Read();
            var next = g.Read();
            Assert.Equal(2, landed);
            Assert.Null(Path.GetFileName(mid.Dll));
            Assert.Contains("being written", mid.Error);
            Assert.Null(next.Error);
            Assert.Equal((TB, "b.dll"), (next.WrittenUtc, Path.GetFileName(next.Dll)));
        });
    }

    /// <summary>
    /// The harness registers the way gateway-pointer-write.ps1 does: whole-file, the .tmp never
    /// left behind, and current.txt is the PREVIOUS registration until the one step that swaps it.
    /// </summary>
    [Fact]
    public void The_harness_registers_whole_file_and_leaves_no_tmp()
    {
        WithPointerAtA((ptr, b, g) =>
        {
            Harness.SwapPointer(ptr, b, TB);
            var r = g.Read();
            Assert.Equal((TB, "b.dll"), (r.WrittenUtc, Path.GetFileName(r.Dll)));
            Assert.False(File.Exists(ptr + ".tmp"), "current.txt.tmp left behind");
        });
    }

    [Fact]
    public void A_pointer_to_a_missing_dll_is_an_error_not_a_swap_target()
    {
        var dir = NewDir();
        try
        {
            var ptr = Path.Combine(dir, "current.txt");
            File.WriteAllText(ptr, Path.Combine(dir, "gone", "Mcp.Gateway.dll"));
            var r = new GatewayPointer(ptr).Read();
            Assert.Null(r.Dll);
            Assert.Contains("missing DLL", r.Error);
        }
        finally { Directory.Delete(dir, true); }
    }
}

/// <summary>Telemetry housekeeping must never abort the session (review 2026-11-14, finding 1).</summary>
public sealed class StateFileTests : IDisposable
{
    private readonly List<string> _dirs = [];

    private string NewDir()
    {
        var d = Path.Combine(Harness.TestRoot, "gws-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(d);
        _dirs.Add(d);
        return d;
    }

    // Removed pass or fail (xUnit disposes after every test); the 1h sweep in Harness is the backstop.
    public void Dispose()
    {
        foreach (var d in _dirs)
        {
            try { Directory.Delete(d, true); } catch (IOException) { } catch (UnauthorizedAccessException) { }
        }
    }

    private static void WriteState(string dir, int pid, DateTime started) =>
        File.WriteAllText(Path.Combine(dir, pid + ".json"), JsonSerializer.Serialize(new FrontState { FrontPid = pid, FrontStarted = started }));

    [WindowsFact]
    public void A_leftover_file_named_for_a_protected_pid_is_pruned_not_thrown()
    {
        // Access denied is INJECTED: whether a real protected pid refuses StartTime depends on the
        // host's privileges (an elevated hosted runner reads csrss fine -- PR #508's first Windows CI
        // run), so the refusal itself cannot come from the OS portably.
        var dir = NewDir();
        WriteState(dir, 4242, DateTime.UtcNow);
        var logs = new List<string>();
        Assert.Equal(1, FrontStateFile.PruneDead(dir, logs.Add,
            _ => throw new System.ComponentModel.Win32Exception(5, "Access is denied")));
        Assert.False(File.Exists(Path.Combine(dir, "4242.json")));

        // And the real lookup on a real protected pid: refused (unelevated) or readable with a start
        // time that is not the file's (elevated), the file goes either way and nothing throws.
        var csrss = Process.GetProcessesByName("csrss");
        Assert.NotEmpty(csrss);   // the case under test exists on this host
        var pid = csrss[0].Id;
        foreach (var p in csrss) p.Dispose();
        WriteState(dir, pid, DateTime.UtcNow);
        Assert.Equal(1, FrontStateFile.PruneDead(dir, logs.Add));
        Assert.False(File.Exists(Path.Combine(dir, pid + ".json")));
    }

    [Fact]
    public void Files_for_dead_pids_reused_pids_and_corrupt_files_go_and_a_live_front_of_ours_stays()
    {
        var dir = NewDir();
        using var me = Process.GetCurrentProcess();
        var myStart = me.StartTime.ToUniversalTime();
        WriteState(dir, me.Id, myStart);                     // live, matching start: ours
        WriteState(dir, 0x7FFFFFF0, DateTime.UtcNow);         // no such pid
        File.WriteAllText(Path.Combine(dir, "12.json"), "{not json");
        var reusedDir = NewDir();
        WriteState(reusedDir, me.Id, myStart.AddHours(-3));   // same pid, other start: reused

        Assert.Equal(2, FrontStateFile.PruneDead(dir));
        Assert.True(File.Exists(Path.Combine(dir, me.Id + ".json")));
        Assert.Equal(1, FrontStateFile.PruneDead(reusedDir));
        Assert.Equal(0, FrontStateFile.PruneDead(Path.Combine(dir, "no-such-dir")));
    }

    [Fact]
    public void Opening_the_sink_on_an_unusable_dir_degrades_to_no_state_file_and_never_throws()
    {
        var dir = NewDir();
        var notADir = Path.Combine(dir, "file-not-dir");
        File.WriteAllText(notADir, "x");
        var logs = new List<string>();
        var sink = GatewayFront.OpenStateSink(notADir, logs.Add);
        sink.Write(new FrontState());
        sink.Remove();
        Assert.Contains(logs, l => l.Contains("front_unreported"));
    }
}

/// <summary>Windows-only guards: every test is a [WindowsFact], reported SKIPPED elsewhere.</summary>
[System.Runtime.Versioning.SupportedOSPlatform("windows")]
public class JobObjectTests
{
    private static Dictionary<string, string> HostEnv()
    {
        var env = new Dictionary<string, string>();
        foreach (DictionaryEntry e in Environment.GetEnvironmentVariables()) env[(string)e.Key] = (string)e.Value!;
        return env;
    }

    private static string FakeDll() => Path.Combine(AppContext.BaseDirectory, "fake-server", "Mcp.Gateway.Front.FakeServer.dll");

    [WindowsFact]   // the orphan class is a Windows one
    public async Task Closing_the_job_KILLS_the_child_as_a_hard_killed_front_would()
    {
        var log = new List<string>();
        var launcher = new ProcessChildLauncher(log.Add);
        var child = launcher.Launch(FakeDll(), HostEnv());
        using (var p = Process.GetProcessById(child.Pid)) Assert.True(JobObject.IsInAnyJob(p));
        Assert.DoesNotContain(log, l => l.Contains("NOT in a kill-on-close job"));
        launcher.Job!.CloseForTest();   // what the kernel does when the front process dies
        await child.Exited.WaitAsync(TimeSpan.FromSeconds(10));
        Assert.False(ProcessTests.Alive(child.Pid));
        await child.DisposeAsync();
    }

    [WindowsFact]
    public async Task Kill_on_close_still_works_when_the_front_itself_is_already_in_a_job()
    {
        using var me = Process.GetCurrentProcess();
        // Nesting (Windows 8+): whatever job this host was in, it is now in one more.
        Assert.True(JobObject.AssignToPlainJob(me) || JobObject.IsInAnyJob(me));
        Assert.True(JobObject.IsInAnyJob(me));
        var launcher = new ProcessChildLauncher(_ => { });
        var child = launcher.Launch(FakeDll(), HostEnv());
        launcher.Job!.CloseForTest();
        await child.Exited.WaitAsync(TimeSpan.FromSeconds(10));
        await child.DisposeAsync();
    }

    [WindowsFact]
    public void The_fronts_own_stdio_is_made_non_inheritable()
    {
        StdHandles.MakeNonInheritable();
        Assert.False(StdHandles.IsInheritable(StdHandles.Output));
    }
}
