#requires -Version 5.1
# Общий помощник: загружает переменные из .env в окружение текущего процесса.
# .env лежит в корне репозитория (рядом с .env.example); в git он не попадает.
#
# Использование из скрипта:
#   . (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'scripts\_env.ps1')
#   Import-LabEnv

function Import-LabEnv {
    param([string]$Path)

    if (-not $Path) {
        $repo = Split-Path -Parent $PSScriptRoot
        $Path = Join-Path $repo '.env'
    }
    if (-not (Test-Path -Path $Path)) {
        throw "Не найден .env: $Path. Скопируйте .env.example в .env и заполните значения."
    }

    foreach ($line in Get-Content -Path $Path -Encoding UTF8) {
        $text = $line.Trim()
        if (-not $text -or $text.StartsWith('#')) { continue }
        $idx = $text.IndexOf('=')
        if ($idx -lt 1) { continue }

        $key = $text.Substring(0, $idx).Trim()
        $value = $text.Substring($idx + 1).Trim()
        if ($value.Length -ge 2) {
            $first = $value.Substring(0, 1)
            $last = $value.Substring($value.Length - 1, 1)
            if (($first -eq '"' -and $last -eq '"') -or ($first -eq "'" -and $last -eq "'")) {
                $value = $value.Substring(1, $value.Length - 2)
            }
        }
        [Environment]::SetEnvironmentVariable($key, $value, 'Process')
    }
}

function Get-LabEnvValue {
    param([Parameter(Mandatory = $true)][string]$Name)

    $value = [Environment]::GetEnvironmentVariable($Name, 'Process')
    if (-not $value) {
        throw "Переменная $Name не задана. Заполните .env (образец — .env.example)."
    }
    return $value
}
