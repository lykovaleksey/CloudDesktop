<#
.SYNOPSIS
    Сборщик эталонного Windows 11 Pro RU образа для VDI / Cloud Desktop.

.DESCRIPTION
    Скрипт-обёртка над windows-imaging-tools (Cloudbase) + наши customize-скрипты.
    Запускается ЛОКАЛЬНО на winbox (LykovAlekseyPC) через RDP-сессию в admin PowerShell.

    Шаги:
      1. Префлайт: Hyper-V, ADK (oscdimg), windows-imaging-tools, диск, ISO, VirtIO.
      2. Монтирует Win11 ISO, авто-детектит ImageIndex для "Windows 11 Pro".
      3. Импортирует WinImageBuilder.psm1.
      4. Вызывает New-WindowsOnlineImage (Hyper-V VM, sysprep, экспорт QCOW2).
      5. На выходе — QCOW2 в -OutputPath, готовый для двухэтапной финализации
         (см. finalize/import-and-snapshot.md).

.PARAMETER IsoPath
    Полный путь к Windows 11 Pro RU ISO. Обязательный.

.PARAMETER VirtioIsoPath
    Путь к virtio-win.iso. По умолчанию: C:\windows-imaging-tools-master\ISO\virtio-win.iso.

.PARAMETER ImageIndex
    Индекс редакции в install.wim. 0 = автоопределение "Windows 11 Pro".

.PARAMETER OutputPath
    Куда положить итоговый QCOW2. По умолчанию автоматически с датой.

.PARAMETER DiskSizeBytes
    Размер виртуального диска в байтах. По умолчанию 50GB.

.PARAMETER MemoryBytes
    RAM сборочной Hyper-V VM в байтах. По умолчанию 4GB.

.PARAMETER CpuCores
    Кол-во vCPU сборочной VM. По умолчанию 2.

.PARAMETER WindowsImagingToolsPath
    Где лежит склонированный github.com/cloudbase/windows-imaging-tools.

.PARAMETER SkipPreflight
    Пропустить префлайт-проверки (по умолчанию они блокируют запуск, если что-то не так).
    Используй только если знаешь, что делаешь.

.PARAMETER PreflightOnly
    Прогнать только префлайт-проверки и выйти. Используется для smoke-теста окружения.

.EXAMPLE
    .\build.ps1 -IsoPath "C:\windows-imaging-tools-master\ISO\Win11_24H2_Russian_x64.iso"

.EXAMPLE
    # Префлайт без реальной сборки
    .\build.ps1 -IsoPath "C:\dummy.iso" -PreflightOnly

.NOTES
    Публичная инструкция:
    https://cloud.vk.com/docs/ru/computing/iaas/how-to-guides/win-image
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$IsoPath,

    [string]$VirtioIsoPath = "C:\windows-imaging-tools-master\ISO\virtio-win.iso",

    [int]$ImageIndex = 0,

    [string]$OutputPath = "",

    [int64]$DiskSizeBytes = 50GB,

    [int64]$MemoryBytes = 4GB,

    [int]$CpuCores = 2,

    [string]$WindowsImagingToolsPath = "C:\windows-imaging-tools-master",

    [string]$CustomResourcesPath = "",

    [switch]$SkipPreflight,

    [switch]$PreflightOnly
)

$ErrorActionPreference = "Stop"

# -------- Логирование --------
# Логи кладём рядом со скриптом (tools/windows-image-builder/logs/),
# чтобы не плодить мусор в $WindowsImagingToolsPath до того, как туда
# склонируют github.com/cloudbase/windows-imaging-tools. Логи в .gitignore.
$logDir = Join-Path $PSScriptRoot "logs"
if (-not (Test-Path $logDir)) {
    New-Item -ItemType Directory -Path $logDir -Force | Out-Null
}
$logFile = Join-Path $logDir ("build-{0}.log" -f (Get-Date -Format "yyyyMMdd-HHmmss"))
try { Stop-Transcript | Out-Null } catch {}
Start-Transcript -Path $logFile -Append | Out-Null

