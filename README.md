# EPMScripts

Repo for scripts for customers to use.

This repository contains PowerShell and Bash utilities for administering **CyberArk Endpoint Privilege Manager (EPM)**. Each script lives in its own folder and is meant to be run independently.

## Repository structure

```
EPMScripts/
├── Delete Duplicate Endpoints/
├── Delete Old Agent Versions/
├── Delete Stale Endpoints/
├── EPM Agent Cloning Prep/
├── EPM-Backup Set Configuration/
├── EPM-Copy Set Configuration/
├── EPM-Import Agent Policy XML/
├── Intune Uninstall then Install/
├── SSL Inspection/
└── .gitignore
```

| Folder | Purpose |
|---|---|
| [`Delete Duplicate Endpoints`](./Delete%20Duplicate%20Endpoints) | Identifies and removes duplicate endpoint agent entries from an EPM Set. See the script/README inside this folder for setup and usage details. |
| [`Delete Old Agent Versions`](./Delete%20Old%20Agent%20Versions) | Identifies and removes endpoints running agent versions older than a specified version threshold. Displays version distribution across your environment, exports affected endpoints to CSV, and requires confirmation before deletion. Supports both the legacy Computers API and the modern Endpoints API, and both legacy and OAuth2 (CyberArk Identity/ISPSS) authentication. See the script/README inside this folder for setup and usage details. |
| [`Delete Stale Endpoints`](./Delete%20Stale%20Endpoints) | Identifies and removes endpoint agents that haven't connected (or been installed) within a configurable number of days. Supports both the legacy Computers API and the modern Endpoints API, and both legacy and OAuth2 (CyberArk Identity/ISPSS) authentication. See the script/README inside this folder for setup and usage details. |
| [`EPM Agent Cloning Prep`](./EPM%20Agent%20Cloning%20Prep) | Batch script (`EPM-PrepareForCloning.bat`) that prepares a reference machine with the EPM agent installed for imaging, so that each clone registers as a new, unique endpoint. It elevates to Administrator, disables agent self-defense with a secure token (or skips this step if self-defense is already off), stops the agent services, clears the `Trace` folder and `vf_policies.xml`, and backs up and then deletes the **AgentID** registry value in both the 64-bit and 32-bit views. It reports errors, and warns if `vf_policies.xml` can't be deleted, instead of silently leaving a half-prepared machine. The README covers the full AWS golden-image workflow: EC2Launch v2 sysprep, AMI creation, and launching with IMDSv2 required. **Windows only.** See the README inside this folder for step-by-step instructions. |
| [`EPM-Backup Set Configuration`](./EPM-Backup%20Set%20Configuration) | Backs up one or more EPM Sets to files, so you can recover if a Set (or policies in it) is deleted by mistake. **Backup** mode is read-only. It saves every application policy, every application group and the general agent configuration for each Set to a timestamped folder (optionally zipped) with a `Manifest.json`. It can run unattended (e.g. as a scheduled task, with `-AllSets`). **Restore** mode recreates the application groups and policies, and optionally the agent configuration, from a backup folder or `.zip` into a destination Set (for example a new Set created to replace a deleted one). It shows a preview, requires typing `yes`, and skips anything that already exists, so it is safe to re-run. Uses OAuth2 (CyberArk Identity/ISPSS) authentication. **PowerShell 5.1 or 7.x (Windows, macOS, Linux).** See the README inside this folder for setup, scheduling and restore steps. |
| [`EPM-Copy Set Configuration`](./EPM-Copy%20Set%20Configuration) | Copies **application policies**, the **application groups** they depend on, and the **general agent configuration** from a source EPM Set into a destination Set. Exports everything to JSON first, offers an *Export only* mode that makes no changes, rewrites set-specific references (application group IDs, end-user dialogs, computer targets), backs up the destination's agent configuration before replacing it, shows a preview and requires typing `yes` before writing, and produces a `Report.csv` of every item. Safe to re-run (existing policies are skipped by name). Uses OAuth2 (CyberArk Identity/ISPSS) authentication. **PowerShell 5.1 or 7.x (Windows, macOS, Linux).** See the README inside this folder for setup and usage details. |
| [`EPM-Import Agent Policy XML`](./EPM-Import%20Agent%20Policy%20XML) | Rebuilds an EPM Set from an endpoint's agent policy file (`vf_policies.xml`), for when the policies only exist on an endpoint (deleted Set with no backup, unreachable source tenant, lab rebuild). `EPM-ConvertPolicyXmlToEpmp.py` converts the **application policies** and **application groups** into an `.epmp` file you import in the console, plus a report of what to set up by hand (trusted sources, warnings). `EPM-ImportAgentConfigFromXML.ps1` applies the **agent configuration** and **exclusion lists** to a Set's General agent configuration. It changes only settings with a console equivalent, backs up the current configuration first, shows a preview and requires typing `yes`, and writes a `ChangeReport.csv`. Its offline mode previews the changes against a saved configuration without calling the API. Uses OAuth2 (CyberArk Identity/ISPSS) authentication. **Python 3.8+ (converter) and PowerShell 5.1 or 7.x (import script).** See the README inside this folder for a step-by-step tutorial. |
| [`Intune Uninstall then Install`](./Intune%20Uninstall%20then%20Install) | Intune Win32 app script that upgrades CyberArk EPM agents by version. Compares the installed agent version (the `Version` registry value) with a configurable minimum (`$minimumVersion`, default `26.10.0`): older agents are uninstalled (optionally with a secure token when agent self-defense is enabled) and the new agent is installed, devices with no agent get a fresh install, and agents at or above the minimum are left alone. Can also be used to move agents to a new tenant. **Windows (PowerShell) only.** See the README inside this folder for packaging, detection rule and deployment steps. |
| [`SSL Inspection`](./SSL%20Inspection) | Tests SSL/TLS certificates for CyberArk EPM service URLs to detect if SSL inspection/decryption is occurring. Helps identify proxy or firewall configurations that may cause agent communication issues. Supports all EPM regions and can test by region or specific tenant server. **Available for both Windows (PowerShell) and macOS/Linux (Bash).** See the script/README inside this folder for setup and usage details. |

