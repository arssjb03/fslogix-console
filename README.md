# FSLogix Admin Portal

Internal, read-only portal for the VDI team. Phase 1 shows:

- **Live sessions:** FSLogix containers attached right now (open SMB handles on Azure Files), matched to Citrix DaaS and AVD sessions. Orphaned locks and locks held by a different host are flagged.
- **Containers at rest:** a daily inventory of every Profile and ODFC share, with size, idle days, owner status and flags (Stale, Oversized, Duplicate VHD, Owner not found/disabled).
- **Exceptions:** everything that needs a look, worst first. This includes FSLogix error events from the VDAs.
- **User lookup:** a user's containers, current attachments, size trend and FSLogix events.

Remediation actions (close handle, reset or archive a container) are **Phase 2** and are not built. The `Portal.Operator` role already exists but nothing uses it.

## Architecture

```
VDI team ──► App Service (.NET 8 Blazor, private endpoint, Entra sign-in via Easy Auth)
                 │  managed identity, Log Analytics Reader
                 ▼
          Log Analytics workspace ◄── AMA + DCR: FSLogix event logs from VDAs / AVD hosts
                 ▲
                 │ Logs Ingestion API (DCE/DCR)
          Function App (PowerShell 7.4, Flex Consumption, VNet-integrated, user-assigned MI)
            fn-handles   every 5 min   Azure Files List Handles (OAuth + backup intent, read-only)
            fn-sessions  every 5 min   Citrix Monitor OData + AVD userSessions
            fn-inventory daily 02:00   Azure Files directory listing (2 levels)
            fn-identity  daily 03:30   Microsoft Graph SID -> user lookup
```

| Folder | What |
|---|---|
| `infra/` | Terraform for all resources, RBAC, the Entra app registration and app roles |
| `collectors/` | PowerShell Azure Functions plus the shared `FslxCollector` module (REST only, no Az modules) |
| `webapp/` | ASP.NET Core 8 Blazor Server app |
| `docs/` | Screenshots (demo data) |

### Custom tables

| Table | Written by | Grain |
|---|---|---|
| `FSLx_Handles_CL` | fn-handles | One row per open handle on a VHD(X), per 5-minute run |
| `FSLx_Sessions_CL` | fn-sessions | One row per ongoing broker session, per 5-minute run |
| `FSLx_Inventory_CL` | fn-inventory | One row per file in each user folder, per day (2-year total retention for trends) |
| `FSLx_Identity_CL` | fn-identity | One row per container owner SID, per day |
| `Event` | AMA | FSLogix Apps (Operational, Admin) and CloudCache (Admin) event logs |

## Security model

- **Portal sign-in:** the portal is reachable only through a private endpoint. Easy Auth enforces Entra sign-in, and the enterprise app requires assignment. Only the VDI team group (`Portal.Reader`) can sign in, and the app also checks the role on every page and export.
- **Web app identity:** it has **Log Analytics Reader** on the workspace and nothing else.
- **Collector identity:**
  - **Storage File Data Privileged Reader** on the FSLogix storage accounts. This is read-only: it can't write, delete or close handles.
  - Monitoring Metrics Publisher on the DCR.
  - Desktop Virtualization Reader on the host pools.
  - Reader on the VDA scopes, for the IP → VM name lookup.
  - Key Vault Secrets User.
  - Optionally, Graph `User.Read.All`.
- **Secrets:** the Citrix API secret lives only in Key Vault, never in Terraform state or app settings.

## Deploy

1. **Prerequisites (one-off):**
   - Subnets: a Function integration subnet (/27+, delegated to `Microsoft.App/environments`), a web integration subnet (delegated to `Microsoft.Web/serverFarms`) and a private endpoint subnet.
   - The `privatelink.azurewebsites.net` zone linked to the hub.
   - A Citrix Cloud API client with read access to Monitor.
   - An Entra group for the VDI team.
2. Copy `infra/terraform.tfvars.example` to `terraform.tfvars` and replace every `<PLACEHOLDER>`.
3. From a machine inside the network, run `./deploy.ps1`.
4. Store the Citrix secret:
   `az keyvault secret set --vault-name <kv> --name citrix-client-secret --value <secret>`
5. Grant Graph `User.Read.All` to the collector identity. Either set `grant_graph_permission = true`, or ask the identity team.
6. Associate the `fslogix_events_dcr_id` output with the VDA machine catalogs and AVD hosts. Use the Azure Policy built-in *Configure Windows machines to be associated with a Data Collection Rule*. The Azure Monitor Agent must be in the golden image.

## Run locally (demo data)

```bash
cd webapp
ASPNETCORE_ENVIRONMENT=Development dotnet run
```

With no `LogAnalytics:WorkspaceId` set, the app shows synthetic data and signs you in as a dev reader (`Auth:DevUser`, Development only). To use real data, set `LogAnalytics__WorkspaceId` and run `az login` as someone with Log Analytics Reader.

## Known limits

- **Size:** this is the VHD(X) file size on the share (allocated space), not the data inside. Compaction events in the `Event` table hold the real figure at logoff.
- **SID resolution:** SIDs from AD domains that don't sync to Entra show as Owner "Not found". A hybrid-worker AD lookup can be added later.
- **Matching:** handles are matched to sessions on sAMAccountName + VDA short name, so it relies on the default `%sid%_%username%` (or FlipFlop) folder naming.
- **Sessions without a profile container:** this list includes users excluded from FSLogix. Treat it as "check", not "broken".
- **Scale:** List Handles across large shares every 5 minutes needs its run time and throttling checked during the pilot.
