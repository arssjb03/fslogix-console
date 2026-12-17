/* ============================================================================
   FSLogix Console - Azure SQL schema v1.0
   Target: Azure SQL Database (S1), Entra-only authentication.

   What lives here : everything the collectors and the portal write.
   What does not   : raw VDA telemetry and FSLogix events. The Azure Monitor Agent
                     can only deliver those to Log Analytics.

   All times are UTC. Run once on an empty database.
   Release 1 is read-only: the action tables exist but every action type is disabled.
   Release 2 switches on CloseHandle, Reset and Restore. Release 3 switches on Archive.
   ============================================================================ */
SET ANSI_NULLS ON; SET QUOTED_IDENTIFIER ON;
GO
CREATE SCHEMA cfg;
GO
CREATE SCHEMA inv;
GO
CREATE SCHEMA ops;
GO

/* ---------------------------------------------------------------- settings -- */
CREATE TABLE cfg.Setting (
    Name        varchar(50)    NOT NULL CONSTRAINT PK_Setting PRIMARY KEY,
    Value       nvarchar(200)  NOT NULL,
    Note        nvarchar(300)  NULL
);
INSERT cfg.Setting (Name, Value, Note) VALUES
 ('StaleDays',           '90', 'No write for this many days = Stale'),
 ('OversizedGB',         '25', 'VHDX file size above this = Oversized'),
 ('LowFreePct',          '10', 'Free space inside the VHDX below this = Low free space'),
 ('SlowLoadSeconds',     '30', 'FSLogix loadProfile time above this = Slow profile load'),
 ('OpenAfterHits',       '2',  'Reconcile runs that must agree before a lock is raised'),
 ('CloseAfterMisses',    '2',  'Reconcile runs without the finding before it is closed'),
 ('MinCoveragePct',      '90', 'Below this agent coverage a region raises no new lock exceptions'),
 ('MaxHeartbeatAgeMin',  '10', 'Above this median heartbeat age a region raises no new lock exceptions'),
 ('MinSilentVdas',       '2',  'A region is held back for low coverage only when at least this many VDAs are silent'),
 ('GoneAfterMisses',     '2',  'Complete inventory runs without the file before it is marked Gone'),
 ('ActionsTestUsersOnly','1',  'Release 2: 1 = actions run only for the users in cfg.TestUser. Set to 0 when testing is signed off'),
 ('FlagOutsideChanges',  '0',  'Release 2: 1 = raise an exception when a container is reset or removed outside the console'),
 ('OutsideChangeDays',   '7',  'How long such an exception stays open');

/* F2.8: the only users an action may touch while ActionsTestUsersOnly is 1. Maintained by a database administrator. */
CREATE TABLE cfg.TestUser (
    UserSid     varchar(184)   NOT NULL CONSTRAINT PK_TestUser PRIMARY KEY,
    Note        nvarchar(200)  NOT NULL
);

/* One row per class of data, so audit can be changed without touching the rest. */
CREATE TABLE cfg.Retention (
    DataClass   varchar(30)    NOT NULL CONSTRAINT PK_Retention PRIMARY KEY,
    KeepDays    int            NOT NULL CONSTRAINT CK_Retention_Days CHECK (KeepDays BETWEEN 1 AND 3650),
    Note        nvarchar(300)  NULL
);
INSERT cfg.Retention (DataClass, KeepDays, Note) VALUES
 ('History',   30, 'Daily sizes, job runs, closed exceptions, hosts and containers that are gone'),
 ('Audit',    180, 'Actions and audit events. An action and its events expire together, after the last event'),
 ('Quarantine', 7, 'How long a reset or archived container can be restored before it is deleted');

CREATE TABLE cfg.StorageShare (
    ShareId         int IDENTITY   NOT NULL CONSTRAINT PK_StorageShare PRIMARY KEY,
    Region          varchar(30)    NOT NULL,
    StorageAccount  varchar(24)    NOT NULL,
    ShareName       varchar(63)    NOT NULL,
    ContainerType   varchar(10)    NOT NULL CONSTRAINT CK_Share_Type CHECK (ContainerType IN ('Profile','ODFC')),
    InScope         bit            NOT NULL CONSTRAINT DF_Share_InScope DEFAULT 1,
    CONSTRAINT UQ_StorageShare UNIQUE (StorageAccount, ShareName)
);

/* --------------------------------------------------- current state (inv) ---- */
CREATE TABLE inv.Owner (
    UserSid     varchar(184)   NOT NULL CONSTRAINT PK_Owner PRIMARY KEY,
    Domain      nvarchar(64)   NULL,
    Sam         nvarchar(64)   NULL,
    Upn         nvarchar(256)  NULL,
    DisplayName nvarchar(256)  NULL,
    Status      varchar(10)    NOT NULL CONSTRAINT CK_Owner_Status CHECK (Status IN ('Enabled','Disabled','NotFound','Unknown')),
    CheckedUtc  datetime2(0)   NOT NULL
);
CREATE INDEX IX_Owner_Sam ON inv.Owner (Sam) INCLUDE (DisplayName);

CREATE TABLE inv.Container (
    ContainerId bigint IDENTITY NOT NULL CONSTRAINT PK_Container PRIMARY KEY,
    ShareId     int            NOT NULL CONSTRAINT FK_Container_Share REFERENCES cfg.StorageShare,
    RelPath     nvarchar(400)  NOT NULL,       -- lower case, forward slashes, share-relative
    UserSid     varchar(184)   NULL,           -- no FK: inventory may see a SID before identity does
    SizeBytes   bigint         NOT NULL,
    CreatedUtc  datetime2(0)   NULL,
    LastWriteUtc datetime2(0)  NOT NULL,
    VhdCount    int            NOT NULL CONSTRAINT DF_Container_Vhd DEFAULT 1,   -- VHD(X) files in the same user folder
    State       varchar(12)    NOT NULL CONSTRAINT DF_Container_State DEFAULT 'Active'
                               CONSTRAINT CK_Container_State CHECK (State IN ('Active','Quarantined','Gone')),
    MissedRuns  int            NOT NULL CONSTRAINT DF_Container_Missed DEFAULT 0,
    FirstSeenUtc datetime2(0)  NOT NULL,
    LastSeenUtc datetime2(0)   NOT NULL,
    OutsideChange varchar(10)  NULL CONSTRAINT CK_Container_Outside CHECK (OutsideChange IN ('Replaced','Removed')),  -- F2.9: changed without a console action
    OutsideChangeUtc datetime2(0) NULL,        -- when inventory noticed it
    CONSTRAINT UQ_Container UNIQUE (ShareId, RelPath)
);
CREATE INDEX IX_Container_Sid ON inv.Container (UserSid);
CREATE INDEX IX_Container_LastWrite ON inv.Container (State, LastWriteUtc) INCLUDE (SizeBytes, UserSid, ShareId);

