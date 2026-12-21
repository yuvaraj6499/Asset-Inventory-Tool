#Requires -Version 5.1
[CmdletBinding()]
param(
    [int] $Port,
    [switch] $NoBrowser
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$settingsPath = Join-Path $root 'config\settings.json'
$settings = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json
if ($Port -le 0) {
    $Port = [int]$settings.server.port
}

$applicationPath = Join-Path $root 'config\applications.json'
$modulePath = Join-Path $root 'config\modules.json'
$workerPath = Join-Path $root 'scripts\Get-ComputerInventory.ps1'
$enginePath = Join-Path $root 'scripts\Invoke-InventoryScan.ps1'
$webPath = Join-Path $root 'web'
$runtimePath = Join-Path $root '.runtime'
$outputPath = Join-Path $root ([string]$settings.scan.outputDirectory)
$null = New-Item -Path $runtimePath -ItemType Directory -Force
$null = New-Item -Path $outputPath -ItemType Directory -Force

$listener = New-Object System.Net.HttpListener
$prefix = "http://$($settings.server.host):$Port/"
$listener.Prefixes.Add($prefix)

$jobs = @{}
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Send-JsonResponse {
    param(
        [Parameter(Mandatory)]
        [System.Net.HttpListenerContext] $Context,

        [Parameter(Mandatory)]
        $Object,

        [int] $StatusCode = 200
    )

    $bytes = $utf8NoBom.GetBytes(($Object | ConvertTo-Json -Depth 30))
    $Context.Response.StatusCode = $StatusCode
    $Context.Response.ContentType = 'application/json; charset=utf-8'
    $Context.Response.ContentLength64 = $bytes.Length
    $Context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Context.Response.OutputStream.Close()
}

function Send-TextResponse {
    param(
        [Parameter(Mandatory)]
        [System.Net.HttpListenerContext] $Context,

        [Parameter(Mandatory)]
        [string] $Text,

        [string] $ContentType = 'text/plain; charset=utf-8',

        [int] $StatusCode = 200
    )

    $bytes = $utf8NoBom.GetBytes($Text)
    $Context.Response.StatusCode = $StatusCode
    $Context.Response.ContentType = $ContentType
    $Context.Response.ContentLength64 = $bytes.Length
    $Context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Context.Response.OutputStream.Close()
}

function Read-JsonRequest {
    param([System.Net.HttpListenerRequest] $Request)

    $reader = New-Object System.IO.StreamReader($Request.InputStream, $Request.ContentEncoding)
    try {
        $body = $reader.ReadToEnd()
    } finally {
        $reader.Dispose()
    }

    if ([string]::IsNullOrWhiteSpace($body)) {
        throw 'The request body is empty.'
    }
    $body | ConvertFrom-Json
}

function Get-NormalizedComputers {
    param([object[]] $Computers)

    $seen = @{}
    foreach ($value in @($Computers)) {
        $computer = ([string]$value).Trim()
        if ([string]::IsNullOrWhiteSpace($computer)) {
            continue
        }
        if ($computer.Length -gt 253 -or $computer -notmatch '^[A-Za-z0-9](?:[A-Za-z0-9._-]{0,251}[A-Za-z0-9])?$') {
            throw "Invalid computer name: $computer"
        }
        $key = $computer.ToUpperInvariant()
        if (-not $seen.ContainsKey($key)) {
            $seen[$key] = $computer
        }
    }
    @($seen.Values)
}

function Get-SafeReportPath {
    param([string] $FileName)

    if ([string]::IsNullOrWhiteSpace($FileName) -or $FileName -match '[\\/:]') {
        return $null
    }
    if ($FileName -notmatch '\.(csv|json|html|xls)$') {
        return $null
    }
    $candidate = Join-Path $outputPath $FileName
    $resolvedRoot = [System.IO.Path]::GetFullPath($outputPath).TrimEnd('\')
    $resolvedCandidate = [System.IO.Path]::GetFullPath($candidate)
    if (-not $resolvedCandidate.StartsWith("$resolvedRoot\", [StringComparison]::OrdinalIgnoreCase)) {
        return $null
    }
    $resolvedCandidate
}

function Stop-ScanJobs {
    foreach ($entry in $jobs.Values) {
        if ($entry.Job -and $entry.Job.State -eq 'Running') {
            Stop-Job -Job $entry.Job -Force
        }
        if ($entry.Job) {
            Remove-Job -Job $entry.Job -Force
        }
    }
}

function Export-InventoryReport {
    param(
        [object[]] $Records,
        [string] $Format,
        [string] $BaseName
    )

    $path = Join-Path $outputPath "$BaseName.$Format"
    if ($Format -eq 'csv') {
        $Records | Export-Csv -LiteralPath $path -NoTypeInformation -Encoding UTF8
        return $path
    }

    $rows = foreach ($record in $Records) {
                $values = @(
                    $record.ComputerName,
                    $(if ($record.Category) { $record.Category } else { 'Application Inventory' }),
                    $(if ($record.ApplicationName) { $record.ApplicationName } else { $record.ItemName }),
                    $record.Metric,
                    $(if ($record.Version) { $record.Version } else { $record.Value }),
                    $(if ($record.Publisher) { $record.Publisher } else { $record.Unit }),
                    $record.InstallDate,
                    $record.Status,
                    $record.Error
                )
                if ($Format -eq 'html') {
                    $cells = $values | ForEach-Object { [System.Net.WebUtility]::HtmlEncode([string]$_) }
                    '<tr><td>{0}</td></tr>' -f ($cells -join '</td><td>')
                } else {
                    $cells = $values | ForEach-Object {
                        '<Cell><Data ss:Type="String">{0}</Data></Cell>' -f ([System.Security.SecurityElement]::Escape([string]$_))
                    }
                    '<Row>{0}</Row>' -f ($cells -join '')
                }
    }

    if ($Format -eq 'html') {
        $html = @"
<!doctype html><html><head><meta charset="utf-8"><title>Windows IT Inventory</title>
<style>body{font-family:Segoe UI,Arial;margin:24px}table{border-collapse:collapse;width:100%;font-size:13px}th,td{border:1px solid #dce4ed;padding:8px;text-align:left}th{background:#102a43;color:#fff}</style></head>
<body><h1>Windows IT Inventory</h1><table><thead><tr><th>Computer</th><th>Category</th><th>Item</th><th>Metric</th><th>Version / Value</th><th>Publisher / Unit</th><th>Installed date</th><th>Status</th><th>Action / Error</th></tr></thead><tbody>$($rows -join '')</tbody></table></body></html>
"@
        [System.IO.File]::WriteAllText($path, $html, $utf8NoBom)
        return $path
    }

    $xml = @"
<?xml version="1.0"?>
<?mso-application progid="Excel.Sheet"?>
<Workbook xmlns="urn:schemas-microsoft-com:office:spreadsheet" xmlns:ss="urn:schemas-microsoft-com:office:spreadsheet">
 <Styles><Style ss:ID="Header"><Font ss:Bold="1" ss:Color="#FFFFFF"/><Interior ss:Color="#102A43" ss:Pattern="Solid"/></Style></Styles>
 <Worksheet ss:Name="Inventory"><Table><Row>
  <Cell ss:StyleID="Header"><Data ss:Type="String">Computer</Data></Cell>
  <Cell ss:StyleID="Header"><Data ss:Type="String">Category</Data></Cell>
  <Cell ss:StyleID="Header"><Data ss:Type="String">Item</Data></Cell>
  <Cell ss:StyleID="Header"><Data ss:Type="String">Metric</Data></Cell>
  <Cell ss:StyleID="Header"><Data ss:Type="String">Version / Value</Data></Cell>
  <Cell ss:StyleID="Header"><Data ss:Type="String">Publisher / Unit</Data></Cell>
  <Cell ss:StyleID="Header"><Data ss:Type="String">Installed date</Data></Cell>
  <Cell ss:StyleID="Header"><Data ss:Type="String">Status</Data></Cell>
  <Cell ss:StyleID="Header"><Data ss:Type="String">Action / Error</Data></Cell>
 </Row>$($rows -join '')</Table></Worksheet>
</Workbook>
"@
    [System.IO.File]::WriteAllText($path, $xml, $utf8NoBom)
    $path
}

try {
    $listener.Start()
} catch {
    throw "Could not start the local web service at $prefix. $($_.Exception.Message). No URL reservation or system configuration was changed."
}

Write-Host ''
Write-Host 'Windows IT Inventory Tool is running.' -ForegroundColor Green
Write-Host "Open: $prefix" -ForegroundColor Cyan
Write-Host 'The service listens on the local computer only. Press Ctrl+C to stop.' -ForegroundColor Yellow
Write-Host ''

if (-not $NoBrowser) {
    Start-Process $prefix
}

try {
    while ($listener.IsListening) {
        $context = $listener.GetContext()
        try {
            $origin = $context.Request.Headers['Origin']
            if ($origin -and $origin -notmatch "^http://$([regex]::Escape([string]$settings.server.host)):$Port$") {
                Send-JsonResponse -Context $context -Object @{ error = 'Cross-origin requests are not allowed.' } -StatusCode 403
                continue
            }

            $path = $context.Request.Url.AbsolutePath
            $method = $context.Request.HttpMethod

            if ($method -eq 'GET' -and ($path -eq '/' -or $path -eq '/index.html')) {
                Send-TextResponse -Context $context -Text (Get-Content (Join-Path $webPath 'index.html') -Raw -Encoding UTF8) -ContentType 'text/html; charset=utf-8'
                continue
            }

            if ($method -eq 'GET' -and $path -match '^/assets/(?<file>[^/]+)$') {
                $fileName = $Matches.file
                $assetPath = Join-Path $webPath $fileName
                if (-not (Test-Path -LiteralPath $assetPath -PathType Leaf)) {
                    Send-JsonResponse -Context $context -Object @{ error = 'Not found.' } -StatusCode 404
                    continue
                }
                $contentType = switch ([System.IO.Path]::GetExtension($fileName).ToLowerInvariant()) {
                    '.css' { 'text/css; charset=utf-8' }
                    '.js' { 'application/javascript; charset=utf-8' }
                    default { 'application/octet-stream' }
                }
                Send-TextResponse -Context $context -Text (Get-Content -LiteralPath $assetPath -Raw -Encoding UTF8) -ContentType $contentType
                continue
            }

            if ($method -eq 'GET' -and $path -eq '/api/settings') {
                $settingsOut = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json
                Send-JsonResponse -Context $context -Object $settingsOut
                continue
            }

            if ($method -eq 'GET' -and $path -eq '/api/applications') {
                $configuration = Get-Content -LiteralPath $applicationPath -Raw | ConvertFrom-Json
                Send-JsonResponse -Context $context -Object $configuration
                continue
            }

            if ($method -eq 'GET' -and $path -eq '/api/modules') {
                Send-JsonResponse -Context $context -Object (Get-Content -LiteralPath $modulePath -Raw | ConvertFrom-Json)
                continue
            }

            if ($method -eq 'POST' -and $path -eq '/api/scans') {
                $request = Read-JsonRequest $context.Request
                $computers = @(Get-NormalizedComputers -Computers @($request.computers))
                if ($computers.Count -eq 0) {
                    throw 'At least one computer name is required.'
                }

                $applicationConfiguration = Get-Content -LiteralPath $applicationPath -Raw | ConvertFrom-Json
                $selectedProfiles = @(
                    foreach ($selectedId in @($request.applicationIds)) {
                        $applicationConfiguration.applications | Where-Object { $_.id -eq [string]$selectedId }
                    }
                )
                $selectedProfiles += @($request.customApplications)
                $selectedModules = @($request.modules | ForEach-Object { [string]$_ })
                if ($selectedModules.Count -eq 0) {
                    throw 'Select at least one inventory module.'
                }
                if ($selectedModules -contains 'applications' -and $selectedProfiles.Count -eq 0 -and -not $request.allInstalled) {
                    throw 'Select at least one application or choose all installed applications.'
                }

                foreach ($profile in $selectedProfiles) {
                    if ([string]::IsNullOrWhiteSpace([string]$profile.displayName)) {
                        throw 'Every application profile requires a display name.'
                    }
                    if (@($profile.names).Count -eq 0) {
                        $profile.names = @([string]$profile.displayName)
                    }
                    if ([string]$profile.matchType -notin @('contains', 'exact', 'regex')) {
                        $profile.matchType = 'contains'
                    }
                    if ([string]::IsNullOrWhiteSpace([string]$profile.id)) {
                        $profile.id = 'custom:' + [guid]::NewGuid().ToString('N')
                    }
                }

                $id = (Get-Date -Format 'yyyyMMdd_HHmmss_') + [guid]::NewGuid().ToString('N').Substring(0, 6)
                $jobPath = Join-Path $runtimePath $id
                $null = New-Item -Path $jobPath -ItemType Directory -Force
                $requestPath = Join-Path $jobPath 'request.json'
                $statePath = Join-Path $jobPath 'state.json'
                $reportBase = Join-Path $outputPath "Inventory_$id"
                $reportJsonPath = Join-Path $jobPath 'scan.json'
                $reportCsvPath = "$reportBase.csv"
                $reportHtmlPath = "$reportBase.html"
                $reportExcelPath = "$reportBase.xls"
                $logPath = "$reportBase.log"
                $scanRequest = [ordered]@{
                    id = $id
                    computers = $computers
                    profiles = $selectedProfiles
                    modules = $selectedModules
                    serviceNames = @($request.serviceNames)
                    allInstalled = [bool]$request.allInstalled
                    findSimilar = [bool]$request.findSimilar
                }
                [System.IO.File]::WriteAllText(
                    $requestPath,
                    ($scanRequest | ConvertTo-Json -Depth 20),
                    $utf8NoBom
                )
                $initialState = [ordered]@{
                    id = $id
                    status = 'Queued'
                    startedAt = $null
                    finishedAt = $null
                    total = $computers.Count
                    completed = 0
                    successful = 0
                    failed = 0
                    currentComputers = @()
                    reportJson = $reportJsonPath
                    reportCsv = $reportCsvPath
                    reportHtml = $reportHtmlPath
                    reportExcel = $reportExcelPath
                    error = $null
                    results = @()
                }
                [System.IO.File]::WriteAllText(
                    $statePath,
                    ($initialState | ConvertTo-Json -Depth 10),
                    $utf8NoBom
                )

                $job = Start-Job -Name "Inventory-$id" -ScriptBlock {
                    param($Engine, $RequestFile, $StateFile, $OutputFile, $CsvFile, $LogFile, $HtmlFile, $ExcelFile, $Parallel, $OperationTimeout, $ConnectionTimeout, $Worker)
                    & $Engine `
                        -RequestPath $RequestFile `
                        -StatePath $StateFile `
                        -OutputPath $OutputFile `
                        -CsvPath $CsvFile `
                        -LogPath $LogFile `
                        -HtmlPath $HtmlFile `
                        -ExcelPath $ExcelFile `
                        -MaxParallel $Parallel `
                        -OperationTimeoutSeconds $OperationTimeout `
                        -ConnectionTimeoutSeconds $ConnectionTimeout `
                        -WorkerPath $Worker
                } -ArgumentList @(
                    $enginePath, `
                    $requestPath, `
                    $statePath, `
                    $reportJsonPath, `
                    $reportCsvPath, `
                    $logPath, `
                    $reportHtmlPath, `
                    $reportExcelPath, `
                    [int]$settings.scan.maxParallel, `
                    [int]$settings.scan.operationTimeoutSeconds, `
                    [int]$settings.scan.connectionTimeoutSeconds, `
                    $workerPath
                )

                $jobs[$id] = @{ Job = $job; JobPath = $jobPath }
                Send-JsonResponse -Context $context -Object @{ id = $id; status = 'Queued' } -StatusCode 202
                continue
            }

            if ($method -eq 'GET' -and $path -match '^/api/scans/(?<id>[0-9_abcdef]+)$') {
                $id = $Matches.id
                $statePath = Join-Path (Join-Path $runtimePath $id) 'state.json'
                if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) {
                    Send-JsonResponse -Context $context -Object @{ error = 'Scan not found.' } -StatusCode 404
                    continue
                }
                $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
                if ($jobs.ContainsKey($id)) {
                    $scanJob = $jobs[$id].Job
                    if ($state.status -eq 'Queued' -and $scanJob.State -eq 'Failed') {
                        $state.error = @(
                            $scanJob.ChildJobs | ForEach-Object { $_.JobStateInfo.Reason.Message }
                        ) -join '; '
                        $state.status = 'Failed'
                        $state.finishedAt = (Get-Date).ToUniversalTime().ToString('o')
                    } elseif ($state.status -eq 'Queued' -and $scanJob.State -eq 'Completed') {
                        $state.error = 'The background scan ended before publishing results.'
                        $state.status = 'Failed'
                        $state.finishedAt = (Get-Date).ToUniversalTime().ToString('o')
                    }
                }
                Send-JsonResponse -Context $context -Object $state
                continue
            }

            if ($method -eq 'POST' -and $path -match '^/api/scans/(?<id>[0-9_abcdef]+)/cancel$') {
                $id = $Matches.id
                $jobPath = Join-Path $runtimePath $id
                if (-not (Test-Path -LiteralPath $jobPath -PathType Container)) {
                    Send-JsonResponse -Context $context -Object @{ error = 'Scan not found.' } -StatusCode 404
                    continue
                }
                [System.IO.File]::WriteAllText((Join-Path $jobPath 'cancel'), '', $utf8NoBom)
                Send-JsonResponse -Context $context -Object @{ id = $id; status = 'Cancellation Requested' }
                continue
            }

            if ($method -eq 'GET' -and $path -eq '/api/reports') {
                $manifestPath = Join-Path $outputPath '.generated-reports.json'
                $generatedNames = if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
                    @(Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json)
                } else {
                    @()
                }
                $reportGroups = Get-ChildItem -LiteralPath $outputPath -File |
                    Where-Object {
                        $_.Extension -in @('.csv', '.html', '.xls') -and
                        $generatedNames -contains $_.Name
                    } |
                    Group-Object -Property BaseName
                $reports = @(
                    foreach ($group in $reportGroups) {
                        $latest = $group.Group | Sort-Object LastWriteTime -Descending | Select-Object -First 1
                        [pscustomobject]@{
                            Name = $group.Name
                            LastWriteTime = $latest.LastWriteTime.ToString('o')
                            Length = [long]($group.Group | Measure-Object Length -Sum).Sum
                            Files = @(
                                $group.Group | Sort-Object Extension | ForEach-Object {
                                    [pscustomobject]@{
                                        Name = $_.Name
                                        Extension = $_.Extension
                                        Length = $_.Length
                                    }
                                }
                            )
                        }
                    }
                )
                $reports = @($reports | Sort-Object LastWriteTime -Descending | Select-Object -First 50)
                Send-JsonResponse -Context $context -Object @{ reports = $reports }
                continue
            }

            if ($method -eq 'GET' -and $path -eq '/api/completed-scans') {
                $completedScans = @(
                    Get-ChildItem -LiteralPath $runtimePath -Directory -ErrorAction SilentlyContinue |
                        ForEach-Object {
                            $stateFile = Join-Path $_.FullName 'state.json'
                            if (Test-Path -LiteralPath $stateFile -PathType Leaf) {
                                $scanState = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json
                                if ($scanState.status -in @('Completed', 'Cancelled')) {
                                    [pscustomobject]@{
                                        Id = $scanState.id
                                        Status = $scanState.status
                                        FinishedAt = $scanState.finishedAt
                                        Total = $scanState.total
                                        Completed = $scanState.completed
                                    }
                                }
                            }
                        } |
                        Sort-Object FinishedAt -Descending
                )
                Send-JsonResponse -Context $context -Object @{ scans = $completedScans }
                continue
            }

            if ($method -eq 'POST' -and $path -eq '/api/reports') {
                $reportRequest = Read-JsonRequest $context.Request
                $scanId = [string]$reportRequest.scanId
                if ($scanId -notmatch '^[0-9_abcdef]+$') {
                    throw 'Invalid scan identifier.'
                }
                $scanFile = Join-Path (Join-Path $runtimePath $scanId) 'scan.json'
                if (-not (Test-Path -LiteralPath $scanFile -PathType Leaf)) {
                    throw 'The selected completed scan is unavailable.'
                }
                $scan = Get-Content -LiteralPath $scanFile -Raw -Encoding UTF8 | ConvertFrom-Json
                $format = ([string]$reportRequest.format).ToLowerInvariant()
                if ($format -notin @('csv', 'html', 'xls')) {
                    throw 'Select CSV, HTML, or Excel.'
                }
                $baseName = "Inventory_$scanId"
                $reportPath = Export-InventoryReport -Records @($scan.results) -Format $format -BaseName $baseName
                $manifestPath = Join-Path $outputPath '.generated-reports.json'
                $generatedNames = if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
                    @(Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json)
                } else {
                    @()
                }
                $reportName = [System.IO.Path]::GetFileName($reportPath)
                $generatedNames = @($generatedNames + $reportName | Sort-Object -Unique)
                [System.IO.File]::WriteAllText(
                    $manifestPath,
                    ($generatedNames | ConvertTo-Json -Compress),
                    $utf8NoBom
                )
                Send-JsonResponse -Context $context -Object @{
                    name = $reportName
                    downloadUrl = "/api/reports/$([uri]::EscapeDataString($reportName))"
                }
                continue
            }

            if ($method -eq 'GET' -and $path -match '^/api/reports/(?<file>[^/]+)$') {
                $safePath = Get-SafeReportPath -FileName ([uri]::UnescapeDataString($Matches.file))
                if (-not $safePath -or -not (Test-Path -LiteralPath $safePath -PathType Leaf)) {
                    Send-JsonResponse -Context $context -Object @{ error = 'Report not found.' } -StatusCode 404
                    continue
                }
                $extension = [System.IO.Path]::GetExtension($safePath).ToLowerInvariant()
                $contentType = switch ($extension) {
                    '.csv' { 'text/csv; charset=utf-8' }
                    '.html' { 'text/html; charset=utf-8' }
                    '.xls' { 'application/vnd.ms-excel' }
                    default { 'application/json; charset=utf-8' }
                }
                $context.Response.AddHeader('Content-Disposition', 'attachment; filename="' + [System.IO.Path]::GetFileName($safePath) + '"')
                Send-TextResponse -Context $context -Text (Get-Content -LiteralPath $safePath -Raw -Encoding UTF8) -ContentType $contentType
                continue
            }

            if ($method -eq 'GET' -and $path -match '^/api/reports/(?<file>[^/]+)/data$') {
                $safePath = Get-SafeReportPath -FileName ([uri]::UnescapeDataString($Matches.file))
                if (-not $safePath -or -not (Test-Path -LiteralPath $safePath -PathType Leaf)) {
                    Send-JsonResponse -Context $context -Object @{ error = 'Report not found.' } -StatusCode 404
                    continue
                }
                if ([System.IO.Path]::GetExtension($safePath) -ne '.json') {
                    Send-JsonResponse -Context $context -Object @{ error = 'Only JSON reports can be viewed in the dashboard.' } -StatusCode 400
                    continue
                }
                Send-TextResponse -Context $context -Text (Get-Content -LiteralPath $safePath -Raw -Encoding UTF8) -ContentType 'application/json; charset=utf-8'
                continue
            }

            Send-JsonResponse -Context $context -Object @{ error = 'Endpoint not found.' } -StatusCode 404
        } catch {
            $statusCode = if ($_.Exception.Message -match 'required|Invalid|Select at least|empty') { 400 } else { 500 }
            try {
                Send-JsonResponse -Context $context -Object @{ error = $_.Exception.Message } -StatusCode $statusCode
            } catch {
                Write-Warning "Could not send error response: $($_.Exception.Message)"
            }
        }
    }
} finally {
    $listener.Stop()
    $listener.Close()
    Stop-ScanJobs
}
