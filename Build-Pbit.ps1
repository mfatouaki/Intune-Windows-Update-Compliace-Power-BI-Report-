<#
  Generates "Windows Update compliance report.pbit" (v2) from the original template:
  keeps the package skeleton, replaces the data model and the report layout.
  Usage: .\Build-Pbit.ps1 -SourcePbit <original.pbit> -OutPbit <new.pbit>
#>
param(
    [Parameter(Mandatory)][string]$SourcePbit,
    [Parameter(Mandatory)][string]$OutPbit
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem

function J($o) { ConvertTo-Json -InputObject $o -Depth 40 -Compress }
function Guid { [guid]::NewGuid().ToString() }
function Id20 { ([guid]::NewGuid().ToString('N')).Substring(0, 20) }

# ============================================================================
# 1. DATA MODEL
# ============================================================================
$T  = 'IntuneUpdatesReport'
$H  = 'ComplianceHistory'

function Col($name, $type, $fmt = $null) {
    $c = [ordered]@{ name = $name; dataType = $type; sourceColumn = $name; lineageTag = (Guid); summarizeBy = 'none' }
    if ($fmt) { $c.formatString = $fmt }
    $c
}
function Meas($name, $expr, $fmt = $null, $folder = $null) {
    $m = [ordered]@{ name = $name; expression = $expr; lineageTag = (Guid) }
    if ($fmt)    { $m.formatString = $fmt }
    if ($folder) { $m.displayFolder = $folder }
    $m
}

$reportCols = @(
    (Col 'DeviceName' 'string'), (Col 'PrimaryUserUPN' 'string'), (Col 'OS' 'string'),
    (Col 'Manufacturer' 'string'), (Col 'Model' 'string'), (Col 'SerialNumber' 'string'),
    (Col 'TotalStorageGB' 'double' '0.0'), (Col 'FreeStorageGB' 'double' '0.0'),
    (Col 'LastSync' 'dateTime' 'yyyy-MM-dd HH:mm'), (Col 'DaysSinceSync' 'int64' '0'), (Col 'SyncState' 'string'),
    (Col 'OSBuild' 'string'), (Col 'OSVersion' 'string'), (Col 'InstalledKB' 'string'),
    (Col 'InstalledKB_ReleaseDate' 'dateTime' 'yyyy-MM-dd'), (Col 'InstalledPatchAgeDays' 'int64' '0'),
    (Col 'PatchingStatus' 'string'), (Col 'MissingUpdates' 'int64' '0'),
    (Col 'RequiredKB' 'string'), (Col 'RequiredBuild' 'string'), (Col 'ReportDate' 'dateTime' 'yyyy-MM-dd')
)
$rt = "'$T'"
$measures = @(
    (Meas 'Total Devices'         "COUNTROWS($rt)" '#,0' 'KPI'),
    (Meas 'Compliant Devices'     "CALCULATE(COUNTROWS($rt), $rt[PatchingStatus] = `"Compliant`") + 0" '#,0' 'KPI'),
    (Meas 'Non-Compliant Devices' "CALCULATE(COUNTROWS($rt), $rt[PatchingStatus] = `"Non-Compliant`") + 0" '#,0' 'KPI'),
    (Meas 'Unknown Devices'       "CALCULATE(COUNTROWS($rt), $rt[PatchingStatus] = `"Unknown`") + 0" '#,0' 'KPI'),
    (Meas 'Compliance %'          "DIVIDE([Compliant Devices], [Total Devices])" '0.0%' 'KPI'),
    (Meas 'Stale Devices'         "CALCULATE(COUNTROWS($rt), $rt[SyncState] = `"Stale`") + 0" '#,0' 'KPI'),
    (Meas 'Devices To Patch'      "CALCULATE(COUNTROWS($rt), $rt[PatchingStatus] = `"Non-Compliant`")" '#,0' 'Action'),
    (Meas 'Avg Patch Age (days)'  "AVERAGE($rt[InstalledPatchAgeDays])" '0' 'KPI'),
    (Meas 'Low Storage Devices'   "CALCULATE(COUNTROWS($rt), FILTER($rt, DIVIDE($rt[FreeStorageGB], $rt[TotalStorageGB]) < 0.1)) + 0" '#,0' 'KPI'),
    (Meas 'Report Date'           "MAX($rt[ReportDate])" 'dd/MM/yyyy' 'KPI')
)

$typed = '{"DeviceName", type text}, {"PrimaryUserUPN", type text}, {"OS", type text}, {"Manufacturer", type text}, {"Model", type text}, {"SerialNumber", type text}, ' +
         '{"TotalStorageGB", type number}, {"FreeStorageGB", type number}, {"LastSync", type datetime}, {"DaysSinceSync", Int64.Type}, {"SyncState", type text}, ' +
         '{"OSBuild", type text}, {"OSVersion", type text}, {"InstalledKB", type text}, {"InstalledKB_ReleaseDate", type date}, {"InstalledPatchAgeDays", Int64.Type}, ' +
         '{"PatchingStatus", type text}, {"MissingUpdates", Int64.Type}, {"RequiredKB", type text}, {"RequiredBuild", type text}, {"ReportDate", type date}'

$mReport = @(
    'let',
    '    Source = Csv.Document(File.Contents(ReportPath), [Delimiter=",", Columns=21, Encoding=65001, QuoteStyle=QuoteStyle.Csv]),',
    '    Promoted = Table.PromoteHeaders(Source, [PromoteAllScalars=true]),',
    '    EmptyToNull = Table.ReplaceValue(Promoted, "", null, Replacer.ReplaceValue, Table.ColumnNames(Promoted)),',
    "    Typed = Table.TransformColumnTypes(EmptyToNull, {$typed}, `"en-US`")",
    'in',
    '    Typed'
)

$histCols = @(
    (Col 'Date' 'dateTime' 'yyyy-MM-dd'), (Col 'Total' 'int64' '0'), (Col 'Compliant' 'int64' '0'),
    (Col 'NonCompliant' 'int64' '0'), (Col 'Unknown' 'int64' '0'), (Col 'CompliancePct' 'double' '0.00'), (Col 'GraceDays' 'int64' '0')
)
$mHist = @(
    'let',
    '    Source = Csv.Document(File.Contents(HistoryPath), [Delimiter=",", Columns=7, Encoding=65001, QuoteStyle=QuoteStyle.Csv]),',
    '    Promoted = Table.PromoteHeaders(Source, [PromoteAllScalars=true]),',
    '    Typed = Table.TransformColumnTypes(Promoted, {{"Date", type date}, {"Total", Int64.Type}, {"Compliant", Int64.Type}, {"NonCompliant", Int64.Type}, {"Unknown", Int64.Type}, {"CompliancePct", type number}, {"GraceDays", Int64.Type}}, "en-US")',
    'in',
    '    Typed'
)

function Param($name, $default) {
    [ordered]@{
        name = $name; kind = 'm'; lineageTag = (Guid)
        expression = "`"$default`" meta [IsParameterQuery=true, Type=`"Text`", IsParameterQueryRequired=true]"
        annotations = @(@{ name = 'PBI_ResultType'; value = 'Text' })
    }
}

