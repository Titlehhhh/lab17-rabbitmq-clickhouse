# Ожидание готовности виртуальных машин (права администратора НЕ нужны).
# Проверяет ICMP, затем SSH, затем cloud-init.

$Root = Split-Path -Parent $PSScriptRoot
$Key  = Join-Path $PSScriptRoot 'ssh\lab17_key'

$Vms = @(
    @{ Name='ch-01';     Ip='192.168.77.11' },
    @{ Name='ch-02';     Ip='192.168.77.12' },
    @{ Name='ch-03';     Ip='192.168.77.13' },
    @{ Name='ch-04';     Ip='192.168.77.14' },
    @{ Name='keeper-01'; Ip='192.168.77.21' },
    @{ Name='keeper-02'; Ip='192.168.77.22' },
    @{ Name='keeper-03'; Ip='192.168.77.23' }
)

$sshOpts = @(
    '-i', $Key,
    '-o', 'StrictHostKeyChecking=no',
    '-o', 'UserKnownHostsFile=NUL',
    '-o', 'ConnectTimeout=5',
    '-o', 'BatchMode=yes'
)

$deadline = (Get-Date).AddMinutes(15)
$ready = @{}

while ((Get-Date) -lt $deadline) {
    $allUp = $true
    foreach ($v in $Vms) {
        if ($ready[$v.Name]) { continue }

        if (-not (Test-Connection -ComputerName $v.Ip -Count 1 -Quiet -ErrorAction SilentlyContinue)) {
            $allUp = $false
            continue
        }

        $out = & ssh.exe @sshOpts "lab@$($v.Ip)" "cloud-init status --wait >/dev/null 2>&1; hostname; cloud-init status --long 2>/dev/null | head -3" 2>$null
        if ($LASTEXITCODE -eq 0 -and $out) {
            $ready[$v.Name] = $true
            Write-Host ("[OK]   {0,-10} {1}" -f $v.Name, ($out -join ' | ')) -ForegroundColor Green
        } else {
            $allUp = $false
            Write-Host ("[wait] {0,-10} ping ok, ssh не готов" -f $v.Name) -ForegroundColor DarkYellow
        }
    }
    if ($ready.Count -eq $Vms.Count) { break }
    Start-Sleep -Seconds 10
}

Write-Host ''
if ($ready.Count -eq $Vms.Count) {
    Write-Host "Все $($Vms.Count) машин готовы." -ForegroundColor Green
} else {
    Write-Host "Готовы $($ready.Count) из $($Vms.Count)." -ForegroundColor Red
    foreach ($v in $Vms) {
        if (-not $ready[$v.Name]) { Write-Host "  не готова: $($v.Name) ($($v.Ip))" }
    }
}
