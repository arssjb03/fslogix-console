SET NOCOUNT ON; SET QUOTED_IDENTIFIER ON; SET ANSI_NULLS ON;
CREATE TABLE #t(n int identity, name varchar(120), ok bit);
DECLARE @d0 datetime2(0)=DATEADD(day,-1,SYSUTCDATETIME()), @r uniqueidentifier=NEWID(), @sh int, @j nvarchar(max), @c bigint, @t datetime2(0), @st varchar(20), @n int;
INSERT cfg.StorageShare(Region,StorageAccount,ShareName,ContainerType) VALUES('westeurope','stdemo','profiles','Profile'); SET @sh=SCOPE_IDENTITY();
SET @j=N'[{"relPath":"s-1_a/profile_a.vhdx","sid":"S-1","size":100,"created":"2026-01-01","lastWrite":"2026-12-01"},{"relPath":"s-2_b/profile_b.vhdx","sid":"S-2","size":200,"created":"2026-01-01","lastWrite":"2026-06-01"}]';
EXEC inv.SaveInventory @r,@sh,1,@j,@d0; EXEC inv.SaveInventory @r,@sh,1,@j,@d0;
INSERT #t SELECT 'inventory is repeatable (2 rows, 2 daily)',IIF((SELECT COUNT(*) FROM inv.Container)=2 AND (SELECT COUNT(*) FROM inv.ContainerDaily)=2,1,0);
BEGIN TRY EXEC inv.SaveInventory @r,@sh,1,N'[]',@d0; INSERT #t VALUES('empty listing refused',0) END TRY BEGIN CATCH IF @@TRANCOUNT>0 ROLLBACK; INSERT #t VALUES('empty listing refused',IIF(ERROR_NUMBER()=50010,1,0)) END CATCH
DECLARE @one nvarchar(max)=N'[{"relPath":"s-1_a/profile_a.vhdx","sid":"S-1","size":110,"created":"2026-01-01","lastWrite":"2026-12-02"}]';
EXEC inv.SaveInventory @r,@sh,0,@one,@d0; EXEC inv.SaveInventory @r,@sh,0,@one,@d0; EXEC inv.SaveInventory @r,@sh,0,@one,@d0;
INSERT #t SELECT 'partial listings never mark Gone',IIF((SELECT State FROM inv.Container WHERE UserSid='S-2')='Active',1,0);
EXEC inv.SaveInventory @r,@sh,1,@one,@d0;
INSERT #t SELECT 'one miss is not Gone',IIF((SELECT State FROM inv.Container WHERE UserSid='S-2')='Active',1,0);
EXEC inv.SaveInventory @r,@sh,1,@one,@d0;
INSERT #t SELECT 'two misses is Gone',IIF((SELECT State FROM inv.Container WHERE UserSid='S-2')='Gone',1,0);
EXEC inv.SaveInventory @r,@sh,1,@j,@d0;
INSERT #t SELECT 'file seen again is Active',IIF((SELECT State FROM inv.Container WHERE UserSid='S-2')='Active',1,0);
-- findings
DECLARE @f nvarchar(max)=N'[{"key":"k1","class":"ORPHAN_HOST_GONE","severity":"High","sid":"S-1","evidence":{"ip":"10.0.0.1"}}]';
EXEC inv.SaveFindings 'reconcile','weu',1,@f; INSERT #t SELECT 'first hit is pending',IIF((SELECT State FROM inv.Exception)='Pending',1,0);
EXEC inv.SaveFindings 'reconcile','weu',0,N'[]'; INSERT #t SELECT 'closed gate changes nothing',IIF((SELECT State FROM inv.Exception)='Pending',1,0);
EXEC inv.SaveFindings 'reconcile','weu',1,@f; INSERT #t SELECT 'second hit opens',IIF((SELECT State FROM inv.Exception)='Open',1,0);
EXEC inv.SaveFindings 'reconcile','sea',1,N'[]'; EXEC inv.SaveFindings 'reconcile','sea',1,N'[]';
INSERT #t SELECT 'other region cannot close it',IIF((SELECT State FROM inv.Exception)='Open',1,0);
EXEC inv.SaveFindings 'reconcile','weu',1,N'[]'; EXEC inv.SaveFindings 'reconcile','weu',1,@f; EXEC inv.SaveFindings 'reconcile','weu',1,N'[]';
INSERT #t SELECT 'misses must be consecutive',IIF((SELECT State FROM inv.Exception)='Open',1,0);
EXEC inv.SaveFindings 'reconcile','weu',1,N'[]'; INSERT #t SELECT 'second miss closes',IIF((SELECT State FROM inv.Exception)='Closed',1,0);
EXEC inv.SaveFindings 'reconcile','weu',1,@f; INSERT #t SELECT 'returning finding is a new row',IIF((SELECT COUNT(*) FROM inv.Exception)=2,1,0);
EXEC inv.SaveFindings 'reconcile','weu',1,N'[]'; INSERT #t SELECT 'pending blip leaves no trace',IIF((SELECT COUNT(*) FROM inv.Exception)=1,1,0);
-- actions
DECLARE @a1 uniqueidentifier=NEWID(),@a2 uniqueidentifier=NEWID(),@a3 uniqueidentifier=NEWID(),@a4 uniqueidentifier=NEWID(),@a5 uniqueidentifier=NEWID(),@o1 uniqueidentifier=NEWID(),@o2 uniqueidentifier=NEWID();
SELECT @c=ContainerId FROM inv.Container WHERE UserSid='S-2';
DECLARE @out TABLE(a uniqueidentifier,s varchar(20),m nvarchar(1000)); DECLARE @cl TABLE(a uniqueidentifier,t varchar(20),c bigint,g nvarchar(max));
BEGIN TRY EXEC ops.RequestAction @a1,'Reset',@c,NULL,NULL,'Corrupt profile, user asked','INC1','op@x',@o1; INSERT #t VALUES('Release 1: actions are off',0) END TRY BEGIN CATCH IF @@TRANCOUNT>0 ROLLBACK; INSERT #t VALUES('Release 1: actions are off',IIF(ERROR_NUMBER()=50030,1,0)) END CATCH
UPDATE ops.ActionType SET Enabled=1;
-- F2.8: test users only
BEGIN TRY EXEC ops.RequestAction @a1,'Reset',@c,NULL,NULL,'Corrupt profile, user asked','INC1','op@x',@o1; INSERT #t VALUES('action on anyone but a test user refused',0) END TRY BEGIN CATCH IF @@TRANCOUNT>0 ROLLBACK; INSERT #t VALUES('action on anyone but a test user refused',IIF(ERROR_NUMBER()=50037,1,0)) END CATCH
UPDATE cfg.Setting SET Value='no' WHERE Name='ActionsTestUsersOnly'; INSERT #t SELECT 'mistyped setting keeps the limit on',IIF(ops.ActionAllowed(@c)=0,1,0);
UPDATE cfg.Setting SET Value='0' WHERE Name='ActionsTestUsersOnly'; INSERT #t SELECT 'limit switched off after sign-off',IIF(ops.ActionAllowed(@c)=1,1,0);
UPDATE cfg.Setting SET Value='1' WHERE Name='ActionsTestUsersOnly'; INSERT cfg.TestUser VALUES('S-2','Test');
BEGIN TRY EXEC ops.RequestAction @a1,'Reset',@c,NULL,NULL,'Corrupt profile, user asked',NULL,'op@x',@o1; INSERT #t VALUES('ticket required',0) END TRY BEGIN CATCH IF @@TRANCOUNT>0 ROLLBACK; INSERT #t VALUES('ticket required',IIF(ERROR_NUMBER()=50031,1,0)) END CATCH
INSERT @out EXEC ops.RequestAction @a1,'Archive',@c,NULL,NULL,'Leaver, confirmed by manager','INC1','op@x',@o1;
INSERT @out EXEC ops.RequestAction @a1,'Archive',@c,NULL,NULL,'Leaver, confirmed by manager','INC1','op@x',@o1;
INSERT #t SELECT 'double click makes one action, one audit row',IIF((SELECT COUNT(*) FROM ops.Action)=1 AND (SELECT COUNT(*) FROM ops.AuditEvent WHERE EventType='ActionRequested')=1,1,0);
BEGIN TRY EXEC ops.RequestAction @a2,'CloseHandle',@c,NULL,NULL,'Second operator same container','INC2','op2@x',@o2; INSERT #t VALUES('second action on same container blocked',0) END TRY BEGIN CATCH IF @@TRANCOUNT>0 ROLLBACK; INSERT #t VALUES('second action on same container blocked',IIF(ERROR_NUMBER()=50036,1,0)) END CATCH
BEGIN TRY EXEC ops.DecideAction @a1,1,'op@x',@o1; INSERT #t VALUES('cannot approve own request',0) END TRY BEGIN CATCH IF @@TRANCOUNT>0 ROLLBACK; INSERT #t VALUES('cannot approve own request',IIF(ERROR_NUMBER()=50033,1,0)) END CATCH
DELETE @cl; INSERT @cl EXEC ops.ClaimAction; INSERT #t SELECT 'unapproved action is not run',IIF((SELECT COUNT(*) FROM @cl)=0,1,0);
EXEC ops.DecideAction @a1,1,'op2@x',@o2; INSERT @cl EXEC ops.ClaimAction; INSERT #t SELECT 'approved action is claimed',IIF((SELECT COUNT(*) FROM @cl WHERE a=@a1)=1,1,0);
DELETE @cl; INSERT @cl EXEC ops.ClaimAction; INSERT #t SELECT 'running action not claimed twice',IIF((SELECT COUNT(*) FROM @cl)=0,1,0);
UPDATE ops.Action SET LeaseUntilUtc=DATEADD(minute,-1,SYSUTCDATETIME()); INSERT @cl EXEC ops.ClaimAction; INSERT #t SELECT 'dead worker: lease taken over',IIF((SELECT Attempts FROM ops.Action)=2 AND (SELECT COUNT(*) FROM @cl)=1,1,0);
BEGIN TRY EXEC ops.FinishAction @a1,'Succeeded','moved'; INSERT #t VALUES('archive must record new path',0) END TRY BEGIN CATCH IF @@TRANCOUNT>0 ROLLBACK; INSERT #t VALUES('archive must record new path',IIF(ERROR_NUMBER()=50041,1,0)) END CATCH
EXEC ops.FinishAction @a1,'Succeeded','Moved',NULL,'_quarantine/x/profile_b.vhdx';
INSERT #t SELECT 'archive quarantines',IIF((SELECT State FROM inv.Container WHERE ContainerId=@c)='Quarantined' AND (SELECT COUNT(*) FROM ops.Quarantine WHERE State='Held' AND DATEDIFF(day,HeldUtc,DeleteAfterUtc)=7)=1,1,0);
EXEC inv.SaveInventory @r,@sh,1,@j,@d0; INSERT #t SELECT 'older listing does not revive it',IIF((SELECT State FROM inv.Container WHERE ContainerId=@c)='Quarantined',1,0);
DECLARE @q bigint=(SELECT QuarantineId FROM ops.Quarantine);
INSERT @out EXEC ops.RequestAction @a3,'Restore',@c,NULL,@q,'Wrong person archived','INC3','op@x',@o1; DELETE @cl; INSERT @cl EXEC ops.ClaimAction;
INSERT #t SELECT 'restore carries the source path',IIF((SELECT JSON_VALUE(g,'$.restoreFrom') FROM @cl)='_quarantine/x/profile_b.vhdx',1,0);
EXEC ops.FinishAction @a3,'Succeeded','Restored'; INSERT #t SELECT 'restore works',IIF((SELECT State FROM inv.Container WHERE ContainerId=@c)='Active' AND (SELECT State FROM ops.Quarantine)='Restored',1,0);
-- F2.8: the worker asks again
DECLARE @a6 uniqueidentifier=NEWID(); INSERT @out EXEC ops.RequestAction @a6,'CloseHandle',@c,NULL,NULL,'Queued while still a test user','INC6','op@x',@o1;
DELETE cfg.TestUser; DELETE @cl; INSERT @cl EXEC ops.ClaimAction;
INSERT #t SELECT 'worker refuses a user taken off the list, and logs it',IIF((SELECT Status FROM ops.Action WHERE ActionId=@a6)='Refused' AND (SELECT COUNT(*) FROM @cl)=0 AND EXISTS(SELECT 1 FROM ops.AuditEvent WHERE ActionId=@a6 AND Outcome='Refused'),1,0);
INSERT cfg.TestUser VALUES('S-2','Test');
-- request expires
INSERT @out EXEC ops.RequestAction @a4,'CloseHandle',@c,NULL,NULL,'Orphaned lock on gone host','INC4','op@x',@o1; UPDATE ops.Action SET ExpiresUtc=DATEADD(minute,-1,SYSUTCDATETIME()) WHERE ActionId=@a4;
DELETE @cl; INSERT @cl EXEC ops.ClaimAction; INSERT #t SELECT 'old request expires, is not run',IIF((SELECT Status FROM ops.Action WHERE ActionId=@a4)='Expired' AND (SELECT COUNT(*) FROM @cl)=0,1,0);
-- retention: second archive, held
INSERT @out EXEC ops.RequestAction @a5,'Reset',@c,NULL,NULL,'Corrupt profile, user asked','INC5','op@x',@o1; DELETE @cl; INSERT @cl EXEC ops.ClaimAction; EXEC ops.FinishAction @a5,'Succeeded','Moved',NULL,'_quarantine/y/profile_b.vhdx';
EXEC ops.WriteAudit 'Export','op@x',@o1,'Container inventory','Allowed',N'{"format":"xlsx","rows":10}';
INSERT inv.JobRun(RunId,Job,StartedUtc,Status) VALUES(NEWID(),'fn-inventory',SYSUTCDATETIME(),'Ok');
EXEC ops.PurgeExpired; INSERT #t SELECT 'purge today removes nothing recent',IIF((SELECT COUNT(*) FROM ops.Action)=5 AND (SELECT COUNT(*) FROM ops.AuditEvent WHERE EventType='Export')=1 AND (SELECT COUNT(*) FROM inv.ContainerDaily)=2,1,0);
DECLARE @p28 datetime2(3)=DATEADD(day,28,SYSUTCDATETIME()), @p31 datetime2(3)=DATEADD(day,31,SYSUTCDATETIME()), @p179 datetime2(3)=DATEADD(day,179,SYSUTCDATETIME()), @p181 datetime2(3)=DATEADD(day,181,SYSUTCDATETIME());
EXEC ops.PurgeExpired @p28; INSERT #t SELECT 'day 28: history still there',IIF((SELECT COUNT(*) FROM inv.ContainerDaily)=2 AND (SELECT COUNT(*) FROM inv.JobRun)=1,1,0);
EXEC ops.PurgeExpired @p31;
INSERT #t SELECT 'day 31: history gone, audit and actions kept',IIF((SELECT COUNT(*) FROM inv.ContainerDaily)=0 AND (SELECT COUNT(*) FROM inv.JobRun)=0 AND (SELECT COUNT(*) FROM inv.Exception)=0 AND (SELECT COUNT(*) FROM ops.AuditEvent WHERE EventType='Export')=1 AND (SELECT COUNT(*) FROM ops.Action)=5,1,0);
EXEC ops.PurgeExpired @p179; INSERT #t SELECT 'day 179: audit still there',IIF((SELECT COUNT(*) FROM ops.AuditEvent WHERE EventType='Export')=1,1,0);
EXEC ops.PurgeExpired @p181;
INSERT #t SELECT 'day 181: exports and finished actions gone',IIF((SELECT COUNT(*) FROM inv.ContainerDaily)=0 AND (SELECT COUNT(*) FROM inv.JobRun)=0 AND (SELECT COUNT(*) FROM inv.Exception)=0 AND (SELECT COUNT(*) FROM ops.AuditEvent WHERE EventType='Export')=0 AND NOT EXISTS(SELECT 1 FROM ops.Action WHERE ActionId<>@a5),1,0);
INSERT #t SELECT 'day 181: action with a held container keeps its audit',IIF((SELECT COUNT(*) FROM ops.AuditEvent WHERE ActionId=@a5)=3,1,0);
INSERT #t SELECT 'day 181: current containers stay',IIF((SELECT COUNT(*) FROM inv.Container)=2,1,0);
DECLARE @q2 bigint=(SELECT QuarantineId FROM ops.Quarantine WHERE ActionId=@a5);
BEGIN TRY EXEC ops.QuarantineDeleted @q2; INSERT #t VALUES('quarantine not deletable early',0) END TRY BEGIN CATCH IF @@TRANCOUNT>0 ROLLBACK; INSERT #t VALUES('quarantine not deletable early',IIF(ERROR_NUMBER()=50043,1,0)) END CATCH
UPDATE ops.Quarantine SET DeleteAfterUtc=DATEADD(minute,-1,SYSUTCDATETIME()); EXEC ops.QuarantineDeleted @q2;
EXEC ops.PurgeExpired @p179;
INSERT #t SELECT 'after deletion the trail stays 180 more days',IIF((SELECT COUNT(*) FROM ops.AuditEvent WHERE ActionId=@a5)=4,1,0);
EXEC ops.PurgeExpired @p181; INSERT #t SELECT 'then action and audit go together',IIF(NOT EXISTS(SELECT 1 FROM ops.AuditEvent WHERE ActionId=@a5) AND NOT EXISTS(SELECT 1 FROM ops.Action) AND NOT EXISTS(SELECT 1 FROM ops.Quarantine),1,0);
INSERT #t SELECT 'purge records itself',IIF((SELECT COUNT(*) FROM ops.AuditEvent WHERE EventType='Purge')>=1,1,0);
-- F2.9: changed outside the console
DECLARE @sh2 int, @d1 datetime2(0)=DATEADD(day,-4,SYSUTCDATETIME()), @d2 datetime2(0)=DATEADD(day,-3,SYSUTCDATETIME()), @d3 datetime2(0)=DATEADD(day,-2,SYSUTCDATETIME()), @d4 datetime2(0)=DATEADD(day,-1,SYSUTCDATETIME()), @x bigint;
INSERT cfg.StorageShare(Region,StorageAccount,ShareName,ContainerType) VALUES('westeurope','stdemo','second','Profile'); SET @sh2=SCOPE_IDENTITY();
DECLARE @v1 nvarchar(max)=N'[{"relPath":"a","sid":"S-7","size":1,"created":"2026-01-01","lastWrite":"2026-12-01"},{"relPath":"b","sid":"S-8","size":1,"created":"2026-01-01","lastWrite":"2026-12-01"},{"relPath":"c","sid":"S-9","size":1,"created":"2026-01-01","lastWrite":"2026-12-01"}]',
        @v2 nvarchar(max)=N'[{"relPath":"a","sid":"S-7","size":1,"created":"2026-12-10","lastWrite":"2026-12-10"},{"relPath":"c","sid":"S-9","size":1,"created":"2026-12-10","lastWrite":"2026-12-10"}]';