$model = [ordered]@{
    name = (Guid)
    compatibilityLevel = 1567
    model = [ordered]@{
        culture = 'fr-FR'
        dataAccessOptions = @{ legacyRedirects = $true; returnErrorValuesAsNull = $true }
        defaultPowerBIDataSourceVersion = 'powerBI_V3'
        sourceQueryCulture = 'en-US'
        tables = @(
            [ordered]@{
                name = $T; lineageTag = (Guid)
                columns = $reportCols
                measures = $measures
                partitions = @(@{ name = $T; mode = 'import'; source = @{ type = 'm'; expression = $mReport } })
                annotations = @(@{ name = 'PBI_ResultType'; value = 'Table' })
            },
            [ordered]@{
                name = $H; lineageTag = (Guid)
                columns = $histCols
                measures = @( (Meas 'History Compliance %' "DIVIDE(AVERAGE($H[CompliancePct]), 100)" '0.0%' $null) )
                partitions = @(@{ name = $H; mode = 'import'; source = @{ type = 'm'; expression = $mHist } })
                annotations = @(@{ name = 'PBI_ResultType'; value = 'Table' })
            }
        )
        expressions = @( (Param 'ReportPath' 'D:\Intune\Report\IntuneUpdatesReport.csv'), (Param 'HistoryPath' 'D:\Intune\Report\ComplianceHistory.csv') )
        cultures = @(@{ name = 'fr-FR'; linguisticMetadata = @{ content = @{ Version = '1.0.0'; Language = 'en-US' }; contentType = 'json' } })
        annotations = @(
            @{ name = 'PBI_QueryOrder'; value = '["ReportPath","HistoryPath","IntuneUpdatesReport","ComplianceHistory"]' },
            @{ name = '__PBI_TimeIntelligenceEnabled'; value = '0' },
            @{ name = 'PBIDesktopVersion'; value = '2.138.2255.0 (24.11)' }
        )
    }
}

