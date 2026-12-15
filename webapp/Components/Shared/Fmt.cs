using System.Globalization;

namespace FslxPortal.Components.Shared;

public static class Fmt
{
    public static string Cell(object? v) => v switch
    {
        null => "",
        DateTimeOffset d => d.UtcDateTime.ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture),
        DateTime d => d.ToString("yyyy-MM-dd HH:mm", CultureInfo.InvariantCulture),
        double d => d.ToString("#,0.##", CultureInfo.InvariantCulture),
        decimal d => d.ToString("#,0.##", CultureInfo.InvariantCulture),
        float d => d.ToString("#,0.##", CultureInfo.InvariantCulture),
        long l => l.ToString("#,0", CultureInfo.InvariantCulture),
        int i => i.ToString("#,0", CultureInfo.InvariantCulture),
        bool b => b ? "Yes" : "No",
        _ => v.ToString() ?? ""
    };

    /// <summary>CSS class for status-like values so problems stand out.</summary>
    public static string Badge(string column, object? v)
    {
        var s = v?.ToString() ?? "";
        return column switch
        {
            "Health" => s == "OK" ? "badge ok" : "badge bad",
            "Severity" => s switch { "High" => "badge bad", "Medium" => "badge warn", _ => "badge info" },
            "Owner" => s switch { "Active" => "badge ok", "Unknown" => "badge info", _ => "badge bad" },
            "Flags" => string.IsNullOrEmpty(s) ? "" : "badge warn",
            _ => ""
        };
    }

    public static int Compare(object? a, object? b) => (a, b) switch
    {
        (null, null) => 0,
        (null, _) => -1,
        (_, null) => 1,
        (IComparable x, _) when a.GetType() == b.GetType() => x.CompareTo(b),
        _ => string.Compare(Cell(a), Cell(b), StringComparison.OrdinalIgnoreCase)
    };
}

public sealed record Col(string Name, string? Title = null, bool UserLink = false);