function Write-Step($msg) {
    Write-Host ("[{0}] === {1} ===" -f (Get-Date -Format o), $msg) -ForegroundColor Cyan
}

function Write-Info($msg) {
    Write-Host ("[{0}] {1}" -f (Get-Date -Format o), $msg)
}

function Write-Fail($msg) {
    Write-Host ("[{0}] FAIL: {1}" -f (Get-Date -Format o), $msg) -ForegroundColor Red
}

try {
    Write-Step "build.ps1 start"
    Write-Info "Хост: $env:COMPUTERNAME"
    Write-Info "OS: $((Get-CimInstance Win32_OperatingSystem).Caption)"
    Write-Info "Лог: $logFile"

    # =========================================================================
    # Preflight checks — Phase 0
    # =========================================================================
    if (-not $SkipPreflight) {
        Write-Step "Preflight: проверка окружения"

        $preflightErrors = @()

        # 1. Admin PowerShell
        $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
        if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            $preflightErrors += "PowerShell запущен НЕ от Администратора. Запусти 'Run as Administrator'."
        } else {
            Write-Info "PowerShell elevated: OK"
        }

        # 2. Hyper-V
        $vmms = Get-Service vmms -ErrorAction SilentlyContinue
        if (-not $vmms) {
            $preflightErrors += "Hyper-V не установлен. Включи через 'Turn Windows features on/off' → Hyper-V, либо: Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All (требует reboot)."
        } elseif ($vmms.Status -ne 'Running') {
            $preflightErrors += "Hyper-V VMMS service не в Running ($($vmms.Status)). Start-Service vmms."
        } else {
            Write-Info "Hyper-V VMMS: Running"
        }

        # 3. Windows ADK (oscdimg)
        $oscdimg = Get-Command oscdimg.exe -ErrorAction SilentlyContinue
        if (-not $oscdimg) {
            $adkBase = 'C:\Program Files (x86)\Windows Kits\10\Assessment and Deployment Kit\Deployment Tools'
            $candidates = @(
                Join-Path $adkBase 'amd64\Oscdimg\oscdimg.exe'
                Join-Path $adkBase 'x86\Oscdimg\oscdimg.exe'
            )
            $found = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
            if ($found) {
                Write-Info "oscdimg найден (не в PATH): $found"
                $env:Path = "$([System.IO.Path]::GetDirectoryName($found));$env:Path"
            } else {
                $preflightErrors += "Windows ADK (oscdimg) не найден. Установи Windows ADK с https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install. Минимум — компоненты 'Deployment Tools' и 'Windows PE'."
            }
        } else {
            Write-Info "oscdimg: $($oscdimg.Source)"
        }

        # 4. windows-imaging-tools
        $wibPsm = Join-Path $WindowsImagingToolsPath "WinImageBuilder.psm1"
        if (-not (Test-Path $wibPsm)) {
            $preflightErrors += "windows-imaging-tools не найден в $WindowsImagingToolsPath. Склонируй: git clone https://github.com/cloudbase/windows-imaging-tools.git $WindowsImagingToolsPath"
        } else {
            Write-Info "windows-imaging-tools: $wibPsm"
        }

        # 5. Свободное место на диске (нужно ~80 GB)
        $cDrive = Get-PSDrive C
        $freeGB = [math]::Round($cDrive.Free / 1GB, 1)
        if ($freeGB -lt 80) {
            $preflightErrors += "Мало места на C: $freeGB GB. Нужно ~80 GB (ISO + VM disk + промежуточный QCOW2 + логи)."
        } else {
            Write-Info "Свободно на C: $freeGB GB"
        }

        # 6. ISO Windows 11
        if (-not (Test-Path $IsoPath)) {
            $preflightErrors += "ISO не найден: $IsoPath"
        } else {
            $isoSizeGB = [math]::Round((Get-Item $IsoPath).Length / 1GB, 2)
            Write-Info "ISO: $IsoPath ($isoSizeGB GB)"
        }

        # 7. VirtIO ISO
        if (-not (Test-Path $VirtioIsoPath)) {
            $preflightErrors += "VirtIO ISO не найден: $VirtioIsoPath. Скачай stable virtio-win.iso: https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso"
        } else {
            Write-Info "VirtIO ISO: $VirtioIsoPath"
        }

        if ($preflightErrors.Count -gt 0) {
            Write-Fail "Префлайт не пройден:"
            $preflightErrors | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
            throw "Префлайт-проверки не пройдены. Исправь и перезапусти."
        }

        Write-Info "Preflight: PASS"
    } else {
        Write-Info "Префлайт пропущен по флагу -SkipPreflight"
    }

    # =========================================================================
    # Идемпотентный патч windows-imaging-tools под Win11 client OS — Phase 0.5
    # =========================================================================
    # Logon.ps1 при first-logon на Win11 client падает в Import-Module ini.psm1 →
    # Add-Type -Language CSharp → CreateTempDirectoryWithAce, потому что профиль
    # Администратора ещё создаётся и %USERPROFILE%\AppData\Local\Temp недоступен.
    # Прокидываем $env:TEMP в C:\Windows\Temp в самом верху Logon.ps1.
    $logonPs1 = Join-Path $WindowsImagingToolsPath 'UnattendResources\Logon.ps1'
    if (Test-Path $logonPs1) {
        $content = Get-Content -Raw -Path $logonPs1
        if ($content -notmatch 'VDI-PATCH-TEMP-ENV') {
            Write-Step "Патч Logon.ps1 (TEMP env-vars для Win11 first-logon)"
            $patch = @"
### VDI-PATCH-TEMP-ENV ###
# Win11 client OS, OOBE-first-logon: профиль Администратора только что создан,
# `$env:TEMP/`$TMP указывают на ещё-не-готовый %USERPROFILE%\AppData\Local\Temp.
# Add-Type -Language CSharp падает на CreateTempDirectoryWithAce (ACE → SID invalid).
# Форсируем системный Temp до того, как ini.psm1 (Import-Module → Add-Type) загрузится.
`$env:TEMP = 'C:\Windows\Temp'
`$env:TMP  = 'C:\Windows\Temp'
if (-not (Test-Path `$env:TEMP)) { New-Item -ItemType Directory -Path `$env:TEMP -Force | Out-Null }
### /VDI-PATCH-TEMP-ENV ###


"@
            [System.IO.File]::WriteAllText($logonPs1, $patch + $content, [System.Text.UTF8Encoding]::new($true))
            Write-Info "Logon.ps1 пропатчен."
        } else {
            Write-Info "Logon.ps1 уже содержит VDI-PATCH-TEMP-ENV — пропускаем."
        }
    }

    # Patch Specialize.ps1: включить Administrator account по RID 500 ДО oobeSystem AutoLogon.
    # Без этого на Win11 client built-in Administrator отключён → AutoLogon не срабатывает →
    # VM висит на login screen и требует ручного логина. Враппер try/catch — чтобы не сломать
    # weak-typed PS у Cloudbase Solutions.
    $specPs1 = Join-Path $WindowsImagingToolsPath 'UnattendResources\Specialize.ps1'
    if (Test-Path $specPs1) {
        $content = Get-Content -Raw -Path $specPs1
        if ($content -notmatch 'VDI-PATCH-ENABLE-ADMIN') {
            Write-Step "Патч Specialize.ps1 (Enable-LocalUser Administrator по RID 500)"
            $patch = @'
    ### VDI-PATCH-ENABLE-ADMIN ###
    $adminLog = 'C:\Windows\Setup\Scripts\specialize-enable-admin.log'
    if (-not (Test-Path 'C:\Windows\Setup\Scripts')) { New-Item -ItemType Directory -Path 'C:\Windows\Setup\Scripts' -Force | Out-Null }
    try {
        Get-LocalUser -ErrorAction Stop | Where-Object { $_.SID.Value -like 'S-1-5-21-*-500' } | ForEach-Object {
            Enable-LocalUser -SID $_.SID -ErrorAction SilentlyContinue
            "Administrator account (SID $($_.SID.Value), name '$($_.Name)') enabled" | Out-File $adminLog -Append
        }
    } catch {
        & cmd.exe /c "net user Administrator /active:yes" 2>&1 | Out-File $adminLog -Append
        & cmd.exe /c "net user Администратор /active:yes" 2>&1 | Out-File $adminLog -Append
    }
    ### /VDI-PATCH-ENABLE-ADMIN ###

'@
            # Вставляем сразу после первого `try {` в файле
            $patched = $content -replace '(\$ErrorActionPreference\s*=\s*"Stop"\s*\r?\n\s*try\s*\{\s*\r?\n)', "`$1$patch"
            [System.IO.File]::WriteAllText($specPs1, $patched, [System.Text.UTF8Encoding]::new($true))
            Write-Info "Specialize.ps1 пропатчен."
        } else {
            Write-Info "Specialize.ps1 уже содержит VDI-PATCH-ENABLE-ADMIN — пропускаем."
        }
    }

    # Patch WinImageBuilder.psm1: tihaya polling-loop ожидания sysprep.
    # Get-VMIntegrationService -Name "Key-Value Pair Exchange" на локализованной
    # Hyper-V (RU) кидает terminating-ошибку (модуль ставит EAP=Stop), которая
    # ловится во внешнем try/catch и пишет "Could not retrieve VM runtime logs"
    # каждую секунду на всю online-фазу. Добавляем -ErrorAction SilentlyContinue
    # → возврат $null → continue без захода в catch → консоль чистая.
    $wibPsm1 = Join-Path $WindowsImagingToolsPath 'WinImageBuilder.psm1'
    if (Test-Path $wibPsm1) {
        $content = Get-Content -Raw -Path $wibPsm1
        if ($content -notmatch 'VDI-PATCH-KVP-SILENT') {
            $needle  = '!(Get-VMIntegrationService $Name -Name "Key-Value Pair Exchange").Enabled'
            $replace = '!(Get-VMIntegrationService $Name -Name "Key-Value Pair Exchange" -ErrorAction SilentlyContinue).Enabled  # VDI-PATCH-KVP-SILENT'
            if ($content.Contains($needle)) {
                Write-Step "Патч WinImageBuilder.psm1 (-ErrorAction SilentlyContinue в polling-loop)"
                $patched = $content.Replace($needle, $replace)
                [System.IO.File]::WriteAllText($wibPsm1, $patched, [System.Text.UTF8Encoding]::new($true))
                Write-Info "WinImageBuilder.psm1 пропатчен."
            } else {
                Write-Info "Pattern для VDI-PATCH-KVP-SILENT в WinImageBuilder.psm1 не найден (видимо upstream поменялся) — пропускаем, спам в логе возможен."
            }
        } else {
            Write-Info "WinImageBuilder.psm1 уже содержит VDI-PATCH-KVP-SILENT — пропускаем."
        }
    }

    # Patch WinImageBuilder.psm1 (Create-BCDBootConfig): фикс bcdboot c0000035.
    # На этом классе хостов offline BIOS-bcdboot после неудачной 1-й попытки оставляет
    # загруженным раздел реестра HKLM\BCD00000000; retry (bcdboot из хоста) падает при
    # создании BCD-store с c0000035 (STATUS_OBJECT_NAME_COLLISION), и вся сборка умирает
    # на Create-BCDBootConfig сразу после Apply-Image. Две правки:
    #   1) выгрузить залипший хайв ПЕРЕД retry — retry больше не конфликтует;
    #   2) если store всё же создан (${systemDrive}\boot\BCD есть) — продолжить, несмотря
    #      на ненулевой код возврата (он тут часто ложный).
    if (Test-Path $wibPsm1) {
        $content = Get-Content -Raw -Path $wibPsm1
        if ($content -notmatch 'VDI-PATCH-BCD') {
            $n1 = 'Write-Log "Retrying with bcdboot.exe from host"'
            $r1 = '& reg unload "HKLM\BCD00000000" 2>&1 | Out-Null; Write-Log "Retrying with bcdboot.exe from host"  # VDI-PATCH-BCD (unload stale hive -> no c0000035)'
            $n2 = 'throw "BCDBoot failed with error: $bcdbootOutput"'
            $r2 = 'if (Test-Path (Join-Path $systemDrive "boot\BCD")) { Write-Log "VDI-PATCH-BCD: BCD store exists despite bcdboot exit code - continuing." } else { throw "BCDBoot failed with error: $bcdbootOutput" }'
            if ($content.Contains($n1) -and $content.Contains($n2)) {
                Write-Step "Патч WinImageBuilder.psm1 (Create-BCDBootConfig — фикс bcdboot c0000035)"
                $patched = $content.Replace($n1, $r1).Replace($n2, $r2)
                [System.IO.File]::WriteAllText($wibPsm1, $patched, [System.Text.UTF8Encoding]::new($true))
                Write-Info "WinImageBuilder.psm1 (bcdboot) пропатчен."
            } else {
                Write-Info "WARN: pattern для VDI-PATCH-BCD не найден (upstream изменился) — возможен bcdboot c0000035, см. Troubleshooting в README."
            }
        } else {
            Write-Info "WinImageBuilder.psm1 уже содержит VDI-PATCH-BCD — пропускаем."
        }
    }

    # Patch Logon.ps1 (часть 2): не убивать сборку при сбое Cloudbase-Init MSI.
    # На Win11 24H2 build 26100 MSI валится в JScript CustomAction
    # GenerateCloudbaseInitConfFile с 0x800A0005 (upstream bug, не зависит от
    # use_local_system / beta_release). Без этого патча Logon.ps1 throw'ит и
    # sysprep не происходит. С патчем — фейл MSI логируется как WARNING, скрипт
    # идёт дальше к sysprep. CB-Init доустанавливается на двухэтапной финализации
    # в OpenStack (см. finalize/import-and-snapshot.md).
    if (Test-Path $logonPs1) {
        $content = Get-Content -Raw -Path $logonPs1
        if ($content -notmatch 'VDI-PATCH-CBINIT-NONFATAL') {
            # Маркер искать в файле, потому что блок многострочный и сложно матчить ровно.
            # Если auto-патч надо применить с нуля (например, после re-clone) — оператор
            # перепатчит вручную или возьмёт уже-пропатченный Logon.ps1 из коммита.
            Write-Info "WARN: Logon.ps1 не содержит VDI-PATCH-CBINIT-NONFATAL. CB-Init MSI fail убьёт сборку. Применить патч из коммита 8a... вручную перед запуском."
        } else {
            Write-Info "Logon.ps1 уже содержит VDI-PATCH-CBINIT-NONFATAL — пропускаем."
        }
    }

    if ($PreflightOnly) {
        Write-Step "PreflightOnly=true — выход без сборки"
        return
    }

    # =========================================================================
    # Auto-detect ImageIndex для Windows 11 Pro — Phase 1
    # =========================================================================
    Write-Step "Монтирование ISO и определение ImageIndex"

    $mounted = $null
    try {
        $mounted = Mount-DiskImage -ImagePath $IsoPath -PassThru
        Start-Sleep -Seconds 2
        $isoDriveLetter = ($mounted | Get-Volume).DriveLetter
        if (-not $isoDriveLetter) {
            throw "Не удалось определить букву диска смонтированного ISO."
        }
        $wimPath = "${isoDriveLetter}:\sources\install.wim"
        $esdPath = "${isoDriveLetter}:\sources\install.esd"
        $sourceImg = $null
        $isEsd = $false
        if (Test-Path $wimPath) {
            $sourceImg = $wimPath
        } elseif (Test-Path $esdPath) {
            Write-Info "Обнаружен install.esd (LZMS-сжатый). Нужную редакцию экспортируем в полноценный WIM."
            $sourceImg = $esdPath
            $isEsd = $true
        } else {
            throw "Не найден install.wim / install.esd в $isoDriveLetter`:\sources\"
        }
        Write-Info "Source image: $sourceImg"

        $images = Get-WindowsImage -ImagePath $sourceImg
        Write-Info "Редакции в образе:"
        $images | ForEach-Object {
            Write-Info ("  [{0}] {1}" -f $_.ImageIndex, $_.ImageName)
        }

        if ($ImageIndex -le 0) {
            $pro = $images | Where-Object { $_.ImageName -match 'Windows 11 Pro' -and $_.ImageName -notmatch 'Education|Workstation|N\b' } | Select-Object -First 1
            if (-not $pro) {
                throw "Не найдена редакция 'Windows 11 Pro' в ISO. Укажи -ImageIndex явно."
            }
            $ImageIndex = $pro.ImageIndex
            $editionName = $pro.ImageName
            Write-Info "Авто-выбрана редакция: [$ImageIndex] $editionName"
        } else {
            $editionName = ($images | Where-Object { $_.ImageIndex -eq $ImageIndex }).ImageName
            Write-Info "Используем явно заданный ImageIndex=$ImageIndex ($editionName)"
        }

        # WIM нужен локально (после Dismount-DiskImage путь на ISO пропадёт).
        # Из ESD экспортируем только выбранную редакцию → install.wim с одним индексом.
        $localWim = Join-Path $WindowsImagingToolsPath "install.wim"
        if (Test-Path $localWim) { Remove-Item $localWim -Force }
        if ($isEsd) {
            Write-Info "Export-WindowsImage: ESD[$ImageIndex] '$editionName' → $localWim (maximum compression, ~5-15 мин)..."
            Export-WindowsImage -SourceImagePath $sourceImg -SourceIndex $ImageIndex -DestinationImagePath $localWim -CompressionType "Max" | Out-Null
            # В новом WIM редакция теперь под индексом 1
            $ImageIndex = 1
            Write-Info "Готово. В $localWim редакция '$editionName' = индекс 1."
        } else {
            Write-Info "Копирую WIM в $localWim..."
            Copy-Item -Path $sourceImg -Destination $localWim -Force
        }
        $wimForBuild = $localWim
    }
    finally {
        if ($mounted) {
            Write-Info "Размонтирование ISO..."
            Dismount-DiskImage -ImagePath $IsoPath | Out-Null
        }
    }

    # =========================================================================
    # OutputPath
    # =========================================================================
    if ([string]::IsNullOrWhiteSpace($OutputPath)) {
        $imgDir = Join-Path $WindowsImagingToolsPath "IMG"
        if (-not (Test-Path $imgDir)) { New-Item -ItemType Directory -Path $imgDir -Force | Out-Null }
        $OutputPath = Join-Path $imgDir ("win11-pro-ru-{0}.qcow2" -f (Get-Date -Format "yyyyMMdd-HHmm"))
    }
    Write-Info "Output QCOW2: $OutputPath"

    # =========================================================================
    # Импорт модулей и генерация INI-конфига — Phase 2
    # =========================================================================
    Write-Step "Импорт WinImageBuilder.psm1 + ini.psm1"
    Import-Module (Join-Path $WindowsImagingToolsPath "WinImageBuilder.psm1") -Force -DisableNameChecking
    Import-Module (Join-Path $WindowsImagingToolsPath "UnattendResources\ini.psm1") -Force

    # Выбор Hyper-V VSwitch для сборочной VM (нужен для интернета: cloudbase-init,
    # qemu-ga, наши PS7/RSAT/.NET8). Приоритет: External → "Default Switch" (NAT) + force.
    Write-Step "Выбор Hyper-V VSwitch"
    $allSwitches = @(Get-VMSwitch -ErrorAction Stop)
    $extSwitch = $allSwitches | Where-Object { $_.SwitchType -eq 'External' } | Select-Object -First 1
    $useForce = $false
    if ($extSwitch) {
        $switchName = $extSwitch.Name
        Write-Info "External switch: $switchName"
    } else {
        $defSwitch = $allSwitches | Where-Object { $_.Name -eq 'Default Switch' } | Select-Object -First 1
        if (-not $defSwitch) {
            $defSwitch = $allSwitches | Where-Object { $_.SwitchType -eq 'Internal' } | Select-Object -First 1
        }
        if (-not $defSwitch) {
            throw "Не найден ни External, ни 'Default Switch' Hyper-V-свитч. Создай External: New-VMSwitch -Name ext -NetAdapterName <Ethernet> -AllowManagementOS `$true"
        }
        $switchName = $defSwitch.Name
        $useForce = $true
        Write-Info "External switch не найден — используем '$switchName' ($($defSwitch.SwitchType)) с force=True. Интернет в VM — через NAT."
    }

    $customizeDir = (Resolve-Path (Join-Path $PSScriptRoot "customize")).Path
    Write-Info "Custom scripts dir: $customizeDir"
    Get-ChildItem -Path $customizeDir -Filter "Run*.ps1" | ForEach-Object { Write-Info "  hook: $($_.Name)" }

    # Генерация INI: создаём дефолтный, потом переопределяем нужные ключи
    $cfgPath = Join-Path $logDir ("win11-build-config-{0}.ini" -f (Get-Date -Format "yyyyMMdd-HHmm"))
    Write-Step "Генерация конфига $cfgPath"
    New-WindowsImageConfig -ConfigFilePath $cfgPath | Out-Null

    # Временный пароль админа сборочной VM (sysprep + cloudbase-init сбросят на first-boot у клиента)
    $tempAdminPwd = 'Build-Win11-' + (Get-Random -Maximum 99999) + '!'

    # Массив хэш-таблиц (НЕ массив массивов — PowerShell уплощает вложенные массивы!)
    $iniValues = @(
        @{ S='DEFAULT'; K='wim_file_path';                V=$wimForBuild }
        @{ S='DEFAULT'; K='image_name';                   V=$editionName }
        @{ S='DEFAULT'; K='image_path';                   V=$OutputPath }
        @{ S='DEFAULT'; K='virtual_disk_format';          V='QCOW2' }
        @{ S='DEFAULT'; K='image_type';                   V='KVM' }            # выход — QCOW2 для OpenStack/KVM, ставятся VirtIO-драйверы
        @{ S='DEFAULT'; K='disk_layout';                  V='BIOS' }           # VK Cloud dock: UEFI не поддерживается. Win11 в BIOS через LabConfig bypass.
        @{ S='DEFAULT'; K='product_key';                  V='""' }             # без ключа — лицензирование на клиенте (BR)
        @{ S='DEFAULT'; K='force';                        V=$(if ($useForce) { 'True' } else { 'False' }) }
        @{ S='DEFAULT'; K='compress_qcow2';               V='True' }            # qemu-img сжатие — образ меньше
        @{ S='DEFAULT'; K='shrink_image_to_minimum_size'; V='True' }
        @{ S='DEFAULT'; K='enable_administrator_account'; V='True' }            # Win11 client: нужно для autologin при online-сборке
        @{ S='DEFAULT'; K='disable_first_logon_animation';V='True' }
        @{ S='DEFAULT'; K='enable_custom_wallpaper';      V='True' }            # ставим свои обои если есть resources\custom-wallpaper.jpg
        @{ S='DEFAULT'; K='wallpaper_path';               V=$(if (Test-Path "$WindowsImagingToolsPath\resources\custom-wallpaper.jpg") { "$WindowsImagingToolsPath\resources\custom-wallpaper.jpg" } else { '""' }) }
        @{ S='DEFAULT'; K='custom_scripts_path';          V=$customizeDir }
        @{ S='vm';      K='administrator_password';        V=$tempAdminPwd }
        @{ S='vm';      K='external_switch';              V=$switchName }
        @{ S='vm';      K='cpu_count';                    V="$CpuCores" }
        @{ S='vm';      K='ram_size';                     V="$MemoryBytes" }
        @{ S='vm';      K='disk_size';                    V="$DiskSizeBytes" }
        @{ S='drivers'; K='virtio_iso_path';              V=$VirtioIsoPath }
        @{ S='custom';  K='install_qemu_ga';              V='True' }            # QEMU Guest Agent — встроенная установка windows-imaging-tools
        @{ S='updates'; K='install_updates';              V='False' }           # обновления — на клиенте через Windows Update/KMS
        @{ S='updates'; K='purge_updates';                V='False' }
        @{ S='sysprep'; K='run_sysprep';                  V='True' }
        @{ S='sysprep'; K='disable_swap';                 V='True' }            # иначе first-boot может упасть по месту
        @{ S='sysprep'; K='persist_drivers_install';      V='False' }           # образ деплоится на другое железо
        # Cloudbase-Init на Win11 24H2: 1.1.8 stable + beta MSI оба валятся в JScript
        # CustomAction GenerateCloudbaseInitConfFile с 0x800A0005 ("Недопустимый вызов
        # или аргумент процедуры") когда use_local_system=True. Возможно, JScript
        # идёт по ветке, которая на 24H2 ломается. Пробуем False — пусть MSI создаст
        # стандартного service-user 'cloudbase-init' (BR этому не противоречит).
        @{ S='cloudbase_init'; K='cloudbase_init_use_local_system'; V='False' }
        @{ S='cloudbase_init'; K='beta_release'; V='True' }
    )
    # Доп. ресурсы (инсталляторы ПО) — windows-imaging-tools копирует их в образ как
    # CustomResources, откуда RunBeforeSysprep.ps1 ставит тихо (Office 2019, CODI MSI).
    # Пусто -> секцию не добавляем.
    if ($CustomResourcesPath -and (Test-Path $CustomResourcesPath)) {
        $iniValues += @{ S='DEFAULT'; K='custom_resources_path'; V=$CustomResourcesPath }
    }
    foreach ($v in $iniValues) {
        Set-IniFileValue -Path $cfgPath -Section $v.S -Key $v.K -Value $v.V | Out-Null
        $shown = if ($v.K -eq 'administrator_password') { '***' } else { $v.V }
        Write-Info ("  [{0}] {1} = {2}" -f $v.S, $v.K, $shown)
    }

    Write-Step "New-WindowsOnlineImage start (Hyper-V VM → install → customize → sysprep → QCOW2; ~60-120 мин)"
    # windows-imaging-tools полагается на $ErrorActionPreference='Continue': его polling-loop
    # ловит Get-VMIntegrationService 'not found' как non-terminating. Под нашим 'Stop' это
    # превращается в спам "Could not retrieve VM runtime logs" + PS>TerminatingError каждую
    # секунду. Поэтому на время вызова — Continue (реальные throw всё равно поднимутся в catch).
    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        New-WindowsOnlineImage -ConfigFilePath $cfgPath
    } finally {
        $ErrorActionPreference = $prevEAP
    }

    # =========================================================================
    # Post-build: размер, sha256
    # =========================================================================
    if (Test-Path $OutputPath) {
        $sz = (Get-Item $OutputPath).Length
        $szGB = [math]::Round($sz / 1GB, 2)
        Write-Step "Сборка завершена"
        Write-Info "QCOW2: $OutputPath ($szGB GB)"
        Write-Info "SHA256:"
        $sha = (Get-FileHash -Algorithm SHA256 -Path $OutputPath).Hash
        Write-Info "  $sha"

        $manifestPath = "$OutputPath.manifest.json"
        @{
            output = $OutputPath
            size_bytes = $sz
            sha256 = $sha
            iso_source = $IsoPath
            edition = $editionName
            image_index = $ImageIndex
            built_at = (Get-Date -Format o)
            built_on = $env:COMPUTERNAME
        } | ConvertTo-Json | Set-Content -Path $manifestPath -Encoding utf8
        Write-Info "Manifest: $manifestPath"

        Write-Info "Дальше — publish-image.ps1 (inject + импорт в OpenStack, проект <your_project_id>)."
    } else {
        throw "QCOW2 не создан: $OutputPath. Проверь $logFile."
    }
}
catch {
    Write-Fail $_.Exception.Message
    Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray
    exit 1
}
finally {
    try { Stop-Transcript | Out-Null } catch {}
}
