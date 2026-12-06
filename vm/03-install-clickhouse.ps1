#Requires -Version 5.1
<#
    Шаг 3: установка ClickHouse и ClickHouse Keeper на 7 ВМ стенда lab17.

    Что делает:
      - ждёт SSH на каждой машине (ключ vm\ssh\lab17_key);
      - генерирует конфиги из шаблонов vm\clickhouse\*.xml с подстановкой
        host / shard / replica / server_id;
      - ставит ClickHouse из официального apt-репозитория packages.clickhouse.com,
        ветка 26.8, по умолчанию патч 26.8.44.3 (если его нет в репозитории —
        берётся последний доступный 26.8, факт пишется в лог);
      - раскладывает config.d/lab17.xml, users.d/lab17.xml, keeper_config.xml;
      - включает и перезапускает службы, проверяет, что они отвечают.

    Права администратора НЕ нужны: всё делается по SSH под пользователем lab
    (у него sudo без пароля из cloud-init).

    Запуск:
        powershell -ExecutionPolicy Bypass -File vm\03-install-clickhouse.ps1

    Повторный запуск безопасен: пакеты не переставляются, если уже стоят,
    конфиги перезаписываются теми же значениями, службы перезапускаются.

    Параметры:
      -KeyPath        путь к приватному SSH-ключу
      -User           пользователь ВМ (по умолчанию lab)
      -Version        точная версия пакетов (по умолчанию 26.8.44.3)
      -Branch         ветка для fallback-поиска (по умолчанию 26.8)
      -SkipUpload     только установка, конфиги не трогать
      -WaitTimeoutSec сколько ждать SSH на каждую ВМ
      -SshTimeoutSec  таймаут одной SSH-команды установки
#>
[CmdletBinding()]
param(
    [string]$KeyPath = '',
    [string]$User = 'lab',
    [string]$Version = '26.8.44.3',
    [string]$Branch = '26.8',
    [switch]$SkipUpload,
    [int]$WaitTimeoutSec = 600,
    [int]$SshTimeoutSec = 1800
)

$ErrorActionPreference = 'Stop'

$Root      = Split-Path -Parent $PSScriptRoot
$TplDir    = Join-Path $PSScriptRoot 'clickhouse'
$LogDir    = Join-Path $PSScriptRoot 'logs'
if (-not $KeyPath) { $KeyPath = Join-Path $PSScriptRoot 'ssh\lab17_key' }

# --- Параметры стенда (совпадают с 01-create-vms.ps1) -------------------------
$Vms = @(
    @{ Name='ch-01';     Ip='192.168.77.11'; Kind='clickhouse'; Shard='01'; Replica='01' },
    @{ Name='ch-02';     Ip='192.168.77.12'; Kind='clickhouse'; Shard='02'; Replica='01' },
    @{ Name='ch-03';     Ip='192.168.77.13'; Kind='clickhouse'; Shard='01'; Replica='02' },
    @{ Name='ch-04';     Ip='192.168.77.14'; Kind='clickhouse'; Shard='02'; Replica='02' },
    @{ Name='keeper-01'; Ip='192.168.77.21'; Kind='keeper';     ServerId='1' },
    @{ Name='keeper-02'; Ip='192.168.77.22'; Kind='keeper';     ServerId='2' },
    @{ Name='keeper-03'; Ip='192.168.77.23'; Kind='keeper';     ServerId='3' }
)

# --- Журнал -------------------------------------------------------------------
$null = New-Item -ItemType Directory -Force -Path $LogDir
$LogFile = Join-Path $LogDir ('install-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'HH:mm:ss'), $Level, $Message
    Write-Host $line
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
}

# --- SSH ----------------------------------------------------------------------
if (-not (Test-Path $KeyPath)) {
    throw "Не найден SSH-ключ: $KeyPath"
}

$sshOpts = @(
    '-i', $KeyPath,
    '-o', 'StrictHostKeyChecking=no',
    '-o', 'UserKnownHostsFile=NUL',
    '-o', 'ConnectTimeout=10',
    '-o', 'ServerAliveInterval=15',
    '-o', 'BatchMode=yes'
)

