<#
.SYNOPSIS
    Offline-инъекция Cloudbase-Init файлов в готовый QCOW2 + сброс sysprep
    pending-state. План Б — для случаев когда build.ps1 произвёл
    "half-sysprep'd" образ (windows-imaging-tools падает на JScript-баге MSI
    Cloudbase-Init на Win11 24H2).

.DESCRIPTION
    1. Конвертирует входной QCOW2 в VHDX (qemu-img).
    2. Монтирует VHDX, находит партицию Windows.
    3. Распаковывает Cloudbase-Init MSI через `msiexec /a` (admin install =
       file extraction без выполнения CustomActions, поэтому JScript-баг
       не активируется).
    4. Копирует распакованные файлы в C:\Program Files\Cloudbase Solutions\
       Cloudbase-Init\ внутри образа.
    5. Создаёт cloudbase-init.conf и Unattend.xml в conf/.
    6. Через `reg load` офлайн-инжектирует регистрацию службы cloudbase-init
       (LocalSystem) в HKLM\SYSTEM hive образа.
    7. Через `reg load` чистит pending-sysprep маркер в HKLM\SOFTWARE
       (ImageState = IMAGE_STATE_COMPLETE).
    8. Размонтирует VHDX, конвертит обратно в сжатый QCOW2.

.PARAMETER InputQcow2
    Путь к исходному QCOW2 (после build.ps1).

.PARAMETER OutputQcow2
    Путь к выходному QCOW2. По умолчанию <input>-v2.qcow2.

.PARAMETER CloudbaseInitMsiUrl
    URL CB-Init MSI. Качаем 1 раз, кешируем в resources/.

.PARAMETER WindowsImagingToolsPath
    Где взять qemu-img.exe (из windows-imaging-tools\bin\).

.PARAMETER CustomWallpaperPath
    Опционально — путь к JPG для wallpaper (положится в Windows\Web\Wallpaper\
    + пропишется в Default-профиль; policy-ключи не используются).

.NOTES
    Требует admin (Mount-DiskImage + reg load).
    Время выполнения: ~30-45 мин (2 конверсии qcow2↔vhdx).
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)]
    [string]$InputQcow2,

    [string]$OutputQcow2,

    [string]$CloudbaseInitMsiUrl = 'https://cloudbase.it/downloads/CloudbaseInitSetup_Stable_x64.msi',

    [string]$WindowsImagingToolsPath = 'C:\windows-imaging-tools-master',

    [string]$CustomWallpaperPath
)

$ErrorActionPreference = 'Stop'

# Transcript — на случай если скрипт запущен с redirect, чтоб лог был сохранён
$transcriptDir = 'C:\windows-imaging-tools-master\logs'
New-Item -ItemType Directory -Path $transcriptDir -Force | Out-Null
$transcriptFile = Join-Path $transcriptDir ("inject-cb-init-{0}.transcript.log" -f (Get-Date -Format yyyyMMdd-HHmmss))
try { Stop-Transcript | Out-Null } catch {}
Start-Transcript -Path $transcriptFile -Append | Out-Null

function Write-Step($msg) { Write-Host ""; Write-Host "=== $msg ===" -ForegroundColor Cyan }
function Write-Info($msg) { Write-Host "[INFO] $msg" }
function Write-Warn($msg) { Write-Host "[WARN] $msg" -ForegroundColor Yellow }

function Invoke-RegUnloadWithRetry($hivePath) {
    # reg unload часто фейлит если хив только что использовался (handles ещё держатся).
    # GC + retry.
    for ($i = 1; $i -le 6; $i++) {
        [GC]::Collect(); [GC]::WaitForPendingFinalizers()
        Start-Sleep -Milliseconds 500
        $out = & reg unload $hivePath 2>&1
        if ($LASTEXITCODE -eq 0) { return }
        Write-Warn "reg unload $hivePath try $i/6: $out"
    }
    throw "reg unload $hivePath failed after 6 retries"
}

# Префлайт: admin?
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "Run as Administrator (reg load + Mount-DiskImage)."
}

if (-not (Test-Path $InputQcow2)) { throw "Input not found: $InputQcow2" }
if (-not $OutputQcow2) {
    $OutputQcow2 = $InputQcow2 -replace '\.qcow2$', '-v2.qcow2'
}

