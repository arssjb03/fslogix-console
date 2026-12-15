using System.Globalization;
using System.Text;
using FslxPortal.Auth;
using FslxPortal.Components;
using FslxPortal.Data;
using Microsoft.AspNetCore.Authentication;
using Microsoft.AspNetCore.Authorization;

var builder = WebApplication.CreateBuilder(args);

// ---------- configuration ----------
builder.Services.Configure<PortalOptions>(o =>
{
    o.WorkspaceId = builder.Configuration["LogAnalytics:WorkspaceId"];
    o.StaleDays = builder.Configuration.GetValue("Thresholds:StaleDays", 90);
    o.OversizedGB = builder.Configuration.GetValue("Thresholds:OversizedGB", 25);
    o.CacheSeconds = builder.Configuration.GetValue("Cache:Seconds", 60);
});

builder.Services.AddMemoryCache();
if (string.IsNullOrWhiteSpace(builder.Configuration["LogAnalytics:WorkspaceId"]))
    builder.Services.AddSingleton<IPortalData, DemoPortalData>();   // no workspace -> demo data
else
    builder.Services.AddSingleton<IPortalData, LogAnalyticsPortalData>();

// ---------- auth: Entra sign-in via App Service Easy Auth + app roles ----------
builder.Services.AddAuthentication(EasyAuthHandler.SchemeName)
    .AddScheme<AuthenticationSchemeOptions, EasyAuthHandler>(EasyAuthHandler.SchemeName, null);

builder.Services.AddAuthorizationBuilder()
    .AddPolicy("Reader", p => p.RequireRole(EasyAuthHandler.ReaderRole, EasyAuthHandler.OperatorRole))
    .SetFallbackPolicy(new AuthorizationPolicyBuilder().RequireRole(EasyAuthHandler.ReaderRole, EasyAuthHandler.OperatorRole).Build());

builder.Services.AddCascadingAuthenticationState();
builder.Services.AddHealthChecks();

builder.Services.AddRazorComponents()
    .AddInteractiveServerComponents();

var app = builder.Build();

if (!app.Environment.IsDevelopment())
{
    app.UseExceptionHandler("/Error", createScopeForErrors: true);
    app.UseHsts();
}

app.UseHttpsRedirection();
app.UseStaticFiles();
app.UseAuthentication();
app.UseAuthorization();
app.UseAntiforgery();

app.MapHealthChecks("/healthz").AllowAnonymous();

// ---------- CSV exports (read-only) ----------
app.MapGet("/export/{dataset}.csv", async (string dataset, IPortalData data, CancellationToken ct) =>
{
    QueryResult? result = dataset switch
    {
        "live" => await data.GetLiveAsync(ct),
        "containers" => await data.GetContainersAsync(ct),
        "exceptions" => await data.GetExceptionsAsync(ct),
        _ => null
    };
    if (result is null) return Results.NotFound();
    var csv = Csv.From(result);
    var name = $"fslogix-{dataset}-{DateTime.UtcNow:yyyyMMdd-HHmm}.csv";
    return Results.File(Encoding.UTF8.GetPreamble().Concat(Encoding.UTF8.GetBytes(csv)).ToArray(), "text/csv", name);
}).RequireAuthorization("Reader");

app.MapRazorComponents<App>()
    .AddInteractiveServerRenderMode();

app.Run();

static class Csv
{
    public static string From(QueryResult r)
    {
        var sb = new StringBuilder();
        sb.AppendLine(string.Join(",", r.Columns.Select(Escape)));
        foreach (var row in r.Rows)
            sb.AppendLine(string.Join(",", row.Select(v => Escape(Format(v)))));
        return sb.ToString();
    }

    private static string Format(object? v) => v switch
    {
        null => "",
        DateTimeOffset d => d.UtcDateTime.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture),
        DateTime d => d.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture),
        IFormattable f => f.ToString(null, CultureInfo.InvariantCulture),
        _ => v.ToString() ?? ""
    };

    private static string Escape(string s)
    {
        // Neutralise spreadsheet formula injection, then quote.
        if (s.Length > 0 && "=+-@".Contains(s[0])) s = "'" + s;
        return s.IndexOfAny([',', '"', '\n', '\r']) >= 0 ? "\"" + s.Replace("\"", "\"\"") + "\"" : s;
    }
}
