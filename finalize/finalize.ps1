<#
.SYNOPSIS
    [DEPRECATED] Двухэтапная финализация Win11 Pro QCOW2 в OpenStack (проект задаётся параметром -Cloud).

.DESCRIPTION
    ⚠️ УСТАРЕЛО. Это первая итерация финализации; актуальный конвейер —
    publish-image.ps1 (offline-инъекция через inject-cb-init.ps1, см. README).
    Ручной шаг этого пути опирается на in-vm-setup.ps1, которого в репозитории
    НЕТ — путь неработоспособен без него. Кроме того, образы этого пути не
    получают offline-фиксы inject-cb-init.ps1 (Netlogon DisablePasswordChange,
    регистрация службы CB-Init, sysprep-маркеры, RDP и т.д.). Скрипт оставлен
    как референс OpenStack-оркестрации (Upload/Launch/Snapshot/Share).

    Оркестратор финализации образа после build.ps1. Запускается на машине с
    openstack CLI и авторизацией в OpenStack (через clouds.yaml
    или openrc.sh). Фазы — отдельные запуски, можно прерывать/повторять.

    Состояние между запусками хранится в <qcow2>.finalize-state.json рядом с QCOW2.

    Полный цикл:
      1. Phase Upload   — загружает QCOW2 в glance как interim-image (private).
      2. Phase Launch   — поднимает VM из interim-image, выводит RDP-инфо.
      3. (вручную)      — оператор по RDP запускает in-vm-setup.ps1 внутри VM
                          (ставит Cloudbase-Init через lessmsi-обход, PS7/.NET8/RSAT,
                          делает sysprep /generalize /shutdown). VM сама выключается.
      4. Phase Snapshot — снимает snapshot VM, ставит финальные glance-properties,
                          удаляет interim VM + interim image.
      5. Phase Share    — расшаривает финальный image конкретному клиенту через
                          glance image add project.

.PARAMETER Qcow2Path
    Путь к QCOW2, собранному build.ps1.

.PARAMETER Phase
    Upload | Launch | Snapshot | Share | All.

.PARAMETER Cloud
    Имя записи в clouds.yaml вашего проекта. Альтернативно: задать
    переменные окружения OS_* (например через `source openrc.sh`).

.PARAMETER Flavor
    Для Phase Launch. Default — Standard-4-8 (4 vCPU, 8 GB RAM, root disk из image).
    Уточни актуальное имя в Личном кабинете VK Cloud.

.PARAMETER Network
    Для Phase Launch. Имя или ID внешней сети в проекте.

.PARAMETER KeyPair
    Для Phase Launch. SSH key-pair name. Опциональный — Windows VM SSH-ключ
    не использует, можно не передавать. Если есть keypair в проекте — пробросится.

.PARAMETER FloatingIp
    Для Phase Launch. Опционально — конкретный floating IP. Если не задан,
    скрипт попытается добавить любой свободный из проекта (или предложит
    создать новый).

.PARAMETER ClientProjectId
    Для Phase Share. Project ID клиента, кому расшарить итоговый образ.

.PARAMETER FinalImageName
    Имя финального snapshot'а. По умолчанию vdi-cloud-desktop-win11-pro-ru-<date>.

.EXAMPLE
    # Полный цикл вручную, по фазам
    .\finalize.ps1 -Qcow2Path 'C:\windows-imaging-tools-master\IMG\win11-pro-ru-20260513-1239.qcow2' -Phase Upload
    .\finalize.ps1 -Qcow2Path '...' -Phase Launch -Network public-vlan -KeyPair lykov
    # → RDP в VM, запустить in-vm-setup.ps1, дождаться SHUTOFF
    .\finalize.ps1 -Qcow2Path '...' -Phase Snapshot
    .\finalize.ps1 -Qcow2Path '...' -Phase Share -ClientProjectId <id>

