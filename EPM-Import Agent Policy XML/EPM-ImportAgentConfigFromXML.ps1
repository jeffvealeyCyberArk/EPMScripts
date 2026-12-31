#Requires -Version 5.1
# DISCLAIMER:
# This is a sample script provided for educational purposes only.
# Use this script at your own risk. The author assumes no liability for any damages or issues caused by its use.

# This script reads the agent configuration from an EPM agent policy file (vf_policies.xml) and applies
# it to the General agent configuration of an EPM set. It authenticates with OAuth2 via CyberArk Identity (ISPSS).
#
# Compatible with Windows PowerShell 5.1 and PowerShell 7.x (Windows, macOS, Linux).
#
# How it works:
#   1. Parses the "General configuration" policy (action 10) and the exclusion policies from the XML.
#   2. GETs the destination set's current General agent configuration and backs it up.
#   3. Changes ONLY the settings that have a known console equivalent; everything else is left as-is.
#   4. Shows every planned change, asks you to type 'yes', then PUTs the updated configuration.
#   5. Writes ChangeReport.csv listing every setting as Changed / Unchanged / Skipped / NotMapped / NotTransferable.
#
# Offline mode (no API calls) - transform an AgentConfiguration.json saved by EPM-BackupSetConfiguration.ps1:
#   .\EPM-ImportAgentConfigFromXML.ps1 -XmlPath .\vf_policies.xml -OfflineConfigPath .\AgentConfiguration.json
#
# API calls used:
#   GET  /Sets                                               - list sets (for the picker)
#   POST /Sets/{setId}/Policies/AgentConfiguration/Search    - Get agent configurations
#   GET  /Sets/{setId}/Policies/AgentConfiguration/{id}      - Get agent configuration details
#   PUT  /Sets/{setId}/Policies/AgentConfiguration/{id}      - Update agent configuration
#
# What it does NOT import:
#   - Secrets. The XML only holds them encrypted for the agent (Entra ID client secret, challenge-response
#     passphrase, video share password, support-file password). Re-enter them in the console.
#   - Agent-internal tuning values that have no setting in the console (listed as NotMapped in the report).

[CmdletBinding()]
param(
    [string]$XmlPath,
    [string]$OfflineConfigPath,
    [string]$OutputFolder,
    [ValidateSet('Merge', 'Replace')][string]$ExclusionMode
)

#==============================================================================
# GLOBAL SETTINGS
#==============================================================================

$ErrorActionPreference = 'Stop'

if ($PSVersionTable.PSVersion.Major -lt 6) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
}

$script:ReadDelaySeconds   = 1
$script:WriteDelaySeconds  = 6
$script:MaxRetries         = 4
$script:LastCallTime       = [datetime]::MinValue
$script:AccessToken        = $null
$script:TokenExpiry        = [datetime]::MinValue
$script:ApiBase            = $null

$CsvArgs = @{ Encoding = 'UTF8' }
if ($PSVersionTable.PSVersion.Major -lt 6) { $CsvArgs.NoTypeInformation = $true }

#==============================================================================
# HELPER FUNCTIONS (shared with EPM-CopySetConfiguration.ps1)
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

function Get-AllAgentConfigSummaries {
    param([string]$SetId)
    $page = Invoke-EpmApi -Method POST -Path "/Sets/$SetId/Policies/AgentConfiguration/Search?limit=1000&offset=0" -Body @{}
    if ($null -eq $page.Policies) { return , @() }
    return , @($page.Policies)
}

function Get-PolicyObjectFromDetails {
    param($Details)
    if ($null -ne $Details -and $Details.PSObject.Properties.Name -contains 'Policy' -and $null -ne $Details.Policy) {
        return $Details.Policy
    }
    return $Details
}

function Select-EpmSet {
    param([string]$Label, $Sets)
    Write-Host ""
    Write-Host "Select the $Label set:" -ForegroundColor Yellow
    if (@($Sets).Count -gt 0) {
        $i = 1
        foreach ($s in $Sets) {
            Write-Host ("  [{0,2}] {1,-40} {2}" -f $i, $s.Name, $s.Id)
            $i++
        }
        Write-Host "  Or paste a Set ID directly."
    }
    while ($true) {
        $answer = (Read-Host "$Label set (number or Set ID)").Trim()
        if ([string]::IsNullOrWhiteSpace($answer)) { continue }
        $num = 0
        if (@($Sets).Count -gt 0 -and [int]::TryParse($answer, [ref]$num) -and $num -ge 1 -and $num -le @($Sets).Count) {
            $chosen = @($Sets)[$num - 1]
            return [PSCustomObject]@{ Id = $chosen.Id; Name = $chosen.Name }
        }
        $match = @($Sets) | Where-Object { $_.Id -eq $answer } | Select-Object -First 1
        $name = if ($match) { $match.Name } else { '(name unknown)' }
        return [PSCustomObject]@{ Id = $answer; Name = $name }
    }
}

#==============================================================================
# XML READING AND VALUE CONVERSION
#==============================================================================

$script:Changes = New-Object System.Collections.ArrayList
$script:ConsumedXml = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

function Add-Change {
    param([string]$Setting, [string]$Result, $Current = $null, $New = $null, [string]$Source = '', [string]$Note = '')
    [void]$script:Changes.Add([PSCustomObject]@{
        Setting = $Setting
        Result  = $Result
        Current = if ($null -eq $Current) { '' } else { ConvertTo-Json -InputObject $Current -Depth 20 -Compress }
        New     = if ($null -eq $New) { '' } else { ConvertTo-Json -InputObject $New -Depth 20 -Compress }
        Source  = $Source
        Note    = $Note
    })
}

function Get-XmlText {
    # Returns the inner text of a node under the General configuration policy, or $null if missing
    param([string]$XPath)
    [void]$script:ConsumedXml.Add($XPath)
    $node = $script:GeneralXml.SelectSingleNode($XPath)
    if ($null -eq $node) { return $null }
    return $node.InnerText.Trim()
}

function ConvertFrom-XmlBool {
    param([string]$Text)
    switch -Regex ($Text) {
        '^(?i)(true|1)$'  { return $true }
        '^(?i)(false|0)$' { return $false }
    }
    throw "not a boolean: '$Text'"
}

