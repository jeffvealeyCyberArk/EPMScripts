#Requires -Version 5.1
# DISCLAIMER:
# This is a sample script provided for educational purposes only.
# Use this script at your own risk. The author assumes no liability for any damages or issues caused by its use.

<#
.SYNOPSIS
    Backs up the configuration of one or more CyberArk EPM sets to disk, and restores a backup into a set.

.DESCRIPTION
    BACKUP mode exports, for each selected set:
      - every application policy (full definitions, in policy order)
      - every application group (full definitions)
      - the general agent configuration
      - a list of computer-specific agent configurations (reference only)
    and writes them to a timestamped folder (optionally zipped) together with a Manifest.json.

    RESTORE mode reads a backup folder (or .zip) and recreates its application groups and policies,
    and/or the general agent configuration, in a destination set - for example a new set created to
    replace one that was deleted by mistake. It shows a preview and asks for 'yes' before writing.

    Authenticates with OAuth2 via CyberArk Identity (ISPSS).
    Compatible with Windows PowerShell 5.1 and PowerShell 7.x (Windows, macOS, Linux).

    Run with no parameters for a fully interactive session. Supply the parameters below to run a
    backup unattended (e.g. as a scheduled task).

.PARAMETER Mode
    Backup or Restore. Prompted for if omitted.

.PARAMETER IdentityTenant
    Identity tenant subdomain (e.g. 'abc1234' from abc1234.id.cyberark.cloud) or full host name.

.PARAMETER AppAlias
    OAuth2 app alias of the custom EPM API web app configured in Identity Administration.

.PARAMETER Credential
    Service user credential. For scheduled tasks on Windows, save it once with
    Get-Credential | Export-Clixml -Path .\epm-cred.xml   and pass (Import-Clixml .\epm-cred.xml).

.PARAMETER ApiBaseUrl
    EPM API base URL, e.g. https://api-na.epm.cyberark.cloud/API or https://mycompany.epm.cyberark.com/EPM/API

.PARAMETER SetId
    Backup mode: one or more Set IDs to back up.

.PARAMETER AllSets
    Backup mode: back up every set the service user can see.

.PARAMETER OutputPath
    Backup mode: folder in which the timestamped backup folder is created.

.PARAMETER Zip
    Backup mode: also compress the backup folder into a .zip next to it.

.PARAMETER BackupPath
    Restore mode: a set backup folder (containing Manifest.json), its parent backup folder, or a .zip.

.EXAMPLE
    .\EPM-BackupSetConfiguration.ps1

.EXAMPLE
    .\EPM-BackupSetConfiguration.ps1 -Mode Backup -IdentityTenant abc1234 -AppAlias EPMAPIApp `
        -Credential (Import-Clixml C:\Secure\epm-cred.xml) -ApiBaseUrl https://api-na.epm.cyberark.cloud/API `
        -AllSets -OutputPath D:\EPMBackups -Zip
#>

[CmdletBinding()]
param(
    [ValidateSet('Backup', 'Restore')][string]$Mode,
    [string]$IdentityTenant,
    [string]$AppAlias,
    [System.Management.Automation.PSCredential]$Credential,
    [string]$ApiBaseUrl,
    [string[]]$SetId,
    [switch]$AllSets,
    [string]$OutputPath,
    [switch]$Zip,
    [string]$BackupPath
)

# Reference docs:
#   Policy APIs:                            https://docs.cyberark.com/epm/latest/en/content/webservices/policyapis.htm
#   Copy agent configuration to other sets: https://docs.cyberark.com/epm/latest/en/content/webservices/copyconfigtootherset.htm
#
# API calls used:
#   GET  /Sets                                               - list sets
#   POST /Sets/{setId}/Policies/Server/Search                - Get policies
#   GET  /Sets/{setId}/Policies/Server/{policyId}            - Get policy details
#   POST /Sets/{setId}/Policies/Server                       - Create policy              (restore)
#   POST /Sets/{setId}/Policies/ApplicationGroups/Search     - Get application groups
#   GET  /Sets/{setId}/Policies/ApplicationGroups/{id}       - Get application group details
#   POST /Sets/{setId}/Policies/ApplicationGroups            - Create application group   (restore)
#   POST /Sets/{setId}/Policies/AgentConfiguration/Search    - Get agent configurations
#   GET  /Sets/{setId}/Policies/AgentConfiguration/{id}      - Get agent configuration details
#   PUT  /Sets/{setId}/Policies/AgentConfiguration/{id}      - Update agent configuration (restore)
#
# What a backup does NOT contain (no API, or not restorable):
#   - The set itself, its computers / agents, computer groups, users, roles and custom end-user dialogs.
#   - Event / inbox data.
# What restore cannot recreate:
#   - Default policies (types 1, 2, 3, 7, 8) - not supported by the Create policy API; they exist in every set.
#   - Computer-specific agent configurations (tied to agent IDs that change when agents re-register).
#   - Policy targets (specific computers/groups) - those policies are skipped, or created INACTIVE and
#     applied to all computers if you opt in, so you can re-target them before activating.


# Script starts here...

#==============================================================================
# GLOBAL SETTINGS
#==============================================================================

$ErrorActionPreference = 'Stop'

if ($PSVersionTable.PSVersion.Major -lt 6) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
}

$script:BackupFormatVersion = 1
$script:EmptyGuid          = '00000000-0000-0000-0000-000000000000'
$script:UnsupportedTypes   = @(1, 2, 3, 7, 8)   # Default policies not supported by Create policy API
$script:ReadDelaySeconds   = 1                  # Pause between read calls
$script:WriteDelaySeconds  = 6                  # Pause between write calls (20 calls / 2 min)
$script:MaxRetries         = 4
$script:LastCallTime       = [datetime]::MinValue
$script:AccessToken        = $null
$script:TokenExpiry        = [datetime]::MinValue
$script:ApiBase            = $null

# -NoTypeInformation is needed on 5.1 and obsolete (warns) on 7.x
$CsvArgs = @{ Encoding = 'UTF8' }
if ($PSVersionTable.PSVersion.Major -lt 6) { $CsvArgs.NoTypeInformation = $true }

#==============================================================================
# HELPER FUNCTIONS
#==============================================================================

function Write-Banner {
    param([string]$Text, [string]$Color = 'Cyan')
    Write-Host "============================================" -ForegroundColor $Color
    Write-Host "  $Text" -ForegroundColor $Color
    Write-Host "============================================" -ForegroundColor $Color
}

function Read-YesNo {
    param([string]$Prompt, [bool]$Default = $false)
    $suffix = if ($Default) { '(Y/n)' } else { '(y/N)' }
    $answer = Read-Host "$Prompt $suffix"
    if ([string]::IsNullOrWhiteSpace($answer)) { return $Default }
    return ($answer.Trim().ToLower() -in @('y', 'yes'))
}

function Set-JsonProperty {
    param($Object, [string]$Name, $Value)
    if ($Object.PSObject.Properties.Name -contains $Name) {
        $Object.$Name = $Value
    }
    else {
        $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
    }
}

function Get-ItemCount {
    param($Value)
    if ($null -eq $Value) { return 0 }
    return @($Value).Count
}

function Get-HttpStatusCode {
    param($ErrorRecord)
    $response = $ErrorRecord.Exception.Response
    if ($null -ne $response) {
        try { return [int]$response.StatusCode } catch { }
    }
    return 0
}

function Get-ApiErrorDetail {
    param($ErrorRecord)
    if ($ErrorRecord.ErrorDetails -and $ErrorRecord.ErrorDetails.Message) {
        return $ErrorRecord.ErrorDetails.Message
    }
    $response = $ErrorRecord.Exception.Response
    if ($null -ne $response -and ($response | Get-Member -Name GetResponseStream -ErrorAction SilentlyContinue)) {
        try {
            $reader = New-Object System.IO.StreamReader($response.GetResponseStream())
            $text = $reader.ReadToEnd()
            if ($text) { return $text }
        }
        catch { }
    }
    return $ErrorRecord.Exception.Message
}

function ConvertTo-PlainText {
    param([System.Security.SecureString]$Secure)
    return (New-Object System.Net.NetworkCredential('', $Secure)).Password
}

function Get-SafeName {
    # Makes a string safe to use as a folder name on Windows, macOS and Linux
    param([string]$Name)
    $safe = $Name -replace '[\\/:*?"<>|\x00-\x1F]', '_'
    $safe = $safe.Trim().TrimEnd('.')
    if ([string]::IsNullOrWhiteSpace($safe)) { $safe = 'Set' }
    if ($safe.Length -gt 60) { $safe = $safe.Substring(0, 60) }
    return $safe
}

function Save-Json {
    param($Object, [string]$Path)
    ConvertTo-Json -InputObject $Object -Depth 100 | Out-File -FilePath $Path -Encoding utf8
}

function Read-JsonFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $text = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    return (ConvertFrom-Json -InputObject $text)
}