.NOTES
    Предусловия:
    - `openstack` CLI в PATH (pip install python-openstackclient).
    - Авторизация: `~\.config\openstack\clouds.yaml` с записью вашего проекта,
      ИЛИ `source openrc.sh` (set OS_AUTH_URL/OS_USERNAME/OS_PASSWORD/OS_PROJECT_*).
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Qcow2Path,

    [Parameter(Mandatory = $true)]
    [ValidateSet('Upload', 'Launch', 'Snapshot', 'Share', 'All')]
    [string]$Phase,

    [string]$Cloud = '',
    [string]$Flavor = 'Standard-4-8',
    [string]$Network,
    [string]$KeyPair,
    [string]$FloatingIp,
    [string]$ClientProjectId,
    [string]$FinalImageName
)

$ErrorActionPreference = 'Stop'

function Write-Step($msg) { Write-Host ("[{0}] === {1} ===" -f (Get-Date -Format o), $msg) -ForegroundColor Cyan }
function Write-Info($msg) { Write-Host ("[{0}] {1}" -f (Get-Date -Format o), $msg) }
function Write-Fail($msg) { Write-Host ("[{0}] FAIL: {1}" -f (Get-Date -Format o), $msg) -ForegroundColor Red }

# Локальный state-файл (хранит ID между фазами)
$statePath = "$Qcow2Path.finalize-state.json"
$state = if (Test-Path $statePath) { Get-Content -Raw $statePath | ConvertFrom-Json } else { [pscustomobject]@{} }

function Save-State {
    $state | ConvertTo-Json -Depth 5 | Set-Content -Path $statePath -Encoding utf8
    Write-Info "State → $statePath"
}

function Ensure-Openstack {
    $cmd = Get-Command openstack -ErrorAction SilentlyContinue
    if (-not $cmd) {
        throw "openstack CLI не найден в PATH. Установи: pip install python-openstackclient. На winbox: см. README в этой папке."
    }
    Write-Info "openstack CLI: $($cmd.Source)"

    # Проверка авторизации
    $authArgs = @()
    if ($env:OS_AUTH_URL) {
        Write-Info "Auth via OS_* env vars"
    } else {
        $authArgs = @('--os-cloud', $Cloud)
        Write-Info "Auth via --os-cloud $Cloud (clouds.yaml)"
    }
    $script:OS = $authArgs

    try {
        & openstack @OS token issue -f value -c id 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "auth failed" }
    } catch {
        throw "openstack auth не работает. Проверь openrc.sh или clouds.yaml. Cloud=$Cloud"
    }
}

function Invoke-Openstack {
    param([string[]]$Args)
    $output = & openstack @OS @Args 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "openstack $($Args -join ' ') failed: $output"
    }
    return $output
}

# =============================================================================
# Phase: Upload
# =============================================================================
function Invoke-PhaseUpload {
    Write-Step "Phase Upload — заливка interim QCOW2 в glance"
    if (-not (Test-Path $Qcow2Path)) { throw "QCOW2 не найден: $Qcow2Path" }
    $sizeGb = [math]::Round((Get-Item $Qcow2Path).Length / 1GB, 2)
    Write-Info "QCOW2: $Qcow2Path ($sizeGb GB)"

    if ($state.InterimImageId) {
        Write-Info "InterimImageId уже в state: $($state.InterimImageId) — пропускаем повторную заливку."
        return
    }

    $interimName = "win11-pro-ru-interim-$(Get-Date -Format yyyyMMdd-HHmm)"
    Write-Info "Imaging name: $interimName"

    # Glance properties — упрощены под VK Cloud dock (только 7):
    # БЕЗ hw_firmware_type=uefi, hw_machine_type=q35, os_distro, os_version —
    # VK Cloud OpenStack использует BIOS-разметку и стандартный machine_type.
    $imgProps = @(
        '--progress'
        '--disk-format', 'qcow2'
        '--container-format', 'bare'
        '--file', $Qcow2Path
        '--property', 'hw_qemu_guest_agent=True'
        '--property', 'os_require_quiesce=yes'
        '--property', 'os_type=windows'
        '--property', 'os_admin_user=Admin'
        '--property', 'store=s3'
        '--private'
        $interimName
    )
    Write-Info "openstack image create --progress ... $interimName (загрузка ~5-15 мин)..."
    & openstack @OS image create @imgProps
    if ($LASTEXITCODE -ne 0) { throw "openstack image create failed (exit $LASTEXITCODE)" }

    $interimId = (Invoke-Openstack -Args @('image', 'show', $interimName, '-f', 'value', '-c', 'id')).Trim()
    Write-Info "Interim image: $interimId"

    $state | Add-Member -NotePropertyName 'InterimImageId' -NotePropertyValue $interimId -Force
    $state | Add-Member -NotePropertyName 'InterimImageName' -NotePropertyValue $interimName -Force
    Save-State
}

