# FSLogix Console

A web console for FSLogix profile and Office containers on Azure Files. It shows which container is attached where, what is sitting on the shares, and which locks need attention.

FSLogix has no central server, console or API. Finding out why a user got a temporary profile usually means checking the broker, the file share and the logs on the host by hand. This project puts those answers on one screen.

![Overview page](docs/screenshots/overview.png)

*All screenshots use generated sample data.*

## Features

- **Live sessions:** every attached container, with user, host, session state, profile load time and free space inside the VHDX, and every open lock on the shares
- **Containers at rest:** size, last write, owner status and flags for every Profile and ODFC container
- **Exceptions:** orphaned locks, locks held by another host, sessions without a container, low free space, stale and oversized containers. Each one has its evidence and a short runbook
- **User lookup:** one user's containers, attachments, size trend and FSLogix events
- **Azure Files:** capacity, IOPS, throughput, latency and throttling of every share
- **Reports:** ten reports with Excel export, and CSV where the report is a single table
- **Data health:** which hosts are reporting, how fresh the data is, and when each job last ran

| Exceptions | Reports |
|---|---|
| ![Exceptions page](docs/screenshots/exceptions.png) | ![Reports page](docs/screenshots/reports.png) |
| **User lookup** | **Azure Files** |
| ![User lookup page](docs/screenshots/user-lookup.png) | ![Azure Files page](docs/screenshots/azure-files.png) |

More in [`docs/screenshots`](docs/screenshots).

## Releases

| Release | What the team can do | Access to the shares |
|---|---|---|
| **1. See and diagnose** | Find any user, container, lock and share on one screen, and see why a sign-in was slow or failed | Read-only |
| **2. Fix** | Clear dead locks, reset and restore containers, all on record | Write, from a separate job |
| **3. Reclaim** | Archive stale and leaver containers, with a second person's approval | Write, from the same job |

[Requirements and their state](docs/requirements.md) · [Decisions](docs/decisions.md)

## Try it

Open [`prototype/index.html`](prototype/index.html) in a browser. It is the full console on sample data, in one file, with nothing to install. File downloads work only where the page is hosted with a download API; opened from disk, the CSV buttons copy to the clipboard instead.

## How it works

```mermaid
flowchart LR
    subgraph host["Session host"]
        agent["Agent<br/>(PowerShell, scheduled task)"] --> ama["Azure Monitor Agent"]
    end
    files[("Azure Files<br/>FSLogix shares")]
    host -- SMB --> files
    ama -- "attachments, events" --> law[("Log Analytics")]
    files -- "open handles, file list" --> jobs["Azure Functions<br/>(PowerShell 7.6)"]
    arm["Azure<br/>VM power state"] --> jobs
    law -- "what hosts report" --> jobs
    jobs -- "containers, locks, exceptions" --> sql[("Azure SQL")]
    law --> web["Web console"]
    sql --> web
    files -. "share metrics<br/>(Azure Monitor)" .-> web
```

1. A small read-only script on each session host writes what it has attached to a local file. The Azure Monitor Agent ships the file to Log Analytics, so the script needs no credentials and no network access.
2. Scheduled functions list open handles and files on the shares. They check the handles against the VM power state and against what the hosts report, and save locks and exceptions in Azure SQL.
3. The console reads both stores, and share health straight from Azure Monitor.

Why both sides? Only the host knows reliably what it has attached. Only the storage can see a lock left behind by a host that has crashed.

**Avoiding false alarms.** An exception opens only after two runs in a row agree. If a region's agent data is late or incomplete, the checks that depend on it open and close nothing. A lock from an unknown machine is called unknown, never orphaned.

**Rolling out the agent.** The agent reaches the machine catalogs one by one. Locks on deleted or powered-off hosts are found everywhere from the first day, because power state needs no agent. A lock on a running host whose catalog has no agent yet is listed as "not verified" and raises nothing.

## Status

| Part | State |
|---|---|
| Console design and reports | Working prototype on sample data |
| Database schema | Done, 51 tests on SQL Server 2022 |
| Jobs | Done for Release 1, 42 tests on PowerShell 7.6 against mocked Azure APIs |
| Infrastructure (Terraform) | Written and validated, not applied. Missing: alert rules, policy assignment, SQL auditing |
| Web app (.NET 10, Blazor) | Earlier version on demo data. Next: move it to the two data stores and the prototype's pages |
| Host agent | Pilot version exists, not in this repository yet |
| Release 2 and 3 actions | Database part done and switched off. The job that runs them (`fn-actions`) is not written |

