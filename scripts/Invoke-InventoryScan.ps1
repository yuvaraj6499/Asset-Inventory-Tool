[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $RequestPath,

    [Parameter(Mandatory)]
    [string] $StatePath,

    [Parameter(Mandatory)]
    [string] $OutputPath,

    [Parameter(Mandatory)]
    [string] $CsvPath,

    [Parameter(Mandatory)]
    [string] $LogPath,

    [Parameter(Mandatory)]
    [string] $HtmlPath,

    [Parameter(Mandatory)]
    [string] $ExcelPath,

    [Parameter(Mandatory)]
    [int] $MaxParallel,

    [Parameter(Mandatory)]
    [int] $OperationTimeoutSeconds,

    [Parameter(Mandatory)]
    [int] $ConnectionTimeoutSeconds,

    [Parameter(Mandatory)]
    [string] $WorkerPath
)

$ErrorActionPreference = 'Stop'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-JsonFile {
    param([Parameter(Mandatory)] $Path, [Parameter(Mandatory)] $Data)
    $tempPath = "$Path.tmp"
    $json = $Data | ConvertTo-Json -Depth 20
    [System.IO.File]::WriteAllText($tempPath, $json, $utf8NoBom)
    Move-Item -LiteralPath $tempPath -Destination $Path -Force
}

function Add-Log {
    param([string] $Message)
    $line = '{0:u} {1}' -f (Get-Date).ToUniversalTime(), $Message
    [System.IO.File]::AppendAllText($LogPath, "$line`r`n", $utf8NoBom)
}

