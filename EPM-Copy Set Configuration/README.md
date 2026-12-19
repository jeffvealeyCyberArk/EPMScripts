# EPM Set Configuration Copy Script

An interactive PowerShell script that exports **application policies**, the **application groups** they depend on, and the **general agent configuration** from one CyberArk Endpoint Privilege Manager (EPM) set and copies them into another set.

It authenticates with **OAuth2 through CyberArk Identity (ISPSS)** and runs on **Windows PowerShell 5.1** and **PowerShell 7.x** (Windows, macOS and Linux).

> **Disclaimer:** This is a sample script provided for educational purposes only. Use it at your own risk. The author assumes no liability for any damages or issues caused by its use. Test against a non-production set first.

---

## Table of contents

- [What it does](#what-it-does)
- [What it does not copy](#what-it-does-not-copy)
- [Prerequisites](#prerequisites)
- [Quick start](#quick-start)
- [Walkthrough of the prompts](#walkthrough-of-the-prompts)
- [How set-specific references are handled](#how-set-specific-references-are-handled)
- [Output files](#output-files)
- [Re-running the script](#re-running-the-script)
- [After the copy](#after-the-copy)
- [Troubleshooting](#troubleshooting)
- [APIs used](#apis-used)
- [References](#references)

---

## What it does

1. Signs in to CyberArk Identity with a service user (OAuth2 client credentials flow) and refreshes the token automatically during long runs.
2. Lists the EPM sets the service user can see and lets you pick a **source** and a **destination** set.
3. Exports the source set's policies, the application groups they use, and its general agent configuration to JSON on disk.
4. Optionally copies them into the destination set:
   - **Application groups**: matched by name in the destination. Missing custom groups are created.
   - **Policies**: created in the source set's order, except that a policy referenced by other policies (e.g. a Software Distributor) is created before them. Every source-set reference is rewritten or cleared (see [below](#how-set-specific-references-are-handled)).
   - **General agent configuration**: the destination's current configuration is backed up, then replaced with the source's.
5. Shows a preview of every planned change and requires you to type `yes` before writing anything.
6. Writes a `Report.csv` listing every item as **Created**, **Updated**, **Skipped** or **Error**, with the reason.

## What it does not copy

| Item | Reason |
|---|---|
| Default policies (types 1, 2, 3, 7, 8, e.g. `[PM Detect]`, `[AC Block]`) | Not supported by the EPM *Create policy* API. They already exist in every set. |
| Computer-specific (custom) agent configurations | Each one is tied to an agent ID in the source set. |
| Custom end-user dialogs | No API is used for them. Policies that reference one fall back to the default dialog of the same type. |
| Secret keys (e.g. the `SecretKey` of a Privilege Cloud integration policy) | EPM only returns them encrypted. You are asked to re-enter the original 30-character key. Press Enter to skip that policy and recreate it in the console. |
| Policies whose name already exists in the destination | Skipped by default so the script is safe to re-run (optional rename mode available). |

## Prerequisites

### PowerShell

- Windows PowerShell **5.1** or PowerShell **7.x**
- No extra modules are required.

### CyberArk Identity / EPM

| Requirement | Notes |
|---|---|
| Service user in **Identity Administration** | e.g. `svc-epm-api@yourtenant.cyberark.cloud` |
| Custom **EPM API web app** (OAuth2 client) in Identity | You need its **app alias**. |
| Service user **bound to the web app** | Identity Admin → the web app → **Tokens** tab. |
| Service user assigned to an **EPM role** | Needs permission to view, create and update policies and application groups, and to view and update agent configuration, on **both** the source and destination sets. |

### Information you will be asked for

| Prompt | Example |
|---|---|
| Identity tenant subdomain | `abc1234` (from `abc1234.id.cyberark.cloud`) |
| OAuth app alias | `EPMAPIApp` |
| Service user | `svc-epm-api@mycompany.cyberark.cloud` |
| Service user password | entered as a secure string, never echoed |
| EPM API location | Regional host (e.g. `na`) or tenant name (e.g. `mycompany`) |

## Quick start

```powershell
# 1. Download the script
# 2. If needed, allow it to run in this session only
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass

# 3. Run it
.\EPM-CopySetConfiguration.ps1
```

**First time?** Choose **Export only** as the run mode. It saves everything to disk and makes no changes, so you can review the JSON before copying.

## Walkthrough of the prompts

### 1. Authentication

```
Enter Identity tenant subdomain (e.g., 'abc1234' from abc1234.id.cyberark.cloud): abc1234
Enter OAuth app alias (configured in Identity Administration): EPMAPIApp
Enter service user (e.g., svc-epm-api@mycompany.cyberark.cloud): svc-epm-api@mycompany.cyberark.cloud
Enter service user password: ********
```

A full host name (e.g. `abc1234.id.cyberark.cloud`) is also accepted for the subdomain.

### 2. EPM API location

```
Select how to reach the EPM API:
  [1] Tenant URL  - https://<name>.epm.cyberark.com/EPM/API
  [2] Regional API - https://api-<region>.epm.cyberark.cloud/API
  [3] Custom API base URL
```

| Option | Use when |
|---|---|
| **2 – Regional API** | Your tenant is on ISPSS. Enter the region code, e.g. `na`, `eu`, `uk`, `au`, `in`, `jp`, `sg`, `ca`. |
| **1 – Tenant URL** | You reach the EPM API through `<name>.epm.cyberark.com`. |
| **3 – Custom** | Any other URL, e.g. a government cloud endpoint. Enter the full base, ending in `/API` or `/EPM/API`. |

### 3. Source and destination sets

```
Select the SOURCE set:
  [ 1] macOS                                    8e8e4af0-....
  [ 2] Test                                     621f8b43-....
  [ 3] Workstations                             f90329d9-....
  Or paste a Set ID directly.
SOURCE set (number or Set ID): 1
```

Pick by number or paste a Set ID. The script exits if the source and destination are the same set.

### 4. What to copy

```
  [1] Application policies
  [2] General agent configuration
  [3] Both
```

Selecting **Application policies** automatically includes any application groups those policies need.

### 5. Run mode

```
  [1] Export only - save source JSON to disk, make no changes
  [2] Export and copy into the destination set
```

### 6. Copy options (copy mode only)

| Prompt | Default | Effect |
|---|---|---|
| Copy policies that target specific computers/groups? | **No** | If **Yes**, they are created **inactive** and **applied to all computers** (the API requires a target). Re-target them before activating. |
| Create missing application groups in the destination? | **Yes** | If **No**, policies that need a missing group are skipped. |
| If a policy name already exists | **Skip** | **Rename** creates `Name (copy)`, `Name (copy 2)`, ... |
| Seconds between write calls | **6** | Keeps within the EPM limit of 20 calls per 2 minutes. |
| Output folder | `Desktop\EPM-SetCopy_<timestamp>` | Where exports, backups and the report are written. |

### 7. Preview and confirm

The script lists the application groups and policies it will create, every skipped policy with its reason, and an estimated run time. Type `yes` to proceed. Anything else cancels, and the exported files stay on disk.

## How set-specific references are handled

Policy definitions contain IDs that only mean something in the source set. The script fixes these before creating each policy:

| Reference | Handling |
|---|---|
| Policy `Id` | Cleared; EPM assigns a new one. |
| Inline application definitions (`Applications[].Id`) | Cleared; the API requires an empty Id on create. |
| Application group references (in `Applications` or parent-process `ApplicationGroupId` patterns) | Rewritten to the destination group's ID. Groups are matched by name, or created first (including groups referenced by other groups). |
| Nested rules (restriction rules under `AccessControl`) | Ids cleared before create, as the API requires (otherwise: *"You cannot create a new restriction rule while providing an Id"*). |
| References to other policies (e.g. a *file origin* pattern's `softwareDistributorId`) | The referenced policy is created first and the reference is rewritten to its new ID. If a policy of that name already exists in the destination, the reference points at it. If the referenced policy isn't copied, the referencing policy is skipped with the reason. |
| Secret keys (`SecretKey`) | Only returned encrypted, so you are prompted for the original key. Press Enter to skip the policy. |
| End-user dialogs (`UIOnStart`, `UIOnBlock`, `UIOnRestrictedObjectAccess`, ...) | If the destination doesn't have the dialog, the field is reset to the **default dialog** of the same type and the create is retried. Logged in `Report.csv`. |
| Computer / computer group targets | Policy skipped, or (if you opt in) created inactive and applied to all computers. |

For the general agent configuration, the script follows CyberArk's documented procedure: it reads the source set's configuration, sets its ID to the destination Set ID, and updates the destination.

## Output files

All files are written to the output folder you choose.

| File | Contents |
|---|---|
| `SourcePolicies_<setId>.json` | Full definitions of every exported source policy. |
| `SourceApplicationGroups_<setId>.json` | Definitions of the application groups that were created in the destination. |
| `SourceAgentConfiguration_<setId>.json` | The source set's general agent configuration. |
| `DestinationAgentConfiguration_BACKUP_<setId>.json` | The destination's agent configuration **before** it was replaced. Keep this. |
| `ApplicationGroupMap.csv` | Source group ID → destination group ID. |
| `Report.csv` | One row per item: `Category`, `Name`, `SourceId`, `Result`, `NewId`, `Detail`. |

## Re-running the script

The script is designed to be re-run safely:

- With **Skip** chosen for duplicate names, anything already copied is skipped by name.
- Application groups created by an earlier run are matched by name and reused, not duplicated.
- To retry only failed policies, run it again with the same choices. Only items not yet in the destination are attempted.

> **Agent configuration:** don't select it again if it already succeeded. A second run backs up the *already-copied* configuration, and your original destination backup is only in the first run's output folder.

## After the copy

1. Open the destination set in the EPM console and review the new policies and application groups.
2. **Re-target** any policy flagged *"Created INACTIVE and applied to ALL computers"* before activating it.
3. Check policies noted with *"Default end-user dialog used for: …"* and reassign custom dialogs if needed.
4. Activate policies as required and **push active policies to agents**.

## Troubleshooting

| Symptom | Likely cause / fix |
|---|---|
| `OAuth2 authentication failed` | Check the subdomain, app alias and credentials. Confirm the service user is bound to the web app (**Tokens** tab) and assigned to an EPM role. |
| `Could not list sets` | Wrong API location or region, or the role has no set access. You can still paste Set IDs. |
| `HTTP 401` / `403` on a set | The service user's EPM role lacks permission on that set. |
| `HTTP 429` | Rate limited. The script waits and retries automatically. Increase the write delay if it happens often. |
| `Cannot find alert in current set alert list` | Handled automatically (default dialog used). If it persists, the field wasn't found in the policy body. Inspect the policy in `SourcePolicies_*.json`. |
| `Input parameter for Applications[{n}].id ... is invalid` | The policy references an application group the script couldn't resolve (e.g. a built-in group not returned by the group search). Create or rename the group in the destination to match, then re-run. |
| `In the Targets section, at least one computer must be specified` | Should not occur with targeted policies copied in this version. Re-target in the console if it does. |
| `You cannot create a new restriction rule while providing an Id` | `AccessControl` rule Ids are cleared automatically. If you still see this, another section of the policy holds rule Ids. Inspect the policy in `SourcePolicies_*.json`. |
| `...softwareDistributorId=... value is invalid` | The referenced Software Distributor policy wasn't copied (see its row in `Report.csv`). Copy it, or create a policy of the same name in the destination, then re-run. |
| `size must be between 30 and 30` / `must match "^[a-zA-Z0-9!@#$%]*$"` | The policy's secret key wasn't a valid 30-character key. Re-run and enter the original key, or recreate the policy in the console. |
| Script blocked from running | Run `Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass` in the same session, or unblock the downloaded file with `Unblock-File .\EPM-CopySetConfiguration.ps1`. |

For anything else, check the `Detail` column in `Report.csv`. It contains the full API error message.

## APIs used

All paths are relative to the EPM API base URL.

| Method | Path | Purpose |
|---|---|---|
| `GET` | `/Sets` | List sets |
| `POST` | `/Sets/{setId}/Policies/Server/Search` | Get policies |
| `GET` | `/Sets/{setId}/Policies/Server/{policyId}` | Get policy details |
| `POST` | `/Sets/{setId}/Policies/Server` | Create policy |
| `POST` | `/Sets/{setId}/Policies/ApplicationGroups/Search` | Get application groups |
| `GET` | `/Sets/{setId}/Policies/ApplicationGroups/{id}` | Get application group details |
| `POST` | `/Sets/{setId}/Policies/ApplicationGroups` | Create application group |
| `POST` | `/Sets/{setId}/Policies/AgentConfiguration/Search` | Get agent configurations |
| `GET` | `/Sets/{setId}/Policies/AgentConfiguration/{id}` | Get agent configuration details |
| `PUT` | `/Sets/{setId}/Policies/AgentConfiguration/{id}` | Update agent configuration |

OAuth token endpoint: `https://<subdomain>.id.cyberark.cloud/oauth2/token/<appAlias>`

## References

- [Copy agent configuration to other sets and computers](https://docs.cyberark.com/epm/latest/en/content/webservices/copyconfigtootherset.htm)
- [Policy APIs](https://docs.cyberark.com/epm/latest/en/content/webservices/policyapis.htm)
- [Get policies](https://docs.cyberark.com/epm/latest/en/content/webservices/getpolicies.htm)
- [Create policy](https://docs.cyberark.com/epm/latest/en/content/webservices/createpolicy.htm)
- [Get application groups](https://docs.cyberark.com/epm/latest/en/content/webservices/getappgroups.htm)
- [Get agent configuration details](https://docs.cyberark.com/epm/latest/en/content/webservices/getagentconfigurationdetails.htm)
- [Update agent configuration](https://docs.cyberark.com/epm/latest/en/content/webservices/updateagentconfiguration.htm)
- [Application policy definitions](https://docs.cyberark.com/epm/latest/en/content/webservices/applicationpolicydefinitions.htm)