# ============================================================================
# 2. REPORT LAYOUT
# ============================================================================
$cGreen = '#2E7D32'; $cRed = '#C62828'; $cGrey = '#8A8886'; $cAmber = '#B26A00'; $cInk = '#201F1E'; $cBlue = '#0F5C99'

function L($v)      { @{ expr = @{ Literal = @{ Value = $v } } } }
function Solid($c)  { @{ solid = @{ color = (L "'$c'") } } }
function Txt($s)    { L ("'" + ($s -replace "'", "''") + "'") }

function SelCol($alias, $entity, $prop)  { [ordered]@{ Column  = @{ Expression = @{ SourceRef = @{ Source = $alias } }; Property = $prop }; Name = "$entity.$prop"; NativeReferenceName = $prop } }
function SelMeas($alias, $entity, $prop) { [ordered]@{ Measure = @{ Expression = @{ SourceRef = @{ Source = $alias } }; Property = $prop }; Name = "$entity.$prop"; NativeReferenceName = $prop } }

function DataPoint($entity, $prop, $val, $color) {
    @{ properties = @{ fill = (Solid $color) }
       selector = @{ data = @(@{ scopeId = @{ Comparison = @{ ComparisonKind = 0
                  Left  = @{ Column = @{ Expression = @{ SourceRef = @{ Entity = $entity } }; Property = $prop } }
                  Right = @{ Literal = @{ Value = "'$val'" } } } } }) } }
}
$statusPoints = @(
    (DataPoint $T 'PatchingStatus' 'Compliant'     $cGreen),
    (DataPoint $T 'PatchingStatus' 'Non-Compliant' $cRed),
    (DataPoint $T 'PatchingStatus' 'Unknown'       $cGrey)
)

$script:z = 0
function Visual {
    param(
        [string]$Type, [double]$X, [double]$Y, [double]$W, [double]$Hh,
        $Projections = $null, $Selects = $null, $From = $null, $OrderBy = $null,
        $Objects = $null, [string]$Title = $null, [bool]$Card = $true
    )
    $script:z += 1000
    $vc = [ordered]@{}
    if ($Title) { $vc.title = @(@{ properties = @{ show = (L 'true'); text = (Txt $Title); fontColor = (Solid $cInk); fontSize = (L '12D') } }) }
    if ($Card)  {
        $vc.background = @(@{ properties = @{ show = (L 'true'); color = (Solid '#FFFFFF'); transparency = (L '0D') } })
        $vc.border     = @(@{ properties = @{ show = (L 'true'); color = (Solid '#E1DFDD'); radius = (L '4D') } })
    }
    $sv = [ordered]@{ visualType = $Type }
    if ($Projections) { $sv.projections = $Projections }
    if ($Selects) {
        $pq = [ordered]@{ Version = 2; From = $From; Select = $Selects }
        if ($OrderBy) { $pq.OrderBy = $OrderBy }
        $sv.prototypeQuery = $pq
    }
    $sv.drillFilterOtherVisuals = $true
    if ($Objects) { $sv.objects = $Objects }
    $sv.vcObjects = $vc
    $cfg = [ordered]@{
        name = (Id20)
        layouts = @(@{ id = 0; position = [ordered]@{ x = $X; y = $Y; z = $script:z; width = $W; height = $Hh; tabOrder = $script:z } })
        singleVisual = $sv
    }
    [ordered]@{ x = $X; y = $Y; z = $script:z; width = $W; height = $Hh; config = (J $cfg); filters = '[]'; tabOrder = $script:z }
}

