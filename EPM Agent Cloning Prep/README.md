# EPM Agent Cloning Prep – AWS Golden Image (EC2)

Steps for building a sysprepped Windows Server AMI that has the CyberArk EPM agent installed, so that each instance launched from it registers as a new, unique endpoint.

## Prerequisites
- A Windows Server EC2 instance with the EPM agent installed and registered to a **test set**.
- **EC2Launch v2**, which is included in Windows Server 2022 and later AMIs.
- Local Administrator access on the instance.
- A **secure token** to bypass agent self-defense, unless self-defense is already disabled. See [Bypass agent protection](https://docs.cyberark.com/epm/latest/en/content/policies/protecting%20agents.htm#Bypassagentprotection).

## Step 1 – Run `EPM-PrepareForCloning.bat`
1. Copy `EPM-PrepareForCloning.bat` to the instance.
2. Run it as Administrator. It prompts for elevation if needed.
3. Enter the secure token when prompted, or press **ENTER** if self-defense is already disabled.
4. The script does the following:
   - Disables agent self-defense, using the token.
   - Stops the agent services: `vf_agent.exe -StopPasServ` and `-StopServ`.
   - Clears `...\Agent\Trace` and deletes `...\Agent\Config\vf_policies.xml`.
     If `vf_policies.xml` can't be deleted (after 3 retries), the script shows a warning and carries on.
   - Backs up and deletes the **AgentID** value under `HKLM\SOFTWARE\Viewfinity\Agent`, in both the 64-bit and 32-bit views.
5. Confirm that it ends with **"EPM Agent Cloning Preparation Complete"**. If it reports errors, do not continue.
   If the summary warns that `vf_policies.xml` was **not** deleted, delete it manually before continuing. If self-defense is enabled, rerun the script with a secure token first.
   A note that no AgentID was found is expected if the value was already removed by an earlier run.
6. **Delete the `AgentID-backup-*.txt` file(s)** that the script writes next to itself, along with the script. Otherwise they become part of the image.

> ⚠️ Do **not** reboot the instance or restart the EPM services after this step. The agent would re-register and undo the prep.

## Step 2 – Sysprep with EC2Launch v2
From an elevated PowerShell prompt, run:

```powershell
& "C:\Program Files\Amazon\EC2Launch\ec2launch.exe" sysprep --shutdown
```

This command generalizes Windows (new SID, hostname, and Administrator password on the next boot) and then **shuts down** the instance. It does **not** create the AMI.

> If `ec2launch.exe` is missing, the instance is probably using EC2Launch v1 (Server 2016/2019). Use a Server 2022+ AMI, or install EC2Launch v2.

## Step 3 – Create the AMI
Wait until the instance shows **Stopped**. **Do not start it again.** Then use one of the following:

- **Console:** EC2 → Instances → select the instance → **Actions → Image and templates → Create image**
- **CLI:**
  ```bash
  aws ec2 create-image --instance-id i-xxxxxxxxxxxxxxxxx \
    --name "epm-golden-<version>" --description "EPM agent prepared for cloning"
  ```

Wait until the AMI status is **Available** (EC2 → Images → AMIs).

## Step 4 – Launch from the AMI (IMDSv2 required)
The organization's SCP (`RequireIMDS2Token`) **denies `RunInstances`** unless IMDSv2 is required. A custom AMI does not carry this setting over, so set it at launch.

**Console:** Launch instance → **Advanced details**:
- **Metadata version:** `V2 only (token required)`
- **Metadata response hop limit:** `1` or `2` (values above 2 are also denied)

**CLI:**
```bash
aws ec2 run-instances --image-id ami-xxxxxxxxxxxxxxxxx \
  --instance-type t3.large --subnet-id subnet-xxxxxxxx --key-name <key> \
  --metadata-options "HttpTokens=required,HttpPutResponseHopLimit=2,HttpEndpoint=enabled" \
  --no-associate-public-ip-address
```

**Optional: make the AMI default to IMDSv2.** This cannot be undone.
```bash
aws ec2 modify-image-attribute --image-id ami-xxxxxxxxxxxxxxxxx --imds-support v2.0
```

> IMDS options **can't be changed after launch**, because the SCP also denies `ec2:ModifyInstanceMetadataOptions`. Get them right when you launch.
>
> The SCP also denies launches that assign a **public IP**. Disable *Auto-assign public IP* and connect through SSM Session Manager or Fleet Manager instead.

## Step 5 – Verify the clones
Launch **2 or 3 instances** from the AMI and check each one:
- [ ] Each instance has a unique hostname.
- [ ] The EPM agent services start on first boot.
- [ ] Each instance appears in the EPM console as a **new, separate endpoint**, with no duplicate or overwritten records.
- [ ] A new AgentID is present under `HKLM\SOFTWARE\Viewfinity\Agent`, and it is different on each clone.
- [ ] Policies are applied, and the agent version is correct.
- [ ] The agent still works after a reboot.