function Get-DefaultFolder {
    $desktop = [Environment]::GetFolderPath("Desktop")
    if ([string]::IsNullOrWhiteSpace($desktop) -or -not (Test-Path $desktop)) { $desktop = (Get-Location).Path }
    return $desktop
}

#==============================================================================
# AUTHENTICATION (OAuth2 via CyberArk Identity / ISPSS)
#==============================================================================

function Get-IspssToken {
    $tokenUrl = "https://$($script:IdentityHost)/oauth2/token/$($script:IdentityAppAlias)"

    $plainPassword = ConvertTo-PlainText -Secure $script:IdentityCredential.Password
    $credentialPair = "$($script:IdentityCredential.UserName):$plainPassword"
    $encodedCredentials = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($credentialPair))
    $plainPassword = $null
    $credentialPair = $null

    $oauthHeaders = @{ "Authorization" = "Basic $encodedCredentials" }

    try {
        $tokenResponse = Invoke-RestMethod -Uri $tokenUrl -Method 'POST' -Headers $oauthHeaders `
            -ContentType 'application/x-www-form-urlencoded' -Body 'grant_type=client_credentials'
    }
    finally {
        $encodedCredentials = $null
        $oauthHeaders = $null
    }

    if ([string]::IsNullOrWhiteSpace($tokenResponse.access_token)) {
        throw "Identity returned no access_token."
    }

    $script:AccessToken = $tokenResponse.access_token
    $expiresIn = 3600
    if ($tokenResponse.expires_in) { $expiresIn = [int]$tokenResponse.expires_in }
    $script:TokenExpiry = (Get-Date).AddSeconds($expiresIn)
    return $expiresIn
}

function Update-TokenIfNeeded {
    param([switch]$Force)
    if ($Force -or (Get-Date) -ge $script:TokenExpiry.AddSeconds(-120)) {
        Write-Host "  Refreshing OAuth2 token..." -ForegroundColor DarkGray
        [void](Get-IspssToken)
    }
}

#==============================================================================
# EPM API WRAPPER (throttling, token refresh, retry on 429 / 5xx)
#==============================================================================

function Wait-Throttle {
    param([double]$Seconds)
    $elapsed = ((Get-Date) - $script:LastCallTime).TotalSeconds
    if ($elapsed -lt $Seconds) {
        Start-Sleep -Milliseconds ([int](($Seconds - $elapsed) * 1000))
    }
}

function Invoke-EpmApi {
    param(
        [Parameter(Mandatory)][ValidateSet('GET', 'POST', 'PUT', 'DELETE')][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        $Body = $null
    )

    $uri = "$($script:ApiBase)$Path"
    $isWrite = $Method -ne 'GET' -and -not ($Path -match '/Search(\?|$)')
    $delay = if ($isWrite) { $script:WriteDelaySeconds } else { $script:ReadDelaySeconds }

    $jsonBytes = $null
    if ($null -ne $Body) {
        $json = if ($Body -is [string]) { $Body } else { ConvertTo-Json -InputObject $Body -Depth 100 -Compress }
        $jsonBytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    }

    $attempt = 0
    $refreshedAfter401 = $false
    while ($true) {
        $attempt++
        Wait-Throttle -Seconds $delay
        Update-TokenIfNeeded

        $params = @{
            Uri         = $uri
            Method      = $Method
            Headers     = @{ "Authorization" = "Bearer $($script:AccessToken)" }
            ContentType = 'application/json; charset=utf-8'
        }
        if ($null -ne $jsonBytes) { $params.Body = $jsonBytes }

        try {
            $result = Invoke-RestMethod @params
            $script:LastCallTime = Get-Date
            return $result
        }
        catch {
            $script:LastCallTime = Get-Date
            $status = Get-HttpStatusCode -ErrorRecord $_
            $detail = Get-ApiErrorDetail -ErrorRecord $_

            if ($status -eq 401 -and -not $refreshedAfter401) {
                $refreshedAfter401 = $true
                Update-TokenIfNeeded -Force
                continue
            }
            if (($status -eq 429 -or $status -ge 500) -and $attempt -le $script:MaxRetries) {
                $wait = [Math]::Min(120, 15 * $attempt)
                Write-Host "  HTTP $status - waiting $wait seconds before retry $attempt of $($script:MaxRetries)..." -ForegroundColor Yellow
                Start-Sleep -Seconds $wait
                continue
            }
            throw ("HTTP {0}: {1}" -f $status, $detail)
        }
    }
}

function Get-AllPolicySummaries {
    param([string]$SetId)
    $pageSize = 500
    $offset = 0
    $all = New-Object System.Collections.ArrayList
    do {
        $page = Invoke-EpmApi -Method POST -Path "/Sets/$SetId/Policies/Server/Search?limit=$pageSize&offset=$offset" -Body @{}
        $items = @()
        if ($null -ne $page.Policies) { $items = @($page.Policies) }
        if ($items.Count -gt 0) { [void]$all.AddRange($items) }
        $offset += $items.Count
        $total = if ($page.FilteredCount) { [int]$page.FilteredCount } elseif ($page.TotalCount) { [int]$page.TotalCount } else { 0 }
    } while ($items.Count -eq $pageSize -and ($total -eq 0 -or $offset -lt $total))
    return , $all
}

function Get-AllAgentConfigSummaries {
    param([string]$SetId)
    $pageSize = 1000
    $offset = 0
    $all = New-Object System.Collections.ArrayList
    do {
        $page = Invoke-EpmApi -Method POST -Path "/Sets/$SetId/Policies/AgentConfiguration/Search?limit=$pageSize&offset=$offset" -Body @{}
        $items = @()
        if ($null -ne $page.Policies) { $items = @($page.Policies) }
        if ($items.Count -gt 0) { [void]$all.AddRange($items) }
        $offset += $items.Count
    } while ($items.Count -eq $pageSize)
    return , $all
}

function Get-PolicyObjectFromDetails {
    param($Details)
    if ($null -ne $Details -and $Details.PSObject.Properties.Name -contains 'Policy' -and $null -ne $Details.Policy) {
        return $Details.Policy
    }
    return $Details
}

function Get-AllAppGroupSummaries {
    param([string]$SetId)
    $pageSize = 500
    $offset = 0
    $all = New-Object System.Collections.ArrayList
    do {
        $page = Invoke-EpmApi -Method POST -Path "/Sets/$SetId/Policies/ApplicationGroups/Search?limit=$pageSize&offset=$offset" -Body @{}
        $items = @()
        if ($null -ne $page.Policies) { $items = @($page.Policies) }
        if ($items.Count -gt 0) { [void]$all.AddRange($items) }
        $offset += $items.Count
    } while ($items.Count -eq $pageSize)
    return , $all
}

function Add-GuidStrings {
    param($Node, $Collector)
    if ($null -eq $Node) { return }
    if ($Node -is [string]) { [void]$Collector.Add($Node); return }
    if ($Node -is [System.Management.Automation.PSCustomObject]) {
        foreach ($prop in @($Node.PSObject.Properties)) { Add-GuidStrings -Node $prop.Value -Collector $Collector }
        return
    }
    if ($Node -is [System.Collections.IList]) {
        foreach ($item in $Node) { Add-GuidStrings -Node $item -Collector $Collector }
    }
}

function Update-GuidReferences {
    param($Node, [hashtable]$Map)
    if ($null -eq $Node) { return }
    if ($Node -is [System.Management.Automation.PSCustomObject]) {
        foreach ($prop in @($Node.PSObject.Properties)) {
            $value = $prop.Value
            if ($value -is [string]) {
                if ($Map.ContainsKey($value)) { $prop.Value = $Map[$value] }
            }
            elseif ($null -ne $value) { Update-GuidReferences -Node $value -Map $Map }
        }
        return
    }
    if ($Node -is [System.Collections.IList]) {
        for ($i = 0; $i -lt $Node.Count; $i++) {
            $value = $Node[$i]
            if ($value -is [string]) {
                if ($Map.ContainsKey($value)) { $Node[$i] = $Map[$value] }
            }
            elseif ($null -ne $value) { Update-GuidReferences -Node $value -Map $Map }
        }
    }
}

function Clear-ApplicationIds {
    # Inline application definitions must be created with an empty Id.
    # Entries whose Id is a known destination application group are references and are kept.
    param($Body, $KeepIds)
    if ($null -eq $Body -or -not ($Body.PSObject.Properties.Name -contains 'Applications')) { return }
    foreach ($app in @($Body.Applications)) {
        if ($null -eq $app -or -not ($app -is [System.Management.Automation.PSCustomObject])) { continue }
        if ($app.PSObject.Properties.Name -contains 'Id') {
            $id = [string]$app.Id
            if ($id -and $id -ne $script:EmptyGuid -and -not $KeepIds.Contains($id)) {
                $app.Id = $script:EmptyGuid
            }
        }
    }
}

function Clear-RuleIds {
    # Nested rules (e.g. the restriction rules under AccessControl) must be created with empty Ids,
    # otherwise EPM returns "You cannot create a new restriction rule while providing an Id".
    # Dialog references (UI* properties) are left alone.
    param($Node)
    if ($null -eq $Node) { return }
    if ($Node -is [System.Management.Automation.PSCustomObject]) {
        foreach ($prop in @($Node.PSObject.Properties)) {
            if ($prop.Name -like 'UI*') { continue }
            if ($prop.Name -eq 'Id' -and $prop.Value -is [string]) { $prop.Value = $script:EmptyGuid }
            elseif ($null -ne $prop.Value -and -not ($prop.Value -is [string])) { Clear-RuleIds -Node $prop.Value }
        }
        return
    }
    if ($Node -is [System.Collections.IList]) {
        foreach ($item in $Node) { Clear-RuleIds -Node $item }
    }
}

function Reset-DialogField {
    param($Node, [string]$Name)
    $found = $false
    if ($null -eq $Node) { return $false }
    if ($Node -is [System.Management.Automation.PSCustomObject]) {
        foreach ($prop in @($Node.PSObject.Properties)) {
            if ($prop.Name -eq $Name) {
                $value = $prop.Value
                if ($value -is [System.Management.Automation.PSCustomObject]) {
                    $idProp = @($value.PSObject.Properties | Where-Object { $_.Name -match '^(Id|DialogId|AlertId)$' })
                    if ($idProp.Count -gt 0) {
                        foreach ($ip in $idProp) { $ip.Value = $script:EmptyGuid }
                    }
                    else {
                        $value | Add-Member -NotePropertyName 'Id' -NotePropertyValue $script:EmptyGuid -Force
                    }
                    $found = $true
                }
                elseif ($value -is [string]) {
                    $prop.Value = $script:EmptyGuid
                    $found = $true
                }
            }
            elseif ($null -ne $prop.Value -and -not ($prop.Value -is [string])) {
                if (Reset-DialogField -Node $prop.Value -Name $Name) { $found = $true }
            }
        }
    }
    elseif ($Node -is [System.Collections.IList]) {
        foreach ($item in $Node) {
            if ($null -ne $item -and -not ($item -is [string])) {
                if (Reset-DialogField -Node $item -Name $Name) { $found = $true }
            }
        }
    }
    return $found
}

function Invoke-CreateWithDialogFallback {
    # Creates an object; if the destination rejects an end-user dialog (UIOnStart, UIOnBlock, ...),
    # resets that field to the default dialog of the same type and retries.
    param([string]$Path, $Body, [ref]$Notes)
    $resetFields = New-Object System.Collections.ArrayList
    for ($try = 1; $try -le 8; $try++) {
        try {
            return Invoke-EpmApi -Method POST -Path $Path -Body $Body
        }
        catch {
            $message = $_.Exception.Message
            $fields = @([regex]::Matches($message, 'Input parameter for (UI\w+) value is invalid') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
            $fixed = $false
            foreach ($f in $fields) {
                if ($resetFields -contains $f) { continue }
                if (Reset-DialogField -Node $Body -Name $f) {
                    [void]$resetFields.Add($f)
                    $fixed = $true
                }
                else {
                    Write-Host "  Dialog field $f not found in the policy body - see the backup JSON." -ForegroundColor Yellow
                }
            }
            if (-not $fixed) { throw }
            Write-Host "  Custom dialog not found in destination - using default for: $($fields -join ', '). Retrying..." -ForegroundColor Yellow
            $Notes.Value = "Default end-user dialog used for: $(($resetFields | Select-Object -Unique) -join ', ')"
        }
    }
    throw "Gave up after repeated end-user dialog errors."
}

function Get-NewObjectId {
    param($Response)
    foreach ($candidate in @($Response.Id, $Response.PolicyId)) {
        if ($candidate) { return [string]$candidate }
    }
    if ($Response -and $Response.Policy) { return [string]$Response.Policy.Id }
    return ''
}

function Show-SetList {
    param($Sets)
    $i = 1
    foreach ($s in $Sets) {
        Write-Host ("  [{0,2}] {1,-40} {2}" -f $i, $s.Name, $s.Id)
        $i++
    }
}

function Resolve-SetToken {
    # Turns a list number or a Set ID into a set object
    param([string]$Token, $Sets)
    $num = 0
    if ((Get-ItemCount $Sets) -gt 0 -and [int]::TryParse($Token, [ref]$num)) {
        if ($num -ge 1 -and $num -le @($Sets).Count) {
            $chosen = @($Sets)[$num - 1]
            return [PSCustomObject]@{ Id = [string]$chosen.Id; Name = [string]$chosen.Name }
        }
        return $null
    }
    $match = @($Sets) | Where-Object { $_.Id -eq $Token } | Select-Object -First 1
    $name = if ($match) { [string]$match.Name } else { '(name unknown)' }
    return [PSCustomObject]@{ Id = $Token; Name = $name }
}

#==============================================================================
# BACKUP
#==============================================================================

function Backup-EpmSet {
    # Exports one set to $SetDir. Returns the number of errors.
    param($Set, [string]$SetDir)

    New-Item -ItemType Directory -Path $SetDir -Force | Out-Null
    $rows = New-Object System.Collections.ArrayList
    $addRow = {
        param($Category, $Name, $Id, $Result, $Detail)
        [void]$rows.Add([PSCustomObject]@{ Category = $Category; Name = $Name; Id = $Id; Result = $Result; Detail = $Detail })
    }
    $counts = [ordered]@{ Policies = 0; ApplicationGroups = 0; GeneralAgentConfiguration = 0; ComputerAgentConfigurations = 0 }

    #--- Policies ---------------------------------------------------------------
    Write-Host ""
    Write-Host "Policies..." -ForegroundColor Cyan
    $policies = New-Object System.Collections.ArrayList
    try {
        $summaries = Get-AllPolicySummaries -SetId $Set.Id
        $ordered = @($summaries | Sort-Object { [int]$_.Order })
        Write-Host "  Found $($ordered.Count) policies." -ForegroundColor Gray
        $index = 0
        foreach ($summary in $ordered) {
            $index++
            Write-Host ("  [{0}/{1}] {2}" -f $index, $ordered.Count, $summary.PolicyName) -ForegroundColor DarkGray
            try {
                $details = Invoke-EpmApi -Method GET -Path "/Sets/$($Set.Id)/Policies/Server/$($summary.PolicyId)"
                [void]$policies.Add([PSCustomObject]@{ Summary = $summary; Policy = (Get-PolicyObjectFromDetails -Details $details) })
                & $addRow 'Policy' $summary.PolicyName $summary.PolicyId 'Exported' ''
            }
            catch {
                Write-Host "    [ERROR] $($_.Exception.Message)" -ForegroundColor Red
                # Keep the summary so the policy is at least listed in the backup
                [void]$policies.Add([PSCustomObject]@{ Summary = $summary; Policy = $null })
                & $addRow 'Policy' $summary.PolicyName $summary.PolicyId 'Error' "Get policy details failed: $($_.Exception.Message)"
            }
        }
    }
    catch {
        Write-Host "  [ERROR] Could not list policies: $($_.Exception.Message)" -ForegroundColor Red
        & $addRow 'Policy' '(policy list)' $Set.Id 'Error' $_.Exception.Message
    }
    Save-Json -Object @($policies) -Path (Join-Path $SetDir 'Policies.json')
    $counts.Policies = @($policies | Where-Object { $null -ne $_.Policy }).Count

    #--- Application groups -----------------------------------------------------
    Write-Host "Application groups..." -ForegroundColor Cyan
    $groups = New-Object System.Collections.ArrayList
    try {
        $groupSummaries = Get-AllAppGroupSummaries -SetId $Set.Id
        Write-Host "  Found $($groupSummaries.Count) application groups." -ForegroundColor Gray
        foreach ($g in $groupSummaries) {
            try {
                $gDetails = Invoke-EpmApi -Method GET -Path "/Sets/$($Set.Id)/Policies/ApplicationGroups/$($g.PolicyId)"
                [void]$groups.Add([PSCustomObject]@{ Summary = $g; Group = (Get-PolicyObjectFromDetails -Details $gDetails) })
                & $addRow 'AppGroup' $g.PolicyName $g.PolicyId 'Exported' ''
            }
            catch {
                Write-Host "    [ERROR] $($g.PolicyName): $($_.Exception.Message)" -ForegroundColor Red
                [void]$groups.Add([PSCustomObject]@{ Summary = $g; Group = $null })
                & $addRow 'AppGroup' $g.PolicyName $g.PolicyId 'Error' "Get application group details failed: $($_.Exception.Message)"
            }
        }
    }
    catch {
        Write-Host "  [ERROR] Could not list application groups: $($_.Exception.Message)" -ForegroundColor Red
        & $addRow 'AppGroup' '(group list)' $Set.Id 'Error' $_.Exception.Message
    }
    Save-Json -Object @($groups) -Path (Join-Path $SetDir 'ApplicationGroups.json')
    $counts.ApplicationGroups = @($groups | Where-Object { $null -ne $_.Group }).Count

    #--- Agent configuration ----------------------------------------------------
    Write-Host "Agent configuration..." -ForegroundColor Cyan
    try {
        $agentConfigs = Get-AllAgentConfigSummaries -SetId $Set.Id
        $general = @($agentConfigs) | Where-Object { $_.PolicyId -eq $Set.Id } | Select-Object -First 1
        if (-not $general) { $general = @($agentConfigs) | Where-Object { $_.IsAppliedToAllComputers -eq $true } | Select-Object -First 1 }
        $generalId = if ($general) { [string]$general.PolicyId } else { $Set.Id }

        $custom = @($agentConfigs | Where-Object { $_.PolicyId -ne $generalId })
        Save-Json -Object $custom -Path (Join-Path $SetDir 'ComputerAgentConfigurations.json')
        $counts.ComputerAgentConfigurations = $custom.Count
        if ($custom.Count -gt 0) {
            Write-Host "  $($custom.Count) computer-specific configuration(s) listed for reference (not restorable)." -ForegroundColor Gray
        }

        $acDetails = Invoke-EpmApi -Method GET -Path "/Sets/$($Set.Id)/Policies/AgentConfiguration/$generalId"
        Save-Json -Object $acDetails -Path (Join-Path $SetDir 'AgentConfiguration.json')
        $counts.GeneralAgentConfiguration = 1
        & $addRow 'AgentConfiguration' 'General configuration' $generalId 'Exported' ''
    }
    catch {
        Write-Host "  [ERROR] $($_.Exception.Message)" -ForegroundColor Red
        & $addRow 'AgentConfiguration' 'General configuration' $Set.Id 'Error' $_.Exception.Message
    }

    #--- Manifest and report ----------------------------------------------------
    $errorCount = @($rows | Where-Object { $_.Result -eq 'Error' }).Count
    $manifest = [PSCustomObject][ordered]@{
        BackupFormatVersion = $script:BackupFormatVersion
        CreatedUtc          = (Get-Date).ToUniversalTime().ToString('o')
        CreatedBy           = 'EPM-BackupSetConfiguration.ps1'
        ApiBase             = $script:ApiBase
        SetId               = $Set.Id
        SetName             = $Set.Name
        Counts              = [PSCustomObject]$counts
        Errors              = $errorCount
    }
    Save-Json -Object $manifest -Path (Join-Path $SetDir 'Manifest.json')
    $rows | Export-Csv -Path (Join-Path $SetDir 'BackupReport.csv') @CsvArgs

    $color = if ($errorCount -gt 0) { 'Yellow' } else { 'Green' }
    Write-Host ("  Saved: {0} policies, {1} application groups, agent configuration: {2}, errors: {3}" -f `
        $counts.Policies, $counts.ApplicationGroups, $(if ($counts.GeneralAgentConfiguration) { 'yes' } else { 'no' }), $errorCount) -ForegroundColor $color
    return $errorCount
}

