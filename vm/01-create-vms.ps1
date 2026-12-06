#Requires -RunAsAdministrator
<#
    Шаг 1 из 2: создание стенда ClickHouse на Hyper-V.
    Создаёт: внутренний коммутатор, NAT, 7 виртуальных машин
    (4 ClickHouse + 3 Keeper), диски cloud-init и запускает всё.

    Запуск: правой кнопкой -> "Выполнить с помощью PowerShell" от имени администратора.
    Повторный запуск безопасен: существующие объекты пропускаются.

    Ничего не удаляет. Для полной уборки — скрипт 99-cleanup.ps1.
#>

$ErrorActionPreference = 'Stop'

# --- Параметры ---------------------------------------------------------------
# Всё считается от папки этого скрипта (vm\), чтобы репозиторий работал
# из любого каталога после клонирования.
$Root       = Split-Path -Parent $PSScriptRoot
$ImgDir     = Join-Path $PSScriptRoot 'images'
$VmDir      = Join-Path $PSScriptRoot 'machines'
$SeedDir    = Join-Path $PSScriptRoot 'seed'
$LogDir     = Join-Path $PSScriptRoot 'logs'
$BaseVhd    = Join-Path $ImgDir 'ubuntu-26.04-base.vhdx'

. (Join-Path $Root 'scripts\_env.ps1')
Import-LabEnv

$SwitchName = 'lab17-int'
$NatName    = 'lab17-nat'
$Prefix     = '192.168.77.0/24'
$HostIp     = '192.168.77.1'
$Gateway    = '192.168.77.1'

$LabUser    = Get-LabEnvValue -Name 'LAB_SSH_USER'
$LabPass    = Get-LabEnvValue -Name 'LAB_SSH_PASS'

# Публичный ключ для входа без пароля (создаётся заранее, прав не требует)
$SshPubKeyFile = Join-Path $PSScriptRoot 'ssh\lab17_key.pub'
$SshPubKey = ''
if (Test-Path $SshPubKeyFile) {
    $SshPubKey = (Get-Content -Raw $SshPubKeyFile).Trim()
}

# Роли: 4 ClickHouse (2 шарда x 2 реплики) + 3 Keeper
$Vms = @(
    @{ Name='ch-01';     Ip='192.168.77.11'; Cpu=2; RamMb=3072; DiskGb=40; Mac='00155D770011' },
    @{ Name='ch-02';     Ip='192.168.77.12'; Cpu=2; RamMb=3072; DiskGb=40; Mac='00155D770012' },
    @{ Name='ch-03';     Ip='192.168.77.13'; Cpu=2; RamMb=3072; DiskGb=40; Mac='00155D770013' },
    @{ Name='ch-04';     Ip='192.168.77.14'; Cpu=2; RamMb=3072; DiskGb=40; Mac='00155D770014' },
    @{ Name='keeper-01'; Ip='192.168.77.21'; Cpu=1; RamMb=1024; DiskGb=20; Mac='00155D770021' },
    @{ Name='keeper-02'; Ip='192.168.77.22'; Cpu=1; RamMb=1024; DiskGb=20; Mac='00155D770022' },
    @{ Name='keeper-03'; Ip='192.168.77.23'; Cpu=1; RamMb=1024; DiskGb=20; Mac='00155D770023' }
)

# --- Журнал -------------------------------------------------------------------
$null = New-Item -ItemType Directory -Force -Path $VmDir, $SeedDir, $LogDir, $ImgDir
$LogFile = Join-Path $LogDir ('01-create-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'HH:mm:ss'), $Level, $Message
    Write-Host $line
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
}

function Write-TextNoBom {
    param([string]$Path, [string]$Text)
    # cloud-init требует UTF-8 БЕЗ BOM, иначе не читает конфиг
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Text, $utf8)
}

# --- 0. Проверки ---------------------------------------------------------------
Write-Log 'Проверка окружения'
if (-not (Get-Command New-VM -ErrorAction SilentlyContinue)) {
    throw 'Модуль Hyper-V не найден. Включите компонент Hyper-V.'
}
if (-not (Test-Path $BaseVhd)) {
    throw "Нет базового образа: $BaseVhd. Сначала выполните подготовку образа."
}
$baseSizeGb = [math]::Round((Get-Item $BaseVhd).Length / 1GB, 1)
Write-Log "Базовый образ найден: $BaseVhd ($baseSizeGb ГБ на диске)"

