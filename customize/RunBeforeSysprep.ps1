<#
.SYNOPSIS
    Хук windows-imaging-tools: установка базовых Windows-фич перед sysprep.

.DESCRIPTION
    ВНИМАНИЕ: имя файла обязано быть RunBeforeSysprep.ps1 — windows-imaging-tools
    подхватывает custom-скрипты из custom_scripts_path только по фиксированным именам
    (RunBeforeWindowsUpdates.ps1, RunAfterCloudbaseInitInstall.ps1, RunBeforeSysprep.ps1,
    RunAfterSysprep.ps1 и т.п.) и запускает их через Logon.ps1 внутри сборочной VM.

    Этот хук выполняется ВНУТРИ собираемой Hyper-V VM, ПОСЛЕ установки Cloudbase-Init
    и QEMU Guest Agent (install_qemu_ga=True), но ДО sysprep. Ставит то, что должно
    быть «из коробки» у Win11 для VDI:
    - .NET Framework 4.8 — проверка (на Win11 24H2 уже есть).
    - PowerShell 7 — MSI с GitHub releases.
    - .NET 8 Desktop Runtime — для современных .NET-приложений.
    - RSAT-минимум (ActiveDirectory, GroupPolicy) — для клиентского join-to-AD.

    Что НЕ здесь (см. BR / build.ps1 INI-конфиг):
    - QEMU Guest Agent — install_qemu_ga=True (встроенная установка windows-imaging-tools).
    - VirtIO-драйверы — virtio_iso_path в конфиге (offline-инъекция в образ).
    - Cloud Desktop Agent, vGPU NVIDIA — через software-service при создании рабочего стола.

    Идемпотентность: каждый шаг проверяет, не установлено ли уже, прежде чем ставить.

.NOTES
    Требует интернет в гостевой VM на момент исполнения (Hyper-V Default Switch / external
    switch даёт его через NAT). Если интернет недоступен — шаги логируются как WARN и
    скрипт продолжается; критические компоненты (PS7) можно положить заранее
    в C:\windows-imaging-tools-master\resources\ (fallback).
#>

$ErrorActionPreference = "Stop"
$logFile = "C:\Windows\Setup\Scripts\custom-install.log"
$scriptName = $MyInvocation.MyCommand.Name
$logDir = Split-Path $logFile -Parent
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }
Start-Transcript -Path $logFile -Append | Out-Null
Write-Host "[$(Get-Date -Format o)] === $scriptName start ==="

# Версии (можно поправить здесь, не трогая логику)
$pwsh7Url = "https://github.com/PowerShell/PowerShell/releases/download/v7.4.6/PowerShell-7.4.6-win-x64.msi"
$pwsh7Msi = "C:\Windows\Temp\PowerShell-7.4.6-win-x64.msi"
$pwsh7FallbackResource = "C:\windows-imaging-tools-master\resources\PowerShell-7.4.6-win-x64.msi"

$dotnet8Url = "https://aka.ms/dotnet/8.0/windowsdesktop-runtime-win-x64.exe"
$dotnet8Exe = "C:\Windows\Temp\windowsdesktop-runtime-8-x64.exe"
$dotnet8FallbackResource = "C:\windows-imaging-tools-master\resources\windowsdesktop-runtime-8-x64.exe"

function Try-Download($url, $dest, $fallback) {
    if (Test-Path $dest) { return $true }
    try {
        Write-Host "[$(Get-Date -Format o)] Скачиваю $url..."
        # TLS 1.2 для GitHub
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12 -bor [System.Net.SecurityProtocolType]::Tls13
        Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing -TimeoutSec 300
        return $true
    } catch {
        Write-Host "[$(Get-Date -Format o)] WARN: скачать не удалось ($($_.Exception.Message))."
        if ($fallback -and (Test-Path $fallback)) {
            Write-Host "[$(Get-Date -Format o)] Использую локальный fallback: $fallback"
            Copy-Item -Path $fallback -Destination $dest -Force
            return $true
        }
        return $false
    }
}

function Install-Msi($msiPath, $logName) {
    $msiLog = "C:\Windows\Setup\Scripts\$logName.log"
    $argList = "/i `"$msiPath`" /quiet /norestart /l*v `"$msiLog`""
    $p = Start-Process -FilePath "msiexec.exe" -ArgumentList $argList -Wait -PassThru
    return $p.ExitCode
}