#==============================================================================
# RESTORE: locate and load a backup
#==============================================================================

function Resolve-BackupSetFolder {
    # Accepts a set folder, a parent backup folder or a .zip, and returns the set folder to restore from
    param([string]$Path)

    $Path = $Path.Trim().Trim('"').Trim("'")
    if (-not (Test-Path -LiteralPath $Path)) { throw "Path not found: $Path" }

    if ((Get-Item -LiteralPath $Path).PSIsContainer -eq $false) {
        if ([IO.Path]::GetExtension($Path) -ne '.zip') { throw "Expected a folder or a .zip file: $Path" }
        $extractTo = Join-Path (Split-Path -Parent $Path) ("{0}_extracted_{1}" -f [IO.Path]::GetFileNameWithoutExtension($Path), (Get-Date -Format 'yyyyMMdd_HHmmss'))
        Write-Host "Extracting to: $extractTo" -ForegroundColor Gray
        Expand-Archive -LiteralPath $Path -DestinationPath $extractTo -Force
        $Path = $extractTo
    }

    if (Test-Path -LiteralPath (Join-Path $Path 'Manifest.json')) { return (Resolve-Path -LiteralPath $Path).Path }

    $candidates = @(Get-ChildItem -LiteralPath $Path -Directory | Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'Manifest.json') })
    if ($candidates.Count -eq 0) { throw "No Manifest.json found in $Path or its subfolders." }
    if ($candidates.Count -eq 1) { return $candidates[0].FullName }

    Write-Host ""
    Write-Host "This backup contains several sets. Which one do you want to restore?" -ForegroundColor Yellow
    $i = 1
    $infos = foreach ($c in $candidates) {
        $m = Read-JsonFile -Path (Join-Path $c.FullName 'Manifest.json')
        Write-Host ("  [{0,2}] {1,-40} {2}" -f $i, $m.SetName, $m.SetId)
        $i++
        $c.FullName
    }
    while ($true) {
        $answer = (Read-Host "Set to restore (number)").Trim()
        $num = 0
        if ([int]::TryParse($answer, [ref]$num) -and $num -ge 1 -and $num -le @($infos).Count) { return @($infos)[$num - 1] }
    }
}