# --- 1. Коммутатор и NAT -------------------------------------------------------
Write-Log 'Создание коммутатора'
$switch = Get-VMSwitch -Name $SwitchName -ErrorAction SilentlyContinue
if (-not $switch) {
    New-VMSwitch -Name $SwitchName -SwitchType Internal | Out-Null
    Write-Log "Коммутатор $SwitchName создан"
} else {
    Write-Log "Коммутатор $SwitchName уже существует"
}

Start-Sleep -Seconds 3
$adapter = Get-NetAdapter | Where-Object { $_.Name -like "*$SwitchName*" } | Select-Object -First 1
if (-not $adapter) { throw 'Не найден сетевой адаптер коммутатора' }

$hostAddr = Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -eq $HostIp }
if (-not $hostAddr) {
    New-NetIPAddress -InterfaceIndex $adapter.ifIndex -IPAddress $HostIp -PrefixLength 24 | Out-Null
    Write-Log "Адрес хоста $HostIp/24 назначен"
} else {
    Write-Log "Адрес хоста $HostIp/24 уже есть"
}

if (-not (Get-NetNat -Name $NatName -ErrorAction SilentlyContinue)) {
    New-NetNat -Name $NatName -InternalIPInterfaceAddressPrefix $Prefix | Out-Null
    Write-Log "NAT $NatName ($Prefix) создан"
} else {
    Write-Log "NAT $NatName уже существует"
}

# --- 2. Диск cloud-init --------------------------------------------------------
function New-SeedDisk {
    param(
        [string]$Path,
        [string]$HostName,
        [string]$Ip,
        [string]$Mac
    )

    if (Test-Path $Path) { Remove-Item $Path -Force }

    New-VHD -Path $Path -SizeBytes 64MB -Fixed | Out-Null
    $disk = Mount-VHD -Path $Path -Passthru | Get-Disk
    Start-Sleep -Milliseconds 700

    Initialize-Disk -Number $disk.Number -PartitionStyle MBR -ErrorAction Stop | Out-Null
    $part = New-Partition -DiskNumber $disk.Number -UseMaximumSize -AssignDriveLetter
    try {
        Format-Volume -DriveLetter $part.DriveLetter -FileSystem FAT32 -NewFileSystemLabel 'CIDATA' -Confirm:$false -Force | Out-Null
    } catch {
        Write-Log '  FAT32 не подошёл, пробую FAT' -Level 'WARN'
        Format-Volume -DriveLetter $part.DriveLetter -FileSystem FAT -NewFileSystemLabel 'CIDATA' -Confirm:$false -Force | Out-Null
    }
    Start-Sleep -Milliseconds 700

    $drive = "$($part.DriveLetter):\"

    # MAC в формате 00:15:5d:77:00:11
    $macColon = ($Mac -replace '(.{2})', '$1:').TrimEnd(':').ToLower()

    $sshBlock = ''
    if ($SshPubKey) {
        $sshBlock = "`n    ssh_authorized_keys:`n      - $SshPubKey"
        Write-Log '  SSH-ключ будет добавлен'
    } else {
        Write-Log '  ВНИМАНИЕ: публичный ключ не найден, только вход по паролю' -Level 'WARN'
    }

    $metaData = @"
instance-id: lab17-$HostName
local-hostname: $HostName
"@

    $userData = @"
#cloud-config
hostname: $HostName
users:
  - name: $LabUser
    gecos: Lab User
    groups: [adm, sudo]
    sudo: "ALL=(ALL) NOPASSWD:ALL"
    shell: /bin/bash
    lock_passwd: false
    plain_text_passwd: $LabPass$sshBlock
chpasswd:
  expire: false
ssh_pwauth: true
disable_root: true
package_update: false
package_upgrade: false
"@

    $networkConfig = @"
version: 2
ethernets:
  lan:
    match:
      macaddress: "$macColon"
    set-name: eth0
    dhcp4: false
    addresses:
      - $Ip/24
    routes:
      - to: default
        via: $Gateway
    nameservers:
      addresses: [1.1.1.1, 8.8.8.8]
"@

    Write-TextNoBom -Path (Join-Path $drive 'meta-data')      -Text $metaData
    Write-TextNoBom -Path (Join-Path $drive 'user-data')      -Text $userData
    Write-TextNoBom -Path (Join-Path $drive 'network-config') -Text $networkConfig

    Dismount-VHD -Path $Path
    Write-Log "  диск cloud-init готов: $Path"
}

