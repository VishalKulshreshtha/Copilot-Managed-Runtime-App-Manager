# App Manager for Copilot Managed Runtime

A single PowerShell dashboard to **inventory, govern and bulk-manage Copilot Managed Runtime apps** across every environment in a Microsoft 365 tenant: block, share, change owners, copy or move between environments, and report on sharing, risk, stale and orphaned apps. All from one window, or unattended from the command line.

> **Status:** community tool, not a Microsoft product. It uses the `ms` CLI (`@microsoft/cmr-cli`) plus Power Platform and Microsoft Graph APIs. Some admin endpoints it calls (block/unblock, inventory query) are the ones the Microsoft 365 admin center uses and are **not formally documented**; they may change without notice.

## Contents

- [Outcome](#outcome)
- [Highlights](#highlights)
- [Quick start](#quick-start)
- [Gaps in the admin center and how App Manager fills them](#gaps-in-the-admin-center-and-how-app-manager-fills-them)
- [Features](#features)
- [Prerequisites](#prerequisites)
- [How to run](#how-to-run)
- [Known limitations](#known-limitations)
- [Repository layout](#repository-layout)
- [Disclaimer](#disclaimer)

## Outcome

![App Manager dashboard](docs/images/dashboard.png)

*The dashboard on a demo tenant: 11 apps across 4 environments in one view, with live Blocked status (2), sharing summary, risk flags (tenant-wide link, sensitive connector), idle days, and governance, access, move/copy and report actions for any selection.*

## Highlights

- **One inventory across all environments**: owner, status, environment, location, sharing, risk, idle days and last used, with names resolved from Entra ID.
- **Bulk everything**: block/unblock, delete, share/withdraw/reshare (play, edit, test), add/remove owner, share links, copy and move, on any number of checked apps.
- **Copy/Move between environments that keeps access**: re-applies sharing, the original owner and the tenant share link; on Move the source is kept if access can't be restored.
- **Sharing & permissions report**: who has access to every app, at which level, granted by whom and when, including tenant-wide links.
- **Governance views**: stale apps (not used 30/90/180+ days), orphaned apps with a one-step new-owner fix, risky apps (tenant-wide links, guests, custom backend, sensitive connectors, flagged npm packages).
- **Audit log** of every live change, plus **dry run** mode to preview any action.
- **Headless/CSV mode** for scripts and scheduled tasks, with safe defaults (`-Preview`, `-Force` required for Delete/Move).
- **No hardcoded tenant data**: everything is discovered from the signed-in account; works in any tenant.

## Quick start

```powershell
.\src\AppManager.ps1 -InstallPrerequisites   # checks and installs Node.js, the ms CLI, Git, Azure CLI
# or install only the ms CLI yourself:
npm i -g @microsoft/cmr-cli          # provides the 'ms' command
ms auth login                        # sign in as a tenant admin
az login --tenant <your-tenant-id>   # optional but recommended (environments, names, setup)
.\src\AppManager.ps1 -SetupAdminApp  # one time per tenant, enables Block/Unblock and live status
.\src\AppManager.ps1                 # open the dashboard
```

## Gaps in the admin center and how App Manager fills them

The Microsoft 365 admin center **Apps > All apps** page is the official place to see Copilot Managed Runtime apps. It's good for looking at one app, but admins managing many apps across many environments hit these gaps.

| # | Gap in the admin center today | How App Manager fills it |
|---|---|---|
| 1 | **One app at a time.** Block and Delete are per app. | Check any number of apps (or use the header checkbox to select all) and run the action once. Progress shows "action n/total", failures don't stop the batch, and a summary is logged. |
| 2 | **No sharing actions.** You can't share, withdraw access or change owners from All apps; it means using the CLI app by app. | Share, Withdraw and Reshare at play, edit or test level, plus Add/Remove owner, for many apps and many users or groups at once. |
| 3 | **No "who has access" view.** You can't see who each app is shared with across the tenant. | **Sharing & permissions** tab and CSV: owner, every user/group/service principal per access level, tenant-wide share links (with redemption count), granted on and granted by. |
| 4 | **No way to move an app to another environment.** | **Copy** and **Move** to any non-default environment, in bulk. The source is cloned, pushed to a new platform-managed repo and deployed. |
| 5 | **Moving loses access.** Even manually, a recreated app starts with no shares. | **Keep sharing & owners** (on by default) re-applies edit/play/test access, the original owner and the share link. On Move, the source is **not deleted** if access can't be fully restored. |
| 6 | **Stale and abandoned apps are hard to find.** | **Idle days** column and views for apps not used in 30/90/180+ days, then bulk Block or Delete. |
| 7 | **Orphaned apps** (owner left the company) aren't highlighted. | **Orphans** finds apps whose owner no longer exists in Entra ID and that have no other editor, selects them and assigns a new owner in one step. |
| 8 | **No risk view.** | **Risk** column, "Risky apps" view and Risk report: tenant-wide links, guest access, custom backend, sensitive connectors, flagged npm packages. Rules are configurable. |
| 9 | **Component details are per app.** | Components report: one row per connector (with tables), npm package and custom backend, across all selected apps. |
| 10 | **No audit trail of admin actions** you can export. | Every live change is appended to `app-manager-audit.csv`: time, operator, dashboard or CLI, action, app, result, details, error. |
| 11 | **No automation.** Nothing to schedule or script. | Headless mode: `-Action`, `-AppIds`, `-AppIdsFile` (CSV with a per-row Action), `-Preview` dry run, exit codes for schedulers. |
| 12 | **Status can lag.** The All apps inventory index can be ~15 minutes behind. | Refresh reads each app's **live** block status when admin sign-in is available, so counts match reality right after a change. |
| 13 | **No safe preview.** | **Dry run** toggle in the dashboard and `-Preview` on the command line show exactly what would run, with no changes. |

### What still needs the admin center

- **Usage and Monitor charts** (app open success rate, sessions, latency, alert rules). The dashboard's **Usage / Monitor** button copies the selected App IDs and opens the All apps page.
- **Integrated apps** and Power Platform canvas/model-driven apps are out of scope.

## Features

### Dashboard

- **Summary cards:** Total apps, Active, Blocked, Environments, Shared beyond owner, Not used 90+ days, At risk.
- **Filters:** Environment, View (All, Active, Blocked, Not used 30/90/180+ days, Orphan candidates, Risky apps, Shared beyond owner, Shared tenant-wide) and free-text search (name, owner, environment, app ID).
- **Apps grid:** Name, Status (colour-coded), Owner, Environment name, Location, Shared, Risk, Idle days, Created/Modified (by), Last used, App ID. Right-click a column header to show/hide columns. Click the Select column header to check or clear every visible row.
- **Activity log** and a status line with a progress bar for every bulk action.
- **Dry run** toggle: actions are only logged, nothing is changed.

### Data sources

| Data | Source |
|---|---|
| Apps you can play/edit, environment, clone URL | `ms app list` |
| Owner, created/modified (by), location, sharing counts, connectors, npm packages, custom backend, last used, blocked flag | Power Platform inventory query (same source as the admin center All apps page) |
| Live block status, details for apps missing from the index | Per-app Managed Apps endpoint (needs the admin app registration) |
| Environment names | Power Platform admin environments API (`az` token) |
| User display names | Microsoft Graph |

### Actions (all bulk)

| Group | Actions |
|---|---|
| Governance | Block, Unblock, Delete (with confirmation) |
| Access | Share, Withdraw, Reshare (play / edit / test), Add owner, Remove owner |
| Share links | Create tenant-wide link (URLs copied to clipboard), Revoke all links, Revoke selected link rows from the Sharing tab |
| Environments | Copy, Move (optionally keeping sharing, owner and share link) |
| Bulk file | **Run CSV...**: per-row Action, Principals, Access, TargetEnvironmentId |

### Reports (CSV)

| Report | Contents |
|---|---|
| Inventory | Every column in the grid plus risk, idle days, orphan status |
| Sharing & permissions | One row per principal per access level, plus owner and share links |
| Components | One row per connector (with tables), npm package, custom backend |
| Orphans | Owner in directory yes/no, other editors, status |
| Risk | Risk score and flags, sorted highest first |
| Stale | Apps idle N+ days (`-StaleDays`, default 90) |
| Audit log | Every live change (`app-manager-audit.csv`) |

### Copy / Move pipeline

1. Read source sharing (if keeping access).
2. `ms app clone` the source.
3. Copy the source, excluding `.git`, `node_modules`, `dist`, `ms.config.json`.
4. `ms app init --repo native` in the target environment.
5. Commit and push to the new platform-managed repo.
6. `ms app deploy` (the platform builds the app; retries transient errors).
7. Re-apply sharing, owner and share link.
8. Move only: delete the source, unless access restore failed.

If any step fails, the half-created target app is deleted automatically.

### Safety and multi-tenant design

- Every destructive action asks for confirmation; headless Delete/Move needs `-Force`.
- Failures on one app never stop the rest of a batch.
- No tenant, user or app IDs are stored in the script. The tenant comes from the active `ms` account; the admin client ID from `-AdminClientId`, `APPMANAGER_CLIENT_ID`, `appmanager.settings.json` (per tenant) or a lookup by name.
- The admin refresh token is cached per tenant, encrypted with Windows DPAPI (current user only).

## Prerequisites

### Software (on the admin's Windows PC)

| Requirement | Required? | Why | Install | Check |
|---|---|---|---|---|
| Windows 10/11 | Yes | Dashboard uses Windows Forms | – | – |
| Windows PowerShell 5.1 or PowerShell 7+ | Yes | Runs the script (tested on 5.1 and 7.6) | Built into Windows / `winget install Microsoft.PowerShell` | `$PSVersionTable.PSVersion` |
| Node.js LTS with npm | Yes | Installs the `ms` CLI | `winget install OpenJS.NodeJS.LTS` | `node -v` |
| **Copilot Managed Runtime CLI (`ms`)** | **Yes** | Lists apps; share, owners, clone, deploy, delete | `npm i -g @microsoft/cmr-cli` | `ms --version` |
| Git for Windows (includes Git Credential Manager) | For Copy/Move | Pushes the source to the new app's repository | `winget install Git.Git` | `git --version` |
| **Azure CLI (`az`)** | Recommended | Environment names, user names, `-SetupAdminApp`; fallback token for inventory reads | `winget install Microsoft.AzureCLI` | `az version` |

No PowerShell modules from the PowerShell Gallery are needed; the script only uses components built into Windows and .NET.

#### Automatic check and install

The script checks these tools for you:

- **`-InstallPrerequisites`** lists what's installed, installs anything missing (winget for Node.js, Git and Azure CLI; npm for the `ms` CLI), shows the result and exits. Exit code `0` means all required tools are present.

  ```powershell
  .\src\AppManager.ps1 -InstallPrerequisites
  ```

- **Dashboard start:** if the `ms` CLI is missing, the dashboard lists the missing tools and offers to install them.
- **`-SelfTest`** includes a `prerequisites` list showing each tool as OK or missing.

Installing needs `winget` (App Installer, included in Windows 10/11) and may ask for administrator approval. If a tool still isn't found right after installing, open a new PowerShell window so PATH is refreshed.

### Sign-ins

```powershell
ms auth login                          # the account App Manager acts as
az login --tenant <tenant-id>          # same tenant as the ms account
```

- The script reads the tenant from the active `ms` account. If you use several accounts or tenants, see [Working with multiple tenants](#6-working-with-multiple-tenants).
- **Copy/Move** may open a one-time Git Credential Manager sign-in the first time you push to each environment.
- **Block/Unblock and live status** use a separate admin sign-in (device code) the first time; it's cached per tenant.

### Roles

| Task | Role needed |
|---|---|
| View all apps, block/unblock, delete | Global Administrator or Power Platform Administrator (a "Manage" role for Copilot Managed Runtime) |
| Share, owners, copy/move | Admin roles above, or edit access to the apps; maker access in the target environment |
| `-SetupAdminApp` (one time) | Application Administrator or Global Administrator (creates an app registration and grants admin consent) |

### One-time admin app registration (per tenant)

Block/Unblock and live status need delegated permissions the `ms` CLI and Azure CLI don't have. Run once:

```powershell
.\src\AppManager.ps1 -SetupAdminApp
```

It creates (or finds) an Entra app registration named **App Manager Dashboard**:

- public client, no secrets, single tenant
- delegated permissions: Power Platform API `ManagedApps.ReadWrite.All`, `ResourceQuery.Resources.Read`; Microsoft Graph `User.ReadBasic.All`
- tenant-wide admin consent

The client ID is saved in `appmanager.settings.json` next to the script. To use an existing registration instead, pass `-AdminClientId <id>` or set `APPMANAGER_CLIENT_ID`.

### Environment requirements

- **Copy/Move targets** must be non-default environments. The platform refuses new apps in the default environment (`DefaultEnvironmentCreationNotAllowed`).
- The source app must have its source in a platform-managed repository (with `package.json` and a `build` script). Apps without source can't be copied.

## How to run

If scripts are blocked on your PC, prefix commands with
`powershell.exe -ExecutionPolicy Bypass -File` instead of `.\`.

### 1. Check your setup

```powershell
.\src\AppManager.ps1 -SelfTest
```

Prints the CLI path, signed-in account, environment count, app count and prerequisite status as JSON. If something is missing, run `.\src\AppManager.ps1 -InstallPrerequisites`.

### 2. Dashboard

```powershell
.\src\AppManager.ps1
```

1. The dashboard signs you in (if needed) and loads all apps.
2. Pick apps: tick the boxes, or click the **Select** column header to select all visible apps.
3. Choose an action in the bottom panel. Turn on **Dry run** first to preview.
4. Use **Load details** for live block status right after changes made elsewhere.
5. Reports land in the current folder; the **Audit log** button opens the change log.

Typical tasks:

| Task | Steps |
|---|---|
| Block risky apps | View: *Risky apps* > select all > **Block** |
| Clean up stale apps | View: *Not used 180+ days* > select > **Delete** |
| Fix orphaned apps | **Orphans** > enter new owner when prompted |
| Who can access what | **Sharing report** (or the Sharing & permissions tab) > **Export CSV** |
| Move apps to another environment | Select > choose Target > keep **Keep sharing & owners** ticked > **Move** |

### 3. Bulk from CSV

Use `samples/bulk-actions-sample.csv` as a template:

```csv
AppId,Action,Principals,Access,TargetEnvironmentId
<app-id>,Block,,,
<app-id>,Share,user1@contoso.com;group@contoso.com,play,
<app-id>,AddOwner,newowner@contoso.com,,
<app-id>,Move,,,<target-environment-id>
```

- Only `AppId` is required; empty columns fall back to the dashboard fields or command-line parameters.
- Separate multiple principals with `;`. Use `*` as AppId for all apps. Lines starting with `#` are ignored.
- A plain text file with one App ID per line also works.

Dashboard: **Run CSV...**. Command line: see below.

### 4. Command line (headless)

```powershell
# Preview a CSV plan (no changes)
.\src\AppManager.ps1 -AppIdsFile .\plan.csv -Preview

# Run it
.\src\AppManager.ps1 -AppIdsFile .\plan.csv

# Single action on specific apps
.\src\AppManager.ps1 -Action Block -AppIds <id1>,<id2>
.\src\AppManager.ps1 -Action Share -AppIds <id> -Principals "a@contoso.com;b@contoso.com" -Access edit
.\src\AppManager.ps1 -Action Move -AppIds <id> -TargetEnvironmentId <env-id> -Force

# Reports for all apps
.\src\AppManager.ps1 -Action RiskReport -OutputFolder C:\Reports
.\src\AppManager.ps1 -Action StaleReport -StaleDays 180
```

**Actions:** Block, Unblock, Delete, Share, Unshare, Reshare, AddOwner, RemoveOwner, Copy, Move, CreateLink, RevokeLinks, InventoryReport, SharingReport, OrphanReport, RiskReport, StaleReport.

**Exit codes:** `0` success, `1` one or more failures, `2` invalid input or a safety stop (for example Delete/Move without `-Force`).

#### Parameters

| Parameter | Purpose |
|---|---|
| `-Action`, `-AppIds`, `-AppIdsFile` | What to run and on which apps |
| `-Principals`, `-Access` | Users/groups and access level (play, edit, test) |
| `-TargetEnvironmentId` | Copy/Move target |
| `-Preview` | Dry run |
| `-Force` | Required for Delete/Move headless |
| `-NoPreserveAccess` | Copy/Move without re-applying sharing and owner |
| `-StaleDays` | Threshold for stale views/report (default 90) |
| `-OutputFolder`, `-AuditLogPath` | Where reports and the audit log go |
| `-SensitiveConnectors`, `-FlaggedNpmPackages` | Risk rules |
| `-AdminClientId`, `-AdminTenantId`, `-AdminAppName` | Override admin app discovery |
| `-SetupAdminApp` | One-time app registration setup |
| `-InstallPrerequisites` | Check and install Node.js, the ms CLI, Git and Azure CLI |
| `-SelfTest` | Setup check |

### 5. Scheduling

Run reports unattended with Windows Task Scheduler, for example daily:

```powershell
$action = New-ScheduledTaskAction -Execute "powershell.exe" `
  -Argument '-NoProfile -ExecutionPolicy Bypass -File "C:\Tools\AppManager\src\AppManager.ps1" -Action InventoryReport -OutputFolder "C:\Reports"'
Register-ScheduledTask -TaskName "App Manager inventory" -Action $action -Trigger (New-ScheduledTaskTrigger -Daily -At 7am)
```

The task runs as your user, so the `ms` and admin sign-ins must already be cached.

### 6. Working with multiple tenants

App Manager always works against the tenant of the **active `ms` CLI account**. To manage another tenant:

1. **Sign in to the other tenant** with the `ms` CLI (or switch if already cached):

   ```powershell
   ms auth login                                          # admin account of the other tenant
   ms auth status                                         # lists cached accounts; the active one is marked
   ms auth switch --account admin@othertenant.onmicrosoft.com
   ```

2. **Sign in Azure CLI to the same tenant** (environment names, user names, setup):

   ```powershell
   az login --tenant <other-tenant-id>
   ```

3. **Run the one-time setup** in that tenant (reuses an existing "App Manager Dashboard" registration if found):

   ```powershell
   .\src\AppManager.ps1 -SetupAdminApp
   ```

4. **Close any open dashboard and start it again**. A running dashboard keeps the tenant it started with; the header shows the active account.

   ```powershell
   .\src\AppManager.ps1
   ```

Notes:

- The first Block/Unblock or **Load details** in a new tenant may ask for a one-time device-code sign-in. It's cached **per tenant**, so switching back doesn't ask again.
- The first Copy/Move into each environment of the new tenant may open a Git Credential Manager sign-in.
- Client IDs are stored per tenant in `appmanager.settings.json`; no tenant data is hardcoded in the script.
- **Switching back:** `ms auth switch --account <first account>`, `az login --tenant <first tenant>` if needed, then restart the dashboard. No setup is needed again.
### Files the script creates

| File | Contents | Commit to git? |
|---|---|---|
| `app-manager-audit.csv` | Audit log | No |
| `appmanager.settings.json` | Admin client ID per tenant | No |
| `app-*.csv` | Reports | No |
| `cmr-app-manager-work\` | Temporary clones for Copy/Move | No |
| `%USERPROFILE%\.ms-cli\appmanager-token-<tenant>.dat` | Encrypted admin refresh token | No (outside repo) |

## Known limitations

| Limitation | Reason | Workaround |
|---|---|---|
| No Copy/Move into a **default environment** | Platform rule: `DefaultEnvironmentCreationNotAllowed`. Earlier CLI versions/service behaviour allowed it. | Use a dedicated or personal environment as the target. |
| Apps without source in a platform-managed repo can't be copied | Copy rebuilds the app from its repository | Export source manually and use `ms app init` |
| Copy/Move always uses platform-managed git, not zip upload | Zip upload (`--repo none`) fails with HTTP 502 unless the target environment has `AllowExternalArtifactDeployment` turned on | None needed; the git route works without that setting |
| Copy creates a new App ID and new share link URL | It's a new app | Share the new link; the report lists it |
| Usage/Monitor charts not in the dashboard | Not available through the CLI | **Usage / Monitor** button opens the admin center |
| Live status can't be read in some personal/developer environments | Endpoint returns 403 there | The inventory status is used instead |
| Inventory index lags ~15 minutes, and may miss apps in default environments | Service behaviour | **Load details** / Refresh reads live status |
| Block/Unblock and inventory use endpoints the admin center calls | Not formally documented | May need updates if Microsoft changes them |
| Windows only | Windows Forms UI and Windows DPAPI token encryption | None; headless mode also needs Windows |

## Repository layout

| Path | Contents |
|---|---|
| `src/AppManager.ps1` | The dashboard and headless engine (single file) |
| `samples/bulk-actions-sample.csv` | Template for CSV-driven bulk runs |
| `docs/images/` | Screenshots |

## Disclaimer

Provided as-is, without warranty. Test with **Dry run** (or `-Preview`) first, and review the audit log after live runs. You're responsible for actions run against your tenant.
