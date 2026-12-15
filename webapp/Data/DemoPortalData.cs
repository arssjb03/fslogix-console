namespace FslxPortal.Data;

/// <summary>
/// Synthetic data used when no workspace is configured (local development and demos).
/// Shapes match the KQL projections in <see cref="Kql"/>.
/// </summary>
public sealed class DemoPortalData : IPortalData
{
    private static readonly string[] Regions = ["eastus2", "westeurope", "southeastasia"];
    private readonly List<object?[]> _live = new();
    private readonly List<object?[]> _containers = new();
    private readonly List<object?[]> _noHandle = new();

    private static readonly string[] LiveCols =
        ["Health", "Region", "ContainerType", "User", "UserUpn", "Host", "ClientIp", "Broker", "SessionState", "Pool",
         "OpenTime", "AttachedMinutes", "Path", "StorageAccount", "Share", "UserSid"];

    private static readonly string[] ContainerCols =
        ["Region", "ContainerType", "User", "UserPrincipalName", "DisplayName", "Owner", "SizeGB", "DaysIdle", "LastWrite",
         "Created", "VhdCount", "OtherFiles", "Flags", "UserFolder", "StorageAccount", "Share", "UserSid"];

    public DemoPortalData(Microsoft.Extensions.Options.IOptions<PortalOptions> options)
    {
        Options = options.Value;
        var rnd = new Random(42);
        var now = DateTimeOffset.UtcNow;

        for (var i = 1; i <= 240; i++)
        {
            var region = Regions[i % 3];
            var sam = $"user{i:000}";
            var sid = $"S-1-5-21-1004336348-1177238915-682003330-{10000 + i}";
            var acct = $"stfslx{region[..3]}01";
            var size = Math.Round(rnd.NextDouble() * (i % 17 == 0 ? 40 : 12) + 0.3, 2);
            var idle = i % 9 == 0 ? rnd.Next(91, 400) : rnd.Next(0, 30);
            var owner = i % 23 == 0 ? "Not found" : i % 31 == 0 ? "Disabled" : "Active";
            var vhd = i % 41 == 0 ? 2 : 1;
            var flags = new List<string>();
            if (idle > Options.StaleDays) flags.Add("Stale");
            if (size > Options.OversizedGB) flags.Add("Oversized");
            if (vhd > 1) flags.Add("Duplicate VHD");
            if (owner != "Active") flags.Add("Owner " + owner.ToLower());

            foreach (var type in new[] { "Profile", "ODFC" })
            {
                var s = type == "ODFC" ? Math.Round(size * 1.6, 2) : size;
                _containers.Add([region, type, sam, $"{sam}@contoso.com", $"Demo User {i}", owner, s, idle,
                    now.AddDays(-idle), now.AddDays(-rnd.Next(200, 900)), vhd, rnd.Next(0, 3),
                    string.Join(", ", flags), $"{sid}_{sam}", acct, type == "Profile" ? "profiles" : "odfc", sid]);
            }

            if (idle < 30 && i % 4 != 0)
            {
                var broker = i % 4 == 0 ? "AVD" : "CitrixDaaS";
                var host = $"vda-{region[..3]}-{rnd.Next(1, 40):00}";
                var health = i % 19 == 0 ? "Orphaned lock" : i % 25 == 0 ? "Lock on other host" : "OK";
                var open = now.AddMinutes(-rnd.Next(5, 480));
                foreach (var type in new[] { "Profile", "ODFC" })
                {
                    _live.Add([health, region, type, sam, $"{sam}@contoso.com", host, $"10.{i % 3 + 10}.4.{rnd.Next(10, 250)}",
                        health == "Orphaned lock" ? null : broker, health == "Orphaned lock" ? null : "Active",
                        health == "Orphaned lock" ? null : (broker == "AVD" ? "hp-avd-prod" : "DG-Win11-Std"),
                        open, (long)(now - open).TotalMinutes, $"{sid}_{sam}/{type}_{sam}.VHDX", acct,
                        type == "Profile" ? "profiles" : "odfc", sid]);
                }
            }
        }
        _noHandle.Add(["CitrixDaaS", "user777", "user777@contoso.com", "vda-wes-12", "Active", "DG-Win11-Std", now.AddMinutes(-42)]);
        _noHandle.Add(["AVD", "user778", "user778@contoso.com", "avd-eas-03", "Disconnected", "hp-avd-prod", now.AddMinutes(-190)]);
    }

    public bool IsDemo => true;
    public PortalOptions Options { get; }

    private static QueryResult Make(IEnumerable<string> cols, IEnumerable<object?[]> rows)
    {
        var r = new QueryResult();
        r.Columns.AddRange(cols);
        r.Rows.AddRange(rows);
        return r;
    }

    public Task<QueryResult> GetLiveAsync(CancellationToken ct = default) =>
        Task.FromResult(Make(LiveCols, _live.OrderBy(r => (string)r[0]! == "OK").ThenBy(r => r[1])));

