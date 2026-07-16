<#
.SYNOPSIS
    Image build & publish pipeline: inject-cb-init -> upload -> glance properties.

.DESCRIPTION
    One pass: patch QCOW2 via inject-cb-init.ps1 (NetworkConfigPlugin, RU keyboard,
    RDP enable, LocalScript post-CB-Init, python -m, RID-500 disable, etc.),
    then upload to glance with the final image name and properties.

    Takes ~60-90 min total: inject 30-45 min, upload 10-15 min, glance set <1 min.

.PARAMETER InputQcow2
    Path to qcow2 (raw from IMG, not -v2 patched).

.PARAMETER OsToken
    Fresh Fernet token from VK Cloud (TTL ~1 hour — must fit the pipeline runtime).

.PARAMETER OsProjectId
    OpenStack project ID where the image is created. Take it from your VK Cloud
    openrc / clouds.yaml (do NOT hardcode).

.PARAMETER OsAuthUrl
    OpenStack Identity (Keystone) v3 endpoint. Default points to VK Cloud; replace
    with the value from your openrc if different.

.PARAMETER WallpaperPath
    Optional JPG wallpaper.

.PARAMETER FinalImageName
    Final image name. Default: vdi-cloud-desktop-win11-pro-ru-yyyyMMdd.

.PARAMETER LogDir
    Directory for the pipeline log.

.EXAMPLE
    .\publish-image.ps1 -InputQcow2 C:\...\win11-pro-ru-<date>.qcow2 `
      -OsProjectId <your_project_id> -OsToken <fresh-fernet>
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$InputQcow2,

    [Parameter(Mandatory = $true)]
    [string]$OsToken,

    [Parameter(Mandatory = $true)]
    [string]$OsProjectId,

    [string]$OsAuthUrl = 'https://msk.cloud.vk.com/infra/identity/v3/',

    [string]$WallpaperPath = 'C:\windows-imaging-tools-master\resources\custom-wallpaper.jpg',

    [string]$FinalImageName = "vdi-cloud-desktop-win11-pro-ru-$(Get-Date -Format yyyyMMdd)",

    [string]$LogDir = 'C:\windows-imaging-tools-master\logs'
)

$ErrorActionPreference = 'Stop'

New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
$mainLog = Join-Path $LogDir ("publish-{0}.log" -f (Get-Date -Format yyyyMMdd-HHmmss))
Start-Transcript -Path $mainLog -Append | Out-Null

function Write-Step($msg) { Write-Host "`n=== $msg ===" -ForegroundColor Cyan }
function Write-Info($msg) { Write-Host "[INFO $(Get-Date -Format HH:mm:ss)] $msg" }
function Write-Fail($msg) { Write-Host "[FAIL] $msg" -ForegroundColor Red }

try {
    Write-Step "Image build & publish pipeline started"
    Write-Info "Input qcow2: $InputQcow2"
    Write-Info "Final image name: $FinalImageName"
    Write-Info "Log: $mainLog"

    if (-not (Test-Path $InputQcow2)) { throw "Input qcow2 not found: $InputQcow2" }

    Write-Step "1/3 inject-cb-init.ps1 (~30-45 min)"
    $injectScript = Join-Path $PSScriptRoot 'inject-cb-init.ps1'
    $outQcow = $InputQcow2 -replace '\.qcow2$', '-final.qcow2'
    Write-Info "Output: $outQcow"

    & $injectScript -InputQcow2 $InputQcow2 -OutputQcow2 $outQcow -CustomWallpaperPath $WallpaperPath
    if ($LASTEXITCODE -ne 0 -and -not (Test-Path $outQcow)) {
        throw "inject-cb-init.ps1 failed (no output qcow2)"
    }
    $outSize = [math]::Round((Get-Item $outQcow).Length / 1GB, 2)
    Write-Info "[OK] inject done: $outQcow ($outSize GB)"

    Write-Step "2/3 Upload to glance as final image (~10-15 min)"
    $env:OS_AUTH_URL = $OsAuthUrl
    $env:OS_PROJECT_ID = $OsProjectId
    $env:OS_AUTH_TYPE = 'token'
    $env:OS_TOKEN = $OsToken
    $env:OS_IDENTITY_API_VERSION = '3'
    $env:OS_INTERFACE = 'public'

    $imgArgs = @(
        '--progress'
        '--disk-format', 'qcow2'
        '--container-format', 'bare'
        '--file', $outQcow
        '--property', 'mcs:lic:mswinsrv=false'
        '--property', 'mcs_name=Windows 11 Pro (ru)'
        '--property', 'os_type=windows'
        '--property', 'os_admin_user=Admin'
        '--property', 'hw_qemu_guest_agent=True'
        '--property', 'os_require_quiesce=yes'
        '--property', 'store=s3'
        # Без эмулируемого видеоадаптера: картинку рабочего стола отдаёт
        # протокол/vGPU, эмулируемая VGA не нужна. Побочный эффект: графическая
        # консоль (VNC) в UI облака для таких VM работать не будет.
        '--property', 'hw_video_model=none'
        '--private'
        $FinalImageName
    )
    Write-Info "openstack image create $FinalImageName..."
    & openstack image create @imgArgs
    if ($LASTEXITCODE -ne 0) { throw "openstack image create failed: $LASTEXITCODE" }

    Start-Sleep -Seconds 5
    $imageId = (& openstack image show $FinalImageName -f value -c id).Trim()
    Write-Info "[OK] Image created: $FinalImageName ($imageId)"

    Write-Step "3/3 Save state + summary"
    $state = @{
        FinalImageId = $imageId
        FinalImageName = $FinalImageName
        FinalQcow2 = $outQcow
        FinalQcow2SizeGB = $outSize
        CompletedAt = (Get-Date).ToString('o')
    } | ConvertTo-Json
    $statePath = "$outQcow.image-state.json"
    $state | Set-Content -Path $statePath -Encoding utf8

    Write-Step "[OK] DONE"
    Write-Info "Final image: $FinalImageName"
    Write-Info "Image ID: $imageId"
    Write-Info "State: $statePath"
    Write-Info "Log: $mainLog"
    Write-Info ""
    Write-Info "Next: create a VM from this image (--config-drive true) and verify RDP."
    Write-Info "To share with a client: openstack image add project $imageId <client_project_id>"
}
catch {
    Write-Fail $_.Exception.Message
    Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
    exit 1
}
finally {
    try { Stop-Transcript | Out-Null } catch {}
}