function Wait-Ssh {
    param([string]$Name, [string]$Ip)
    $deadline = (Get-Date).AddSeconds($WaitTimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (Test-Connection -ComputerName $Ip -Count 1 -Quiet -ErrorAction SilentlyContinue) {
            & ssh.exe @sshOpts "$User@$Ip" 'true' 2>$null | Out-Null
            if ($LASTEXITCODE -eq 0) { return $true }
        }
        Start-Sleep -Seconds 5
    }
    return $false
}

# --- Удалённый bash-скрипт (только ASCII, чтобы не зависеть от локали) --------
# Плейсхолдеры @@...@@ заменяются перед отправкой.
$RemoteTemplate = @'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

KIND='@@KIND@@'
VERSION='@@VERSION@@'
BRANCH='@@BRANCH@@'
SKIP_UPLOAD='@@SKIP_UPLOAD@@'

say() { echo "### $*"; }

have_pkg() {
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'install ok installed'
}

say "host=$(hostname) kind=$KIND"

# --- 1. Check whether already installed -----------------------------------------
need_install=1
if [ "$KIND" = "keeper" ]; then
    if have_pkg clickhouse-keeper || command -v clickhouse-keeper >/dev/null 2>&1; then
        need_install=0
    fi
else
    if have_pkg clickhouse-server; then
        need_install=0
    fi
fi

# --- 2. Install ------------------------------------------------------------------
if [ "$need_install" = "1" ]; then
    say "apt: dependencies"
    sudo apt-get update -qq
    sudo apt-get install -y -qq curl gnupg ca-certificates

    if [ ! -s /usr/share/keyrings/clickhouse-keyring.gpg ]; then
        say "apt: ClickHouse repository key"
        curl -fsSL 'https://packages.clickhouse.com/rpm/lts/repodata/repomd.xml.key' \
            | sudo gpg --dearmor -o /usr/share/keyrings/clickhouse-keyring.gpg
    fi

    echo "deb [signed-by=/usr/share/keyrings/clickhouse-keyring.gpg] https://packages.clickhouse.com/deb stable main" \
        | sudo tee /etc/apt/sources.list.d/clickhouse.list >/dev/null

    say "apt: update indexes"
    sudo apt-get update -qq

    V="$VERSION"
    if ! apt-cache madison clickhouse-server | awk '{print $3}' | grep -qx "$V"; then
        V=$(apt-cache madison clickhouse-server | awk '{print $3}' | grep -E "^$BRANCH\." | sort -V | tail -n 1) || true
        say "version $VERSION is not available, selected $V"
    fi
    if [ -z "$V" ]; then
        echo "!!! No packages for branch $BRANCH in repo"
        exit 3
    fi

    say "apt: installing ClickHouse $V"
    if [ "$KIND" = "keeper" ] && apt-cache madison clickhouse-keeper | awk '{print $3}' | grep -qx "$V"; then
        sudo apt-get install -y clickhouse-server="$V" clickhouse-client="$V" clickhouse-keeper="$V"
    else
        sudo apt-get install -y clickhouse-server="$V" clickhouse-client="$V"
    fi
else
    say "apt: ClickHouse already installed, skipping packages"
fi

# --- 3. Configs --------------------------------------------------------------------
if [ "$SKIP_UPLOAD" != "1" ]; then
    if [ "$KIND" = "keeper" ]; then
        say "config: keeper_config.xml"
        sudo mkdir -p /etc/clickhouse-keeper \
                      /var/lib/clickhouse-keeper/coordination/log \
                      /var/lib/clickhouse-keeper/coordination/snapshots \
                      /var/log/clickhouse-keeper
        echo '@@CONFIG_B64@@' | base64 -d | sudo tee /etc/clickhouse-keeper/keeper_config.xml >/dev/null
        sudo chown -R clickhouse:clickhouse /etc/clickhouse-keeper /var/lib/clickhouse-keeper /var/log/clickhouse-keeper
        sudo chmod 644 /etc/clickhouse-keeper/keeper_config.xml
    else
        say "config: config.d/lab17.xml + users.d/lab17.xml"
        sudo mkdir -p /etc/clickhouse-server/config.d /etc/clickhouse-server/users.d
        echo '@@CONFIG_B64@@' | base64 -d | sudo tee /etc/clickhouse-server/config.d/lab17.xml >/dev/null
        echo '@@USERS_B64@@' | base64 -d | sudo tee /etc/clickhouse-server/users.d/lab17.xml >/dev/null
        sudo chown root:clickhouse /etc/clickhouse-server/config.d/lab17.xml /etc/clickhouse-server/users.d/lab17.xml
        sudo chmod 644 /etc/clickhouse-server/config.d/lab17.xml /etc/clickhouse-server/users.d/lab17.xml
    fi