# =============================================================================
# Phase: Launch
# =============================================================================
function Invoke-PhaseLaunch {
    Write-Step "Phase Launch — запуск interim VM"
    if (-not $state.InterimImageId) { throw "Сначала Phase Upload (нет InterimImageId в state)." }
    if (-not $Network) { throw "Phase Launch требует -Network <имя или ID сети>." }

    if ($state.ServerId) {
        Write-Info "ServerId уже в state: $($state.ServerId) — пропускаем повторный запуск."
        return
    }

    $serverName = "win11-firstboot-$(Get-Date -Format yyyyMMdd-HHmm)"
    Write-Info "Server name: $serverName, flavor: $Flavor, network: $Network"

    $createArgs = @(
        'server', 'create'
        '--flavor', $Flavor
        '--image', $state.InterimImageId
        '--network', $Network
        '--security-group', 'default'
        '--wait'
    )
    if ($KeyPair) {
        $createArgs += @('--key-name', $KeyPair)
        Write-Info "Keypair: $KeyPair (не используется Windows, но добавлен в metadata)"
    }
    $createArgs += $serverName
    Invoke-Openstack -Args $createArgs
    $serverId = (Invoke-Openstack -Args @('server', 'show', $serverName, '-f', 'value', '-c', 'id')).Trim()
    Write-Info "Server: $serverId"

    # Floating IP
    if ($FloatingIp) {
        Invoke-Openstack -Args @('server', 'add', 'floating', 'ip', $serverName, $FloatingIp)
        $rdpIp = $FloatingIp
    } else {
        $rdpIp = '<нет floating IP — добавь вручную через UI или openstack floating ip add>'
    }

    $state | Add-Member -NotePropertyName 'ServerId' -NotePropertyValue $serverId -Force
    $state | Add-Member -NotePropertyName 'ServerName' -NotePropertyValue $serverName -Force
    $state | Add-Member -NotePropertyName 'RdpIp' -NotePropertyValue $rdpIp -Force
    Save-State

    Write-Step "VM поднята. Дальше — ручной шаг:"
    Write-Info "  1) RDP на $rdpIp, user=Admin, пароль возьми через 'openstack console log show $serverName' или из UI."
    Write-Info "  2) Внутри VM скопируй и запусти содержимое:"
    Write-Info "     $($PSScriptRoot)\in-vm-setup.ps1"
    Write-Info "  3) После завершения скрипт сам сделает sysprep + shutdown — VM перейдёт в SHUTOFF."
    Write-Info "  4) Тогда запусти: .\finalize.ps1 -Qcow2Path '$Qcow2Path' -Phase Snapshot"
}

