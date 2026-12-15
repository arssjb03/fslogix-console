using Azure.Identity;
using Azure.Monitor.Query;
using Azure.Monitor.Query.Models;
using Microsoft.Extensions.Caching.Memory;
using Microsoft.Extensions.Options;

namespace FslxPortal.Data;

public sealed class PortalOptions
{
    public string? WorkspaceId { get; set; }
    public int StaleDays { get; set; } = 90;
    public int OversizedGB { get; set; } = 25;
    public int CacheSeconds { get; set; } = 60;
}

/// <summary>Generic tabular result so one grid component can render every page.</summary>
public sealed class QueryResult
{
    public List<string> Columns { get; } = new();
    public List<object?[]> Rows { get; } = new();
    public DateTimeOffset RetrievedAt { get; init; } = DateTimeOffset.UtcNow;
    public string? Error { get; init; }

    public int Index(string column) => Columns.FindIndex(c => string.Equals(c, column, StringComparison.OrdinalIgnoreCase));

    public object? Value(object?[] row, string column)
    {
        var i = Index(column);
        return i < 0 ? null : row[i];
    }

    public static QueryResult Failed(string error) => new() { Error = error };
}

public sealed record OverviewData(QueryResult Kpis, QueryResult ByRegion, QueryResult TopLargest);

public sealed record UserDetail(string Term, QueryResult Live, QueryResult Containers, QueryResult Events, QueryResult SizeTrend);

public interface IPortalData
{
    bool IsDemo { get; }
    PortalOptions Options { get; }
    Task<OverviewData> GetOverviewAsync(CancellationToken ct = default);
    Task<QueryResult> GetLiveAsync(CancellationToken ct = default);
    Task<QueryResult> GetSessionsWithoutHandleAsync(CancellationToken ct = default);
    Task<QueryResult> GetContainersAsync(CancellationToken ct = default);
    Task<QueryResult> GetExceptionsAsync(CancellationToken ct = default);
    Task<UserDetail> GetUserAsync(string term, CancellationToken ct = default);
}

/// <summary>Reads everything from Log Analytics with the web app's managed identity (read-only).</summary>
public sealed class LogAnalyticsPortalData : IPortalData
{
    private readonly LogsQueryClient _client;
    private readonly IMemoryCache _cache;
    private readonly ILogger<LogAnalyticsPortalData> _log;

    public LogAnalyticsPortalData(IOptions<PortalOptions> options, IMemoryCache cache, ILogger<LogAnalyticsPortalData> log)
    {
        Options = options.Value;
        _cache = cache;
        _log = log;
        _client = new LogsQueryClient(new DefaultAzureCredential());
    }

    public bool IsDemo => false;
    public PortalOptions Options { get; }

    private int Stale => Options.StaleDays;
    private int Big => Options.OversizedGB;

    public async Task<OverviewData> GetOverviewAsync(CancellationToken ct = default)
    {
        var kpis = RunCachedAsync("kpis", Kql.OverviewKpis(Stale, Big), ct);
        var region = RunCachedAsync("region", Kql.OverviewByRegion(Stale, Big), ct);
        var top = RunCachedAsync("top", Kql.TopLargest(Stale, Big), ct);
        await Task.WhenAll(kpis, region, top);
        return new OverviewData(kpis.Result, region.Result, top.Result);
    }

    public Task<QueryResult> GetLiveAsync(CancellationToken ct = default) => RunCachedAsync("live", Kql.Live, ct);

    public Task<QueryResult> GetSessionsWithoutHandleAsync(CancellationToken ct = default) =>
        RunCachedAsync("nohandle", Kql.SessionsWithoutHandle, ct);

    public Task<QueryResult> GetContainersAsync(CancellationToken ct = default) =>
        RunCachedAsync("containers", Kql.Containers(Stale, Big), ct);

    public Task<QueryResult> GetExceptionsAsync(CancellationToken ct = default) =>
        RunCachedAsync("exceptions", Kql.Exceptions(Stale, Big), ct);

    public async Task<UserDetail> GetUserAsync(string term, CancellationToken ct = default)
    {
        term = term.Trim();
        // CreateQuery escapes the interpolated value as a KQL string literal (no injection).
        var lit = LogsQueryClient.CreateQuery($"{term}");

        var live = RunAsync(Kql.Live.Replace("Live | order by", $"Live {Kql.UserLiveFilter(lit)} | order by"), ct);
        var containers = RunAsync(Kql.Containers(Stale, Big).Replace("Containers | project-away", $"Containers {Kql.UserFilter(lit)} | project-away"), ct);
        var events = RunAsync(Kql.UserEvents(lit), ct, TimeSpan.FromDays(7));
        var trend = RunAsync(Kql.UserSizeTrend(lit), ct, TimeSpan.FromDays(180));
        await Task.WhenAll(live, containers, events, trend);
        return new UserDetail(term, live.Result, containers.Result, events.Result, trend.Result);
    }

    private Task<QueryResult> RunCachedAsync(string key, string query, CancellationToken ct) =>
        _cache.GetOrCreateAsync(key, entry =>
        {
            entry.AbsoluteExpirationRelativeToNow = TimeSpan.FromSeconds(Options.CacheSeconds);
            return RunAsync(query, ct);
        })!;

    private async Task<QueryResult> RunAsync(string query, CancellationToken ct, TimeSpan? range = null)
    {
        try
        {
            var resp = await _client.QueryWorkspaceAsync(
                Options.WorkspaceId!, query, new QueryTimeRange(range ?? TimeSpan.FromDays(3)),
                new LogsQueryOptions { ServerTimeout = TimeSpan.FromSeconds(60) }, ct);
            return ToResult(resp.Value.Table);
        }
        catch (Exception ex)
        {
            _log.LogError(ex, "Log Analytics query failed");
            return QueryResult.Failed("Query failed — see app logs. " + ex.Message.Split('\n')[0]);
        }
    }

    private static QueryResult ToResult(LogsTable table)
    {
        var r = new QueryResult();
        r.Columns.AddRange(table.Columns.Select(c => c.Name));
        foreach (var row in table.Rows)
        {
            var values = new object?[table.Columns.Count];
            for (var i = 0; i < values.Length; i++)
            {
                values[i] = row[i] switch
                {
                    BinaryData b => b.ToString(),
                    var v => v
                };
            }
            r.Rows.Add(values);
        }
        return r;
    }
}
