namespace FslxPortal.Data;

/// <summary>
/// All KQL used by the portal. Each query works on the latest snapshot written by the collectors.
/// Join keys: lower-case sAMAccountName (from the FSLogix folder name / broker) + short host name.
/// </summary>
public static class Kql
{
    // ---------- shared building blocks ----------

    private const string LatestHandles = """
        let lastH = toscalar(FSLx_Handles_CL | where TimeGenerated > ago(30m) | summarize arg_max(TimeGenerated, RunId) | project RunId);
        let H = FSLx_Handles_CL
            | where TimeGenerated > ago(30m) and RunId == lastH
            | extend UserKey = tolower(UserSam),
                     HostKey = tolower(coalesce(HostName, tostring(split(ClientName, '.')[0])));
        """;

    private const string LatestSessions = """
        let lastS = toscalar(FSLx_Sessions_CL | where TimeGenerated > ago(30m) | summarize arg_max(TimeGenerated, RunId) | project RunId);
        let S = FSLx_Sessions_CL
            | where TimeGenerated > ago(30m) and RunId == lastS
            | extend UserKey = tolower(UserSam), HostKey = tolower(HostName);
        """;

    private static string LiveCore => LatestHandles + LatestSessions + """
        let SU = S | summarize SessionHosts = make_set(HostKey) by UserKey;
        let Live = H
            | join kind=leftouter (S | project UserKey, HostKey, Broker, SessionState, Pool, SessionStart = StartTime, UserUpn) on UserKey, HostKey
            | join kind=leftouter SU on UserKey
            | extend Health = case(isnotempty(Broker), "OK",
                                   array_length(SessionHosts) > 0, "Lock on other host",
                                   "Orphaned lock")
            | extend AttachedMinutes = datetime_diff('minute', now(), OpenTime)
            | project Health, Region, ContainerType, User = UserSam, UserUpn, Host = HostKey, ClientIp,
                      Broker, SessionState, Pool, OpenTime, AttachedMinutes, Path, StorageAccount, Share, UserSid;
        """;

    private static string ContainersCore(int staleDays, int oversizedGb) => $$"""
        let staleDays = {{staleDays}};
        let bigGb = {{oversizedGb}};
        let latestInv = FSLx_Inventory_CL
            | where TimeGenerated > ago(3d)
            | summarize Last = max(TimeGenerated) by StorageAccount, Share;
        let ident = FSLx_Identity_CL
            | where TimeGenerated > ago(3d)
            | summarize arg_max(TimeGenerated, *) by UserSid
            | project UserSid, Found, UserPrincipalName, DisplayName, AccountEnabled;
        let Containers = FSLx_Inventory_CL
            | where TimeGenerated > ago(3d)
            | join kind=inner latestInv on StorageAccount, Share
            | where TimeGenerated == Last
            | summarize VhdCount = countif(IsContainer),
                        SizeBytes = sumif(SizeBytes, IsContainer),
                        LastWrite = maxif(LastWriteTime, IsContainer),
                        Created = minif(CreationTime, IsContainer),
                        OtherFiles = countif(not(IsContainer)),
                        VhdFiles = make_list_if(FileName, IsContainer)
                by Region, StorageAccount, Share, ContainerType, UserFolder, UserSid, UserSam
            | join kind=leftouter ident on UserSid
            | extend SizeGB = round(todouble(SizeBytes) / 1073741824.0, 2),
                     DaysIdle = datetime_diff('day', now(), LastWrite),
                     Owner = case(isnull(Found), "Unknown",
                                  Found == false, "Not found",
                                  AccountEnabled == false, "Disabled",
                                  "Active")
            | extend FlagList = set_difference(pack_array(
                         iff(DaysIdle > staleDays, "Stale", ""),
                         iff(SizeGB > bigGb, "Oversized", ""),
                         iff(VhdCount > 1, "Duplicate VHD", ""),
                         iff(VhdCount == 0, "No container", ""),
                         iff(Owner in ("Not found", "Disabled"), strcat("Owner ", tolower(Owner)), "")),
                     dynamic([""]))
            | extend Flags = strcat_array(FlagList, ", ")
            | project Region, ContainerType, User = UserSam, UserPrincipalName, DisplayName, Owner, SizeGB, DaysIdle,
                      LastWrite, Created, VhdCount, OtherFiles, Flags, FlagList, UserFolder, StorageAccount, Share, UserSid;
        """;

    private const string FslogixErrors = """
        let Errors = Event
            | where TimeGenerated > ago(24h)
            | where Source startswith "Microsoft-FSLogix"
            | where EventLevelName == "Error"
            | summarize Count = count(), LastSeen = max(TimeGenerated), Sample = take_any(RenderedDescription)
                by Computer, EventID, Source;
        """;

    // ---------- page queries ----------

    public static string Live => LiveCore + "Live | order by Health desc, Region asc, User asc";