CREATE TABLE inv.ContainerDaily (
    ContainerId bigint         NOT NULL CONSTRAINT FK_Daily_Container REFERENCES inv.Container ON DELETE CASCADE,
    DayUtc      date           NOT NULL,
    SizeBytes   bigint         NOT NULL,
    CONSTRAINT PK_ContainerDaily PRIMARY KEY (ContainerId, DayUtc)
);
CREATE INDEX IX_Daily_Day ON inv.ContainerDaily (DayUtc) INCLUDE (SizeBytes);

/* F1.2: every open lock as fn-reconcile last saw it. Replaced per share on every run, so it holds no history. */
CREATE TABLE inv.Lock (
    ShareId     int            NOT NULL CONSTRAINT FK_Lock_Share REFERENCES cfg.StorageShare,
    RelPath     nvarchar(400)  NOT NULL,
    ClientIp    varchar(45)    NOT NULL,
    UserSid     varchar(184)   NULL,
    HostName    varchar(64)    NULL,           -- NULL = the address does not belong to a known VDA
    PowerState  varchar(20)    NULL,
    OpenedUtc   datetime2(0)   NOT NULL,       -- oldest handle
    Handles     int            NOT NULL,
    Health      varchar(30)    NOT NULL,       -- OK, SIGNING_IN, NOT_VERIFIED (no agent on that VDA yet), IGNORED or an exception class
    CheckedUtc  datetime2(0)   NOT NULL,
    CONSTRAINT PK_Lock PRIMARY KEY (ShareId, RelPath, ClientIp)
);
CREATE INDEX IX_Lock_Sid ON inv.Lock (UserSid);

CREATE TABLE inv.Host (                        -- Citrix VDAs seen running (Resource Graph + heartbeat)
    HostName    varchar(64)    NOT NULL CONSTRAINT PK_Host PRIMARY KEY,
    Region      varchar(30)    NOT NULL,
    Catalog     nvarchar(128)  NULL,
    PowerState  varchar(20)    NULL,
    Ips         varchar(400)   NULL,           -- last known addresses: proves that a lock came from a VDA that is now deleted
    AgentVersion varchar(30)   NULL,
    ImageVersion nvarchar(64)  NULL,
    LastHeartbeatUtc datetime2(0) NULL,
    LastExpectedUtc  datetime2(0) NOT NULL
);

CREATE TABLE inv.JobRun (
    RunId       uniqueidentifier NOT NULL,
    ShareId     int            NOT NULL CONSTRAINT DF_JobRun_Share DEFAULT 0,    -- 0 = not per share
    Job         varchar(30)    NOT NULL,
    StartedUtc  datetime2(0)   NOT NULL,
    FinishedUtc datetime2(0)   NULL,
    Status      varchar(15)    NOT NULL CONSTRAINT CK_JobRun_Status CHECK (Status IN ('Running','Ok','Partial','Indeterminate','Failed')),
    Metrics     nvarchar(max)  NULL CONSTRAINT CK_JobRun_Json CHECK (Metrics IS NULL OR ISJSON(Metrics) = 1),
    CONSTRAINT PK_JobRun PRIMARY KEY (RunId, ShareId)
);
CREATE INDEX IX_JobRun_Started ON inv.JobRun (StartedUtc);

CREATE TABLE inv.Exception (
    ExceptionId bigint IDENTITY(1001,1) NOT NULL CONSTRAINT PK_Exception PRIMARY KEY,
    Class       varchar(30)    NOT NULL,
    Severity    varchar(6)     NOT NULL CONSTRAINT CK_Exc_Sev CHECK (Severity IN ('High','Medium','Low')),
    DedupeKey   varchar(64)    NOT NULL,       -- hash of class + path or host + SID, built by the collector
    Source      varchar(20)    NOT NULL,       -- job that owns it: only that job can close it
    Scope       varchar(60)    NOT NULL,       -- region or share covered by a run, so one region never closes another's
    State       varchar(8)     NOT NULL CONSTRAINT CK_Exc_State CHECK (State IN ('Pending','Open','Closed')),
    UserSid     varchar(184)   NULL,
    ContainerId bigint         NULL,
    HostName    varchar(64)    NULL,
    Hits        int            NOT NULL,
    Misses      int            NOT NULL CONSTRAINT DF_Exc_Misses DEFAULT 0,
    FirstSeenUtc datetime2(0)  NOT NULL,
    LastSeenUtc datetime2(0)   NOT NULL,
    OpenedUtc   datetime2(0)   NULL,
    ClosedUtc   datetime2(0)   NULL,
    Evidence    nvarchar(max)  NULL CONSTRAINT CK_Exc_Json CHECK (Evidence IS NULL OR ISJSON(Evidence) = 1)
);
CREATE UNIQUE INDEX UX_Exception_Active ON inv.Exception (Source, Scope, DedupeKey) WHERE State <> 'Closed';
CREATE INDEX IX_Exception_State ON inv.Exception (State, ClosedUtc) INCLUDE (Severity, Class);
GO

/* ------------------------------------------------- actions and audit (ops) -- */
CREATE TABLE ops.ActionType (
    ActionType    varchar(20)  NOT NULL CONSTRAINT PK_ActionType PRIMARY KEY,
    Enabled       bit          NOT NULL CONSTRAINT DF_AT_Enabled DEFAULT 0,      -- the Release 2 and 3 switch
    NeedsApproval bit          NOT NULL,
    NeedsTicket   bit          NOT NULL,
    ExpiresMinutes int         NOT NULL,       -- an old request must not run against a changed world
    Note          nvarchar(200) NULL
);
INSERT ops.ActionType (ActionType, Enabled, NeedsApproval, NeedsTicket, ExpiresMinutes, Note) VALUES
 ('CloseHandle', 0, 0, 1,   15, 'Close the open handles on one container. Cannot be undone'),
 ('Reset',       0, 0, 1,   15, 'Move the container to quarantine so a new one is created at next sign-in'),
 ('Archive',     0, 1, 1, 1440, 'Move a stale or leaver container to quarantine'),
 ('Restore',     0, 0, 1,   60, 'Put a quarantined container back');