> Each folder is self-contained — open it for the script itself and any folder-specific documentation before running anything against a production EPM tenant.

## Getting started

### Prerequisites

- **PowerShell 5.1+** (Windows PowerShell) or **PowerShell 7+** (cross-platform) for PowerShell scripts.
- **Microsoft Win32 Content Prep Tool** and Intune permissions for the Intune scripts.
- **Bash** and **curl** for the SSL Inspection shell script (macOS/Linux).
- **Python 3.8+** for the EPM-Import Agent Policy XML converter (standard library only).
- Network access to your EPM cloud tenant.
- An EPM account (or service user) with sufficient permissions in the target Set for the action the script performs — see the individual script's documentation for exact requirements.
- Your EPM **Set ID** (for delete scripts).
- For the OAuth2-based scripts (e.g. EPM-Copy Set Configuration, EPM-Backup Set Configuration, EPM-Import Agent Policy XML): a CyberArk Identity service user bound to a custom EPM API web app (OAuth2 client) and assigned to an EPM role.

### Running a script

1. Clone the repo:
   ```bash
   git clone https://github.com/jeffvealeyCyberArk/EPMScripts.git
   cd EPMScripts
   ```
2. Open the folder for the script you want to use.
3. Run it from a PowerShell or Bash prompt, e.g.:

   **PowerShell (Windows):**
   ```powershell
   cd "Delete Stale Endpoints"
   .\EPM-DeleteStaleEndpoints.ps1
   ```

   **Bash (macOS/Linux) — SSL Inspection only:**
   ```bash
   cd "SSL Inspection"
   chmod +x Test-EPM-SSLInspection.sh
   ./Test-EPM-SSLInspection.sh
   ```
4. Follow the interactive prompts — each script will ask for the EPM Set ID, authentication details, and any script-specific options before taking action.

## ⚠️ Safety notes

Some scripts in this repo perform **destructive operations** (deleting endpoint entries from EPM). Before running any delete script against a production Set:

- Review the preview/confirmation output the script shows before it deletes anything.
- Test against a non-production Set first, if one is available.
- Confirm you understand what "delete" means for that specific script (e.g., deleting an endpoint entry from EPM does **not** uninstall the agent from the machine).

The **EPM-Copy Set Configuration** script writes to the destination Set (creating policies and application groups, and **replacing** its general agent configuration). Run it in *Export only* mode first, and keep the `DestinationAgentConfiguration_BACKUP_*.json` file it writes in case you need to restore the original configuration.

The **EPM-Backup Set Configuration** script is read-only in Backup mode. In Restore mode it writes to the destination Set in the same way as the copy script, and saves the destination's agent configuration before replacing it. Practise a restore into a non-production Set before you need one. Store backups off the machine that made them, and protect them, because they contain your full policy definitions.

The **EPM-Import Agent Policy XML** import script updates the destination Set's general agent configuration. It backs the configuration up first, and can preview the changes offline. If the XML has a feature turned off (for example Entra ID or challenge-response), the script turns it off in the Set too, so read the preview before typing `yes`. The `vf_policies.xml` files it reads contain user names, SIDs and full policy definitions. Keep them out of source control.

The **EPM Agent Cloning Prep** script removes the agent's identity from the machine it runs on. Run it only on the reference machine you are about to image, not on a production endpoint. Delete the `AgentID-backup-*.txt` file it writes before you capture the image, and don't restart the agent services between running the script and capturing the image.

> **Note:** The SSL Inspection scripts are read-only and do not modify any EPM data — they only test SSL certificates to detect inspection.

## Disclaimer

These scripts are provided for educational purposes only, as-is, with no warranty. Use at your own risk — the author assumes no liability for any damages or issues caused by their use.

## Contributing

This repo is intended for customer use. If you find an issue or want to suggest an improvement, please open an [issue](https://github.com/jeffvealeyCyberArk/EPMScripts/issues) or submit a pull request.
