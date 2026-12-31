param(
    [int]$RemoveProgramData = 1,
    [int]$RemoveUploads = 0
)

$ErrorActionPreference = 'Continue'

function Write-Step([string]$Message) {
    Write-Host "[VBoxDeck uninstall] $Message"
}

function Remove-DirectoryIfExists([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    if (-not (Test-Path -LiteralPath $Path)) { return }
    try {
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
        Write-Step "已删除目录：$Path"
    } catch {
        Write-Step "目录删除失败（可能被占用）：$Path；$($_.Exception.Message)"
    }
}

Write-Step '停止仍在运行的 VBoxDeck 桥接进程（不会关闭 VirtualBox 虚拟机）...'
try {
    if (Get-Command Get-CimInstance -ErrorAction SilentlyContinue) {
        $targets = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
            ($_.Name -in @('powershell.exe', 'pwsh.exe', 'cmd.exe')) -and
            ($_.CommandLine -match 'vbox-bridge\.ps1|start-vbox-web(-lan|-local)?\.cmd')
        }
        foreach ($proc in $targets) {
            try {
                Stop-Process -Id $proc.ProcessId -Force -ErrorAction Stop
                Write-Step "已停止进程 PID=$($proc.ProcessId) $($proc.Name)"
            } catch {}
        }
        if ($targets) { Start-Sleep -Milliseconds 700 }
    } else {
        Write-Step '当前环境没有 CIM 进程查询接口，跳过进程自动停止。'
    }
} catch {
    Write-Step "进程清理跳过：$($_.Exception.Message)"
}

Write-Step '删除 VBoxDeck 防火墙规则...'
try {
    $rules = Get-NetFirewallRule -ErrorAction Stop | Where-Object { $_.DisplayName -like 'VBoxDeck*' }
    foreach ($rule in $rules) {
        try {
            Remove-NetFirewallRule -Name $rule.Name -ErrorAction Stop
            Write-Step "已删除防火墙规则：$($rule.DisplayName)"
        } catch {}
    }
} catch {
    foreach ($name in @('VBoxDeck 18888', 'VBoxDeck VRDE 3390')) {
        try { & netsh.exe advfirewall firewall delete rule name="$name" | Out-Null } catch {}
    }
    Write-Step '已尝试用 netsh 删除已知防火墙规则。'
}

if ($RemoveProgramData -eq 1) {
    Write-Step '删除密码、日志、缓存证书和桥接配置...'
    if ($env:ProgramData) {
        Remove-DirectoryIfExists (Join-Path $env:ProgramData 'VBoxDeck')
        Remove-DirectoryIfExists (Join-Path $env:ProgramData 'VBoxWebBridge')
    }

    if ($env:OS -eq 'Windows_NT' -and $env:SystemRoot) {
        $systemRoot = [IO.Path]::GetPathRoot($env:SystemRoot)
        $usersRoot = Join-Path $systemRoot 'Users'
        if (Test-Path -LiteralPath $usersRoot) {
            Get-ChildItem -LiteralPath $usersRoot -Directory -Force -ErrorAction SilentlyContinue | ForEach-Object {
                Remove-DirectoryIfExists (Join-Path $_.FullName 'AppData\Local\VBoxWebBridge')
            }
        }
    }
} else {
    Write-Step '已保留密码、日志和桥接配置。'
}

if ($RemoveUploads -eq 1) {
    Write-Step '删除默认上传目录中的文件...'
    if (Test-Path -LiteralPath 'D:\') {
        Remove-DirectoryIfExists 'D:\VBoxDeck-Uploads'
    }

    if ($env:OS -eq 'Windows_NT' -and $env:SystemRoot) {
        $systemRoot = [IO.Path]::GetPathRoot($env:SystemRoot)
        $usersRoot = Join-Path $systemRoot 'Users'
        if (Test-Path -LiteralPath $usersRoot) {
            Get-ChildItem -LiteralPath $usersRoot -Directory -Force -ErrorAction SilentlyContinue | ForEach-Object {
                Remove-DirectoryIfExists (Join-Path $_.FullName 'VBoxDeck-Uploads')
            }
        }
    }
} else {
    Write-Step '已保留上传文件目录；自定义上传目录不会被自动删除。'
}

Write-Step '清理完成。VirtualBox 虚拟机、虚拟磁盘和虚拟机内的 VRDE 设置不会被卸载程序修改。'
exit 0