$fromT = @(@{ Name = 'i'; Entity = $T; Type = 0 })
$fromH = @(@{ Name = 'h'; Entity = $H; Type = 0 })
function Ref($entity, $prop) { "$entity.$prop" }
function OrderMeasDesc($alias, $prop) { @(@{ Direction = 2; Expression = @{ Measure = @{ Expression = @{ SourceRef = @{ Source = $alias } }; Property = $prop } } }) }
function OrderColAsc($alias, $prop)   { @(@{ Direction = 1; Expression = @{ Column  = @{ Expression = @{ SourceRef = @{ Source = $alias } }; Property = $prop } } }) }
function OrderColDesc($alias, $prop)  { @(@{ Direction = 2; Expression = @{ Column  = @{ Expression = @{ SourceRef = @{ Source = $alias } }; Property = $prop } } }) }

function TextBox($x, $y, $w, $h, $text, $size, $color, [bool]$bold = $true) {
    $script:z += 1000
    $run = @{ value = $text; textStyle = @{ fontSize = $size; color = $color } }
    if ($bold) { $run.textStyle.fontWeight = 'bold' }
    $cfg = [ordered]@{
        name = (Id20)
        layouts = @(@{ id = 0; position = [ordered]@{ x = $x; y = $y; z = $script:z; width = $w; height = $h; tabOrder = $script:z } })
        singleVisual = [ordered]@{
            visualType = 'textbox'
            drillFilterOtherVisuals = $true
            objects = @{ general = @(@{ properties = @{ paragraphs = @(@{ textRuns = @($run) }) } }) }
        }
    }
    [ordered]@{ x = $x; y = $y; z = $script:z; width = $w; height = $h; config = (J $cfg); filters = '[]'; tabOrder = $script:z }
}

function KpiCard($x, $title, $measure, $color) {
    Visual -Type 'card' -X $x -Y 64 -W 236 -Hh 84 -Title $title `
        -Projections @{ Values = @(@{ queryRef = (Ref $T $measure) }) } `
        -Selects @((SelMeas 'i' $T $measure)) -From $fromT `
        -Objects @{ labels = @(@{ properties = @{ color = (Solid $color); fontSize = (L '28D') } }); categoryLabels = @(@{ properties = @{ show = (L 'false') } }) }
}

function Slicer($x, $w, $prop, $title) {
    Visual -Type 'slicer' -X $x -Y 12 -W $w -Hh 56 -Title $title `
        -Projections @{ Values = @(@{ queryRef = (Ref $T $prop); active = $true }) } `
        -Selects @((SelCol 'i' $T $prop)) -From $fromT -OrderBy (OrderColAsc 'i' $prop) `
        -Objects @{ data = @(@{ properties = @{ mode = (L "'Dropdown'") } }); header = @(@{ properties = @{ show = (L 'false') } }) }
}

function TableVisual($x, $y, $w, $h, $title, $cols, $meas, $order) {
    $selects = @(); $proj = @()
    foreach ($c in $cols) { $selects += , (SelCol 'i' $T $c);  $proj += , @{ queryRef = (Ref $T $c) } }
    foreach ($m in $meas) { $selects += , (SelMeas 'i' $T $m); $proj += , @{ queryRef = (Ref $T $m) } }
    Visual -Type 'tableEx' -X $x -Y $y -W $w -Hh $h -Title $title `
        -Projections @{ Values = $proj } -Selects $selects -From $fromT -OrderBy $order `
        -Objects @{ grid = @(@{ properties = @{ gridVertical = (L 'false'); rowPadding = (L '3D') } }) }
}

# ---------------- Page 1 : Overview ----------------
$p1 = @()
$p1 += TextBox 20 10 760 46 'Windows Update compliance' '24pt' $cInk
$p1 += Visual -Type 'card' -X 1000 -Y 12 -W 260 -Hh 46 -Card $false `
        -Projections @{ Values = @(@{ queryRef = (Ref $T 'Report Date') }) } `
        -Selects @((SelMeas 'i' $T 'Report Date')) -From $fromT `
        -Objects @{ labels = @(@{ properties = @{ color = (Solid $cInk); fontSize = (L '14D') } }); categoryLabels = @(@{ properties = @{ show = (L 'true'); color = (Solid $cGrey); fontSize = (L '9D') } }) }
$p1 += KpiCard 20   'Windows devices'            'Total Devices'         $cInk
$p1 += KpiCard 271  'Compliance rate'            'Compliance %'          $cBlue
$p1 += KpiCard 522  'Compliant'                  'Compliant Devices'     $cGreen
$p1 += KpiCard 773  'Non-compliant'              'Non-Compliant Devices' $cRed
$p1 += KpiCard 1024 'Not synced recently (stale)' 'Stale Devices'        $cAmber

$p1 += Visual -Type 'donutChart' -X 20 -Y 162 -W 300 -Hh 262 -Title 'Compliance status' `
        -Projections @{ Category = @(@{ queryRef = (Ref $T 'PatchingStatus'); active = $true }); Y = @(@{ queryRef = (Ref $T 'Total Devices') }) } `
        -Selects @((SelCol 'i' $T 'PatchingStatus'), (SelMeas 'i' $T 'Total Devices')) -From $fromT `
        -Objects @{ dataPoint = $statusPoints; legend = @(@{ properties = @{ show = (L 'true'); position = (L "'Bottom'") } }); labels = @(@{ properties = @{ labelStyle = (L "'Percent of total'") } }) }