CREATE TABLE ops.Action (
    ActionId      uniqueidentifier NOT NULL CONSTRAINT PK_Action PRIMARY KEY NONCLUSTERED,  -- made by the portal: the idempotency key
    ActionType    varchar(20)   NOT NULL CONSTRAINT FK_Action_Type REFERENCES ops.ActionType,
    Status        varchar(16)   NOT NULL CONSTRAINT CK_Action_Status
                  CHECK (Status IN ('AwaitingApproval','Queued','Running','Succeeded','Failed','Refused','Rejected','Expired')),
    ContainerId   bigint        NOT NULL,      -- no FK: the action outlives the container row
    QuarantineId  bigint        NULL,          -- Restore only: which copy to put back
    ExceptionId   bigint        NULL,
    Target        nvarchar(max) NOT NULL CONSTRAINT CK_Action_Json CHECK (ISJSON(Target) = 1),  -- account, share, path, owner, size as seen by the operator
    Reason        nvarchar(500) NOT NULL CONSTRAINT CK_Action_Reason CHECK (LEN(Reason) >= 10),
    Ticket        varchar(40)   NULL,
    RequestedBy   nvarchar(256) NOT NULL,      -- UPN
    RequestedByOid uniqueidentifier NOT NULL,
    RequestedUtc  datetime2(3)  NOT NULL,
    ExpiresUtc    datetime2(3)  NOT NULL,
    ApprovedBy    nvarchar(256) NULL,
    ApprovedUtc   datetime2(3)  NULL,
    Attempts      int           NOT NULL CONSTRAINT DF_Action_Attempts DEFAULT 0,
    LeaseUntilUtc datetime2(3)  NULL,
    FinishedUtc   datetime2(3)  NULL,
    ResultMessage nvarchar(1000) NULL
);
CREATE CLUSTERED INDEX CX_Action ON ops.Action (RequestedUtc);
/* Two operators cannot act on the same container at once. */
CREATE UNIQUE INDEX UX_Action_OnePerContainer ON ops.Action (ContainerId)
    WHERE Status IN ('AwaitingApproval','Queued','Running');

CREATE TABLE ops.Quarantine (
    QuarantineId  bigint IDENTITY NOT NULL CONSTRAINT PK_Quarantine PRIMARY KEY,
    ActionId      uniqueidentifier NOT NULL,
    ContainerId   bigint        NOT NULL,
    ShareId       int           NOT NULL,
    OriginalPath  nvarchar(400) NOT NULL,
    QuarantinePath nvarchar(400) NOT NULL,
    SizeBytes     bigint        NOT NULL,
    State         varchar(10)   NOT NULL CONSTRAINT CK_Q_State CHECK (State IN ('Held','Restored','Deleted')),
    HeldUtc       datetime2(0)  NOT NULL,
    DeleteAfterUtc datetime2(0) NOT NULL,
    ClosedUtc     datetime2(0)  NULL
);
CREATE INDEX IX_Quarantine_Due ON ops.Quarantine (State, DeleteAfterUtc);
CREATE INDEX IX_Quarantine_Action ON ops.Quarantine (ActionId);

CREATE TABLE ops.AuditEvent (
    AuditId     bigint IDENTITY NOT NULL CONSTRAINT PK_AuditEvent PRIMARY KEY,
    EventUtc    datetime2(3)   NOT NULL CONSTRAINT DF_Audit_Utc DEFAULT SYSUTCDATETIME(),
    EventType   varchar(30)    NOT NULL,       -- Export, SettingChanged, ActionRequested, ActionApproved, ... , Purge
    Actor       nvarchar(256)  NOT NULL,       -- UPN, or the job name
    ActorOid    uniqueidentifier NULL,
    ActionId    uniqueidentifier NULL,
    Target      nvarchar(1000) NULL,           -- readable on its own, after everything it points to is gone
    Outcome     varchar(20)    NOT NULL,
    Detail      nvarchar(max)  NULL CONSTRAINT CK_Audit_Json CHECK (Detail IS NULL OR ISJSON(Detail) = 1),
    DbLogin     sysname        NOT NULL CONSTRAINT DF_Audit_Login DEFAULT ORIGINAL_LOGIN()
);
CREATE INDEX IX_Audit_Utc ON ops.AuditEvent (EventUtc);
CREATE INDEX IX_Audit_Action ON ops.AuditEvent (ActionId) WHERE ActionId IS NOT NULL;
GO

/* ============================================================ collectors ==== */

/* Daily inventory of one share. @Rows: [{relPath,sid,size,created,lastWrite,vhdCount}]
   @NowUtc is when the listing STARTED, so a container quarantined meanwhile is not brought back to life. */