try {
    # =========================================================================
    # 1. .NET Framework 4.8 (на Win11 уже есть, но проверяем)
    # =========================================================================
    Write-Host "[$(Get-Date -Format o)] Проверка .NET Framework 4.8..."
    try {
        $ndp = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -Name Release -ErrorAction Stop
        if ($ndp.Release -ge 528040) {
            Write-Host "[$(Get-Date -Format o)] .NET Framework 4.8+ установлен (Release=$($ndp.Release))."
        } else {
            Write-Host "[$(Get-Date -Format o)] WARN: .NET Framework < 4.8 (Release=$($ndp.Release)). На Win11 это аномалия — проверь."
        }
    } catch {
        Write-Host "[$(Get-Date -Format o)] WARN: не удалось прочитать .NET Framework версию: $($_.Exception.Message)"
    }

    # =========================================================================
    # 2. PowerShell 7
    # =========================================================================
    Write-Host "[$(Get-Date -Format o)] Проверка PowerShell 7..."
    $pwshInstalled = Test-Path "C:\Program Files\PowerShell\7\pwsh.exe"
    if ($pwshInstalled) {
        Write-Host "[$(Get-Date -Format o)] PowerShell 7 уже установлен — пропускаем."
    } else {
        if (Try-Download -url $pwsh7Url -dest $pwsh7Msi -fallback $pwsh7FallbackResource) {
            Write-Host "[$(Get-Date -Format o)] Установка PowerShell 7..."
            $code = Install-Msi -msiPath $pwsh7Msi -logName "pwsh7-install"
            Write-Host "[$(Get-Date -Format o)] msiexec exit: $code"
            if ($code -ne 0 -and $code -ne 3010) {
                throw "Установка PowerShell 7 вернула код $code. См. C:\Windows\Setup\Scripts\pwsh7-install.log."
            }
        } else {
            Write-Host "[$(Get-Date -Format o)] WARN: PowerShell 7 не установлен (нет сети и нет fallback в $pwsh7FallbackResource)."
        }
    }

    # =========================================================================
    # 3. .NET 8 Desktop Runtime (опционально)
    # =========================================================================
    Write-Host "[$(Get-Date -Format o)] Проверка .NET 8 Desktop Runtime..."
    $dotnet8Installed = $false
    try {
        $dotnetCmd = Get-Command dotnet.exe -ErrorAction SilentlyContinue
        if ($dotnetCmd) {
            $runtimes = & dotnet --list-runtimes 2>&1
            if ($runtimes -match 'Microsoft\.WindowsDesktop\.App 8\.') {
                $dotnet8Installed = $true
                Write-Host "[$(Get-Date -Format o)] .NET 8 Desktop Runtime уже установлен."
            }
        }
    } catch {
        Write-Host "[$(Get-Date -Format o)] dotnet.exe пока недоступен — поставим."
    }

    if (-not $dotnet8Installed) {
        if (Try-Download -url $dotnet8Url -dest $dotnet8Exe -fallback $dotnet8FallbackResource) {
            Write-Host "[$(Get-Date -Format o)] Установка .NET 8 Desktop Runtime..."
            $p = Start-Process -FilePath $dotnet8Exe -ArgumentList "/install /quiet /norestart" -Wait -PassThru
            Write-Host "[$(Get-Date -Format o)] exit: $($p.ExitCode)"
            if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) {
                Write-Host "[$(Get-Date -Format o)] WARN: .NET 8 installer вернул $($p.ExitCode). Не критично, продолжаем."
            }
        } else {
            Write-Host "[$(Get-Date -Format o)] WARN: .NET 8 Runtime не установлен (нет сети и нет fallback)."
        }
    }

    # =========================================================================
    # 4. RSAT (Features on Demand)
    # =========================================================================
    Write-Host "[$(Get-Date -Format o)] Установка RSAT (ActiveDirectory, GroupPolicy)..."
    $rsatCaps = @(
        'Rsat.ActiveDirectory.DS-LDS.Tools~~~~0.0.1.0',
        'Rsat.GroupPolicy.Management.Tools~~~~0.0.1.0'
    )
    foreach ($cap in $rsatCaps) {
        try {
            $current = Get-WindowsCapability -Online -Name $cap -ErrorAction Stop
            if ($current.State -eq 'Installed') {
                Write-Host "[$(Get-Date -Format o)] $cap уже Installed."
                continue
            }
            Add-WindowsCapability -Online -Name $cap -ErrorAction Stop | Out-Null
            Write-Host "[$(Get-Date -Format o)] $cap установлен."
        } catch {
            Write-Host "[$(Get-Date -Format o)] WARN: не удалось установить $cap : $($_.Exception.Message)"
            # RSAT требует интернет/WSUS. Не критично — клиент сможет доустановить.
        }
    }

    # =========================================================================
    # 5. Прикладное ПО из CustomResources (Office 2019 + CODI MSI).
    #    Каждый шаг НЕ фатален: WARN и продолжаем, чтобы не терять всю сборку.
    #    ВАЖНО (Office): локальный источник ODT должен быть ОФЛАЙН-ПОЛНЫМ (с s*.cab),
    #    иначе ODT в ВМ без интернета падает 30182 — см. README «Запекание своего ПО».
    # =========================================================================
    $resourcesDir    = Split-Path $PSScriptRoot -Parent          # ...\CustomScripts -> ...\ (resourcesDir)
    $customResources = Join-Path $resourcesDir 'CustomResources'
    Write-Host "[$(Get-Date -Format o)] CustomResources: $customResources (exists=$(Test-Path $customResources))"

    # --- Office 2019 Standard (офлайн, локальный SourcePath) ---
    try {
        $officeSrc   = Join-Path $customResources 'office'
        $officeSetup = Join-Path $officeSrc 'setup.exe'
        if (Test-Path $officeSetup) {
            Write-Host "[$(Get-Date -Format o)] Установка Office 2019 Standard (офлайн)..."
            $cfg = Join-Path $env:TEMP 'office-configure-local.xml'
            $xml = @"
<Configuration>
  <Add OfficeClientEdition="32" Version="16.0.10366.20016" Channel="PerpetualVL2019" AllowCdnFallback="False" SourcePath="$officeSrc">
    <Product ID="Standard2019Volume">
      <Language ID="ru-ru" />
    </Product>
  </Add>
  <Display Level="None" AcceptEULA="TRUE" />
  <Property Name="AUTOACTIVATE" Value="0" />
</Configuration>
"@
            Set-Content -Path $cfg -Value $xml -Encoding UTF8
            $p = Start-Process -FilePath $officeSetup -ArgumentList "/configure `"$cfg`"" -Wait -PassThru
            Write-Host "[$(Get-Date -Format o)] Office setup exit: $($p.ExitCode)"
            if ($p.ExitCode -ne 0) { Write-Host "[$(Get-Date -Format o)] WARN: Office installer вернул $($p.ExitCode)." }
            # Исходники Office (~4 ГБ) в образе не нужны после установки — чистим.
            Remove-Item -Path $officeSrc -Recurse -Force -ErrorAction SilentlyContinue
        } else {
            Write-Host "[$(Get-Date -Format o)] WARN: Office setup.exe не найден ($officeSetup) — пропускаю."
        }
    } catch {
        Write-Host "[$(Get-Date -Format o)] WARN: установка Office упала: $($_.Exception.Message)"
    }

    # --- CODI GEM Viewpoints Images Exporter (MSI) ---
    try {
        $codiMsi = Join-Path $customResources 'CODIGEMViewpointsImagesExporter.msi'
        if (Test-Path $codiMsi) {
            Write-Host "[$(Get-Date -Format o)] Установка CODI MSI..."
            $code = Install-Msi -msiPath $codiMsi -logName 'codi-install'
            Write-Host "[$(Get-Date -Format o)] CODI msiexec exit: $code"
            if ($code -ne 0 -and $code -ne 3010) { Write-Host "[$(Get-Date -Format o)] WARN: CODI MSI вернул $code." }
        } else {
            Write-Host "[$(Get-Date -Format o)] WARN: CODI MSI не найден ($codiMsi) — пропускаю."
        }
    } catch {
        Write-Host "[$(Get-Date -Format o)] WARN: установка CODI упала: $($_.Exception.Message)"
    }
}
catch {
    Write-Host "[$(Get-Date -Format o)] FAIL: $($_.Exception.Message)"
    Write-Host $_.ScriptStackTrace
    Stop-Transcript | Out-Null
    throw
}

Write-Host "[$(Get-Date -Format o)] === $scriptName done ==="
Stop-Transcript | Out-Null
