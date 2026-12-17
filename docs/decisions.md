# Decisions

Newest first. Each entry says what was decided, what else was considered, and what it costs.

## ADR-5: Engineers keep SMB and NTFS access to the shares

**Accepted, 17 Dec 2026, service owner**

The team keeps full access and is told not to reset profiles over SMB. The alternative was to remove standing write access once Release 2 is live.

- **Cost:** the activity log covers only what is done in the console. The rule is an instruction, not a technical block.
- **In place of a block:** the daily inventory notices a container that was replaced or removed without a console action (F2.9), within 2 days. It shows that it happened, not who did it. Finding out who needs Azure Files resource logs, which cost extra.
- **To check on a test VDA:** a new container must carry a newer creation time than the one it replaces. The check depends on it.

## ADR-4: No separate test storage account

**Accepted, 17 Dec 2026, service owner**

Testing uses a test image with the agent, test VDAs and test users, on the production shares.

- **Cost:** tests of Release 2 actions run next to real containers.
- **In place of separation:** the database refuses an action on anyone who is not in `cfg.TestUser`, when it is requested and again when it is run (F2.8). Only an explicit `0` in `ActionsTestUsersOnly` lifts this.

## ADR-3: The first release includes the VDA agent

**Accepted, 17 Dec 2026, service owner**

Release 1 is See and diagnose, Release 2 is Fix, Release 3 is Reclaim. The alternative was a first release from the storage side only, without a golden image change.

- **Gain:** Release 2 can also clear locks on hung VDAs.
- **Cost:** Release 1 waits for the image change, a signed agent and the Azure Monitor Agent.
- **What the code does about it:** locks are checked in two ways. VM power state needs no agent and works in every catalog from the first day. Agent checks start per catalog, as soon as one of its VDAs reports. Catalogs without the agent do not lower the coverage figure.

## ADR-2: The jobs stay in PowerShell

**Accepted, 17 Dec 2026, service owner**

| | PowerShell 7.6 (chosen) | C# on .NET 10 |
|---|---|---|
| The team can read and fix it | Yes | Hardly |
| Runtimes to look after | Two, with the portal | One |
| Work to get there | Version change | Rewrite of four jobs |
| Supported until | November 2028 | November 2028 |

- **Cost:** two languages in one product.
- **Rule that follows (M8):** every check and fix lives in the jobs. The .NET portal only shows data and records requests.

## ADR-1: Two data stores

**Accepted, 15 Dec 2026, service owner**

Log Analytics holds what the VDAs send, because the Azure Monitor Agent can deliver its custom logs nowhere else. Azure SQL holds everything the jobs and the portal write, because actions need rows that change state, one action per container and an approval. Retention: 30 days for logs and history, 180 days for audit (changed on 17 Dec 2026 from 7 and 90).
