# EPM Import from Agent Policy XML

Two tools that take an EPM agent's policy file (`vf_policies.xml`) and rebuild it in an **Idira Endpoint Privilege Manager (EPM)** set.

| Tool | What it does | How it gets into EPM |
|---|---|---|
| `EPM-ConvertPolicyXmlToEpmp.py` | Converts the **application policies** and **application groups** into an `.epmp` policy export file | You import the `.epmp` file in the EPM console |
| `EPM-ImportAgentConfigFromXML.ps1` | Applies the **agent configuration** and **exclusion lists** to a set's General agent configuration | REST API, with OAuth2 through CyberArk Identity (ISPSS). Runs on Windows PowerShell 5.1 and PowerShell 7.x (Windows, macOS and Linux). |

Use them when the policies and configuration exist only on an endpoint. For example:
- a set was deleted and there is no backup
- you are migrating from another EPM tenant or server you can no longer reach
- you want to rebuild a customer's configuration in a lab

If you still have access to the source set, use [EPM-Copy Set Configuration](../EPM-Copy%20Set%20Configuration) or [EPM-Backup Set Configuration](../EPM-Backup%20Set%20Configuration) instead. They copy more, directly, with no conversion.

> **Disclaimer:** These are sample scripts provided for educational purposes only. Use them at your own risk. The author assumes no liability for any damages or issues caused by their use. Test against a non-production set first.

---

## Table of contents