$p1 += Visual -Type 'hundredPercentStackedColumnChart' -X 335 -Y 162 -W 500 -Hh 262 -Title 'Compliance by OS version' `
        -Projections @{ Category = @(@{ queryRef = (Ref $T 'OSVersion'); active = $true }); Series = @(@{ queryRef = (Ref $T 'PatchingStatus') }); Y = @(@{ queryRef = (Ref $T 'Total Devices') }) } `
        -Selects @((SelCol 'i' $T 'OSVersion'), (SelCol 'i' $T 'PatchingStatus'), (SelMeas 'i' $T 'Total Devices')) -From $fromT -OrderBy (OrderColAsc 'i' 'OSVersion') `
        -Objects @{ dataPoint = $statusPoints; legend = @(@{ properties = @{ show = (L 'true'); position = (L "'Bottom'") } }); valueAxis = @(@{ properties = @{ show = (L 'false') } }) }

$p1 += Visual -Type 'lineChart' -X 850 -Y 162 -W 410 -Hh 262 -Title 'Compliance trend' `
        -Projections @{ Category = @(@{ queryRef = (Ref $H 'Date'); active = $true }); Y = @(@{ queryRef = (Ref $H 'History Compliance %') }) } `
        -Selects @((SelCol 'h' $H 'Date'), (SelMeas 'h' $H 'History Compliance %')) -From $fromH -OrderBy (OrderColAsc 'h' 'Date') `
        -Objects @{ dataPoint = @(@{ properties = @{ fill = (Solid $cBlue) } }); categoryAxis = @(@{ properties = @{ axisType = (L "'Categorical'") } }); valueAxis = @(@{ properties = @{ start = (L '0D'); end = (L '1D') } }) }

