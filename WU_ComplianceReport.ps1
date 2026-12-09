<#
.SYNOPSIS
    Builds a Windows Update compliance report from an Intune device export.

.DESCRIPTION
    1. Reads the Intune managed-device export (CSV produced by Intune-ExportInventory.ps1).
    2. Scrapes the Microsoft "update history" pages to build the list of released
       cumulative updates (KB, OS build, release date, type).
    3. For every Windows major build, determines the REQUIRED update (latest security
       update released at least -GraceDays ago) and compares each device against it.
    4. Writes:
         <OutputFolder>\IntuneUpdatesReport.csv        one row per device   (Power BI source)
         <OutputFolder>\ComplianceHistory.csv          one row per run      (Power BI trend)
         <OutputFolder>\PatchList.cache.csv            last good patch list (offline fallback)

    Compliance rules
      Compliant      device build >= required build for its major build
      Non-Compliant  device build <  required build, or its servicing branch no longer
                     receives updates (latest security update older than -ServicingCutoffDays)
      Unknown        build missing / not found in the Microsoft list (Insider, typo, non-Windows...)

.PARAMETER DeviceCsv
    Path (wildcards allowed, newest file wins) of the Intune export.

.PARAMETER OutputFolder
    Where reports, logs and the patch-list cache are written. Created if missing.

.PARAMETER GraceDays
    A security update only becomes "required" this many days after its release.
    0 = required immediately. Typical values: 7 to 14.

.PARAMETER StaleSyncDays
    Devices that have not synced for more than this many days are flagged SyncState = Stale.

.PARAMETER ServicingCutoffDays
    A servicing branch whose latest security update is older than this is considered
    out of support, and its devices are Non-Compliant.

.PARAMETER Offline
    Do not call Microsoft; use PatchList.cache.csv from the last successful run.

.EXAMPLE
    .\WU_ComplianceReport.ps1 -DeviceCsv D:\Intune\Devices\*.csv -OutputFolder D:\Intune\Report -GraceDays 7

.NOTES
    Author  : Mehdi FATOUAKI
    Version : 2.0  (2026-12-09)
    History :
      1.0  Original version
      2.0  Parameters instead of hard-coded paths; scraper rewritten (the old
           'supLeftNavLink' selector no longer exists on support.microsoft.com);
           numeric build comparison; storage in real GB with invariant culture;
           ISO dates; lookups via hashtables; history file for trending; offline cache.
    Requires: Windows PowerShell 5.1 or PowerShell 7+, internet access to support.microsoft.com.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$DeviceCsv,

    [string]$OutputFolder = (Join-Path $PSScriptRoot 'Output'),

    [ValidateRange(0, 90)]
    [int]$GraceDays = 0,

    [ValidateRange(1, 365)]
    [int]$StaleSyncDays = 30,

    [ValidateRange(30, 1000)]
    [int]$ServicingCutoffDays = 120,

    [switch]$Offline
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$inv = [Globalization.CultureInfo]::InvariantCulture
$today = (Get-Date).Date

# --- Paths --------------------------------------------------------------------
foreach ($dir in $OutputFolder, (Join-Path $OutputFolder 'Log')) {
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
}
$ReportFile  = Join-Path $OutputFolder 'IntuneUpdatesReport.csv'
$HistoryFile = Join-Path $OutputFolder 'ComplianceHistory.csv'
$CacheFile   = Join-Path $OutputFolder 'PatchList.cache.csv'
$LogFile     = Join-Path $OutputFolder ('Log\WUCompliance_{0:yyyyMMdd}.log' -f $today)

Start-Transcript -Path $LogFile -Append | Out-Null