$qemuImg = Join-Path $WindowsImagingToolsPath 'bin\qemu-img.exe'
if (-not (Test-Path $qemuImg)) { throw "qemu-img.exe not found at $qemuImg" }

$workDir = "$env:TEMP\vdi-inject-cb-init-$(Get-Date -Format yyyyMMdd-HHmmss)"
New-Item -ItemType Directory -Path $workDir -Force | Out-Null
$vhdx = Join-Path $workDir 'work.vhdx'
$resourcesDir = Join-Path $WindowsImagingToolsPath 'resources'
New-Item -ItemType Directory -Path $resourcesDir -Force | Out-Null

try {
    # =========================================================================
    # 1. Скачать (если нет) Cloudbase-Init MSI
    # =========================================================================
    Write-Step "1/8 Cloudbase-Init MSI"
    $cbMsi = Join-Path $resourcesDir 'CloudbaseInitSetup_Stable_x64.msi'
    if (-not (Test-Path $cbMsi)) {
        Write-Info "Скачиваю $CloudbaseInitMsiUrl..."
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12 -bor [System.Net.SecurityProtocolType]::Tls13
        Invoke-WebRequest -Uri $CloudbaseInitMsiUrl -OutFile $cbMsi -UseBasicParsing -TimeoutSec 600
    }
    Write-Info "MSI: $cbMsi ($([math]::Round((Get-Item $cbMsi).Length/1MB,1)) MB)"

    # =========================================================================
    # 2. Распаковать MSI через msiexec /a (admin install — БЕЗ JScript actions)
    # =========================================================================
    Write-Step "2/8 Extract MSI (msiexec /a — без CustomActions, JScript не запускается)"
    $extractDir = Join-Path $workDir 'cb-extracted'
    New-Item -ItemType Directory -Path $extractDir -Force | Out-Null
    $logFile = Join-Path $workDir 'msi-extract.log'
    $p = Start-Process msiexec -ArgumentList '/a', "`"$cbMsi`"", '/qn', "TARGETDIR=`"$extractDir`"", '/l*v', "`"$logFile`"" -Wait -PassThru
    if ($p.ExitCode -ne 0) { throw "msiexec /a failed: exit=$($p.ExitCode), log=$logFile" }
    $cbSrcDir = Get-ChildItem -Path $extractDir -Recurse -Directory -Filter 'Cloudbase-Init' | Select-Object -First 1 -ExpandProperty FullName
    if (-not $cbSrcDir) { throw "Cloudbase-Init dir not found after extract" }
    Write-Info "Extracted: $cbSrcDir"

    # =========================================================================
    # 3. qcow2 → vhdx
    # =========================================================================
    Write-Step "3/8 qcow2 → vhdx (~5-10 мин)"
    & $qemuImg convert -p -O vhdx $InputQcow2 $vhdx
    if ($LASTEXITCODE -ne 0) { throw "qemu-img convert (qcow2→vhdx) failed: $LASTEXITCODE" }
    Write-Info "VHDX: $vhdx ($([math]::Round((Get-Item $vhdx).Length/1GB,2)) GB)"

    # =========================================================================
    # 4. Mount VHDX, find Windows partition
    # =========================================================================
    Write-Step "4/8 Mount VHDX"
    $mounted = Mount-DiskImage -ImagePath $vhdx -PassThru
    Start-Sleep -Seconds 3
    $diskNum = ($mounted | Get-DiskImage).Number
    $partitions = Get-Partition -DiskNumber $diskNum | Where-Object { $_.DriveLetter }
    $winDrive = $null
    foreach ($p in $partitions) {
        if (Test-Path "$($p.DriveLetter):\Windows\System32") {
            $winDrive = "$($p.DriveLetter):"
            break
        }
    }
    if (-not $winDrive) { throw "Windows partition not found on mounted VHDX" }
    Write-Info "Windows partition: $winDrive"

    # =========================================================================
    # 5. Copy Cloudbase-Init files + write conf
    # =========================================================================
    Write-Step "5/8 Copy CB-Init files + write configs"
    $cbDst = "$winDrive\Program Files\Cloudbase Solutions\Cloudbase-Init"
    if (-not (Test-Path $cbDst)) { New-Item -ItemType Directory -Path $cbDst -Force | Out-Null }
    Copy-Item -Path "$cbSrcDir\*" -Destination $cbDst -Recurse -Force
    Write-Info "Copied to: $cbDst"

    # cloudbase-init.conf
    New-Item -ItemType Directory -Path "$cbDst\conf" -Force | Out-Null
    New-Item -ItemType Directory -Path "$cbDst\log" -Force | Out-Null
    New-Item -ItemType Directory -Path "$cbDst\LocalScripts" -Force | Out-Null
    $conf = @'
[DEFAULT]
username=Admin
groups=Administrators
inject_user_password=true
config_drive_raw_hhd=true
config_drive_cdrom=true
config_drive_vfat=true
bsdtar_path=C:\Program Files\Cloudbase Solutions\Cloudbase-Init\bin\bsdtar.exe
mtools_path=C:\Program Files\Cloudbase Solutions\Cloudbase-Init\bin\
verbose=true
debug=true
log_dir=C:\Program Files\Cloudbase Solutions\Cloudbase-Init\log\
log_file=cloudbase-init.log
default_log_levels=comtypes=INFO,suds=INFO,iso8601=WARN,requests=WARN
logging_serial_port_settings=COM1,115200,N,8
mtu_use_dhcp_config=true
ntp_use_dhcp_config=true
local_scripts_path=C:\Program Files\Cloudbase Solutions\Cloudbase-Init\LocalScripts\
metadata_services=cloudbaseinit.metadata.services.configdrive.ConfigDriveService,cloudbaseinit.metadata.services.httpservice.HttpService,cloudbaseinit.metadata.services.nocloudservice.NoCloudConfigDriveService
plugins=cloudbaseinit.plugins.common.mtu.MTUPlugin,cloudbaseinit.plugins.common.sethostname.SetHostNamePlugin,cloudbaseinit.plugins.common.networkconfig.NetworkConfigPlugin,cloudbaseinit.plugins.windows.ntpclient.NTPClientPlugin,cloudbaseinit.plugins.windows.createuser.CreateUserPlugin,cloudbaseinit.plugins.common.setuserpassword.SetUserPasswordPlugin,cloudbaseinit.plugins.common.sshpublickeys.SetUserSSHPublicKeysPlugin,cloudbaseinit.plugins.windows.extendvolumes.ExtendVolumesPlugin,cloudbaseinit.plugins.common.userdata.UserDataPlugin,cloudbaseinit.plugins.common.localscripts.LocalScriptsPlugin,cloudbaseinit.plugins.windows.licensing.WindowsLicensingPlugin
allow_reboot=false
stop_service_on_exit=false
check_latest_version=false
'@
    Set-Content -Path "$cbDst\conf\cloudbase-init.conf" -Value $conf -Encoding ASCII
    Write-Info "cloudbase-init.conf written"

    # LocalScript: post-CB-Init фиксы — выполняется CB-Init'ом на первом boot
    # 1) включает RDP (служба, fDenyTSConnections, firewall — локаль-агностично через @FirewallAPI.dll,-28752)
    # 2) добавляет Admin в BUILTIN\Administrators (SID S-1-5-32-544) и Remote Desktop Users (S-1-5-32-555) —
    #    через SID, а не через локализованное имя группы (на RU-Windows "Администраторы", CB-Init промахивается)
    # 3) отключает built-in Administrator (RID 500) — чтобы не было дубля в lock-screen
    $localScript = @'
$ErrorActionPreference = 'SilentlyContinue'
Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections -Value 0
Set-Service TermService -StartupType Automatic
Start-Service TermService
& netsh advfirewall firewall set rule group="@FirewallAPI.dll,-28752" new enable=yes
Add-LocalGroupMember -SID 'S-1-5-32-544' -Member Admin
Add-LocalGroupMember -SID 'S-1-5-32-555' -Member Admin

# RID-500 (built-in Administrator) — удалить нельзя (Windows протектит well-known SID).
# Что делаем: rename + disable тройным методом (Disable-LocalUser + net user + WMI),
# + удалить из BUILTIN\Administrators (SID S-1-5-32-544), чтобы не было прав.
$rid500 = Get-LocalUser | Where-Object { $_.SID -like '*-500' }
if ($rid500) {
    # Rename — чтобы не было видно "Администратор" в lock screen и осложнить brute-force
    if ($rid500.Name -ne '_disabled_rid500') {
        Rename-LocalUser -Name $rid500.Name -NewName '_disabled_rid500'
        $rid500 = Get-LocalUser -SID $rid500.SID  # refresh после rename
    }
    # Disable: три метода, потому что один иногда промахивается
    $rid500 | Disable-LocalUser
    & net user $rid500.Name /active:no
    $wmi = Get-WmiObject Win32_UserAccount -Filter "LocalAccount=True AND SID='$($rid500.SID.Value)'"
    if ($wmi) { $wmi.Disabled = $true; $wmi.PasswordExpires = $false; $wmi.Put() | Out-Null }
    # Удалить из Administrators группы (по SID), на всякий случай
    Remove-LocalGroupMember -SID 'S-1-5-32-544' -Member $rid500.Name
}

# AutoLogon очистка — на случай если offline registry edit в inject-cb-init не отработал,
# или если что-то заново прописало AutoAdminLogon в этой сессии
Set-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' -Name AutoAdminLogon -Value '0'
foreach ($v in 'DefaultUserName','DefaultPassword','DefaultDomainName','AutoLogonCount','DefaultPasswordEncoded') {
    Remove-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' -Name $v -ErrorAction SilentlyContinue
}
exit 0
'@
    Set-Content -Path "$cbDst\LocalScripts\0_vdi-post-cbinit.ps1" -Value $localScript -Encoding UTF8
    Write-Info "LocalScript 0_vdi-post-cbinit.ps1 written (RDP + groups + RID-500)"

    # Wallpaper (опционально)
    if ($CustomWallpaperPath -and (Test-Path $CustomWallpaperPath)) {
        $sysWp = "$winDrive\Windows\Web\Wallpaper\vdi-default.jpg"
        Copy-Item -Force $CustomWallpaperPath $sysWp
        Write-Info "Wallpaper copied: $sysWp"
    }

    # Junction C:\Python_CloudbaseInit БОЛЬШЕ НЕ НУЖЕН — ImagePath службы (см. ниже
    # шаг 6) теперь вызывает python.exe -m cloudbaseinit.shell напрямую, минуя
    # cloudbase-init.exe launcher со встроенным shebang'ом.
    # Раньше junction создавался здесь, но с записанным offline-mount target'ом
    # (D:\...) который ломался при boot, когда D: уже не существовал.

    # =========================================================================
    # 6. reg load HKLM\SYSTEM → register cloudbase-init service + clear sysprep state
    # =========================================================================
    Write-Step "6/8 Offline registry: cloudbase-init service + sysprep markers + RDP + Netlogon"
    $sysHive = "$winDrive\Windows\System32\config\SYSTEM"
    & reg load HKLM\OfflineSYSTEM "`"$sysHive`""
    if ($LASTEXITCODE -ne 0) { throw "reg load SYSTEM failed" }
    try {
        # Регистрация cloudbase-init через .NET Registry API, а не reg.exe — потому что
        # ImagePath содержит вложенные кавычки, которые reg.exe не умеет парсить
        # (даёт "Ошибка. Неверный синтаксис"). .NET API принимает строку как есть.
        $svcKeyPath = 'OfflineSYSTEM\ControlSet001\Services\cloudbase-init'
        # ImagePath вызывает python.exe -m cloudbaseinit.shell напрямую (а не через
        # Python\Scripts\cloudbase-init.exe launcher). Launcher.exe содержит hardcoded
        # shebang #!"C:\Python_CloudbaseInit\python.exe" — этот путь создаётся
        # CustomAction'ом MSI которое мы пропускаем через `msiexec /a`. python -m
        # обходит проблему полностью.
        $imagePath = '"C:\Program Files\Cloudbase Solutions\Cloudbase-Init\bin\OpenStackService.exe" cloudbase-init "C:\Program Files\Cloudbase Solutions\Cloudbase-Init\Python\python.exe" -m cloudbaseinit.shell --config-file "C:\Program Files\Cloudbase Solutions\Cloudbase-Init\conf\cloudbase-init.conf"'
        $svcKey = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey($svcKeyPath)
        $svcKey.SetValue('DisplayName', 'Cloud Initialization Service', [Microsoft.Win32.RegistryValueKind]::String)
        $svcKey.SetValue('Description', 'Service that handles cloud initialization tasks', [Microsoft.Win32.RegistryValueKind]::String)
        $svcKey.SetValue('ImagePath', $imagePath, [Microsoft.Win32.RegistryValueKind]::ExpandString)
        $svcKey.SetValue('ObjectName', 'LocalSystem', [Microsoft.Win32.RegistryValueKind]::String)
        $svcKey.SetValue('Start', 2, [Microsoft.Win32.RegistryValueKind]::DWord)            # 2 = auto-start
        $svcKey.SetValue('Type', 16, [Microsoft.Win32.RegistryValueKind]::DWord)            # 16 = own process
        $svcKey.SetValue('ErrorControl', 1, [Microsoft.Win32.RegistryValueKind]::DWord)
        $svcKey.Close()
        $paramsKey = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey("$svcKeyPath\Parameters")
        $paramsKey.Close()
        Write-Info "cloudbase-init service registered (via .NET Registry API)"

        # Очистка sysprep pending state в HKLM\SYSTEM
        & reg delete 'HKLM\OfflineSYSTEM\Setup' /v CmdLine /f 2>&1 | Out-Null
        & reg add 'HKLM\OfflineSYSTEM\Setup' /v OOBEInProgress /t REG_DWORD /d 0 /f | Out-Null
        & reg add 'HKLM\OfflineSYSTEM\Setup' /v SetupPhase /t REG_DWORD /d 0 /f | Out-Null
        & reg add 'HKLM\OfflineSYSTEM\Setup' /v SystemSetupInProgress /t REG_DWORD /d 0 /f | Out-Null

        # КРИТИЧНО: SysprepStatus — без этого CB-Init виcит в цикле
        # "Waiting for sysprep completion. GeneralizationState: 4"
        $sysprepKey = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey('OfflineSYSTEM\Setup\Status\SysprepStatus')
        $sysprepKey.SetValue('GeneralizationState', 7, [Microsoft.Win32.RegistryValueKind]::DWord)  # 7 = completed
        $sysprepKey.SetValue('CleanupState', 2, [Microsoft.Win32.RegistryValueKind]::DWord)         # 2 = completed
        $sysprepKey.Close()
        Write-Info "Sysprep markers cleared in SYSTEM hive (включая SysprepStatus.GeneralizationState=7)"

        # RDP включить заранее (страховка — LocalScript тоже это делает, но при первом boot
        # CB-Init запускается уже после старта winlogon/тс-стека, и если что-то поломалось —
        # хорошо иметь RDP уже готовым).
        $tsKey = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey('OfflineSYSTEM\ControlSet001\Control\Terminal Server')
        $tsKey.SetValue('fDenyTSConnections', 0, [Microsoft.Win32.RegistryValueKind]::DWord)
        $tsKey.Close()
        $termSvcKey = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('OfflineSYSTEM\ControlSet001\Services\TermService', $true)
        if ($termSvcKey) {
            $termSvcKey.SetValue('Start', 2, [Microsoft.Win32.RegistryValueKind]::DWord)  # 2 = Automatic
            $termSvcKey.Close()
        }
        Write-Info "RDP enabled in offline registry (fDenyTSConnections=0, TermService Start=Auto)"

        # Отключаем ротацию пароля машинной учётки AD (по умолчанию Windows меняет его
        # каждые 30 дней). Для VDI ротация ломает доменный траст при откате к снапшоту /
        # пересоздании из образа: локальный секрет расходится с AD и вход падает с
        # "Не удалось установить доверительные отношения между этой рабочей станцией
        # и основным доменом". Для не-доменных машин значение безвредно — Netlogon
        # читает его только у членов домена.
        $nlKey = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey('OfflineSYSTEM\ControlSet001\Services\Netlogon\Parameters')
        $nlKey.SetValue('DisablePasswordChange', 1, [Microsoft.Win32.RegistryValueKind]::DWord)
        $nlKey.Close()
        Write-Info "Netlogon DisablePasswordChange=1 (машинный пароль AD не ротируется — траст переживает откаты)"

        # Восстанавливаем файл подкачки. build.ps1 собирает с disable_swap=True
        # (windows-imaging-tools отключает своп на время сборки, PagingFiles
        # очищается), а команду восстановления кладёт в unattend.xml sysprep'а
        # (specialize pass). У нас sysprep на 24H2 падает (JScript-баг), specialize
        # не выполняется — без этой записи образ уезжает с нулевым pagefile.
        # "?:\pagefile.sys" = system-managed (то же значение, что писал бы specialize).
        $mmKey = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey('OfflineSYSTEM\ControlSet001\Control\Session Manager\Memory Management')
        $mmKey.SetValue('PagingFiles', [string[]]@('?:\pagefile.sys'), [Microsoft.Win32.RegistryValueKind]::MultiString)
        $mmKey.Close()
        Write-Info "PagingFiles = ?:\pagefile.sys (system-managed pagefile восстановлен после disable_swap)"
    }
    finally {
        Invoke-RegUnloadWithRetry 'HKLM\OfflineSYSTEM'
    }

    # =========================================================================
    # 7. reg load HKLM\SOFTWARE → clear ImageState (+ чистка старых policy-обоев)
    # =========================================================================
    Write-Step "7/8 Offline registry: clear sysprep ImageState (+ чистка старых policy-обоев)"
    $swHive = "$winDrive\Windows\System32\config\SOFTWARE"
    & reg load HKLM\OfflineSOFTWARE "`"$swHive`""
    if ($LASTEXITCODE -ne 0) { throw "reg load SOFTWARE failed" }
    try {
        $stateKey = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey('OfflineSOFTWARE\Microsoft\Windows\CurrentVersion\Setup\State')
        $stateKey.SetValue('ImageState', 'IMAGE_STATE_COMPLETE', [Microsoft.Win32.RegistryValueKind]::String)
        $stateKey.Close()
        Write-Info "ImageState = IMAGE_STATE_COMPLETE"

        # Policy-обои (Policies\System\Wallpaper) НЕ ставим — осознанно.
        # Windows рендерит policy-обои один раз на логон и не перерисовывает при
        # смене разрешения; в VDI протокол ресайзит сессию под окно клиента уже
        # после логона → обои оставались под старое разрешение (чёрные полосы по
        # бокам). Обои задаются только через Default-профиль (шаг 7b) — обычный
        # per-user конвейер перерисовывает их на каждый WM_DISPLAYCHANGE.
        # Побочный эффект: пользователь может сменить обои (для VDI приемлемо).
        if ($CustomWallpaperPath -and (Test-Path $CustomWallpaperPath)) {
            # Подчистить policy-значения, если остались от старых версий скрипта
            $polKey = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('OfflineSOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System', $true)
            if ($polKey) {
                foreach ($v in 'Wallpaper', 'WallpaperStyle') {
                    if ($polKey.GetValue($v, $null) -ne $null) { $polKey.DeleteValue($v) }
                }
                $polKey.Close()
            }
            Write-Info "Wallpaper: policy-ключи не ставятся (перерисовка при ресайзе), только Default-профиль (7b)"
        }

        # Очистка AutoLogon — windows-imaging-tools прописывает AutoAdminLogon=1
        # + DefaultUserName/Password для запуска customize-скриптов в build VM.
        # Это критично убрать перед production: иначе клиентская VM при первом boot
        # автологинится без запроса пароля = security hole.
        $wlKey = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('OfflineSOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon', $true)
        if ($wlKey) {
            $wlKey.SetValue('AutoAdminLogon', '0', [Microsoft.Win32.RegistryValueKind]::String)
            foreach ($v in @('DefaultUserName','DefaultPassword','DefaultDomainName','AutoLogonCount','DefaultPasswordEncoded')) {
                try { $wlKey.DeleteValue($v, $false) } catch {}
            }
            $wlKey.Close()
            Write-Info "AutoLogon cleared (AutoAdminLogon=0, DefaultUserName/Password removed)"
        }
    }
    finally {
        Invoke-RegUnloadWithRetry 'HKLM\OfflineSOFTWARE'
    }

    # =========================================================================
    # 7b. Default user NTUSER.DAT — чтобы НОВЫЕ профили получили обои сразу,
    # без gpupdate. Полезно для pool-users.
    # =========================================================================
    $defaultHive = "$winDrive\Users\Default\NTUSER.DAT"
    if (Test-Path $defaultHive) {
        Write-Step "7b/8 Default user hive: wallpaper + RU keyboard layout"
        & reg load HKLM\OfflineDEFAULT "`"$defaultHive`""
        if ($LASTEXITCODE -eq 0) {
            try {
                if ($CustomWallpaperPath -and (Test-Path $CustomWallpaperPath)) {
                    $cpKey = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey('OfflineDEFAULT\Control Panel\Desktop')
                    $cpKey.SetValue('Wallpaper', 'C:\Windows\Web\Wallpaper\vdi-default.jpg', [Microsoft.Win32.RegistryValueKind]::String)
                    $cpKey.SetValue('WallpaperStyle', '2', [Microsoft.Win32.RegistryValueKind]::String)
                    $cpKey.SetValue('TileWallpaper', '0', [Microsoft.Win32.RegistryValueKind]::String)
                    $cpKey.Close()
                    Write-Info "Default user wallpaper set"
                }
                # Russian + English keyboard layout (Preload: 1=EN-US, 2=RU). User toggles via Win+Space.
                $klKey = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey('OfflineDEFAULT\Keyboard Layout\Preload')
                $klKey.SetValue('1', '00000409', [Microsoft.Win32.RegistryValueKind]::String)
                $klKey.SetValue('2', '00000419', [Microsoft.Win32.RegistryValueKind]::String)
                $klKey.Close()
                Write-Info "Default user keyboard: EN-US + RU"
            }
            finally {
                Invoke-RegUnloadWithRetry 'HKLM\OfflineDEFAULT'
            }
        } else {
            Write-Warn "Default NTUSER.DAT load failed — skipping"
        }
    }

    # 7c. .DEFAULT hive (Welcome / login screen keyboard)
    $defHive = "$winDrive\Windows\System32\config\DEFAULT"
    if (Test-Path $defHive) {
        Write-Step "7c/8 .DEFAULT hive: RU keyboard layout (Welcome/login screen)"
        & reg load HKLM\OfflineWelcome "`"$defHive`""
        if ($LASTEXITCODE -eq 0) {
            try {
                $klKey = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey('OfflineWelcome\Keyboard Layout\Preload')
                $klKey.SetValue('1', '00000409', [Microsoft.Win32.RegistryValueKind]::String)
                $klKey.SetValue('2', '00000419', [Microsoft.Win32.RegistryValueKind]::String)
                $klKey.Close()
                Write-Info "Welcome screen keyboard: EN-US + RU"
            }
            finally {
                Invoke-RegUnloadWithRetry 'HKLM\OfflineWelcome'
            }
        }
    }

    # =========================================================================
    # 8. Dismount + convert back
    # =========================================================================
    Write-Step "8/8 Dismount + vhdx → qcow2 compressed (~10-20 мин)"
    Dismount-DiskImage -ImagePath $vhdx | Out-Null

    & $qemuImg convert -p -c -O qcow2 $vhdx $OutputQcow2
    if ($LASTEXITCODE -ne 0) { throw "qemu-img convert (vhdx→qcow2) failed: $LASTEXITCODE" }
    $sz = [math]::Round((Get-Item $OutputQcow2).Length/1GB, 2)
    Write-Info "Output: $OutputQcow2 ($sz GB)"

    # SHA256
    $sha = (Get-FileHash -Algorithm SHA256 $OutputQcow2).Hash
    Write-Info "SHA256: $sha"

    @{
        output = $OutputQcow2
        input = $InputQcow2
        sha256 = $sha
        size_bytes = (Get-Item $OutputQcow2).Length
        injected_at = (Get-Date -Format o)
        cb_init_msi = $cbMsi
    } | ConvertTo-Json | Set-Content "$OutputQcow2.manifest.json" -Encoding utf8

    Write-Step "DONE"
    Write-Info "New QCOW2: $OutputQcow2"
    Write-Info "Манифест: $OutputQcow2.manifest.json"
    Write-Info ""
    Write-Info "Дальше: залить в glance через finalize.ps1 -Phase Upload -Qcow2Path '$OutputQcow2'"
}
finally {
    # Cleanup
    Get-DiskImage -ImagePath $vhdx -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_.Attached) { Dismount-DiskImage -ImagePath $vhdx -ErrorAction SilentlyContinue | Out-Null }
    }
    if (Test-Path $vhdx) {
        try { Remove-Item -Force $vhdx -ErrorAction SilentlyContinue } catch {}
    }
}