$p1 += Visual -Type 'clusteredBarChart' -X 20 -Y 438 -W 600 -Hh 272 -Title 'Non-compliant devices by model' `
        -Projections @{ Category = @(@{ queryRef = (Ref $T 'Model'); active = $true }); Y = @(@{ queryRef = (Ref $T 'Non-Compliant Devices') }) } `
        -Selects @((SelCol 'i' $T 'Model'), (SelMeas 'i' $T 'Non-Compliant Devices')) -From $fromT -OrderBy (OrderMeasDesc 'i' 'Non-Compliant Devices') `
        -Objects @{ dataPoint = @(@{ properties = @{ fill = (Solid $cRed) } }); labels = @(@{ properties = @{ show = (L 'true') } }) }

$p1 += TableVisual 635 438 625 272 'Updates to deploy' @('RequiredKB', 'OSVersion', 'RequiredBuild') @('Devices To Patch') (OrderMeasDesc 'i' 'Devices To Patch')

# ---------------- Page 2 : Devices ----------------
$script:z = 0
$p2 = @()
$p2 += Slicer 20  230 'OSVersion'      'OS version'
$p2 += Slicer 265 200 'PatchingStatus' 'Status'
$p2 += Slicer 480 180 'SyncState'      'Sync state'
$p2 += Slicer 675 280 'Model'          'Model'
$p2 += Slicer 970 290 'DeviceName'     'Device (search)'
$p2 += TableVisual 20 80 1240 630 'Devices' `
        @('DeviceName', 'PrimaryUserUPN', 'Model', 'OSVersion', 'OSBuild', 'InstalledKB', 'InstalledPatchAgeDays', 'MissingUpdates', 'RequiredKB', 'PatchingStatus', 'DaysSinceSync', 'FreeStorageGB') `
        @() (OrderColDesc 'i' 'MissingUpdates')

function Section($display, $ordinal, $containers) {
    [ordered]@{
        id = $ordinal; name = (Id20); displayName = $display; filters = '[]'; ordinal = $ordinal
        visualContainers = $containers
        config = (J @{ objects = @{ background = @(@{ properties = @{ color = (Solid '#F3F2F1'); transparency = (L '0D') } }) } })
        displayOption = 1; width = 1280; height = 720
    }
}

$layout = [ordered]@{
    id = 0
    resourcePackages = @(@{ resourcePackage = [ordered]@{ name = 'SharedResources'; type = 2; items = @(@{ type = 202; path = 'BaseThemes/CY24SU08.json'; name = 'CY24SU08' }); disabled = $false } })
    sections = @( (Section 'Overview' 0 $p1), (Section 'Devices' 1 $p2) )
    config = (J @{
        version = '5.57'
        themeCollection = @{ baseTheme = @{ name = 'CY24SU08'; version = '5.58'; type = 2 } }
        activeSectionIndex = 0
        defaultDrillFilterOtherVisuals = $true
        linguisticSchemaSyncVersion = 2
        settings = @{ useNewFilterPaneExperience = $true; allowChangeFilterTypes = $true; useStylableVisualContainerHeader = $true; queryLimitOption = 6; exportDataMode = 1; useDefaultAggregateDisplayName = $true; useEnhancedTooltips = $true }
    })
    layoutOptimization = 0
}

$diagram = @{
    version = '1.1.0'
    diagrams = @(@{
        ordinal = 0; scrollPosition = @{ x = 0; y = 0 }
        nodes = @(
            @{ location = @{ x = 0; y = 0 };   nodeIndex = $T; nodeLineageTag = $model.model.tables[0].lineageTag; size = @{ height = 300; width = 234 }; zIndex = 0 },
            @{ location = @{ x = 300; y = 0 }; nodeIndex = $H; nodeLineageTag = $model.model.tables[1].lineageTag; size = @{ height = 220; width = 234 }; zIndex = 1 }
        )
        name = 'All tables'; zoomValue = 100; pinKeyFieldsToTop = $false; showExtraHeaderInfo = $false; hideKeyFieldsWhenCollapsed = $false; tablesLocked = $false
    })
    selectedDiagram = 'All tables'; defaultDiagram = 'All tables'
}
$metadata = @{ Version = 5; AutoCreatedRelationships = @(); FileDescription = 'Windows Update Compliance Report v2'; CreatedFrom = 'OnPrem'; CreatedFromRelease = '2025.01' }

# ============================================================================
# 3. PACKAGE
# ============================================================================
Copy-Item $SourcePbit $OutPbit -Force
$zip = [IO.Compression.ZipFile]::Open($OutPbit, 'Update')
try {
    $u16 = New-Object Text.UnicodeEncoding($false, $false)
    function Put($name, [string]$text, $enc) {
        $e = $zip.GetEntry($name); if ($e) { $e.Delete() }
        $n = $zip.CreateEntry($name)
        $bytes = $enc.GetBytes($text)
        $s = $n.Open(); $s.Write($bytes, 0, $bytes.Length); $s.Dispose()
    }
    Put 'DataModelSchema' (J $model)    $u16
    Put 'Report/Layout'   (J $layout)   $u16
    Put 'DiagramLayout'   (J $diagram)  $u16
    Put 'Metadata'        (J $metadata) $u16

    @($zip.Entries | Where-Object { $_.FullName -like 'Report/CustomVisuals/*' -or $_.FullName -eq 'SecurityBindings' }) | ForEach-Object { $_.Delete() }

    # [Content_Types].xml: drop the SecurityBindings override
    $e = $zip.GetEntry('[Content_Types].xml')
    $sr = New-Object IO.StreamReader($e.Open()); $xml = $sr.ReadToEnd(); $sr.Dispose()
    $xml = $xml -replace '<Override PartName="/SecurityBindings" ContentType="" />', ''
    Put '[Content_Types].xml' $xml (New-Object Text.UTF8Encoding($false))
}
finally { $zip.Dispose() }
Write-Host "Written $OutPbit"