try {
    # --- Reference data -------------------------------------------------------
    # Major build -> friendly OS name. Unknown builds fall back to "Build <n>".
    $OsNames = @{
        '10240' = 'Win10-1507'; '10586' = 'Win10-1511'; '14393' = 'Win10-1607'; '15063' = 'Win10-1703'
        '16299' = 'Win10-1709'; '17134' = 'Win10-1803'; '17763' = 'Win10-1809'; '18362' = 'Win10-1903'
        '18363' = 'Win10-1909'; '19041' = 'Win10-2004'; '19042' = 'Win10-20H2'; '19043' = 'Win10-21H1'
        '19044' = 'Win10-21H2'; '19045' = 'Win10-22H2'
        '22000' = 'Win11-21H2'; '22621' = 'Win11-22H2'; '22631' = 'Win11-23H2'; '26100' = 'Win11-24H2'
        '26200' = 'Win11-25H2'; '26300' = 'Win11-26H2'; '28000' = 'Win11-26H1'
    }

    #region ---- Step 1: Microsoft patch list ----------------------------------
    Write-Host 'Step 1/3: Building Microsoft patch list'

    function Get-MsPatchList {
        $pages = @(
            'https://aka.ms/Windows11UpdateHistory',
            'https://support.microsoft.com/en-us/help/4043454'      # Windows 10
        )
        # The separator is an em dash; Windows PowerShell 5.1 may decode it as mojibake, hence ".{0,8}?".
        # "December 8, 2026 - KB5135564 (OS Build 28000.3779) Preview"
        # "December 08, 2026-KB5134642 (OS Builds 19045.7940 and 19044.7940)"
        $rx = '^(?<date>[A-Za-z]+ \d{1,2}, \d{4}).{0,8}?(?<kb>KB\s*\d+)\s*\(OS Builds? (?<builds>[\d\.]+(?:\s*(?:,|and|&)\s*[\d\.]+)*)\)\s*(?<tag>.*)$'
        $found = @{}

        foreach ($url in $pages) {
            Write-Host "  GET $url"
            $html = $null
            for ($try = 1; $try -le 3 -and -not $html; $try++) {
                try {
                    $html = (Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 60 -Headers @{ 'Accept-Language' = 'en-US' }).Content
                } catch {
                    Write-Warning "  attempt $try failed: $($_.Exception.Message)"
                    Start-Sleep -Seconds (5 * $try)
                }
            }
            if (-not $html) { throw "Cannot download $url" }

            # Do not depend on a CSS class: every anchor whose text looks like an update title qualifies.
            foreach ($m in [regex]::Matches($html, '(?is)<a\b[^>]*>(.*?)</a>')) {
                $text = [Net.WebUtility]::HtmlDecode(($m.Groups[1].Value -replace '<[^>]+>', '')) -replace '\s+', ' '
                $t = [regex]::Match($text.Trim(), $rx)
                if (-not $t.Success) { continue }
                if ($t.Groups['tag'].Value -match 'mobile') { continue }

                $date = [datetime]::MinValue
                if (-not [datetime]::TryParseExact($t.Groups['date'].Value, [string[]]@('MMMM d, yyyy', 'MMMM dd, yyyy'), $inv, [Globalization.DateTimeStyles]::None, [ref]$date)) { continue }

                $type = if ($t.Groups['tag'].Value -match 'Preview')          { 'Preview' }
                        elseif ($t.Groups['tag'].Value -match 'Out-of-band')  { 'OutOfBand' }
                        else                                                  { 'Security' }
                $kb = 'KB' + ($t.Groups['kb'].Value -replace '\D', '')

                foreach ($b in [regex]::Matches($t.Groups['builds'].Value, '(\d{4,5})\.(\d+)')) {
                    $key = $b.Value
                    if ($found.ContainsKey($key)) { continue }
                    $found[$key] = [pscustomobject]@{
                        Build       = $key
                        MajorBuild  = [int]$b.Groups[1].Value
                        Revision    = [int]$b.Groups[2].Value
                        KB          = $kb
                        ReleaseDate = $date.ToString('yyyy-MM-dd')
                        Type        = $type
                    }
                }
            }
        }
        $found.Values
    }

    $patches = $null
    if (-not $Offline) {
        try {
            $patches = @(Get-MsPatchList)
            if ($patches.Count -lt 50) { throw "Only $($patches.Count) updates parsed - Microsoft page layout probably changed." }
            $patches | Export-Csv -Path $CacheFile -NoTypeInformation -Encoding UTF8
            Write-Host "  $($patches.Count) updates parsed, cache refreshed."
        } catch {
            Write-Warning "Patch list download failed: $($_.Exception.Message)"
            $patches = $null
        }
    }
    if (-not $patches) {
        if (-not (Test-Path $CacheFile)) { throw 'No patch list available (download failed and no cache exists).' }
        Write-Warning "Using cached patch list ($((Get-Item $CacheFile).LastWriteTime))."
        $patches = @(Import-Csv $CacheFile | ForEach-Object {
            $_.MajorBuild = [int]$_.MajorBuild; $_.Revision = [int]$_.Revision; $_
        })
    }

    $patchByBuild = @{}
    foreach ($p in $patches) { $patchByBuild[$p.Build] = $p }

    # Required update per major build = newest security update older than GraceDays
    $required = @{}
    $latestRelease = @{}
    foreach ($grp in ($patches | Group-Object MajorBuild)) {
        $sec = @($grp.Group | Where-Object Type -eq 'Security' |
                 Sort-Object { [datetime]::ParseExact($_.ReleaseDate, 'yyyy-MM-dd', $inv) }, Revision -Descending)
        if (-not $sec) { continue }
        $latestRelease[[int]$grp.Name] = [datetime]::ParseExact($sec[0].ReleaseDate, 'yyyy-MM-dd', $inv)
        $eligible = $sec | Where-Object { ([datetime]::ParseExact($_.ReleaseDate, 'yyyy-MM-dd', $inv)) -le $today.AddDays(-$GraceDays) } | Select-Object -First 1
        if (-not $eligible) { $eligible = $sec[-1] }   # branch only has very recent updates
        $required[[int]$grp.Name] = $eligible
    }
    #endregion

    #region ---- Step 2: Intune devices ----------------------------------------
    Write-Host 'Step 2/3: Reading Intune export'
    $csv = Get-ChildItem -Path $DeviceCsv -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $csv) { throw "No file matches '$DeviceCsv'." }
    Write-Host "  Using $($csv.FullName) ($($csv.LastWriteTime))"
    $devices = @(Import-Csv -Path $csv.FullName)
    if (-not $devices) { throw 'The device export is empty.' }
    #endregion

    #region ---- Step 3: Compliance --------------------------------------------
    Write-Host 'Step 3/3: Calculating compliance'

    function ConvertTo-GB([object]$Bytes) {
        $n = 0.0
        if ([double]::TryParse([string]$Bytes, 'Float', $inv, [ref]$n) -and $n -gt 0) { [math]::Round($n / 1GB, 1) } else { $null }
    }

    $report = New-Object System.Collections.Generic.List[object]
    $i = 0
    foreach ($d in $devices) {
        $i++
        if ($i % 200 -eq 0) { Write-Progress -Activity 'Compliance' -Status "$i / $($devices.Count)" -PercentComplete ($i * 100 / $devices.Count) }

        # Build: 10.0.<major>.<revision>
        $major = $null; $rev = $null
        $m = [regex]::Match([string]$d.osVersion, '^\d+\.\d+\.(\d+)\.(\d+)$')
        if ($m.Success) { $major = [int]$m.Groups[1].Value; $rev = [int]$m.Groups[2].Value }

        $osVersion = if ($null -eq $major) { 'No OS version' }
                     elseif ($OsNames.ContainsKey([string]$major)) { $OsNames[[string]$major] }
                     else { "Build $major" }

        $installed = $null; $req = $null
        if ($null -ne $major) {
            $installed = $patchByBuild["$major.$rev"]
            $req       = $required[$major]
        }

        $status = 'Unknown'; $behind = $null
        if ($req) {
            if ($rev -ge $req.Revision) { $status = 'Compliant' } else { $status = 'Non-Compliant' }
            # Branch no longer serviced -> cannot be compliant
            if ($status -eq 'Compliant' -and ($today - $latestRelease[$major]).Days -gt $ServicingCutoffDays) { $status = 'Non-Compliant' }
            $behind = @($patches | Where-Object { $_.MajorBuild -eq $major -and $_.Type -eq 'Security' -and $_.Revision -gt $rev -and ([datetime]::ParseExact($_.ReleaseDate, 'yyyy-MM-dd', $inv)) -le $today.AddDays(-$GraceDays) }).Count
        }

        $relDate = if ($installed) { [datetime]::ParseExact($installed.ReleaseDate, 'yyyy-MM-dd', $inv) } else { $null }

        $sync = [datetime]::MinValue
        $hasSync = [datetime]::TryParse([string]$d.lastSyncDateTime, $inv, ([Globalization.DateTimeStyles]'AssumeUniversal,AdjustToUniversal'), [ref]$sync)
        $daysSinceSync = if ($hasSync) { [int]($today - $sync.ToLocalTime().Date).TotalDays } else { $null }

        $totalGB = ConvertTo-GB $d.totalStorageSpaceInBytes
        $freeGB  = ConvertTo-GB $d.freeStorageSpaceInBytes

        $report.Add([pscustomobject][ordered]@{
            DeviceName             = $d.deviceName
            PrimaryUserUPN         = $d.userPrincipalName
            OS                     = $d.operatingSystem
            Manufacturer           = $d.manufacturer
            Model                  = $d.model
            SerialNumber           = $d.serialNumber
            TotalStorageGB         = $totalGB
            FreeStorageGB          = $freeGB
            LastSync               = if ($hasSync) { $sync.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss') } else { $null }
            DaysSinceSync          = $daysSinceSync
            SyncState              = if ($null -eq $daysSinceSync -or $daysSinceSync -gt $StaleSyncDays) { 'Stale' } else { 'Active' }
            OSBuild                = $d.osVersion
            OSVersion              = $osVersion
            InstalledKB            = if ($installed) { $installed.KB } elseif ($status -eq 'Unknown') { 'Unknown' } else { 'Not in MS list' }
            InstalledKB_ReleaseDate = if ($relDate) { $relDate.ToString('yyyy-MM-dd') } else { $null }
            InstalledPatchAgeDays  = if ($relDate) { [int]($today - $relDate).TotalDays } else { $null }
            PatchingStatus         = $status
            MissingUpdates         = if ($status -eq 'Compliant') { 0 } else { $behind }
            RequiredKB             = if ($req) { $req.KB } else { 'Unknown' }
            RequiredBuild          = if ($req) { $req.Build } else { 'Unknown' }
            ReportDate             = $today.ToString('yyyy-MM-dd')
        })
    }
    Write-Progress -Activity 'Compliance' -Completed

    # Atomic write so Power BI never reads a half-written file
    $tmp = "$ReportFile.tmp"
    $report | Export-Csv -Path $tmp -NoTypeInformation -Encoding UTF8
    Move-Item -Path $tmp -Destination $ReportFile -Force

    # History row (replace today's row if the script is re-run)
    $total      = $report.Count
    $compliant  = @($report | Where-Object PatchingStatus -eq 'Compliant').Count
    $nonComp    = @($report | Where-Object PatchingStatus -eq 'Non-Compliant').Count
    $unknown    = @($report | Where-Object PatchingStatus -eq 'Unknown').Count
    $pct        = if ($total) { [math]::Round($compliant * 100 / $total, 2) } else { 0 }

    $history = @()
    if (Test-Path $HistoryFile) { $history = @(Import-Csv $HistoryFile | Where-Object { $_.Date -ne $today.ToString('yyyy-MM-dd') }) }
    $history += [pscustomobject][ordered]@{
        Date = $today.ToString('yyyy-MM-dd'); Total = $total; Compliant = $compliant
        NonCompliant = $nonComp; Unknown = $unknown
        CompliancePct = $pct.ToString('0.00', $inv); GraceDays = $GraceDays
    }
    $history | Export-Csv -Path $HistoryFile -NoTypeInformation -Encoding UTF8
    #endregion

    Write-Host ''
    Write-Host 'Summary'
    Write-Host ("  Devices          : {0}" -f $total)
    Write-Host ("  Compliant        : {0}" -f $compliant)
    Write-Host ("  Non-Compliant    : {0}" -f $nonComp)
    Write-Host ("  Unknown          : {0}" -f $unknown)
    Write-Host ("  Compliance       : {0}%" -f $pct.ToString('0.00', $inv))
    Write-Host ("  Report           : {0}" -f $ReportFile)
    Write-Host ''
    Write-Host 'Required updates used:'
    $required.GetEnumerator() | Sort-Object Name -Descending | Where-Object { $OsNames.ContainsKey([string]$_.Name) } |
        ForEach-Object { '  {0,-12} {1,-8} {2,-14} {3}' -f $OsNames[[string]$_.Name], $_.Value.KB, $_.Value.Build, $_.Value.ReleaseDate }
}
catch {
    Write-Error $_
    exit 1
}
finally {
    Stop-Transcript | Out-Null
}