else
    say "config: skipped (-SkipUpload)"
fi

# --- 4. Services -------------------------------------------------------------------
if [ "$KIND" = "keeper" ]; then
    # On keeper nodes the ClickHouse server is not needed
    sudo systemctl disable --now clickhouse-server >/dev/null 2>&1 || true

    if ! systemctl list-unit-files 2>/dev/null | grep -q '^clickhouse-keeper\.service'; then
        say "systemd: clickhouse-keeper unit missing, creating"
        KEEPER_BIN=$(command -v clickhouse-keeper || true)
        if [ -z "$KEEPER_BIN" ] && [ -x /usr/bin/clickhouse ]; then
            KEEPER_BIN='/usr/bin/clickhouse keeper'
        fi
        if [ -z "$KEEPER_BIN" ]; then
            echo "!!! keeper binary not found"
            exit 4
        fi
        sudo tee /etc/systemd/system/clickhouse-keeper.service >/dev/null <<UNIT
[Unit]
Description=ClickHouse Keeper
After=network-online.target
Wants=network-online.target

[Service]
User=clickhouse
Group=clickhouse
ExecStart=$KEEPER_BIN --config=/etc/clickhouse-keeper/keeper_config.xml
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
UNIT
        sudo systemctl daemon-reload
    fi

    say "systemd: starting clickhouse-keeper"
    sudo systemctl enable clickhouse-keeper >/dev/null 2>&1 || true
    sudo systemctl restart clickhouse-keeper || {
        sudo journalctl -u clickhouse-keeper -n 40 --no-pager || true
        exit 5
    }

    sleep 2
    ok=0
    for i in $(seq 1 30); do
        if timeout 2 bash -c 'exec 3<>/dev/tcp/127.0.0.1/9181; printf "ruok" >&3; cat <&3' 2>/dev/null | grep -q imok; then
            ok=1
            break
        fi
        sleep 2
    done
    if [ "$ok" != "1" ]; then
        echo "!!! Keeper did not answer ruok"
        sudo journalctl -u clickhouse-keeper -n 40 --no-pager || true
        exit 6
    fi
    say "keeper: ruok -> imok"
else
    say "systemd: starting clickhouse-server"
    sudo systemctl enable clickhouse-server >/dev/null 2>&1 || true
    sudo systemctl restart clickhouse-server || {
        sudo tail -n 40 /var/log/clickhouse-server/clickhouse-server.err.log || true
        exit 7
    }

    ok=0
    for i in $(seq 1 60); do
        if clickhouse-client --query 'SELECT 1' >/dev/null 2>&1; then
            ok=1
            break
        fi
        sleep 2
    done
    if [ "$ok" != "1" ]; then
        echo "!!! ClickHouse is not responding"
        sudo tail -n 60 /var/log/clickhouse-server/clickhouse-server.err.log || true
        exit 8
    fi
    say "clickhouse: version=$(clickhouse-client --query 'SELECT version()')"
fi

say "done"
exit 0
'@

function New-RemoteScript {
    param([string]$Kind, [string]$ConfigXml, [string]$UsersXml, [bool]$Skip)    $cfgB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($ConfigXml))
    $usrB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($UsersXml))
    $skipFlag = if ($Skip) { '1' } else { '0' }
    $s = $RemoteTemplate
    $s = $s.Replace('@@KIND@@', $Kind)
    $s = $s.Replace('@@VERSION@@', $Version)
    $s = $s.Replace('@@BRANCH@@', $Branch)
    $s = $s.Replace('@@SKIP_UPLOAD@@', $skipFlag)
    $s = $s.Replace('@@CONFIG_B64@@', $cfgB64)
    $s = $s.Replace('@@USERS_B64@@', $usrB64)
    # bash не должен получать CRLF, даже если файл отредактировали в Windows
    $s = $s -replace "`r`n", "`n"
    return $s
}