    public Task<QueryResult> GetSessionsWithoutHandleAsync(CancellationToken ct = default) =>
        Task.FromResult(Make(["Broker", "User", "UserUpn", "Host", "SessionState", "Pool", "StartTime"], _noHandle));

    public Task<QueryResult> GetContainersAsync(CancellationToken ct = default) =>
        Task.FromResult(Make(ContainerCols, _containers.OrderByDescending(r => (double)r[6]!)));

    public Task<QueryResult> GetExceptionsAsync(CancellationToken ct = default)
    {
        var rows = new List<object?[]>();
        foreach (var l in _live.Where(r => (string)r[0]! != "OK"))
            rows.Add(["High", l[0], l[3], l[1], $"{l[12]} locked by {l[5]}", DateTimeOffset.UtcNow]);
        rows.Add(["High", "FSLogix error 26", "vda-wes-07", "", "3x in 24h: Failed to attach VHD. The process cannot access the file because it is being used by another process.", DateTimeOffset.UtcNow.AddMinutes(-33)]);
        foreach (var c in _containers.Where(r => !string.IsNullOrEmpty((string?)r[12])))
            foreach (var f in ((string)c[12]!).Split(", "))
                rows.Add([f is "Stale" ? "Low" : "Medium", f, c[2], c[0], $"{c[1]} {c[14]}/{c[15]}/{c[13]} · {c[6]} GB · idle {c[7]} d", c[8]]);
        var order = new Dictionary<string, int> { ["High"] = 1, ["Medium"] = 2, ["Low"] = 3 };
        return Task.FromResult(Make(["Severity", "Category", "Subject", "Region", "Detail", "LastSeen"],
            rows.OrderBy(r => order[(string)r[0]!]).ThenBy(r => r[1])));
    }

    public async Task<OverviewData> GetOverviewAsync(CancellationToken ct = default)
    {
        var live = (await GetLiveAsync(ct)).Rows;
        var withVhd = _containers.Where(c => (int)c[10]! > 0).ToList();
        var kpis = Make(["AttachedNow", "OrphanedLocks", "FslogixErrors24h", "TotalContainers", "TotalGB", "StaleContainers"],
            [[(long)live.Count, (long)live.Count(r => (string)r[0]! != "OK"), 3L, (long)withVhd.Count,
              Math.Round(withVhd.Sum(c => (double)c[6]!)), (long)_containers.Count(c => ((string)c[12]!).Contains("Stale"))]]);

        var byRegion = Make(["Region", "Attached", "Citrix", "AVD", "Orphaned", "Containers", "SizeGB", "Stale"],
            Regions.Select(reg => new object?[]
            {
                reg,
                (long)live.Count(r => (string)r[1]! == reg),
                (long)live.Count(r => (string)r[1]! == reg && (string?)r[7] == "CitrixDaaS"),
                (long)live.Count(r => (string)r[1]! == reg && (string?)r[7] == "AVD"),
                (long)live.Count(r => (string)r[1]! == reg && (string)r[0]! != "OK"),
                (long)_containers.Count(c => (string)c[0]! == reg),
                Math.Round(_containers.Where(c => (string)c[0]! == reg).Sum(c => (double)c[6]!)),
                (long)_containers.Count(c => (string)c[0]! == reg && ((string)c[12]!).Contains("Stale"))
            }));

        var top = Make(["User", "Region", "ContainerType", "SizeGB", "DaysIdle", "Owner"],
            _containers.OrderByDescending(c => (double)c[6]!).Take(10).Select(c => new object?[] { c[2], c[0], c[1], c[6], c[7], c[5] }));

        return new OverviewData(kpis, byRegion, top);
    }

    public async Task<UserDetail> GetUserAsync(string term, CancellationToken ct = default)
    {
        bool Match(object?[] r, int userIdx, int upnIdx, int sidIdx) =>
            string.Equals((string?)r[userIdx], term, StringComparison.OrdinalIgnoreCase) ||
            string.Equals((string?)r[upnIdx], term, StringComparison.OrdinalIgnoreCase) ||
            string.Equals((string?)r[sidIdx], term, StringComparison.OrdinalIgnoreCase);

        var live = Make(LiveCols, _live.Where(r => Match(r, 3, 4, 15)));
        var containers = Make(ContainerCols, _containers.Where(r => Match(r, 2, 3, 16)));
        var now = DateTimeOffset.UtcNow;
        var events = Make(["TimeGenerated", "Computer", "Level", "EventID", "Message"],
            containers.Rows.Count == 0 ? [] :
            [
                [now.AddMinutes(-50), "vda-wes-11", "Information", 25, $"Profile container attached for {term}"],
                [now.AddDays(-1), "vda-wes-04", "Information", 26, $"Profile container detached for {term}"]
            ]);
        var trend = Make(["Day", "FileName", "SizeGB"],
            containers.Rows.Count == 0 ? [] :
            Enumerable.Range(0, 30).Select(d => new object?[]
                { now.Date.AddDays(-29 + d), $"Profile_{term}.VHDX", Math.Round(4 + d * 0.05, 2) }));
        await Task.CompletedTask;
        return new UserDetail(term, live, containers, events, trend);
    }
}