- [What is imported](#what-is-imported)
- [What is not imported](#what-is-not-imported)
- [Prerequisites](#prerequisites)
- [Tutorial](#tutorial)
  - [Step 1: Get vf_policies.xml from an endpoint](#step-1-get-vf_policiesxml-from-an-endpoint)
  - [Step 2: Convert the policies to an .epmp file](#step-2-convert-the-policies-to-an-epmp-file)
  - [Step 3: Import the .epmp file in the console](#step-3-import-the-epmp-file-in-the-console)
  - [Step 4: Preview the agent configuration offline](#step-4-preview-the-agent-configuration-offline-optional)
  - [Step 5: Apply the agent configuration to the set](#step-5-apply-the-agent-configuration-to-the-set)
  - [Step 6: Finish in the console](#step-6-finish-in-the-console)
- [How the policy conversion works](#how-the-policy-conversion-works)
- [How the agent configuration import works](#how-the-agent-configuration-import-works)
- [Settings to verify](#settings-to-verify)
- [Output files](#output-files)
- [Troubleshooting](#troubleshooting)
- [APIs used](#apis-used)
- [References](#references)

---

## What is imported

| XML content | Tool | Result |
|---|---|---|
| Allow, Block, Elevate and Elevate-if-necessary application policies, including the built-in Allow / Block / Elevate group policies | Converter | Policies in the `.epmp` file |
| Application groups (e.g. QuickStart Browsers, QuickStart Content Handlers) | Converter | App groups in the `.epmp` file |
| `General configuration` policy: 90+ settings across agent behavior, data collection, end-user UI, policy update, IdP cache, step-up, Entra ID, video recording, challenge-response and Linux/macOS settings | Import script | Matching settings in the General agent configuration |
| `[EXCLUDE FILES POLICY]` | Import script | Agent behavior > Exclude files from protection (Windows) |
| `[EXCLUDE PATHS POLICY MAC]` | Import script | Agent behavior > Exclude files from protection (macOS) |
| `[IGNORED LOCATIONS FOR NEW APPS POLICY]` | Import script | Data collection > Exclude new files from the Application Catalog and Inbox |
| `[EXCLUDE FILES POLICY EAGLES]` | Import script | Data collection > Threat Protection excluded applications |

The import script changes only settings that have a known console equivalent. Every other value in the set's configuration is left as it is.

**Exclusion lists** can be applied in two modes:
- **Merge** (recommended) adds the XML entries that are missing and keeps the set's existing entries.
- **Replace** makes each list match the XML exactly.

## What is not imported

Both tools list these items in their reports so you can set them up by hand.

| Item | What to do |
|---|---|
| Built-in trusted Software Updaters and Software Distributors (SCCM, Intune, Windows Update, Google Updater, ...) | Activate them under **Trusted Sources** in the console |
| Trusted sources by publisher signature | Create a Trusted Source (Publisher) in the console |
| UAC monitoring, Developer Applications policy | Recreate them in the console. The Developer Applications **app group** is converted. |
| Computer targeting | The XML comes from a single agent and carries no targets. All policies are applied to all computers. |
| Custom end-user dialogs | Default dialogs are used |
| Secrets: Entra ID client secret, challenge-response passphrase, video share password, support-file password | The XML only holds them encrypted for the agent. They are reported as `NotTransferable`. Re-enter them in the console. |
| Agent-only tuning values (connection timeouts, event queue sizes, telemetry, and similar) | They have no console setting. They are reported as `NotMapped`. |
| Fields of features that are **disabled** in the XML (for example Entra ID tenant and client ID, custom IdP URLs) | Only the on/off switch is applied. The set's existing values are kept. |
| Policy-suspension or elevation-authorization user groups, custom tray or desktop icons | Not in the XML in a usable form. If the feature is on, the import script flags it. |

## Prerequisites

### Python (converter)

- **Python 3.8+** on Windows, macOS or Linux
- Standard library only, so there are no packages to install.

### PowerShell (import script)

- Windows PowerShell **5.1** or PowerShell **7.x**
- No extra modules are required.

### EPM console (Step 3)

- Permission to **import policies** into the destination set

### CyberArk Identity / EPM (import script)

| Requirement | Notes |
|---|---|
| Service user in **Identity Administration** | e.g. `svc-epm-api@yourtenant.cyberark.cloud` |
| Custom **EPM API web app** (OAuth2 client) in Identity | You need its **app alias**. |
| Service user **bound to the web app** | Identity Admin → the web app → **Tokens** tab |
| Service user assigned to an **EPM role** | Needs permission to **view and update agent configuration** on the destination set |

These are the same requirements as [EPM-Copy Set Configuration](../EPM-Copy%20Set%20Configuration#prerequisites).

---

## Tutorial

The steps below rebuild one endpoint's policies and agent configuration in an EPM set. Use a **test set** the first time.

### Step 1: Get vf_policies.xml from an endpoint

Put the XML in a working folder, e.g. `C:\EPM-Migration\vf_policies.xml`.

### Step 2: Convert the policies to an .epmp file

```powershell
python3 .\EPM-ConvertPolicyXmlToEpmp.py C:\EPM-Migration\vf_policies.xml C:\EPM-Migration\vf_policies_converted.epmp
```

(On Windows you may need `py` or `python` instead of `python3`.)

You should see something like:

```
Wrote C:\EPM-Migration\vf_policies_converted.epmp (48 policies, 6 app groups)
Wrote C:\EPM-Migration\vf_policies_converted_REPORT.md (24 skipped, 6 warnings)
```

Open `vf_policies_converted_REPORT.md` and read these two sections:
- **Warnings** lists items to check after import, for example a minimum file version that was not carried over, or an account with no SID.
- **Not converted** lists the trusted sources and other items you will set up in Step 6.

> The XML contains only the policies that were **active and applied to that computer**. To capture policies that target other computers, take the file from one of those computers too and convert it separately.

### Step 3: Import the .epmp file in the console

1. In the EPM console, open the destination set.
2. Go to **Policies**, choose **Import**, and select `vf_policies_converted.epmp`.
3. Review the imported policies. The console adds an `[IMPORTED]` prefix to policy names.

Policies are imported **active** and **applied to all computers**, as they were on the source endpoint. Deactivate any you want to review before agents receive them.

> **Import into an empty set, or one that does not have these policies yet.** Importing the same file twice creates duplicates.

### Step 4: Preview the agent configuration offline (optional)

You can see exactly what the import script would change before it touches EPM. Run it in offline mode against a copy of the set's current configuration, for example the `AgentConfiguration.json` saved by [EPM-Backup Set Configuration](../EPM-Backup%20Set%20Configuration):

```powershell
.\EPM-ImportAgentConfigFromXML.ps1 -XmlPath C:\EPM-Migration\vf_policies.xml `
    -OfflineConfigPath "C:\Backups\EPM-SetBackup_...\<Set>\AgentConfiguration.json"
```

Nothing is sent to EPM. You get the planned changes on screen, plus `AgentConfiguration_Proposed.json` and `ChangeReport.csv`.

### Step 5: Apply the agent configuration to the set

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass   # if needed, this session only
.\EPM-ImportAgentConfigFromXML.ps1 -XmlPath C:\EPM-Migration\vf_policies.xml
```

The script walks you through these prompts:

1. **Exclusion mode:** **Merge** (recommended) or **Replace**, as described [above](#what-is-imported).
2. **Authentication.** You are asked for the Identity tenant subdomain (e.g. `abc1234` from `abc1234.id.cyberark.cloud`), OAuth app alias, service user and password. The password is entered as a secure string and never echoed.
3. **EPM API location:**

   | Option | Use when |
   |---|---|
   | **1 – Tenant URL** | You reach the EPM API through `<name>.epm.cyberark.com` |
   | **2 – Regional API** | Your tenant is on ISPSS. Enter the region code, e.g. `na`, `eu`, `uk`, `au`, `in`, `jp`, `sg`, `ca`. |
   | **3 – Custom** | Any other URL. Enter the full base, ending in `/API` or `/EPM/API`. |

4. **Destination set.** Pick it by number or paste a Set ID.
5. **Backup and preview.** The script saves the set's current configuration to `DestinationAgentConfiguration_BACKUP_<setId>.json`, then lists every planned change:

   ```
   ============================================
     PLANNED CHANGES (6)
   ============================================
     EndpointUi.ShowTabInFileProperties
         true  ->  false
     CloudEnvironments.EnableAzureActiveDirectory:IsActive
         true  ->  false
     DataCollection.ExcludeNewFilesFromTheApplicationCatalogAndInbox
         "32 entries"  ->  ["+ Location: '%ProgramFiles%\\WindowsApps'"]
         (XML: 33 entries; destination: 32; added: 1; removed: 0)

     Totals - Changed: 6, NotMapped: 91, NotTransferable: 1, Skipped: 11, Unchanged: 83
   ```

6. **Confirm.** Type `yes` to update the set. Anything else cancels and leaves the set unchanged.

> **Read the preview carefully.** If the XML has a feature turned **off** (Entra ID, a custom identity provider, challenge-response, policy suspension...), the script turns it off in the set too. It changes only the on/off switch and keeps the set's tenant, client and URL values. That matches the source endpoint, but policies in the set that rely on the feature will stop working until you turn it back on.

### Step 6: Finish in the console

1. **Trusted sources.** Activate the updaters and distributors listed under *Not converted* in the conversion report, and create any publisher trusted sources.
2. **Policy warnings.** Work through the *Warnings* section of the conversion report.
3. **Secrets.** If a feature in `ChangeReport.csv` is marked `NotTransferable` and you use it, re-enter its secret.
4. **Needs attention.** Work through the items the import script listed under *Needs attention in the console*.
5. **Inferred mappings.** Check the settings whose Note says `inferred` (see [Settings to verify](#settings-to-verify)).
6. **Push the policies** to agents, then check on a test endpoint that it receives the policies and configuration.

**To roll back the agent configuration**, use the backup file from Step 5 with [EPM-Backup Set Configuration](../EPM-Backup%20Set%20Configuration) restore, or PUT it to `/Sets/{setId}/Policies/AgentConfiguration/{setId}`.

---

## How the policy conversion works

The agent XML uses a different layout from the console's `.epmp` export. The mapping below was taken from QuickStart objects that exist in both formats.

| XML | .epmp |
|---|---|
| `action` 1 / 2 / 3 / 4 | `Action` Allow / Block / Elevate / Elevate if necessary (`PolicyType` 11) |
| `order` (e.g. 430, 220) | `Priority` (40, 20). The built-in group policies get 40. |
| `<Executable>`, `<Script>`, `<MSI>` | `applicationType` 3, 4, 5 |
| `<ApplicationGroup>` target | `applicationType` 2, referencing the converted app group |
| `<Publisher>` with no attributes | Publisher *starts with*, case-insensitive. This matches the console's QuickStart behaviour. |
| Several `<Publisher>` elements | One publisher condition, values joined with `;` |
| `<FileName hash=… hashAlgorithm="SHA256">` | `hashSHA256`. The console accepts only SHA1 in `hash` / `hashAlgorithm`. |
| `<Parent appGroup=…>` | `PARENT_PROCESS`, referencing the converted app group |
| `<User accountType="Group">` / `"User"` / `<IdpGroup>` | `AccountType` 7 (AD group) / 6 (AD user) / 9 (IdP group), with SID |
| `inheritable`, `restrictFileDlg`, `token` | `childProcess`, `restrictOpenSaveFileDialog`, `securityTokenId` |

New object IDs are generated, deterministically from the source IDs, so they cannot clash with the original set. Re-running the converter on the same XML produces an identical file.

## How the agent configuration import works

The import script never builds a configuration from scratch:
1. It reads the set's current General agent configuration.
2. It changes only the settings that have a known console equivalent.
3. It sends the whole configuration back.

Settings it does not map are left exactly as they were.

The XML and the console use different names for most settings. For example:
- `EndUserNotifications/HideARPEntry` corresponds to `EndpointUi.HideAgentFromInstalledPrograms`.
- `Policies/PolicyUpdate/RandomDelay` (seconds) corresponds to `Policies.PolicyUpdateInterval.Delay` (minutes).

The full mapping is the `$SettingMap` table in the script, with one line per setting.

Each row in `ChangeReport.csv` has one of these results:

| Result | Meaning |
|---|---|
| `Changed` | The value is updated to match the XML |
| `Unchanged` | The set already matches the XML |
| `Skipped` | Not applied. The Note explains why: the feature is disabled in the XML, the value is empty, there is no console equivalent for that value, ... |
| `NotMapped` | An agent-internal value with no console setting (timeouts, queue sizes, telemetry, ...) |
| `NotTransferable` | A secret that is stored encrypted for the agent |

## Settings to verify

These mappings were worked out from names and default values rather than documentation. All of them except Entra `AzureType` matched the existing values in two real sets; `AzureType` was not exercised in those tests. They are marked `inferred` in the report.

| Console setting | XML source | Mapping |
|---|---|---|
| `AgentBehavior.IsNetworkSharesFullSupport` | `Common/NetworkShareSupport` | `Full` → 1 |
| `ExtendedProtection.LKM` | `Common/LKM` | on/off |
| `ExtendedProtection.TOTPHashAlgorithm` | `ESIConfigs/TOTPAlgorithm` | SHA1 → 0, SHA256 → 1, SHA512 → 2 |
| `Policies.ElevateSccmForUserInstallations` | `Policies/HookCcmExec` | on/off |
| `Policies.PoliciesTargetMatchingMethod` | `Policies/PoliciesTargetMatchingMethod` | `ID` → 0 |
| `Policies.PolicyUpdateInterval.Delay` | `Policies/PolicyUpdate/RandomDelay` | seconds → minutes |
| `CloudEnvironments.EnableAzureActiveDirectory.AzureType` | `AzureActiveDirectory/AzureType` | `COMMERCIAL` → 1 |
| `DataCollection.FileTypesToScanForApplicationCatalog` | `DataCollection/FileExts`, `MacFullMeshScan` | EXE → 0; MSI/MSP/MSU → 0/1/2; DMG/PKG/MPKG → 0/1/2 |

If the XML contains a value the script has no mapping for (for example a different network share mode, or an extra file type), that setting is `Skipped` with a note rather than guessed.

## Output files

| File | Written by | Contents |
|---|---|---|
| `<name>.epmp` | Converter | Policies and application groups to import in the console |
| `<name>_REPORT.md` | Converter | Converted policies and groups, warnings, and items to set up by hand |
| `DestinationAgentConfiguration_BACKUP_<setId>.json` | Import script (online) | The set's configuration **before** the change. Keep this. |
| `AgentConfiguration_Proposed*.json` | Import script | The configuration that was, or would be, sent |
| `ChangeReport.csv` | Import script | One row per setting: `Setting`, `Result`, `Current`, `New`, `Source` (XML path), `Note` |

Import-script output goes to `Desktop\EPM-AgentConfigImport_<timestamp>` (online mode), or next to the XML (offline mode), unless you pass `-OutputFolder`.

## Troubleshooting

| Symptom | Likely cause / fix |
|---|---|
| `.epmp` import: `hashAlgorithm='SHA256' ... Only SHA1 is supported` | The file was made by an older version of the converter. Re-run the current version and import only the failed policies. |
| `.epmp` import creates duplicate policies | The file was imported into a set that already had them. Delete the duplicates, or import into an empty set. |
| Converter: `unsupported ... element` / `name` | The XML contains a condition type this version does not map yet. The error names the element. Open an issue with that element (remove customer data first). |
| `No General configuration policy (action 10) found in the XML` | The file is not an agent policy file, or it is truncated. Copy it from the endpoint again. |
| `OAuth2 authentication failed` | Check the subdomain, app alias and credentials. Confirm the service user is bound to the web app (**Tokens** tab) and assigned to an EPM role. |
| `Could not list sets` | Wrong API location or region, or the role has no set access. You can still paste a Set ID. |
| `HTTP 401` / `403` | The service user's EPM role cannot view or update agent configuration on that set |
| `HTTP 429` | Rate limited. The script waits and retries automatically. |
| `HTTP 400` on the update | The console rejected a value. Nothing was changed. Check the error, find the setting in `ChangeReport.csv`, and set it in the console instead. |
| A setting shows `setting not found in destination configuration` | The set's configuration has no such field (older or newer EPM version). Set it in the console if you need it. |
| `unsupported exclusion element` | An exclusion entry uses a condition this version does not map. Add that entry in the console. |
| Script blocked from running | `Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass`, or `Unblock-File .\EPM-ImportAgentConfigFromXML.ps1` |

## APIs used

Import script only (the converter makes no network calls). Paths are relative to the EPM API base URL.

| Method | Path | Purpose |
|---|---|---|
| `GET` | `/Sets` | List sets |
| `POST` | `/Sets/{setId}/Policies/AgentConfiguration/Search` | Find the General agent configuration |
| `GET` | `/Sets/{setId}/Policies/AgentConfiguration/{id}` | Read it (and back it up) |
| `PUT` | `/Sets/{setId}/Policies/AgentConfiguration/{id}` | Update it |

OAuth token endpoint: `https://<subdomain>.id.cyberark.cloud/oauth2/token/<appAlias>`

## References

- [Get agent configuration details](https://docs.cyberark.com/epm/latest/en/content/webservices/getagentconfigurationdetails.htm)
- [Update agent configuration](https://docs.cyberark.com/epm/latest/en/content/webservices/updateagentconfiguration.htm)
- [Copy agent configuration to other sets and computers](https://docs.cyberark.com/epm/latest/en/content/webservices/copyconfigtootherset.htm)
- [Application policy definitions](https://docs.cyberark.com/epm/latest/en/content/webservices/applicationpolicydefinitions.htm)