#==============================================================================
# INTERACTIVE CONFIGURATION
#==============================================================================

Write-Banner "EPM Set Configuration Backup / Restore"
Write-Host "PowerShell $($PSVersionTable.PSVersion)" -ForegroundColor DarkGray
Write-Host ""

$unattended = $Mode -eq 'Backup' -and $IdentityTenant -and $AppAlias -and $Credential -and $ApiBaseUrl -and $OutputPath -and ($AllSets -or $SetId)

if (-not $Mode) {
    Write-Host "Select mode:" -ForegroundColor Yellow
    Write-Host "  [1] Backup  - export one or more sets to files (makes no changes)"
    Write-Host "  [2] Restore - recreate a set's policies / agent configuration from a backup"
    $modeChoice = Read-Host "Enter choice (1 or 2)"
    switch ($modeChoice) {
        '1' { $Mode = 'Backup' }
        '2' { $Mode = 'Restore' }
        default { Write-Host "Invalid choice. Exiting." -ForegroundColor Red; exit 1 }
    }
}
Write-Host "Mode: $Mode" -ForegroundColor Cyan

# In restore mode, read the backup first so problems with the files show up before signing in
if ($Mode -eq 'Restore') {
    if (-not $BackupPath) {
        Write-Host ""
        $BackupPath = Read-Host "Enter the backup to restore (set folder with Manifest.json, the parent backup folder, or a .zip)"
    }
    try {
        $backupSetDir = Resolve-BackupSetFolder -Path $BackupPath
        $manifest = Read-JsonFile -Path (Join-Path $backupSetDir 'Manifest.json')
        $backupPolicies = @(Read-JsonFile -Path (Join-Path $backupSetDir 'Policies.json') | Where-Object { $null -ne $_ })
        $backupGroups = @(Read-JsonFile -Path (Join-Path $backupSetDir 'ApplicationGroups.json') | Where-Object { $null -ne $_ })
        $backupAgentConfig = Read-JsonFile -Path (Join-Path $backupSetDir 'AgentConfiguration.json')
    }
    catch {
        Write-Host "Could not read backup: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
    if ([int]$manifest.BackupFormatVersion -gt $script:BackupFormatVersion) {
        Write-Host "This backup was made by a newer version of the script (format $($manifest.BackupFormatVersion)). Exiting." -ForegroundColor Red
        exit 1
    }
    Write-Host ""
    Write-Host "Backup folder: $backupSetDir" -ForegroundColor Gray
    Write-Host "  Set:                 $($manifest.SetName)  [$($manifest.SetId)]" -ForegroundColor Gray
    Write-Host "  Created (UTC):       $($manifest.CreatedUtc)" -ForegroundColor Gray
    Write-Host "  Policies:            $(@($backupPolicies | Where-Object { $null -ne $_.Policy }).Count)" -ForegroundColor Gray
    Write-Host "  Application groups:  $(@($backupGroups | Where-Object { $null -ne $_.Group }).Count)" -ForegroundColor Gray
    Write-Host "  Agent configuration: $(if ($null -ne $backupAgentConfig) { 'yes' } else { 'no' })" -ForegroundColor Gray
    if ([int]$manifest.Errors -gt 0) {
        Write-Host "  Warning: the backup recorded $($manifest.Errors) error(s) - see BackupReport.csv." -ForegroundColor Yellow
    }
}

#------------------------------------------------------------------------------
# OAuth2 via CyberArk Identity (ISPSS)
#------------------------------------------------------------------------------
if (-not $unattended) {
    Write-Host ""
    Write-Host "--- OAuth2 via CyberArk Identity (ISPSS) ---" -ForegroundColor Yellow
    Write-Host "The service user's EPM role needs permission to view policies, application groups" -ForegroundColor Gray
    Write-Host "and agent configuration (backup), plus create/update them in the destination (restore)." -ForegroundColor Gray
    Write-Host ""
}

if (-not $IdentityTenant) {
    $IdentityTenant = Read-Host "Enter Identity tenant subdomain (e.g., 'abc1234' from abc1234.id.cyberark.cloud)"
}
if ([string]::IsNullOrWhiteSpace($IdentityTenant)) { Write-Host "Identity subdomain is required. Exiting." -ForegroundColor Red; exit 1 }
$IdentityTenant = $IdentityTenant.Trim() -replace '^https?://', '' -replace '/.*$', ''
$script:IdentityHost = if ($IdentityTenant -like '*.*') { $IdentityTenant } else { "$IdentityTenant.id.cyberark.cloud" }

if (-not $AppAlias) { $AppAlias = Read-Host "Enter OAuth app alias (configured in Identity Administration)" }
$script:IdentityAppAlias = $AppAlias.Trim()

if (-not $Credential) {
    $identityServiceUser = (Read-Host "Enter service user (e.g., svc-epm-api@mycompany.cyberark.cloud)").Trim()
    $identitySecurePassword = Read-Host "Enter service user password" -AsSecureString
    $Credential = New-Object System.Management.Automation.PSCredential($identityServiceUser, $identitySecurePassword)
}
$script:IdentityCredential = $Credential

#------------------------------------------------------------------------------
# EPM API base URL
#------------------------------------------------------------------------------
if ($ApiBaseUrl) {
    $script:ApiBase = $ApiBaseUrl.Trim().TrimEnd('/')
}
else {
    Write-Host ""
    Write-Host "Select how to reach the EPM API:" -ForegroundColor Yellow
    Write-Host "  [1] Tenant URL  - https://<name>.epm.cyberark.com/EPM/API"
    Write-Host "  [2] Regional API - https://api-<region>.epm.cyberark.cloud/API"
    Write-Host "  [3] Custom API base URL"
    $urlChoice = Read-Host "Enter choice (1, 2, or 3)"
    switch ($urlChoice) {
        "2" {
            $region = (Read-Host "Enter region (e.g., 'na', 'eu', 'uk', 'au', 'in', 'jp', 'sg', 'ca')").Trim()
            $script:ApiBase = "https://api-$region.epm.cyberark.cloud/API"
        }
        "3" {
            $script:ApiBase = (Read-Host "Enter full API base URL (e.g., https://mycompany.epm.cyberark.com/EPM/API)").Trim().TrimEnd('/')
        }
        default {
            if ($urlChoice -ne "1") { Write-Host "Invalid choice. Using tenant URL." -ForegroundColor Yellow }
            $epmServerName = (Read-Host "Enter EPM server name (e.g., 'mycompany' from mycompany.epm.cyberark.com)").Trim()
            $script:ApiBase = "https://$epmServerName.epm.cyberark.com/EPM/API"
        }
    }
}

Write-Host ""
Write-Host "Authenticating via OAuth2 (client credentials flow)..." -ForegroundColor Cyan
try {
    $expiresIn = Get-IspssToken
    Write-Host "OAuth2 authentication successful! (token refreshed automatically; expires in $expiresIn s)" -ForegroundColor Green
}
catch {
    Write-Host "OAuth2 authentication failed: $(Get-ApiErrorDetail -ErrorRecord $_)" -ForegroundColor Red
    Write-Host ""
    Write-Host "Troubleshooting tips:" -ForegroundColor Yellow
    Write-Host "  - Verify the Identity subdomain and app alias"
    Write-Host "  - Verify the service user credentials"
    Write-Host "  - Ensure the service user is bound to the web app in the Tokens tab"
    Write-Host "  - Ensure the service user is assigned to an EPM role"
    exit 1
}
Write-Host "EPM API base: $($script:ApiBase)" -ForegroundColor Gray

$setList = @()
try {
    $setsResponse = Invoke-EpmApi -Method GET -Path "/Sets"
    if ($null -ne $setsResponse.Sets) { $setList = @($setsResponse.Sets | Sort-Object Name) }
}
catch {
    Write-Host "Could not list sets ($($_.Exception.Message)). You can still enter Set IDs." -ForegroundColor Yellow
    if ($AllSets) { Write-Host "-AllSets needs the set list. Exiting." -ForegroundColor Red; exit 1 }
}

#==============================================================================
# BACKUP MODE
#==============================================================================

if ($Mode -eq 'Backup') {
    $setsToBackup = New-Object System.Collections.ArrayList

    if ($AllSets) {
        [void]$setsToBackup.AddRange(@($setList | ForEach-Object { [PSCustomObject]@{ Id = [string]$_.Id; Name = [string]$_.Name } }))
    }
    elseif ($SetId) {
        foreach ($id in $SetId) {
            $s = Resolve-SetToken -Token $id.Trim() -Sets $setList
            if ($null -eq $s) { Write-Host "Invalid -SetId value: $id" -ForegroundColor Red; exit 1 }
            [void]$setsToBackup.Add($s)
        }
    }
    else {
        Write-Host ""
        Write-Host "Select the set(s) to back up:" -ForegroundColor Yellow
        if ($setList.Count -gt 0) { Show-SetList -Sets $setList }
        Write-Host "  Enter one or more numbers / Set IDs separated by commas, or 'all'."
        while ($setsToBackup.Count -eq 0) {
            $answer = (Read-Host "Set(s) to back up").Trim()
            if ([string]::IsNullOrWhiteSpace($answer)) { continue }
            if ($answer -eq 'all') {
                [void]$setsToBackup.AddRange(@($setList | ForEach-Object { [PSCustomObject]@{ Id = [string]$_.Id; Name = [string]$_.Name } }))
                if ($setsToBackup.Count -eq 0) { Write-Host "No sets listed - enter Set IDs instead." -ForegroundColor Yellow }
                continue
            }
            $ok = $true
            $picked = foreach ($token in ($answer -split ',')) {
                $t = $token.Trim()
                if (-not $t) { continue }
                $s = Resolve-SetToken -Token $t -Sets $setList
                if ($null -eq $s) { Write-Host "Invalid selection: $t" -ForegroundColor Yellow; $ok = $false } else { $s }
            }
            if ($ok) { [void]$setsToBackup.AddRange(@($picked)) }
        }
    }

    # Remove duplicates
    $seenIds = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $setsToBackup = @($setsToBackup | Where-Object { $seenIds.Add([string]$_.Id) })
    if ($setsToBackup.Count -eq 0) { Write-Host "No sets to back up. Exiting." -ForegroundColor Red; exit 1 }

    if (-not $OutputPath) {
        $defaultRoot = Get-DefaultFolder
        Write-Host ""
        Write-Host "Backups are written to a new 'EPM-SetBackup_<timestamp>' folder inside: $defaultRoot" -ForegroundColor Gray
        $OutputPath = Read-Host "Enter a different parent folder (press Enter to use the default)"
        if ([string]::IsNullOrWhiteSpace($OutputPath)) { $OutputPath = $defaultRoot }
    }
    if (-not $unattended -and -not $Zip) {
        $Zip = [switch](Read-YesNo -Prompt "Also create a .zip of the backup?" -Default $true)
    }

    $rootDir = Join-Path $OutputPath "EPM-SetBackup_$(Get-Date -Format 'yyyyMMdd_HHmmss')"
    New-Item -ItemType Directory -Path $rootDir -Force | Out-Null

    $totalErrors = 0
    $n = 0
    foreach ($set in $setsToBackup) {
        $n++
        Write-Host ""
        Write-Banner ("BACKING UP SET {0}/{1}: {2}" -f $n, $setsToBackup.Count, $set.Name) 'Yellow'
        Write-Host "Set ID: $($set.Id)" -ForegroundColor Gray
        $setDir = Join-Path $rootDir ("{0}_{1}" -f (Get-SafeName $set.Name), $set.Id)
        $totalErrors += Backup-EpmSet -Set $set -SetDir $setDir
    }

    $zipPath = $null
    if ($Zip) {
        $zipPath = "$rootDir.zip"
        try {
            Compress-Archive -Path (Join-Path $rootDir '*') -DestinationPath $zipPath -Force
        }
        catch {
            Write-Host "Could not create zip: $($_.Exception.Message)" -ForegroundColor Yellow
            $zipPath = $null
        }
    }

    Write-Host ""
    Write-Banner "BACKUP COMPLETE" $(if ($totalErrors -gt 0) { 'Yellow' } else { 'Green' })
    Write-Host "  Sets backed up: $($setsToBackup.Count)" -ForegroundColor Gray
    Write-Host "  Folder:         $rootDir" -ForegroundColor Gray
    if ($zipPath) { Write-Host "  Zip:            $zipPath" -ForegroundColor Gray }
    if ($totalErrors -gt 0) {
        Write-Host "  Errors:         $totalErrors (see BackupReport.csv in each set folder)" -ForegroundColor Yellow
    }
    Write-Host ""
    Write-Host "Store the backup somewhere other than this machine. It contains your full policy" -ForegroundColor Yellow
    Write-Host "definitions, so protect it like any other security configuration." -ForegroundColor Yellow

    $script:IdentityCredential = $null
    $script:AccessToken = $null
    if ($totalErrors -gt 0) { exit 2 }
    exit 0
}

#==============================================================================
# RESTORE MODE
#==============================================================================

Write-Host ""
Write-Host "Select the DESTINATION set to restore into:" -ForegroundColor Yellow
Write-Host "  (To replace a deleted set, create a new set in the EPM console first.)" -ForegroundColor Gray
if ($setList.Count -gt 0) { Show-SetList -Sets $setList }
Write-Host "  Or paste a Set ID directly."
$destSet = $null
while ($null -eq $destSet) {
    $answer = (Read-Host "DESTINATION set (number or Set ID)").Trim()
    if ($answer) { $destSet = Resolve-SetToken -Token $answer -Sets $setList }
}
Write-Host ""
Write-Host "Backup of:   $($manifest.SetName)  [$($manifest.SetId)]" -ForegroundColor Cyan
Write-Host "Destination: $($destSet.Name)  [$($destSet.Id)]" -ForegroundColor Cyan
if ($destSet.Id -eq $manifest.SetId) {
    Write-Host "Restoring into the same set the backup was taken from. Items that still exist" -ForegroundColor Gray
    Write-Host "(matched by name) are skipped, so only missing items are recreated." -ForegroundColor Gray
}

Write-Host ""
Write-Host "What do you want to restore?" -ForegroundColor Yellow
Write-Host "  [1] Application groups and policies"
Write-Host "  [2] General agent configuration"
Write-Host "  [3] Both"
$scopeChoice = Read-Host "Enter choice (1, 2, or 3)"
$restorePolicies    = $scopeChoice -in @('1', '3')
$restoreAgentConfig = $scopeChoice -in @('2', '3')
if (-not $restorePolicies -and -not $restoreAgentConfig) {
    Write-Host "Invalid choice. Please run the script again and select 1, 2 or 3." -ForegroundColor Red
    exit 1
}
if ($restoreAgentConfig -and $null -eq $backupAgentConfig) {
    Write-Host "The backup has no agent configuration - skipping that part." -ForegroundColor Yellow
    $restoreAgentConfig = $false
}

$includeTargeted = $false
$duplicateMode = 'skip'
if ($restorePolicies) {
    Write-Host ""
    Write-Host "Policies that targeted specific computers or computer groups cannot keep those targets" -ForegroundColor Gray
    Write-Host "(agent IDs change when agents re-register). If restored, they are created INACTIVE and" -ForegroundColor Gray
    Write-Host "applied to ALL computers - re-target them in the console BEFORE activating." -ForegroundColor Gray
    $includeTargeted = Read-YesNo -Prompt "Restore them anyway (inactive, targets removed)?" -Default $true

    Write-Host ""
    Write-Host "If a policy with the same name already exists in the destination:" -ForegroundColor Yellow
    Write-Host "  [1] Skip it (recommended - safe to re-run)"
    Write-Host "  [2] Create a copy with ' (restored)' appended to the name"
    $dupChoice = Read-Host "Enter choice (1 or 2)"
    if ($dupChoice -eq '2') { $duplicateMode = 'rename' }

    Write-Host ""
    $delayInput = Read-Host "Seconds to wait between write calls (Enter for default $($script:WriteDelaySeconds), keeps within 20 calls / 2 min)"
    $delayValue = 0
    if (-not [string]::IsNullOrWhiteSpace($delayInput) -and [int]::TryParse($delayInput, [ref]$delayValue) -and $delayValue -ge 0) {
        $script:WriteDelaySeconds = $delayValue
    }
}

$outDir = Join-Path $backupSetDir ("Restore_{0}_{1}" -f (Get-Date -Format 'yyyyMMdd_HHmmss'), (Get-SafeName $destSet.Name))
New-Item -ItemType Directory -Path $outDir -Force | Out-Null

$report = New-Object System.Collections.ArrayList
function Add-ReportRow {
    param([string]$Category, [string]$Name, [string]$SourceId, [string]$Result, [string]$NewId = '', [string]$Detail = '')
    [void]$report.Add([PSCustomObject]@{
        Category = $Category; Name = $Name; SourceId = $SourceId
        Result = $Result; NewId = $NewId; Detail = $Detail
    })
}

#------------------------------------------------------------------------------
# Plan
#------------------------------------------------------------------------------
$groupMap = @{}                 # backup group ID -> destination group ID
$groupsToCreate = New-Object System.Collections.ArrayList
$policiesToCreate = New-Object System.Collections.ArrayList
$destGroupIds = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
$backupGroupIds = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
$backupGroupNameById = @{}
$policyMap = @{}                # backup policy ID -> destination policy ID (for policy-to-policy references)
$backupPolicyIds = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
$backupPolicyNameById = @{}
$secretKeyPattern = '^[a-zA-Z0-9!@#$%]{30}$'

if ($restorePolicies) {
    Write-Host ""
    Write-Banner "PLANNING RESTORE" 'Yellow'
    try {
        $destGroupSummaries = Get-AllAppGroupSummaries -SetId $destSet.Id
        $destPolicySummaries = Get-AllPolicySummaries -SetId $destSet.Id
    }
    catch {
        Write-Host "Error reading the destination set: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
    Write-Host "  Destination currently has $($destPolicySummaries.Count) policies and $($destGroupSummaries.Count) application groups." -ForegroundColor Gray

    $destGroupByName = @{}
    foreach ($g in $destGroupSummaries) {
        $destGroupByName[[string]$g.PolicyName] = [string]$g.PolicyId
        [void]$destGroupIds.Add([string]$g.PolicyId)
    }
    $destNames = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $destPolicyByName = @{}
    foreach ($d in $destPolicySummaries) {
        [void]$destNames.Add([string]$d.PolicyName)
        $destPolicyByName[[string]$d.PolicyName] = [string]$d.PolicyId
    }

    # Application groups: reuse a destination group of the same name, otherwise create it
    foreach ($entry in $backupGroups) {
        $gid = [string]$entry.Summary.PolicyId
        $gName = [string]$entry.Summary.PolicyName
        [void]$backupGroupIds.Add($gid)
        $backupGroupNameById[$gid] = $gName
        if ($destGroupByName.ContainsKey($gName)) {
            $groupMap[$gid] = $destGroupByName[$gName]
            Add-ReportRow -Category 'AppGroup' -Name $gName -SourceId $gid -Result 'Skipped' -NewId $destGroupByName[$gName] -Detail 'Already exists in destination (matched by name)'
            continue
        }
        if ($null -eq $entry.Group) {
            Add-ReportRow -Category 'AppGroup' -Name $gName -SourceId $gid -Result 'Error' -Detail 'Backup has no definition for this group (export failed)'
            continue
        }
        [void]$groupsToCreate.Add([PSCustomObject]@{ SourceId = $gid; Name = $gName; Policy = $entry.Group })
    }

    # Policies
    $ordered = @($backupPolicies | Sort-Object { [int]$_.Summary.Order })
    foreach ($entry in $ordered) {
        $summary = $entry.Summary
        $name = [string]$summary.PolicyName
        $type = [int]$summary.PolicyType
        [void]$backupPolicyIds.Add([string]$summary.PolicyId)
        $backupPolicyNameById[[string]$summary.PolicyId] = $name
        # If a policy of this name already exists, other policies that reference it will point at that one
        if ($destPolicyByName.ContainsKey($name)) { $policyMap[[string]$summary.PolicyId] = $destPolicyByName[$name] }

        if ($script:UnsupportedTypes -contains $type) {
            Add-ReportRow -Category 'Policy' -Name $name -SourceId $summary.PolicyId -Result 'Skipped' -Detail "Default policy type $type cannot be created via the API (it exists in every set) - compare its settings with the backup manually"
            continue
        }
        if ($null -eq $entry.Policy) {
            Add-ReportRow -Category 'Policy' -Name $name -SourceId $summary.PolicyId -Result 'Error' -Detail 'Backup has no definition for this policy (export failed)'
            continue
        }

        $policy = $entry.Policy
        $targetsSpecific = ($summary.IsAppliedToAllComputers -ne $true) -and ((Get-ItemCount $policy.Executors) -gt 0)
        if ($targetsSpecific -and -not $includeTargeted) {
            Add-ReportRow -Category 'Policy' -Name $name -SourceId $summary.PolicyId -Result 'Skipped' -Detail 'Targeted specific computers/groups'
            continue
        }

        $newName = $name
        if ($destNames.Contains($name)) {
            if ($duplicateMode -eq 'skip') {
                Add-ReportRow -Category 'Policy' -Name $name -SourceId $summary.PolicyId -Result 'Skipped' -Detail 'A policy with this name already exists in the destination'
                continue
            }
            $newName = "$name (restored)"
            $n = 2
            while ($destNames.Contains($newName)) { $newName = "$name (restored $n)"; $n++ }
        }

        $body = (ConvertTo-Json -InputObject $policy -Depth 100) | ConvertFrom-Json
        Set-JsonProperty -Object $body -Name 'Id' -Value $script:EmptyGuid
        Set-JsonProperty -Object $body -Name 'Name' -Value $newName
        $note = ''
        if ($targetsSpecific) {
            Set-JsonProperty -Object $body -Name 'Executors' -Value @()
            Set-JsonProperty -Object $body -Name 'IsAppliedToAllComputers' -Value $true
            Set-JsonProperty -Object $body -Name 'IsActive' -Value $false
            $note = 'Created INACTIVE and applied to ALL computers - re-target before activating'
        }

        if ($body.PSObject.Properties.Name -contains 'AccessControl') { Clear-RuleIds -Node $body.AccessControl }

        # Some policy types (e.g. the Privilege Cloud integration) hold a secret key that EPM only
        # returns encrypted. The create API needs the original key, so it must be entered again.
        if ($body.PSObject.Properties.Name -contains 'SecretKey' -and -not ([string]$body.SecretKey -cmatch $secretKeyPattern)) {
            Write-Host ""
            Write-Host "Policy '$name' contains a secret key, which EPM only returns in encrypted form." -ForegroundColor Yellow
            Write-Host 'To restore this policy, enter its original 30-character secret key (letters, digits and !@#$%).' -ForegroundColor Yellow
            $plainKey = $null
            for ($try = 1; $try -le 3 -and -not $plainKey; $try++) {
                $candidate = ConvertTo-PlainText -Secure (Read-Host "Secret key for '$name' (press Enter to skip this policy)" -AsSecureString)
                if ([string]::IsNullOrEmpty($candidate)) { break }
                if ($candidate -cmatch $secretKeyPattern) { $plainKey = $candidate }
                else { Write-Host '  The key must be exactly 30 characters: letters, digits and !@#$%.' -ForegroundColor Yellow }
            }
            $candidate = $null
            if (-not $plainKey) {
                Add-ReportRow -Category 'Policy' -Name $name -SourceId $summary.PolicyId -Result 'Skipped' -Detail 'Secret key is stored encrypted in the backup and was not re-entered - recreate this policy in the console'
                continue
            }
            $body.SecretKey = $plainKey
            $plainKey = $null
        }

        [void]$destNames.Add($newName)
        [void]$policiesToCreate.Add([PSCustomObject]@{
            Name = $newName; SourceId = [string]$summary.PolicyId
            PolicyType = $type; Action = $summary.Action; IsActive = $summary.IsActive
            Body = $body; Note = $note
        })
    }

    # Policies can reference other policies (e.g. a FILE_ORIGIN pattern's softwareDistributorId points at a
    # Software Distributor policy). Create referenced policies first so their new IDs can be substituted.
    $createIds = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($p in $policiesToCreate) { [void]$createIds.Add($p.SourceId) }
    $depsById = @{}
    $referenced = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($p in $policiesToCreate) {
        $refs = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        Add-GuidStrings -Node $p.Body -Collector $refs
        $deps = @($refs | Where-Object { $_ -ne $p.SourceId -and $createIds.Contains($_) })
        $depsById[$p.SourceId] = $deps
        foreach ($d in $deps) { [void]$referenced.Add($d) }
    }
    if ($referenced.Count -gt 0) {
        $placed = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        $remaining = New-Object System.Collections.ArrayList
        [void]$remaining.AddRange(@($policiesToCreate))
        $sorted = New-Object System.Collections.ArrayList
        while ($remaining.Count -gt 0) {
            $next = $null
            foreach ($p in $remaining) {
                if (@($depsById[$p.SourceId] | Where-Object { -not $placed.Contains($_) }).Count -eq 0) { $next = $p; break }
            }
            if ($null -eq $next) { $next = $remaining[0] }   # circular reference - keep original order
            [void]$sorted.Add($next)
            [void]$placed.Add($next.SourceId)
            $remaining.Remove($next)
        }
        $policiesToCreate = $sorted
        $names = @($referenced | ForEach-Object { $backupPolicyNameById[$_] })
        Write-Host "  Referenced by other policies, so created first: $($names -join '; ')" -ForegroundColor Gray
    }
}

#------------------------------------------------------------------------------
# Preview and confirm
#------------------------------------------------------------------------------
Write-Host ""
Write-Banner "PLANNED CHANGES" 'Yellow'
Write-Host "Destination: $($destSet.Name)  [$($destSet.Id)]" -ForegroundColor Cyan
Write-Host ""

if ($restorePolicies) {
    $matchedGroups = @($report | Where-Object { $_.Category -eq 'AppGroup' -and $_.Result -eq 'Skipped' }).Count
    Write-Host "Application groups to create: $($groupsToCreate.Count)   (already present: $matchedGroups)" -ForegroundColor Cyan
    foreach ($g in ($groupsToCreate | Select-Object -First 50)) { Write-Host "  - $($g.Name)" -ForegroundColor Gray }
    if ($groupsToCreate.Count -gt 50) { Write-Host "  ... and $($groupsToCreate.Count - 50) more" -ForegroundColor Gray }
    Write-Host ""

    $skipped = @($report | Where-Object { $_.Category -eq 'Policy' -and $_.Result -ne 'Created' })
    Write-Host "Policies to create: $($policiesToCreate.Count)   (skipped: $($skipped.Count))" -ForegroundColor Cyan
    if ($policiesToCreate.Count -gt 0) {
        Write-Host ("  {0,-45} {1,-6} {2,-7} {3,-7}" -f "POLICY NAME", "TYPE", "ACTION", "ACTIVE") -ForegroundColor White
        Write-Host ("  {0,-45} {1,-6} {2,-7} {3,-7}" -f ("-" * 45), ("-" * 6), ("-" * 7), ("-" * 7)) -ForegroundColor White
        $shown = 0
        foreach ($p in $policiesToCreate) {
            if ($shown -ge 100) { Write-Host "  ... and $($policiesToCreate.Count - 100) more" -ForegroundColor Gray; break }
            $displayName = if ($p.Name.Length -gt 44) { $p.Name.Substring(0, 41) + '...' } else { $p.Name }
            $active = if ($p.Note) { 'No*' } else { [string]$p.IsActive }
            Write-Host ("  {0,-45} {1,-6} {2,-7} {3,-7}" -f $displayName, $p.PolicyType, $p.Action, $active) -ForegroundColor Gray
            $shown++
        }
        if (@($policiesToCreate | Where-Object { $_.Note }).Count -gt 0) {
            Write-Host "  * created INACTIVE and applied to all computers - re-target before activating" -ForegroundColor DarkGray
        }
    }
    if ($skipped.Count -gt 0) {
        Write-Host ""
        Write-Host "Skipped policies:" -ForegroundColor Gray
        foreach ($s in ($skipped | Select-Object -First 50)) { Write-Host "  - $($s.Name): $($s.Detail)" -ForegroundColor DarkGray }
        if ($skipped.Count -gt 50) { Write-Host "  ... see Report.csv for the full list" -ForegroundColor DarkGray }
    }
    $estimate = [Math]::Ceiling((($policiesToCreate.Count + $groupsToCreate.Count) * $script:WriteDelaySeconds) / 60)
    Write-Host ""
    Write-Host "Estimated time: ~$estimate minute(s)" -ForegroundColor Gray
}

if ($restoreAgentConfig) {
    Write-Host ""
    Write-Host "General agent configuration: the destination set's general configuration will be" -ForegroundColor Cyan
    Write-Host "REPLACED with the one in the backup. The current destination configuration is saved first." -ForegroundColor Cyan
}

if ($restorePolicies -and $policiesToCreate.Count -eq 0 -and $groupsToCreate.Count -eq 0 -and -not $restoreAgentConfig) {
    Write-Host ""
    Write-Host "Nothing to restore - everything in the backup already exists in the destination." -ForegroundColor Green
    $report | Export-Csv -Path (Join-Path $outDir 'Report.csv') @CsvArgs
    exit 0
}

Write-Host ""
Write-Banner "WARNING" 'Red'
Write-Host "This will write to EPM set '$($destSet.Name)'. Policies take effect on endpoints" -ForegroundColor Red
Write-Host "in that set once they are pushed to agents." -ForegroundColor Red
Write-Host ""
$confirmation = Read-Host "Do you want to proceed? Type 'yes' to confirm"
if ($confirmation -ne 'yes') {
    Write-Host ""
    Write-Host "Operation cancelled by user. No changes were made." -ForegroundColor Yellow
    exit 0
}

#------------------------------------------------------------------------------
# Agent configuration
#------------------------------------------------------------------------------
if ($restoreAgentConfig) {
    Write-Host ""
    Write-Banner "RESTORING GENERAL AGENT CONFIGURATION"
    try {
        $destDetails = Invoke-EpmApi -Method GET -Path "/Sets/$($destSet.Id)/Policies/AgentConfiguration/$($destSet.Id)"
        $preRestorePath = Join-Path $outDir "DestinationAgentConfiguration_BEFORE_RESTORE_$($destSet.Id).json"
        Save-Json -Object $destDetails -Path $preRestorePath
        Write-Host "  Saved current destination configuration to: $preRestorePath" -ForegroundColor Gray

        # Per CyberArk docs: set the policy ID in the URL and body to the destination set ID, then Update
        $acBody = (ConvertTo-Json -InputObject (Get-PolicyObjectFromDetails -Details $backupAgentConfig) -Depth 100) | ConvertFrom-Json
        Set-JsonProperty -Object $acBody -Name 'Id' -Value $destSet.Id

        [void](Invoke-EpmApi -Method PUT -Path "/Sets/$($destSet.Id)/Policies/AgentConfiguration/$($destSet.Id)" -Body $acBody)
        Write-Host "  [OK] General agent configuration restored" -ForegroundColor Green
        Add-ReportRow -Category 'AgentConfiguration' -Name 'General configuration' -SourceId $manifest.SetId -Result 'Updated' -NewId $destSet.Id -Detail "Previous config: $preRestorePath"
    }
    catch {
        Write-Host "  [ERROR] $($_.Exception.Message)" -ForegroundColor Red
        Add-ReportRow -Category 'AgentConfiguration' -Name 'General configuration' -SourceId $manifest.SetId -Result 'Error' -Detail $_.Exception.Message
    }
}

#------------------------------------------------------------------------------
# Application groups (multiple passes so groups that reference other groups come after them)
#------------------------------------------------------------------------------
if ($restorePolicies -and $groupsToCreate.Count -gt 0) {
    Write-Host ""
    Write-Banner "CREATING APPLICATION GROUPS"
    $pending = New-Object System.Collections.ArrayList
    [void]$pending.AddRange(@($groupsToCreate))
    $progress = $true
    while ($pending.Count -gt 0 -and $progress) {
        $progress = $false
        foreach ($g in @($pending)) {
            $refs = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
            Add-GuidStrings -Node $g.Policy -Collector $refs
            $waitingOn = @($pending | Where-Object { $_.SourceId -ne $g.SourceId -and $refs.Contains($_.SourceId) })
            if ($waitingOn.Count -gt 0) { continue }

            Write-Host "Creating group: $($g.Name)..." -ForegroundColor Cyan
            $body = (ConvertTo-Json -InputObject $g.Policy -Depth 100) | ConvertFrom-Json
            Set-JsonProperty -Object $body -Name 'Id' -Value $script:EmptyGuid
            Update-GuidReferences -Node $body -Map $groupMap
            Clear-ApplicationIds -Body $body -KeepIds $destGroupIds
            try {
                $response = Invoke-EpmApi -Method POST -Path "/Sets/$($destSet.Id)/Policies/ApplicationGroups" -Body $body
                $newId = Get-NewObjectId -Response $response
                if ($newId) {
                    $groupMap[$g.SourceId] = $newId
                    [void]$destGroupIds.Add($newId)
                }
                Write-Host "  [OK] Created $newId" -ForegroundColor Green
                Add-ReportRow -Category 'AppGroup' -Name $g.Name -SourceId $g.SourceId -Result 'Created' -NewId $newId
            }
            catch {
                Write-Host "  [ERROR] $($_.Exception.Message)" -ForegroundColor Red
                Add-ReportRow -Category 'AppGroup' -Name $g.Name -SourceId $g.SourceId -Result 'Error' -Detail $_.Exception.Message
            }
            $pending.Remove($g)
            $progress = $true
        }
    }
    foreach ($g in $pending) {
        Add-ReportRow -Category 'AppGroup' -Name $g.Name -SourceId $g.SourceId -Result 'Error' -Detail 'Circular group reference - not created'
    }
    $groupMap.GetEnumerator() | ForEach-Object { [PSCustomObject]@{ BackupGroupId = $_.Key; DestinationGroupId = $_.Value } } |
        Export-Csv -Path (Join-Path $outDir 'ApplicationGroupMap.csv') @CsvArgs
}

#------------------------------------------------------------------------------
# Policies
#------------------------------------------------------------------------------
if ($restorePolicies -and $policiesToCreate.Count -gt 0) {
    Write-Host ""
    Write-Banner "CREATING POLICIES"
    $current = 0
    foreach ($p in $policiesToCreate) {
        $current++
        Write-Host "[$current/$($policiesToCreate.Count)] Creating: $($p.Name)..." -ForegroundColor Cyan

        # A policy that uses a backed-up group which could not be restored would fail or lose that group
        $refs = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
        Add-GuidStrings -Node $p.Body -Collector $refs
        $missing = @($refs | Where-Object { $backupGroupIds.Contains($_) -and -not $groupMap.ContainsKey($_) } | ForEach-Object { $backupGroupNameById[$_] })
        if ($missing.Count -gt 0) {
            Write-Host "  [SKIPPED] Application group(s) not restored: $($missing -join '; ')" -ForegroundColor Yellow
            Add-ReportRow -Category 'Policy' -Name $p.Name -SourceId $p.SourceId -Result 'Skipped' -Detail "Application group(s) not restored: $($missing -join '; ')"
            continue
        }
        $missingPolicies = @($refs | Where-Object { $_ -ne $p.SourceId -and $backupPolicyIds.Contains($_) -and -not $policyMap.ContainsKey($_) } | ForEach-Object { $backupPolicyNameById[$_] })
        if ($missingPolicies.Count -gt 0) {
            Write-Host "  [SKIPPED] Referenced policy not restored: $($missingPolicies -join '; ')" -ForegroundColor Yellow
            Add-ReportRow -Category 'Policy' -Name $p.Name -SourceId $p.SourceId -Result 'Skipped' -Detail "Referenced policy not restored: $($missingPolicies -join '; ')"
            continue
        }

        Update-GuidReferences -Node $p.Body -Map $groupMap
        Update-GuidReferences -Node $p.Body -Map $policyMap
        Clear-ApplicationIds -Body $p.Body -KeepIds $destGroupIds

        $dialogNote = ''
        try {
            $response = Invoke-CreateWithDialogFallback -Path "/Sets/$($destSet.Id)/Policies/Server" -Body $p.Body -Notes ([ref]$dialogNote)
            $newId = Get-NewObjectId -Response $response
            if ($newId) { $policyMap[$p.SourceId] = $newId }
            Write-Host "  [OK] Created $newId" -ForegroundColor Green
            $detail = (@($p.Note, $dialogNote) | Where-Object { $_ }) -join ' | '
            Add-ReportRow -Category 'Policy' -Name $p.Name -SourceId $p.SourceId -Result 'Created' -NewId $newId -Detail $detail
        }
        catch {
            Write-Host "  [ERROR] $($_.Exception.Message)" -ForegroundColor Red
            Add-ReportRow -Category 'Policy' -Name $p.Name -SourceId $p.SourceId -Result 'Error' -Detail $_.Exception.Message
        }
    }
}

#------------------------------------------------------------------------------
# Summary
#------------------------------------------------------------------------------
$reportPath = Join-Path $outDir 'Report.csv'
$report | Export-Csv -Path $reportPath @CsvArgs

$created       = @($report | Where-Object { $_.Category -eq 'Policy' -and $_.Result -eq 'Created' }).Count
$groupsCreated = @($report | Where-Object { $_.Category -eq 'AppGroup' -and $_.Result -eq 'Created' }).Count
$updated       = @($report | Where-Object { $_.Result -eq 'Updated' }).Count
$skippedCount  = @($report | Where-Object { $_.Result -eq 'Skipped' }).Count
$errors        = @($report | Where-Object { $_.Result -eq 'Error' }).Count

Write-Host ""
Write-Banner "RESTORE COMPLETE"
Write-Host ""
if ($restorePolicies) {
    Write-Host "  Policies created:            $created" -ForegroundColor Green
    Write-Host "  Application groups created:  $groupsCreated" -ForegroundColor Green
}
if ($restoreAgentConfig) { Write-Host "  Agent configuration updated: $updated" -ForegroundColor Green }
Write-Host "  Skipped:                     $skippedCount" -ForegroundColor Gray
if ($errors -gt 0) {
    Write-Host "  Errors:                      $errors" -ForegroundColor Yellow
    foreach ($e in @($report | Where-Object { $_.Result -eq 'Error' } | Select-Object -First 50)) {
        Write-Host "    - [$($e.Category)] $($e.Name)" -ForegroundColor Yellow
    }
}
Write-Host ""
Write-Host "  Report: $reportPath" -ForegroundColor Gray
Write-Host ""
Write-Host "Next steps:" -ForegroundColor Yellow
Write-Host "  1. Review the restored policies and application groups in the EPM console." -ForegroundColor Yellow
Write-Host "  2. Re-target any policy created INACTIVE and applied to all computers, then activate it." -ForegroundColor Yellow
Write-Host "  3. Compare default policies and custom end-user dialogs with the backup and adjust manually." -ForegroundColor Yellow
Write-Host "  4. Point agents at the destination set if it is a new set, then push active policies." -ForegroundColor Yellow

$script:IdentityCredential = $null
$script:AccessToken = $null
[System.GC]::Collect()
if ($errors -gt 0) { exit 2 }
exit 0