## Repository

| Folder | Contents |
|---|---|
| `prototype/` | The console as a single HTML page with sample data |
| `collectors/` | Azure Functions in PowerShell 7.6 and the shared `FslxCollector` module |
| `sql/` | Database schema, stored procedures and their tests |
| `infra/` | Terraform for all Azure resources |
| `webapp/` | ASP.NET Core 10 Blazor Server app |
| `tests/` | End-to-end tests for the jobs, and static analysis |
| `docs/` | Requirements, decisions and screenshots |
| `.github/` | Build pipeline and monthly dependency updates |

| Function | Runs | Does |
|---|---|---|
| `fn-reconcile` | Every 15 minutes | Lists every open lock, checks it against VM power state and host reports, raises and closes exceptions |
| `fn-inventory` | Daily, in each region's night | Lists every container with size and timestamps |
| `fn-identity` | Daily | Looks up container owners in Microsoft Graph |
| `fn-purge` | Daily | Deletes what is past its retention |

## Run the tests

You need Docker and Python 3. Nothing touches Azure.

```bash
./tests/run-tests.sh
```

This starts SQL Server and the Kusto emulator in containers, then runs the schema tests and the real job scripts against a mock of the Azure REST APIs. The same tests run on every pull request, with PowerShell analysis, Terraform validation, a package audit and a secret scan.

To run the web app with demo data:

```bash
cd webapp
ASPNETCORE_ENVIRONMENT=Development dotnet run
```

## Deploy

**You need**

- Three subnets: one delegated to `Microsoft.App/environments` for the functions, one delegated to `Microsoft.Web/serverFarms` for the web app, and one for private endpoints
- Private DNS zones `privatelink.azurewebsites.net` and `privatelink.database.windows.net`
- An Entra group for console users and one for database administrators
- PowerShell 7.6, Terraform 1.9+, Azure CLI and the .NET 10 SDK, on a machine inside that network
- Permission to add a federated credential to the app registration (Application Administrator, or owner of the app)

**Steps**

1. Copy `infra/terraform.tfvars.example` to `infra/terraform.tfvars` and replace every `<PLACEHOLDER>`. Git ignores that file; keep real values out of the repository.
2. Run `./deploy.ps1`. It applies Terraform, creates the schema, adds the database users and deploys the functions.
3. Grant the collector identity Microsoft Graph `User.Read.All`, or set `grant_graph_permission = true`.
4. Associate the two data collection rules (`agent_dcr_id` and `fslogix_events_dcr_id` in the Terraform output) with your session hosts, for example through Azure Policy.

## Configuration

Thresholds and retention are rows in the database, so they change without a deployment.

| Setting | Default | Where |
|---|---|---|
| Stale after | 90 days | `cfg.Setting` |
| Oversized above | 25 GB | `cfg.Setting` |
| Low free space below | 10% | `cfg.Setting` |
| Slow profile load above | 30 seconds | `cfg.Setting` |
| History kept | 30 days | `cfg.Retention` and `history_days` in Terraform |
| Activity log kept | 180 days | `cfg.Retention` |
| Low coverage counts from | 2 silent hosts | `cfg.Setting` |
| Known clients to ignore (backup, jump hosts) | none | `allowed_client_ips` in Terraform |

## Security

- Every identity is read-only on the FSLogix storage. Nothing in this version can change a container or close a handle.
- The web app, functions and database have no public access. Users sign in with Entra ID and need an assigned role.
- There are no keys, passwords or client secrets. The database accepts Entra sign-in only, and the web app signs users in with a managed identity.
- Every export is meant to be logged before the file is returned, and no application role can edit or delete the log.

## Known limits

- The activity log covers only what is done in the console. Changes made directly on the shares are flagged from Release 2, without a name.
- Container size is the VHDX file size on the share, not the data inside it.
- Matching locks to hosts needs the storage account to see each host's real IP address. NAT in between, or FSLogix Cloud Cache, breaks it.
- Folder names must contain the user's SID, as in the FSLogix default `%sid%_%username%` or the flip-flop variant.
- Owners from domains that do not sync to Entra show as "Unknown".