    public static string SessionsWithoutHandle => LatestHandles + LatestSessions + """
        S
        | join kind=leftanti (H | where ContainerType == "Profile" | distinct UserKey) on UserKey
        | project Broker, User = UserSam, UserUpn, Host = HostKey, SessionState, Pool, StartTime
        | order by Broker asc, User asc
        """;

    public static string Containers(int staleDays, int oversizedGb) =>
        ContainersCore(staleDays, oversizedGb) + "Containers | project-away FlagList | order by SizeGB desc";

    public static string Exceptions(int staleDays, int oversizedGb) =>
        LiveCore + ContainersCore(staleDays, oversizedGb) + FslogixErrors + """
        union
          (Live | where Health != "OK"
                | project Severity = "High", Category = Health, Subject = User, Region,
                          Detail = strcat(Path, " locked by ", coalesce(Host, ClientIp), " since ", format_datetime(OpenTime, 'yyyy-MM-dd HH:mm'), " UTC"),
                          LastSeen = now()),
          (Errors | project Severity = "High", Category = strcat("FSLogix error ", tostring(EventID)), Subject = Computer, Region = "",
                            Detail = strcat(Count, "x in 24h: ", substring(Sample, 0, 200)), LastSeen),
          (Containers | mv-expand Flag = FlagList to typeof(string)
                      | project Severity = case(Flag in ("Duplicate VHD", "Owner not found", "Owner disabled", "Oversized"), "Medium", "Low"),
                                Category = Flag, Subject = User, Region,
                                Detail = strcat(ContainerType, " ", StorageAccount, "/", Share, "/", UserFolder, " · ", SizeGB, " GB · idle ", DaysIdle, " d"),
                                LastSeen = LastWrite)
        | extend SevOrder = case(Severity == "High", 1, Severity == "Medium", 2, 3)
        | order by SevOrder asc, Category asc, Subject asc
        | project-away SevOrder
        """;

    public static string OverviewKpis(int staleDays, int oversizedGb) =>
        LiveCore + ContainersCore(staleDays, oversizedGb) + FslogixErrors + """
        print AttachedNow = toscalar(Live | count),
              OrphanedLocks = toscalar(Live | where Health != "OK" | count),
              FslogixErrors24h = toscalar(Errors | summarize sum(Count)),
              TotalContainers = toscalar(Containers | where VhdCount > 0 | count),
              TotalGB = toscalar(Containers | summarize round(sum(SizeGB), 0)),
              StaleContainers = toscalar(Containers | where FlagList has "Stale" | count)
        """;

    public static string OverviewByRegion(int staleDays, int oversizedGb) =>
        LiveCore + ContainersCore(staleDays, oversizedGb) + """
        let attached = Live | summarize Attached = count(), Citrix = countif(Broker == "CitrixDaaS"), AVD = countif(Broker == "AVD"),
                                        Orphaned = countif(Health != "OK") by Region;
        Containers
        | summarize Containers = countif(VhdCount > 0), SizeGB = round(sum(SizeGB), 0), Stale = countif(FlagList has "Stale") by Region
        | join kind=fullouter attached on Region
        | project Region = coalesce(Region, Region1), Attached = coalesce(Attached, 0), Citrix = coalesce(Citrix, 0), AVD = coalesce(AVD, 0),
                  Orphaned = coalesce(Orphaned, 0), Containers = coalesce(Containers, 0), SizeGB = coalesce(SizeGB, 0.0), Stale = coalesce(Stale, 0)
        | order by Region asc
        """;

    public static string TopLargest(int staleDays, int oversizedGb) =>
        ContainersCore(staleDays, oversizedGb) + """
        Containers | top 10 by SizeGB desc | project User, Region, ContainerType, SizeGB, DaysIdle, Owner
        """;

    // ---------- user drill-down (term is escaped by LogsQueryClient.CreateQuery) ----------

    public static string UserFilter(string escapedTerm) =>
        $"| where User =~ {escapedTerm} or UserSid =~ {escapedTerm} or UserPrincipalName =~ {escapedTerm}";

    public static string UserLiveFilter(string escapedTerm) =>
        $"| where User =~ {escapedTerm} or UserSid =~ {escapedTerm} or UserUpn =~ {escapedTerm}";

    public static string UserEvents(string escapedTerm) => $$"""
        Event
        | where TimeGenerated > ago(7d)
        | where Source startswith "Microsoft-FSLogix"
        | where RenderedDescription has {{escapedTerm}}
        | project TimeGenerated, Computer, Level = EventLevelName, EventID, Message = substring(RenderedDescription, 0, 400)
        | order by TimeGenerated desc
        | take 200
        """;

    public static string UserSizeTrend(string escapedTerm) => $$"""
        FSLx_Inventory_CL
        | where TimeGenerated > ago(180d) and IsContainer
        | where UserSam =~ {{escapedTerm}} or UserSid =~ {{escapedTerm}}
        | summarize SizeGB = round(max(SizeBytes) / 1073741824.0, 2) by Day = startofday(TimeGenerated), FileName
        | order by Day asc
        """;
}