CREATE PROCEDURE inv.SaveInventory
    @RunId uniqueidentifier, @ShareId int, @Complete bit, @Rows nvarchar(max), @NowUtc datetime2(0) = NULL
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    SET @NowUtc = COALESCE(@NowUtc, SYSUTCDATETIME());

    SELECT relPath, sid, size, created, lastWrite, COALESCE(vhdCount, 1) AS vhdCount
    INTO #r
    FROM OPENJSON(@Rows) WITH (relPath nvarchar(400), sid varchar(184), size bigint,
                               created datetime2(0), lastWrite datetime2(0), vhdCount int);

    /* An empty "complete" listing is a broken listing, never an empty share. */
    IF @Complete = 1 AND NOT EXISTS (SELECT 1 FROM #r)
       AND EXISTS (SELECT 1 FROM inv.Container WHERE ShareId = @ShareId AND State = 'Active')
        THROW 50010, 'Inventory listed no containers on a share that had some. Run ignored.', 1;

    BEGIN TRAN;
        /* A newer creation time at the same path = the container was replaced. If the console did it, there is a quarantine
           row since the last listing. Otherwise somebody did it outside the console. */
        UPDATE c SET SizeBytes = r.size, LastWriteUtc = r.lastWrite, CreatedUtc = r.created, UserSid = r.sid,
                     VhdCount = r.vhdCount, State = 'Active', MissedRuns = 0, LastSeenUtc = @NowUtc,
                     OutsideChange    = CASE WHEN x.replaced = 1 THEN 'Replaced' WHEN c.State = 'Gone' THEN NULL ELSE c.OutsideChange END,
                     OutsideChangeUtc = CASE WHEN x.replaced = 1 THEN @NowUtc    WHEN c.State = 'Gone' THEN NULL ELSE c.OutsideChangeUtc END
        FROM inv.Container c JOIN #r r ON r.relPath = c.RelPath
        CROSS APPLY (SELECT IIF(r.created > c.CreatedUtc AND NOT EXISTS (SELECT 1 FROM ops.Quarantine q
                                WHERE q.ContainerId = c.ContainerId AND q.HeldUtc >= c.LastSeenUtc), 1, 0) AS replaced) x
        WHERE c.ShareId = @ShareId
          AND NOT EXISTS (SELECT 1 FROM ops.Quarantine q WHERE q.ContainerId = c.ContainerId AND q.State = 'Held' AND q.HeldUtc >= @NowUtc);

        INSERT inv.Container (ShareId, RelPath, UserSid, SizeBytes, CreatedUtc, LastWriteUtc, VhdCount, FirstSeenUtc, LastSeenUtc)
        SELECT @ShareId, r.relPath, r.sid, r.size, r.created, r.lastWrite, r.vhdCount, @NowUtc, @NowUtc
        FROM #r r WHERE NOT EXISTS (SELECT 1 FROM inv.Container c WHERE c.ShareId = @ShareId AND c.RelPath = r.relPath);

        /* Only a complete listing may say that a file is missing. */
        IF @Complete = 1
        BEGIN
            DECLARE @gone int = (SELECT CAST(Value AS int) FROM cfg.Setting WHERE Name = 'GoneAfterMisses');
            UPDATE c SET MissedRuns = MissedRuns + 1,
                         State = CASE WHEN MissedRuns + 1 >= @gone THEN 'Gone' ELSE State END,
                         OutsideChange    = CASE WHEN MissedRuns + 1 >= @gone THEN 'Removed' ELSE OutsideChange END,
                         OutsideChangeUtc = CASE WHEN MissedRuns + 1 >= @gone THEN @NowUtc   ELSE OutsideChangeUtc END
            FROM inv.Container c
            WHERE c.ShareId = @ShareId AND c.State = 'Active'
              AND NOT EXISTS (SELECT 1 FROM #r r WHERE r.relPath = c.RelPath);
        END

        DECLARE @day date = CAST(@NowUtc AS date);
        UPDATE d SET SizeBytes = c.SizeBytes
        FROM inv.ContainerDaily d JOIN inv.Container c ON c.ContainerId = d.ContainerId
             JOIN #r r ON r.relPath = c.RelPath
        WHERE c.ShareId = @ShareId AND d.DayUtc = @day;
        INSERT inv.ContainerDaily (ContainerId, DayUtc, SizeBytes)
        SELECT c.ContainerId, @day, c.SizeBytes
        FROM inv.Container c JOIN #r r ON r.relPath = c.RelPath
        WHERE c.ShareId = @ShareId
          AND NOT EXISTS (SELECT 1 FROM inv.ContainerDaily d WHERE d.ContainerId = c.ContainerId AND d.DayUtc = @day);
    COMMIT;
END
GO

/* Findings of one run for one scope. Opens after n hits, closes after n misses.
   @GateOpen = 0 (data late or incomplete): nothing is opened and nothing is closed.
   @Findings: [{key,class,severity,sid,shareId,relPath,host,needsHits,evidence}] - needsHits 1 opens at once. */
CREATE PROCEDURE inv.SaveFindings
    @Source varchar(20), @Scope varchar(60), @GateOpen bit, @Findings nvarchar(max), @NowUtc datetime2(0) = NULL,
    @CloseAfter int = NULL                     -- daily jobs close at once, 15-minute jobs wait for a second run
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    SET @NowUtc = COALESCE(@NowUtc, SYSUTCDATETIME());
    IF @GateOpen = 0 RETURN;

    DECLARE @hits int = (SELECT CAST(Value AS int) FROM cfg.Setting WHERE Name = 'OpenAfterHits'),
            @miss int = COALESCE(@CloseAfter, (SELECT CAST(Value AS int) FROM cfg.Setting WHERE Name = 'CloseAfterMisses'));

    SELECT j.[key] AS k, j.class, j.severity, j.sid, c.ContainerId + 0 AS containerId, j.host, COALESCE(j.needsHits, @hits) AS needs, j.evidence
    INTO #f
    FROM OPENJSON(@Findings) WITH ([key] varchar(64), class varchar(30), severity varchar(6), sid varchar(184), shareId int,
                                   relPath nvarchar(400), host varchar(64), needsHits int, evidence nvarchar(max) AS JSON) j
    LEFT JOIN inv.Container c ON c.ShareId = j.shareId AND c.RelPath = j.relPath;

    BEGIN TRAN;
        UPDATE e SET Hits = e.Hits + 1, Misses = 0, LastSeenUtc = @NowUtc, Evidence = f.evidence, Severity = f.severity,
                     State = CASE WHEN e.State = 'Pending' AND e.Hits + 1 >= f.needs THEN 'Open' ELSE e.State END,
                     OpenedUtc = CASE WHEN e.State = 'Pending' AND e.Hits + 1 >= f.needs THEN @NowUtc ELSE e.OpenedUtc END
        FROM inv.Exception e JOIN #f f ON f.k = e.DedupeKey
        WHERE e.Source = @Source AND e.Scope = @Scope AND e.State <> 'Closed';

        /* A finding that was only pending disappears without a trace; an open one is closed and kept. */
        DELETE e FROM inv.Exception e
        WHERE e.Source = @Source AND e.Scope = @Scope AND e.State = 'Pending'
          AND NOT EXISTS (SELECT 1 FROM #f f WHERE f.k = e.DedupeKey);
        UPDATE e SET Misses = Misses + 1,
                     State = CASE WHEN Misses + 1 >= @miss THEN 'Closed' ELSE State END,
                     ClosedUtc = CASE WHEN Misses + 1 >= @miss THEN @NowUtc END
        FROM inv.Exception e
        WHERE e.Source = @Source AND e.Scope = @Scope AND e.State = 'Open'
          AND NOT EXISTS (SELECT 1 FROM #f f WHERE f.k = e.DedupeKey);

        INSERT inv.Exception (Class, Severity, DedupeKey, Source, Scope, State, UserSid, ContainerId, HostName, Hits,
                              FirstSeenUtc, LastSeenUtc, OpenedUtc, Evidence)
        SELECT f.class, f.severity, f.k, @Source, @Scope, CASE WHEN f.needs <= 1 THEN 'Open' ELSE 'Pending' END,
               f.sid, f.containerId, f.host, 1, @NowUtc, @NowUtc, CASE WHEN f.needs <= 1 THEN @NowUtc END, f.evidence
        FROM #f f
        WHERE NOT EXISTS (SELECT 1 FROM inv.Exception e WHERE e.Source = @Source AND e.Scope = @Scope
                                                          AND e.DedupeKey = f.k AND e.State <> 'Closed');
    COMMIT;
END
GO

/* Findings that follow from the inventory itself: stale, oversized, duplicate, owner disabled or not found,
   and (Release 2) changed outside the console. One share. */
CREATE PROCEDURE inv.RefreshInventoryFindings @ShareId int, @NowUtc datetime2(0) = NULL
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    SET @NowUtc = COALESCE(@NowUtc, SYSUTCDATETIME());
    DECLARE @stale int = (SELECT CAST(Value AS int) FROM cfg.Setting WHERE Name = 'StaleDays'),
            @big bigint = (SELECT CAST(Value AS bigint) * 1073741824 FROM cfg.Setting WHERE Name = 'OversizedGB'),
            @outside datetime2(0) = CASE WHEN (SELECT Value FROM cfg.Setting WHERE Name = 'FlagOutsideChanges') = '1'
                                         THEN DATEADD(day, -(SELECT CAST(Value AS int) FROM cfg.Setting WHERE Name = 'OutsideChangeDays'), @NowUtc) END,
            @scope varchar(60) = CONCAT('share:', @ShareId), @json nvarchar(max);
    SET @json = COALESCE((
        SELECT CONCAT(x.class, ':', c.ContainerId) AS [key], x.class, x.severity, c.UserSid AS sid, c.ShareId AS shareId, c.RelPath AS relPath,
               1 AS needsHits,
               JSON_QUERY((SELECT c.SizeBytes AS sizeBytes, c.LastWriteUtc AS lastWrite, c.VhdCount AS vhdFiles, o.Status AS owner,
                                  c.OutsideChange AS outsideChange, c.OutsideChangeUtc AS noticedUtc
                           FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)) AS evidence
        FROM inv.Container c LEFT JOIN inv.Owner o ON o.UserSid = c.UserSid
        CROSS APPLY (VALUES ('CHANGED_OUTSIDE', 'Medium', IIF(c.OutsideChangeUtc > @outside, 1, 0)),
                            ('STALE', 'Low', IIF(c.LastWriteUtc < DATEADD(day, -@stale, @NowUtc), 1, 0)),
                            ('OVERSIZED', 'Medium', IIF(c.SizeBytes > @big, 1, 0)),
                            ('DUPLICATE_VHD', 'Medium', IIF(c.VhdCount > 1, 1, 0)),
                            ('OWNER_DISABLED', 'Medium', IIF(o.Status = 'Disabled', 1, 0)),
                            ('OWNER_NOT_FOUND', 'Medium', IIF(o.Status = 'NotFound', 1, 0))) x (class, severity, hit)
        WHERE c.ShareId = @ShareId AND x.hit = 1 AND (c.State = 'Active' OR (c.State = 'Gone' AND x.class = 'CHANGED_OUTSIDE'))
        FOR JSON PATH), N'[]');
    EXEC inv.SaveFindings 'inventory', @scope, 1, @json, @NowUtc, 1;
END
GO

/* Running VDAs seen by fn-reconcile. @Rows: [{host,region,catalog,power,ips,agent,image,lastHb}] */
CREATE PROCEDURE inv.SaveHosts @Rows nvarchar(max), @NowUtc datetime2(0) = NULL
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    SET @NowUtc = COALESCE(@NowUtc, SYSUTCDATETIME());
    SELECT * INTO #h FROM OPENJSON(@Rows) WITH (host varchar(64), region varchar(30), catalog nvarchar(128), power varchar(20), ips varchar(400),
                                               agent varchar(30), image nvarchar(64), lastHb datetime2(0));
    BEGIN TRAN;
        UPDATE t SET Region = h.region, Catalog = h.catalog, PowerState = h.power, Ips = COALESCE(h.ips, t.Ips), AgentVersion = COALESCE(h.agent, t.AgentVersion),
                     ImageVersion = COALESCE(h.image, t.ImageVersion), LastHeartbeatUtc = COALESCE(h.lastHb, t.LastHeartbeatUtc), LastExpectedUtc = @NowUtc
        FROM inv.Host t JOIN #h h ON h.host = t.HostName;
        INSERT inv.Host (HostName, Region, Catalog, PowerState, Ips, AgentVersion, ImageVersion, LastHeartbeatUtc, LastExpectedUtc)
        SELECT host, region, catalog, power, ips, agent, image, lastHb, @NowUtc FROM #h h WHERE NOT EXISTS (SELECT 1 FROM inv.Host t WHERE t.HostName = h.host);
    COMMIT;
END
GO

/* The open locks on one share, as just listed. @Rows: [{relPath,ip,sid,host,power,opened,handles,health}] */
CREATE PROCEDURE inv.SaveLocks @ShareId int, @Rows nvarchar(max), @NowUtc datetime2(0) = NULL
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    SET @NowUtc = COALESCE(@NowUtc, SYSUTCDATETIME());
    BEGIN TRAN;
        DELETE inv.Lock WHERE ShareId = @ShareId;
        INSERT inv.Lock (ShareId, RelPath, ClientIp, UserSid, HostName, PowerState, OpenedUtc, Handles, Health, CheckedUtc)
        SELECT @ShareId, relPath, ip, sid, host, power, opened, handles, health, @NowUtc
        FROM OPENJSON(@Rows) WITH (relPath nvarchar(400), ip varchar(45), sid varchar(184), host varchar(64), power varchar(20),
                                   opened datetime2(0), handles int, health varchar(30));
    COMMIT;
END
GO

/* @Rows: [{sid,domain,sam,upn,name,status}]. A failed lookup ("Unknown") never replaces what was known in the last 7 days. */
CREATE PROCEDURE inv.SaveOwners @Rows nvarchar(max), @NowUtc datetime2(0) = NULL
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    SET @NowUtc = COALESCE(@NowUtc, SYSUTCDATETIME());
    SELECT * INTO #o FROM OPENJSON(@Rows) WITH (sid varchar(184), domain nvarchar(64), sam nvarchar(64), upn nvarchar(256), name nvarchar(256), status varchar(10));
    BEGIN TRAN;
        UPDATE t SET Domain = COALESCE(o.domain, t.Domain), Sam = COALESCE(o.sam, t.Sam), Upn = COALESCE(o.upn, t.Upn),
                     DisplayName = COALESCE(o.name, t.DisplayName), Status = o.status, CheckedUtc = @NowUtc
        FROM inv.Owner t JOIN #o o ON o.sid = t.UserSid
        WHERE o.status <> 'Unknown' OR t.Status = 'Unknown' OR t.CheckedUtc < DATEADD(day, -7, @NowUtc);
        INSERT inv.Owner (UserSid, Domain, Sam, Upn, DisplayName, Status, CheckedUtc)
        SELECT sid, domain, sam, upn, name, status, @NowUtc FROM #o o WHERE NOT EXISTS (SELECT 1 FROM inv.Owner t WHERE t.UserSid = o.sid);
    COMMIT;
END
GO

CREATE PROCEDURE inv.SaveJobRun
    @RunId uniqueidentifier, @ShareId int, @Job varchar(30), @StartedUtc datetime2(0), @Status varchar(15), @Metrics nvarchar(max) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE inv.JobRun SET FinishedUtc = SYSUTCDATETIME(), Status = @Status, Metrics = @Metrics WHERE RunId = @RunId AND ShareId = @ShareId;
    IF @@ROWCOUNT = 0
        INSERT inv.JobRun (RunId, ShareId, Job, StartedUtc, FinishedUtc, Status, Metrics)
        VALUES (@RunId, @ShareId, @Job, @StartedUtc, SYSUTCDATETIME(), @Status, @Metrics);
END
GO

/* ================================================================ portal ==== */

/* Exports and setting changes. Called before the file is returned: no audit row, no file. */
CREATE PROCEDURE ops.WriteAudit
    @EventType varchar(30), @Actor nvarchar(256), @ActorOid uniqueidentifier, @Target nvarchar(1000),
    @Outcome varchar(20), @Detail nvarchar(max) = NULL
AS
BEGIN
    SET NOCOUNT ON;
    IF @EventType NOT IN ('Export', 'SettingChanged')
        THROW 50020, 'Action events are written by the action procedures only.', 1;
    INSERT ops.AuditEvent (EventType, Actor, ActorOid, Target, Outcome, Detail)
    VALUES (@EventType, @Actor, @ActorOid, @Target, @Outcome, @Detail);
END
GO

/* F2.8. Anything but an explicit 0 keeps the limit on, so a missing or mistyped setting is safe. */
CREATE FUNCTION ops.ActionAllowed (@ContainerId bigint) RETURNS bit
AS
BEGIN
    RETURN CASE WHEN (SELECT Value FROM cfg.Setting WHERE Name = 'ActionsTestUsersOnly') = '0' THEN 1
                WHEN EXISTS (SELECT 1 FROM inv.Container c JOIN cfg.TestUser t ON t.UserSid = c.UserSid WHERE c.ContainerId = @ContainerId) THEN 1
                ELSE 0 END;
END
GO

CREATE PROCEDURE ops.RequestAction
    @ActionId uniqueidentifier, @ActionType varchar(20), @ContainerId bigint, @ExceptionId bigint = NULL,
    @QuarantineId bigint = NULL, @Reason nvarchar(500), @Ticket varchar(40) = NULL, @Actor nvarchar(256), @ActorOid uniqueidentifier
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;

    /* Same id again (double click, retry): return what already happened, do nothing new. */
    IF EXISTS (SELECT 1 FROM ops.Action WHERE ActionId = @ActionId)
    BEGIN SELECT ActionId, Status, ResultMessage FROM ops.Action WHERE ActionId = @ActionId; RETURN; END

    DECLARE @enabled bit, @appr bit, @tick bit, @exp int;
    SELECT @enabled = Enabled, @appr = NeedsApproval, @tick = NeedsTicket, @exp = ExpiresMinutes
    FROM ops.ActionType WHERE ActionType = @ActionType;
    IF COALESCE(@enabled, 0) = 0 THROW 50030, 'This action is not enabled.', 1;
    IF @tick = 1 AND NULLIF(LTRIM(RTRIM(@Ticket)), '') IS NULL THROW 50031, 'A ticket number is required.', 1;
    IF ops.ActionAllowed(@ContainerId) = 0 THROW 50037, 'Actions are limited to named test users until testing is signed off.', 1;

    DECLARE @target nvarchar(max), @label nvarchar(1000), @now datetime2(3) = SYSUTCDATETIME();
    /* After a reset the user may already have a new container at the same path. Reset that one first, then restore. */
    IF @ActionType = 'Restore' AND NOT EXISTS (SELECT 1 FROM ops.Quarantine WHERE QuarantineId = @QuarantineId
                                               AND ContainerId = @ContainerId AND State = 'Held' AND DeleteAfterUtc > @now)
        THROW 50035, 'There is no copy left to restore.', 1;
    SELECT @target = (SELECT s.StorageAccount AS account, s.ShareName AS share, c.RelPath AS path, c.UserSid AS sid,
                             o.DisplayName AS owner, c.SizeBytes AS size, c.LastWriteUtc AS lastWrite,
                             (SELECT QuarantinePath FROM ops.Quarantine WHERE QuarantineId = @QuarantineId) AS restoreFrom
                      FOR JSON PATH, WITHOUT_ARRAY_WRAPPER),
           @label = CONCAT(s.StorageAccount, '/', s.ShareName, '/', c.RelPath)
    FROM inv.Container c JOIN cfg.StorageShare s ON s.ShareId = c.ShareId LEFT JOIN inv.Owner o ON o.UserSid = c.UserSid
    WHERE c.ContainerId = @ContainerId AND s.InScope = 1
      AND c.State = CASE WHEN @ActionType = 'Restore' THEN 'Quarantined' ELSE 'Active' END;
    /* Friendly message. UX_Action_OnePerContainer still decides if two requests arrive in the same instant. */
    IF EXISTS (SELECT 1 FROM ops.Action WHERE ContainerId = @ContainerId AND Status IN ('AwaitingApproval','Queued','Running'))
        THROW 50036, 'Another action is already open on this container.', 1;
    IF @target IS NULL THROW 50032, 'The container is not in a state that allows this action.', 1;

    BEGIN TRAN;
        INSERT ops.Action (ActionId, ActionType, Status, ContainerId, QuarantineId, ExceptionId, Target, Reason, Ticket,
                           RequestedBy, RequestedByOid, RequestedUtc, ExpiresUtc)
        VALUES (@ActionId, @ActionType, CASE WHEN @appr = 1 THEN 'AwaitingApproval' ELSE 'Queued' END, @ContainerId, @QuarantineId, @ExceptionId,
                @target, @Reason, @Ticket, @Actor, @ActorOid, @now, DATEADD(minute, @exp, @now));
        INSERT ops.AuditEvent (EventUtc, EventType, Actor, ActorOid, ActionId, Target, Outcome, Detail)
        VALUES (@now, 'ActionRequested', @Actor, @ActorOid, @ActionId, @label, 'Accepted',
                (SELECT @ActionType AS action, @Reason AS reason, @Ticket AS ticket FOR JSON PATH, WITHOUT_ARRAY_WRAPPER));
    COMMIT;
    SELECT ActionId, Status, ResultMessage FROM ops.Action WHERE ActionId = @ActionId;
END
GO

CREATE PROCEDURE ops.DecideAction
    @ActionId uniqueidentifier, @Approve bit, @Actor nvarchar(256), @ActorOid uniqueidentifier
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    IF EXISTS (SELECT 1 FROM ops.Action WHERE ActionId = @ActionId AND RequestedByOid = @ActorOid)
        THROW 50033, 'The person who asked for an action cannot approve it.', 1;
    DECLARE @now datetime2(3) = SYSUTCDATETIME(), @label nvarchar(1000);
    BEGIN TRAN;
        UPDATE ops.Action
        SET Status = CASE WHEN @Approve = 1 THEN 'Queued' ELSE 'Rejected' END, ApprovedBy = @Actor, ApprovedUtc = @now,
            FinishedUtc = CASE WHEN @Approve = 0 THEN @now END,
            @label = CONCAT(JSON_VALUE(Target,'$.account'), '/', JSON_VALUE(Target,'$.share'), '/', JSON_VALUE(Target,'$.path'))
        WHERE ActionId = @ActionId AND Status = 'AwaitingApproval' AND ExpiresUtc > @now;
        IF @@ROWCOUNT = 0 BEGIN; ROLLBACK; THROW 50034, 'The action is not waiting for approval.', 1; END
        INSERT ops.AuditEvent (EventUtc, EventType, Actor, ActorOid, ActionId, Target, Outcome)
        VALUES (@now, CASE WHEN @Approve = 1 THEN 'ActionApproved' ELSE 'ActionRejected' END, @Actor, @ActorOid, @ActionId, @label, 'Recorded');
    COMMIT;
END
GO

/* ============================================== action worker (Release 2) == */

/* Take one queued action under a 5-minute lease. Parallel workers skip each other's rows.
   A worker that died is picked up again when its lease ends, at most 3 times. */
CREATE PROCEDURE ops.ClaimAction
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    DECLARE @now datetime2(3) = SYSUTCDATETIME();
    DECLARE @x TABLE (ActionId uniqueidentifier, Status varchar(16), Target nvarchar(max), ActionType varchar(20), ContainerId bigint);

    BEGIN TRAN;
        UPDATE ops.Action SET Status = CASE WHEN Status = 'Running' THEN 'Failed' ELSE 'Expired' END, FinishedUtc = @now, LeaseUntilUtc = NULL,
               ResultMessage = CASE WHEN Status = 'Running' THEN N'Worker stopped three times. Check the container by hand.'
                                    ELSE N'Not run in time. Ask again if it is still needed.' END
        OUTPUT inserted.ActionId, inserted.Status, inserted.Target, inserted.ActionType, inserted.ContainerId INTO @x
        WHERE (Status IN ('AwaitingApproval','Queued') AND ExpiresUtc <= @now)
           OR (Status = 'Running' AND LeaseUntilUtc < @now AND Attempts >= 3);
        INSERT ops.AuditEvent (EventUtc, EventType, Actor, ActionId, Target, Outcome)
        SELECT @now, 'ActionFinished', 'fn-actions', ActionId,
               CONCAT(JSON_VALUE(Target,'$.account'), '/', JSON_VALUE(Target,'$.share'), '/', JSON_VALUE(Target,'$.path')), Status FROM @x;
        DELETE @x;

        /* Asked again here, so a request that got in earlier cannot reach a real user. */
        UPDATE ops.Action SET Status = 'Refused', FinishedUtc = @now, LeaseUntilUtc = NULL,
               ResultMessage = N'Actions are limited to named test users until testing is signed off.'
        OUTPUT inserted.ActionId, inserted.Status, inserted.Target, inserted.ActionType, inserted.ContainerId INTO @x
        WHERE Status = 'Queued' AND ops.ActionAllowed(ContainerId) = 0;
        INSERT ops.AuditEvent (EventUtc, EventType, Actor, ActionId, Target, Outcome)
        SELECT @now, 'ActionFinished', 'fn-actions', ActionId,
               CONCAT(JSON_VALUE(Target,'$.account'), '/', JSON_VALUE(Target,'$.share'), '/', JSON_VALUE(Target,'$.path')), Status FROM @x;
        DELETE @x;

        WITH n AS (
            SELECT TOP (1) * FROM ops.Action WITH (ROWLOCK, UPDLOCK, READPAST)
            WHERE Status = 'Queued' OR (Status = 'Running' AND LeaseUntilUtc < @now)
            ORDER BY RequestedUtc)
        UPDATE n SET Status = 'Running', Attempts = Attempts + 1, LeaseUntilUtc = DATEADD(minute, 5, @now)
        OUTPUT inserted.ActionId, inserted.Status, inserted.Target, inserted.ActionType, inserted.ContainerId INTO @x;
        INSERT ops.AuditEvent (EventUtc, EventType, Actor, ActionId, Target, Outcome)
        SELECT @now, 'ActionStarted', 'fn-actions', ActionId,
               CONCAT(JSON_VALUE(Target,'$.account'), '/', JSON_VALUE(Target,'$.share'), '/', JSON_VALUE(Target,'$.path')), 'Running' FROM @x;
    COMMIT;
    SELECT ActionId, ActionType, ContainerId, Target FROM @x;
END
GO

/* Refused = the live pre-check failed (container in use again, data late, handle changed). */
CREATE PROCEDURE ops.FinishAction
    @ActionId uniqueidentifier, @Status varchar(16), @Message nvarchar(1000), @Detail nvarchar(max) = NULL,
    @QuarantinePath nvarchar(400) = NULL
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    IF @Status NOT IN ('Succeeded','Failed','Refused') THROW 50040, 'Unknown result.', 1;
    DECLARE @now datetime2(3) = SYSUTCDATETIME(), @type varchar(20), @cid bigint, @qid bigint, @label nvarchar(1000);
    SELECT @type = ActionType, @cid = ContainerId, @qid = QuarantineId,
           @label = CONCAT(JSON_VALUE(Target,'$.account'), '/', JSON_VALUE(Target,'$.share'), '/', JSON_VALUE(Target,'$.path'))
    FROM ops.Action WHERE ActionId = @ActionId;
    IF @Status = 'Succeeded' AND @type IN ('Reset','Archive') AND @QuarantinePath IS NULL
        THROW 50041, 'A reset or archive must say where the container was moved.', 1;

    BEGIN TRAN;
        UPDATE ops.Action SET Status = @Status, FinishedUtc = @now, LeaseUntilUtc = NULL, ResultMessage = @Message
        WHERE ActionId = @ActionId AND Status = 'Running';
        IF @@ROWCOUNT = 0 BEGIN; ROLLBACK; THROW 50042, 'The action is not running.', 1; END

        IF @Status = 'Succeeded' AND @type IN ('Reset','Archive')
        BEGIN
            INSERT ops.Quarantine (ActionId, ContainerId, ShareId, OriginalPath, QuarantinePath, SizeBytes, State, HeldUtc, DeleteAfterUtc)
            SELECT @ActionId, ContainerId, ShareId, RelPath, @QuarantinePath, SizeBytes, 'Held', @now,
                   DATEADD(day, (SELECT KeepDays FROM cfg.Retention WHERE DataClass = 'Quarantine'), @now)
            FROM inv.Container WHERE ContainerId = @cid;
            UPDATE inv.Container SET State = 'Quarantined' WHERE ContainerId = @cid;
        END
        IF @Status = 'Succeeded' AND @type = 'Restore'
        BEGIN
            UPDATE ops.Quarantine SET State = 'Restored', ClosedUtc = @now WHERE QuarantineId = @qid AND State = 'Held';
            UPDATE inv.Container SET State = 'Active', MissedRuns = 0 WHERE ContainerId = @cid;
        END
        INSERT ops.AuditEvent (EventUtc, EventType, Actor, ActionId, Target, Outcome, Detail)
        VALUES (@now, 'ActionFinished', 'fn-actions', @ActionId, @label, @Status,
                COALESCE(@Detail, (SELECT @Message AS message FOR JSON PATH, WITHOUT_ARRAY_WRAPPER)));
    COMMIT;
END
GO

/* Called after the worker has deleted the file itself. */
CREATE PROCEDURE ops.QuarantineDeleted @QuarantineId bigint
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    DECLARE @now datetime2(3) = SYSUTCDATETIME();
    DECLARE @q TABLE (ActionId uniqueidentifier, ContainerId bigint, Path nvarchar(400), SizeBytes bigint);
    BEGIN TRAN;
        UPDATE ops.Quarantine SET State = 'Deleted', ClosedUtc = @now
        OUTPUT inserted.ActionId, inserted.ContainerId, inserted.OriginalPath, inserted.SizeBytes INTO @q
        WHERE QuarantineId = @QuarantineId AND State = 'Held' AND DeleteAfterUtc <= @now;
        IF @@ROWCOUNT = 0 BEGIN; ROLLBACK; THROW 50043, 'Not due for deletion.', 1; END
        UPDATE c SET State = 'Gone' FROM inv.Container c JOIN @q q ON q.ContainerId = c.ContainerId WHERE c.State = 'Quarantined';
        INSERT ops.AuditEvent (EventUtc, EventType, Actor, ActionId, Target, Outcome, Detail)
        SELECT @now, 'ContainerDeleted', 'fn-purge', ActionId, Path, 'Succeeded', CONCAT('{"sizeBytes":', SizeBytes, '}') FROM @q;
    COMMIT;
END
GO

/* ============================================================= retention ==== */
/* Daily. Current state is never purged; only history is. @NowUtc exists for tests. */
CREATE PROCEDURE ops.PurgeExpired @NowUtc datetime2(3) = NULL
AS
BEGIN
    SET NOCOUNT ON; SET XACT_ABORT ON;
    SET @NowUtc = COALESCE(@NowUtc, SYSUTCDATETIME());
    DECLARE @h datetime2(3) = DATEADD(day, -(SELECT KeepDays FROM cfg.Retention WHERE DataClass = 'History'), @NowUtc),
            @a datetime2(3) = DATEADD(day, -(SELECT KeepDays FROM cfg.Retention WHERE DataClass = 'Audit'),   @NowUtc);
    DECLARE @daily int, @runs int, @exc int, @cont int, @host int, @act int, @aud int, @audAct int;

    DELETE inv.ContainerDaily WHERE DayUtc < CAST(@h AS date);                                             SET @daily = @@ROWCOUNT;
    DELETE inv.JobRun WHERE StartedUtc < @h;                                                               SET @runs  = @@ROWCOUNT;
    DELETE inv.Exception WHERE State = 'Closed' AND ClosedUtc < @h;                                        SET @exc   = @@ROWCOUNT;
    DELETE inv.Container WHERE State = 'Gone' AND LastSeenUtc < @h;                                        SET @cont  = @@ROWCOUNT;
    DELETE o FROM inv.Owner o WHERE o.CheckedUtc < @h AND NOT EXISTS (SELECT 1 FROM inv.Container c WHERE c.UserSid = o.UserSid);
    DELETE inv.Host WHERE LastExpectedUtc < @h;                                                            SET @host  = @@ROWCOUNT;

    /* An action goes only when it is finished, nothing is still in quarantine, and its last event is past the limit. */
    SELECT a.ActionId INTO #old
    FROM ops.Action a
    WHERE a.Status NOT IN ('AwaitingApproval','Queued','Running')
      AND NOT EXISTS (SELECT 1 FROM ops.Quarantine q WHERE q.ActionId = a.ActionId AND q.State = 'Held')
      AND NOT EXISTS (SELECT 1 FROM ops.AuditEvent e WHERE e.ActionId = a.ActionId AND e.EventUtc >= @a);

    BEGIN TRAN;
        DELETE e FROM ops.AuditEvent e JOIN #old o ON o.ActionId = e.ActionId;                             SET @audAct = @@ROWCOUNT;
        DELETE q FROM ops.Quarantine q JOIN #old o ON o.ActionId = q.ActionId;
        DELETE a FROM ops.Action a JOIN #old o ON o.ActionId = a.ActionId;                                 SET @act   = @@ROWCOUNT;
        DELETE ops.AuditEvent WHERE ActionId IS NULL AND EventUtc < @a;                                    SET @aud   = @@ROWCOUNT;
        INSERT ops.AuditEvent (EventUtc, EventType, Actor, Target, Outcome, Detail)
        VALUES (@NowUtc, 'Purge', 'fn-purge', 'Retention run', 'Succeeded',
               (SELECT @daily AS dailySizes, @runs AS jobRuns, @exc AS exceptions, @cont AS containers, @host AS hosts,
                       @act AS actions, @aud + @audAct AS auditEvents FOR JSON PATH, WITHOUT_ARRAY_WRAPPER));
    COMMIT;
END
GO

/* ================================================================ rights ==== */
/* No role can change or delete audit rows directly. Procedures do it through ownership chaining. */
CREATE ROLE portal_app;      -- web app identity
CREATE ROLE collector;       -- fn-reconcile, fn-inventory, fn-identity (read-only on storage)
CREATE ROLE action_worker;   -- fn-actions, Release 2 only (write on storage)
CREATE ROLE purge_job;       -- fn-purge
GO
GRANT SELECT ON SCHEMA::inv TO portal_app; GRANT SELECT ON SCHEMA::ops TO portal_app; GRANT SELECT ON SCHEMA::cfg TO portal_app;
GRANT EXECUTE ON ops.WriteAudit TO portal_app; GRANT EXECUTE ON ops.RequestAction TO portal_app; GRANT EXECUTE ON ops.DecideAction TO portal_app;

GRANT SELECT ON SCHEMA::inv TO collector; GRANT SELECT ON SCHEMA::cfg TO collector;
GRANT EXECUTE ON inv.SaveInventory TO collector; GRANT EXECUTE ON inv.SaveFindings TO collector;
GRANT EXECUTE ON inv.SaveHosts TO collector; GRANT EXECUTE ON inv.SaveLocks TO collector; GRANT EXECUTE ON inv.SaveOwners TO collector; GRANT EXECUTE ON inv.SaveJobRun TO collector;
GRANT EXECUTE ON inv.RefreshInventoryFindings TO collector;

GRANT SELECT ON SCHEMA::inv TO action_worker; GRANT SELECT ON SCHEMA::cfg TO action_worker; GRANT SELECT ON ops.Quarantine TO action_worker;
GRANT EXECUTE ON ops.ClaimAction TO action_worker; GRANT EXECUTE ON ops.FinishAction TO action_worker; GRANT EXECUTE ON ops.QuarantineDeleted TO action_worker;

GRANT EXECUTE ON ops.PurgeExpired TO purge_job;
GO
