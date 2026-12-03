<#
.SYNOPSIS
    Deploys content from one stage of a Fabric deployment pipeline to the next
    (e.g. Development -> UAT) using the Fabric REST API, waits for it to finish,
    and optionally refreshes the deployed semantic models in the target stage.

.REQUIREMENTS
    - PowerShell 5.1 or 7+
    - Az.Accounts module (for interactive sign-in):  Install-Module Az.Accounts -Scope CurrentUser
    - Caller must be: Admin on the deployment pipeline, and Contributor/Member/Admin
      on BOTH the source and target workspaces.

.EXAMPLES
    # 1) Dry run: show what would be deployed, deploy nothing
    .\Deploy-FabricPipeline.ps1 -PipelineName "Finance Pipeline" -SourceStageName "Development" -TargetStageName "UAT" -DryRun

    # 2) Deploy everything Dev -> UAT, signed in as yourself
    .\Deploy-FabricPipeline.ps1 -PipelineName "Finance Pipeline" -SourceStageName "Development" -TargetStageName "UAT"

    # 3) Deploy only selected items (by display name) and refresh the models afterwards
    .\Deploy-FabricPipeline.ps1 -PipelineName "Finance Pipeline" -SourceStageName "Development" -TargetStageName "UAT" `
        -ItemNames "Sales Model","Sales Report" -RefreshAfterDeploy

    # 4) Unattended (CI/CD) with a service principal; secret from an environment variable
    $env:FABRIC_CLIENT_SECRET = "<secret>"
    .\Deploy-FabricPipeline.ps1 -PipelineId "<guid>" -SourceStageName "Development" -TargetStageName "UAT" `
        -UseServicePrincipal -TenantId "<tenant guid>" -ClientId "<app guid>"
#>

[CmdletBinding()]
param(
    # Pipeline: give EITHER the name OR the ID
    [string]   $PipelineName,
    [string]   $PipelineId,

    # Stage names exactly as shown in the pipeline UI (case-insensitive)
    [string]   $SourceStageName = "Development",
    [string]   $TargetStageName = "UAT",

    # Optional: only deploy these items (display names). Omit to deploy all items in the stage.
    [string[]] $ItemNames,

    [string]   $Note = "Automated deployment $(Get-Date -Format 'yyyy-MM-dd HH:mm')",

    # Auth
    [string]   $TenantId,
    [switch]   $UseServicePrincipal,
    [string]   $ClientId,
    [string]   $ClientSecret = $env:FABRIC_CLIENT_SECRET,

    # Options
    [switch]   $RefreshAfterDeploy,
    [switch]   $DryRun,
    [int]      $TimeoutMinutes = 60
)

$ErrorActionPreference = "Stop"
$FabricApi   = "https://api.fabric.microsoft.com/v1"
$FabricRes   = "https://api.fabric.microsoft.com"
$PowerBIRes  = "https://analysis.windows.net/powerbi/api"

# ---------------------------------------------------------------- auth -----
function Get-AccessToken([string]$Resource) {
    if ($UseServicePrincipal) {
        if (-not ($TenantId -and $ClientId -and $ClientSecret)) {
            throw "Service principal mode needs -TenantId, -ClientId and -ClientSecret (or env FABRIC_CLIENT_SECRET)."
        }
        $resp = Invoke-RestMethod -Method Post `
            -Uri "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token" `
            -Body @{
                client_id     = $ClientId
                client_secret = $ClientSecret
                grant_type    = "client_credentials"
                scope         = "$Resource/.default"
            }
        return $resp.access_token
    }

    if (-not (Get-Module -ListAvailable -Name Az.Accounts)) {
        throw "Az.Accounts module not found. Run: Install-Module Az.Accounts -Scope CurrentUser"
    }
    if (-not (Get-AzContext -ErrorAction SilentlyContinue)) {
        if ($TenantId) { Connect-AzAccount -TenantId $TenantId | Out-Null }
        else           { Connect-AzAccount | Out-Null }
    }
    $t = Get-AzAccessToken -ResourceUrl $Resource
    # Newer Az versions return a SecureString token
    if ($t.Token -is [System.Security.SecureString]) {
        return [System.Net.NetworkCredential]::new('', $t.Token).Password
    }
    return $t.Token
}

# ------------------------------------------------------------ helpers -----
$script:FabricHeaders = $null