function ConvertFrom-XmlList {
    # '"a","b", "c"' -> @('a','b','c');  'a, b' -> @('a','b');  '' -> @()
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return , @() }
    $quoted = [regex]::Matches($Text, '"([^"]*)"')
    if ($quoted.Count -gt 0) { return , @($quoted | ForEach-Object { $_.Groups[1].Value }) }
    return , @($Text -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Convert-XmlValue {
    param([string]$Text, [string]$Type, $Map)
    switch ($Type) {
        'bool'   { return (ConvertFrom-XmlBool $Text) }
        'int'    { return [int][double]$Text }
        'string' { return $Text }
        'list'   { return , (ConvertFrom-XmlList $Text) }
        'map'    {
            if (-not $Map.ContainsKey($Text)) { throw "no console equivalent for value '$Text'" }
            return $Map[$Text]
        }
        'secToMin' { return [int]([double]$Text / 60) }
        'csv'    { return ((($Text -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join ', ') }
    }
    throw "unknown converter $Type"
}

#==============================================================================
# SETTING MAP  (console JSON path  <-  agent XML path)
#
#   Json : <Section>.<Setting>            -> Policy.<Section>.<Setting>.Value
#          <Section>.<Setting>:<a>.<b>    -> Policy.<Section>.<Setting>.Value.<a>.<b>
#   Xml  : XPath relative to the XML "General configuration" <Policy> element
#   Note : 'inferred' = mapping deduced from naming/defaults, verify after import
#==============================================================================

$C = 'Configuration'
$SettingMap = @(
    # --- Agent behavior
    @{ Json = 'AgentBehavior.AllowOtherAuthenticationPlugins';         Xml = "$C/Policies/MacAllowOtherAuthenticationPlugins"; Type = 'bool' }
    @{ Json = 'AgentBehavior.AllowRootDelegationForRootPrograms';      Xml = "$C/Policies/MacOSAllowRootDelegationForRootPrograms"; Type = 'bool' }
    @{ Json = 'AgentBehavior.AllowedPreloaders';                       Xml = "$C/EndUserNotifications/AllowedPreloaders"; Type = 'list' }
    @{ Json = 'AgentBehavior.BootStartDriver';                         Xml = "$C/Common/BootStartDriver"; Type = 'bool' }
    @{ Json = 'AgentBehavior.DiscoverSourceUrl';                       Xml = "$C/Policies/DiscoverSourceURL"; Type = 'bool' }
    @{ Json = 'AgentBehavior.EnableSudoListing';                       Xml = "$C/Policies/EnableSudoListing"; Type = 'bool' }
    @{ Json = 'AgentBehavior.IsNetworkSharesFullSupport';              Xml = "$C/Common/NetworkShareSupport"; Type = 'map'; Map = @{ 'Full' = 1 }; Note = 'inferred' }
    @{ Json = 'AgentBehavior.MonitorSipFiles';                         Xml = "$C/Policies/MonitorSipFiles"; Type = 'bool' }
    @{ Json = 'AgentBehavior.MonitorSystemProcesses';                  Xml = "$C/Policies/MonitorSystemProcess"; Type = 'bool' }
    @{ Json = 'AgentBehavior.ProhibitSudoersFileModification';         Xml = "$C/Policies/MacOSProhibitSudoersFileModification"; Type = 'bool' }
    @{ Json = 'AgentBehavior.StoreFileInfoInExtendedAttributes';       Xml = "$C/Policies/UseExtAttrs"; Type = 'bool' }
    @{ Json = 'AgentBehavior.SudoGraceValidationPeriod';               Xml = "$C/EndUserNotifications/SudoGraceValidationPeriod"; Type = 'int' }
    @{ Json = 'AgentBehavior.SudoNoPassword';                          Xml = "$C/EndUserNotifications/SudoNoPassword"; Type = 'bool' }
    @{ Json = 'AgentBehavior.SudoSecurePath:MacPaths';                 Xml = "$C/Policies/SudoersSecurePaths"; Type = 'list' }
    @{ Json = 'AgentBehavior.SudoSecurePath:LinuxPaths';               Xml = "$C/Policies/SudoersSecurePathsLinux"; Type = 'list' }
    @{ Json = 'AgentBehavior.SudoersAllowsUserSpecificationOverriding'; Xml = "$C/Policies/SudoersAllowsUserSpecificationOverriding"; Type = 'bool' }
    @{ Json = 'AgentBehavior.TraceNewFiles';                           Xml = "$C/Common/NewFilesInTrace"; Type = 'bool' }
    @{ Json = 'AgentBehavior.VerifyDigitalSignatureOnScripts';         Xml = "$C/Policies/ScriptsDigitalSignature"; Type = 'bool' }

    # --- Data collection
    @{ Json = 'DataCollection.CollectChildCommandEvent';               Xml = "$C/DataCollection/LinuxSendChildProcEvents"; Type = 'bool' }
    @{ Json = 'DataCollection.CollectEventsInEventLog';                Xml = "$C/DataCollection/WriteEventLog"; Type = 'bool' }
    @{ Json = 'DataCollection.CollectEventsInWmi';                     Xml = "$C/DataCollection/WriteWMI"; Type = 'bool' }
    @{ Json = 'DataCollection.CollectEventsTriggeredByServiceAccounts'; Xml = "$C/DataCollection/SystemUserEvents"; Type = 'bool' }
    @{ Json = 'DataCollection.CollectProtectedAccounts:IsActive';      Xml = "$C/PASProtection/CollectProtectedAccounts"; Type = 'bool' }
    @{ Json = 'DataCollection.CollectProtectedAccounts:ProtectedAccountsIntervalHours'; Xml = "$C/PASProtection/ProtectedAccountsInterval"; Type = 'int'; OnlyIf = "$C/PASProtection/CollectProtectedAccounts" }
    @{ Json = 'DataCollection.CollectTemporaryFiles';                  Xml = "$C/DataCollection/ToReportTempFiles"; Type = 'bool' }
    @{ Json = 'DataCollection.ReportUserGroupsInEvents';               Xml = "$C/DataCollection/SendUserGroups"; Type = 'bool' }

    # --- End-user UI
    @{ Json = 'EndpointUi.HideAgentFromInstalledPrograms';             Xml = "$C/EndUserNotifications/HideARPEntry"; Type = 'bool' }
    @{ Json = 'EndpointUi.HideWindowsRunAsMenuItems';                  Xml = "$C/EndUserNotifications/HideRunAsVerb"; Type = 'bool' }
    @{ Json = 'EndpointUi.ShellElevateMenuText';                       Xml = "Messages/Message[@id='VF_SHELL_ELEVATE_MENU_TEXT']"; Type = 'string' }
    @{ Json = 'EndpointUi.ShowControlPanelOnDesktop:IsActive';         Xml = "$C/Policies/ShellToolsFolder/ShowDesktopIcon"; Type = 'bool' }
    @{ Json = 'EndpointUi.ShowControlPanelOnDesktop:ControlPanelName'; Xml = "Messages/Message[@id='VF_SF_FOLDER_NAME']"; Type = 'string' }
    @{ Json = 'EndpointUi.ShowIconInTaskMenuBar:IsActive';             Xml = "$C/EndUserNotifications/ShowTrayIcon"; Type = 'bool' }
    @{ Json = 'EndpointUi.ShowIconInTaskMenuBar:ShowNotificationBalloons'; Xml = "$C/EndUserNotifications/ShowBalloonTips"; Type = 'bool' }
    @{ Json = 'EndpointUi.ShowIconInTaskMenuBar:HideGetSupportInfoOption'; Xml = "$C/EndUserNotifications/HideGetSupportInfo"; Type = 'bool' }
    @{ Json = 'EndpointUi.ShowIconInTaskMenuBar:ShowBalloonOnPolicyUpdate'; Xml = "$C/EndUserNotifications/ShowBalloonOnPolicyUpdate"; Type = 'bool' }
    @{ Json = 'EndpointUi.ShowTabInFileProperties';                    Xml = "$C/EndUserNotifications/ShowFilePropPage"; Type = 'bool' }

    # --- Extended protection
    @{ Json = 'ExtendedProtection.LKM:IsActive';                       Xml = "$C/Common/LKM"; Type = 'bool'; Note = 'inferred' }
    @{ Json = 'ExtendedProtection.TOTPHashAlgorithm';                  Xml = "$C/ESIConfigs/TOTPAlgorithm"; Type = 'map'; Map = @{ 'SHA1' = 0; 'SHA256' = 1; 'SHA512' = 2 }; Note = 'inferred' }

    # --- Identity provider cache
    @{ Json = 'IdentityProvidersCache.RefreshOnLogin';                 Xml = "$C/IdentityProvidersCache/RefreshOnLogin"; Type = 'bool' }
    @{ Json = 'IdentityProvidersCache.RefreshOnReceivingPolices';      Xml = "$C/IdentityProvidersCache/RefreshOnReceivingPolices"; Type = 'bool' }
    @{ Json = 'IdentityProvidersCache.RefreshOnRestart';               Xml = "$C/IdentityProvidersCache/RefreshOnRestart"; Type = 'bool' }
    @{ Json = 'IdentityProvidersCache.PeriodicRefreshInterval';        Xml = "$C/IdentityProvidersCache/PeriodicRefreshInterval"; Type = 'int' }
    @{ Json = 'IdentityProvidersCache.AdRefreshOnLogin';               Xml = "$C/IdentityProvidersCache/AdRefreshOnLogin"; Type = 'bool' }
    @{ Json = 'IdentityProvidersCache.AdRefreshOnReceivingPolices';    Xml = "$C/IdentityProvidersCache/AdRefreshOnReceivingPolices"; Type = 'bool' }
    @{ Json = 'IdentityProvidersCache.AdRefreshOnRestart';             Xml = "$C/IdentityProvidersCache/AdRefreshOnRestart"; Type = 'bool' }
    @{ Json = 'IdentityProvidersCache.AdPeriodicRefreshInterval';      Xml = "$C/IdentityProvidersCache/AdPeriodicRefreshInterval"; Type = 'int' }

    # --- Linux identity provider settings
    @{ Json = 'IdpConf.MinUid';                                        Xml = "$C/Common/IdpConf/MinUid"; Type = 'int' }
    @{ Json = 'IdpConf.MinGid';                                        Xml = "$C/Common/IdpConf/MinGid"; Type = 'int' }
    @{ Json = 'IdpConf.CacheRefreshIntervalHours';                     Xml = "$C/Common/IdpConf/CacheRefreshIntervalHours"; Type = 'int' }
    @{ Json = 'IdpConf.UseLongName';                                   Xml = "$C/Common/IdpConf/UseLongName"; Type = 'bool' }
    @{ Json = 'IdpConf.DefaultHomeDir';                                Xml = "$C/Common/IdpConf/DefaultHomeDirectory"; Type = 'string' }
    @{ Json = 'IdpConf.DefaultLoginShell';                             Xml = "$C/Common/IdpConf/DefaultLoginShell"; Type = 'string' }
    @{ Json = 'IdpConf.EnablePrivateGroups';                           Xml = "$C/Common/IdpConf/PrivateGroupsEnabled"; Type = 'bool' }

    # --- Offline policy authorization (challenge / response)
    @{ Json = 'OfflinePolicyAuthorizationGenerator.PolicyAuthorizationGenerator:IsActive'; Xml = "$C/ChallengeResponse/EnableChallengeResponse"; Type = 'bool' }
    @{ Json = 'OfflinePolicyAuthorizationGenerator.PolicyAuthorizationGenerator:NumberOfAttempts'; Xml = "$C/ChallengeResponse/NumberOfAttempts"; Type = 'int' }
    @{ Json = 'OfflinePolicyAuthorizationGenerator.PolicyAuthorizationGenerator:ShellRunAuthorizationMenuText'; Xml = "Messages/Message[@id='VF_SHELL_CHALLENGERESPONSE_MENU_TEXT']"; Type = 'string' }
    @{ Json = 'OfflinePolicyAuthorizationGenerator.RunWithAuthorizationToken:IsActive'; Xml = "$C/ChallengeResponse/EnableRunWithAuthorizationToken"; Type = 'bool' }
    @{ Json = 'OfflinePolicyAuthorizationGenerator.RunWithAuthorizationToken:ShellRunAuthorizationTokenMenuText'; Xml = "$C/ChallengeResponse/RunWithAuthorizationToken"; Type = 'string' }

    # --- Policies
    @{ Json = 'Policies.AllowedInterpreters';                          Xml = "$C/Policies/AllowedInterpreters"; Type = 'list' }
    @{ Json = 'Policies.ElevateSccmForUserInstallations';              Xml = "$C/Policies/HookCcmExec"; Type = 'bool'; Note = 'inferred' }
    @{ Json = 'Policies.EnablePolicySuspension:IsActive';              Xml = "$C/SuspendPolicies/EnableSuspendPolicies"; Type = 'bool' }
    @{ Json = 'Policies.HeartbeatTimeout';                             Xml = "$C/Policies/HeartBeatTimeout"; Type = 'int' }
    @{ Json = 'Policies.LinuxDefaultEnvVariables:DefaultKeepList';     Xml = "$C/Policies/LinuxDefaultEnvVariables/DefaultKeepList"; Type = 'csv' }
    @{ Json = 'Policies.LinuxDefaultEnvVariables:DefaultDeleteList';   Xml = "$C/Policies/LinuxDefaultEnvVariables/DefaultDeleteList"; Type = 'csv' }
    @{ Json = 'Policies.PoliciesTargetMatchingMethod';                 Xml = "$C/Policies/PoliciesTargetMatchingMethod"; Type = 'map'; Map = @{ 'ID' = 0 }; Note = 'inferred' }
    @{ Json = 'Policies.PolicyUpdateInterval:Rate';                    Xml = "$C/Policies/PolicyUpdate/Rate"; Type = 'int' }
    @{ Json = 'Policies.PolicyUpdateInterval:UpdateTime';              Xml = "$C/Policies/PolicyUpdate/Time"; Type = 'int' }
    @{ Json = 'Policies.PolicyUpdateInterval:Delay';                   Xml = "$C/Policies/PolicyUpdate/RandomDelay"; Type = 'secToMin'; Note = 'inferred: agent seconds -> console minutes' }
    @{ Json = 'Policies.PolicyUsageInAgentTrace';                      Xml = "$C/Common/PolicyUsageInTrace"; Type = 'int' }
    @{ Json = 'Policies.ProtectAdministrativeUserGroups';              Xml = "$C/Common/ProtectUserGroups"; Type = 'int' }
    @{ Json = 'Policies.RefreshWindowsDesktopPolicyUpdate';            Xml = "$C/EndUserNotifications/RefreshDesktopOnPolicyUpdate"; Type = 'bool' }
    @{ Json = 'Policies.RestrictCmdSpecialCharacters';                 Xml = "$C/Policies/RestBatchCmdLineSym"; Type = 'bool' }
    @{ Json = 'Policies.ScriptTimeout';                                Xml = "$C/Policies/ScriptTimeout"; Type = 'int' }

    # --- Step-up authentication
    @{ Json = 'StepUpAuthentication.ReAuthGracePeriod';                Xml = "$C/EndUserNotifications/StepupGraceValidationPeriod"; Type = 'int' }
    @{ Json = 'StepUpAuthentication.CustomIdentityProvider:IsActive';  Xml = "$C/WebAuthentication/Active"; Type = 'bool' }
    @{ Json = 'StepUpAuthentication.CustomIdentityProvider:IdentityProviderName'; Xml = "$C/WebAuthentication/Name"; Type = 'string'; OnlyIf = "$C/WebAuthentication/Active" }
    @{ Json = 'StepUpAuthentication.CustomIdentityProvider:OpenIdConfigurationURL'; Xml = "$C/WebAuthentication/OpenIDConfigurationURL"; Type = 'string'; OnlyIf = "$C/WebAuthentication/Active" }
    @{ Json = 'StepUpAuthentication.CustomIdentityProvider:ClientId';  Xml = "$C/WebAuthentication/ClientID"; Type = 'string'; OnlyIf = "$C/WebAuthentication/Active" }
    @{ Json = 'StepUpAuthentication.CustomIdentityProvider:RedirectURI'; Xml = "$C/WebAuthentication/RedirectURI"; Type = 'string'; OnlyIf = "$C/WebAuthentication/Active" }
    @{ Json = 'StepUpAuthentication.CustomIdentityProvider:UserDomain'; Xml = "$C/WebAuthentication/UserDomain"; Type = 'string'; OnlyIf = "$C/WebAuthentication/Active" }
    @{ Json = 'StepUpAuthentication.CustomIdentityProvider:AcrValues'; Xml = "$C/WebAuthentication/AcrValues"; Type = 'string'; OnlyIf = "$C/WebAuthentication/Active" }
    @{ Json = 'StepUpAuthentication.CyberArkIdentity:TenantId';        Xml = "$C/IdaptiveIntegration/IdaptiveTenantId"; Type = 'string'; SkipEmpty = $true }

    # --- Cloud environments (Entra ID)
    @{ Json = 'CloudEnvironments.EnableAzureActiveDirectory:IsActive'; Xml = "$C/AzureActiveDirectory/EnableAzureAD"; Type = 'bool' }
    @{ Json = 'CloudEnvironments.EnableAzureActiveDirectory:TenantId'; Xml = "$C/AzureActiveDirectory/TenantID"; Type = 'string'; OnlyIf = "$C/AzureActiveDirectory/EnableAzureAD" }
    @{ Json = 'CloudEnvironments.EnableAzureActiveDirectory:ClientId'; Xml = "$C/AzureActiveDirectory/ClientID"; Type = 'string'; OnlyIf = "$C/AzureActiveDirectory/EnableAzureAD" }
    @{ Json = 'CloudEnvironments.EnableAzureActiveDirectory:AzureType'; Xml = "$C/AzureActiveDirectory/AzureType"; Type = 'map'; Map = @{ 'COMMERCIAL' = 1 }; OnlyIf = "$C/AzureActiveDirectory/EnableAzureAD"; Note = 'inferred' }

    # --- Video recording
    @{ Json = 'VideoRecording.AllowRun';                               Xml = "$C/Policies/PolicyRecording/AllowProgramRunIfNoRecording"; Type = 'bool' }
    @{ Json = 'VideoRecording.MaxMovieLengthMinutes';                  Xml = "$C/Policies/PolicyRecording/MaximumMovieLengthInMinutes"; Type = 'int' }
    @{ Json = 'VideoRecording.VideoAuditRetentionDays';                Xml = "$C/Policies/PolicyRecording/KeepMoviesTimeoutInDays"; Type = 'int' }
    @{ Json = 'VideoRecording.MovieLocation:MovieLocationType';        Xml = "$C/Policies/PolicyRecording/LocationType"; Type = 'int' }
    @{ Json = 'VideoRecording.MovieLocation:EndUserComputerLocation.MinFreeDiskSpace'; Xml = "$C/Policies/PolicyRecording/MinFreeDiskSpaceInMb"; Type = 'int' }
    @{ Json = 'VideoRecording.MovieLocation:EndUserComputerLocation.MaxUsedDiskSpace'; Xml = "$C/Policies/PolicyRecording/MaxUsedDiskSpaceInMb"; Type = 'int' }
    @{ Json = 'VideoRecording.MovieLocation:NetworkShareLocation.BandwidthMB'; Xml = "$C/Policies/PolicyRecording/BandwidthMB"; Type = 'int' }
    @{ Json = 'VideoRecording.MovieLocation:NetworkShareLocation.MovieUploadFolder'; Xml = "$C/Policies/PolicyRecording/MovieUploadFolder"; Type = 'string' }
    @{ Json = 'VideoRecording.MovieLocation:NetworkShareLocation.Username'; Xml = "$C/Policies/PolicyRecording/Username"; Type = 'string' }
)

# XML values that are encrypted for the agent and cannot be carried over
$SecretMap = @(
    @{ Xml = "$C/AzureActiveDirectory/CSE";        Setting = 'CloudEnvironments.EnableAzureActiveDirectory:ClientSecret' }
    @{ Xml = "$C/ChallengeResponse/DPCE";          Setting = 'OfflinePolicyAuthorizationGenerator.EncryptionPhrase' }
    @{ Xml = "$C/ChallengeResponse/SCEPE";         Setting = 'OfflinePolicyAuthorizationGenerator (support-info encryption)' }
    @{ Xml = "$C/Policies/PolicyRecording/PE";     Setting = 'VideoRecording.MovieLocation:NetworkShareLocation.Password' }
    @{ Xml = "$C/Common/PPE";                      Setting = 'ExtendedProtection.SupportInfoFilePassword' }
)

#==============================================================================
# APPLY FUNCTIONS
#==============================================================================

function Get-SettingNode {
    # Returns @{ Holder; Name } so the caller can read/write Holder.$Name; $null if the path does not exist
    param($Policy, [string]$JsonPath)
    $outer, $inner = $JsonPath -split ':', 2
    $section, $setting = $outer -split '\.', 2
    if ($Policy.PSObject.Properties.Name -notcontains $section) { return $null }
    $sec = $Policy.$section
    if ($null -eq $sec -or $sec.PSObject.Properties.Name -notcontains $setting) { return $null }
    $wrapper = $sec.$setting
    if ($null -eq $wrapper -or $wrapper.PSObject.Properties.Name -notcontains 'Value') { return $null }
    if (-not $inner) { return @{ Holder = $wrapper; Name = 'Value' } }

    $node = $wrapper.Value
    $parts = $inner -split '\.'
    for ($i = 0; $i -lt $parts.Count - 1; $i++) {
        if ($null -eq $node -or $node.PSObject.Properties.Name -notcontains $parts[$i]) { return $null }
        $node = $node.($parts[$i])
    }
    if ($null -eq $node -or $node.PSObject.Properties.Name -notcontains $parts[-1]) { return $null }
    return @{ Holder = $node; Name = $parts[-1] }
}

function Set-MappedSetting {
    param($Policy, [hashtable]$Entry)
    $xmlText = Get-XmlText $Entry.Xml
    if ($null -eq $xmlText) { Add-Change $Entry.Json 'Skipped' -Source $Entry.Xml -Note 'not present in the XML'; return }
    if ($Entry.SkipEmpty -and $xmlText -eq '') { Add-Change $Entry.Json 'Skipped' -Source $Entry.Xml -Note 'empty in the XML - destination value kept'; return }
    if ($Entry.OnlyIf) {
        $gate = Get-XmlText $Entry.OnlyIf
        if ($null -eq $gate -or -not (ConvertFrom-XmlBool $gate)) {
            Add-Change $Entry.Json 'Skipped' -Source $Entry.Xml -Note 'feature is disabled in the XML - destination value kept'
            return
        }
    }

    $target = Get-SettingNode -Policy $Policy -JsonPath $Entry.Json
    if ($null -eq $target) { Add-Change $Entry.Json 'Skipped' -Source $Entry.Xml -Note 'setting not found in destination configuration'; return }

    try { $newValue = Convert-XmlValue -Text $xmlText -Type $Entry.Type -Map $Entry.Map }
    catch { Add-Change $Entry.Json 'Skipped' -Source $Entry.Xml -Note "$($_.Exception.Message) - set it manually"; return }

    $current = $target.Holder.($target.Name)
    $note = if ($Entry.Note) { $Entry.Note } else { '' }
    if ((ConvertTo-Json -InputObject $current -Depth 20 -Compress) -eq (ConvertTo-Json -InputObject $newValue -Depth 20 -Compress)) {
        Add-Change $Entry.Json 'Unchanged' -Current $current -New $newValue -Source $Entry.Xml -Note $note
        return
    }
    $target.Holder.($target.Name) = $newValue
    Add-Change $Entry.Json 'Changed' -Current $current -New $newValue -Source $Entry.Xml -Note $note
}

function Set-FileTypesToScan {
    # DataCollection/FileExts ('EXE:MSI:MSP:MSU') + MacFullMeshScan -> FileTypesToScanForApplicationCatalog
    param($Policy)
    $setting = 'DataCollection.FileTypesToScanForApplicationCatalog'
    $exts = Get-XmlText "$C/DataCollection/FileExts"
    $macExts = Get-XmlText "$C/DataCollection/MacFullMeshScan/Extensions"
    $macBinary = Get-XmlText "$C/DataCollection/MacFullMeshScan/BinaryScanning"
    $includeDlls = Get-XmlText "$C/DataCollection/IncludeDlls"
    $target = Get-SettingNode -Policy $Policy -JsonPath $setting
    if ($null -eq $target -or $null -eq $exts) { Add-Change $setting 'Skipped' -Note 'not present in XML or destination'; return }

    $exeMap  = @{ 'EXE' = 0 }
    $instMap = @{ 'MSI' = 0; 'MSP' = 1; 'MSU' = 2 }
    $macMap  = @{ 'DMG' = 0; 'PKG' = 1; 'MPKG' = 2 }
    $exe = @(); $inst = @(); $unknown = @()
    foreach ($e in ($exts -split '[:;,]' | Where-Object { $_ })) {
        $e = $e.Trim().ToUpper()
        if ($exeMap.ContainsKey($e)) { $exe += $exeMap[$e] }
        elseif ($instMap.ContainsKey($e)) { $inst += $instMap[$e] }
        else { $unknown += $e }
    }
    $mac = @()
    foreach ($e in ($macExts -split '[:;,]' | Where-Object { $_ })) {
        $e = $e.Trim().ToUpper()
        if ($macMap.ContainsKey($e)) { $mac += $macMap[$e] } else { $unknown += "mac:$e" }
    }
    if ($unknown.Count -gt 0) {
        Add-Change $setting 'Skipped' -Source "$C/DataCollection/FileExts" -Note "no console equivalent known for: $($unknown -join ', ') - set file types manually"
        return
    }

    $current = $target.Holder.Value
    $new = ($current | ConvertTo-Json -Depth 10 | ConvertFrom-Json)
    $new.ExecutableExtensions = @($exe | Sort-Object)
    $new.InstallationPackageExtensions = @($inst | Sort-Object)
    $new.MacInstallationExtensions = @($mac | Sort-Object)
    if ($null -ne $macBinary) { $new.MacAllExecutableFiles = (ConvertFrom-XmlBool $macBinary) }
    $note = 'inferred extension codes (EXE=0; MSI=0,MSP=1,MSU=2; DMG=0,PKG=1,MPKG=2)'
    if ($includeDlls -and (ConvertFrom-XmlBool $includeDlls)) { $note += '; XML includes DLLs - set DLL file types manually' }

    if ((ConvertTo-Json $current -Depth 10 -Compress) -eq (ConvertTo-Json $new -Depth 10 -Compress)) {
        Add-Change $setting 'Unchanged' -Current $current -New $new -Source "$C/DataCollection/FileExts" -Note $note
        return
    }
    $target.Holder.Value = $new
    Add-Change $setting 'Changed' -Current $current -New $new -Source "$C/DataCollection/FileExts" -Note $note
}

#------------------------------------------------------------------------------
# Exclusion lists (separate XML policies -> application lists inside the configuration)
#------------------------------------------------------------------------------

function New-EmptyPatterns {
    param([switch]$Mac)
    $p = [ordered]@{
        LOCATION_TYPE   = [ordered]@{ '@type' = 'LocationType'; isEmpty = $true; locationType = '' }
        PUBLISHER       = [ordered]@{ '@type' = 'Publisher'; caseSensitive = $false; compareAs = 3; content = ''; isEmpty = $true; separator = ';'; signatureLevel = 1 }
    }
    if ($Mac) { $p.BUNDLE_ID = [ordered]@{ '@type' = 'Text'; caseSensitive = $false; compareAs = 3; content = ''; isEmpty = $true } }
    $p.ARGUMENTS       = [ordered]@{ '@type' = 'Text'; caseSensitive = $false; compareAs = 0; content = ''; isEmpty = $true }
    $p.FILE_NAME       = [ordered]@{ '@type' = 'FileName'; caseSensitive = $false; compareAs = 3; content = ''; fileSize = 0; hash = ''; hashAlgorithm = ''; hashSHA256 = ''; isEmpty = $true }
    $p.LOCATION        = [ordered]@{ '@type' = 'Location'; caseSensitive = $false; content = ''; isEmpty = $true; withSubfolders = $true }
    $p.USER_GROUP_LIST = [ordered]@{ '@type' = 'AdAccounts'; accounts = @(); isEmpty = $true }
    if ($Mac) { $p.TEAM_ID = [ordered]@{ '@type' = 'Text'; caseSensitive = $false; compareAs = 0; content = ''; isEmpty = $true } }
    return $p
}

function ConvertTo-ExclusionApp {
    param($XmlTarget, [switch]$Mac)
    $compare = @{ 'exact' = 0; 'prefix' = 1; 'contains' = 2; 'wildcard' = 3; 'regex' = 4 }
    $p = New-EmptyPatterns -Mac:$Mac
    $labels = @()
    foreach ($c in $XmlTarget.ChildNodes) {
        if ($c.NodeType -ne 'Element') { continue }
        $text = $c.InnerText.Trim()
        switch ($c.LocalName) {
            'Location' {
                $p.LOCATION.content = $text; $p.LOCATION.isEmpty = $false
                if ($c.GetAttribute('subfolders') -eq 'False') { $p.LOCATION.withSubfolders = $false }
                $labels += "Location: '$text'"
            }
            'FileName' {
                $p.FILE_NAME.content = $text; $p.FILE_NAME.isEmpty = $false
                if ($c.GetAttribute('compareAs')) { $p.FILE_NAME.compareAs = $compare[$c.GetAttribute('compareAs')] }
                $labels += "File name: '$text'"
            }
            'Publisher' {
                $p.PUBLISHER.content = $text; $p.PUBLISHER.isEmpty = $false; $p.PUBLISHER.signatureLevel = 2
                $p.PUBLISHER.caseSensitive = ($c.GetAttribute('caseSensitive') -eq 'True')
                $p.PUBLISHER.compareAs = if ($c.GetAttribute('compareAs')) { $compare[$c.GetAttribute('compareAs')] } else { 1 }
                $labels += "Publisher: '$text'"
            }
            default { throw "unsupported exclusion element <$($c.LocalName)>" }
        }
    }
    $display = if ($labels.Count -gt 1) { "$($labels[0]), ... (other parameters)" } else { $labels[0] }
    $app = [ordered]@{ applicationType = $(if ($Mac) { 27 } else { 16 }) }
    if ($Mac) { $app.IgnoreFileOperations = $true; $app.IgnoreProcessLaunches = $true } else { $app.childProcess = $false }
    $app.description = ''
    $app.displayName = $display
    $app.id = [guid]::NewGuid().ToString()
    $app.patterns = $p
    $app.protectInstalledFiles = $false
    $app.restrictOpenSaveFileDialog = $false
    return ([PSCustomObject]$app | ConvertTo-Json -Depth 10 | ConvertFrom-Json)
}

function Get-ExclusionKey {
    param($App)
    $parts = foreach ($k in 'LOCATION', 'FILE_NAME', 'PUBLISHER') {
        $pat = $App.patterns.$k
        if ($null -ne $pat -and -not $pat.isEmpty) { "$k=$($pat.content.ToLower().TrimEnd('\','/'))" }
    }
    return ($parts -join '|')
}

function Set-ExclusionList {
    param($Policy, [string]$JsonPath, [string]$XmlPolicyName, [string]$Mode)
    [void]$script:ConsumedXml.Add("policy:$XmlPolicyName")
    $xmlPolicy = $script:XmlDoc.SelectSingleNode("/Policies/Policy[@name='$XmlPolicyName']")
    if ($null -eq $xmlPolicy) { Add-Change $JsonPath 'Skipped' -Source $XmlPolicyName -Note 'exclusion policy not present in the XML'; return }
    $target = Get-SettingNode -Policy $Policy -JsonPath $JsonPath
    if ($null -eq $target -or $null -eq $target.Holder.Value) { Add-Change $JsonPath 'Skipped' -Source $XmlPolicyName -Note 'exclusion list not found in destination configuration'; return }

    $isMac = $xmlPolicy.GetAttribute('action') -eq '19'
    $xmlApps = @()
    foreach ($t in $xmlPolicy.SelectNodes('Targets/*')) { $xmlApps += ConvertTo-ExclusionApp -XmlTarget $t -Mac:$isMac }

    $list = $target.Holder.Value
    $currentApps = @($list.Applications)
    $existing = @{}
    foreach ($a in $currentApps) { $existing[(Get-ExclusionKey $a)] = $true }
    $xmlKeys = @{}
    foreach ($a in $xmlApps) { $xmlKeys[(Get-ExclusionKey $a)] = $true }

    $toAdd = @($xmlApps | Where-Object { -not $existing.ContainsKey((Get-ExclusionKey $_)) })
    $notInXml = @($currentApps | Where-Object { -not $xmlKeys.ContainsKey((Get-ExclusionKey $_)) })

    if ($Mode -eq 'Replace') {
        # Keep the destination's own entry (and its Id) when it matches an XML entry
        $kept = @($currentApps | Where-Object { $xmlKeys.ContainsKey((Get-ExclusionKey $_)) })
        $newApps = @($kept) + @($toAdd)
        $removed = $notInXml
    }
    else {
        $newApps = @($currentApps) + @($toAdd)
        $removed = @()
    }

    $summary = "XML: $($xmlApps.Count) entries; destination: $($currentApps.Count); added: $($toAdd.Count); removed: $($removed.Count)"
    if ($Mode -ne 'Replace' -and $notInXml.Count -gt 0) { $summary += "; kept $($notInXml.Count) destination-only entries (Merge mode)" }
    $detailNew = @($toAdd | ForEach-Object { "+ $($_.displayName)" }) + @($removed | ForEach-Object { "- $($_.displayName)" })

    if ($toAdd.Count -eq 0 -and $removed.Count -eq 0) {
        Add-Change $JsonPath 'Unchanged' -Source $XmlPolicyName -Note $summary
        return
    }
    Set-JsonProperty -Object $list -Name 'Applications' -Value @($newApps)
    Add-Change $JsonPath 'Changed' -Current "$($currentApps.Count) entries" -New $detailNew -Source $XmlPolicyName -Note $summary
}

function Add-UnmappedXmlSettings {
    # Every leaf under <Configuration> that no mapping consumed is reported as NotMapped
    $secretPaths = @($SecretMap | ForEach-Object { $_.Xml })
    foreach ($leaf in $script:GeneralXml.SelectNodes("$C//*[not(*)]")) {
        $path = @()
        $n = $leaf
        while ($null -ne $n -and $n -ne $script:GeneralXml) { $path = , $n.LocalName + $path; $n = $n.ParentNode }
        $xp = $path -join '/'
        if ($script:ConsumedXml.Contains($xp) -or $secretPaths -contains $xp) { continue }
        Add-Change "(agent-only) $xp" 'NotMapped' -New $leaf.InnerText.Trim() -Source $xp -Note 'no console setting - agent default / server-managed'
    }
}

function Add-SecretRows {
    foreach ($s in $SecretMap) {
        $v = Get-XmlText $s.Xml
        if ($null -eq $v -or $v -eq '') { continue }
        Add-Change $s.Setting 'NotTransferable' -Source $s.Xml -Note 'stored encrypted for the agent - re-enter it in the console if this feature is used'
    }
}

function Add-FeatureWarnings {
    param($Policy)
    $icon = Get-XmlText "$C/Policies/ShellToolsFolder/DesktopIcon"
    if ($icon -and $icon -ne 'DEFAULT') { Add-Change 'EndpointUi.ShowControlPanelOnDesktop:Icon' 'Skipped' -Source "$C/Policies/ShellToolsFolder/DesktopIcon" -Note 'custom icon - upload it in the console' }
    $tray = Get-XmlText "$C/EndUserNotifications/TrayIcon"
    if ($tray -and $tray -ne 'DEFAULT') { Add-Change 'EndpointUi.ShowIconInTaskMenuBar:Icon' 'Skipped' -Source "$C/EndUserNotifications/TrayIcon" -Note 'custom icon - upload it in the console' }
    $suspend = Get-XmlText "$C/SuspendPolicies/EnableSuspendPolicies"
    if ($suspend -and (ConvertFrom-XmlBool $suspend)) { Add-Change 'Policies.EnablePolicySuspension:UserGroup' 'Skipped' -Note 'policy suspension is enabled - choose its user group in the console' }
    $eag = Get-XmlText "$C/ElevationAuthorizationGroup/EnableElevationAuthorizationGroup"
    if ($eag -and (ConvertFrom-XmlBool $eag)) { Add-Change 'Policies.ConfirmElevation' 'Skipped' -Note 'elevation authorization group is enabled in the XML - configure it in the console' }
    $cr = Get-XmlText "$C/ChallengeResponse/EnableChallengeResponse"
    if ($cr -and (ConvertFrom-XmlBool $cr)) { Add-Change 'OfflinePolicyAuthorizationGenerator.EncryptionPhrase' 'Skipped' -Note 'challenge-response is enabled - confirm the encryption passphrase in the console' }
}

function Invoke-ApplyXmlToConfig {
    param($Policy, [string]$Mode)
    foreach ($entry in $SettingMap) { Set-MappedSetting -Policy $Policy -Entry $entry }
    Set-FileTypesToScan -Policy $Policy
    Set-ExclusionList -Policy $Policy -JsonPath 'AgentBehavior.ExcludeFilesFromProtectionWindows' -XmlPolicyName '[EXCLUDE FILES POLICY]' -Mode $Mode
    Set-ExclusionList -Policy $Policy -JsonPath 'AgentBehavior.ExcludeFilesFromProtectionMacos' -XmlPolicyName '[EXCLUDE PATHS POLICY MAC]' -Mode $Mode
    Set-ExclusionList -Policy $Policy -JsonPath 'DataCollection.ExcludeNewFilesFromTheApplicationCatalogAndInbox' -XmlPolicyName '[IGNORED LOCATIONS FOR NEW APPS POLICY]' -Mode $Mode
    Set-ExclusionList -Policy $Policy -JsonPath 'DataCollection.ThreatProtectionExcludedApplications' -XmlPolicyName '[EXCLUDE FILES POLICY EAGLES]' -Mode $Mode
    Add-FeatureWarnings -Policy $Policy
    Add-SecretRows
    Add-UnmappedXmlSettings
}

function Show-Preview {
    $changed = @($script:Changes | Where-Object { $_.Result -eq 'Changed' })
    Write-Host ""
    Write-Banner "PLANNED CHANGES ($($changed.Count))" 'Yellow'
    foreach ($c in $changed) {
        $cur = if ($c.Current.Length -gt 60) { $c.Current.Substring(0, 57) + '...' } else { $c.Current }
        $new = if ($c.New.Length -gt 60) { $c.New.Substring(0, 57) + '...' } else { $c.New }
        Write-Host ("  {0}" -f $c.Setting) -ForegroundColor White
        Write-Host ("      {0}  ->  {1}" -f $cur, $new) -ForegroundColor Gray
        if ($c.Note) { Write-Host ("      ({0})" -f $c.Note) -ForegroundColor DarkGray }
    }
    $counts = $script:Changes | Group-Object Result | Sort-Object Name | ForEach-Object { "$($_.Name): $($_.Count)" }
    Write-Host ""
    Write-Host "  Totals - $($counts -join ', ')" -ForegroundColor Cyan
    $attention = @($script:Changes | Where-Object { $_.Result -in 'NotTransferable', 'Skipped' -and $_.Note -notlike '*destination value kept*' -and $_.Note -notlike 'not present in the XML*' })
    if ($attention.Count -gt 0) {
        Write-Host ""
        Write-Host "  Needs attention in the console:" -ForegroundColor Yellow
        foreach ($a in $attention) { Write-Host "    - $($a.Setting): $($a.Note)" -ForegroundColor Yellow }
    }
}

#==============================================================================
# MAIN
#==============================================================================

Write-Banner "EPM Agent Configuration Import from XML"
Write-Host "PowerShell $($PSVersionTable.PSVersion)" -ForegroundColor DarkGray

# --- XML
if ([string]::IsNullOrWhiteSpace($XmlPath)) {
    $XmlPath = (Read-Host "Path to the agent policy XML (e.g. .\vf_policies.xml)").Trim().Trim('"')
}
if (-not (Test-Path $XmlPath)) { Write-Host "XML file not found: $XmlPath" -ForegroundColor Red; exit 1 }
$script:XmlDoc = New-Object System.Xml.XmlDocument
$script:XmlDoc.Load((Resolve-Path $XmlPath).Path)     # XmlDocument honours the UTF-16 BOM
$script:GeneralXml = $script:XmlDoc.SelectSingleNode("/Policies/Policy[@action='10']")
if ($null -eq $script:GeneralXml) { Write-Host "No General configuration policy (action 10) found in the XML." -ForegroundColor Red; exit 1 }
Write-Host "Loaded XML: $XmlPath" -ForegroundColor Green

if (-not $ExclusionMode) {
    Write-Host ""
    Write-Host "How should the exclusion lists be applied?" -ForegroundColor Yellow
    Write-Host "  [1] Merge   - add XML entries that are missing, keep the destination's existing entries (recommended)"
    Write-Host "  [2] Replace - make each list match the XML exactly (removes destination-only entries)"
    $ExclusionMode = if ((Read-Host "Enter choice (1 or 2)") -eq '2') { 'Replace' } else { 'Merge' }
}

# --- Output folder
if ([string]::IsNullOrWhiteSpace($OutputFolder)) {
    $base = if ($OfflineConfigPath) { Split-Path -Parent (Resolve-Path $XmlPath).Path } else { [Environment]::GetFolderPath("Desktop") }
    if ([string]::IsNullOrWhiteSpace($base) -or -not (Test-Path $base)) { $base = (Get-Location).Path }
    $OutputFolder = Join-Path $base "EPM-AgentConfigImport_$(Get-Date -Format 'yyyyMMdd_HHmmss')"
}
New-Item -ItemType Directory -Path $OutputFolder -Force | Out-Null
$reportPath = Join-Path $OutputFolder 'ChangeReport.csv'

#------------------------------------------------------------------------------
# OFFLINE MODE
#------------------------------------------------------------------------------
if ($OfflineConfigPath) {
    if (-not (Test-Path $OfflineConfigPath)) { Write-Host "Configuration file not found: $OfflineConfigPath" -ForegroundColor Red; exit 1 }
    $details = Get-Content -Raw -Encoding UTF8 -Path $OfflineConfigPath | ConvertFrom-Json
    $policy = Get-PolicyObjectFromDetails -Details $details
    Invoke-ApplyXmlToConfig -Policy $policy -Mode $ExclusionMode
    Show-Preview
    $outJson = Join-Path $OutputFolder 'AgentConfiguration_Proposed.json'
    ConvertTo-Json -InputObject $details -Depth 100 | Out-File -FilePath $outJson -Encoding utf8
    $script:Changes | Export-Csv -Path $reportPath @CsvArgs
    Write-Host ""
    Write-Host "Offline mode - nothing was sent to EPM." -ForegroundColor Green
    Write-Host "  Proposed configuration: $outJson" -ForegroundColor Gray
    Write-Host "  Change report:          $reportPath" -ForegroundColor Gray
    exit 0
}

#------------------------------------------------------------------------------
# ONLINE MODE - authentication
#------------------------------------------------------------------------------
Write-Host ""
Write-Host "--- OAuth2 via CyberArk Identity (ISPSS) ---" -ForegroundColor Yellow
Write-Host "The service user needs permission to view and update agent configuration on the destination set." -ForegroundColor Gray
Write-Host ""

$identitySubdomain = Read-Host "Enter Identity tenant subdomain (e.g., 'abc1234' from abc1234.id.cyberark.cloud)"
if ([string]::IsNullOrWhiteSpace($identitySubdomain)) { Write-Host "Identity subdomain is required. Exiting." -ForegroundColor Red; exit 1 }
$identitySubdomain = $identitySubdomain.Trim() -replace '^https?://', '' -replace '/.*$', ''
$script:IdentityHost = if ($identitySubdomain -like '*.*') { $identitySubdomain } else { "$identitySubdomain.id.cyberark.cloud" }
$script:IdentityAppAlias = (Read-Host "Enter OAuth app alias (configured in Identity Administration)").Trim()
$identityServiceUser = (Read-Host "Enter service user (e.g., svc-epm-api@mycompany.cyberark.cloud)").Trim()
$identitySecurePassword = Read-Host "Enter service user password" -AsSecureString
$script:IdentityCredential = New-Object System.Management.Automation.PSCredential($identityServiceUser, $identitySecurePassword)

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
    "3" { $script:ApiBase = (Read-Host "Enter full API base URL (e.g., https://mycompany.epm.cyberark.com/EPM/API)").Trim().TrimEnd('/') }
    default {
        if ($urlChoice -ne "1") { Write-Host "Invalid choice. Using tenant URL." -ForegroundColor Yellow }
        $epmServerName = (Read-Host "Enter EPM server name (e.g., 'mycompany' from mycompany.epm.cyberark.com)").Trim()
        $script:ApiBase = "https://$epmServerName.epm.cyberark.com/EPM/API"
    }
}

Write-Host ""
Write-Host "Authenticating via OAuth2 (client credentials flow)..." -ForegroundColor Cyan
try {
    $expiresIn = Get-IspssToken
    Write-Host "OAuth2 authentication successful (token valid $expiresIn seconds, refreshed automatically)." -ForegroundColor Green
}
catch {
    Write-Host "OAuth2 authentication failed: $(Get-ApiErrorDetail -ErrorRecord $_)" -ForegroundColor Red
    exit 1
}

#------------------------------------------------------------------------------
# Destination set and current configuration
#------------------------------------------------------------------------------
$setList = @()
try {
    $setsResponse = Invoke-EpmApi -Method GET -Path "/Sets"
    if ($null -ne $setsResponse.Sets) { $setList = @($setsResponse.Sets | Sort-Object Name) }
}
catch { Write-Host "Could not list sets ($($_.Exception.Message)). You can still paste a Set ID." -ForegroundColor Yellow }

$destSet = Select-EpmSet -Label "DESTINATION" -Sets $setList
Write-Host "Destination: $($destSet.Name)  [$($destSet.Id)]" -ForegroundColor Cyan

try {
    $agentConfigs = Get-AllAgentConfigSummaries -SetId $destSet.Id
    $general = @($agentConfigs) | Where-Object { $_.PolicyId -eq $destSet.Id } | Select-Object -First 1
    if (-not $general) { $general = @($agentConfigs) | Where-Object { $_.IsAppliedToAllComputers -eq $true } | Select-Object -First 1 }
    $generalId = if ($general) { $general.PolicyId } else { $destSet.Id }

    $destDetails = Invoke-EpmApi -Method GET -Path "/Sets/$($destSet.Id)/Policies/AgentConfiguration/$generalId"
    $backupPath = Join-Path $OutputFolder "DestinationAgentConfiguration_BACKUP_$($destSet.Id).json"
    ConvertTo-Json -InputObject $destDetails -Depth 100 | Out-File -FilePath $backupPath -Encoding utf8
    Write-Host "Backed up current configuration to: $backupPath" -ForegroundColor Green
}
catch {
    Write-Host "Could not read the destination agent configuration: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

$policy = Get-PolicyObjectFromDetails -Details $destDetails
Invoke-ApplyXmlToConfig -Policy $policy -Mode $ExclusionMode
Show-Preview

$proposedPath = Join-Path $OutputFolder "AgentConfiguration_Proposed_$($destSet.Id).json"
ConvertTo-Json -InputObject $policy -Depth 100 | Out-File -FilePath $proposedPath -Encoding utf8
$script:Changes | Export-Csv -Path $reportPath @CsvArgs
Write-Host ""
Write-Host "Proposed configuration: $proposedPath" -ForegroundColor Gray
Write-Host "Change report:          $reportPath" -ForegroundColor Gray

if (@($script:Changes | Where-Object { $_.Result -eq 'Changed' }).Count -eq 0) {
    Write-Host ""
    Write-Host "Nothing to change - the destination already matches the XML." -ForegroundColor Green
    exit 0
}

Write-Host ""
Write-Banner "WARNING" 'Red'
Write-Host "This will update the General agent configuration of set '$($destSet.Name)'." -ForegroundColor Red
Write-Host "It applies to every agent in that set once the configuration is pushed." -ForegroundColor Red
Write-Host ""
$confirmation = Read-Host "Do you want to proceed? Type 'yes' to confirm"
if ($confirmation -ne 'yes') {
    Write-Host "Cancelled. No changes were made. Review files in: $OutputFolder" -ForegroundColor Yellow
    exit 0
}

try {
    Set-JsonProperty -Object $policy -Name 'Id' -Value $generalId
    [void](Invoke-EpmApi -Method PUT -Path "/Sets/$($destSet.Id)/Policies/AgentConfiguration/$generalId" -Body $policy)
    Write-Host ""
    Write-Host "[OK] General agent configuration updated." -ForegroundColor Green
    Write-Host "To roll back, PUT the backup file: $backupPath" -ForegroundColor Gray
}
catch {
    Write-Host "[ERROR] Update failed: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "No changes were applied. Review $reportPath and the proposed JSON." -ForegroundColor Yellow
    exit 1
}
