# Requirements and where they stand

Every change names one of these IDs. The full text with acceptance tests is in "FSLogix Console: requirements and release plan", kept by the service owner.

**State:** Done = in this repository with automated tests. Partly = some of it is. Open = not built. Nothing has run against real Azure yet, so "Done" never means accepted.

## Release 1: See and diagnose (read-only)

| ID | The console must | Where | State |
|---|---|---|---|
| F1.1 | List every container with size, last write, owner and flags | `fn-inventory`, `fn-identity`, `inv.Container` | Data done, page open |
| F1.2 | List every open lock with user, VDA, power state and time opened | `fn-reconcile`, `inv.Lock` | Data done, page open |
| F1.3 | Flag a lock as dead when its VDA is deleted or powered off. Needs no agent | `Classify.ps1` | Data done, page open |
| F1.4 | Show capacity, IOPS, throughput, latency, throttling and availability per share | Prototype page, `rbac.tf` | Open |
| F1.5 | Warn when a share passes 80% of capacity or is throttled | Prototype page | Open |
| F1.6 | Show one user's containers, locks and size trend | Prototype page | Open |
| F1.7 | Export every list to Excel or CSV, logged before the file is released | `ops.WriteAudit` | Partly |
| F1.8 | Show how old each piece of data is | `inv.JobRun` | Partly |
| F1.9 | Show attached containers as each VDA reports them, with free space | Agent (pilot, not in this repository), `monitoring.tf` | Partly |
| F1.10 | Show profile load time and FSLogix errors | `fn-reconcile`, agent | Partly |
| F1.11 | Flag sessions that run without a container | `fn-reconcile`, agent | Data done, page open |
| F1.12 | Flag a lock on a VDA that is hung or no longer uses the container | `Classify.ps1` | Data done, page open |
| F1.13 | Show which VDAs are not reporting | `fn-reconcile`, `inv.Host` | Data done, page open |

## Release 2: Fix

| ID | The console must | Where | State |
|---|---|---|---|
| F2.1 | Close the handles on a flagged container, with a live check first | `fn-actions` | Open |
| F2.2 | Reset a container by moving it to quarantine for 7 days. No second approver | `ops.ActionType`, `ops.Quarantine` | Database done |
| F2.3 | Restore a quarantined container | `ops.RequestAction` | Database done |
| F2.4 | Require a reason and a ticket number | `ops.RequestAction` | Database done |
| F2.5 | Keep the full record for 180 days, with no way for console or jobs to change it | `ops.AuditEvent`, database roles | Database done |
| F2.6 | One action per container at a time; a repeated click runs once | `ops.Action` | Database done |
| F2.7 | Switch each action off without a deployment | `ops.ActionType.Enabled` | Database done, page open |
| F2.8 | Limit actions to named test users until testing is signed off | `cfg.TestUser`, `ops.ActionAllowed` | Database done |
| F2.9 | Flag a container reset, renamed or removed outside the console | `inv.SaveInventory` | Data done, off until Release 2 |

## Release 3: Reclaim

| ID | The console must | Where | State |
|---|---|---|---|
| F3.1 | Propose stale and leaver containers for archive | `STALE`, `OWNER_DISABLED` exceptions | Partly |
| F3.2 | Require approval from a second person | `ops.DecideAction` | Database done |
| F3.3 | Archive a batch, skipping containers that came back into use | | Open |
| F3.4 | Delete archived containers after 7 days and report the space freed | `ops.QuarantineDeleted` | Database done |

## Security and maintenance

| ID | Requirement | State |
|---|---|---|
| S1 | Company network only, Entra sign-in, no public endpoint on console or database | In Terraform |
| S2 | Reader, Operator and Approver roles, checked on the server | Roles in Terraform; only Reader is used |
| S3 | No keys, passwords or client secrets | In Terraform |
| S4 | The console never has write access to the shares | In Terraform |
| S5 | OWASP ASVS Level 2 review, penetration test before Release 2 | Open |
| S6 | Audit copy that database administrators cannot change | Open: destination not decided |
| S7 | Folder and file names treated as untrusted | CSV export done; check again with the new pages |
| S8 | 30 days for logs and history, 180 days for audit | Done |
| M1 | Managed services only | In Terraform |
| M2 | Supported runtimes only | Done: .NET 10, PowerShell 7.6 |
| M3 | At most 10 direct packages | 2 today |
| M4 | Monthly dependency updates as pull requests | `dependabot.yml` |
| M5 | One pipeline for build, test and deployment | Build and test done. Deployment waits for an agent inside the network |
| M6 | Everything in Terraform, thresholds in the database | Partly: alert rules, policy assignment and SQL auditing are missing |
| M7 | A runbook for each alert and action | Open |
| M8 | Every check and fix in PowerShell; the portal only shows data and records requests | Design rule |
