<#
.SYNOPSIS
    Exports the Windows devices managed by Intune to a CSV file (Microsoft Graph).

.DESCRIPTION
    Authenticates with an app registration (client credentials), pages through
    /deviceManagement/managedDevices (Windows only, only the columns needed by
    WU_ComplianceReport.ps1) and writes a UTF-8 CSV atomically.

    Required Graph application permission : DeviceManagementManagedDevices.Read.All

.PARAMETER TenantId
    Directory (tenant) ID.

.PARAMETER CredentialFile
    Clixml file created ONCE, on the machine and with the account that will run the
    scheduled task (DPAPI protects it):
        Get-Credential -Message 'UserName = client id, Password = client secret' |
            Export-Clixml D:\Secrets\intune-graph.xml

.PARAMETER OutputCsv
    Destination CSV. Written to a temp file first, then moved, so readers never see a partial file.

.EXAMPLE
    .\Intune-ExportInventory.ps1 -TenantId 00000000-0000-0000-0000-000000000000 `
        -CredentialFile D:\Secrets\intune-graph.xml -OutputCsv D:\Intune\Devices\IntuneDevices.csv

.NOTES
    Author  : Mehdi FATOUAKI
    Version : 2.0  (2026-12-09)
    History :
      1.4  Graph export of all properties
      2.0  Parameters instead of placeholders; Windows filter and $select (smaller, faster,
           no nested columns in the CSV); retry on 429/5xx with Retry-After; token refresh
           for long runs; atomic write; non-zero exit code on failure (Task Scheduler sees it).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$TenantId,
    [Parameter(Mandatory)][string]$CredentialFile,
    [Parameter(Mandatory)][string]$OutputCsv,
    [string]$LogFolder = (Join-Path $PSScriptRoot 'Log')
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

if (-not (Test-Path $LogFolder)) { New-Item -ItemType Directory -Path $LogFolder -Force | Out-Null }
Start-Transcript -Path (Join-Path $LogFolder ('IntuneInventoryExport_{0:yyyyMMdd}.log' -f (Get-Date))) -Append | Out-Null

$Select = 'id,deviceName,osVersion,operatingSystem,userPrincipalName,lastSyncDateTime,' +
          'manufacturer,model,serialNumber,totalStorageSpaceInBytes,freeStorageSpaceInBytes,' +
          'complianceState,managedDeviceOwnerType,enrolledDateTime'

function Get-GraphToken {
    param([string]$TenantId, [pscredential]$Credential)
    $body = @{
        grant_type    = 'client_credentials'
        scope         = 'https://graph.microsoft.com/.default'
        client_id     = $Credential.UserName
        client_secret = $Credential.GetNetworkCredential().Password
    }
    $r = Invoke-RestMethod -Method Post -Uri "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token" -Body $body
    [pscustomobject]@{ Token = $r.access_token; Expires = (Get-Date).AddSeconds($r.expires_in - 120) }
}

function Invoke-GraphGet {
    # GET with retry on throttling (429) and transient server errors
    param([string]$Uri, [string]$Token)
    for ($try = 1; ; $try++) {
        try {
            return Invoke-RestMethod -Method Get -Uri $Uri -Headers @{ Authorization = "Bearer $Token" }
        } catch {
            $status = [int]$_.Exception.Response.StatusCode
            if ($try -ge 6 -or ($status -ne 429 -and $status -lt 500)) { throw }
            $wait = 5 * $try
            try { $ra = $_.Exception.Response.Headers['Retry-After']; if ($ra) { $wait = [int]$ra } } catch { }
            Write-Warning "HTTP $status - retry $try in ${wait}s"
            Start-Sleep -Seconds $wait
        }
    }
}

try {
    Write-Host 'Authenticating...'
    $cred  = Import-Clixml -Path $CredentialFile
    $auth  = Get-GraphToken -TenantId $TenantId -Credential $cred

    Write-Host 'Retrieving Windows devices...'
    $filter = [uri]::EscapeDataString("operatingSystem eq 'Windows'")
    $uri    = "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$filter=$filter&`$select=$Select&`$top=999"
    $devices = New-Object System.Collections.Generic.List[object]

    while ($uri) {
        if ((Get-Date) -gt $auth.Expires) { $auth = Get-GraphToken -TenantId $TenantId -Credential $cred }
        $page = Invoke-GraphGet -Uri $uri -Token $auth.Token
        $devices.AddRange(@($page.value))
        $uri = $page.'@odata.nextLink'
        Write-Host "  $($devices.Count) devices"
    }

    if ($devices.Count -eq 0) { throw 'Graph returned no Windows device - export file left untouched.' }

    $dir = Split-Path -Parent $OutputCsv
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = "$OutputCsv.tmp"
    $devices | Select-Object ($Select -split ',') | Export-Csv -Path $tmp -NoTypeInformation -Encoding UTF8
    Move-Item -Path $tmp -Destination $OutputCsv -Force
    Write-Host "Exported $($devices.Count) devices to $OutputCsv"
}
catch {
    Write-Error "Export failed: $($_.Exception.Message)"
    exit 1
}
finally {
    Stop-Transcript | Out-Null
}