# Удалённое выполнение идёт через Start-Job в основном цикле (см. ниже):
# ssh получает base64 от bash-скрипта, чтобы не зависеть от кавычек и кодировки.

# --- Основной цикл --------------------------------------------------------------
Write-Log "Установка ClickHouse $Version (ветка $Branch) на $($Vms.Count) ВМ"
Write-Log "Ключ: $KeyPath, пользователь: $User, журнал: $LogFile"

$failed = @()
$swTotal = [Diagnostics.Stopwatch]::StartNew()

foreach ($v in $Vms) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Write-Log ''
    Write-Log "=== $($v.Name) ($($v.Ip)) : $($v.Kind) ==="

    if (-not (Wait-Ssh -Name $v.Name -Ip $v.Ip)) {
        Write-Log "SSH не поднялся за $WaitTimeoutSec с" 'ERROR'
        $failed += $v.Name
        continue
    }

    try {
        if ($v.Kind -eq 'keeper') {
            $tpl = Get-Content -Raw -Path (Join-Path $TplDir 'keeper-config.xml')
            $configXml = $tpl.Replace('__SERVER_ID__', $v.ServerId)
            $usersXml = ''
        } else {
            $tpl = Get-Content -Raw -Path (Join-Path $TplDir 'node-config.xml')
            $configXml = $tpl.Replace('__HOST__', $v.Ip)
            $configXml = $configXml.Replace('__SHARD__', $v.Shard)
            $configXml = $configXml.Replace('__REPLICA__', $v.Replica)
            $usersXml = Get-Content -Raw -Path (Join-Path $TplDir 'users.xml')
        }

        $remote = New-RemoteScript -Kind $v.Kind -ConfigXml $configXml -UsersXml $usersXml -Skip ([bool]$SkipUpload)

        Write-Log "Отправка и выполнение (таймаут $SshTimeoutSec с)"
        $job = Start-Job -ScriptBlock {
            param($key, $usr, $ip, $scriptText, $timeoutSec)
            $opts = @(
                '-i', $key,
                '-o', 'StrictHostKeyChecking=no',
                '-o', 'UserKnownHostsFile=NUL',
                '-o', 'ConnectTimeout=10',
                '-o', 'ServerAliveInterval=15',
                '-o', 'BatchMode=yes'
            )
            $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($scriptText))
            $cmd = "echo $b64 | base64 -d | sudo bash -s"
            $o = & ssh.exe @opts "$usr@$ip" $cmd 2>&1
            [pscustomobject]@{ Code = $LASTEXITCODE; Out = @($o) }
        } -ArgumentList $KeyPath, $User, $v.Ip, $remote, $SshTimeoutSec

        if (-not (Wait-Job -Job $job -Timeout $SshTimeoutSec)) {
            Stop-Job -Job $job -ErrorAction SilentlyContinue
            Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
            throw "SSH-команда не завершилась за $SshTimeoutSec с"
        }

        $res = Receive-Job -Job $job
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        if ($null -eq $res) { throw 'SSH-задание не вернуло результат' }
        foreach ($line in @($res.Out)) {
            if ($null -ne $line) { Write-Log ("    " + [string]$line) }
        }

        if ($res.Code -ne 0) {
            Write-Log "$($v.Name): код возврата $($res.Code)" 'ERROR'
            $failed += $v.Name
        } else {
            Write-Log "$($v.Name): OK ($([int]$sw.Elapsed.TotalSeconds) с)" 
        }
    } catch {
        Write-Log "$($v.Name): $($_.Exception.Message)" 'ERROR'
        $failed += $v.Name
    }
}

$swTotal.Stop()
Write-Log ''
if ($failed.Count -eq 0) {
    Write-Log ("Все {0} ВМ установлены за {1:N1} мин." -f $Vms.Count, $swTotal.Elapsed.TotalMinutes)
    Write-Log 'Дальше: vm\04-verify-cluster.ps1'
    exit 0
} else {
    Write-Log ("Ошибки на {0} из {1}: {2}" -f $failed.Count, $Vms.Count, ($failed -join ', ')) 'ERROR'
    Write-Log "Журнал: $LogFile"
    exit 1
}