function Invoke-Fabric {
    param([string]$Method = "GET", [string]$Uri, $Body, [switch]$Raw)
    $attempt = 0
    while ($true) {
        $attempt++
        try {
            $p = @{
                Method          = $Method
                Uri             = $Uri
                Headers         = $script:FabricHeaders
                UseBasicParsing = $true
            }
            if ($null -ne $Body) {
                $p.Body        = ($Body | ConvertTo-Json -Depth 10)
                $p.ContentType = "application/json"
            }
            $r = Invoke-WebRequest @p
            if ($Raw) { return $r }
            if ($r.Content) { return ($r.Content | ConvertFrom-Json) }
            return $null
        }
        catch {
            $status = $null
            try { $status = [int]$_.Exception.Response.StatusCode } catch {}
            if ($status -eq 429 -and $attempt -le 5) {
                $wait = 30
                try { $wait = [int]@($_.Exception.Response.Headers["Retry-After"])[0] } catch {}
                Write-Warning "Throttled (429). Waiting $wait s..."
                Start-Sleep -Seconds $wait
                continue
            }
            $detail = $_.ErrorDetails.Message
            throw "API call failed: $Method $Uri`nHTTP $status`n$detail"
        }
    }
}

function Get-AllPages([string]$Uri) {
    $all = @()
    $next = $Uri
    while ($next) {
        $res  = Invoke-Fabric -Uri $next
        $all += @($res.value)
        $next = $res.continuationUri
    }
    return $all
}

function Get-HeaderValue($Response, [string]$Name) {
    $v = $Response.Headers[$Name]
    if ($null -eq $v) { return $null }
    return [string]@($v)[0]
}

# --------------------------------------------------------------- main -----
Write-Host "Signing in..." -ForegroundColor Cyan
$script:FabricHeaders = @{ Authorization = "Bearer $(Get-AccessToken $FabricRes)" }

# 1. Resolve pipeline
if (-not $PipelineId) {
    if (-not $PipelineName) { throw "Give -PipelineName or -PipelineId." }
    $pipelines = Get-AllPages "$FabricApi/deploymentPipelines"
    $match = @($pipelines | Where-Object { $_.displayName -eq $PipelineName })
    if ($match.Count -eq 0) {
        $names = ($pipelines | ForEach-Object displayName) -join ", "
        throw "Pipeline '$PipelineName' not found. Pipelines you can see: $names"
    }
    if ($match.Count -gt 1) { throw "More than one pipeline named '$PipelineName'. Use -PipelineId." }
    $PipelineId = $match[0].id
}
Write-Host "Pipeline: $PipelineId"

# 2. Resolve stages
$stages = Get-AllPages "$FabricApi/deploymentPipelines/$PipelineId/stages"
$src = $stages | Where-Object { $_.displayName -eq $SourceStageName } | Select-Object -First 1
$tgt = $stages | Where-Object { $_.displayName -eq $TargetStageName } | Select-Object -First 1
if (-not $src -or -not $tgt) {
    $names = ($stages | Sort-Object order | ForEach-Object { "$($_.order): $($_.displayName)" }) -join " | "
    throw "Stage not found. Stages in this pipeline: $names"
}
if ($tgt.order -ne $src.order + 1) {
    Write-Warning "Target stage is not the next stage after source (orders $($src.order) -> $($tgt.order)). Fabric only deploys to a consecutive stage; backward deploy works only into an empty stage."
}
Write-Host "Source stage: $($src.displayName) (workspace $($src.workspaceName))"
Write-Host "Target stage: $($tgt.displayName) (workspace $($tgt.workspaceName))"

# 3. Resolve items
$srcItems = Get-AllPages "$FabricApi/deploymentPipelines/$PipelineId/stages/$($src.id)/items"
$deployItems = $null
if ($ItemNames) {
    $deployItems = @()
    foreach ($n in $ItemNames) {
        $hits = @($srcItems | Where-Object { $_.itemDisplayName -eq $n })
        if ($hits.Count -eq 0) { throw "Item '$n' not found in stage '$($src.displayName)'." }
        foreach ($h in $hits) {
            $deployItems += @{ sourceItemId = $h.itemId; itemType = $h.itemType }
        }
    }
    $toShow = $srcItems | Where-Object { $ItemNames -contains $_.itemDisplayName }
} else {
    $toShow = $srcItems
}