# =============================================================================
# Phase: Snapshot
# =============================================================================
function Invoke-PhaseSnapshot {
    Write-Step "Phase Snapshot — финальный snapshot после in-vm-setup"
    if (-not $state.ServerId) { throw "Сначала Phase Launch (нет ServerId)." }

    # Проверка что VM в SHUTOFF
    $status = (Invoke-Openstack -Args @('server', 'show', $state.ServerId, '-f', 'value', '-c', 'status')).Trim()
    Write-Info "Server status: $status"
    if ($status -ne 'SHUTOFF') {
        throw "Server '$($state.ServerName)' в статусе '$status', ожидаемо SHUTOFF. Завершил ли in-vm-setup.ps1 sysprep /shutdown?"
    }

    if (-not $FinalImageName) {
        $FinalImageName = "vdi-cloud-desktop-win11-pro-ru-$(Get-Date -Format yyyyMMdd)"
    }
    Write-Info "Final image name: $FinalImageName"

    Write-Info "openstack server image create --wait ... (snapshot ~5-15 мин)..."
    Invoke-Openstack -Args @('server', 'image', 'create', '--name', $FinalImageName, '--wait', $state.ServerId)
    $finalId = (Invoke-Openstack -Args @('image', 'show', $FinalImageName, '-f', 'value', '-c', 'id')).Trim()
    Write-Info "Final image: $finalId"

    # Финальные glance-метаданные (BR Section 12)
    Write-Step "Установка финальных glance-properties (mcs:lic:mswinsrv=false и т.д.)"
    # Финальные properties — соответствуют VK Cloud dock (7 свойств + наш
    # mcs:lic:mswinsrv=false для Win11 client + mcs_name). БЕЗ hw_firmware_type/
    # hw_machine_type/os_distro/os_version — лишнее, VK Cloud их не использует.
    $props = @(
        '--property', 'mcs:lic:mswinsrv=false'
        '--property', 'mcs_name=Windows 11 Pro (ru)'
        '--property', 'os_type=windows'
        '--property', 'os_admin_user=Admin'
        '--property', 'hw_qemu_guest_agent=True'
        '--property', 'os_require_quiesce=yes'
        '--property', 'store=s3'
        $finalId
    )
    Invoke-Openstack -Args (@('image', 'set') + $props)
    Write-Info "Properties установлены."

    $state | Add-Member -NotePropertyName 'FinalImageId' -NotePropertyValue $finalId -Force
    $state | Add-Member -NotePropertyName 'FinalImageName' -NotePropertyValue $FinalImageName -Force
    Save-State

    # Cleanup interim VM + interim image
    Write-Step "Cleanup interim ресурсов"
    Invoke-Openstack -Args @('server', 'delete', '--wait', $state.ServerId)
    Write-Info "Server $($state.ServerId) удалён."
    Invoke-Openstack -Args @('image', 'delete', $state.InterimImageId)
    Write-Info "Interim image $($state.InterimImageId) удалён."

    Write-Step "Готово. Final image: $finalId ($FinalImageName)"
    Write-Info "Дальше — Phase Share с конкретным -ClientProjectId."
}

# =============================================================================
# Phase: Share
# =============================================================================
function Invoke-PhaseShare {
    Write-Step "Phase Share — расшаривание клиенту"
    if (-not $state.FinalImageId) { throw "Сначала Phase Snapshot (нет FinalImageId)." }
    if (-not $ClientProjectId) { throw "Phase Share требует -ClientProjectId <id>." }

    Invoke-Openstack -Args @('image', 'set', '--shared', $state.FinalImageId)
    Invoke-Openstack -Args @('image', 'add', 'project', $state.FinalImageId, $ClientProjectId)

    Write-Step "Расшарено клиенту $ClientProjectId"
    Write-Info "Клиент у себя должен принять: openstack image set --accept $($state.FinalImageId)"
}

# =============================================================================
# Main
# =============================================================================
try {
    Write-Step "finalize.ps1"
    Write-Host "[WARN] DEPRECATED: этот путь финализации устарел — используйте publish-image.ps1." -ForegroundColor Yellow
    Write-Host "[WARN] Ручной шаг требует in-vm-setup.ps1, которого нет в репозитории, и образ не получит фиксы inject-cb-init.ps1 (Netlogon и др.)." -ForegroundColor Yellow
    Write-Info "QCOW2: $Qcow2Path"
    Write-Info "Phase: $Phase"

    Ensure-Openstack

    switch ($Phase) {
        'Upload'    { Invoke-PhaseUpload }
        'Launch'    { Invoke-PhaseLaunch }
        'Snapshot'  { Invoke-PhaseSnapshot }
        'Share'     { Invoke-PhaseShare }
        'All' {
            Invoke-PhaseUpload
            Invoke-PhaseLaunch
            Write-Host ""
            Write-Host "================================================================" -ForegroundColor Yellow
            Write-Host " ВРУЧНУЮ: RDP в VM, запусти in-vm-setup.ps1, дождись SHUTOFF." -ForegroundColor Yellow
            Write-Host " Потом снова: .\finalize.ps1 ... -Phase Snapshot" -ForegroundColor Yellow
            Write-Host "================================================================" -ForegroundColor Yellow
        }
    }
}
catch {
    Write-Fail $_.Exception.Message
    Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
    exit 1
}