EXEC inv.SaveInventory @r,@sh2,1,@v1,@d1; SELECT @x=ContainerId FROM inv.Container WHERE UserSid='S-9';
INSERT ops.Quarantine(ActionId,ContainerId,ShareId,OriginalPath,QuarantinePath,SizeBytes,State,HeldUtc,DeleteAfterUtc) VALUES(NEWID(),@x,@sh2,'c','_quarantine/c',1,'Held',DATEADD(hour,1,@d1),DATEADD(day,7,@d1)); UPDATE inv.Container SET State='Quarantined' WHERE ContainerId=@x;
EXEC inv.SaveInventory @r,@sh2,1,@v2,@d2; EXEC inv.SaveInventory @r,@sh2,1,@v2,@d3; EXEC inv.RefreshInventoryFindings @sh2;
INSERT #t SELECT 'Release 1: outside changes recorded, not raised',IIF((SELECT COUNT(*) FROM inv.Container WHERE ShareId=@sh2 AND OutsideChange IS NOT NULL)=2 AND NOT EXISTS(SELECT 1 FROM inv.Exception WHERE Class='CHANGED_OUTSIDE'),1,0);
UPDATE cfg.Setting SET Value='1' WHERE Name='FlagOutsideChanges'; EXEC inv.RefreshInventoryFindings @sh2;
INSERT #t SELECT 'Release 2: replaced and removed containers are flagged',IIF((SELECT STRING_AGG(CONCAT(UserSid,' ',JSON_VALUE(Evidence,'$.outsideChange')),',') WITHIN GROUP (ORDER BY UserSid) FROM inv.Exception WHERE Class='CHANGED_OUTSIDE' AND State='Open')='S-7 Replaced,S-8 Removed',1,0);
INSERT #t SELECT 'a reset by the console is not flagged',IIF((SELECT OutsideChange FROM inv.Container WHERE UserSid='S-9') IS NULL AND (SELECT State FROM inv.Container WHERE UserSid='S-9')='Active',1,0);
DECLARE @later datetime2(0)=DATEADD(day,8,@d2); EXEC inv.RefreshInventoryFindings @sh2,@later;
INSERT #t SELECT 'the flag closes after a week',IIF((SELECT COUNT(*) FROM inv.Exception WHERE Class='CHANGED_OUTSIDE' AND State='Open' AND UserSid='S-7')=0,1,0);
-- F1.2: open locks
EXEC inv.SaveLocks @sh2,N'[{"relPath":"a","ip":"10.0.0.1","sid":"S-7","host":"vda1","power":"running","opened":"2026-12-10","handles":2,"health":"OK"},{"relPath":"b","ip":"10.0.0.2","opened":"2026-12-10","handles":1,"health":"NOT_VERIFIED"}]';
EXEC inv.SaveLocks @sh2,N'[{"relPath":"a","ip":"10.0.0.1","sid":"S-7","host":"vda1","power":"running","opened":"2026-12-10","handles":2,"health":"OK"}]';
INSERT #t SELECT 'lock list is replaced on every run',IIF((SELECT COUNT(*) FROM inv.Lock WHERE ShareId=@sh2)=1,1,0);
-- rights
CREATE USER portal_t WITHOUT LOGIN; ALTER ROLE portal_app ADD MEMBER portal_t; CREATE USER coll_t WITHOUT LOGIN; ALTER ROLE collector ADD MEMBER coll_t;
EXECUTE AS USER='portal_t';
BEGIN TRY DELETE ops.AuditEvent; SET @n=0 END TRY BEGIN CATCH IF @@TRANCOUNT>0 ROLLBACK; SET @n=IIF(ERROR_NUMBER()=229,1,0) END CATCH
BEGIN TRY EXEC ops.PurgeExpired; SET @n=0 END TRY BEGIN CATCH IF @@TRANCOUNT>0 ROLLBACK; IF ERROR_NUMBER()<>229 SET @n=0 END CATCH
BEGIN TRY UPDATE ops.ActionType SET Enabled=1; SET @n=0 END TRY BEGIN CATCH IF @@TRANCOUNT>0 ROLLBACK; IF ERROR_NUMBER()<>229 SET @n=0 END CATCH
BEGIN TRY EXEC ops.WriteAudit 'ActionFinished','x',@o1,'x','Succeeded'; SET @n=0 END TRY BEGIN CATCH IF @@TRANCOUNT>0 ROLLBACK; IF ERROR_NUMBER()<>50020 SET @n=0 END CATCH
EXEC ops.WriteAudit 'Export','p@x',@o1,'r','Allowed';
REVERT; INSERT #t VALUES('portal identity: can log an export, cannot delete audit, purge, enable or fake actions',@n);
EXECUTE AS USER='coll_t'; BEGIN TRY DECLARE @z int=(SELECT COUNT(*) FROM ops.AuditEvent); SET @n=0 END TRY BEGIN CATCH IF @@TRANCOUNT>0 ROLLBACK; SET @n=1 END CATCH
REVERT; INSERT #t VALUES('collector identity: no access to actions or audit',@n);
SELECT IIF(ok=1,'PASS','FAIL') r,name FROM #t ORDER BY n; SELECT COUNT(*) total,SUM(IIF(ok=1,0,1)) failed FROM #t;
