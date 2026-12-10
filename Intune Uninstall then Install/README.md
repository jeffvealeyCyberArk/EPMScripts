# CyberArk EPM Agent Uninstall then Install via Intune (Win32 app)

This package installs the CyberArk EPM agent, or uninstalls and reinstalls an older agent (for example, to move it to a new EPM tenant). It is deployed to Windows devices as an Intune **Win32 app**.

`IntuneEPMUpgradeScript` decides what to do by comparing the agent's installed version with `$minimumVersion` (default `26.10.0`). The installed version is the `Version` value (REG_SZ, for example `26.6.23198`) under `HKLM:\SOFTWARE\Viewfinity\Agent`.

| Device state | Action |
|---|---|
| Agent not installed | Fresh install |
| Agent installed, version **older** than `$minimumVersion` | Uninstall (optionally with the secure token), then install the new agent |
| Agent installed, version `$minimumVersion` **or newer** | No action |
| Agent installed, version can't be read | Warning logged, no action |

> `IntuneUpgradeScriptPANW` is an earlier variant that over-installs instead of uninstalling, and decides by matching the `RegisteredAt` registry value against an old tenant hostname (`$oldTenantURL`). It does not use the version check. The rest of this guide covers `IntuneEPMUpgradeScript`.

> **Using SCCM instead of Intune?** See [section 7](#7-deploying-with-sccm-configuration-manager).

> **Why a Win32 app and not a Platform script?** The script needs the MSI and the config file next to it (`$PSScriptRoot`). Platform scripts upload only the `.ps1`. A Win32 app bundles all three files.

---

## 1. Prerequisites

- Intune permissions to create apps and assignments (for example, the *Application Manager* role).
- A Windows 10/11 test device that is Intune-enrolled and has an agent older than your target version installed. A second, clean device is useful for testing the fresh-install path.
- A workstation to build the package, with [Microsoft Win32 Content Prep Tool](https://github.com/microsoft/Microsoft-Win32-Content-Prep-Tool) (`IntuneWinAppUtil.exe`) downloaded.
- From your **new** EPM tenant:
  - `VFAgentSetupX64.msi`
  - `CyberArkEPMAgentSetupWindows.config`
  - The **Installation Key** (used as `$InstallationKey`)
- Optional: the **Secure Token** for uninstalling the existing agent (used as `$uninstallSecureToken`). Required only when Agent self-defense is enabled.
- The minimum agent version to keep (used as `$minimumVersion`). Agents older than this are replaced.

## 2. Prepare the source folder

1. Create a clean folder, for example `C:\Packaging\EPM\source`.
2. Copy these three files into it:
   - `IntuneEPMUpgradeScript`, **renamed to `IntuneEPMUpgradeScript.ps1`**
   - `VFAgentSetupX64.msi`
   - `CyberArkEPMAgentSetupWindows.config`
3. Edit the variables at the top of the `.ps1`:
   ```powershell
   $minimumVersion       = [version]"26.10.0"
   $InstallationKey      = "<new tenant installation key>"
   $uninstallSecureToken = "<old tenant secure token>"
   ```
4. File names must match the script exactly. It expects `VFAgentSetupX64.msi` and `CyberArkEPMAgentSetupWindows.config`.

> **Secure token optional:** if the old tenant's secure token is not used (for example, Agent self-defense is not enabled), replace the `<old tenant secure token>` placeholder with empty double quotes (`""`). Otherwise the literal placeholder text is passed to the uninstaller as the token. This applies to `$uninstallSecureToken` (and to `$secureToken` in `IntuneEPMUpgradeScript`).

> **Replace every placeholder:** the script passes `$InstallationKey` to the MSI exactly as written. If it still contains `<new tenant installation key>`, the install fails with exit code **1603** (`VerifyConfigurationSignature`, `Decode64InstKey ... Inconsistent inst. key`). Make sure `$InstallationKey` is the real key from the new tenant, and that `$uninstallSecureToken` is either the real token or `""`.

> **Running applications are not closed:** the script does not stop any processes (PowerShell, IDEs, Edge, etc.). It also passes `MSIRESTARTMANAGERCONTROL="Disable" MSIDISABLERMRESTART=1 REBOOT=ReallySuppress` (the `$noCloseArgs` variable) to both the uninstall and the install, so Windows Installer's Restart Manager can't close them either. Files that are in use are replaced at the next reboot, and the MSI returns `3010`, which the script treats as success. No restart is forced.

> **Secrets:** the installation key and secure token are stored in plain text inside the package. Do **not** commit the edited script to a shared or public repo. Restrict who can read the `.intunewin` file and who can administer the app in Intune.

> **Required: run the script in 64-bit PowerShell.** The Intune Management Extension is a 32-bit process, so a plain `powershell.exe` install command starts 32-bit PowerShell. That redirects `C:\Program Files` to `Program Files (x86)` and `HKLM:\SOFTWARE\Viewfinity\Agent` to `WOW6432Node`. The script then can't find the agent or its `Version`, takes the wrong branch, and Intune can report errors such as `0x80070000`. Use the `sysnative` install command shown in the Program table below, which launches 64-bit PowerShell.

## 3. Build the .intunewin package

From a command prompt in the folder containing `IntuneWinAppUtil.exe`:

```cmd
IntuneWinAppUtil.exe -c "C:\Packaging\EPM\source" -s "IntuneEPMUpgradeScript.ps1" -o "C:\Packaging\EPM\output" -q
```

- `-c` is the source folder, `-s` is the setup file, `-o` is the output folder, and `-q` runs quietly.
- The output is `C:\Packaging\EPM\output\IntuneEPMUpgradeScript.intunewin`.

## 4. Create the app in Intune

Go to **Intune admin center** (intune.microsoft.com) → **Apps** → **Windows** → **Create** → **App type: Windows app (Win32)** → **Select**.

### App information
- **Select app package file:** upload the `.intunewin` file.
- **Name:** `CyberArk EPM Agent - Uninstall then Install`
- **Description:** short summary of what the app does.
- **Publisher:** your organization or CyberArk.

### Program
| Field | Value |
|---|---|
| Install command | `%SystemRoot%\sysnative\WindowsPowerShell\v1.0\powershell.exe -ExecutionPolicy Bypass -NoProfile -File .\IntuneEPMUpgradeScript.ps1` |
| Uninstall command | `cmd.exe /c exit 0` (placeholder; this app doesn't remove the agent) |
| Installation time required | `60` minutes |
| Allow available uninstall | No |
| Install behavior | **System** |
| Device restart behavior | Determine behavior based on return codes |

> The install command uses `%SystemRoot%\sysnative\...` on purpose. Don't change it to plain `powershell.exe`.

**Return codes:** keep the defaults (`0` success, `1707` success, `3010` soft reboot, `1641` hard reboot, `1618` retry).

### Requirements
- **Operating system architecture:** 64-bit
- **Minimum operating system:** Windows 10 1607 (or your fleet's minimum)

### Detection rules
Use **Custom detection script** (not a simple file-exists rule). A file check would mark outdated machines as already installed and the upgrade would never run.

Save this as `EPM-Detect.ps1` and upload it. Keep `$minimumVersion` the same as in the install script.

```powershell
$minimumVersion = [version]"26.10.0"
$exe = "C:\Program Files\CyberArk\Endpoint Privilege Manager\Agent\vf_agent.exe"
$raw = (Get-ItemProperty "HKLM:\SOFTWARE\Viewfinity\Agent" -ErrorAction SilentlyContinue).Version
if ((Test-Path $exe) -and $raw -and ($raw -match '\d+(\.\d+){1,3}') -and ([version]$Matches[0] -ge $minimumVersion)) {
    Write-Output "Installed, version $raw"
    exit 0
}
exit 1
```

- **Run script as 32-bit process on 64-bit clients:** **No**
- **Enforce script signature check and run script silently:** No

Intune treats the app as detected only when the script exits `0` **and** writes to stdout.

### Dependencies / Supersedence
None.

### Assignments
- **Do not assign broadly yet.** Add only your pilot group as **Required** (see the testing section below).

Select **Review + create** → **Create**.

## 5. Test

### 5a. Dry run on a test device (before using Intune)

Test the script outside Intune first, as SYSTEM, which is how Intune will run it.

1. Copy the source folder to the test device, for example `C:\Temp\EPMTest`.
2. Open an elevated prompt and start a SYSTEM shell with [PsExec](https://learn.microsoft.com/sysinternals/downloads/psexec):
   ```cmd
   psexec -s -i powershell.exe
   ```
3. In that shell, run:
   ```powershell
   cd C:\Temp\EPMTest
   .\IntuneEPMUpgradeScript.ps1
   Write-Host "Exit code: $LASTEXITCODE"
   ```
4. Run the detection script the same way and confirm it prints `Installed, version ...` only once the agent is at or above `$minimumVersion`.

### 5b. Pilot deployment through Intune

1. Create a small Entra ID device group, for example `EPM-Migration-Pilot`, and add 1–3 test devices. Include one old-tenant device and, if possible, one with no agent.
2. In the app, go to **Properties → Assignments → Required → Add group**, then select the pilot group.
3. On a pilot device, force a sync: **Settings → Accounts → Access work or school → (your account) → Info → Sync**. Alternatively, restart the *Microsoft Intune Management Extension* service.
4. Wait a few minutes for the app to install.

### 5c. Verify

| Check | How |
|---|---|
| Intune status | **Apps → CyberArk EPM Agent - Uninstall then Install → Device install status** shows *Installed* |
| Agent present | `C:\Program Files\CyberArk\Endpoint Privilege Manager\Agent\vf_agent.exe` exists |
| Version | `(Get-ItemProperty "HKLM:\SOFTWARE\Viewfinity\Agent").Version` is `$minimumVersion` or newer |
| EPM console | The device appears in the new tenant's console and checks in |
| Upgraded device | It checks in to the tenant in your config file (and, for a tenant move, no longer reports to the old tenant) |

### 5d. Logs for troubleshooting

| Log | Location |
|---|---|
| MSI uninstall log | `C:\Windows\Temp\EPM_Uninstall.log` |
| MSI install log | `C:\Windows\Temp\EPM_Install.log` |
| Intune Management Extension | `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\IntuneManagementExtension.log` and `AppWorkload.log` |
| Script output | In `IntuneManagementExtension.log`; or add `Start-Transcript` to the script |

Common issues:
- **"MSI not found" or "Config file not found":** file names in the source folder don't match what the script expects. Rebuild the package.
- **App shows *Not detected* after install:** the detection script isn't returning exit `0` with stdout output, or the upgrade didn't complete. Check the `Version` registry value, `EPM_Uninstall.log` and `EPM_Install.log`.
- **Install exit code 1603:** the MSI failed. Check `EPM_Install.log` (search for `Return value 3`). A common cause is an invalid `$InstallationKey`: the log shows `Decode64InstKey. Inconsistent inst. key` when the placeholder text (or a truncated key) was used.
- **Install exit code 1618:** another installer is running. Retry later.
- **Error `0x80070000`, or the script takes the wrong branch:** the install command is running 32-bit PowerShell. Use the `sysnative` install command from section 4.
- **Upgrade skipped:** the installed `Version` is already `$minimumVersion` or newer, the value is missing or unparseable (the script logs a warning), or the registry was read from the 32-bit view.

## 6. Roll out

1. Review pilot results for a few days.
2. Expand assignments to larger groups in waves, still as **Required**.
3. Monitor **Device install status** and **Install status** reports.
4. Once the rollout is complete, remove the secure token from the package, or retire the app.

## 7. Deploying with SCCM (Configuration Manager)

`IntuneEPMUpgradeScript` can also be deployed with SCCM without code changes. Prepare the source folder as in section 2, then use the settings below. These settings have not been validated in a ConfigMgr environment, so test on a pilot collection first.

### Create the Application

1. Copy the source folder (`IntuneEPMUpgradeScript.ps1`, `VFAgentSetupX64.msi`, `CyberArkEPMAgentSetupWindows.config`) to a share that the ConfigMgr site server can read.
2. In the Configuration Manager console, create a **Script Installer** application (manual deployment type) and point the content location to that share.
3. Set the deployment type:

| Setting | Value |
|---|---|
| Installation program | `powershell.exe -ExecutionPolicy Bypass -NoProfile -File .\IntuneEPMUpgradeScript.ps1` |
| Install behavior | **Install for system** |
| Logon requirement | **Whether or not a user is logged on** |
| Maximum allowed run time | 60 minutes (the uninstall plus install can be slow) |
| Content download option | **Download content from distribution point and run locally** |

The ConfigMgr client runs as SYSTEM, so `#Requires -RunAsAdministrator` passes. On 64-bit Windows the client launches 64-bit PowerShell, so the 32-bit registry redirect described in section 2 does not normally apply. Confirm this on a test device.

Use **Download content and run locally** so that `$PSScriptRoot` resolves to the client cache (`C:\Windows\ccmcache\...`), where the MSI and config file sit next to the script. Running from the distribution point over UNC is not recommended under SYSTEM.

### Detection method

The script exits `0` on its "no action" and "could not determine version" paths. Without a matching detection rule, ConfigMgr reports the app as installed but not detected.

Add a **Registry** detection clause:

| Field | Value |
|---|---|
| Hive | `HKEY_LOCAL_MACHINE` |
| Key | `SOFTWARE\Viewfinity\Agent` |
| Value | `Version` |
| Data type | **Version** |
| Operator | **Greater than or equal to**, value `26.10.0` (match `$minimumVersion`) |
| 32-bit registry | **Unchecked** (use the 64-bit view) |

If you deploy as a **Package and Program** instead, there is no detection method. Target a collection that excludes devices already at `$minimumVersion`. The script is safe to rerun.

### Return codes

MSI exit codes pass through the script. The ConfigMgr defaults apply: `0` success, `1618` (another install in progress) retry. The script converts `3010` and `1641` to exit `0`, so ConfigMgr does not see a pending reboot. This matches the "never force a reboot" design. If you want ConfigMgr to track the pending reboot, change the script to exit `3010` and keep the default soft-reboot mapping.

### Things to watch

- **Existing SCCM app for the old agent:** If the old agent was deployed through SCCM, retire it or make this app **supersede** it. Otherwise the old app's detection rule may fail against the new agent version, and SCCM may reinstall the old agent in a loop.
- **Maintenance windows:** A required deployment waits for the device's maintenance window unless you allow installs outside it.
- **Secrets:** The installation key and tokens are stored in plain text in the content library and on every distribution point. Restrict who can read the source share and who can administer the app and its content.
- **Logs:** The script writes `C:\Windows\Temp\EPM_Install.log` and `EPM_Uninstall.log`. On the client, also check `C:\Windows\CCM\Logs\AppEnforce.log` and `execmgr.log`. The verbose MSI log can record the installation key, so protect these logs too.

### Mark of the Web (downloaded files)

Files downloaded from the internet or received by email carry a Mark of the Web (the `Zone.Identifier` stream). Under a `RemoteSigned` or `AllSigned` execution policy, or with SmartScreen enabled, this can block the script or the package files.

- **MSI and config file:** the script now runs `Unblock-File` on both before installing. A failure only logs a warning.
- **The script itself:** it cannot unblock itself, because PowerShell checks it before it runs. Use one of these:
  - Unblock the file first: `Unblock-File .\IntuneEPMUpgradeScript.ps1`. If you downloaded a zip, unblock the zip before extracting.
  - Run it with `-ExecutionPolicy Bypass`, as the install commands in this guide do.
  - For `AllSigned` environments, sign the script with an Authenticode code-signing certificate that the devices trust, and re-sign it after every edit (including filling in the placeholders).
- **Intune and SCCM deliveries:** files delivered by the Intune Management Extension or the ConfigMgr client normally have no Mark of the Web. The issue mostly affects manual testing (section 5a) from a downloaded copy.
- **AppLocker or WDAC:** these policies are separate from the Mark of the Web. They need the script allowed by publisher, hash or path.

## Notes

- A pending reboot (exit `3010`) can occur because running apps are intentionally not closed. The agent may not be fully active until the device restarts.
- This app has no real uninstall or rollback. To revert a device, you'd have to reinstall the previous agent and configuration.
- If you update the script or the MSI, rebuild the `.intunewin` and upload it to the existing app via **Properties → App information → Edit**.
