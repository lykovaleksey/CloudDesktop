# Windows 11 VDI Image Builder

> **Дисклеймер.** Вспомогательный инструмент/инструкция для самостоятельной сборки эталонного образа Windows 11 для [VK Cloud Cloud Desktop](https://cloud.vk.com/docs/computing/cloud-desktops). Предоставляется «как есть» (as is), без каких-либо гарантий. Не является официальным продуктом VK Cloud / VK Tech.

Сборка эталонного образа **Windows 11 Pro RU** для Cloud Desktop. Запускается **руками** на сборочном хосте с Windows 11 + Hyper-V; итоговый образ публикуется в glance и расшаривается клиенту.

- **Целевой проект glance**: `<your_project_id>` (возьмите из openrc / clouds.yaml в личном кабинете VK Cloud).
- Расшаривание клиенту — через `openstack image add project`.

## Конвейер

```
ISO Win11 ──► build.ps1 ──► VHDX (Hyper-V) ──► qemu-img ──► raw.qcow2
                                                                 │
                                  inject-cb-init.ps1 (offline patches)
                                                                 ▼
                                                       final.qcow2 (6.5 GB)
                                                                 │
                              openstack image create (с glance properties)
                                                                 ▼
                                              vdi-cloud-desktop-win11-pro-ru-<date>
                                                                 │
                                       openstack image add project <client_id>
                                                                 ▼
                                                         клиент видит образ
```

Шаги 2-3 (inject + upload) объединены в `publish-image.ps1` — одной командой (~60 мин).

## Предусловия

На сборочном хосте (Windows 11 Pro, **рекомендуется Hyper-V Administrators-группа + админский PowerShell**):

1. **Hyper-V** включён (`Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All`).
2. **Windows ADK** установлен ([microsoft.com/adk-install](https://learn.microsoft.com/en-us/windows-hardware/get-started/adk-install) — компоненты Deployment Tools + Windows PE).
3. **windows-imaging-tools** (Cloudbase) в `C:\windows-imaging-tools-master\`:
   ```powershell
   git clone https://github.com/cloudbase/windows-imaging-tools.git C:\windows-imaging-tools-master
   ```
4. **WindowsUpdateCLI** в `C:\WindowsUpdateCLI\`:
   ```powershell
   git clone https://github.com/cloudbase/WindowsUpdateCLI.git C:\WindowsUpdateCLI
   ```
5. **VirtIO drivers ISO** — `C:\windows-imaging-tools-master\ISO\virtio-win.iso`
   ([fedorapeople.org/.../virtio-win.iso](https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/stable-virtio/virtio-win.iso)).
6. **Cloudbase-Init MSI** — `C:\windows-imaging-tools-master\resources\CloudbaseInitSetup_Stable_x64.msi` (cached).
7. **Custom wallpaper** (опционально) — `C:\windows-imaging-tools-master\resources\custom-wallpaper.jpg`.
8. **Windows 11 ISO** — официальный с Microsoft.com, локально (в репо не кладём из-за EULA).
9. **OpenStack CLI** — `pip install python-openstackclient`. Авторизация через Fernet-токен из VK Cloud UI.

Префлайт автоматически проверяет (1)-(6) и сообщит чего не хватает:
```powershell
cd C:\path\to\CloudDesktop
.\build.ps1 -IsoPath C:\dummy.iso -PreflightOnly
```

## Полный цикл сборки

### Шаг 1 — build.ps1 (Hyper-V сборка, ~2 ч)

В admin PowerShell:
```powershell
& 'C:\path\to\CloudDesktop\build.ps1' `
  -IsoPath 'C:\path\to\Win11_24H2_Russian_x64.iso'
```

Что происходит:
- ESD → WIM (3 мин)
- Генерация INI для windows-imaging-tools (`logs/win11-build-config-*.ini`, gitignored)
- Создание сборочной Hyper-V VM, установка Windows
- Попытка sysprep (на Win11 24H2 Cloudbase-Init MSI падает на JScript-баге — это **ожидаемо**, build.ps1 продолжает с WARN)
- Resize-VHD + конверсия VHDX → QCOW2 (`IMG/win11-pro-ru-<date>.qcow2`, ~6-7 GB)

⚠️ **Не кликай мышкой в окно build.ps1** во время сборки — это включит QuickEdit Mark mode и заморозит процесс. Если случилось — Esc в окне разморозит.

### Шаг 2 — publish-image.ps1 (inject + upload, ~60 мин)

Финализирует QCOW2 (фиксы CB-Init, сети, RDP, обоев, групп пользователей) и заливает финальный образ в glance.

В admin PowerShell:
```powershell
& 'C:\path\to\CloudDesktop\publish-image.ps1' `
  -InputQcow2 'C:\windows-imaging-tools-master\IMG\win11-pro-ru-<date>.qcow2' `
  -OsProjectId '<your_project_id>' `
  -OsToken '<fresh-fernet-token>'
```

Что делает (в `inject-cb-init.ps1`):
- Конвертит QCOW2 → VHDX, монтирует
- Распаковывает Cloudbase-Init MSI через `msiexec /a` (обход JScript-бага)
- Пишет `cloudbase-init.conf` с NetworkConfigPlugin + остальными
- Регистрирует службу cloudbase-init через offline-registry (с ImagePath на `python.exe -m cloudbaseinit.shell` — без зависимости от launcher.exe со встроенным shebang)
- LocalScript `0_vdi-post-cbinit.ps1`: при первом boot включает RDP, добавляет Admin в группы через well-known SID, отключает built-in `Администратор` (RID 500)
- Netlogon `DisablePasswordChange=1` — отключает 30-дневную ротацию пароля машинной учётки AD, чтобы доменный траст не ломался при откатах снапшотов / пересоздании из образа. Действует после ввода машины в домен (join делает клиент). ⚠️ Доменный GPO «Domain member: Disable machine account password changes» в состоянии *Disabled* перезатрёт ключ после join — клиенту стоит явно закрепить его *Enabled* на OU с VDI-машинами. Трейдофф: пароль машинной учётки перестаёт ротироваться; компенсируется пересозданием VDI из образа, вручную сменить — `Reset-ComputerMachinePassword`
- Восстановление файла подкачки: `PagingFiles = ?:\pagefile.sys` (system-managed). Сборка идёт с `disable_swap=True`, а штатное восстановление windows-imaging-tools живёт в specialize-pass sysprep'а, который на 24H2 не выполняется — без этой записи образ уезжает с нулевым pagefile
- Default user hive + .DEFAULT hive: обои + раскладка EN-US/RU. Обои задаются **только** через Default-профиль, без policy-ключей (`Policies\System\Wallpaper`): policy-обои Windows рендерит один раз на логон и не перерисовывает при смене разрешения — в VDI после ресайза сессии оставались чёрные полосы по бокам; per-user обои перерисовываются штатно
- Sysprep markers (ImageState=COMPLETE)
- Дисмаунт + qemu-img convert -c обратно в QCOW2

Затем `publish-image.ps1` грузит итог в glance как `vdi-cloud-desktop-win11-pro-ru-<date>` со всеми properties:
```
mcs:lic:mswinsrv=false      ← КРИТИЧНО: не чарджит Win-лицензию на нашей стороне
mcs_name=Windows 11 Pro (ru)
os_type=windows
os_admin_user=Admin
hw_qemu_guest_agent=True
os_require_quiesce=yes
store=s3
hw_video_model=none         ← без эмулируемой VGA (изображение отдаёт протокол/vGPU); VNC-консоль в UI работать не будет
```

Уже опубликованным образам свойство проставляется вручную:
```bash
openstack image set --property hw_video_model=none <image_id>
```

⏰ Fernet-токен живёт ~1 час, пайплайн ~60 мин — запускай со свежим токеном.

State + ID образа после завершения — в `<qcow2>.image-state.json` рядом с qcow2.

### Шаг 3 — Верификация (test VM)

```powershell
# Создать тестовую VM из финального образа
openstack server create `
  --flavor Standard-4-8-50 `
  --image <final_image_id> `
  --network <ext-net-id> `
  --security-group default `
  --config-drive true `
  --wait `
  win11-test
```

⚠️ **`--config-drive true` обязателен** — иначе VK Cloud не подсунет network-metadata и сеть не настроится (subnet `enable_dhcp=False`).

Подключение по RDP:
- Host: IP из вывода `openstack server show`
- User: **`.\Admin`** (точка-слэш для локального аккаунта — иначе RDP пытается как MicrosoftAccount\Admin)
- Password: из `adminPass` в выводе `server create`

Внутри проверь:
- Сеть работает (`ping 8.8.8.8`)
- Кастомные обои стоят (если был `-WallpaperPath` в `publish-image.ps1`)
- Win+Space переключает раскладку EN ⇄ RU
- На lock screen только один пользователь `Admin` (built-in `Администратор` отключён)
- Реестр `HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\fDenyTSConnections` = 0

### Шаг 4 — Расшарить клиенту

```bash
# В проекте <your_project_id>
openstack image add project <final_image_id> <client_project_id>
```

Клиент в своём проекте принимает:
```bash
openstack image set --accept <final_image_id>
```

## Что **НЕ** ставится в образ

- ❌ **Cloud Desktop Agent** — устанавливается автоматически через `software-service` при создании рабочего стола из пула.
- ❌ **vGPU NVIDIA-драйверы** — аналогично через `software-service` для vGPU-флейвора.
- ❌ **Активация Windows** — клиент приносит свой KMS / MAK / retail-ключ.
- ❌ **AD-присоединение** — клиент делает сам через unattend.xml / GroupPolicy.
- ❌ **Офисное ПО** — по умолчанию на профиль клиента (но можно запечь через `custom_resources_path`, см. ниже).

## Запекание своего ПО в образ (`custom_resources_path`)

`build.ps1 -CustomResourcesPath <папка>` прокидывает папку в INI windows-imaging-tools как `custom_resources_path`; её содержимое копируется в собираемый образ в `C:\UnattendResources\CustomResources`, откуда `customize/RunBeforeSysprep.ps1` ставит ПО **тихо внутри сборочной ВМ до sysprep** (пример в хуке — Office 2019 через ODT офлайн + MSI).

⚠️ **Сборочной ВМ нужен интернет** (Hyper-V Default Switch/NAT): без него не встанут PowerShell 7 / .NET 8 / RSAT (качаются из сети), и **Office ODT падает `30182`** (ODT тянет часть файлов, напр. `s*.cab`, из CDN Microsoft). Если интернета в ВМ нет — **докомплектуй локальный источник Office офлайн-полным** на машине с интернетом (`setup.exe /download` с `AllowCdnFallback="False"` и точной `Version`); повторный `/download` должен скачать 0 байт — значит источник самодостаточен.

## Структура

```
CloudDesktop/
├── README.md                                ← этот файл (playbook)
├── build.ps1                                ← Hyper-V сборка через windows-imaging-tools
├── publish-image.ps1                        ← wrapper inject + upload (публикация образа)
├── inject-cb-init.ps1                       ← offline-патч QCOW2 (CB-Init, RDP, сеть, обои)
└── customize/
    └── RunBeforeSysprep.ps1                 ← хук windows-imaging-tools (PS7/.NET8/RSAT + опц. ПО из custom_resources_path)
```

> Ранее в репо был `finalize/finalize.ps1` — двухэтапный путь финализации первой итерации (interim VM + ручной in-vm-setup.ps1 + sysprep). Удалён: `in-vm-setup.ps1` так и не попал в репозиторий, а образы этого пути не получали offline-фиксы `inject-cb-init.ps1`. Если понадобится референс OpenStack-оркестрации (Upload/Launch/Snapshot/Share) — файл остался в git-истории.

## Troubleshooting

### build.ps1 виcит на `Waiting for Sysprep`

Cloudbase-Init MSI на Win11 24H2 валится в JScript CustomAction `GenerateCloudbaseInitConfFile` с `0x800A0005` — известный upstream-баг. Build.ps1 продолжит с WARN. На выходе QCOW2 — half-sysprep'd. Это **ожидаемо**: всё, что должна была сделать sysprep, сделает `inject-cb-init.ps1` offline.

Если build.ps1 виcит дольше 3 ч — kill через Task Manager, конвертни VHDX вручную:
```powershell
& 'C:\windows-imaging-tools-master\bin\qemu-img.exe' convert -p -c -O qcow2 `
  'C:\windows-imaging-tools-master\IMG\win11-pro-ru-<date>.vhdx' `
  'C:\windows-imaging-tools-master\IMG\win11-pro-ru-<date>.qcow2'
```

### bcdboot падает с `c0000035` (Create-BCDBootConfig) сразу после Apply-Image

`STATUS_OBJECT_NAME_COLLISION`: первая попытка bcdboot оставляет загруженным раздел реестра `HKLM\BCD00000000`, retry падает при создании BCD-store, и вся сборка умирает. **build.ps1 патчит это автоматически** (`VDI-PATCH-BCD`: выгрузка залипшего хайва перед retry + толерантность, если store всё же создан). Если авто-патч не применился (upstream поменялся) — вручную: `reg unload HKLM\BCD00000000`, затем повторить.

### `install.wim STILL LOCKED` / ABORT после убитой (recovered) сборки

Убитая сборка оставляет смонтированный WIM или хэндл dism на `install.wim`. Освободить:
```powershell
dism /Cleanup-Wim
Get-WindowsImage -Mounted | ForEach-Object { Dismount-WindowsImage -Path $_.MountPath -Discard }
```
Не помогло — **перезагрузка** гарантированно снимает лок.

### «Зависла» на `Waiting for Sysprep` — но чаще это просто ДОЛГО

Онлайн-фаза (установка Windows + ПО + sysprep) на 4-ядерной / 4 ГБ ВМ идёт **1.5–3 ч** и **сама доходит до конца** — у windows-imaging-tools нет таймаута, оно ждёт выключения ВМ. **Не убивай преждевременно.** Признак «живая»: VHDX активно пишется (`(Get-Item <vhdx>).LastWriteTime` обновляется). Настоящий стопор — только если VHDX и по размеру, и по mtime стоит очень долго; тогда kill + ручная конвертация VHDX→qcow2 + `inject-cb-init.ps1` (как в блоке выше).

### Office (ODT) падает `-2146994714` / `30182` в сборочной ВМ

ODT тянет часть файлов (`s*.cab`) из CDN, а в ВМ нет интернета → C2R `30182`. Лечение — докомплектовать локальный источник офлайн-полным (см. «Запекание своего ПО в образ»).

### Mark mode заморозил build.ps1 (CPU = 0, runtime растёт, окно "Выбрать Администратор: Windows PowerShell")

Случайно кликнул мышкой в консоль. Нажми Esc в окне — разморозит.

### Phantom Hyper-V VM держит VHDX после fail

После crashed-build остался orphan vmwp.exe. Грохнуть через WMI:
```powershell
# Найти VM-GUID по VHDX
$vhdx = 'C:\windows-imaging-tools-master\IMG\<file>.vhdx'
$sad = Get-WmiObject -Namespace root\virtualization\v2 -Class Msvm_StorageAllocationSettingData |
       Where-Object { $_.HostResource -match [regex]::Escape($vhdx) }
$vmGuid = ($sad.InstanceID -split '\\')[0] -replace 'Microsoft:',''

# Удалить через WMI
$wmi = Get-WmiObject -Namespace root\virtualization\v2 -Class Msvm_ComputerSystem |
       Where-Object { $_.Name -eq $vmGuid }
$svc = Get-WmiObject -Namespace root\virtualization\v2 -Class Msvm_VirtualSystemManagementService
$svc.DestroySystem($wmi.Path.Path)
```

### `openstack server create` падает с `Maximum number of ports exceeded`

External_port quota в проекте = 6. Удали неиспользуемые VM или zombie-серверы:
```powershell
openstack server list -f value -c ID -c Name -c Status
openstack server delete <id>
```

### Сеть в VM не работает после boot

Проверь что VM создавалась с `--config-drive true`. Subnet `ext-subnet20` в VK Cloud имеет `enable_dhcp=False` — без config-drive CB-Init не получит network metadata.

### RDP "Недопустимые учётные данные" с правильным паролем

Префикс username `MicrosoftAccount\Admin` — нужен `.\Admin` (точка-слэш = локальный).

## Источники

- [Cloud Desktop — Собственные образы рабочих столов](https://cloud.vk.com/docs/computing/cloud-desktops/concepts/desktop-image)
- [Cloud Servers — Создание образа ВМ с ОС Windows](https://cloud.vk.com/docs/ru/computing/iaas/how-to-guides/win-image)
- [Windows Imaging Tools (Cloudbase)](https://github.com/cloudbase/windows-imaging-tools)
- [Cloudbase-Init upstream](https://github.com/cloudbase/cloudbase-init)
