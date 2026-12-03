# Fabric Deployment Pipeline Automation (PowerShell)

Deploy Power BI and Fabric items from one stage of a **Fabric deployment pipeline** to the next (for example Development → UAT) with a single PowerShell command, using the **Fabric REST API**.

No IDs to look up. The script finds the pipeline, stages and items **by name**, starts the deployment, waits for it to finish, prints the result for each item and can refresh the deployed semantic models.

```
Sign in ──► Find items by name ──► Start deploy ──► Poll status every 30 s ──► Succeeded? ──yes──► Refresh models (optional)
                                                                                     │
                                                                                     no
                                                                                     ▼
                                                                          Print errors, exit 1
```

## Features

- Deploy **everything** in a stage, or **selected items** only (`-ItemNames`)
- **Dry run** mode to preview exactly what will be deployed
- Waits for the long-running deployment and shows **per-item results**
- Optional **refresh** of deployed semantic models in the target stage
- Handles API throttling (HTTP 429) with automatic retry
- Runs **interactively** (your own account) or **unattended** with a service principal (Azure DevOps / GitHub Actions)
- Exits with code 1 on failure, so CI/CD pipelines stop

## Prerequisites

| Requirement | Detail |
| --- | --- |
| Pipeline role | **Admin** on the deployment pipeline |
| Workspace role | **Contributor**, Member or Admin on **both** source and target workspaces |
| PowerShell | Windows PowerShell 5.1 or PowerShell 7+ |
| Sign-in module | `Az.Accounts` (`Install-Module Az.Accounts -Scope CurrentUser`) |
| Service principal (CI/CD only) | Entra app with the same roles, and the Fabric tenant setting that allows service principals to use Fabric APIs |

## Quick start

```powershell
# One time
Install-Module Az.Accounts -Scope CurrentUser

# Every run
cd "C:\path\to\this\repo"
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass

# 1. Preview (deploys nothing)
.\Deploy-FabricPipeline.ps1 -PipelineName "My Pipeline" -SourceStageName "Development" -TargetStageName "UAT" -DryRun

# 2. Deploy everything
.\Deploy-FabricPipeline.ps1 -PipelineName "My Pipeline" -SourceStageName "Development" -TargetStageName "UAT"
```

## More examples

```powershell
# Deploy selected items only
.\Deploy-FabricPipeline.ps1 -PipelineName "My Pipeline" -SourceStageName "Development" -TargetStageName "UAT" `
    -ItemNames "Sales Model","Sales Report"

# Deploy a semantic model and refresh it in the target stage
.\Deploy-FabricPipeline.ps1 -PipelineName "My Pipeline" -SourceStageName "Development" -TargetStageName "UAT" `
    -ItemNames "Sales Model" -RefreshAfterDeploy

# Unattended with a service principal (secret from an environment variable, never in the file)
$env:FABRIC_CLIENT_SECRET = "<secret>"
.\Deploy-FabricPipeline.ps1 -PipelineName "My Pipeline" -SourceStageName "Development" -TargetStageName "UAT" `
    -UseServicePrincipal -TenantId "<tenant-id>" -ClientId "<app-id>"
```

## Parameters

| Parameter | Required | Default | Description |
| --- | --- | --- | --- |
| `-PipelineName` | Yes (or `-PipelineId`) | | Pipeline name as shown in Fabric |
| `-PipelineId` | Instead of name | | Pipeline GUID |
| `-SourceStageName` | No | `Development` | Source stage name |
| `-TargetStageName` | No | `UAT` | Target stage; must be the next stage after the source |
| `-ItemNames` | No | all items | Display names of the items to deploy |
| `-Note` | No | date/time | Note saved in the pipeline's deployment history |
| `-DryRun` | No | off | List items without deploying |
| `-RefreshAfterDeploy` | No | off | Refresh deployed semantic models in the target stage |
| `-TimeoutMinutes` | No | `60` | Maximum wait for the deployment |
| `-UseServicePrincipal` | No | off | Sign in as an Entra app |
| `-TenantId` / `-ClientId` | SP only | | Tenant and app IDs |
| `-ClientSecret` | SP only | `$env:FABRIC_CLIENT_SECRET` | Leave out and use the environment variable |

## How it works

| Step | Fabric REST API call |
| --- | --- |
| Find pipeline | `GET /v1/deploymentPipelines` |
| Find stages | `GET /v1/deploymentPipelines/{id}/stages` |
| Find items | `GET /v1/deploymentPipelines/{id}/stages/{stageId}/items` |
| Deploy | `POST /v1/deploymentPipelines/{id}/deploy` (long-running, returns 202) |
| Wait | `GET` the `Location` header URL until `Succeeded` or `Failed` |
| Per-item result | `GET /v1/deploymentPipelines/{id}/operations/{deploymentId}` |
| Refresh (optional) | Power BI `POST /groups/{ws}/datasets/{id}/refreshes` |

## After deploying

- Set **data source credentials** (and gateway) on the target semantic model after its first deployment.
- Use **deployment rules** on the target stage for values that must differ per environment (for example a Databricks schema parameter). Rules are set in the pipeline UI.
- Refresh Import-mode models so they load data in the new stage.

## Limitations

- Deploys only to the **next** stage; backward deployment works only into an empty stage.
- Maximum **300 items** per deployment.
- **No rollback.** Deployment pipelines can't undo a deployment. Keep the previous version in Git (or connect the target workspace to Git) so you can redeploy it.
- With a service principal, every item in the deployment must support service principals, and dataflows aren't supported.

## Troubleshooting

| Error | Fix |
| --- | --- |
| `A positional parameter cannot be found` | Put paths and names that contain spaces in quotes |
| `running scripts is disabled` | `Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass` |
| `Az.Accounts module not found` | `Install-Module Az.Accounts -Scope CurrentUser` |
| `Pipeline / Stage / Item not found` | Copy the exact name from the list the script prints |
| `HTTP 401 / 403` | Check pipeline Admin and workspace Contributor roles |
| Refresh fails in target | Set data source credentials on the target model |

## References

- [Fabric REST API: Deploy Stage Content](https://learn.microsoft.com/en-us/rest/api/fabric/core/deployment-pipelines/deploy-stage-content)
- [Automate deployment pipelines](https://learn.microsoft.com/en-us/fabric/cicd/deployment-pipelines/pipeline-automation)

## License

MIT. Use at your own risk; test with `-DryRun` first.