# --- 3. Создание машин ---------------------------------------------------------
foreach ($v in $Vms) {
    Write-Log "ВМ $($v.Name): начало"

    $vhdPath  = Join-Path $VmDir ("{0}.vhdx" -f $v.Name)
    $seedPath = Join-Path $SeedDir ("{0}-seed.vhdx" -f $v.Name)
    $vmFolder = Join-Path $VmDir $v.Name
    $null = New-Item -ItemType Directory -Force -Path $vmFolder

    $existing = Get-VM -Name $v.Name -ErrorAction SilentlyContinue
    if ($existing) {
        Write-Log "  ВМ уже существует, пропускаю"
        continue
    }

    # 3.1. Диск: копия базового образа + расширение
    if (-not (Test-Path $vhdPath)) {
        Write-Log "  копирование базового диска ($baseSizeGb ГБ)..."
        Copy-Item -Path $BaseVhd -Destination $vhdPath -Force
    }
    Write-Log "  расширение до $($v.DiskGb) ГБ"
    Resize-VHD -Path $vhdPath -SizeBytes ([int64]$v.DiskGb * 1GB)

    # 3.2. Диск cloud-init
    Write-Log '  подготовка диска cloud-init'
    New-SeedDisk -Path $seedPath -HostName $v.Name -Ip $v.Ip -Mac $v.Mac

    # 3.3. Создание ВМ
    Write-Log '  создание ВМ'
    New-VM -Name $v.Name `
        -Generation 2 `
        -MemoryStartupBytes ([int64]$v.RamMb * 1MB) `
        -VHDPath $vhdPath `
        -SwitchName $SwitchName `
        -Path $vmFolder | Out-Null

    Set-VM -Name $v.Name -ProcessorCount $v.Cpu -AutomaticCheckpointsEnabled $false | Out-Null
    Set-VMMemory -VMName $v.Name -DynamicMemoryEnabled $false | Out-Null

    # Secure Boot выключен: Ubuntu грузится без него, и не будет проблем с шаблоном ключей
    Set-VMFirmware -VMName $v.Name -EnableSecureBoot Off | Out-Null

    # Диск cloud-init подключаем вторым
    Add-VMHardDiskDrive -VMName $v.Name -Path $seedPath -ControllerType SCSI | Out-Null

    # MAC фиксируем, чтобы network-config всегда находил нужный интерфейс
    Set-VMNetworkAdapter -VMName $v.Name -StaticMacAddress $v.Mac | Out-Null
    Set-VMNetworkAdapter -VMName $v.Name -DeviceNaming On | Out-Null

    # Загрузка с основного диска
    $bootDisk = Get-VMHardDiskDrive -VMName $v.Name | Where-Object { $_.Path -eq $vhdPath }
    Set-VMFirmware -VMName $v.Name -FirstBootDevice $bootDisk | Out-Null

    Write-Log "  ВМ $($v.Name) создана"
}

# --- 4. Запуск -----------------------------------------------------------------
Write-Log 'Запуск виртуальных машин'
foreach ($v in $Vms) {
    $vmObj = Get-VM -Name $v.Name -ErrorAction SilentlyContinue
    if ($vmObj -and $vmObj.State -ne 'Running') {
        Start-VM -Name $v.Name | Out-Null
        Write-Log "  $($v.Name) запущена"
    }
}

# --- 5. Итог -------------------------------------------------------------------
Write-Log ''
Write-Log '=== Состояние машин ==='
Get-VM -Name ($Vms.Name) | Select-Object Name, State, ProcessorCount,
    @{n='RAM_MB';e={[int]($_.MemoryAssigned/1MB)}} | Format-Table -AutoSize | Out-String | Write-Host

Write-Log ''
Write-Log "Учётка в гостевой ОС: $LabUser (пароль — LAB_SSH_PASS из .env)"
Write-Log 'Первая загрузка Ubuntu занимает 1-2 минуты. Проверка: ping <IP>'
Write-Log "Журнал: $LogFile"
Write-Log 'Готово.'
