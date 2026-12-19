# EPM Set Configuration Backup Script

A PowerShell script that **backs up** the configuration of one or more CyberArk Endpoint Privilege Manager (EPM) sets to files, and **restores** a backup into a set. Use it to recover if a set, or policies in a set, are deleted by mistake.

It authenticates with **OAuth2 through CyberArk Identity (ISPSS)** and runs on **Windows PowerShell 5.1** and **PowerShell 7.x** (Windows, macOS and Linux). Backups can run unattended, for example as a scheduled task.

> **Disclaimer:** This is a sample script provided for educational purposes only. Use it at your own risk. The author assumes no liability for any damages or issues caused by its use. Test a restore against a non-production set before you need it.

---

## Table of contents

- [What it backs up](#what-it-backs-up)
- [What it cannot back up or restore](#what-it-cannot-back-up-or-restore)
- [Prerequisites](#prerequisites)
- [Backing up](#backing-up)
- [Scheduled (unattended) backups](#scheduled-unattended-backups)
- [Backup contents](#backup-contents)
- [Restoring](#restoring)
- [After a restore](#after-a-restore)
- [Troubleshooting](#troubleshooting)
- [APIs used](#apis-used)

---

## What it backs up

For each set you choose:

| Item | Restorable |
|---|---|
| All application policies (full definitions, in policy order) | Yes, except default policies (see below) |
| All application groups (full definitions) | Yes |
| General agent configuration | Yes |
| List of computer-specific agent configurations | No, kept for reference only |

**Backup mode is read-only.** It makes no changes to EPM.

## What it cannot back up or restore

| Item | Reason |
|---|---|
| The set itself, its computers/agents, computer groups, users and roles | Create a new set in the EPM console, then restore into it. Agents must be pointed at the new set. |
| Default policies (types 1, 2, 3, 7, 8, e.g. `[PM Detect]`) | They are saved in the backup, but the *Create policy* API can't create them. They already exist in every set, so compare their settings with the backup and adjust them by hand. |
| Policy targets (specific computers / computer groups) | Agent and group IDs change. These policies are restored **inactive** and **applied to all computers** (or skipped, if you choose). Re-target them before activating. |
| Computer-specific agent configurations | Tied to agent IDs that change when agents re-register. |
| Custom end-user dialogs | No API is used for them. Restored policies fall back to the default dialog of the same type. |
| Secret keys (e.g. the `SecretKey` of a Privilege Cloud integration policy) | EPM only returns them encrypted. During restore you are asked to re-enter the original 30-character key. Press Enter to skip that policy and recreate it in the console. |

## Prerequisites

| Requirement | Notes |
|---|---|
| Windows PowerShell 5.1 or PowerShell 7.x | No extra modules required. |
| Service user in **Identity Administration** | e.g. `svc-epm-api@yourtenant.cyberark.cloud` |
| Custom **EPM API web app** (OAuth2 client) in Identity | You need its **app alias**. |
| Service user **bound to the web app** | Identity Admin → the web app → **Tokens** tab. |
| Service user assigned to an **EPM role** | **Backup:** view policies, application groups and agent configuration on the sets you back up. **Restore:** also create policies and application groups, and update agent configuration, on the destination set. |

## Backing up

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass   # if needed, this session only
.\EPM-BackupSetConfiguration.ps1
```

1. Choose **[1] Backup**.
2. Enter the Identity subdomain, OAuth app alias, service user and password.
3. Choose how to reach the EPM API (regional, tenant URL or custom). These options work the same way as in [EPM-Copy Set Configuration](../EPM-Copy%20Set%20Configuration).
4. Pick the set(s) to back up: one or more numbers or Set IDs separated by commas, or `all`.
5. Choose the parent folder (default: Desktop) and whether to create a `.zip`.

Keep the backup somewhere other than the machine that made it. It contains your full policy definitions, so protect it as you would any other security configuration.

## Scheduled (unattended) backups

When `-Mode Backup`, the connection details, the sets and `-OutputPath` are all supplied as parameters, the script runs without any prompts. It exits with code `0` on success and `2` if anything failed to export.

```powershell
# One time, as the account the scheduled task will run as (Windows encrypts this file with DPAPI)
Get-Credential | Export-Clixml -Path C:\Secure\epm-backup-cred.xml

# Scheduled task action
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "C:\Scripts\EPM-BackupSetConfiguration.ps1" `
    -Mode Backup -IdentityTenant abc1234 -AppAlias EPMAPIApp `
    -Credential (Import-Clixml C:\Secure\epm-backup-cred.xml) `
    -ApiBaseUrl https://api-na.epm.cyberark.cloud/API `
    -AllSets -OutputPath D:\EPMBackups -Zip
```

| Parameter | Description |
|---|---|
| `-Mode` | `Backup` or `Restore`. |
| `-IdentityTenant` | Identity subdomain (`abc1234`) or full host name. |
| `-AppAlias` | OAuth app alias. |
| `-Credential` | Service user `PSCredential`. |
| `-ApiBaseUrl` | e.g. `https://api-na.epm.cyberark.cloud/API` or `https://mycompany.epm.cyberark.com/EPM/API`. |
| `-SetId` | One or more Set IDs to back up. |
| `-AllSets` | Back up every set the service user can see. |
| `-OutputPath` | Parent folder for the timestamped backup folder. |
| `-Zip` | Also write a `.zip` of the backup. |
| `-BackupPath` | Restore only: the backup folder or `.zip` to restore from. |

> **macOS / Linux:** `Export-Clixml` does **not** encrypt the password outside Windows. Use a secret store such as `Microsoft.PowerShell.SecretManagement` instead.

Old backups are not removed automatically. Clean up old folders and zips as your retention policy requires.

## Backup contents

```
EPM-SetBackup_20261218_093000/
└── Workstations_f90329d9-..../
    ├── Manifest.json                     set name/ID, date, counts, error count
    ├── Policies.json                     every policy: { Summary, Policy }
    ├── ApplicationGroups.json            every application group: { Summary, Group }
    ├── AgentConfiguration.json           general agent configuration
    ├── ComputerAgentConfigurations.json  computer-specific configurations (reference only)
    └── BackupReport.csv                  one row per item: Exported / Error
EPM-SetBackup_20261218_093000.zip         (optional)
```

If an item fails to export, it is recorded in `BackupReport.csv` and counted in `Manifest.json`, and the backup carries on with the remaining items.

## Restoring

1. **If the set was deleted, create a new set first** in the EPM console, so there is a set to restore into.
2. Run the script and choose **[2] Restore**.
3. Enter the backup location. Any of these is accepted:
   - a set folder (the one containing `Manifest.json`)
   - the parent `EPM-SetBackup_<timestamp>` folder (you pick the set if it holds more than one)
   - the `.zip`, which is extracted next to itself
4. Sign in and choose the **destination** set.
5. Choose what to restore: **application groups and policies**, **general agent configuration**, or **both**.
6. Answer the options:

| Prompt | Default | Effect |
|---|---|---|
| Restore policies that targeted specific computers/groups? | **Yes** | Created **inactive** and **applied to all computers**. Choose **No** to skip them. |
| If a policy name already exists | **Skip** | **Rename** creates `Name (restored)`. |
| Seconds between write calls | **6** | Keeps within the EPM limit of 20 calls per 2 minutes. |

7. Review the preview and type `yes` to proceed.

### How a restore works

- **Application groups:** a group with the same name in the destination is reused. Otherwise the group is created, after any groups it references.
- **Policies:** created in their original order, except that a policy referenced by other policies is created before them. For example, a Software Distributor policy used in a *file origin* pattern (`softwareDistributorId`) is created first. Application group IDs and policy references are rewritten to the destination's IDs; a reference to a policy that already exists in the destination (by name) points at that one. Inline application IDs and nested rule IDs (e.g. `AccessControl` restriction rules) are cleared, as the API requires. Custom end-user dialogs that the destination doesn't have fall back to the default dialog. A policy that needs a group or policy which couldn't be restored is skipped, with the reason recorded.
- **Agent configuration:** the destination's current general configuration is saved to `DestinationAgentConfiguration_BEFORE_RESTORE_<setId>.json`, then replaced with the backup's.
- **Safe to re-run:** anything that already exists (by name) is skipped. You can also restore into the **original** set to recover individual policies that were deleted; only the missing ones are recreated.

Restore results are written to a `Restore_<timestamp>_<destination>` folder inside the backup's set folder: `Report.csv`, `ApplicationGroupMap.csv` and the saved agent configuration.

## After a restore

1. Review the restored policies and application groups in the EPM console.
2. Re-target every policy flagged *"Created INACTIVE and applied to ALL computers"*, then activate it.
3. Compare default policies and any custom end-user dialogs with the backup and adjust them by hand.
4. If you restored into a new set, point agents at it (for example by redeploying or reconfiguring them with the new set's installation key), then push active policies.

## Troubleshooting

| Symptom | Likely cause / fix |
|---|---|
| `OAuth2 authentication failed` | Check the subdomain, app alias and credentials. Confirm the service user is bound to the web app (**Tokens** tab) and assigned to an EPM role. |
| `Could not list sets` | Wrong API location or region, or the role has no set access. You can still enter Set IDs (but not use `-AllSets`). |
| `HTTP 401` / `403` on a set | The service user's EPM role lacks permission on that set. |
| `HTTP 429` | Rate limited. The script waits and retries automatically. Increase the write delay if it happens often. |
| `No Manifest.json found` | Point `-BackupPath` at the backup folder, a set folder inside it, or the `.zip`. |
| `Input parameter for Applications[{n}].id ... is invalid` | The policy references an application group that wasn't in the backup (e.g. a built-in group). Create or rename a group of that name in the destination, then re-run the restore. |
| `You cannot create a new restriction rule while providing an Id` | Nested rule IDs under `AccessControl` are cleared automatically. If you still see this, another section of the policy holds rule IDs. Inspect the policy in `Policies.json`. |
| `...softwareDistributorId=... value is invalid` | The referenced Software Distributor policy wasn't restored (see its row in `Report.csv`). Restore it, or create a policy of the same name in the destination, then re-run. |
| `size must be between 30 and 30` / `must match "^[a-zA-Z0-9!@#$%]*$"` | The policy's secret key wasn't a valid 30-character key. Re-run and enter the original key, or recreate the policy in the console. |
| Exit code `2` from a scheduled backup | At least one item failed to export. Check `BackupReport.csv` in each set folder. |
| Script blocked from running | `Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass`, or `Unblock-File .\EPM-BackupSetConfiguration.ps1`. |

## APIs used

All paths are relative to the EPM API base URL.

| Method | Path | Used by |
|---|---|---|
| `GET` | `/Sets` | Both |
| `POST` | `/Sets/{setId}/Policies/Server/Search` | Both |
| `GET` | `/Sets/{setId}/Policies/Server/{policyId}` | Backup |
| `POST` | `/Sets/{setId}/Policies/Server` | Restore |
| `POST` | `/Sets/{setId}/Policies/ApplicationGroups/Search` | Both |
| `GET` | `/Sets/{setId}/Policies/ApplicationGroups/{id}` | Backup |
| `POST` | `/Sets/{setId}/Policies/ApplicationGroups` | Restore |
| `POST` | `/Sets/{setId}/Policies/AgentConfiguration/Search` | Backup |
| `GET` | `/Sets/{setId}/Policies/AgentConfiguration/{id}` | Both |
| `PUT` | `/Sets/{setId}/Policies/AgentConfiguration/{id}` | Restore |

OAuth token endpoint: `https://<subdomain>.id.cyberark.cloud/oauth2/token/<appAlias>`

See also: [Policy APIs](https://docs.cyberark.com/epm/latest/en/content/webservices/policyapis.htm) · [Copy agent configuration to other sets](https://docs.cyberark.com/epm/latest/en/content/webservices/copyconfigtootherset.htm)
