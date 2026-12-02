# CyberArk EPM Agent Tenant Migration via Intune (Win32 app)

This package installs the CyberArk EPM agent, or over-installs it to migrate an agent from an old EPM tenant to a new one. It is deployed to Windows devices as an Intune **Win32 app**.

`IntuneUpgradeScriptPANW` behaves as follows:

| Device state | Action |
|---|---|
| Agent not installed | Fresh install against the new tenant |
| Agent installed, registered to the old tenant | Over-install migration using the old tenant's secure token |
| Agent installed, registered elsewhere | No action |

> **Why a Win32 app and not a Platform script?** The script needs the MSI and the config file next to it (`$PSScriptRoot`). Platform scripts upload only the `.ps1`. A Win32 app bundles all three files.

---

## 1. Prerequisites

- Intune permissions to create apps and assignments (for example, the *Application Manager* role).
- A Windows 10/11 test device that is Intune-enrolled and has the old-tenant agent installed. A second, clean device is useful for testing the fresh-install path.
- A workstation to build the package, with [Microsoft Win32 Content Prep Tool](https://github.com/microsoft/Microsoft-Win32-Content-Prep-Tool) (`IntuneWinAppUtil.exe`) downloaded.
- From your **new** EPM tenant:
  - `VFAgentSetupX64.msi`
  - `CyberArkEPMAgentSetupWindows.config`
  - The **Installation Key** (used as `$InstallationKey`)
- From your **old** EPM tenant: the **Secure Token** (used as `$secureToken`).
- The old tenant hostname (used as `$oldTenantURL`).

## 2. Prepare the source folder

1. Create a clean folder, for example `C:\Packaging\EPM\source`.
2. Copy these three files into it:
   - `IntuneUpgradeScriptPANW`, **renamed to `IntuneUpgradeScriptPANW.ps1`**
   - `VFAgentSetupX64.msi`
   - `CyberArkEPMAgentSetupWindows.config`
3. Edit the variables at the top of the `.ps1`:
   ```powershell
   $oldTenantURL    = "<old tenant host, e.g. naXXX.epm.cyberark.com>"
   $InstallationKey = "<new tenant installation key>"
   $secureToken     = "<old tenant secure token>"
   ```
4. File names must match the script exactly. It expects `VFAgentSetupX64.msi` and `CyberArkEPMAgentSetupWindows.config`.

> **Secure token optional:** if the old tenant's secure token is not used (for example, Agent self-defense is not enabled), replace the `<old tenant secure token>` placeholder with empty double quotes (`""`). Otherwise the literal placeholder text is passed to the installer as the token. This applies to `$secureToken` in `IntuneUpgradeScriptPANW` and `$uninstallSecureToken` in `IntuneEPMUpgradeScript`.

> **Secrets:** the installation key and secure token are stored in plain text inside the package. Do **not** commit the edited script to a shared or public repo. Restrict who can read the `.intunewin` file and who can administer the app in Intune.

> **Recommended:** make sure the script runs in a 64-bit PowerShell process. Intune's agent can launch install commands in 32-bit PowerShell, which redirects the registry path `HKLM:\SOFTWARE\Viewfinity\Agent` to `WOW6432Node` and makes the tenant check fail silently. Adding a 64-bit relaunch block at the top of the script avoids this.

## 3. Build the .intunewin package

From a command prompt in the folder containing `IntuneWinAppUtil.exe`:

```cmd
IntuneWinAppUtil.exe -c "C:\Packaging\EPM\source" -s "IntuneUpgradeScriptPANW.ps1" -o "C:\Packaging\EPM\output" -q
```

- `-c` is the source folder, `-s` is the setup file, `-o` is the output folder, and `-q` runs quietly.
- The output is `C:\Packaging\EPM\output\IntuneUpgradeScriptPANW.intunewin`.

## 4. Create the app in Intune

Go to **Intune admin center** (intune.microsoft.com) → **Apps** → **Windows** → **Create** → **App type: Windows app (Win32)** → **Select**.

### App information
- **Select app package file:** upload the `.intunewin` file.
- **Name:** `CyberArk EPM Agent - Tenant Migration`
- **Description:** short summary of what the app does.
- **Publisher:** your organization or CyberArk.

### Program
| Field | Value |
|---|---|
| Install command | `powershell.exe -ExecutionPolicy Bypass -NoProfile -File .\IntuneUpgradeScriptPANW.ps1` |
| Uninstall command | `cmd.exe /c exit 0` (placeholder; this app doesn't remove the agent) |
| Installation time required | `60` minutes |
| Allow available uninstall | No |
| Install behavior | **System** |
| Device restart behavior | Determine behavior based on return codes |

**Return codes:** keep the defaults (`0` success, `1707` success, `3010` soft reboot, `1641` hard reboot, `1618` retry).

### Requirements
- **Operating system architecture:** 64-bit
- **Minimum operating system:** Windows 10 1607 (or your fleet's minimum)

### Detection rules
Use **Custom detection script** (not a simple file-exists rule). A file check would mark old-tenant machines as already installed and the migration would never run.

Save this as `EPM-Detect.ps1` and upload it. Replace the hostname with your old tenant.

```powershell
$exe = "C:\Program Files\CyberArk\Endpoint Privilege Manager\Agent\vf_agent.exe"
$reg = (Get-ItemProperty "HKLM:\SOFTWARE\Viewfinity\Agent" -ErrorAction SilentlyContinue).RegisteredAt
if ((Test-Path $exe) -and $reg -and ($reg -notlike "*<old tenant host>*")) {
    Write-Output "Installed on new tenant"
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
   .\IntuneUpgradeScriptPANW.ps1
   Write-Host "Exit code: $LASTEXITCODE"
   ```
4. Run the detection script the same way and confirm it prints `Installed on new tenant` only after a successful migration.

### 5b. Pilot deployment through Intune

1. Create a small Entra ID device group, for example `EPM-Migration-Pilot`, and add 1–3 test devices. Include one old-tenant device and, if possible, one with no agent.
2. In the app, go to **Properties → Assignments → Required → Add group**, then select the pilot group.
3. On a pilot device, force a sync: **Settings → Accounts → Access work or school → (your account) → Info → Sync**. Alternatively, restart the *Microsoft Intune Management Extension* service.
4. Wait a few minutes for the app to install.

### 5c. Verify

| Check | How |
|---|---|
| Intune status | **Apps → CyberArk EPM Agent - Tenant Migration → Device install status** shows *Installed* |
| Agent present | `C:\Program Files\CyberArk\Endpoint Privilege Manager\Agent\vf_agent.exe` exists |
| Tenant | `(Get-ItemProperty "HKLM:\SOFTWARE\Viewfinity\Agent").RegisteredAt` shows the **new** tenant |
| EPM console | The device appears in the new tenant's console and checks in |
| Old-tenant device | It is no longer reporting to the old tenant (or is marked for cleanup) |

### 5d. Logs for troubleshooting

| Log | Location |
|---|---|
| MSI install log | `C:\Windows\Temp\EPM_Install.log` |
| Intune Management Extension | `C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\IntuneManagementExtension.log` and `AppWorkload.log` |
| Script output | In `IntuneManagementExtension.log`; or add `Start-Transcript` to the script |

Common issues:
- **"MSI not found" or "Config file not found":** file names in the source folder don't match what the script expects. Rebuild the package.
- **App shows *Not detected* after install:** the detection script isn't returning exit `0` with stdout output, or the migration didn't complete. Check `RegisteredAt` and `EPM_Install.log`.
- **Install exit code 1603 or 1618:** another installer is running, or the MSI failed. Check `EPM_Install.log`.
- **Migration skipped:** `RegisteredAt` didn't match `$oldTenantURL`, or the registry was read from the 32-bit view.

## 6. Roll out

1. Review pilot results for a few days.
2. Expand assignments to larger groups in waves, still as **Required**.
3. Monitor **Device install status** and **Install status** reports.
4. Once the migration is complete, remove the old tenant's secure token from the package, or retire the app.

## Notes

- This app has no real uninstall or rollback. To revert a device to the old tenant, you'd have to reinstall using the old tenant's configuration.
- If you update the script or the MSI, rebuild the `.intunewin` and upload it to the existing app via **Properties → App information → Edit**.