function ConvertTo-HtmlReport {
    param([object[]] $Records, [string] $Path)
    $rows = foreach ($record in $Records) {
        $cells = @(
            $record.ComputerName,
            $(if ($record.Category) { $record.Category } else { 'Application Inventory' }),
            $(if ($record.ItemName) { $record.ItemName } else { $record.ApplicationName }),
            $(if ($record.Metric) { $record.Metric } else { 'Installed Application' }),
            $(if ($record.Value) { $record.Value } else { $record.Version }),
            $(if ($record.Unit) { $record.Unit } else { '' }),
            $record.Status,
            $record.Error
        )
        $encodedCells = $cells | ForEach-Object {
            [System.Net.WebUtility]::HtmlEncode([string]$_)
        }
        '<tr><td>{0}</td></tr>' -f ($encodedCells -join '</td><td>')
    }
    $html = @"
<!doctype html><html><head><meta charset="utf-8"><title>Windows IT Inventory Report</title>
<style>body{font-family:Segoe UI,Arial;margin:30px;color:#1b2838}h1{color:#102a43}table{border-collapse:collapse;width:100%;font-size:13px}th,td{border:1px solid #dce4ed;padding:8px;text-align:left}th{background:#102a43;color:white}tr:nth-child(even){background:#f6f8fb}</style>
</head><body><h1>Windows IT Inventory Report</h1><p>Generated: $([DateTime]::UtcNow.ToString('o'))</p>
<table><thead><tr><th>Computer</th><th>Category</th><th>Item</th><th>Metric</th><th>Value</th><th>Unit</th><th>Status</th><th>Error</th></tr></thead><tbody>$($rows -join '')</tbody></table></body></html>
"@
    [System.IO.File]::WriteAllText($Path, $html, $utf8NoBom)
}

function ConvertTo-ExcelReport {
    param([object[]] $Records, [string] $Path)

    function ConvertTo-XmlText {
        param($Value)
        [System.Security.SecurityElement]::Escape([string]$Value)
    }

    function New-Worksheet {
        param([string] $Name, [object[]] $Rows)
        $worksheetName = $Name -replace '[\\/?*\[\]:]', ' '
        $worksheetName = $worksheetName.Trim()
        if ($worksheetName.Length -gt 31) { $worksheetName = $worksheetName.Substring(0, 31) }
        $tableRows = foreach ($record in $Rows) {
            $values = @(
                $record.ComputerName,
                $(if ($record.Category) { $record.Category } else { 'Application Inventory' }),
                $(if ($record.ItemName) { $record.ItemName } else { $record.ApplicationName }),
                $(if ($record.Metric) { $record.Metric } else { 'Installed Application' }),
                $(if ($record.Value) { $record.Value } else { $record.Version }),
                $(if ($record.Unit) { $record.Unit } else { '' }),
                $record.Status,
                $record.Error
            )
            $cells = foreach ($value in $values) {
                '<Cell><Data ss:Type="String">{0}</Data></Cell>' -f (ConvertTo-XmlText $value)
            }
            '<Row>{0}</Row>' -f ($cells -join '')
        }
        $headers = @('Computer', 'Category', 'Item', 'Metric', 'Value', 'Unit', 'Status', 'Error') |
            ForEach-Object { '<Cell ss:StyleID="Header"><Data ss:Type="String">{0}</Data></Cell>' -f (ConvertTo-XmlText $_) }
        @"
  <Worksheet ss:Name="$(ConvertTo-XmlText $worksheetName)">
   <Table>
    <Row>$($headers -join '')</Row>
    $($tableRows -join [Environment]::NewLine)
   </Table>
  </Worksheet>
"@
    }

    $summaryRows = @(
        $Records | Group-Object ComputerName | ForEach-Object {
            [pscustomobject]@{
                ComputerName = $_.Name
                Category = 'Summary'
                ItemName = 'Inventory'
                Metric = 'Record Count'
                Value = $_.Count
                Unit = 'Records'
                Status = if (@($_.Group | Where-Object { $_.Status -match 'Failed|Denied|Unavailable' }).Count) { 'Completed with issues' } else { 'Completed' }
                Error = ''
            }
        }
    )
    $worksheets = @((New-Worksheet -Name 'Summary' -Rows $summaryRows))
    foreach ($category in ($Records | Group-Object {
        if ($_.Category) { $_.Category } else { 'Application Inventory' }
    })) {
        $worksheets += New-Worksheet -Name $category.Name -Rows $category.Group
    }
    $workbook = @"
<?xml version="1.0"?>
<?mso-application progid="Excel.Sheet"?>
<Workbook xmlns="urn:schemas-microsoft-com:office:spreadsheet"
 xmlns:o="urn:schemas-microsoft-com:office:office"
 xmlns:x="urn:schemas-microsoft-com:office:excel"
 xmlns:ss="urn:schemas-microsoft-com:office:spreadsheet">
 <Styles>
  <Style ss:ID="Default" ss:Name="Normal"><Alignment ss:Vertical="Bottom"/></Style>
  <Style ss:ID="Header"><Font ss:Bold="1" ss:Color="#FFFFFF"/><Interior ss:Color="#102A43" ss:Pattern="Solid"/></Style>
 </Styles>
 $($worksheets -join [Environment]::NewLine)
</Workbook>
"@
    [System.IO.File]::WriteAllText($Path, $workbook, $utf8NoBom)
}

$request = Get-Content -LiteralPath $RequestPath -Raw | ConvertFrom-Json
$computers = @($request.computers)
$profiles = @($request.profiles)
$results = [System.Collections.Generic.List[object]]::new()
$cancelRequested = $false
$completed = 0
$successful = 0
$failed = 0
$nextIndex = 0
$runspaces = @()
$startedAt = (Get-Date).ToUniversalTime().ToString('o')

$state = [ordered]@{
    id = $request.id
    status = 'Running'
    startedAt = $startedAt
    finishedAt = $null
    total = $computers.Count
    completed = 0
    successful = 0
    failed = 0
    currentComputers = @()
    reportJson = $OutputPath
    reportCsv = $CsvPath
    error = $null
    results = @()
}
Write-JsonFile -Path $StatePath -Data $state
Add-Log "Scan started for $($computers.Count) computer(s)."
Add-Log "Selected $($profiles.Count) application profile(s): $(@($profiles | ForEach-Object { $_.displayName }) -join ', ')."
Add-Log "Selected modules: $(@($request.modules) -join ', ')."

$pool = [runspacefactory]::CreateRunspacePool(1, [Math]::Max(1, $MaxParallel))
$pool.Open()

function Start-NextRunspace {
    $computer = [string]$computers[$script:nextIndex]
    $script:nextIndex++

    $powerShell = [powershell]::Create()
    $powerShell.RunspacePool = $pool
    [void]$powerShell.AddCommand($WorkerPath)
    [void]$powerShell.AddParameter('ComputerName', $computer)
    [void]$powerShell.AddParameter('Profiles', $profiles)
    [void]$powerShell.AddParameter('OperationTimeoutSeconds', $OperationTimeoutSeconds)
    [void]$powerShell.AddParameter('ConnectionTimeoutSeconds', $ConnectionTimeoutSeconds)
    [void]$powerShell.AddParameter('SelectedModules', [string[]]@($request.modules))
    [void]$powerShell.AddParameter('ServiceNames', [string[]]@($request.serviceNames))
    if ($request.allInstalled) {
        [void]$powerShell.AddParameter('AllInstalled', $true)
    }
    if ($request.findSimilar) {
        [void]$powerShell.AddParameter('FindSimilar', $true)
    }

    $asyncResult = $powerShell.BeginInvoke()
    $script:runspaces += [pscustomobject]@{
        ComputerName = $computer
        PowerShell = $powerShell
        AsyncResult = $asyncResult
    }
}

try {
    while ($nextIndex -lt $computers.Count -and $runspaces.Count -lt $MaxParallel) {
        Start-NextRunspace
    }

    while ($runspaces.Count -gt 0) {
        if (Test-Path -LiteralPath (Join-Path (Split-Path $StatePath -Parent) 'cancel')) {
            $cancelRequested = $true
            foreach ($item in $runspaces) {
                try { $item.PowerShell.Stop() } catch {}
                $item.PowerShell.Dispose()
            }
            $runspaces = @()
            Add-Log 'Cancellation requested; remaining work was stopped.'
            break
        }

        $finished = @($runspaces | Where-Object { $_.AsyncResult.IsCompleted })
        foreach ($item in $finished) {
            try {
                $computerResults = @($item.PowerShell.EndInvoke($item.AsyncResult))
                if ($computerResults.Count -eq 0) {
                    throw 'The remote worker returned no inventory records.'
                }
                $results.AddRange([object[]]$computerResults)
                if (@($computerResults | Where-Object {
                    $_.Status -in @('Information Unavailable', 'Access Denied', 'Connection Failed', 'Query Failed')
                }).Count -gt 0) {
                    $failed++
                    Add-Log "Failed or partially failed: $($item.ComputerName)."
                } else {
                    $successful++
                    Add-Log "Completed: $($item.ComputerName)."
                }
            } catch {
                $failed++
                $errorText = $_.Exception.Message
                Add-Log "Worker failed for $($item.ComputerName): $errorText"
                foreach ($profile in $profiles) {
                    $results.Add([pscustomobject]@{
                        ComputerName = $item.ComputerName
                        CollectedAt = (Get-Date).ToUniversalTime().ToString('o')
                        ProfileId = [string]$profile.id
                        RequestedName = [string]$profile.displayName
                        ApplicationName = ''
                        Version = ''
                        Publisher = ''
                        InstallDate = ''
                        Architecture = ''
                        RegistryPath = ''
                        Status = 'Query Failed'
                        Error = $errorText
                    })
                }
            } finally {
                $item.PowerShell.Dispose()
            }

            $completed++
        }

        if ($finished.Count -gt 0) {
            $runspaces = @($runspaces | Where-Object { -not $_.AsyncResult.IsCompleted })
            while (-not $cancelRequested -and $nextIndex -lt $computers.Count -and $runspaces.Count -lt $MaxParallel) {
                Start-NextRunspace
            }
            $state.status = 'Running'
            $state.completed = $completed
            $state.successful = $successful
            $state.failed = $failed
            $state.currentComputers = @($runspaces.ComputerName)
            $state.results = @($results)
            Write-JsonFile -Path $StatePath -Data $state
        }

        if ($runspaces.Count -gt 0) {
            Start-Sleep -Milliseconds 250
        }
    }

    $finalResults = @($results)
    $report = [ordered]@{
        id = $request.id
        startedAt = $startedAt
        finishedAt = (Get-Date).ToUniversalTime().ToString('o')
        status = if ($cancelRequested) { 'Cancelled' } else { 'Completed' }
        totalComputers = $computers.Count
        completedComputers = $completed
        results = $finalResults
    }
    Write-JsonFile -Path $OutputPath -Data $report

    $state.status = $report.status
    $state.finishedAt = $report.finishedAt
    $state.completed = $completed
    $state.successful = $successful
    $state.failed = $failed
    $state.currentComputers = @()
    $state.results = @($finalResults)
    Write-JsonFile -Path $StatePath -Data $state
    Add-Log "Scan finished with status $($report.status)."
} catch {
    $state.status = 'Failed'
    $state.finishedAt = (Get-Date).ToUniversalTime().ToString('o')
    $state.error = $_.Exception.Message
    Write-JsonFile -Path $StatePath -Data $state
    Add-Log "Scan engine failed: $($_.Exception.ToString())"
    throw
} finally {
    foreach ($item in $runspaces) {
        try { $item.PowerShell.Dispose() } catch {}
    }
    $pool.Close()
    $pool.Dispose()
}