Write-Host "`nItems to deploy:" -ForegroundColor Cyan
$toShow | Sort-Object itemType, itemDisplayName |
    Format-Table @{n="Type";e={$_.itemType}}, @{n="Name";e={$_.itemDisplayName}}, @{n="Id";e={$_.itemId}} -AutoSize |
    Out-String | Write-Host

if ($DryRun) {
    Write-Host "Dry run: nothing deployed." -ForegroundColor Yellow
    return
}

# 4. Deploy
$body = @{
    sourceStageId = $src.id
    targetStageId = $tgt.id
    note          = $Note.Substring(0, [Math]::Min(1024, $Note.Length))
}
if ($deployItems) { $body.items = $deployItems }

Write-Host "Starting deployment..." -ForegroundColor Cyan
$resp = Invoke-Fabric -Method POST -Uri "$FabricApi/deploymentPipelines/$PipelineId/deploy" -Body $body -Raw
$deploymentId = Get-HeaderValue $resp "deployment-id"
$finalStatus  = $null

if ([int]$resp.StatusCode -eq 202) {
    $opUrl = Get-HeaderValue $resp "Location"
    $retry = Get-HeaderValue $resp "Retry-After"
    $wait  = if ($retry) { [int]$retry } else { 30 }
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    do {
        Start-Sleep -Seconds $wait
        if ((Get-Date) -gt $deadline) { throw "Timed out after $TimeoutMinutes minutes. Operation: $opUrl" }
        $op = Invoke-Fabric -Uri $opUrl
        $finalStatus = $op.status
        Write-Host ("  {0}  status: {1}  {2}%" -f (Get-Date -Format HH:mm:ss), $op.status, $op.percentComplete)
    } while ($op.status -in @("NotStarted", "Running", "Executing"))
} else {
    $finalStatus = "Succeeded"
}

# 5. Per-item results (best effort)
if ($deploymentId) {
    try {
        $details = Invoke-Fabric -Uri "$FabricApi/deploymentPipelines/$PipelineId/operations/$deploymentId"
        if ($details.executionPlan.steps) {
            Write-Host "`nPer-item results:" -ForegroundColor Cyan
            $details.executionPlan.steps | ForEach-Object {
                $name = $_.sourceAndTarget.sourceItemDisplayName
                if (-not $name) { $name = $_.description }
                $err  = if ($_.error) { $_.error.message } else { "" }
                [pscustomobject]@{ Item = $name; Status = $_.status; Error = $err }
            } | Format-Table -AutoSize -Wrap | Out-String | Write-Host
        }
    } catch {
        Write-Warning "Could not read per-item results: $($_.Exception.Message)"
    }
}

if ($finalStatus -ne "Succeeded") {
    Write-Host "Deployment finished with status: $finalStatus" -ForegroundColor Red
    if ($op.error) { Write-Host ($op.error | ConvertTo-Json -Depth 5) }
    exit 1
}
Write-Host "Deployment succeeded." -ForegroundColor Green

# 6. Optional: refresh the deployed semantic models in the target workspace
if ($RefreshAfterDeploy) {
    $deployedModelNames = @($toShow | Where-Object { $_.itemType -eq "SemanticModel" } | ForEach-Object itemDisplayName)
    if ($deployedModelNames.Count -eq 0) {
        Write-Host "No semantic models were deployed; nothing to refresh."
        exit 0
    }
    $pbiHeaders = @{ Authorization = "Bearer $(Get-AccessToken $PowerBIRes)" }
    $tgtItems = Get-AllPages "$FabricApi/deploymentPipelines/$PipelineId/stages/$($tgt.id)/items"
    foreach ($name in $deployedModelNames) {
        $m = $tgtItems | Where-Object { $_.itemType -eq "SemanticModel" -and $_.itemDisplayName -eq $name } | Select-Object -First 1
        if (-not $m) { Write-Warning "Model '$name' not found in target stage."; continue }
        Write-Host "Triggering refresh: $name"
        try {
            Invoke-RestMethod -Method Post -Headers $pbiHeaders -ContentType "application/json" `
                -Uri "https://api.powerbi.com/v1.0/myorg/groups/$($tgt.workspaceId)/datasets/$($m.itemId)/refreshes" `
                -Body '{"notifyOption":"NoNotification"}' | Out-Null
            Write-Host "  Refresh queued. Check refresh history in the $($tgt.displayName) workspace." -ForegroundColor Green
        } catch {
            Write-Warning "  Refresh request failed for '$name': $($_.ErrorDetails.Message)"
        }
    }
}
