param(

    [int]$Port = 18888,

    [switch]$NoBrowser,

    # 局域网开放：绑定 0.0.0.0 并允许用本机 IP/计算机名访问。默认关闭，仅监听 127.0.0.1。

    [switch]$Lan,

    # 显式指定绑定地址（优先级高于 -Lan），例如 0.0.0.0 / 192.168.1.10。

    [string]$ListenAddress = '',

    # 额外允许的 Host 头主机名/IP（端口可省略），用于自定义域名或端口映射访问。

    [string[]]$AllowedHosts = @(),

    [string]$Token = ([Guid]::NewGuid().ToString('N')),

    [string]$ConfigPath = '',

    [switch]$SetPassword,

    [string]$PasswordFile = '',

    [string]$Password = '',

    [int]$SessionHours = 12,

    [int]$LoginLockSeconds = 60,

    [int]$LoginEarlyLockSeconds = 10,

    [int]$LoginEarlyLockMaxCount = 8,

    [int]$LoginEscalatedLockSeconds = 60,

    [int]$LoginAudioLockSeconds = 900,

    [int]$LoginNotifyThreshold = 6,

    [int]$LoginAudioThreshold = 10

)



$ErrorActionPreference = 'Stop'

$scriptRoot = $PSScriptRoot

if (-not $scriptRoot) { $scriptRoot = (Get-Location).Path }

$htmlPath = Join-Path $scriptRoot 'virtualbox-console.html'

$script:VBoxManage = $null

$script:Token = $Token
$script:SessionHours = $SessionHours

$script:RdpSync = [hashtable]::Synchronized(@{ LastRdpStatus = ''; LastRdpError = ''; LastRdpLog = ''; ActiveSessions = 0 })

$script:RdpJobs = New-Object System.Collections.Generic.List[object]

$script:RdpPool = $null



# 主请求 runspace 的日志文件（/rdp worker 在其独立 runspace 内另有同名函数，写同一文件）

$script:BridgeLogFile = $null

try {

    $bridgeLogDir = if ($env:ProgramData) { Join-Path $env:ProgramData 'VBoxWebBridge' } else { $scriptRoot }

    if (-not (Test-Path -LiteralPath $bridgeLogDir)) { New-Item -ItemType Directory -Path $bridgeLogDir -Force | Out-Null }

    $script:BridgeLogFile = Join-Path $bridgeLogDir 'bridge-rdp.log'

} catch { $script:BridgeLogFile = Join-Path $scriptRoot 'bridge-rdp.log' }



function Write-ProxyLog([string]$Text) {

    $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'

    $line = "[$stamp] [bridge] $Text"

    try { [Console]::WriteLine($line) } catch {}

    try { if ($script:BridgeLogFile) { Add-Content -LiteralPath $script:BridgeLogFile -Value $line -Encoding UTF8 } } catch {}

}



function Get-VBoxInstallDir {

    $candidates = @()

    try {

        $reg = Get-ItemProperty -Path 'HKLM:\SOFTWARE\Oracle\VirtualBox' -ErrorAction SilentlyContinue

        if ($reg.InstallDir) { $candidates += [string]$reg.InstallDir }

    } catch {}

    if ($env:VBOX_MSI_INSTALL_PATH) { $candidates += $env:VBOX_MSI_INSTALL_PATH }

    if ($env:VBOX_INSTALL_PATH) { $candidates += $env:VBOX_INSTALL_PATH }

    if ($env:ProgramFiles) { $candidates += (Join-Path $env:ProgramFiles 'Oracle\VirtualBox') }

    if (${env:ProgramFiles(x86)}) { $candidates += (Join-Path ${env:ProgramFiles(x86)} 'Oracle\VirtualBox') }

    foreach ($dir in $candidates) {

        if ($dir -and (Test-Path (Join-Path $dir 'VBoxManage.exe'))) { return $dir }

    }

    $cmd = Get-Command 'VBoxManage.exe' -ErrorAction SilentlyContinue

    if ($cmd) { return (Split-Path $cmd.Source -Parent) }

    return $null

}



function Get-VBoxManagePath {

    if ($script:VBoxManage -and (Test-Path $script:VBoxManage)) { return $script:VBoxManage }

    $dir = Get-VBoxInstallDir

    if ($dir) { $script:VBoxManage = Join-Path $dir 'VBoxManage.exe'; return $script:VBoxManage }

    throw '未找到 VBoxManage.exe。请确认 Windows 服务器已安装 Oracle VM VirtualBox。'

}



function ConvertTo-NativeQuotedArg([string]$Value) {

    $s = [string]$Value

    if ($s -match '[\x00\r\n]') { throw '命令参数包含非法控制字符。' }

    $sb = New-Object System.Text.StringBuilder

    [void]$sb.Append('"')

    $slashes = 0

    foreach ($ch in $s.ToCharArray()) {

        if ($ch -eq [char]92) {

            $slashes++

        } elseif ($ch -eq [char]34) {

            [void]$sb.Append(('\' * ($slashes * 2 + 1)))

            [void]$sb.Append('"')

            $slashes = 0

        } else {

            if ($slashes -gt 0) { [void]$sb.Append(('\' * $slashes)); $slashes = 0 }

            [void]$sb.Append($ch)

        }

    }

    if ($slashes -gt 0) { [void]$sb.Append(('\' * ($slashes * 2))) }

    [void]$sb.Append('"')

    return $sb.ToString()

}



function Invoke-VBoxRaw {

    param([string[]]$ArgList, [int]$TimeoutMs = 120000)

    $exe = Get-VBoxManagePath

    $psi = New-Object System.Diagnostics.ProcessStartInfo

    $psi.FileName = $exe

    $quoted = New-Object System.Collections.Generic.List[string]

    foreach ($a in $ArgList) { [void]$quoted.Add((ConvertTo-NativeQuotedArg ([string]$a))) }

    $psi.Arguments = ($quoted -join ' ')

    $psi.WorkingDirectory = (Split-Path $exe -Parent)

    $psi.UseShellExecute = $false

    $psi.CreateNoWindow = $true

    $psi.RedirectStandardOutput = $true

    $psi.RedirectStandardError = $true

    try { $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8 } catch {}

    $p = [System.Diagnostics.Process]::Start($psi)

    $outTask = $p.StandardOutput.ReadToEndAsync()

    $errTask = $p.StandardError.ReadToEndAsync()

    $done = $p.WaitForExit($TimeoutMs)

    if (-not $done) {

        try { $p.Kill() } catch {}

        throw "VBoxManage 执行超时（$($TimeoutMs/1000) 秒）"

    }

    $stdout = $outTask.Result

    $stderr = $errTask.Result

    return [pscustomobject]@{ exitCode = $p.ExitCode; stdout = $stdout; stderr = $stderr }

}



function Invoke-VBoxChecked {

    param([string[]]$ArgList, [int]$TimeoutMs = 120000)

    $r = Invoke-VBoxRaw -ArgList $ArgList -TimeoutMs $TimeoutMs

    if ($r.exitCode -ne 0) {

        $msg = ($r.stderr + ' ' + $r.stdout).Trim()

        if (-not $msg) { $msg = "ExitCode $($r.exitCode)" }

        throw $msg

    }

    return $r

}



function Get-VBoxStatus {

    $gui = @(Get-Process -Name 'VirtualBox' -ErrorAction SilentlyContinue).Count -gt 0

    $svc = @(Get-Process -Name 'VBoxSVC' -ErrorAction SilentlyContinue).Count -gt 0

    $ver = ''

    try { $ver = (Invoke-VBoxRaw -ArgList @('--version') -TimeoutMs 10000).stdout.Trim() } catch {}

    return [pscustomobject]@{

        virtualboxRunning = $gui

        vboxSvcRunning = $svc

        vboxmanagePath = $(try { Get-VBoxManagePath } catch { '' })

        version = $ver

        computerName = $env:COMPUTERNAME

    }

}



function Assert-VirtualBoxStarted {

    $st = Get-VBoxStatus

    if (-not $st.virtualboxRunning) {

        throw '前置限制生效：VirtualBox.exe 主程序未运行。请先启动 VirtualBox（或点击页面中的“启动 VirtualBox”）后再执行控制指令。'

    }

}



function Get-VmSummary([string]$Uuid) {

    $raw = (Invoke-VBoxRaw -ArgList @('showvminfo', $Uuid, '--machinereadable') -TimeoutMs 20000)

    if ($raw.exitCode -ne 0) { return $null }

    $kv = @{}

    foreach ($line in ($raw.stdout -split "`r?`n")) {

        if ($line -match '^([^=]+)=(.*)$') {

            $k = $matches[1].Trim('"')

            $v = $matches[2].Trim()

            if ($v.Length -ge 2 -and $v.StartsWith('"') -and $v.EndsWith('"')) { $v = $v.Substring(1, $v.Length - 2) }

            $kv[$k] = $v

            $kv[$k.ToLowerInvariant()] = $v

        }

    }

    $vmState = [string]$kv['VMState']

    $state = switch -Regex ($vmState) {

        '^running$' { 'running'; break }

        '^paused$' { 'paused'; break }

        '^saved$' { 'saved'; break }

        'starting' { 'starting'; break }

        default { 'poweroff' }

    }

    $vdi = ''

    $vdiKey = @($kv.Keys | Where-Object { $kv[$_] -match '\.(vdi|vmdk|vhd)$' } | Select-Object -First 1)

    if ($vdiKey.Count -gt 0) { $vdi = [string]$kv[$vdiKey[0]] }

    $ostype = [string]$kv['ostype']

    $osKind = if ($ostype -match 'Windows') { 'win' } elseif ($ostype -match 'Ubuntu') { 'ubuntu' } elseif ($ostype -match 'RedHat|Rocky') { 'rocky' } else { 'debian' }

    $nicType = [string]$kv['nic1']

    $netMode = switch ($nicType) { 'nat' {'NAT'} 'natnetwork' {'NAT 网络'} 'bridged' {'桥接网卡'} 'hostonly' {'仅主机(Host-Only)'} default {'NAT'} }

    $name = if ($kv['name']) { [string]$kv['name'] } else { $Uuid }

    $cpu = 2; if ($kv['cpus']) { $cpu = [int]$kv['cpus'] }

    $ram = 2048; if ($kv['memory']) { $ram = [int]$kv['memory'] }

    $vram = 128; if ($kv['vram']) { $vram = [int]$kv['vram'] }

    $execCap = 100; $ec = Get-MrVal $kv @('cpuexecutioncap','cpu-exec-cap','cpu-execution-cap') ''; if ($ec -match '^\d+$') { $execCap = [int]$ec }

    $fw = [string](Get-MrVal $kv @('firmware','Firmware') 'bios'); $isEfi = ($fw -match '^(?i)efi')

    $chip = [string](Get-MrVal $kv @('chipset','Chipset') 'piix3')

    $gfxRaw = [string](Get-MrVal $kv @('graphicscontroller','GraphicsController','graphics-adapter') 'VBoxSVGA'); $gfx = switch ($gfxRaw.ToLowerInvariant()) { 'vboxvga' {'VBoxVGA'} 'vboxsvga' {'VBoxSVGA'} 'vmsvga' {'VMSVGA'} default { $gfxRaw } }

    $boot1 = ([string](Get-MrVal $kv @('boot1') 'disk')).ToLowerInvariant()

    $nested = (Get-TruthOnOff (Get-MrVal $kv @('nested-hw-virt','nestedhwvirt','nested-paging-ex') 'off'))

    $secb = (Get-TruthOnOff (Get-MrVal $kv @('secureboot','secure-boot') 'off'))

    $tpm = [string](Get-MrVal $kv @('tpm-type','tpmtype') 'none'); if (-not $tpm -or $tpm -eq 'false' -or $tpm -eq 'off') { $tpm = 'none' }

    $a3d = Get-TruthOnOff (Get-MrVal $kv @('accelerate3d','accelerate-3d') 'off')

    $aud = Get-MrVal $kv @('audio-enabled','audioenabled','audio-out','audioout') ''

    $audVal = if ($aud -eq '') { 'Enabled' } elseif ($aud -match '^(?i)off|false|none|null|disabled') { 'Disabled' } else { 'Enabled' }

    $cb = [string](Get-MrVal $kv @('clipboard-mode','clipboardmode','clipboard') 'disabled')

    $dd = [string](Get-MrVal $kv @('drag-and-drop','draganddrop') 'disabled')

    $nType = [string](Get-MrVal $kv @('nictype1','nic-type1','nictype-1','nic1type') '')

    $cable = ([string](Get-MrVal $kv @('cableconnected1','cable-connected1') 'on')) -ne 'off'

    $ports = Get-MrPortForwards $kv

    $netMode = switch ($nicType) { 'nat' {'NAT'} 'natnetwork' {'NAT 网络'} 'bridged' {'桥接网卡'} 'hostonly' {'仅主机(Host-Only)'} 'intnet' {'内部网络'} 'none' {'未指定'} default { $nicType } }

    return [pscustomobject]@{

        id = $Uuid; uuid = $Uuid; name = $name; os = $ostype; osType = $osKind; state = $state

        cpu = $cpu; ram = $ram; vram = $vram; vdi = $vdi; diskFormat = 'VDI'

        mac = $(if ($kv['macaddress1']) { [string]$kv['macaddress1'] } else { '—' })

        nic = $nicType; nicType = $nType; netMode = $netMode; cableConnected = $cable

        vrde = ($kv['vrde'] -eq 'on' -or $kv['vrde'] -eq 'true' -or $kv['vrde'] -eq '1')

        vrdePort = $(if ($kv['vrdeport']) { [int]$kv['vrdeport'] } else { 3389 })

        vrdeAuth = $(if ($kv['vrdeauthtype']) { [string]$kv['vrdeauthtype'] } else { 'External' })

        cpusExecCap = $execCap; firmware = $(if ($isEfi) { 'efi' } else { 'bios' }); efi = $isEfi; chipset = $chip.ToUpperInvariant()

        graphics = $gfx; boot = $boot1; nestedVT = ($nested -eq 'on'); nestedhwvirt = $nested

        secureBoot = ($secb -eq 'on'); tpm = ($tpm -ne 'none'); tpmType = $tpm

        accel3d = ($a3d -eq 'on'); audio = $audVal; audioenabled = $(if ($audVal -eq 'Enabled') { 'on' } else { 'off' })

        clipboard = $cb; dragdrop = $dd; ports = $ports; group = [string](Get-MrVal $kv @('groups') '/')

    }

}



function Get-VmInventory {

    $r = Invoke-VBoxRaw -ArgList @('list', 'vms') -TimeoutMs 20000

    $list = New-Object System.Collections.Generic.List[object]

    if ($r.exitCode -ne 0) { return @() }

    foreach ($line in ($r.stdout -split "`r?`n")) {

        if ($line -match '^"(.+)"\s+\{([^}]+)\}$') {

            $s = Get-VmSummary $matches[2]

            if ($null -ne $s) { $list.Add($s) }

        }

    }

    return $list.ToArray()

}





function Get-MrVal($kv, [string[]]$Names, $Default = '') {

    foreach ($n in $Names) {

        if ($kv.ContainsKey($n) -and [string]$kv[$n] -ne '') { return $kv[$n] }

        $norm = (($n -replace '[-_\s]', '')).ToLowerInvariant()

        foreach ($k in $kv.Keys) {

            if ((($k -replace '[-_\s]', '')).ToLowerInvariant() -eq $norm -and [string]$kv[$k] -ne '') { return $kv[$k] }

        }

    }

    return $Default

}

function Get-TruthOnOff($Val) {

    $t = ([string]$Val).Trim().ToLowerInvariant()

    if ($t -in @('on','true','yes','1','enabled')) { return 'on' }

    return 'off'

}

function Get-MrPortForwards($kv) {

    $list = New-Object System.Collections.Generic.List[object]

    foreach ($k in $kv.Keys) {

        if ($k -match '^(?i)Forwarding\(\d+\)$') {

            $raw = [string]$kv[$k]

            # 兼容两种格式：name,proto,hip,hp,gip,gp 或 "rule_name"="..." 内嵌

            $parts = $raw -split ','

            if ($parts.Count -ge 5) {

                $list.Add([pscustomobject]@{

                    name = $parts[0].Trim('"'); protocol = $parts[1].ToUpperInvariant()

                    hostIP = $parts[2]; hostPort = $parts[3]

                    guestIP = $parts[4]; guestPort = $(if ($parts.Count -gt 5) { $parts[5] } else { '' })

                })

            }

        }

    }

    return @($list.ToArray())

}



function Get-VmRealDetail([string]$Uuid) {

    $base = Get-VmSummary $Uuid

    if ($null -eq $base) { throw "找不到虚拟机：$Uuid" }

    $raw = Invoke-VBoxRaw -ArgList @('showvminfo', $Uuid, '--machinereadable') -TimeoutMs 20000

    $kv = @{}

    foreach ($line in ($raw.stdout -split "`r?`n")) {

        if ($line -match '^([^=]+)=(.*)$') {

            $k = $matches[1].Trim('"'); $v = $matches[2].Trim()

            if ($v.Length -ge 2 -and $v.StartsWith('"') -and $v.EndsWith('"')) { $v = $v.Substring(1, $v.Length - 2) }

            $kv[$k] = $v

        }

    }

    $plainR = Invoke-VBoxRaw -ArgList @('showvminfo', $Uuid, '--details') -TimeoutMs 20000

    $plain = [string]$plainR.stdout

    if (-not $plain) { $plain = (Invoke-VBoxRaw -ArgList @('showvminfo', $Uuid) -TimeoutMs 20000).stdout }



    $chip = [string](Get-MrVal $kv @('chipset') $base.chipset)

    $pm = [regex]::Match($plain, '(?m)^Chipset:\s*([^\r\n]+)')

    if ($chip -eq '' -and $pm.Success) { $chip = $pm.Groups[1].Value.Trim() }

    $secb = $base.secureboot

    $pmSec = [regex]::Match($plain, '(?m)^Secure Boot:\s*([^\r\n]+)')

    if ($pmSec.Success) { $secb = Get-TruthOnOff $pmSec.Groups[1].Value }



    # 客户机增强功能：优先 guestproperty，绝不写死版本

    $gaVer = ''

    try {

        $gp = Invoke-VBoxRaw -ArgList @('guestproperty', 'get', $Uuid, '/VirtualBox/GuestAdd/Version') -TimeoutMs 8000

        if ($gp.exitCode -eq 0) {

            $m = [regex]::Match($gp.stdout, 'Value:\s*([^\r\n]+)')

            if ($m.Success -and $m.Groups[1].Value.Trim() -ne 'Not set') { $gaVer = $m.Groups[1].Value.Trim() }

        }

    } catch {}

    if (-not $gaVer) {

        $pmGa = [regex]::Match($plain, '(?m)^Guest Additions:\s*([^\r\n]+)')

        if ($pmGa.Success -and $pmGa.Groups[1].Value.Trim() -notmatch 'Not installed|未安装') { $gaVer = $pmGa.Groups[1].Value.Trim() }

    }



    # 存储控制器与挂载介质（machinereadable 形如 "SATA-0-0"="..."）

    $ctrls = New-Object System.Collections.Generic.List[object]

    $seenCtrl = @{}

    $cm = [regex]::Matches($plain, '(?m)^Storage Controller (\d+):\s*Name = ([^,]+),\s*Type = ([^,]+),[^\r\n]*')

    foreach ($m in $cm) {

        $nm = $m.Groups[2].Value.Trim(); $tp = $m.Groups[3].Value.Trim()

        if (-not $seenCtrl.ContainsKey($nm)) { $seenCtrl[$nm] = $true; $ctrls.Add([pscustomobject]@{ name = $nm; type = $tp }) }

    }

    $storage = New-Object System.Collections.Generic.List[object]

    foreach ($k in $kv.Keys) {

        if ($k -match '^([A-Za-z]+)-(\d+)-(\d+)$') {

            $val = [string]$kv[$k]

            if ($val -eq 'none' -or $val -eq 'emptydrive' -or $val -eq '') { continue }

            $ctrlName = $matches[1]

            if ($ctrlName -match '^(?i)storagecontrollername') { continue }

            $kind = 'hdd'

            if ($val -match '(?i)\.iso$' -or $val -match '(?i)GuestAdditions') { $kind = 'iso' }

            $storage.Add([pscustomobject]@{ ctrl = $ctrlName; port = [int]$matches[2]; dev = [int]$matches[3]; medium = $val; kind = $kind })

        }

    }

    if ($ctrls.Count -eq 0 -and $storage.Count -gt 0) {

        $done = @{}

        foreach ($st in $storage) {

            if (-not $done.ContainsKey($st.ctrl)) { $done[$st.ctrl] = $true; $ctrls.Add([pscustomobject]@{ name = $st.ctrl; type = $st.ctrl }) }

        }

    }

    $usbBits = New-Object System.Collections.Generic.List[string]

    foreach ($pair in @(@('usbohci','OHCI 1.1'),@('usbehci','EHCI 2.0'),@('usbxhci','xHCI 3.0'))) {

        $uv = [string](Get-MrVal $kv @($pair[0]) '')

        if ($uv -match '^(?i)on|true|1|enabled') { $usbBits.Add($pair[1]) }

    }

    $usbText = if ($usbBits.Count -gt 0) { 'USB ' + ($usbBits -join ' + ') } else { 'USB 未启用或未配置' }



    $vramTotal = $base.vram

    if ($vramTotal -le 0) { $vramTotal = 128 }



    return [pscustomobject]@{

        id = $base.id; uuid = $base.uuid; name = $base.name; os = $base.os; osType = $base.osType; state = $base.state

        cpu = $base.cpu; ram = $base.ram; vram = $base.vram; vramTotal = $vramTotal; vdi = $base.vdi

        cpusExecCap = $base.cpusExecCap; efi = $base.efi; firmware = $base.firmware; chipset = $chip

        nestedVT = $base.nestedVT; secureBoot = $base.secureBoot

        tpm = $base.tpm; tpmType = $base.tpmType; boot = $base.boot; graphics = $base.graphics

        accel3d = $base.accel3d; audio = $base.audio; clipboard = $base.clipboard; dragdrop = $base.dragdrop

        mac = $base.mac; nic = $base.nic; nicType = $base.nicType; netMode = $base.netMode; cableConnected = $base.cableConnected

        ports = $base.ports; vrde = $base.vrde; vrdePort = $base.vrdePort; vrdeAuth = $base.vrdeAuth

        group = $base.group; gaVersion = $gaVer; storage = @($storage.ToArray()); storageCtrls = @($ctrls.ToArray()); usbText = $usbText

        rawConfig = [pscustomobject]@{

            name = $base.name; group = ($base.group -replace '^/',''); memory = [string]$base.ram; cpus = [string]$base.cpu

            cpusetcap = [string]$base.cpusExecCap; vram = [string]$base.vram

            nestedhwvirt = $base.nestedhwvirt; firmware = $base.firmware; tpmtype = [string]$base.tpmType

            secureboot = $secb; boot1 = $base.boot; graphicscontroller = ([string]$base.graphics).ToLowerInvariant()

            accel3d = $(if ($base.accel3d) { 'on' } else { 'off' })

            audioenabled = $(if ($base.audio -eq 'Enabled') { 'on' } else { 'off' })

            clipboardmode = ([string]$base.clipboard).ToLowerInvariant()

            draganddrop = ([string]$base.dragdrop).ToLowerInvariant()

        }

    }

}



function Convert-ConfigCanonical([string]$Key, $Val) {

    $sVal = [string]$Val

    switch ($Key) {

        'memory'  { if ($sVal -match '^-?\d+$') { return [string][int]$sVal } else { return $sVal } }

        'cpus'    { if ($sVal -match '^-?\d+$') { return [string][int]$sVal } else { return $sVal } }

        'cpusetcap' { if ($sVal -match '^-?\d+$') { return [string][int]$sVal } else { return $sVal } }

        'vram'    { if ($sVal -match '^-?\d+$') { return [string][int]$sVal } else { return $sVal } }

        'vrdeport' { return $sVal }

        'firmware' { if ($sVal -match '^(?i)efi') { return 'efi' } else { return 'bios' } }

        'graphicscontroller' { return $sVal.ToLowerInvariant() }

        'audioenabled' { if ($sVal -in @('Enabled','on','true','1')) { return 'on' } else { return 'off' } }

        'group'   { return ($sVal -replace '^/','') }

        default {

            if ($sVal -in @('on','true','yes','1','enabled')) { return 'on' }

            if ($sVal -in @('off','false','no','0','disabled')) { return 'off' }

            return $sVal.ToLowerInvariant()

        }

    }

}



function Get-VmItemSpecs {

    return @(

        @{ Key='name'; Label='虚拟机名称'; Flags=@('--name'); Live=$null; LiveMode='' }

        @{ Key='group'; Label='分组标签'; Flags=@('--groups'); Live=$null; LiveMode='' }

        @{ Key='memory'; Label='内存大小'; Flags=@('--memory'); Live=$null; LiveMode='' }

        @{ Key='cpus'; Label='处理器数量'; Flags=@('--cpus'); Live=$null; LiveMode='' }

        @{ Key='cpusetcap'; Label='CPU 执行上限'; Flags=@('--cpuexecutioncap','--cpu-execution-cap'); Live=@('controlvm','{u}','cpuexecutioncap','{v}'); LiveMode='replace' }

        @{ Key='vram'; Label='显存大小'; Flags=@('--vram'); Live=$null; LiveMode='' }

        @{ Key='nestedhwvirt'; Label='嵌套虚拟化'; Flags=@('--nested-hw-virt','--nestedhwvirt'); Live=$null; LiveMode='' }

        @{ Key='firmware'; Label='EFI 固件'; Flags=@('--firmware'); Live=$null; LiveMode='' }

        @{ Key='tpmtype'; Label='虚拟 TPM 类型'; Flags=@('--tpm-type','--tpmtype'); Live=$null; LiveMode='' }

        @{ Key='secureboot'; Label='安全启动 Secure Boot'; Flags=@('--secureboot'); Live=$null; LiveMode='' }

        @{ Key='boot1'; Label='第一启动顺序'; Flags=@('--boot1'); Live=$null; LiveMode='' }

        @{ Key='graphicscontroller'; Label='显卡控制器'; Flags=@('--graphicscontroller'); Live=$null; LiveMode='' }

        @{ Key='accel3d'; Label='3D 加速'; Flags=@('--accelerate3d','--accelerate-3d'); Live=$null; LiveMode='' }

        @{ Key='audioenabled'; Label='音频输出'; Flags=@('--audio-enabled','--audioenabled'); Live=$null; LiveMode='' }

        @{ Key='clipboardmode'; Label='共享剪贴板策略'; Flags=@('--clipboard-mode','--clipboard'); Live=@('controlvm','{u}','clipboard','mode','{v}'); LiveMode='replace' }

        @{ Key='draganddrop'; Label='拖放策略'; Flags=@('--drag-and-drop','--draganddrop'); Live=@('controlvm','{u}','draganddrop','{v}'); LiveMode='replace' }

        @{ Key='vrde'; Label='VRDE 远程显示'; Flags=@('--vrde'); Live=@('controlvm','{u}','vrde','{v}'); LiveMode='replace' }

        @{ Key='vrdeport'; Label='VRDE 端口'; Flags=@('--vrde-port','--vrdeport'); Live=@('controlvm','{u}','vrdeport','{v}'); LiveMode='replace' }

        @{ Key='vrdeauthtype'; Label='VRDE 认证类型'; Flags=@('--vrde-auth-type','--vrdeauthtype'); Live=$null; LiveMode='' }

    )

}



function Format-VBoxErrMsg([string]$Raw) {

    $lines = ($Raw -split "`r?`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '^VBoxManage.exe:\s*error:\s*Details:' -and $_ -notmatch '^Context:' }

    $clean = ($lines -join ' ') -replace 'VBoxManage\.exe:\s*error:\s*', ''

    $clean = $clean -replace 'The machine ''[^'']+'' is already locked for a session.*', '虚拟机正在运行或被会话锁定（already locked）'

    if ($clean.Length -gt 320) { $clean = $clean.Substring(0, 320) + '…' }

    return $clean.Trim()

}



function Test-IsLockErr([string]$Text) {

    return ($Text -match 'VBOX_E_INVALID_OBJECT_STATE|already locked|must be stopped|must be powered off|powered off|being unlocked|cannot be changed while')

}



function Invoke-SingleItemModify([string]$Uuid, $Spec, [string]$Value, [bool]$IsLiveState) {

    $key = [string]$Spec.Key

    $errBuf = ''

    # 1) 运行/暂停状态优先 controlvm 在线命令（真正支持热修改的项）

    if ($IsLiveState -and $Spec.Live) {

        $lArgs = @()

        foreach ($a in @($Spec.Live)) {

            $la = ([string]$a) -replace '\{u\}', $Uuid -replace '\{v\}', $Value

            $lArgs += $la

        }

        $lr = Invoke-VBoxRaw -ArgList $lArgs -TimeoutMs 30000

        if ($lr.exitCode -eq 0) { return [pscustomobject]@{ ok = $true; via = 'controlvm'; err = '' } }

        $errBuf = ($lr.stderr + ' ' + $lr.stdout).Trim()

        # controlvm 不支持/失败时继续尝试 modifyvm（对部分设置 VBox 会写入配置）

    }

    # 2) modifyvm（多个候选参数名回退）

    foreach ($flag in @($Spec.Flags)) {

        $r = Invoke-VBoxRaw -ArgList @('modifyvm', $Uuid, $flag, $Value) -TimeoutMs 45000

        if ($r.exitCode -eq 0) { return [pscustomobject]@{ ok = $true; via = 'modifyvm'; err = '' } }

        $errBuf = ($r.stderr + ' ' + $r.stdout).Trim()

        if (-not (Test-IsLockErr $errBuf)) {

            # 参数名不存在（Invalid parameter）时尝试下一个候选别名；其他业务错误直接返回

            if ($errBuf -notmatch 'Invalid parameter|Unknown parameter|unknown option|Syntax error|Usage:') {

                # 可能是本组里不支持的参数语法，若是候选多于 1 个且提示参数错误，仍尝试下一个

                if (@($Spec.Flags).Count -le 1) { break }

            }

        } else {

            # 运行中锁定错误无需继续试别名

            break

        }

    }

    $isLock = Test-IsLockErr $errBuf

    return [pscustomobject]@{ ok = $false; via = ''; lockErr = $isLock; err = (Format-VBoxErrMsg $errBuf) }

}



function Invoke-VmModifyAndVerify([string]$Uuid, [object[]]$Pairs, [bool]$OfflineOnly = $false) {

    $specs = Get-VmItemSpecs

    $cur = Get-VmSummary $Uuid

    $isLiveState = (-not $OfflineOnly) -and ($cur.state -in @('running','paused'))

    $results = New-Object System.Collections.Generic.List[object]

    $rcMap = @{}

    foreach ($sp in $specs) { $rcMap[$sp.Key] = $sp }



    foreach ($pair in $Pairs) {

        $k = [string]$pair.key

        $v = [string]$pair.value

        if ($k -eq 'audioenabled' -and ($v -eq 'True' -or $v -eq 'true')) { $v = 'on' }

        if ($k -eq 'audioenabled' -and ($v -eq 'False' -or $v -eq 'false')) { $v = 'off' }

        $sp = $rcMap[$k]

        if ($null -eq $sp) {

            $results.Add([pscustomobject]@{ key=$k; label=$k; status='failed'; detail='不支持的配置项'; requested=$v; actual='' })

            continue

        }

        $res = Invoke-SingleItemModify $Uuid $sp $v $isLiveState

        if ($res.ok) {

            $results.Add([pscustomobject]@{ key=$k; label=$sp.Label; status='applied'; detail=('通过 ' + $res.via + ' 下发成功'); requested=$v; actual='' })

        } elseif ($res.lockErr -or $isLiveState) {

            $msg = if ($isLiveState -and -not $sp.Live) { '该项需关机（断电）后修改，运行中无法生效' } elseif ($isLiveState) { '运行中下发被拒绝或回读不一致，需关机后修改' } else { '配置写入失败或需重启虚拟机后生效' }

            $results.Add([pscustomobject]@{ key=$k; label=$sp.Label; status='needs_offline'; detail=$msg; requested=$v; actual='' })

        } else {

            $results.Add([pscustomobject]@{ key=$k; label=$sp.Label; status='failed'; detail=$res.err; requested=$v; actual='' })

        }

    }



    Start-Sleep -Milliseconds 500

    $detail = $null

    try { $detail = Get-VmRealDetail $Uuid } catch {}

    if ($null -ne $detail) {

        foreach ($r in @($results.ToArray())) {

            if ($r.status -eq 'applied') {

                $rawVal = $detail.rawConfig.PSObject.Properties[[string]$r.key]

                if ($null -ne $rawVal) {

                    $actual = [string]$rawVal.Value

                    $r.actual = $actual

                    $expC = Convert-ConfigCanonical $r.key $r.requested

                    $actC = Convert-ConfigCanonical $r.key $actual

                    if ($expC -ne $actC) {

                        $r.status = 'mismatch'

                        $r.detail = ('命令返回成功，但回读配置仍是 ' + $actual + '（可能被运行会话覆盖，需关机后修改）')

                    } else {

                        $r.detail = '已生效并经 showvminfo 回读一致'

                    }

                }

            }

        }

    }

    $pend = @($results.ToArray() | Where-Object { $_.status -eq 'needs_offline' -or $_.status -eq 'mismatch' })

    $pendPairs = New-Object System.Collections.Generic.List[object]

    foreach ($p in $pend) { $pendPairs.Add([pscustomobject]@{ key = $p.key; value = $p.requested; label = $p.label }) }

    return [pscustomobject]@{

        ok = (@($results.ToArray() | Where-Object { $_.status -ne 'applied' }).Count -eq 0)

        applied = @($results.ToArray() | Where-Object { $_.status -eq 'applied' }).Count

        items = @($results.ToArray())

        pendingOffline = @($pendPairs.ToArray())

        detail = $detail

        warnings = @($results.ToArray() | Where-Object { $_.status -ne 'applied' } | ForEach-Object { $_.label + '：' + $_.detail })

    }

}



function Get-PropVal($obj, [string]$name, $default = $null) {

    if ($null -ne $obj -and $obj.PSObject.Properties[$name]) { return $obj.$name }

    return $default

}





function Get-LocalHostIps {

    $list = New-Object System.Collections.Generic.List[string]

    try {

        foreach ($ni in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {

            if ($ni.OperationalStatus -ne [System.Net.NetworkInformation.OperationalStatus]::Up) { continue }

            foreach ($ua in $ni.GetIPProperties().UnicastAddresses) {

                if ($ua.Address.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) { continue }

                $s = $ua.Address.ToString()

                if ($s.StartsWith('127.') -or $s.StartsWith('169.254.')) { continue }

                if (-not $list.Contains($s)) { $list.Add($s) }

            }

        }

    } catch {}

    return $list.ToArray()

}



# ================= 局域网访问（-Lan / -ListenAddress）与 Host/Origin 校验 =================

$script:LanMode = [bool]$Lan -or -not [string]::IsNullOrWhiteSpace($ListenAddress)

$script:LocalIpSet = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

foreach ($__ip in @(Get-LocalHostIps)) { [void]$script:LocalIpSet.Add([string]$__ip) }

$script:AllowedHostSet = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

foreach ($__h in @($AllowedHosts)) {

    if ([string]::IsNullOrWhiteSpace($__h)) { continue }

    $__only = ([string]$__h).Trim().TrimEnd('/') -replace '^[a-zA-Z]+://', ''

    $__only = ($__only -split '[/:]')[0].TrimStart('[').TrimEnd(']').TrimEnd('.').ToLowerInvariant()

    if ($__only) { [void]$script:AllowedHostSet.Add($__only) }

}



function Test-IpLiteralHost([string]$HostOnly) {

    $parsed = $null

    return [System.Net.IPAddress]::TryParse($HostOnly, [ref]$parsed)

}



# 判断来源 IP 是否为回环/私网/链路本地（用于决定是否自动向页面注入令牌）。

function Test-PrivateOrLoopbackIp([System.Net.IPAddress]$Ip) {

    if ($null -eq $Ip) { return $false }

    if ([System.Net.IPAddress]::IsLoopback($Ip)) { return $true }

    if ($Ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {

        $b = $Ip.GetAddressBytes()

        if ($b[0] -eq 10) { return $true }

        if ($b[0] -eq 192 -and $b[1] -eq 168) { return $true }

        if ($b[0] -eq 172 -and $b[1] -ge 16 -and $b[1] -le 31) { return $true }

        if ($b[0] -eq 169 -and $b[1] -eq 254) { return $true }

        return $false

    }

    if ($Ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) {

        $b = $Ip.GetAddressBytes()

        if ($b[0] -eq 0xFE -and ($b[1] -band 0xC0) -eq 0x80) { return $true } # fe80::/10

        if (($b[0] -band 0xFE) -eq 0xFC) { return $true }                       # fc00::/7 ULA

        return $false

    }

    return $false

}



function Get-HostOnly([string]$HostHeader) {

    $h = ([string]$HostHeader).Trim()

    try {

        $u = New-Object System.Uri(('http://' + $h))

        return $u.Host.TrimEnd('.').ToLowerInvariant()

    } catch {

        if ($h.StartsWith('[')) { return (($h -replace '^\[([^\]]+)\].*$', '$1').TrimEnd('.').ToLowerInvariant()) }

        return (($h -split ':')[0].TrimEnd('.').ToLowerInvariant())

    }

}



# 校验 HTTP Host 头：默认仅回环；-Lan 时额外允许本机网卡 IP、计算机名、任意 IP 字面量与 -AllowedHosts。

function Test-BridgeHostAllowed([string]$HostHeader) {

    if ([string]::IsNullOrWhiteSpace($HostHeader)) { return $false }

    $hostOnly = Get-HostOnly $HostHeader

    if (-not $hostOnly) { return $false }

    if ($hostOnly -eq 'localhost' -or $hostOnly -eq '127.0.0.1' -or $hostOnly -eq '::1') { return $true }

    if (-not $script:LanMode) { return $false }

    try { if ($hostOnly -eq $env:COMPUTERNAME.TrimEnd('.').ToLowerInvariant()) { return $true } } catch {}

    if ($script:LocalIpSet.Contains($hostOnly)) { return $true }

    if (Test-IpLiteralHost $hostOnly) { return $true }

    if ($script:AllowedHostSet.Contains($hostOnly)) { return $true }

    return $false

}



# 校验浏览器 Origin（WebSocket / 跨域 RPC）。无 Origin（非浏览器客户端）放行；

# 同源的本机/局域网地址放行；保留豆包/飞书在线页来源。

function Test-BridgeOriginAllowed([string]$OriginHeader, [bool]$AllowNullOrigin = $false) {

    $o = [string]$OriginHeader

    if ([string]::IsNullOrWhiteSpace($o)) { return $true }

    if ($o -eq 'null') { return [bool]$AllowNullOrigin }

    try { $u = New-Object System.Uri($o) } catch { return $false }

    if ($u.Host -match '\.(doubao|feishu)\.(link|com)$') { return $true }

    if ($u.Port -eq $Port) {

        $hostWithPort = if ($u.Host.Contains(':')) { "[$($u.Host)]:$($u.Port)" } else { "$($u.Host):$($u.Port)" }

        if (Test-BridgeHostAllowed $hostWithPort) { return $true }

    }

    return $false

}



function Get-ExtensionPackInfo {

    $r = Invoke-VBoxRaw -ArgList @('list', 'extpacks') -TimeoutMs 15000

    $txt = $r.stdout

    $hasEnabledField = [bool]($txt -match '(?m)^Enabled:\s*')

    $enabledOk = (-not $hasEnabledField) -or [bool]($txt -match 'Enabled:\s*true')

    $hasUsableField = [bool]($txt -match '(?m)^Usable:\s*')

    $usableOk = if ($hasUsableField) { [bool]($txt -match 'Usable:\s*true') } else { [bool]($txt -match 'Enabled:\s*true') }

    $hasVrdeModule = [bool]($txt -match 'VRDE Module:\s*\S+' -or $txt -match 'Oracle VM VirtualBox Extension Pack')

    $ok = ($r.exitCode -eq 0 -and $enabledOk -and $usableOk -and $hasVrdeModule)

    $names = @([regex]::Matches($txt, 'Pack no\.\s*\d+:\s*(.+)') | ForEach-Object { $_.Groups[1].Value.Trim() })

    $baseName = if ($names.Count -gt 0) { ($names -join ', ') } else { '未检测到 Extension Pack' }

    $verMatch = [regex]::Match($txt, '(?m)^Version:\s*([0-9.]+)')

    $revMatch = [regex]::Match($txt, '(?m)^Revision:\s*([0-9]+)')

    $packVer = if ($verMatch.Success) { $verMatch.Groups[1].Value } else { '' }

    $packRev = if ($revMatch.Success) { $revMatch.Groups[1].Value } else { '' }

    $label = $baseName

    if ($packVer) {

        $label = "$baseName $packVer" + $(if ($packRev) { " (r$packRev)" } else { '' })

    }

    return [pscustomobject]@{ ok = $ok; label = $label; name = $baseName; version = $packVer; revision = $packRev; usable = $usableOk; vrdeModule = ([regex]::Match($txt, 'VRDE Module:\s*(\S+)').Groups[1].Value); raw = $txt }

}



function Test-LocalTcpPort([int]$PortNum) {

    if ($PortNum -lt 1 -or $PortNum -gt 65535) { return $false }

    $c = New-Object System.Net.Sockets.TcpClient

    try {

        $iar = $c.BeginConnect('127.0.0.1', $PortNum, $null, $null)

        if (-not $iar.AsyncWaitHandle.WaitOne(900)) { return $false }

        $c.EndConnect($iar)

        return $true

    } catch { return $false } finally { try { $c.Close() } catch {} }

}



function Invoke-VrdeFlag([string]$Uuid, [string]$NewFlag, [string]$LegacyFlag, [string]$Value) {

    $r = Invoke-VBoxRaw -ArgList @('modifyvm', $Uuid, $NewFlag, $Value) -TimeoutMs 40000

    if ($r.exitCode -eq 0) { return }

    if ($LegacyFlag) {

        $r2 = Invoke-VBoxRaw -ArgList @('modifyvm', $Uuid, $LegacyFlag, $Value) -TimeoutMs 40000

        if ($r2.exitCode -eq 0) { return }

        $msg = (($r.stderr + ' ' + $r.stdout + ' ' + $r2.stderr + ' ' + $r2.stdout).Trim())

        throw "$NewFlag 设置失败：$msg"

    }

    throw "$NewFlag 设置失败：$(($r.stderr + ' ' + $r.stdout).Trim())"

}



function New-VrdePemCertificate([string]$CommonName) {

    $src = @'

using System;

using System.Collections.Generic;

using System.Security.Cryptography;

using System.Text;



public static class VboxVrdePem {

    private static byte[] Concat(params byte[][] arr) {

        int n = 0;

        foreach (var a in arr) n += a.Length;

        var r = new byte[n];

        int p = 0;

        foreach (var a in arr) { Buffer.BlockCopy(a, 0, r, p, a.Length); p += a.Length; }

        return r;

    }

    private static byte[] L(byte tag, byte[] body) {

        int n = body.Length;

        byte[] len;

        if (n < 128) len = new byte[] { (byte)n };

        else {

            var tmp = new List<byte>();

            int v = n;

            while (v > 0) { tmp.Insert(0, (byte)(v & 0xFF)); v >>= 8; }

            var l = new byte[1 + tmp.Count];

            l[0] = (byte)(0x80 | tmp.Count);

            tmp.CopyTo(l, 1);

            len = l;

        }

        return Concat(new byte[] { tag }, len, body);

    }

    private static byte[] Seq(params byte[][] parts) { return L(0x30, Concat(parts)); }

    private static byte[] SetOf(params byte[][] parts) { return L(0x31, Concat(parts)); }

    private static byte[] BigInt(byte[] unsigned) {

        int s = 0;

        while (s < unsigned.Length - 1 && unsigned[s] == 0) s++;

        int cnt = unsigned.Length - s;

        bool needZero = (unsigned[s] & 0x80) != 0;

        byte[] body = new byte[cnt + (needZero ? 1 : 0)];

        if (needZero) body[0] = 0;

        Buffer.BlockCopy(unsigned, s, body, needZero ? 1 : 0, cnt);

        return L(0x02, body);

    }

    private static byte[] BigIntSmall(int v) { return L(0x02, new byte[] { (byte)v }); }

    private static byte[] Octet(byte[] b) { return L(0x04, b); }

    private static byte[] Bits(byte[] b) { return L(0x03, Concat(new byte[] { 0 }, b)); }

    private static byte[] Utf8(string s) { return L(0x0C, Encoding.UTF8.GetBytes(s)); }

    private static byte[] UtcTime(DateTime dt) {

        string s = dt.ToUniversalTime().ToString("yyMMddHHmmss") + "Z";

        return L(0x17, Encoding.ASCII.GetBytes(s));

    }

    private static byte[] Oid(string dotted) {

        var parts = dotted.Split('.');

        var body = new List<byte>();

        body.Add((byte)(int.Parse(parts[0]) * 40 + int.Parse(parts[1])));

        for (int i = 2; i < parts.Length; i++) {

            ulong v = ulong.Parse(parts[i]);

            var stack = new Stack<byte>();

            stack.Push((byte)(v & 0x7F));

            v >>= 7;

            while (v > 0) { stack.Push((byte)(0x80 | (int)(v & 0x7F))); v >>= 7; }

            while (stack.Count > 0) body.Add(stack.Pop());

        }

        return L(0x06, body.ToArray());

    }

    private static byte[] AlgRsaSha256() { return Seq(Oid("1.2.840.113549.1.1.11"), L(0x05, new byte[0])); }

    private static string ToPem(string label, byte[] der) {

        string b64 = Convert.ToBase64String(der);

        var sb = new StringBuilder();

        sb.Append("-----BEGIN ").Append(label).Append("-----\n");

        for (int i = 0; i < b64.Length; i += 64) {

            int len = Math.Min(64, b64.Length - i);

            sb.Append(b64.Substring(i, len)).Append('\n');

        }

        sb.Append("-----END ").Append(label).Append("-----\n");

        return sb.ToString();

    }



    private static byte[] BuildPkcs1(RSAParameters rp) {

        return Seq(

            BigIntSmall(0), BigInt(rp.Modulus), BigInt(rp.Exponent), BigInt(rp.D),

            BigInt(rp.P), BigInt(rp.Q), BigInt(rp.DP), BigInt(rp.DQ), BigInt(rp.InverseQ)

        );

    }

    public static string[] FromSystemCert(byte[] certRaw, RSAParameters rp) {

        return new string[] { ToPem("CERTIFICATE", certRaw), ToPem("RSA PRIVATE KEY", BuildPkcs1(rp)) };

    }

    public static string[] Generate(string cn) {

        RSA rsa;

        try {

            var csp = new CspParameters(24, "Microsoft Enhanced RSA and AES Cryptographic Provider", Guid.NewGuid().ToString()) { Flags = CspProviderFlags.CreateEphemeralKey };

            rsa = new RSACryptoServiceProvider(2048, csp);

        } catch {

            rsa = RSA.Create(2048);

        }

        using (rsa) {

            var rp = rsa.ExportParameters(true);

            byte[] pubKeySeq = Seq(BigInt(rp.Modulus), BigInt(rp.Exponent));

            byte[] spki = Seq(Seq(Oid("1.2.840.113549.1.1.1"), L(0x05, new byte[0])), Bits(pubKeySeq));

            byte[] name = Seq(SetOf(Seq(Oid("2.5.4.3"), Utf8(cn))));

            DateTime nb = DateTime.UtcNow.AddDays(-1);

            DateTime na = DateTime.UtcNow.AddYears(10);

            // Extensions: BasicConstraints CA=TRUE, KeyUsage digitalSignature+keyEncipherment, SKID

            byte[] bcExt = Seq(Oid("2.5.29.19"), L(0x01, new byte[] { 0xFF }), Octet(Seq(L(0x01, new byte[] { 0xFF }))));

            byte[] kuExt = Seq(Oid("2.5.29.15"), L(0x01, new byte[] { 0xFF }), Octet(L(0x03, new byte[] { 5, 0xA0 })));

            byte[] hashAlg;

            using (var sha1 = SHA1.Create()) hashAlg = sha1.ComputeHash(pubKeySeq);

            byte[] skidVal = L(0x04, new List<byte>(hashAlg).GetRange(0, 20).ToArray());

            byte[] skidExt = Seq(Oid("2.5.29.14"), Octet(skidVal));

            byte[] extSeqBody = Seq(bcExt, kuExt, skidExt);

            byte[] extExplicit = L(0xA3, extSeqBody);

            byte[] tbs = Seq(

                L(0xA0, BigIntSmall(2)),

                BigInt(Guid.NewGuid().ToByteArray()),

                AlgRsaSha256(),

                name,

                Seq(UtcTime(nb), UtcTime(na)),

                name,

                spki,

                extExplicit

            );

            byte[] sig;

            var rsc = rsa as RSACryptoServiceProvider;

            if (rsc != null) {

                using (var sha = SHA256.Create()) sig = rsc.SignData(tbs, sha);

            } else {

                sig = rsa.SignData(tbs, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);

            }

            byte[] cert = Seq(tbs, AlgRsaSha256(), Bits(sig));

            byte[] pkcs1 = Seq(

                BigIntSmall(0), BigInt(rp.Modulus), BigInt(rp.Exponent), BigInt(rp.D),

                BigInt(rp.P), BigInt(rp.Q), BigInt(rp.DP), BigInt(rp.DQ), BigInt(rp.InverseQ)

            );

            return new string[] { ToPem("CERTIFICATE", cert), ToPem("RSA PRIVATE KEY", pkcs1) };

        }

    }

}

'@

    if (-not ('VboxVrdePem' -as [type])) { Add-Type -TypeDefinition $src -ErrorAction Stop }

    # Windows 优先用系统原生 New-SelfSignedCertificate 签发证书（避免不同 .NET Framework/CSP 下手写签名触发 ASN.1 标记异常）

    if ($env:OS -eq 'Windows_NT') {

        $nsc = Get-Command New-SelfSignedCertificate -ErrorAction SilentlyContinue

        if ($nsc) {

            $cert = $null

            try {

                try {

                    $cert = New-SelfSignedCertificate -Subject ("CN=" + $CommonName) -CertStoreLocation 'Cert:\CurrentUser\My' `

                        -KeyExportPolicy Exportable -KeySpec KeyExchange -KeyLength 2048 -HashAlgorithm SHA256 `

                        -Provider 'Microsoft Enhanced RSA and AES Cryptographic Provider' `

                        -NotBefore (Get-Date).AddDays(-1) -NotAfter (Get-Date).AddYears(10) -ErrorAction Stop

                } catch {

                    $cert = New-SelfSignedCertificate -Subject ("CN=" + $CommonName) -CertStoreLocation 'Cert:\CurrentUser\My' `

                        -KeyExportPolicy Exportable -KeySpec KeyExchange -KeyLength 2048 -HashAlgorithm SHA256 `

                        -NotBefore (Get-Date).AddDays(-1) -NotAfter (Get-Date).AddYears(10) -ErrorAction Stop

                }

                $rsaObj = $null

                try { $rsaObj = [System.Security.Cryptography.X509Certificates.RSACertificateExtensions]::GetRSAPrivateKey($cert) } catch {}

                if (-not $rsaObj) { $rsaObj = $cert.PrivateKey }

                if (-not $rsaObj) { throw 'New-SelfSignedCertificate 未能导出 RSA 私钥对象' }

                try {

                    $rp = $rsaObj.ExportParameters($true)

                    return [VboxVrdePem]::FromSystemCert($cert.RawData, $rp)

                } finally {

                    if ($rsaObj -is [System.IDisposable]) { try { $rsaObj.Dispose() } catch {} }

                }

            } finally {

                if ($cert -and $cert.Thumbprint) {

                    try { Remove-Item -LiteralPath ("Cert:\CurrentUser\My\" + $cert.Thumbprint) -Force -ErrorAction SilentlyContinue } catch {}

                }

            }

        }

    }

    return [VboxVrdePem]::Generate($CommonName)

}





function Ensure-VrdePemFiles([string]$Uuid, [string]$Label, [string]$CustomCert, [string]$CustomKey, [string]$CustomCa) {

    if ($CustomCert -and $CustomKey) {

        if (-not (Test-Path -LiteralPath $CustomCert)) { throw "指定的服务端证书文件不存在：$CustomCert" }

        if (-not (Test-Path -LiteralPath $CustomKey)) { throw "指定的服务端私钥文件不存在：$CustomKey" }

        $ca = if ($CustomCa) { $CustomCa } else { $CustomCert }

        if (-not (Test-Path -LiteralPath $ca)) { throw "指定的 CA 证书文件不存在：$ca" }

        return [pscustomobject]@{ cert = (Resolve-Path -LiteralPath $CustomCert).ProviderPath; key = (Resolve-Path -LiteralPath $CustomKey).ProviderPath; ca = (Resolve-Path -LiteralPath $ca).ProviderPath; generated = $false }

    }

    $roots = @()

    if ($env:ProgramData) { $roots += (Join-Path $env:ProgramData 'VBoxWebBridge\vrde-certs') }

    if ($env:LOCALAPPDATA) { $roots += (Join-Path $env:LOCALAPPDATA 'VBoxWebBridge\vrde-certs') }

    $scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }

    $roots += (Join-Path $scriptDir 'vrde-certs')

    $dir = $null

    foreach ($r in $roots) {

        try {

            if (-not (Test-Path -LiteralPath $r)) { New-Item -ItemType Directory -Path $r -Force | Out-Null }

            $testFile = Join-Path $r ('.wtest-' + [guid]::NewGuid().ToString('N'))

            [IO.File]::WriteAllText($testFile, 'ok')

            Remove-Item -LiteralPath $testFile -Force -ErrorAction SilentlyContinue

            $dir = $r

            break

        } catch {}

    }

    if (-not $dir) { throw '无法找到可写目录存放 VRDE 自签名 PEM 证书（ProgramData / LocalAppData / 脚本目录均不可写）。可在高级设置中改用自定义 PEM 证书路径。' }

    $vmDir = Join-Path $dir $Uuid

    if (-not (Test-Path -LiteralPath $vmDir)) { New-Item -ItemType Directory -Path $vmDir -Force | Out-Null }

    $certFile = Join-Path $vmDir 'server_cert.pem'

    $keyFile = Join-Path $vmDir 'server_key_private.pem'

    $caFile = Join-Path $vmDir 'ca_cert.pem'

    $needNew = (-not (Test-Path -LiteralPath $certFile)) -or (-not (Test-Path -LiteralPath $keyFile)) -or ((Get-Item -LiteralPath $certFile).Length -lt 200) -or ((Get-Item -LiteralPath $keyFile).Length -lt 200)

    if ($needNew) {

        $safeCn = ($Label -replace '[^A-Za-z0-9._-]', '-')

        if (-not $safeCn) { $safeCn = 'VM' }

        $cn = 'VBoxVRDE-' + $safeCn.Substring(0, [Math]::Min(40, $safeCn.Length))

        $pair = New-VrdePemCertificate $cn

        $asciiNoBom = New-Object System.Text.ASCIIEncoding

        [IO.File]::WriteAllText($certFile, $pair[0], $asciiNoBom)

        [IO.File]::WriteAllText($keyFile, $pair[1], $asciiNoBom)

        [IO.File]::WriteAllText($caFile, $pair[0], $asciiNoBom)

    }

    if (-not (Test-Path -LiteralPath $caFile)) {

        [IO.File]::WriteAllText($caFile, [IO.File]::ReadAllText($certFile), (New-Object System.Text.ASCIIEncoding))

    }

    return [pscustomobject]@{ cert = $certFile; key = $keyFile; ca = $caFile; generated = $true }

}



function Clear-FinishedRdpJobs {

    for ($i = $script:RdpJobs.Count - 1; $i -ge 0; $i--) {

        $j = $script:RdpJobs[$i]

        if ($j.handle.IsCompleted) {

            try { $j.ps.EndInvoke($j.handle) } catch {}

            try { $j.ps.Dispose() } catch {}

            $script:RdpJobs.RemoveAt($i)

        } elseif (((Get-Date) - $j.started).TotalHours -gt 12) {

            try { $j.ps.Stop() } catch {}

            try { $j.ps.Dispose() } catch {}

            $script:RdpJobs.RemoveAt($i)

        }

    }

}



function Start-RdpProxySession($ClientTcp, [string]$Code) {

    $ps = [powershell]::Create()

    $ps.RunspacePool = $script:RdpPool

    [void]$ps.AddScript($Code).AddArgument($ClientTcp).AddArgument($script:Token).AddArgument($script:RdpSync).AddArgument($script:Sessions)

    $h = $ps.BeginInvoke()

    $script:RdpJobs.Add([pscustomobject]@{ ps = $ps; handle = $h; started = (Get-Date) })

}



# ================= 宿主机输入注入（VirtualBox COM IMouse/IKeyboard） =================

# 与 VRDP/RDP 输入通道完全独立：在宿主机通过 VirtualBox Main API 模拟物理鼠标键盘，

# 作为 IronRDP 快速/慢速输入在 VRDP 上不生效时的兜底。仅监听回环 + 令牌，风险等同 VBoxManage controlvm。

$script:InputSessions = @{}



function Get-GuestScreenResolution($Console, [int]$FallbackW, [int]$FallbackH) {

    $w = $FallbackW; $h = $FallbackH

    if ($w -le 0) { $w = 1280 }

    if ($h -le 0) { $h = 720 }

    try {

        $ow = 0; $oh = 0; $bpp = 0

        $Console.Display.GetScreenResolution(0, [ref]$ow, [ref]$oh, [ref]$bpp) | Out-Null

        if ($ow -gt 0 -and $oh -gt 0) { $w = [int]$ow; $h = [int]$oh }

    } catch {}

    return @($w, $h)

}



function Close-InputSession([string]$Uuid) {

    if (-not $Uuid) { return }

    if ($script:InputSessions.ContainsKey($Uuid)) {

        $en = $script:InputSessions[$Uuid]

        try { if ($en.Keyboard) { $en.Keyboard.ReleaseKeys() | Out-Null } } catch {}

        try { if ($en.Session) { $en.Session.UnlockMachine() | Out-Null } } catch {}

        try {

            foreach ($cn in @('Mouse','Keyboard','Console','Machine','VBox','Session')) {

                $o = $en.$cn; if ($o) { [void][System.Runtime.InteropServices.Marshal]::ReleaseComObject($o) }

            }

        } catch {}

        $script:InputSessions.Remove($Uuid)

        Write-ProxyLog "输入注入会话已释放：$Uuid"

    }

}



function Connect-InputSession([string]$Uuid) {

    Assert-VirtualBoxStarted

    $info = Get-VmSummary $Uuid

    if ($null -eq $info) { throw "找不到虚拟机：$Uuid" }

    if ($info.state -ne 'running') { throw "虚拟机当前状态为 $($info.state)，只有运行中的虚拟机才能注入键鼠。" }



    if ($script:InputSessions.ContainsKey($Uuid)) {

        $cached = $script:InputSessions[$Uuid]

        try { [void]$cached.Mouse.AbsoluteSupported; return $cached }

        catch { Close-InputSession $Uuid }

    }



    $entry = $null

    try {

        $vbox = New-Object -ComObject VirtualBox.VirtualBox

        $machine = $vbox.FindMachine($Uuid)

        $session = New-Object -ComObject VirtualBox.Session

        # LockType_Shared = 1（Write=2 会与运行中的 VM 会话冲突）；同一 session 上取 Console

        $machine.LockMachine($session, 1)

        $console = $session.Console

        $mouse = $console.Mouse

        $keyboard = $console.Keyboard

        $abs = $false

        try { $abs = [bool]$mouse.AbsoluteSupported } catch {}

        $res = Get-GuestScreenResolution $console 1280 720

        $entry = [pscustomobject]@{

            VBox = $vbox; Machine = $machine; Session = $session; Console = $console

            Mouse = $mouse; Keyboard = $keyboard; Display = $console.Display; Absolute = $abs

            W = [int]$res[0]; H = [int]$res[1]; LastX = -1; LastY = -1; Batches = 0

        }

        $script:InputSessions[$Uuid] = $entry

        Write-ProxyLog "输入注入会话已建立：$($info.name) absolute=$abs 分辨率=$($entry.W)x$($entry.H)"

        return $entry

    } catch {

        if ($entry) { try { $entry.Session.UnlockMachine() | Out-Null } catch {} }

        throw ("通过 VirtualBox COM 建立输入会话失败：" + $_.Exception.Message + "。请确认桥接运行在安装 VirtualBox 的同一台 Windows 上、VirtualBox 已启动，且虚拟机未被独占写锁定。")

    }

}



function Invoke-InputEventBatch([string]$Uuid, $Events, [int]$FbW, [int]$FbH) {

    $en = Connect-InputSession $Uuid

    # 分辨率可能因客户机 resize 改变，每 120 个批次刷新一次

    $en.Batches = [int]$en.Batches + 1

    # 每次事件批次都通过已缓存的 COM Display/Mouse 实时读取客户机当前屏幕尺寸与绝对指针支持状态。
    # 这样即使客户机在 Windows 显示设置或 VirtualBox 设置里临时改了分辨率，坐标也能立刻自动对齐（无需新开 COM 会话）。
    try {

        if (-not $en.PSObject.Properties['Display'] -or $null -eq $en.Display) { $en | Add-Member -NotePropertyName Display -NotePropertyValue $en.Console.Display -Force }

        if ($en.Display) {

            $ow = 0; $oh = 0; $obpp = 0

            $en.Display.GetScreenResolution(0, [ref]$ow, [ref]$oh, [ref]$obpp) | Out-Null

            if ($ow -gt 0 -and $oh -gt 0) { $en.W = [int]$ow; $en.H = [int]$oh }

        }

    } catch {}

    try { if ($en.Mouse) { $en.Absolute = [bool]$en.Mouse.AbsoluteSupported } } catch {}

    $sent = 0

    foreach ($ev in @($Events)) {

        if ($null -eq $ev) { continue }

        $kind = [string]$ev.t

        switch ($kind) {

            'm' {

                $btn = 0; if ($null -ne $ev.b) { $btn = [int]$ev.b }

                $dz = 0; if ($null -ne $ev.dz) { $dz = [int]$ev.dz }

                $dw = 0; if ($null -ne $ev.dw) { $dw = [int]$ev.dw }

                $hasPos = ($null -ne $ev.nx -and $null -ne $ev.ny)

                # 用 IronRDP 画布真实像素尺寸做坐标映射：VRDP 画面在客户机分辨率不一致时按 1:1 像素贴左上角（可能带黑边或裁剪），
                # 因此画布像素坐标直接对应客户机像素；若超出客户机实际屏幕范围（点在黑边区）则收敛到客户机屏幕边缘。
                $cw = $FbW; if ($cw -le 0) { $cw = [int]$en.W }

                $ch = $FbH; if ($ch -le 0) { $ch = [int]$en.H }

                $x = $en.LastX; $y = $en.LastY

                if ($hasPos) {

                    $nx = [double]$ev.nx; $ny = [double]$ev.ny

                    if ($nx -lt 0) { $nx = 0 } elseif ($nx -gt 1) { $nx = 1 }

                    if ($ny -lt 0) { $ny = 0 } elseif ($ny -gt 1) { $ny = 1 }

                    if ($en.Absolute) {

                        $cx = [double][Math]::Round($nx * $cw)

                        $cy = [double][Math]::Round($ny * $ch)

                        $x = [int][Math]::Max(1, [Math]::Min([int]$en.W, [int]$cx))

                        $y = [int][Math]::Max(1, [Math]::Min([int]$en.H, [int]$cy))

                    } else {

                        $x = [int][Math]::Max(1, [Math]::Min($cw, [Math]::Round($nx * $cw)))

                        $y = [int][Math]::Max(1, [Math]::Min($ch, [Math]::Round($ny * $ch)))

                    }

                }

                if ($en.Absolute) {

                    if ($x -lt 1) { $x = [int]($en.W / 2) }

                    if ($y -lt 1) { $y = [int]($en.H / 2) }

                    [void]$en.Mouse.PutMouseEventAbsolute($x, $y, $dz, $dw, $btn)

                    $en.LastX = $x; $en.LastY = $y

                } else {

                    $dx = 0; $dy = 0

                    if ($hasPos -and $en.LastX -ge 0) { $dx = $x - $en.LastX; $dy = $y - $en.LastY }

                    [void]$en.Mouse.PutMouseEvent($dx, $dy, $dz, $dw, $btn)

                    if ($hasPos) { $en.LastX = $x; $en.LastY = $y }

                }

                $sent++

            }

            'k' {

                foreach ($c in @($ev.codes)) { [void]$en.Keyboard.PutScancode([int]$c); $sent++ }

            }

            'cad' { [void]$en.Keyboard.PutCAD(); $sent++ }

            'releasekeys' { [void]$en.Keyboard.ReleaseKeys(); $sent++ }

            'str' {

                $txt = [string]$ev.text

                if ($txt.Length -gt 0) {

                    # 可打印字符串走 VBoxManage（受客户机键盘布局影响）；作为扫描码之外的补充

                    $rr = Invoke-VBoxRaw -ArgList @('controlvm', $Uuid, 'keyboardputstring', $txt) -TimeoutMs 15000

                    if ($rr.exitCode -ne 0) { throw ('keyboardputstring 失败：' + ($rr.stderr + ' ' + $rr.stdout).Trim()) }

                    $sent++

                }

            }

            default { }

        }

    }

    return [pscustomobject]@{ sent = $sent; absolute = [bool]$en.Absolute; width = $en.W; height = $en.H; canvasWidth = $FbW; canvasHeight = $FbH }

}



# ================= r34 安装密码与登录会话 =================

$script:SessionHours = 12
$script:Sessions = [hashtable]::Synchronized(@{})
$script:LoginFailures = @{}

function Get-VBoxDeckAuthConfigPath {
    if (-not [string]::IsNullOrWhiteSpace($ConfigPath)) {
        return [IO.Path]::GetFullPath($ConfigPath)
    }
    $base = if ($env:ProgramData) { Join-Path $env:ProgramData 'VBoxDeck' } else { Join-Path $scriptRoot '.vboxdeck-config' }
    return (Join-Path $base 'auth.json')
}

function ConvertTo-VBoxDeckPasswordHash([string]$Password) {
    if ([string]::IsNullOrEmpty($Password)) { throw '密码不能为空' }
    $iterations = 200000
    $salt = New-Object byte[] 16
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($salt) } finally { $rng.Dispose() }
    $pbkdf2 = New-Object Security.Cryptography.Rfc2898DeriveBytes($Password, $salt, $iterations)
    try { $hash = $pbkdf2.GetBytes(32) } finally { $pbkdf2.Dispose() }
    return ('pbkdf2-sha1${0}${1}${2}' -f $iterations, [Convert]::ToBase64String($salt), [Convert]::ToBase64String($hash))
}

function Test-VBoxDeckPassword([string]$Password, [string]$StoredHash) {
    if ([string]::IsNullOrEmpty($Password) -or [string]::IsNullOrWhiteSpace($StoredHash)) { return $false }
    $parts = [string]$StoredHash -split '\$'
    if ($parts.Count -ne 4 -or $parts[0] -ne 'pbkdf2-sha1') { return $false }
    [int]$iterations = 0
    if (-not [int]::TryParse($parts[1], [ref]$iterations) -or $iterations -lt 10000) { return $false }
    try {
        $salt = [Convert]::FromBase64String($parts[2])
        $expected = [Convert]::FromBase64String($parts[3])
        $pbkdf2 = New-Object Security.Cryptography.Rfc2898DeriveBytes($Password, $salt, $iterations)
        try { $actual = $pbkdf2.GetBytes($expected.Length) } finally { $pbkdf2.Dispose() }
        if ($actual.Length -ne $expected.Length) { return $false }
        $diff = 0
        for ($i = 0; $i -lt $actual.Length; $i++) { $diff = $diff -bor ($actual[$i] -bxor $expected[$i]) }
        return ($diff -eq 0)
    } catch { return $false }
}

function Set-VBoxDeckPassword {
    param([Parameter(Mandatory=$true)][string]$Path, [Parameter(Mandatory=$true)][string]$Password)
    if ($Password.Length -lt 6) { throw '访问密码至少需要 6 个字符' }
    $dir = Split-Path -Path $Path -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $cfg = [ordered]@{
        version = 1
        authRequired = $true
        passwordHash = (ConvertTo-VBoxDeckPasswordHash $Password)
        updatedAt = (Get-Date).ToString('o')
    }
    $json = $cfg | ConvertTo-Json -Depth 5
    [IO.File]::WriteAllText($Path, $json, (New-Object System.Text.UTF8Encoding($false)))
    if ($env:OS -eq 'Windows_NT') {
        try {
            & icacls.exe $Path /inheritance:r /grant:r '*S-1-5-18:F' '*S-1-5-32-544:F' '*S-1-5-32-545:R' | Out-Null
        } catch {}
    }
    return $Path
}

function Read-VBoxDeckAuthConfig([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $cfg = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8) | ConvertFrom-Json
    if (-not $cfg.passwordHash) { throw "密码配置文件缺少 passwordHash：$Path" }
    return $cfg
}

function Read-VBoxDeckPasswordFromConsole {
    while ($true) {
        $p1Secure = Read-Host '请设置 VBoxDeck 网页访问密码（至少 6 个字符，输入时不显示）' -AsSecureString
        $p2Secure = Read-Host '请再次输入密码确认' -AsSecureString
        $b1 = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($p1Secure)
        $b2 = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($p2Secure)
        try {
            $p1 = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b1)
            $p2 = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b2)
            if ($p1.Length -lt 6) { Write-Host '密码至少需要 6 个字符。' -ForegroundColor Yellow; continue }
            if ($p1 -cne $p2) { Write-Host '两次输入不一致，请重新设置。' -ForegroundColor Yellow; continue }
            return $p1
        } finally {
            if ($b1 -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b1) }
            if ($b2 -ne [IntPtr]::Zero) { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b2) }
        }
    }
}

function Initialize-VBoxDeckAuth {
    param([string]$Path, [string]$CliPassword = '', [string]$PasswordFile = '')
    if (-not [string]::IsNullOrWhiteSpace($PasswordFile)) {
        $filePassword = [IO.File]::ReadAllText($PasswordFile, [Text.Encoding]::UTF8).Trim()
        Set-VBoxDeckPassword -Path $Path -Password $filePassword | Out-Null
        return (Read-VBoxDeckAuthConfig $Path)
    }
    if (-not [string]::IsNullOrEmpty($CliPassword)) {
        Set-VBoxDeckPassword -Path $Path -Password $CliPassword | Out-Null
        return (Read-VBoxDeckAuthConfig $Path)
    }
    $existing = Read-VBoxDeckAuthConfig $Path
    if ($existing) { return $existing }
    if (-not [string]::IsNullOrEmpty($env:VBOXDECK_BOOTSTRAP_PASSWORD)) {
        Set-VBoxDeckPassword -Path $Path -Password $env:VBOXDECK_BOOTSTRAP_PASSWORD | Out-Null
        return (Read-VBoxDeckAuthConfig $Path)
    }
    $interactive = $false
    try { $interactive = (-not [Console]::IsInputRedirected -and [Environment]::UserInteractive) } catch {}
    if ($interactive) {
        $newPassword = Read-VBoxDeckPasswordFromConsole
        Set-VBoxDeckPassword -Path $Path -Password $newPassword | Out-Null
        return (Read-VBoxDeckAuthConfig $Path)
    }
    throw "尚未设置 VBoxDeck 访问密码。请先运行安装程序，或在交互式命令行中启动一次桥接按提示设置密码；也可使用 -SetPassword 参数。配置路径：$Path"
}

function New-BridgeSessionToken([string]$Password) {
    if (-not (Test-VBoxDeckPassword $Password $script:AuthConfig.passwordHash)) { return $null }
    $bytes = New-Object byte[] 32
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $token = -join ($bytes | ForEach-Object { $_.ToString('x2') })
    $now = Get-Date
    $script:Sessions[$token] = [pscustomobject]@{ Created = $now; LastSeen = $now; Expires = $now.AddHours($script:SessionHours) }
    return $token
}

function Test-BridgeSessionToken([string]$Token) {
    if ([string]::IsNullOrWhiteSpace($Token)) { return $false }
    $session = $null
    try { $session = $script:Sessions[$Token] } catch { return $false }
    if (-not $session) { return $false }
    if ($session.Expires -lt (Get-Date)) {
        try { $script:Sessions.Remove($Token) } catch {}
        return $false
    }
    try { $session.LastSeen = Get-Date } catch {}
    return $true
}

function Remove-BridgeSessionToken([string]$Token) {
    if ($Token) { try { $script:Sessions.Remove($Token) } catch {} }
}

function Get-BridgeCookieValue($Req, [string]$Name) {
    $raw = [string]$Req.headers['cookie']
    if (-not $raw) { return '' }
    foreach ($part in ($raw -split ';')) {
        $kv = $part.Trim() -split '=', 2
        if ($kv.Count -eq 2 -and $kv[0] -ceq $Name) {
            try { return [Uri]::UnescapeDataString($kv[1]) } catch { return $kv[1] }
        }
    }
    return ''
}

function Get-BridgeRequestToken($Req) {
    $headerToken = [string]$Req.headers['x-vbox-token']
    if (-not [string]::IsNullOrWhiteSpace($headerToken)) { return $headerToken.Trim() }
    return (Get-BridgeCookieValue $Req 'vboxdeck_session')
}

function Test-BridgeRequestAuthorized($Req) {
    return (Test-BridgeSessionToken (Get-BridgeRequestToken $Req))
}

function Get-BridgeLoginLockInfo([string]$Ip) {
    if (-not $Ip) { return [pscustomobject]@{ Locked = $false; RemainingSeconds = 0; Count = 0 } }
    $item = $script:LoginFailures[$Ip]
    if (-not $item) { return [pscustomobject]@{ Locked = $false; RemainingSeconds = 0; Count = 0 } }
    $now = Get-Date
    if ($item.LockedUntil -and $item.LockedUntil -gt $now) {
        $remaining = [int][Math]::Ceiling(($item.LockedUntil - $now).TotalSeconds)
        return [pscustomobject]@{ Locked = $true; RemainingSeconds = [Math]::Max(1, $remaining); Count = [int]$item.Count }
    }
    if ($item.LockedUntil) { $item.LockedUntil = $null }
    return [pscustomobject]@{ Locked = $false; RemainingSeconds = 0; Count = [int]$item.Count }
}

function Register-BridgeLoginFailure([string]$Ip) {
    if (-not $Ip) { return [pscustomobject]@{ Count = 1; LockSeconds = 0; Level = 'none'; Notify = $false; PlayAudio = $false } }
    $item = $script:LoginFailures[$Ip]
    if (-not $item) { $item = [pscustomobject]@{ Count = 0; LockedUntil = $null } }
    if ($item.LockedUntil -and $item.LockedUntil -le (Get-Date)) { $item.LockedUntil = $null }

    $item.Count = [int]$item.Count + 1
    $count = [int]$item.Count
    $lockSeconds = 0
    $level = 'none'
    $notify = $false
    $audio = $false

    if ($count -ge $LoginAudioThreshold) {
        $lockSeconds = $LoginAudioLockSeconds
        $level = 'audio'
        $notify = $true
        $audio = $true
    } elseif ($count -ge $LoginNotifyThreshold) {
        $lockSeconds = $LoginEscalatedLockSeconds
        $level = 'notify'
        $notify = $true
    } elseif ($count -ge 5) {
        $lockSeconds = $LoginLockSeconds
        $level = 'lock'
    }

    # 用户指定：第 1-8 次失败后的锁定统一为 10 秒；不改变第 6 次起通知、第 10 次起语音的阈值。
    if ($count -ge 1 -and $count -le $LoginEarlyLockMaxCount) {
        $lockSeconds = $LoginEarlyLockSeconds
        if ($level -eq 'none') { $level = 'early-lock' }
    }

    if ($lockSeconds -gt 0) { $item.LockedUntil = (Get-Date).AddSeconds($lockSeconds) }
    $script:LoginFailures[$Ip] = $item

    return [pscustomobject]@{
        Count = $count
        LockSeconds = $lockSeconds
        Level = $level
        Notify = $notify
        PlayAudio = $audio
    }
}

function Clear-BridgeLoginFailures([string]$Ip) {
    if ($Ip) { $script:LoginFailures.Remove($Ip) }
}

function Get-BridgeLoginAnnouncement([int]$Count) {
    if ($Count -lt $LoginAudioThreshold) { return $null }

    $chineseLines = @(
        '一，系统检测到连续多次密码输入错误，登录功能已按安全规则临时锁定。',
        '二，锁定期间，请停止继续尝试，不要关闭程序。',
        '三，请管理员核查访问来源，网页用户等待锁定结束后再进行操作。',
        '四，本次异常登录记录将被主机保存。'
    )
    $englishLines = @(
        '1. The system has detected multiple consecutive incorrect password attempts. The login function has been temporarily locked in accordance with security rules.',
        '2. Please stop further attempts during the lock period and do not close the program.',
        '3. Administrators are requested to verify the access source. Web users may retry after the lock expires.',
        '4. This abnormal login record will be saved on the host.'
    )

    return [pscustomobject]@{
        title = 'VBoxDeck 登录安全提示'
        chineseLines = $chineseLines
        englishTitle = 'VBoxDeck Login Security Notice'
        englishLines = $englishLines
        audioUrl = '/alert-voice.wav?v=r46'
        playAudio = $true
    }
}

function Invoke-BridgeAttackAlert([string]$Ip, [int]$FailureCount, [bool]$PlayAudio) {
    $message = "IP $Ip 已连续 $FailureCount 次输入错误的 VBoxDeck 访问密码，登录已临时锁定。"
    if ($PlayAudio) { $message += ' 已达到音频告警阈值。' }

    try { Write-ProxyLog "安全告警：$message" } catch {}
    Write-Host "[VBoxDeck 安全告警] $message" -ForegroundColor Red

    if ($env:OS -ne 'Windows_NT') { return }

    # 桌面通知和 msg.exe 放在独立子进程，避免通知组件异常影响语音播放。
    try {
        $env:VBOXDECK_ALERT_MESSAGE = $message
        $notifyScript = @'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
$msg = $env:VBOXDECK_ALERT_MESSAGE
if (-not $msg) { $msg = '检测到多次 VBoxDeck 登录失败。' }
$notify = $null
try {
    $notify = New-Object System.Windows.Forms.NotifyIcon
    $notify.Icon = [System.Drawing.SystemIcons]::Warning
    $notify.BalloonTipTitle = 'VBoxDeck 登录安全警告'
    $notify.BalloonTipText = $msg
    $notify.Visible = $true
    $notify.ShowBalloonTip(30000)
} catch {}
try {
    $msgExe = Join-Path $env:WINDIR 'System32\msg.exe'
    if (Test-Path -LiteralPath $msgExe) {
        Start-Process -FilePath $msgExe -ArgumentList @('*', '/TIME:60', $msg) -WindowStyle Hidden | Out-Null
    }
} catch {}
Start-Sleep -Seconds 20
if ($notify) { try { $notify.Visible = $false; $notify.Dispose() } catch {} }
'@
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($notifyScript))
        Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ArgumentList @('-NoProfile', '-NonInteractive', '-EncodedCommand', $encoded) | Out-Null
    } catch {
        try { Write-ProxyLog "安全通知进程启动失败：$($_.Exception.Message)" } catch {}
    }

    # 直接调用系统默认播放器运行告警声音文件。
    if ($PlayAudio) {
        try {
            $voiceFile = Join-Path $PSScriptRoot 'alert-voice.wav'
            if (Test-Path -LiteralPath $voiceFile) {
                Start-Process -FilePath $voiceFile | Out-Null
            } else {
                [System.Media.SystemSounds]::Hand.Play()
            }
        } catch {
            try { Write-ProxyLog "主机告警语音启动失败：$($_.Exception.Message)" } catch {}
            try { [System.Media.SystemSounds]::Hand.Play() } catch {}
        }
    }
}

function Get-BridgeSessionCookie([string]$Token, [int]$MaxAgeSeconds) {
    return ('vboxdeck_session={0}; Path=/; HttpOnly; SameSite=Strict; Max-Age={1}' -f $Token, $MaxAgeSeconds)
}

function Get-BridgeLoginHtml {
    return @'
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>VBoxDeck 登录</title>
<style>
*{box-sizing:border-box}body{margin:0;min-height:100vh;display:grid;place-items:center;background:linear-gradient(135deg,#eef4ff,#f8fafc 45%,#eefbf5);font-family:"Microsoft YaHei",system-ui,sans-serif;color:#172033}.card{width:min(410px,calc(100vw - 32px));background:#fff;border:1px solid #e4e9f2;border-radius:18px;padding:30px;box-shadow:0 24px 70px rgba(20,40,80,.16)}.logo{width:46px;height:46px;border-radius:13px;background:#246bfd;color:#fff;display:grid;place-items:center;font-weight:800;margin-bottom:16px}h1{font-size:21px;margin:0 0 7px}.sub{color:#667085;font-size:13px;line-height:1.7;margin:0 0 22px}label{display:block;font-size:13px;font-weight:700;margin-bottom:8px}input{width:100%;height:44px;border:1px solid #d6deeb;border-radius:10px;padding:0 13px;font-size:14px;outline:none}input:focus{border-color:#246bfd;box-shadow:0 0 0 3px rgba(36,107,253,.13)}button{width:100%;height:44px;border:0;border-radius:10px;background:#246bfd;color:#fff;font-weight:750;font-size:14px;margin-top:16px;cursor:pointer}button:disabled{opacity:.6;cursor:wait}.err{display:none;margin-top:13px;padding:10px 12px;border-radius:9px;background:#fff1f0;border:1px solid #ffd2cd;color:#a3261b;font-size:12px;line-height:1.6}.alert{display:none;margin-top:14px;padding:13px 14px;border-radius:11px;background:#fff7ed;border:1px solid #fed7aa;color:#7c2d12;font-size:12px;line-height:1.7}.alert.show{display:block}.alert-title{font-weight:800;font-size:13px;margin-bottom:8px}.alert p{margin:0 0 7px}.en-title{font-weight:800;margin:10px 0 6px;color:#9a3412}.en p{color:#6b3a22}.voice-btn{width:100%;height:36px;margin-top:4px;border:1px solid #fdba74;border-radius:9px;background:#fff;color:#9a3412;font-weight:750;font-size:12px;cursor:pointer}.voice-btn:hover{background:#ffedd5}.foot{margin-top:18px;color:#98a2b3;font-size:11px;text-align:center}
</style>
</head>
<body>
<form class="card" id="loginForm">
 <div class="logo">V</div>
 <h1>登录 VBoxDeck</h1>
 <p class="sub">该控制台已启用访问密码。请输入安装时设置的密码；登录状态默认保留 12 小时。</p>
 <label for="password">访问密码</label>
 <input id="password" type="password" autocomplete="current-password" autofocus required>
 <div class="err" id="err"></div>
 <section class="alert" id="alertPanel" aria-live="polite">
   <div class="alert-title" id="alertTitle"></div>
   <div id="alertZh"></div>
   <div class="en-title" id="alertEnTitle"></div>
   <div class="en" id="alertEn"></div>
   <button class="voice-btn" id="replayVoice" type="button" hidden>播放安全语音</button>
   <audio id="alertAudio" preload="none"></audio>
 </section>
 <button id="btn" type="submit">登录并进入控制台</button>
 <div class="foot">VBoxDeck Local Bridge · 所有控制请求均需登录会话</div>
</form>
<script>
const form=document.getElementById('loginForm'),input=document.getElementById('password'),err=document.getElementById('err'),btn=document.getElementById('btn');
const alertPanel=document.getElementById('alertPanel'),alertTitle=document.getElementById('alertTitle'),alertZh=document.getElementById('alertZh'),alertEnTitle=document.getElementById('alertEnTitle'),alertEn=document.getElementById('alertEn'),replayVoice=document.getElementById('replayVoice'),alertAudio=document.getElementById('alertAudio');
function fillLines(node,lines){node.innerHTML='';(Array.isArray(lines)?lines:[]).forEach(text=>{const p=document.createElement('p');p.textContent=text;node.appendChild(p)})}
function showAnnouncement(a){
 if(!a)return;
 alertTitle.textContent=a.title||'VBoxDeck 登录安全提示';
 fillLines(alertZh,a.chineseLines);alertEnTitle.textContent=a.englishTitle||'';fillLines(alertEn,a.englishLines);
 alertPanel.classList.add('show');
 if(a.audioUrl){alertAudio.src=a.audioUrl;replayVoice.hidden=false;const playPromise=alertAudio.play();if(playPromise&&playPromise.catch){playPromise.catch(()=>{replayVoice.textContent='点击播放安全语音'})}}
}
replayVoice.addEventListener('click',()=>{alertAudio.currentTime=0;alertAudio.play().catch(()=>{replayVoice.textContent='当前浏览器禁止自动播放，请再次点击播放'})});
let lockTimer=null;
function showError(t){err.textContent=t;err.style.display='block'}
function startLockdown(seconds){
 clearInterval(lockTimer);
 let left=Math.max(1,Number(seconds)||60);
 input.disabled=true;btn.disabled=true;
 const tick=()=>{
   btn.textContent='已锁定，请等待 '+left+' 秒';
   if(left<=0){clearInterval(lockTimer);input.disabled=false;btn.disabled=false;btn.textContent='登录并进入控制台';input.focus();return}
   left--;
 };
 tick();lockTimer=setInterval(tick,1000);
}
form.addEventListener('submit',async e=>{
 e.preventDefault();err.style.display='none';alertPanel.classList.remove('show');
 if(input.disabled)return;
 btn.disabled=true;btn.textContent='正在验证…';
 try{
  const res=await fetch('/api/login',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({password:input.value})});
  const j=await res.json().catch(()=>null);
  if(res.ok&&j&&j.ok){location.replace('/');return}
  showError((j&&j.error)||('登录失败（HTTP '+res.status+'）'));
  if(j&&j.announcement){showAnnouncement(j.announcement)}
  if(j&&j.retryAfter){startLockdown(j.retryAfter)}
  else{btn.disabled=false;btn.textContent='登录并进入控制台';input.select()}
 }catch(ex){showError('无法连接桥接服务：'+ex.message);btn.disabled=false;btn.textContent='登录并进入控制台'}
});
</script>
</body>
</html>
'@
}

function Handle-AuthHttpRequest($Stream, $Req, [string]$Origin, [string]$ClientIp) {
    $cors = Get-BridgeCorsHeaders $Origin
    $reqPath = (($Req.path -split '\?')[0])
    try {
        if ($Req.method -eq 'OPTIONS') {
            Send-HttpResponse $Stream 204 'application/json; charset=utf-8' ([byte[]]@()) $cors
            return
        }

        if ($reqPath -eq '/api/logout') {
            $token = Get-BridgeRequestToken $Req
            Remove-BridgeSessionToken $token
            $cors['Set-Cookie'] = Get-BridgeSessionCookie '' 0
            $bytes = [Text.Encoding]::UTF8.GetBytes('{"ok":true}')
            Send-HttpResponse $Stream 200 'application/json; charset=utf-8' $bytes $cors
            return
        }

        if ($reqPath -ne '/api/login') {
            $bytes = [Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"Not Found"}')
            Send-HttpResponse $Stream 404 'application/json; charset=utf-8' $bytes $cors
            return
        }

        if ($Req.method -ne 'POST') {
            $bytes = [Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"仅支持 POST"}')
            Send-HttpResponse $Stream 405 'application/json; charset=utf-8' $bytes $cors
            return
        }

        $lockInfo = Get-BridgeLoginLockInfo $ClientIp
        if ($lockInfo.Locked) {
            $lockResponse = @{ ok = $false; locked = $true; retryAfter = $lockInfo.RemainingSeconds; error = ("登录失败次数过多，请 {0} 秒后再试。" -f $lockInfo.RemainingSeconds) }
            $lockAnnouncement = Get-BridgeLoginAnnouncement $lockInfo.Count
            if ($lockAnnouncement) { $lockResponse.announcement = $lockAnnouncement }
            $lockJson = $lockResponse | ConvertTo-Json -Depth 6 -Compress
            Send-HttpResponse $Stream 429 'application/json; charset=utf-8' ([Text.Encoding]::UTF8.GetBytes($lockJson)) $cors
            return
        }

        $bodyBytes = Read-HttpRequestBody $Stream $Req.contentLength 65536
        $payload = $null
        try { $payload = [Text.Encoding]::UTF8.GetString($bodyBytes) | ConvertFrom-Json } catch {}
        $password = if ($payload) { [string]$payload.password } else { '' }
        $token = New-BridgeSessionToken $password

        if (-not $token) {
            $failure = Register-BridgeLoginFailure $ClientIp
            if ($failure.Notify) {
                Invoke-BridgeAttackAlert -Ip $ClientIp -FailureCount $failure.Count -PlayAudio $failure.PlayAudio
            }
            if ($failure.LockSeconds -gt 0) {
                $errText = if ($failure.Count -ge $LoginAudioThreshold) {
                    "已连续失败 $($failure.Count) 次，登录锁定 $($failure.LockSeconds) 秒；本机已显示安全通知并播放 AI 语音警告。"
                } elseif ($failure.Count -ge $LoginNotifyThreshold) {
                    "已连续失败 $($failure.Count) 次，登录锁定 $($failure.LockSeconds) 秒；本机已显示安全通知。"
                } elseif ($failure.Count -le $LoginEarlyLockMaxCount) {
                    "密码错误，登录已锁定 $($failure.LockSeconds) 秒。"
                } else {
                    "密码连续错误 5 次，登录已锁定 $($failure.LockSeconds) 秒。"
                }
                $failResponse = @{ ok = $false; locked = $true; retryAfter = $failure.LockSeconds; failures = $failure.Count; error = $errText }
                $announcement = Get-BridgeLoginAnnouncement $failure.Count
                if ($announcement) { $failResponse.announcement = $announcement }
                $failJson = $failResponse | ConvertTo-Json -Depth 6 -Compress
                Send-HttpResponse $Stream 429 'application/json; charset=utf-8' ([Text.Encoding]::UTF8.GetBytes($failJson)) $cors
            } else {
                $remaining = [Math]::Max(0, 5 - $failure.Count)
                $errText = "密码错误，或登录会话已失效。还可尝试 $remaining 次，达到 5 次将锁定 1 分钟。"
                $failJson = @{ ok = $false; failures = $failure.Count; remainingAttempts = $remaining; error = $errText } | ConvertTo-Json -Compress
                Send-HttpResponse $Stream 401 'application/json; charset=utf-8' ([Text.Encoding]::UTF8.GetBytes($failJson)) $cors
            }
            return
        }

        Clear-BridgeLoginFailures $ClientIp
        $cors['Set-Cookie'] = Get-BridgeSessionCookie $token ($script:SessionHours * 3600)
        $json = (@{ ok = $true; data = @{ token = $token; expiresIn = ($script:SessionHours * 3600) } } | ConvertTo-Json -Depth 5 -Compress)
        Send-HttpResponse $Stream 200 'application/json; charset=utf-8' ([Text.Encoding]::UTF8.GetBytes($json)) $cors
    } catch {
        $bytes = [Text.Encoding]::UTF8.GetBytes(('{"ok":false,"error":' + ($_.Exception.Message | ConvertTo-Json) + '}'))
        Send-HttpResponse $Stream 500 'application/json; charset=utf-8' $bytes $cors
    }
}

if ($SetPassword) {
    try {
        $passwordForSet = $Password
        if (-not [string]::IsNullOrWhiteSpace($PasswordFile)) {
            $passwordForSet = [IO.File]::ReadAllText($PasswordFile, [Text.Encoding]::UTF8).Trim()
        }
        if ([string]::IsNullOrEmpty($passwordForSet)) { $passwordForSet = Read-VBoxDeckPasswordFromConsole }
        $authPath = Get-VBoxDeckAuthConfigPath
        Set-VBoxDeckPassword -Path $authPath -Password $passwordForSet | Out-Null
        Write-Host "VBoxDeck 访问密码已设置：$authPath" -ForegroundColor Green
        exit 0
    } catch {
        Write-Host "设置密码失败：$($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
}

$script:AuthConfig = Initialize-VBoxDeckAuth -Path (Get-VBoxDeckAuthConfigPath) -CliPassword $Password -PasswordFile $PasswordFile


function Get-BridgeCorsHeaders([string]$Origin) {
    $cors = @{}
    if ($Origin -and (Test-BridgeOriginAllowed $Origin $true)) {
        $cors['Access-Control-Allow-Origin'] = $Origin
        $cors['Access-Control-Allow-Headers'] = 'Content-Type, X-VBox-Token, X-Upload-Relative-Path, X-Upload-Target-Dir'
        $cors['Access-Control-Allow-Credentials'] = 'true'
        $cors['Access-Control-Allow-Methods'] = 'POST, OPTIONS'
        $cors['Access-Control-Allow-Private-Network'] = 'true'
        $cors['Vary'] = 'Origin'
    }
    return $cors
}

function Get-HttpQueryParams([string]$PathAndQuery) {
    $result = @{}
    $parts = [string]$PathAndQuery -split '\?', 2
    if ($parts.Count -ne 2) { return $result }
    foreach ($pair in ($parts[1] -split '&')) {
        if (-not $pair) { continue }
        $kv = $pair -split '=', 2
        $key = [Uri]::UnescapeDataString($kv[0])
        $val = ''
        if ($kv.Count -eq 2) { $val = [Uri]::UnescapeDataString($kv[1]) }
        $result[$key] = $val
    }
    return $result
}

function Get-DefaultUploadDir {
    $root = if (Test-Path -LiteralPath 'D:\') { 'D:\VBoxDeck-Uploads' } else { Join-Path $env:USERPROFILE 'VBoxDeck-Uploads' }
    if (-not (Test-Path -LiteralPath $root)) { New-Item -ItemType Directory -Path $root -Force | Out-Null }
    return $root
}

function Resolve-UploadDestination([string]$RootDir, [string]$RelativeName) {
    if ([string]::IsNullOrWhiteSpace($RootDir)) { $RootDir = Get-DefaultUploadDir }
    $rootFull = [IO.Path]::GetFullPath($RootDir)
    if (-not (Test-Path -LiteralPath $rootFull)) { New-Item -ItemType Directory -Path $rootFull -Force | Out-Null }

    $rawParts = ([string]$RelativeName -replace '\\', '/') -split '/'
    $safeParts = New-Object System.Collections.Generic.List[string]
    foreach ($raw in $rawParts) {
        $part = [string]$raw
        if ([string]::IsNullOrWhiteSpace($part) -or $part -eq '.' -or $part -eq '..') { continue }
        $part = $part -replace '[<>:"/\\|?*\x00-\x1F]', '_'
        $part = $part.Trim().TrimEnd('.')
        if ($part) { [void]$safeParts.Add($part) }
    }
    if ($safeParts.Count -eq 0) { [void]$safeParts.Add('upload.bin') }

    $dirSep = [IO.Path]::DirectorySeparatorChar
    $relative = ($safeParts -join $dirSep)
    $target = [IO.Path]::GetFullPath((Join-Path $rootFull $relative))
    $rootPrefix = $rootFull.TrimEnd([char[]]@('\', '/')) + $dirSep
    if (-not $target.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)) { throw '上传相对路径越界' }

    $parent = Split-Path -Path $target -Parent
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }

    if (Test-Path -LiteralPath $target) {
        $dir = Split-Path -Path $target -Parent
        $leaf = Split-Path -Path $target -Leaf
        $base = [IO.Path]::GetFileNameWithoutExtension($leaf)
        $ext = [IO.Path]::GetExtension($leaf)
        $i = 1
        do {
            $candidate = Join-Path $dir ("{0} ({1}){2}" -f $base, $i, $ext)
            $i++
        } while (Test-Path -LiteralPath $candidate)
        $target = $candidate
    }

    return [pscustomobject]@{ FullPath = $target; RelativePath = $target.Substring($rootPrefix.Length) }
}

function Send-UploadJson($Stream, [int]$StatusCode, $Object, [hashtable]$Cors) {
    $json = $Object | ConvertTo-Json -Depth 8 -Compress
    $bytes = [Text.Encoding]::UTF8.GetBytes($json)
    Send-HttpResponse $Stream $StatusCode 'application/json; charset=utf-8' $bytes $Cors
}

function Handle-UploadHttpRequest($Stream, $Req, [string]$Origin) {
    $cors = Get-BridgeCorsHeaders $Origin
    try {
        if ($Req.method -eq 'OPTIONS') {
            Send-HttpResponse $Stream 204 'application/json; charset=utf-8' ([byte[]]@()) $cors
            return
        }
        if ($Req.method -ne 'POST') {
            Send-UploadJson $Stream 405 ([pscustomobject]@{ ok = $false; error = '仅支持 POST 上传' }) $cors
            return
        }
        if (-not (Test-BridgeRequestAuthorized $Req)) {
            Send-UploadJson $Stream 401 ([pscustomobject]@{ ok = $false; error = '未登录或登录会话已过期，请重新输入访问密码。'; unauthorized = $true }) $cors
            return
        }

        $query = Get-HttpQueryParams $Req.path
        $name = [string]$query['name']
        $relPath = [string]$query['relPath']
        $targetDir = [string]$query['dir']
        if ([string]::IsNullOrWhiteSpace($relPath)) { $relPath = $name }
        if ([string]::IsNullOrWhiteSpace($relPath)) { $relPath = 'upload.bin' }

        [int64]$length = [int64]$Req.contentLength
        if ($length -le 0) { throw '上传文件为空或缺少 Content-Length' }

        $resolved = Resolve-UploadDestination $targetDir $relPath
        $fileStream = $null
        try {
            $fileStream = [IO.File]::Create($resolved.FullPath)
            $buffer = New-Object byte[] 1048576
            [int64]$remaining = $length
            while ($remaining -gt 0) {
                $toRead = [int][Math]::Min($buffer.Length, $remaining)
                $read = $Stream.Read($buffer, 0, $toRead)
                if ($read -le 0) { throw '客户端中断，文件未完整上传' }
                $fileStream.Write($buffer, 0, $read)
                $remaining -= $read
            }
            $fileStream.Flush($true)
        } finally {
            if ($fileStream) { $fileStream.Dispose() }
        }

        $fi = Get-Item -LiteralPath $resolved.FullPath
        Send-UploadJson $Stream 200 ([pscustomobject]@{
            ok = $true
            data = [pscustomobject]@{
                path = $resolved.FullPath
                relativePath = $resolved.RelativePath
                size = [int64]$fi.Length
                modified = $fi.LastWriteTime.ToString('o')
            }
        }) $cors
    } catch {
        try {
            if ($resolved -and (Test-Path -LiteralPath $resolved.FullPath)) { Remove-Item -LiteralPath $resolved.FullPath -Force -ErrorAction SilentlyContinue }
        } catch {}
        Send-UploadJson $Stream 500 ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) $cors
    }
}

function Convert-VBoxMetricValue([double]$Value, [string]$Tail, [ValidateSet('percent','memoryMB','diskRateMBps','netRateMbps')][string]$Kind) {
    $t = ([string]$Tail).ToLowerInvariant()
    switch ($Kind) {
        'percent' { return [math]::Round($Value, 1) }
        'memoryMB' {
            if ($t -match 'gb') { return [math]::Round($Value * 1024, 1) }
            if ($t -match 'mb') { return [math]::Round($Value, 1) }
            if ($t -match 'kb') { return [math]::Round($Value / 1024, 1) }
            if ($t -match 'byte|(^|[^a-z])b([^a-z]|$)') { return [math]::Round($Value / 1048576, 1) }
            return [math]::Round($Value / 1024, 1)
        }
        'diskRateMBps' {
            $mbps = if ($t -match 'gb/s') { $Value * 1024 }
                    elseif ($t -match 'mb/s') { $Value }
                    elseif ($t -match 'kb/s') { $Value / 1024 }
                    elseif ($t -match 'b/s') { $Value / 1048576 }
                    else { $Value / 1024 }
            return [math]::Round($mbps, 2)
        }
        'netRateMbps' {
            $mbps = if ($t -match 'gb/s') { $Value * 1024 }
                    elseif ($t -match 'mb/s') { $Value }
                    elseif ($t -match 'kb/s') { $Value / 1024 }
                    elseif ($t -match 'b/s') { $Value / 1048576 }
                    else { $Value / 1024 }
            return [math]::Round($mbps * 8, 2)
        }
    }
}

function Find-VBoxMetricValue([string]$Output, [string[]]$ExactNames, [string[]]$Patterns, [ValidateSet('percent','memoryMB','diskRateMBps','netRateMbps')][string]$Kind) {
    if (-not $Output) { return $null }
    foreach ($line in ($Output -split "`r?`n")) {
        $match = $null
        if ($ExactNames) {
            foreach ($name in $ExactNames) {
                $m = [regex]::Match($line, [regex]::Escape($name), 'IgnoreCase')
                if ($m.Success) { $match = $m; break }
            }
        }
        if (-not $match -and $Patterns) {
            foreach ($pat in $Patterns) {
                $m = [regex]::Match($line, $pat, 'IgnoreCase')
                if ($m.Success) { $match = $m; break }
            }
        }
        if (-not $match) { continue }
        $tail = $line.Substring($match.Index + $match.Length)
        $nums = [regex]::Matches($tail, '[-+]?\d+(?:\.\d+)?')
        if ($nums.Count -eq 0) { continue }
        $numText = $nums[$nums.Count - 1].Value
        $value = 0.0
        if ([double]::TryParse($numText, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$value)) {
            return Convert-VBoxMetricValue $value $tail $Kind
        }
    }
    return $null
}

function Get-HostRuntimeMetrics {
    $cpu = $null; $memPct = $null; $memUsedMB = $null; $memTotalMB = $null
    $diskPct = $null; $diskRead = $null; $diskWrite = $null; $netRx = $null; $netTx = $null
    $disks = @(); $cpuModel = ''; $manufacturer = ''; $model = ''; $osCaption = ''; $uptimeSeconds = $null

    try {
        $cpuPerf = @(Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'" -ErrorAction SilentlyContinue | Select-Object -First 1)[0]
        if ($cpuPerf -and $null -ne $cpuPerf.PercentProcessorTime) { $cpu = [math]::Round([double]$cpuPerf.PercentProcessorTime, 1) }
    } catch {}
    if ($null -eq $cpu) {
        try {
            $procs = @(Get-CimInstance Win32_Processor -ErrorAction Stop)
            $avg = ($procs | Measure-Object -Property LoadPercentage -Average).Average
            if ($null -ne $avg) { $cpu = [math]::Round([double]$avg, 1) }
        } catch {}
    }
    if ($null -ne $cpu) { $cpu = [Math]::Max(0, [Math]::Min(100, $cpu)) }

    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $memTotalMB = [math]::Round([double]$os.TotalVisibleMemorySize / 1024, 1)
        $freeMB = [math]::Round([double]$os.FreePhysicalMemory / 1024, 1)
        $memUsedMB = [math]::Max(0, $memTotalMB - $freeMB)
        if ($memTotalMB -gt 0) { $memPct = [math]::Round($memUsedMB / $memTotalMB * 100, 1) }
        $osCaption = [string]$os.Caption
        $uptimeSeconds = [math]::Max(0, [int]((Get-Date) - $os.LastBootUpTime).TotalSeconds)
    } catch {}

    try {
        $diskPerf = @(Get-CimInstance Win32_PerfFormattedData_PerfDisk_PhysicalDisk -Filter "Name='_Total'" -ErrorAction SilentlyContinue | Select-Object -First 1)[0]
        if ($diskPerf) {
            $diskPct = [math]::Round([double]$diskPerf.PercentDiskTime, 1)
            $diskRead = [math]::Round([double]$diskPerf.DiskReadBytesPerSec / 1048576, 2)
            $diskWrite = [math]::Round([double]$diskPerf.DiskWriteBytesPerSec / 1048576, 2)
        }
    } catch {}

    try {
        $netRows = @(Get-CimInstance Win32_PerfFormattedData_Tcpip_NetworkInterface -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch 'Loopback' })
        $rx = ($netRows | Measure-Object -Property BytesReceivedPerSec -Sum).Sum
        $tx = ($netRows | Measure-Object -Property BytesSentPerSec -Sum).Sum
        $netRx = [math]::Round(([double]($rx + 0)) * 8 / 1000000, 2)
        $netTx = [math]::Round(([double]($tx + 0)) * 8 / 1000000, 2)
    } catch {}

    try {
        $disks = @(Get-CimInstance Win32_LogicalDisk -Filter "DriveType=3" -ErrorAction SilentlyContinue | ForEach-Object {
            $totalGB = [math]::Round([double]$_.Size / 1GB, 1)
            $freeGB = [math]::Round([double]$_.FreeSpace / 1GB, 1)
            [pscustomobject]@{
                drive = [string]$_.DeviceID
                totalGB = $totalGB
                freeGB = $freeGB
                usedPct = if ($totalGB -gt 0) { [math]::Round(($totalGB - $freeGB) / $totalGB * 100, 1) } else { $null }
            }
        })
    } catch {}

    try {
        $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
        $cpuInfo = @(Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue)
        if ($cs) { $manufacturer = [string]$cs.Manufacturer; $model = [string]$cs.Model }
        if ($cpuInfo.Count) { $cpuModel = ([string]$cpuInfo[0].Name).Trim() }
    } catch {}

    return [pscustomobject]@{
        sampledAt = (Get-Date).ToString('o')
        cpu = $cpu; memoryPercent = $memPct; memoryUsedMB = $memUsedMB; memoryTotalMB = $memTotalMB
        diskPercent = $diskPct; diskReadMBps = $diskRead; diskWriteMBps = $diskWrite
        netRxMbps = $netRx; netTxMbps = $netTx
        disks = $disks; cpuModel = $cpuModel; manufacturer = $manufacturer; model = $model
        osCaption = $osCaption; uptimeSeconds = $uptimeSeconds
    }
}

function Get-VmRuntimeMetrics($Vms) {
    $list = @($Vms)
    $running = @($list | Where-Object { [string]$_.state -eq 'running' })
    if ($running.Count -gt 0) {
        try { $null = Invoke-VBoxRaw -ArgList @('metrics','setup','--period','2','--samples','3') -TimeoutMs 15000 } catch {}
    }

    $result = New-Object System.Collections.Generic.List[object]
    foreach ($vm in $list) {
        $uuid = [string]$vm.uuid
        if (-not $uuid) { $uuid = [string]$vm.id }
        $cpu = $null; $memMB = $null; $diskR = $null; $diskW = $null; $netIn = $null; $netOut = $null; $available = $false

        if ([string]$vm.state -eq 'running' -and $uuid) {
            try {
                $r = Invoke-VBoxRaw -ArgList @('metrics','query',$uuid) -TimeoutMs 10000
                $out = [string]$r.stdout
                if ($out) {
                    $idle = Find-VBoxMetricValue $out @('CPU/Load/Idle') @() 'percent'
                    if ($null -ne $idle) { $cpu = [math]::Max(0, [math]::Min(100, 100 - $idle)) }
                    else {
                        $user = Find-VBoxMetricValue $out @('CPU/Load/User') @() 'percent'
                        $kernel = Find-VBoxMetricValue $out @('CPU/Load/Kernel') @() 'percent'
                        if ($null -ne $user -or $null -ne $kernel) { $cpu = [math]::Min(100, ($user + 0) + ($kernel + 0)) }
                    }
                    $memMB = Find-VBoxMetricValue $out @('RAM/Usage/Used','RAM/Usage') @() 'memoryMB'
                    $diskR = Find-VBoxMetricValue $out @() @('disk/.*read.*rate','disk/.*read') 'diskRateMBps'
                    $diskW = Find-VBoxMetricValue $out @() @('disk/.*write.*rate','disk/.*write') 'diskRateMBps'
                    $netIn = Find-VBoxMetricValue $out @() @('(net|network)/.*(rx|receive|in).*rate','(net|network)/.*(rx|receive|in)') 'netRateMbps'
                    $netOut = Find-VBoxMetricValue $out @() @('(net|network)/.*(tx|transmit|out).*rate','(net|network)/.*(tx|transmit|out)') 'netRateMbps'
                    $available = ($null -ne $cpu -or $null -ne $memMB -or $null -ne $netIn -or $null -ne $diskR)
                }
            } catch {}
        }

        $configuredRam = 0
        [void][int]::TryParse([string]$vm.ram, [ref]$configuredRam)
        $memPct = $null
        if ($null -ne $memMB -and $configuredRam -gt 0) { $memPct = [math]::Round($memMB / $configuredRam * 100, 1) }

        $result.Add([pscustomobject]@{
            id = [string]$vm.id; uuid = $uuid; name = [string]$vm.name; state = [string]$vm.state
            cpuUse = $cpu; memoryUsedMB = $memMB; memoryPercent = $memPct
            diskReadMBps = $diskR; diskWriteMBps = $diskW; netInMbps = $netIn; netOutMbps = $netOut
            available = $available
        }) | Out-Null
    }
    return @($result)
}

function Get-UploadedFileList([string]$Dir) {
    if ([string]::IsNullOrWhiteSpace($Dir)) { $Dir = Get-DefaultUploadDir }
    $full = [IO.Path]::GetFullPath($Dir)
    if (-not (Test-Path -LiteralPath $full)) { New-Item -ItemType Directory -Path $full -Force | Out-Null }
    $dirSep = [IO.Path]::DirectorySeparatorChar
    $prefix = $full.TrimEnd([char[]]@('\', '/')) + $dirSep
    @(Get-ChildItem -LiteralPath $full -File -Recurse -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 500 | ForEach-Object {
        [pscustomobject]@{
            name = $_.Name
            relativePath = $_.FullName.Substring($prefix.Length)
            size = [int64]$_.Length
            modified = $_.LastWriteTime.ToString('o')
        }
    })
}


function Invoke-RpcAction([string]$Action, $P) {

    switch ($Action) {

        'status' {

            $st = Get-VBoxStatus

            $vms = @()

            if ($st.vboxmanagePath) { try { $vms = @(Get-VmInventory) } catch { $vms = @() } }

            $vmsArr = @($vms)

            $ep = [pscustomobject]@{ ok = $false; label = '未知' }

            try { $ep = Get-ExtensionPackInfo } catch {}

            $hi = $null

            try {

                $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop

                $cpu = @(Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1)[0]

                $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue

                $hi = [pscustomobject]@{

                    osCaption = $(if ($os) { [string]$os.Caption + ' ' + [string]$os.Version } else { [Environment]::OSVersion.VersionString })

                    totalMemGB = [math]::Round([double]$cs.TotalPhysicalMemory / 1GB, 1)

                    logicalCpu = [int]$cs.NumberOfLogicalProcessors

                    cpuModel = $(if ($cpu) { ([string]$cpu.Name).Trim() } else { '' })

                    manufacturer = [string]$cs.Manufacturer; model = [string]$cs.Model

                }

            } catch {}

            $defMf = ''; $defHd = ''

            try {

                $spOut = (Invoke-VBoxRaw -ArgList @('list','systemproperties') -TimeoutMs 10000).stdout

                $m1 = [regex]::Match($spOut, '(?m)^Default machine folder:\s*(.+)$'); if ($m1.Success) { $defMf = $m1.Groups[1].Value.Trim() }

                $m2 = [regex]::Match($spOut, '(?m)^Default machine folder:\s*(.+)$')

                $m3 = [regex]::Match($spOut, '(?m)^Default machine folder:')

                $mh = [regex]::Match($spOut, '(?m)^Default hard disk folder:\s*(.+)$'); if ($mh.Success) { $defHd = $mh.Groups[1].Value.Trim() }

                if (-not $defHd) { $defHd = $defMf }

            } catch {}

            return [pscustomobject]@{

                virtualboxRunning = $st.virtualboxRunning; vboxSvcRunning = $st.vboxSvcRunning

                vboxmanagePath = $st.vboxmanagePath; version = $st.version; computerName = $st.computerName; vms = $vmsArr

                hostIps = [string[]]@(Get-LocalHostIps); extensionPack = $ep.label; extensionPackOk = [bool]$ep.ok

                hostInfo = $hi; defaultMachineFolder = $defMf; defaultHardDiskFolder = $defHd; uploadDir = (Get-DefaultUploadDir)

            }

        }

        'start-virtualbox' {

            $dir = Get-VBoxInstallDir

            if (-not $dir) { throw '未找到 VirtualBox 安装目录，请先安装 Oracle VM VirtualBox。' }

            $guiPath = Join-Path $dir 'VirtualBox.exe'

            if (-not (Test-Path $guiPath)) { throw "未找到 $guiPath" }

            Start-Process -FilePath $guiPath

            $elapsed = 0

            while ($elapsed -lt 20) {

                Start-Sleep -Milliseconds 500

                $elapsed++

                if (@(Get-Process -Name 'VirtualBox' -ErrorAction SilentlyContinue).Count -gt 0) { break }

            }

            Start-Sleep -Seconds 2

            $st = Get-VBoxStatus

            return [pscustomobject]@{ virtualboxRunning = $st.virtualboxRunning; vboxSvcRunning = $st.vboxSvcRunning }

        }

        'list-vms' {

            $st = Get-VBoxStatus

            return @(Get-VmInventory)

        }

        'vm-action' {

            Assert-VirtualBoxStarted

            $uuid = [string](Get-PropVal $P 'uuid' '')

            $cmd = [string](Get-PropVal $P 'cmd' '')

            if (-not $uuid) { throw '缺少虚拟机 UUID' }

            $arg = $null

            switch ($cmd) {

                'start'    { $arg = @('startvm', $uuid, '--type', 'headless') }

                'headless' { $arg = @('startvm', $uuid, '--type', 'headless') }

                'pause'    { $arg = @('controlvm', $uuid, 'pause') }

                'resume'   { $arg = @('controlvm', $uuid, 'resume') }

                'acpi'     { $arg = @('controlvm', $uuid, 'acpipowerbutton') }

                'reboot'   { $arg = @('controlvm', $uuid, 'reset') }

                'reset'    { $arg = @('controlvm', $uuid, 'reset') }

                'poweroff' { $arg = @('controlvm', $uuid, 'poweroff') }

                'save'     { $arg = @('controlvm', $uuid, 'savestate') }

                'discard'  { $arg = @('discardstate', $uuid) }

                default { throw "不支持的生命周期指令：$cmd" }

            }

            $r = Invoke-VBoxChecked -ArgList $arg -TimeoutMs 90000

            return [pscustomobject]@{ output = $r.stdout }

        }

        'create-vm' {

            Assert-VirtualBoxStarted

            $name = [string](Get-PropVal $P 'name' '')

            $ostype = [string](Get-PropVal $P 'ostype' 'Windows11_64')

            $folder = [string](Get-PropVal $P 'folder' '')

            $cpu = [int](Get-PropVal $P 'cpu' 2)

            $ram = [int](Get-PropVal $P 'ram' 4096)

            $diskMb = [int](Get-PropVal $P 'disk' 81920)

            $format = [string](Get-PropVal $P 'format' 'VDI')

            $dynamic = [bool](Get-PropVal $P 'dynamic' $true)

            $efi = [bool](Get-PropVal $P 'efi' $false)

            $iso = [string](Get-PropVal $P 'iso' '')

            if (-not $name) { throw '虚拟机名称不能为空' }

            if (-not $folder) { $folder = Join-Path $env:USERPROFILE 'VirtualBox VMs' }

            if ($cpu -lt 1 -or $cpu -gt 64 -or $ram -lt 256 -or $ram -gt 262144) { throw 'CPU 或内存参数超出合理范围' }

            if ($diskMb -lt 8192 -or $diskMb -gt 16777216) { throw '磁盘容量超出允许范围' }

            if ($format -notin @('VDI','VMDK','VHD')) { throw '不支持的磁盘格式' }

            $cArgs = @('createvm', '--name', $name, '--ostype', $ostype, '--register', '--basefolder', $folder)

            Invoke-VBoxChecked -ArgList $cArgs | Out-Null

            $diskPath = Join-Path (Join-Path $folder $name) ("disk1." + $format.ToLower())

            $null = New-Item -ItemType Directory -Path (Split-Path $diskPath -Parent) -Force

            Invoke-VBoxChecked -ArgList @('modifyvm', $name, '--memory', [string]$ram, '--cpus', [string]$cpu, '--vram', '128', '--firmware', $(if ($efi) {'efi'} else {'bios'})) | Out-Null

            Invoke-VBoxChecked -ArgList @('createmedium', 'disk', '--filename', $diskPath, '--size', [string]$diskMb, '--format', $format, '--variant', $(if ($dynamic) {'Standard'} else {'Fixed'})) -TimeoutMs 600000 | Out-Null

            Invoke-VBoxChecked -ArgList @('storagectl', $name, '--name', 'SATA', '--add', 'sata', '--controller', 'IntelAhci', '--bootable', 'on') | Out-Null

            Invoke-VBoxChecked -ArgList @('storageattach', $name, '--storagectl', 'SATA', '--port', '0', '--device', '0', '--type', 'hdd', '--medium', $diskPath) | Out-Null

            if ($iso) {

                Invoke-VBoxChecked -ArgList @('storageattach', $name, '--storagectl', 'SATA', '--port', '1', '--device', '0', '--type', 'dvddrive', '--medium', $iso) | Out-Null

            }

            return [pscustomobject]@{ name = $name; disk = $diskPath }

        }

        'modify-vm' {

            Assert-VirtualBoxStarted

            $uuid = [string](Get-PropVal $P 'uuid' '')

            if (-not $uuid) { throw '缺少虚拟机 UUID' }

            $pairs = New-Object System.Collections.Generic.List[object]

            $allowed = @('name','group','memory','cpus','vram','cpusetcap','nestedhwvirt','firmware','tpmtype','secureboot','boot1','graphicscontroller','accel3d','audioenabled','clipboardmode','draganddrop','vrde','vrdeport','vrdeauthtype')

            foreach ($k in $allowed) {

                $val = Get-PropVal $P $k $null

                if ($null -ne $val -and [string]$val -ne '') { $pairs.Add([pscustomobject]@{ key = $k; value = [string]$val }) }

            }

            # natpf1 单独由 network-apply 处理，不再走拼接字符串

            return Invoke-VmModifyAndVerify $uuid $pairs.ToArray() $false

        }

        'vm-info' {

            Assert-VirtualBoxStarted

            $uuid = [string](Get-PropVal $P 'uuid' '')

            return Get-VmRealDetail $uuid

        }

        'display-info' {

            Assert-VirtualBoxStarted

            $uuid = [string](Get-PropVal $P 'uuid' '')

            $sum = Get-VmSummary $uuid

            if ($null -eq $sum) { throw "找不到虚拟机：$uuid" }

            $w = 0; $h = 0; $bpp = 0; $fromCom = $false

            if ($sum.state -eq 'running') {

                try {

                    $vbox = New-Object -ComObject VirtualBox.VirtualBox

                    $machine = $vbox.FindMachine($uuid)

                    $ses = New-Object -ComObject VirtualBox.Session

                    $machine.LockMachine($ses, 1) | Out-Null

                    try {

                        $console = $ses.Console

                        $console.Display.GetScreenResolution(0, [ref]$w, [ref]$h, [ref]$bpp) | Out-Null

                        if ($w -gt 0 -and $h -gt 0) { $fromCom = $true }

                    } finally {

                        try { $ses.UnlockMachine() | Out-Null } catch {}

                    }

                    foreach ($o in @($console,$ses,$machine,$vbox)) { if ($o) { try { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($o) } catch {} } }

                } catch {

                    Write-ProxyLog "display-info COM 读取分辨率失败（回退初始请求分辨率）：$($_.Exception.Message)"

                }

            }

            return [pscustomobject]@{ width = $w; height = $h; bpp = $bpp; detected = $fromCom; state = $sum.state }

        }

        'set-resolution' {

            # 真实修改运行中虚拟机的显示分辨率（需要客户机 Guest Additions 响应视频模式提示）。
            Assert-VirtualBoxStarted

            $uuid = [string](Get-PropVal $P 'uuid' '')
            if (-not $uuid) { throw '缺少虚拟机 UUID' }

            $w = [int](Get-PropVal $P 'width' 0)
            $h = [int](Get-PropVal $P 'height' 0)
            $bpp = [int](Get-PropVal $P 'bpp' 32)
            if ($bpp -notin @(16,24,32)) { $bpp = 32 }

            # 安全范围与偶数对齐（RDP/显卡模式通常要求偶数宽高）
            if ($w -lt 640) { $w = 640 }
            if ($h -lt 480) { $h = 480 }
            if ($w -gt 7680) { $w = 7680 }
            if ($h -gt 4320) { $h = 4320 }
            $w = $w - ($w % 2)
            $h = $h - ($h % 2)

            $sum = Get-VmSummary $uuid
            if ($null -eq $sum) { throw "找不到虚拟机：$uuid" }

            if ($sum.state -ne 'running') {
                return [pscustomobject]@{ ok = $false; applied = $false; code = 'not-running'; state = $sum.state; width = $w; height = $h; message = '虚拟机未运行，无法在线修改分辨率；请开机并安装/启动 Guest Additions 后再试。' }
            }

            $cliErr = ''
            $via = ''
            $lr = Invoke-VBoxRaw -ArgList @('controlvm', $uuid, 'setvideomodehint', [string]$w, [string]$h, [string]$bpp) -TimeoutMs 20000

            if ($lr.exitCode -eq 0) {
                $via = 'VBoxManage setvideomodehint'
            } else {
                $cliErr = ($lr.stderr + ' ' + $lr.stdout).Trim()
                Write-ProxyLog "setvideomodehint 失败，尝试 COM setVideoModeHint：$cliErr"

                # 兜底：直接走 VirtualBox COM IDisplay.setVideoModeHint（共享锁，不影响运行）
                try {
                    $vbox = New-Object -ComObject VirtualBox.VirtualBox
                    $machine = $vbox.FindMachine($uuid)
                    $ses = New-Object -ComObject VirtualBox.Session
                    $machine.LockMachine($ses, 1) | Out-Null
                    try {
                        $display = $ses.Console.Display
                        # display=0, enabled=true, changeOrigin=false, origin=0,0, notify=true
                        $display.SetVideoModeHint(0, $true, $false, 0, 0, [uint32]$w, [uint32]$h, [uint32]$bpp, $true) | Out-Null
                        $via = 'COM IDisplay.setVideoModeHint'
                    } finally {
                        try { $ses.UnlockMachine() | Out-Null } catch {}
                    }
                    foreach ($o in @($ses,$machine,$vbox)) { if ($o) { try { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($o) } catch {} } }
                } catch {
                    $comErr = $_.Exception.Message
                    Write-ProxyLog "COM setVideoModeHint 也失败：$comErr"
                    return [pscustomobject]@{ ok = $false; applied = $false; code = 'hint-failed'; width = $w; height = $h; cliError = $cliErr; comError = $comErr; message = 'VirtualBox 拒绝了分辨率提示；通常是未安装/未运行 Guest Additions，或客户机显示驱动不支持该模式。' }
                }
            }

            Write-ProxyLog "已向 $uuid 发送分辨率提示 ${w}x${h}@${bpp}（$via）；等待 Guest Additions 异步调整。"

            return [pscustomobject]@{
                ok = $true
                applied = $true
                via = $via
                requestedWidth = $w
                requestedHeight = $h
                bpp = $bpp
                async = $true
                message = '分辨率提示已发送；客户机是否真正切换取决于 Guest Additions，画面回传后网页会自动按新分辨率对齐。'
            }

        }

        'apply-offline' {

            Assert-VirtualBoxStarted

            $uuid = [string](Get-PropVal $P 'uuid' '')

            if (-not $uuid) { throw '缺少虚拟机 UUID' }

            $startAfter = [bool](Get-PropVal $P 'startAfter' $false)

            $cur = Get-VmSummary $uuid

            if ($null -eq $cur) { throw "找不到虚拟机：$uuid" }

            $steps = New-Object System.Collections.Generic.List[string]

            if ($cur.state -in @('running','paused')) {

                Invoke-VBoxRaw -ArgList @('controlvm', $uuid, 'acpipowerbutton') -TimeoutMs 15000 | Out-Null

                $steps.Add('已发送 ACPI 关机信号，等待客户机退出…')

                $waited = 0

                while ($waited -lt 75) {

                    Start-Sleep -Milliseconds 1500

                    $waited += 1.5

                    $now = Get-VmSummary $uuid

                    if ($now.state -in @('poweroff')) { break }

                }

                $now = Get-VmSummary $uuid

                if ($now.state -ne 'poweroff') {

                    $steps.Add('ACPI 关机超时，执行强制断电（poweroff）…')

                    Invoke-VBoxRaw -ArgList @('controlvm', $uuid, 'poweroff') -TimeoutMs 20000 | Out-Null

                    Start-Sleep -Seconds 3

                    $now = Get-VmSummary $uuid

                    if ($now.state -ne 'poweroff') { throw '虚拟机未能进入关机（poweroff）状态，未应用硬件修改，避免破坏运行中会话。' }

                }

            }

            # 等待 VM 进程锁释放

            Start-Sleep -Seconds 2

            $pairs = New-Object System.Collections.Generic.List[object]

            foreach ($it in @((Get-PropVal $P 'items' @()))) {

                $pairs.Add([pscustomobject]@{ key = [string]$it.key; value = [string]$it.value })

            }

            $out = Invoke-VmModifyAndVerify $uuid $pairs.ToArray() $true

            $out | Add-Member -NotePropertyName steps -NotePropertyValue $steps.ToArray() -Force

            $out | Add-Member -NotePropertyName startedAfter -NotePropertyValue $false -Force

            if ($startAfter) {

                try {

                    Invoke-VBoxChecked -ArgList @('startvm', $uuid, '--type', 'headless') -TimeoutMs 90000 | Out-Null

                    $out.startedAfter = $true

                    $out.detail = Get-VmRealDetail $uuid

                } catch {

                    $out | Add-Member -NotePropertyName startAfterError -NotePropertyValue $_.Exception.Message -Force

                }

            }

            return $out

        }

        'network-apply' {

            Assert-VirtualBoxStarted

            $uuid = [string](Get-PropVal $P 'uuid' '')

            $cur = Get-VmSummary $uuid

            if ($null -eq $cur) { throw "找不到虚拟机：$uuid" }

            $isLive = $cur.state -in @('running','paused')

            $items = New-Object System.Collections.Generic.List[object]

            $failMsg = New-Object System.Collections.Generic.List[string]



            $doCmd = {

                param([string[]]$LiveArgs, [string[]]$ModArgs, [string]$Label)

                $ok = $false; $lastErr = ''

                if ($isLive -and $null -ne $LiveArgs -and $LiveArgs.Count -gt 0) {

                    $r = Invoke-VBoxRaw -ArgList $LiveArgs -TimeoutMs 30000

                    if ($r.exitCode -eq 0) { $ok = $true } else { $lastErr = ($r.stderr + ' ' + $r.stdout).Trim() }

                }

                if (-not $ok -and $null -ne $ModArgs -and $ModArgs.Count -gt 0) {

                    $full = @('modifyvm', $uuid) + $ModArgs

                    $r2 = Invoke-VBoxRaw -ArgList $full -TimeoutMs 45000

                    if ($r2.exitCode -eq 0) { $ok = $true } else { $lastErr = ($r2.stderr + ' ' + $r2.stdout).Trim() }

                }

                if ($ok) { $items.Add([pscustomobject]@{ label=$Label; status='applied'; detail='已下发' }) }

                elseif (Test-IsLockErr $lastErr) { $items.Add([pscustomobject]@{ label=$Label; status='needs_offline'; detail='需关机后修改' }) }

                else { $items.Add([pscustomobject]@{ label=$Label; status='failed'; detail=(Format-VBoxErrMsg $lastErr) }) }

            }



            $netKw = [string](Get-PropVal $P 'netKw' '')

            if ($netKw) {

                $netMap = @{ nat='nat'; natnetwork='natnetwork'; bridged='bridged'; hostonly='hostonly'; intnet='intnet'; none='none' }

                if (-not $netMap.ContainsKey($netKw)) { throw "不支持的网络模式：$netKw" }

                $nicLive = @('controlvm',$uuid,'nic1',$netKw)

                if ($netKw -eq 'none') { $nicLive = @('controlvm',$uuid,'nic1','null') }

                & $doCmd $nicLive @('--nic1', $netKw) '网络连接方式'

            }

            $nicType = [string](Get-PropVal $P 'nicType' '')

            if ($nicType -and $nicType -ne $cur.nicType) {

                & $doCmd $null @('--nictype1',$nicType) '适配器型号'

            }

            $mac = [string](Get-PropVal $P 'mac' '')

            if ($mac -and $mac -ne '—' -and $mac -ne $cur.mac) {

                $cleanMac = $mac -replace '[^0-9A-Fa-f]',''

                if ($cleanMac.Length -ne 12) { throw "MAC 地址格式不正确：$mac" }

                & $doCmd $null @('--macaddress1',$cleanMac) 'MAC 地址'

            }

            $cableVal = Get-PropVal $P 'cable' $null

            if ($null -ne $cableVal) {

                $cs = if ([bool]$cableVal) { 'on' } else { 'off' }

                & $doCmd @('controlvm',$uuid,'setlinkstate1',$cs) @('--cableconnected1',$cs) '连接网络电缆'

            }



            # 端口转发：对比当前真实规则，按规则名增删（修复原来拼接整条字符串的 bug）

            $newPortsProp = Get-PropVal $P 'ports' $null

            if ($null -ne $newPortsProp) {

                $oldPorts = @($cur.ports)

                $newPorts = @($newPortsProp)

                foreach ($op in $oldPorts) {

                    $still = @($newPorts | Where-Object { $_.name -eq $op.name -and $_.protocol -eq $op.protocol -and $_.hostPort -eq $op.hostPort -and $_.guestPort -eq $op.guestPort })

                    if ($still.Count -eq 0) {

                        $nm = [string]$op.name

                        $dLive = @('controlvm',$uuid,'natpf1','delete',$nm)

                        $dMod = @('--natpf1',"delete=$nm")

                        & $doCmd $dLive $dMod ("删除端口转发 " + $nm)

                    }

                }

                foreach ($np in $newPorts) {

                    $exists = @($oldPorts | Where-Object { $_.name -eq $np.name -and $_.protocol -eq $np.protocol -and $_.hostPort -eq $np.hostPort -and $_.guestPort -eq $np.guestPort })

                    if ($exists.Count -eq 0) {

                        $proto = ([string]$np.protocol).ToLowerInvariant()

                        if ($proto -notin @('tcp','udp')) { $proto = 'tcp' }

                        $rule = (@([string]$np.name, $proto, [string]$np.hostIP, [string]$np.hostPort, [string]$np.guestIP, [string]$np.guestPort) -join ',')

                        & $doCmd @('controlvm',$uuid,'natpf1',$rule) @('--natpf1',$rule) ("添加端口转发 " + $np.name)

                    }

                }

            }

            Start-Sleep -Milliseconds 400

            $detail = Get-VmRealDetail $uuid

            return [pscustomobject]@{

                ok = (@($items.ToArray() | Where-Object { $_.status -ne 'applied' }).Count -eq 0)

                items = @($items.ToArray())

                detail = $detail

            }

        }

        'host-network' {

            $adapters = New-Object System.Collections.Generic.List[object]

            try {

                $nas = @(Get-NetAdapter -ErrorAction Stop | Where-Object { -not $_.Hidden -or $_.InterfaceDescription -match 'VirtualBox|Hyper-V' })

                foreach ($na in $nas) {

                    $bridgedUse = '未绑定桥接'

                    try {

                        $ba = (Invoke-VBoxRaw -ArgList @('list','bridgedifs') -TimeoutMs 15000).stdout

                    } catch {}

                    $adapters.Add([pscustomobject]@{ name=[string]$na.Name; desc=[string]$na.InterfaceDescription; type=[string]$na.PhysicalMediaType; speed=[string]$na.LinkSpeed; state=[string]$na.Status; mac=([string]$na.MacAddress -replace '-',':'); use=$bridgedUse })

                }

            } catch {}

            if ($adapters.Count -eq 0) {

                try {

                    foreach ($ni in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {

                        if ($ni.OperationalStatus -eq 'Up') {

                            $adapters.Add([pscustomobject]@{ name=$ni.Name; desc=$ni.Description; type=$ni.NetworkInterfaceType.ToString(); speed=(($ni.Speed/1000/1000).ToString()+' Gbps'); state='Up'; mac=([string]$ni.GetPhysicalAddress().ToString()); use='' })

                        }

                    }

                } catch {}

            }

            # 关联桥接使用情况

            try {

                $bOut = (Invoke-VBoxRaw -ArgList @('list','bridgedifs') -TimeoutMs 15000).stdout

                $bNames = @()

                foreach ($m in [regex]::Matches($bOut, '(?m)^Name:\s*(.+)$')) { $bNames += $m.Groups[1].Value.Trim() }

                foreach ($ad in $adapters) {

                    foreach ($bn in $bNames) { if ($ad.name -eq $bn -or $ad.desc -eq $bn -or $bn.Contains($ad.name)) { $ad.use = '可供桥接绑定（VBoxManage bridgedifs）' } }

                }

            } catch {}



            $hoList = New-Object System.Collections.Generic.List[object]

            try {

                $hoOut = (Invoke-VBoxRaw -ArgList @('list','hostonlyifs') -TimeoutMs 15000).stdout

                foreach ($blk in ($hoOut -split "`r?`n`r?`n")) {

                    $nm = ([regex]::Match($blk,'(?m)^Name:\s*(.+)$')).Groups[1].Value.Trim()

                    $ip = ([regex]::Match($blk,'(?m)^IPAddress:\s*(.+)$')).Groups[1].Value.Trim()

                    $mask = ([regex]::Match($blk,'(?m)^IPNetworkMask:\s*(.+)$')).Groups[1].Value.Trim()

                    if ($nm -and $ip) { $hoList.Add([pscustomobject]@{ name=$nm; ip=$ip; mask=$mask; dhcp=$false; dhcpRange='' }) }

                }

            } catch {}

            try {

                $dhOut = (Invoke-VBoxRaw -ArgList @('list','dhcpservers') -TimeoutMs 15000).stdout

                foreach ($blk in ($dhOut -split "`r?`n`r?`n")) {

                    if ($blk -match 'Enabled:\s*Yes') {

                        $hip = ([regex]::Match($blk,'(?m)^IP address:\s*(.+)$')).Groups[1].Value.Trim()

                        $lo = ([regex]::Match($blk,'(?m)^Lower IP:\s*(.+)$')).Groups[1].Value.Trim()

                        $hi = ([regex]::Match($blk,'(?m)^Upper IP:\s*(.+)$')).Groups[1].Value.Trim()

                        foreach ($h in $hoList) {

                            # HostOnly DHCP 服务器 IP 通常与网卡 IP 相同

                            if ($h.ip -eq $hip -or ($h.ip -split '\.')[2] -eq ($hip -split '\.')[2]) { $h.dhcp = $true; $h.dhcpRange = ($lo + ' - ' + $hi) }

                        }

                    }

                }

            } catch {}



            $natList = New-Object System.Collections.Generic.List[object]

            try {

                $natOut = (Invoke-VBoxRaw -ArgList @('list','natnets') -TimeoutMs 15000).stdout

                foreach ($blk in ($natOut -split "`r?`n(?=Name:)")) {

                    $nm = ([regex]::Match($blk,'(?m)^Name:\s*(.+)$')).Groups[1].Value.Trim()

                    if (-not $nm) { continue }

                    $cidr = ([regex]::Match($blk,'(?m)^Network:\s*(.+)$')).Groups[1].Value.Trim()

                    $dhcp = ($blk -match 'DHCP:\s*Yes')

                    $en = (-not ($blk -match 'Status:\s*Disabled'))

                    $fwd = New-Object System.Collections.Generic.List[string]

                    foreach ($m in [regex]::Matches($blk,'(?m)^\s+(?:TCP|UDP):\s+(.+)$')) { $fwd.Add($m.Groups[1].Value.Trim()) }

                    $natList.Add([pscustomobject]@{ id=$nm; name=$nm; cidr=$cidr; gateway=''; dhcp=$dhcp; enabled=$en; mtu=1500; forwards=@($fwd.ToArray()) })

                }

            } catch {}

            return [pscustomobject]@{ adapters=@($adapters.ToArray()); hostOnly=@($hoList.ToArray()); natNetworks=@($natList.ToArray()) }

        }

        'host-storage' {

            $media = New-Object System.Collections.Generic.List[object]

            foreach ($kind in @('hdds','dvds')) {

                try {

                    $out = (Invoke-VBoxRaw -ArgList @('list',$kind) -TimeoutMs 20000).stdout

                    foreach ($blk in ($out -split "`r?`n`r?`n")) {

                        $loc = ([regex]::Match($blk,'(?m)^Location:\s*(.+)$')).Groups[1].Value.Trim().Trim('"')

                        if (-not $loc) { continue }

                        $capBytes = 0

                        $cm = [regex]::Match($blk,'(?m)^Capacity:\s*(\d+)')

                        if ($cm.Success) { $capBytes = [double]$cm.Groups[1].Value }

                        $fmt = ([regex]::Match($blk,'(?m)^Format:\s*(.+)$')).Groups[1].Value.Trim()

                        $use = ([regex]::Match($blk,'(?m)^In use by VMs:\s*(.+)$')).Groups[1].Value.Trim()

                        $gb = if ($capBytes -gt 0) { [math]::Round($capBytes/1GB,1) } else { 0 }

                        $media.Add([pscustomobject]@{ id=$loc; name=(Split-Path $loc -Leaf); path=$loc; type=$(if($kind -eq 'dvds'){'ISO'}else{$fmt.ToUpperInvariant()}); format=$fmt; size=$gb; used=$gb; dynamic=($blk -match 'Dynamically allocated'); attached=$(if($use -and $use -ne 'none'){$use}else{'未挂载'}); info='' })

                    }

                } catch {}

            }

            return @($media.ToArray())

        }

        'delete-vm' {

            Assert-VirtualBoxStarted

            $uuid = [string](Get-PropVal $P 'uuid' '')

            Invoke-VBoxChecked -ArgList @('unregistervm', $uuid, '--delete') -TimeoutMs 180000 | Out-Null

            return [pscustomobject]@{ deleted = $uuid }

        }

        'clone-vm' {

            Assert-VirtualBoxStarted

            $uuid = [string](Get-PropVal $P 'uuid' '')

            $name = [string](Get-PropVal $P 'name' 'Cloned VM')

            Invoke-VBoxChecked -ArgList @('clonevm', $uuid, '--name', $name, '--register', '--mode', 'machine') -TimeoutMs 600000 | Out-Null

            return [pscustomobject]@{ name = $name }

        }

        'snapshot' {

            Assert-VirtualBoxStarted

            $uuid = [string](Get-PropVal $P 'uuid' '')

            $op = [string](Get-PropVal $P 'op' 'take')

            $name = [string](Get-PropVal $P 'name' '')

            $map = @{ take = 'take'; restore = 'restore'; delete = 'delete'; list = 'list' }

            if (-not $map.ContainsKey($op)) { throw "未知快照操作：$op" }

            $args = @('snapshot', $uuid, $map[$op])

            if ($op -ne 'list' -and $name) { $args += $name }

            $r = Invoke-VBoxChecked -ArgList $args -TimeoutMs 600000

            return [pscustomobject]@{ output = $r.stdout }

        }

        'export-vm' {

            Assert-VirtualBoxStarted

            $uuid = [string](Get-PropVal $P 'uuid' ''); $out = [string](Get-PropVal $P 'path' '')

            Invoke-VBoxChecked -ArgList @('export', $uuid, '--output', $out) -TimeoutMs 1800000 | Out-Null

            return [pscustomobject]@{ output = $out }

        }

        'import-vm' {

            Assert-VirtualBoxStarted

            $path = [string](Get-PropVal $P 'path' ''); $opt = [string](Get-PropVal $P 'options' '')

            $args = @('import', $path)

            if ($opt) { $args += @('--options', $opt) }

            Invoke-VBoxChecked -ArgList $args -TimeoutMs 1800000 | Out-Null

            return [pscustomobject]@{ imported = $path }

        }

        'storage-action' {

            Assert-VirtualBoxStarted

            $op = [string](Get-PropVal $P 'op' 'create')

            if ($op -eq 'create') {

                $path = [string](Get-PropVal $P 'path' ''); $mb = [string](Get-PropVal $P 'mb' '102400')

                $fmt = [string](Get-PropVal $P 'format' 'VDI'); $dyn = [bool](Get-PropVal $P 'dynamic' $true)

                Invoke-VBoxChecked -ArgList @('createmedium', 'disk', '--filename', $path, '--size', $mb, '--format', $fmt, '--variant', $(if ($dyn) {'Standard'} else {'Fixed'})) -TimeoutMs 600000 | Out-Null

            } elseif ($op -eq 'resize') {

                Invoke-VBoxChecked -ArgList @('modifymedium', 'disk', [string](Get-PropVal $P 'path' ''), '--resize', [string](Get-PropVal $P 'mb' '102400')) -TimeoutMs 600000 | Out-Null

            } elseif ($op -eq 'clone') {

                Invoke-VBoxChecked -ArgList @('clonemedium', [string](Get-PropVal $P 'path' ''), [string](Get-PropVal $P 'dest' '')) -TimeoutMs 600000 | Out-Null

            } else { throw "未知存储操作：$op" }

            return [pscustomobject]@{ ok = $true }

        }

        'network-action' {

            Assert-VirtualBoxStarted

            $op = [string](Get-PropVal $P 'op' '')

            if ($op -eq 'add-nat') {

                Invoke-VBoxChecked -ArgList @('natnetwork', 'add', '--netname', [string](Get-PropVal $P 'name' ''), '--network', [string](Get-PropVal $P 'network' ''), '--enable', '--dhcp', 'on') | Out-Null

            } else { throw "未知网络操作：$op" }

            return [pscustomobject]@{ ok = $true }

        }



        'rdp-prepare' {

            Assert-VirtualBoxStarted

            Clear-FinishedRdpJobs

            $uuid = [string](Get-PropVal $P 'uuid' '')

            if (-not $uuid) { throw '缺少虚拟机 UUID' }

            $skipEp = [bool](Get-PropVal $P 'skipExtPackCheck' $false)

            # force=用户显式“保存并配置 VRDE”，允许短暂重启 VRDE（会断开当前 RDP 会话）；

            # 默认（连接前自动准备）在 VRDE 已按目标端口监听时不做任何会踢线的 controlvm 重置。

            $force = [bool](Get-PropVal $P 'force' $false)

            $ep = Get-ExtensionPackInfo

            if (-not $ep.ok -and -not $skipEp) {

                throw "未检测到可用且带 VRDE 模块的 Oracle VirtualBox Extension Pack（检测结果：$($ep.label)）。7.0.10 的 VRDP 服务由同版本 Extension Pack 提供，请安装 7.0.10 对应扩展包；若确认已安装可勾选「跳过扩展包检测」后重试。"

            }

            $info = Get-VmSummary $uuid

            if ($null -eq $info) { throw "找不到虚拟机：$uuid" }



            $reqPort = [int](Get-PropVal $P 'port' 3390)

            if ($reqPort -lt 1024 -or $reqPort -gt 65535) { $reqPort = 3390 }

            $activePorts = @([System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() | ForEach-Object { $_.Port })

            $port = $reqPort

            $note = ''

            $alreadyOwned = ($info.vrde -and [int]$info.vrdePort -eq $reqPort)

            if (($activePorts -contains $port) -and -not $alreadyOwned) {

                $found = 0

                foreach ($candidate in ((($port + 1)..([Math]::Min(65535, $port + 100))) + (3390..3499) + (5000..5050))) {

                    if ($activePorts -notcontains $candidate -and $candidate -ne 3389) { $found = $candidate; break }

                }

                if ($found -le 0) { throw "端口 $reqPort 已被其他程序占用，且自动寻找空闲 VRDE 端口失败，请手动指定端口。" }

                $note = "请求端口 $reqPort 已被占用，已自动改用空闲端口 $found。"

                $port = $found

            }



            # 7.0.10 r158379 适配：VRDE 强制/优先 TLS 加密；桥接自动生成自签名 PEM 证书，无需用户手工 openssl

            $secMode = ([string](Get-PropVal $P 'security' 'tls')).ToLowerInvariant()

            if ($secMode -eq 'rdp') {

                throw 'IronRDP 1.3.0 在网页端不支持 RC4 标准 RDP 加密（其 PROTOCOL_RDP 仅支持不加密变体）。请保持默认的「VRDE TLS 加密」选项，桥接会自动生成证书并加密连接。'

            }

            $secMethod = if ($secMode -eq 'negotiate') { 'Negotiate' } else { 'TLS' }

            $pem = Ensure-VrdePemFiles -Uuid $uuid -Label ([string]$info.name) -CustomCert ([string](Get-PropVal $P 'certPath' '')) -CustomKey ([string](Get-PropVal $P 'keyPath' '')) -CustomCa ([string](Get-PropVal $P 'caPath' ''))

            $vrdeProps = @(

                ("Security/Method=" + $secMethod),

                ("Security/ServerCertificate=" + $pem.cert),

                ("Security/ServerPrivateKey=" + $pem.key),

                ("Security/CACertificate=" + $pem.ca)

            )

            $secWarn = ''

            $isLive = ($info.state -eq 'running' -or $info.state -eq 'paused')

            $applyWay = if ($isLive) { 'controlvm（运行中实时生效）' } else { 'modifyvm（关机配置）' }



            # 连接前自动准备的核心目标是“确保 VRDE 可用”。若运行中且已在目标端口监听、

            # 端口归属本 VM、又没有显式要求强制重配，则不再 off/改属性/on——那会让 VRDP

            # 以“管理员工具在另一会话中断连接”为由踢掉当前网页会话（浏览器表现为 1006）。

            $preListening = $false

            try { $preListening = Test-LocalTcpPort $port } catch {}

            $skipLiveRestart = ($isLive -and -not $force -and $alreadyOwned -and $preListening)

            if ($skipLiveRestart) {

                Write-ProxyLog "VRDE 已在端口 $port 监听且归属本 VM，跳过会断开活动会话的重启式配置（force=false）。"

            }



            if ($skipLiveRestart) {

                # 不改动运行中的 VRDE；证书/安全/画质/输入开关沿用上一次成功配置。

            }

            elseif ($isLive) {

                # 先停 VRDE，让安全层与 PEM 证书在重新拉起 VRDE 时完整加载

                try { Invoke-VBoxRaw -ArgList @('controlvm', $uuid, 'vrde', 'off') -TimeoutMs 20000 | Out-Null } catch {}

                $livePropFailed = @()

                foreach ($prop in $vrdeProps) {

                    $rProp = Invoke-VBoxRaw -ArgList @('controlvm', $uuid, 'vrdeproperty', $prop) -TimeoutMs 20000

                    if ($rProp.exitCode -ne 0) {

                        try { Invoke-VrdeFlag $uuid '--vrde-property' '--vrdeproperty' $prop } catch { $livePropFailed += ($prop.Split('=')[0]) }

                    }

                }

                Invoke-VBoxChecked -ArgList @('controlvm', $uuid, 'vrdeport', [string]$port) -TimeoutMs 30000 | Out-Null

                Invoke-VBoxChecked -ArgList @('controlvm', $uuid, 'vrde', 'on') -TimeoutMs 30000 | Out-Null

                if ($livePropFailed.Count -gt 0) {

                    $secWarn = '（部分安全属性未能实时写入运行中的 VM：' + ($livePropFailed -join '、') + '；若连接失败请关机一次再连接以通过 modifyvm 写入）'

                }

            } else {

                Invoke-VBoxChecked -ArgList @('modifyvm', $uuid, '--vrde', 'on') -TimeoutMs 40000 | Out-Null

                Invoke-VrdeFlag $uuid '--vrde-port' '--vrdeport' ([string]$port)

                foreach ($prop in $vrdeProps) { Invoke-VrdeFlag $uuid '--vrde-property' '--vrdeproperty' $prop }

            }



            # 画质/带宽与输入使能（best-effort）：

            #  - VideoChannel 质量拉到 100（JPEG 视频重定向最高质量；不支持该通道的客户端自动回退普通位图）

            #  - 显式允许显示与键鼠输入，避免被宿主机全局/历史配置禁用

            # VRDE 没有独立的带宽限速项；网页流量走本机回环，位图/画质按客户端能力协商到最高。

            $perfProps = @(

                'VideoChannel/Enabled=1',

                'VideoChannel/Quality=100',

                'VideoChannel/DownscaleProtection=1',

                'Client/DisableDisplay=0',

                'Client/DisableInput=0'

            )

            $perfFailed = @()

            if (-not $skipLiveRestart) {

              foreach ($prop in $perfProps) {

                try {

                    if ($isLive) {

                        $rp = Invoke-VBoxRaw -ArgList @('controlvm', $uuid, 'vrdeproperty', $prop) -TimeoutMs 15000

                        if ($rp.exitCode -ne 0) {

                            try { Invoke-VrdeFlag $uuid '--vrde-property' '--vrdeproperty' $prop | Out-Null }

                            catch { $perfFailed += ($prop.Split('=')[0]) }

                        }

                    } else {

                        Invoke-VrdeFlag $uuid '--vrde-property' '--vrdeproperty' $prop | Out-Null

                    }

                } catch { $perfFailed += ($prop.Split('=')[0]) }

              }

              # 关机状态下额外使用 7.0 连字符命令开启视频通道并设最高质量（旧参数名自动回退）

              if (-not $isLive) {

                try { Invoke-VrdeFlag $uuid '--vrde-video-channel' '--vrdevideochannel' 'on' | Out-Null } catch {}

                try { Invoke-VrdeFlag $uuid '--vrde-video-channel-quality' '--vrdevideochannelquality' '100' | Out-Null } catch {}

              }

            }

            if ($perfFailed.Count -gt 0) {

                Write-ProxyLog ("部分画质/输入属性未被该版本接受（已忽略，不影响连接）：" + ($perfFailed -join '、'))

            }



            $authType = ([string](Get-PropVal $P 'authType' 'external')).ToLowerInvariant()

            $user = [string](Get-PropVal $P 'username' '')

            $pass = [string](Get-PropVal $P 'password' '')

            $authWarn = ''

            try {

                if ($isLive) {

                    # 7.0.10 运行中的机器持有会话写锁，modifyvm 改认证必然 VBOX_E_INVALID_OBJECT_STATE；

                    # controlvm 又没有 auth-type 子命令。不再尝试并刷一长串错误，只给出可执行提示。

                    $authWarn = '运行中的虚拟机无法在线修改 VRDE 认证类型/认证库（机器会话已锁定）；本次连接沿用其当前 VRDE 认证配置。若必须切换为「' + $authType + '」，请完全关闭虚拟机后再点“保存并配置 VRDE”（或在 VirtualBox 界面改好），然后重新启动连接。'

                }

                elseif ($authType -eq 'null') {

                    Invoke-VrdeFlag $uuid '--vrde-auth-type' '--vrdeauthtype' 'null'

                } elseif ($authType -eq 'external' -or $authType -eq 'simple') {

                    Invoke-VrdeFlag $uuid '--vrde-auth-type' '--vrdeauthtype' 'external'

                    if ($authType -eq 'simple') {

                        if (-not $user -or $user -match '[/\:\x00-\x1f]') { throw 'VBoxAuthSimple 独立账号名不合法（不能包含 / \ : 或控制字符）' }

                        if ($pass) {

                            $ph = Invoke-VBoxChecked -ArgList @('internalcommands', 'passwordhash', $pass) -TimeoutMs 20000

                            # 7.0.10 输出纯 64 位哈希；部分版本输出 "Password hash: <hex>"

                            $m = [regex]::Match($ph.stdout, 'Password hash:\s*([0-9A-Fa-f]{64,})')

                            if (-not $m.Success) { $m = [regex]::Match($ph.stdout, '(?m)^\s*([0-9A-Fa-f]{64,128})\s*$') }

                            if (-not $m.Success) { $m = [regex]::Match($ph.stdout, '\b([0-9A-Fa-f]{64})\b') }

                            if (-not $m.Success) { throw "无法解析 passwordhash 输出：$($ph.stdout.Trim())" }

                            Invoke-VBoxChecked -ArgList @('setextradata', $uuid, ("VBoxAuthSimple/users/" + $user), $m.Groups[1].Value) | Out-Null

                        }

                        $libSet = Invoke-VBoxRaw -ArgList @('modifyvm', $uuid, '--vrde-auth-library', 'VBoxAuthSimple') -TimeoutMs 30000

                        if ($libSet.exitCode -ne 0) {

                            $libSet2 = Invoke-VBoxRaw -ArgList @('modifyvm', $uuid, '--vrdeauthlibrary', 'VBoxAuthSimple') -TimeoutMs 30000

                            if ($libSet2.exitCode -ne 0) {

                                Invoke-VBoxChecked -ArgList @('setproperty', 'vrdeauthlibrary', 'VBoxAuthSimple') | Out-Null

                            }

                        }

                    } else {

                        $lib = [string](Get-PropVal $P 'authLibrary' 'default')

                        if ($lib -and $lib -ne 'default') { Invoke-VrdeFlag $uuid '--vrde-auth-library' '--vrdeauthlibrary' $lib }

                    }

                } else {

                    throw "不支持的 VRDE 认证方式：$authType（可选 null / external / simple）"

                }

            } catch {

                if ($isLive -and -not ($_.Exception.Message -like 'VBoxAuthSimple*')) {

                    $authWarn = "（运行中的虚拟机部分认证库参数需下次启动后完全生效：$($_.Exception.Message)）"

                } else { throw }

            }



            $after = Get-VmSummary $uuid

            $actualPort = $port

            if ($null -ne $after -and $after.vrdePort -gt 0) { $actualPort = [int]$after.vrdePort }

            $listening = Test-LocalTcpPort $actualPort

            if ($note) { $note += ' ' }

            $certSrcDesc = if ($pem.generated) { "桥接自动生成自签名 PEM 证书（$($pem.cert)）" } else { "自定义 PEM 证书" }

            if ($skipLiveRestart) {

                $note += "VRDE 已在端口 $actualPort 运行并监听，为避免断开当前远程会话，本次自动准备未重启 VRDE、未改写证书/端口/画质属性（沿用上次成功配置，Security/Method=$secMethod，证书：$certSrcDesc）。扩展包：$($ep.label)。"

            } else {

                $note += "已通过 $applyWay 开启 VRDE，Security/Method=$secMethod（$certSrcDesc），认证 $authType。扩展包：$($ep.label)。"

            }

            if ($secWarn) { $note += $secWarn }

            if ($listening) {

                $note += 'VRDE TCP 端口已确认正在监听。'

            } elseif ($after.state -ne 'running') {

                $note += 'VRDE 配置已写入；客户机当前未运行，启动客户机后端口才会监听。'

            } else {

                $note += 'VRDE 配置已写入，但本地 TCP 探测暂未连通（若虚拟机刚启动或刚切换 VRDE 端口，请稍候几秒自动重试）。'

            }

            if ($authWarn) { $note += $authWarn }

            if (-not $skipLiveRestart) {

                $note += '已将视频通道质量设为 100% 并显式允许键鼠输入；网页端会自动把输入转换为 VRDP 兼容的慢速 RDP 事件。'

            }

            if ($perfFailed.Count -gt 0) { $note += ('（部分画质属性被忽略：' + ($perfFailed -join '、') + '）') }

            if ($skipLiveRestart) {

                $note += '若你确实修改了端口、证书、认证或画质并需要让其立即生效，请先断开网页远程桌面，再点“保存并配置 VRDE”（会短暂重启 VRDE），或关闭虚拟机后配置再启动。'

            }

            return [pscustomobject]@{

                port = $actualPort; requestedPort = $reqPort; vrde = [bool]($after.vrde); listening = [bool]$listening

                authType = $authType; security = $secMethod.ToLowerInvariant(); securityMethod = $secMethod; applyWay = $applyWay; windowsUser = $env:USERNAME

                restartSkipped = [bool]$skipLiveRestart; force = [bool]$force

                extensionPack = $ep.label; extensionPackOk = [bool]$ep.ok; packVersion = $ep.version; packRevision = $ep.revision

                note = $note

            }

        }

        'rdp-probe' {

            Clear-FinishedRdpJobs

            $portNum = [int](Get-PropVal $P 'port' 0)

            $doProbe = [bool](Get-PropVal $P 'probe' $false)

            return [pscustomobject]@{

                port = $portNum; listening = $(if ($doProbe) { Test-LocalTcpPort $portNum } else { $false })

                lastRdpError = [string]$script:RdpSync['LastRdpError']

                lastRdpStatus = [string]$script:RdpSync['LastRdpStatus']

                lastRdpLog = [string]$script:RdpSync['LastRdpLog']

                activeSessions = [int]$script:RdpSync['ActiveSessions']

            }

        }

        'rdp-firewall' {

            Assert-VirtualBoxStarted

            $portNum = [int](Get-PropVal $P 'port' 0)

            if ($portNum -lt 1 -or $portNum -gt 65535) { throw '非法端口号' }

            $psi = New-Object System.Diagnostics.ProcessStartInfo

            $psi.FileName = 'netsh.exe'

            $psi.Arguments = ('advfirewall firewall add rule name="VBoxDeck VRDE ' + $portNum + '" dir=in action=allow protocol=TCP localport=' + $portNum)

            $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true

            $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true

            $p = [System.Diagnostics.Process]::Start($psi)

            $out = $p.StandardOutput.ReadToEnd(); $err = $p.StandardError.ReadToEnd()

            $p.WaitForExit(20000)

            if ($p.ExitCode -ne 0) { throw "放行防火墙失败（请用管理员身份运行桥接）：$err $out" }

            return [pscustomobject]@{ output = ($out + ' ' + $err).Trim() }

        }

        'input-attach' {

            $uuid = [string](Get-PropVal $P 'uuid' '')

            if (-not $uuid) { throw '缺少虚拟机 UUID' }

            $en = Connect-InputSession $uuid

            return [pscustomobject]@{

                attached = $true; absolute = [bool]$en.Absolute

                width = $en.W; height = $en.H

                note = $(if ($en.Absolute) { '已连接宿主机鼠标键盘注入（绝对指针）。' } else { '已连接注入；该客户机不支持绝对指针，自动使用相对移动。' })

            }

        }

        'input-events' {

            $uuid = [string](Get-PropVal $P 'uuid' '')

            if (-not $uuid) { throw '缺少虚拟机 UUID' }

            $events = $P.events

            if ($null -eq $events) { $events = @() }

            $fbW = [int](Get-PropVal $P 'width' 1280)

            $fbH = [int](Get-PropVal $P 'height' 720)

            try {

                $r = Invoke-InputEventBatch -Uuid $uuid -Events $events -FbW $fbW -FbH $fbH

            } catch {

                # COM 会话可能已随虚拟机关机/独占锁失效，丢弃缓存，下次自动重连

                Close-InputSession $uuid

                throw

            }

            return [pscustomobject]@{ ok = $true; sent = [int]$r.sent; absolute = [bool]$r.absolute; width = $r.width; height = $r.height }

        }

        'input-detach' {

            $uuid = [string](Get-PropVal $P 'uuid' '')

            if ($uuid) { Close-InputSession $uuid }

            return [pscustomobject]@{ detached = $true }

        }

        'exec' {

            Assert-VirtualBoxStarted

            $tokens = @($P.tokens)

            if ($tokens.Count -lt 1 -or $tokens.Count -gt 80) { throw '命令参数数量不合法' }

            $sub = [string]$tokens[0]

            if ($sub -notmatch '^[A-Za-z][A-Za-z0-9_-]*$') { throw '非法的 VBoxManage 子命令' }

            $argsList = New-Object System.Collections.Generic.List[string]

            foreach ($t in $tokens) {

                $s = [string]$t

                if ($s -match '[\x00\r\n]') { throw '命令参数包含非法换行或控制字符' }

                $argsList.Add($s)

            }

            $r = Invoke-VBoxRaw -ArgList $argsList.ToArray() -TimeoutMs 300000

            return [pscustomobject]@{ stdout = $r.stdout; stderr = $r.stderr; exitCode = $r.exitCode }

        }

        'metrics' {

            $metricStatus = Get-VBoxStatus
            $hostMetrics = Get-HostRuntimeMetrics
            $vmMetricList = @()
            if ($metricStatus.vboxmanagePath) {
                try { $metricVms = @(Get-VmInventory) } catch { $metricVms = @() }
                try { $vmMetricList = @(Get-VmRuntimeMetrics $metricVms) } catch { $vmMetricList = @() }
            }

            return [pscustomobject]@{ host = $hostMetrics; vms = $vmMetricList; virtualboxRunning = [bool]$metricStatus.virtualboxRunning }

        }

        'upload-list' {

            $uploadDir = [string](Get-PropVal $P 'dir' '')
            return [pscustomobject]@{ dir = $(if ($uploadDir) { [IO.Path]::GetFullPath($uploadDir) } else { Get-DefaultUploadDir }); files = @(Get-UploadedFileList $uploadDir) }

        }

        default { throw "未知 RPC action：$Action" }

    }

}



function Send-HttpResponse($Stream, [int]$StatusCode, [string]$ContentType, [byte[]]$Bytes, [hashtable]$ExtraHeaders) {

    $reason = switch ($StatusCode) { 200 {'OK'} 204 {'No Content'} 400 {'Bad Request'} 401 {'Unauthorized'} 403 {'Forbidden'} 404 {'Not Found'} 405 {'Method Not Allowed'} 413 {'Payload Too Large'} 429 {'Too Many Requests'} 500 {'Internal Server Error'} 503 {'Service Unavailable'} default {'OK'} }

    $sb = New-Object System.Text.StringBuilder

    [void]$sb.Append("HTTP/1.1 $StatusCode $reason`r`n")

    [void]$sb.Append("Content-Type: $ContentType`r`n")

    [void]$sb.Append("Content-Length: $($Bytes.Length)`r`n")

    [void]$sb.Append("Connection: close`r`n")

    [void]$sb.Append("Cache-Control: no-store`r`n")

    [void]$sb.Append("X-Content-Type-Options: nosniff`r`n")

    if ($ExtraHeaders) {

        foreach ($k in $ExtraHeaders.Keys) { [void]$sb.Append("$k`: $($ExtraHeaders[$k])`r`n") }

    }

    [void]$sb.Append("`r`n")

    $headBytes = [System.Text.Encoding]::ASCII.GetBytes($sb.ToString())

    $Stream.Write($headBytes, 0, $headBytes.Length)

    if ($Bytes.Length -gt 0) { $Stream.Write($Bytes, 0, $Bytes.Length) }

    $Stream.Flush()

}



function Read-HttpRequestHeaders($Stream) {

    $bytes = New-Object System.Collections.Generic.List[byte]
    $state = 0
    while ($state -ne 4 -and $bytes.Count -lt 65536) {
        $b = $Stream.ReadByte()
        if ($b -lt 0) { break }
        $bytes.Add([byte]$b)
        if ($state -eq 0 -or $state -eq 2) {
            if ($b -eq 13) { $state++ } else { $state = 0 }
        } elseif ($state -eq 1 -or $state -eq 3) {
            if ($b -eq 10) { $state++ } else { $state = $(if ($b -eq 13) { 1 } else { 0 }) }
        }
    }

    $head = [System.Text.Encoding]::ASCII.GetString($bytes.ToArray())
    $lines = $head -split "`r`n"
    $reqLine = $lines[0] -split ' '
    $headers = @{}
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $idx = $lines[$i].IndexOf(':')
        if ($idx -gt 0) { $headers[$lines[$i].Substring(0, $idx).Trim().ToLower()] = $lines[$i].Substring($idx + 1).Trim() }
    }

    [int64]$contentLen = 0
    if ($headers.ContainsKey('content-length')) { [void][int64]::TryParse($headers['content-length'], [ref]$contentLen) }

    return [pscustomobject]@{ method = $reqLine[0]; path = $reqLine[1]; headers = $headers; contentLength = $contentLen }
}

function Read-HttpRequestBody($Stream, [int64]$ContentLen, [int64]$MaxBytes = 5242880) {
    if ($ContentLen -gt $MaxBytes) { throw "请求体超过 $MaxBytes 字节限制" }
    $body = New-Object byte[] $ContentLen
    $offset = 0
    while ($offset -lt $ContentLen) {
        $take = [int][Math]::Min(8388608, $ContentLen - $offset)
        $n = $Stream.Read($body, [int]$offset, $take)
        if ($n -le 0) { break }
        $offset += $n
    }
    if ($offset -ne $ContentLen) { throw '请求体读取不完整' }
    return $body
}

function Read-HttpRequest($Stream) {
    $req = Read-HttpRequestHeaders $Stream
    $body = Read-HttpRequestBody $Stream $req.contentLength 5242880
    return [pscustomobject]@{ method = $req.method; path = $req.path; headers = $req.headers; contentLength = $req.contentLength; body = $body }
}




if (-not (Test-Path $htmlPath)) { throw "缺少页面文件：$htmlPath" }

$script:RdpWorkerCode = @'

param($Client, [string]$ExpectedToken, $Sync, $Sessions)

$ErrorActionPreference = 'Stop'



$ws = $Client.GetStream()

$ws.ReadTimeout = 300

$ws.WriteTimeout = 20000

$targetTcp = $null

$ssl = $null

$rdpStage = 'rdcleanpath-init'



$script:RdpLogFile = $null

try {

    $logDir = if ($env:ProgramData) { Join-Path $env:ProgramData 'VBoxWebBridge' } else { $PSScriptRoot }

    if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Path $logDir -Force | Out-Null }

    $script:RdpLogFile = Join-Path $logDir 'bridge-rdp.log'

} catch { $script:RdpLogFile = Join-Path $PSScriptRoot 'bridge-rdp.log' }



function Write-ProxyLog([string]$Text) {

    $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'

    $line = "[$stamp] [RDP-Proxy] $Text"

    [Console]::WriteLine($line)

    try { if ($script:RdpLogFile) { Add-Content -LiteralPath $script:RdpLogFile -Value $line -Encoding UTF8 } } catch {}

    $Sync['LastRdpLog'] = $line

}



function ConvertTo-DerLength([int]$Len) {

    if ($Len -lt 128) { return ,@([byte]$Len) }

    $tmp = $Len

    $stack = New-Object System.Collections.Generic.Stack[byte]

    while ($tmp -gt 0) {

        $stack.Push([byte]($tmp -band 0xff))

        $tmp = [int]([math]::Floor($tmp / 256))

    }

    $out = New-Object System.Collections.Generic.List[byte]

    $out.Add([byte](0x80 -bor $stack.Count))

    foreach ($b in $stack) { $out.Add($b) }

    return ,$out.ToArray()

}



function ConvertTo-DerNode([int]$Tag, [byte[]]$Content) {

    $ms = New-Object System.IO.MemoryStream

    $ms.WriteByte([byte]$Tag)

    $lb = ConvertTo-DerLength $Content.Length

    $ms.Write($lb, 0, $lb.Length)

    if ($Content.Length -gt 0) { $ms.Write($Content, 0, $Content.Length) }

    return ,$ms.ToArray()

}



function ConvertTo-DerInt([int]$TagNum, [int]$Value) {

    $bytes = New-Object System.Collections.Generic.List[byte]

    if ($Value -eq 0) { $bytes.Add([byte]0) } else {

        $v = $Value

        while ($v -gt 0) {

            $bytes.Insert(0, [byte]($v -band 0xff))

            $v = [int]([math]::Floor($v / 256))

        }

        if (($bytes[0] -band 0x80) -ne 0) { $bytes.Insert(0, [byte]0) }

    }

    $inner = ConvertTo-DerNode 2 $bytes.ToArray()

    $ctx = ConvertTo-DerNode (0xA0 + $TagNum) $inner

    return ,$ctx

}



function ConvertTo-DerOctet([int]$TagNum, [byte[]]$Value) {

    $inner = ConvertTo-DerNode 4 $Value

    $ctx = ConvertTo-DerNode (0xA0 + $TagNum) $inner

    return ,$ctx

}



function ConvertTo-DerUtf8([int]$TagNum, [string]$Value) {

    $inner = ConvertTo-DerNode 12 ([Text.Encoding]::UTF8.GetBytes($Value))

    $ctx = ConvertTo-DerNode (0xA0 + $TagNum) $inner

    return ,$ctx

}



function ConvertTo-DerSeq([int]$TagNum, [byte[]]$Children) {

    $inner = ConvertTo-DerNode 48 $Children

    if ($TagNum -ge 0) {

        $ctx = ConvertTo-DerNode (0xA0 + $TagNum) $inner

        return ,$ctx

    }

    return ,$inner

}



function Read-DerLength([byte[]]$Buf, [int]$Offset) {

    $first = [int]$Buf[$Offset]

    if ($first -lt 128) { return [pscustomobject]@{ length = $first; bytesRead = 1 } }

    $num = $first -band 0x7f

    if ($num -gt 4) { throw 'DER 长度字段非法' }

    $len = 0

    for ($i = 0; $i -lt $num; $i++) { $len = ($len -shl 8) -bor [int]$Buf[$Offset + 1 + $i] }

    return [pscustomobject]@{ length = $len; bytesRead = (1 + $num) }

}



function Read-DerTlv([byte[]]$Buf, [int]$Offset) {

    if ($Offset -lt 0 -or ($Offset + 2) -gt $Buf.Length) { throw 'DER 数据不完整' }

    $tag = [int]$Buf[$Offset]

    $dl = Read-DerLength $Buf ($Offset + 1)

    $hdrLen = 1 + $dl.bytesRead

    if (($Offset + $hdrLen + $dl.length) -gt $Buf.Length) { throw 'DER 长度越界' }

    $val = New-Object byte[] $dl.length

    if ($dl.length -gt 0) { [Array]::Copy($Buf, $Offset + $hdrLen, $val, 0, $dl.length) }

    return [pscustomobject]@{ tag = $tag; value = $val; totalLength = ($hdrLen + $dl.length) }

}



function Read-DerChildren([byte[]]$Buf) {

    $list = New-Object System.Collections.ArrayList

    $off = 0

    while ($off -lt $Buf.Length) {

        $t = Read-DerTlv $Buf $off

        [void]$list.Add($t)

        $off += $t.totalLength

    }

    return $list.ToArray()

}



function Read-DerIntValue([byte[]]$Bytes) {

    $v = 0

    foreach ($b in $Bytes) { $v = ($v * 256) + [int]$b }

    return $v

}



function Build-RdcError([int]$Code, [Nullable[int]]$HttpStatus) {

    $parts = New-Object System.IO.MemoryStream

    $p0 = ConvertTo-DerInt 0 $Code

    $parts.Write($p0, 0, $p0.Length)

    if ($null -ne $HttpStatus) {

        $p1 = ConvertTo-DerInt 1 ([int]$HttpStatus)

        $parts.Write($p1, 0, $p1.Length)

    }

    $errSeq = ConvertTo-DerSeq -1 $parts.ToArray()

    $outerMs = New-Object System.IO.MemoryStream

    $v0 = ConvertTo-DerInt 0 3390

    $outerMs.Write($v0, 0, $v0.Length)

    $ctx1 = ConvertTo-DerNode 0xA1 $errSeq

    $outerMs.Write($ctx1, 0, $ctx1.Length)

    return ,(ConvertTo-DerNode 48 $outerMs.ToArray())

}



function Read-ExactBytes($Stream, [int]$Count, [int]$TimeoutMs) {

    if ($Count -eq 0) { return ,([byte[]]@()) }

    $buf = New-Object byte[] $Count

    $off = 0

    $sw = [Diagnostics.Stopwatch]::StartNew()

    while ($off -lt $Count) {

        $remain = $TimeoutMs - [int]$sw.ElapsedMilliseconds

        if ($remain -le 0) {

            if ($off -eq 0) { return ,$null }

            throw '接收 WebSocket 帧数据超时'

        }

        try { $Stream.ReadTimeout = [Math]::Min($remain, 1000) } catch {}

        try { $n = $Stream.Read($buf, $off, $Count - $off) }

        catch [System.IO.IOException] { continue }

        catch [System.TimeoutException] { continue }

        if ($n -le 0) { throw 'WebSocket 对端已关闭连接' }

        $off += $n

    }

    return ,$buf

}



function Send-WebSocketFrame([byte]$Opcode, [byte[]]$Data) {

    $ms = New-Object System.IO.MemoryStream

    $ms.WriteByte([byte](0x80 -bor [int]$Opcode))

    $len = [int64]$Data.Length

    if ($len -lt 126) { $ms.WriteByte([byte]$len) }

    elseif ($len -lt 65536) {

        $ms.WriteByte([byte]126)

        $ms.WriteByte([byte]([math]::Floor($len / 256)))

        $ms.WriteByte([byte]($len -band 0xff))

    } else {

        $ms.WriteByte([byte]127)

        for ($i = 7; $i -ge 0; $i--) {

            $part = [math]::Floor([double]$len / [math]::Pow(256, $i))

            $ms.WriteByte([byte]($part -band 0xff))

        }

    }

    if ($Data.Length -gt 0) { $ms.Write($Data, 0, $Data.Length) }

    $bytes = $ms.ToArray()

    $ws.Write($bytes, 0, $bytes.Length)

    $ws.Flush()

}



$script:WsIn = New-Object System.Collections.Generic.List[byte]

$script:FragMs = New-Object System.IO.MemoryStream

$script:FragOp = -1



function Get-NextWsFrame {

    while ($true) {

        if ($script:WsIn.Count -lt 2) { return $null }

        $b0 = [int]$script:WsIn[0]; $b1 = [int]$script:WsIn[1]

        $fin = ($b0 -band 0x80) -ne 0

        $op = $b0 -band 0x0f

        $masked = ($b1 -band 0x80) -ne 0

        $idx = 2

        [int64]$len = [int64]($b1 -band 0x7f)

        if ($len -eq 126) {

            if ($script:WsIn.Count -lt 4) { return $null }

            $len = ([int64]$script:WsIn[2] -shl 8) -bor [int64]$script:WsIn[3]; $idx = 4

        } elseif ($len -eq 127) {

            if ($script:WsIn.Count -lt 10) { return $null }

            $len = 0

            for ($k = 2; $k -lt 10; $k++) { $len = ($len -shl 8) -bor [int64]$script:WsIn[$k] }

            $idx = 10

        }

        if ($len -gt 16777216) { throw 'WebSocket 单帧超过 16MB 安全上限' }

        $maskLen = if ($masked) { 4 } else { 0 }

        $totalNeeded = [int64]($idx + $maskLen) + $len

        if ([int64]$script:WsIn.Count -lt $totalNeeded) { return $null }

        $maskStart = $idx

        $payStart = $idx + $maskLen

        $payload = New-Object byte[] ([int]$len)

        for ($i = 0; $i -lt $payload.Length; $i++) {

            $v = [int]$script:WsIn[$payStart + $i]

            if ($masked) { $v = $v -bxor [int]$script:WsIn[$maskStart + ($i -band 3)] }

            $payload[$i] = [byte]$v

        }

        $script:WsIn.RemoveRange(0, [int]$totalNeeded)

        if ($op -eq 8) { try { Send-WebSocketFrame 8 $payload } catch {}; return @{ Close = $true; Op = 8; Data = $payload } }

        if ($op -eq 9) { Send-WebSocketFrame 10 $payload; continue }

        if ($op -eq 10) { continue }

        if ($op -ne 0) { $script:FragOp = $op; $script:FragMs.SetLength(0); $script:FragMs.Position = 0 }

        if ($payload.Length -gt 0) { $script:FragMs.Write($payload, 0, $payload.Length) }

        if ($fin) {

            $data = $script:FragMs.ToArray()

            $mop = $script:FragOp

            $script:FragMs.SetLength(0); $script:FragMs.Position = 0; $script:FragOp = -1

            return @{ Close = $false; Op = $mop; Data = $data }

        }

    }

}



function Test-AllowedDestination([string]$HostName, [int]$PortNum) {

    if ($PortNum -lt 1 -or $PortNum -gt 65535) { return $false }

    try { $ips = [System.Net.Dns]::GetHostAddresses($HostName) } catch { return $false }

    foreach ($ip in $ips) {

        if ($ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6) {

            if (-not $ip.Equals([System.Net.IPAddress]::IPv6Loopback)) { return $false }

        } elseif ($ip.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork) {

            $b = $ip.GetAddressBytes()

            $isLoop = ($b[0] -eq 127)

            $isPriv = ($b[0] -eq 10) -or ($b[0] -eq 192 -and $b[1] -eq 168) -or ($b[0] -eq 172 -and $b[1] -ge 16 -and $b[1] -le 31)

            if (-not ($isLoop -or $isPriv)) { return $false }

        } else { return $false }

    }

    return ($ips.Count -gt 0)

}



function Send-RdcFailure([int]$Code, $HttpStatus, [string]$Why) {

    $Sync['LastRdpError'] = $Why

    Write-ProxyLog ("连接失败: " + $Why)

    try {

        $p = Build-RdcError $Code $HttpStatus

        Send-WebSocketFrame 2 $p

    } catch {}

}



try {

    $Sync['ActiveSessions'] = [int]$Sync['ActiveSessions'] + 1

    $swWait = [Diagnostics.Stopwatch]::StartNew()

    $first = $null

    while ($null -eq $first -and $swWait.ElapsedMilliseconds -lt 15000) {

        if ($Client.Available -gt 0) {

            $tmp = New-Object byte[] ([Math]::Min($Client.Available, 65536))

            $nr = $ws.Read($tmp, 0, $tmp.Length)

            if ($nr -le 0) { throw 'WebSocket 对端已断开' }

            for ($z = 0; $z -lt $nr; $z++) { $script:WsIn.Add($tmp[$z]) }

        }

        $cand = Get-NextWsFrame

        if ($null -ne $cand) { if ($cand.Close) { return }; if ($cand.Op -eq 2) { $first = $cand } }

        elseif ($null -eq $cand) { Start-Sleep -Milliseconds 3 }

    }

    if ($null -eq $first) { throw '等待 RDCleanPath 请求超时' }



    $outer = Read-DerTlv $first.Data 0

    if ($outer.tag -ne 48) { throw "RDCleanPath 外层不是 SEQUENCE: tag=$($outer.tag)" }

    $children = Read-DerChildren $outer.value

    $fields = @{}

    foreach ($ch in $children) { $fields[[int]($ch.tag -band 0x1f)] = $ch }



    if (-not $fields.ContainsKey(0) -or -not $fields.ContainsKey(2) -or -not $fields.ContainsKey(3) -or -not $fields.ContainsKey(6)) {

        throw 'RDCleanPath 请求缺少必要字段 (version/destination/proxy_auth/x224)'

    }

    $vTlv = Read-DerTlv $fields[0].value 0

    $version = Read-DerIntValue $vTlv.value

    if ($version -ne 3390) { throw "不支持的 RDCleanPath 版本：$version" }



    $authTlv = Read-DerTlv $fields[3].value 0

    $proxyAuth = [Text.Encoding]::UTF8.GetString($authTlv.value)

    $proxySessionValid = $false
    if ($proxyAuth -ceq $ExpectedToken) { $proxySessionValid = $true }
    if (-not $proxySessionValid -and $Sessions) {
        try {
            $proxySession = $Sessions[$proxyAuth]
            if ($proxySession -and $proxySession.Expires -gt (Get-Date)) { $proxySessionValid = $true }
        } catch {}
    }

    if (-not $proxySessionValid) {

        Send-RdcFailure 1 403 '代理鉴权失败：登录会话无效或已过期，请刷新页面并重新登录'

        return

    }



    $dstTlv = Read-DerTlv $fields[2].value 0

    $destination = [Text.Encoding]::UTF8.GetString($dstTlv.value).Trim()

    $x224Tlv = Read-DerTlv $fields[6].value 0

    $x224Req = [byte[]]$x224Tlv.value



    if ($destination.StartsWith('[')) {

        $end = $destination.IndexOf(']')

        $destHost = $destination.Substring(1, $end - 1)

        $rest = $destination.Substring($end + 1)

        $destPort = if ($rest.StartsWith(':')) { [int]$rest.Substring(1) } else { 3389 }

    } else {

        $colon = $destination.LastIndexOf(':')

        if ($colon -gt 0) { $destHost = $destination.Substring(0, $colon); $destPort = [int]$destination.Substring($colon + 1) }

        else { $destHost = $destination; $destPort = 3389 }

    }



    if (-not (Test-AllowedDestination $destHost $destPort)) {

        Send-RdcFailure 1 403 "出于安全限制，只允许代理到本机或私网地址的 RDP 端口：$destination"

        return

    }



    $rdpStage = 'tcp-connect'

    Write-ProxyLog "正在连接目标 VRDE/RDP $destination ..."

    $targetTcp = New-Object System.Net.Sockets.TcpClient

    $targetTcp.NoDelay = $true

    $iar = $targetTcp.BeginConnect($destHost, $destPort, $null, $null)

    if (-not $iar.AsyncWaitHandle.WaitOne(8000)) { throw "连接目标 $destination TCP 超时（请检查虚拟机是否已启动、VRDE 端口是否监听）" }

    $targetTcp.EndConnect($iar)

    $tcpStream = $targetTcp.GetStream()

    $tcpStream.ReadTimeout = 12000

    $tcpStream.WriteTimeout = 12000

    $tcpStream.Write($x224Req, 0, $x224Req.Length)

    $tcpStream.Flush()



    $rdpStage = 'x224'

    $tpkt = Read-ExactBytes $tcpStream 4 12000

    if ($null -eq $tpkt) { throw '目标 RDP 服务未返回 X.224 响应' }

    $tpktLen = ([int]$tpkt[2] -shl 8) -bor [int]$tpkt[3]

    if ($tpktLen -lt 11 -or $tpktLen -gt 65535) { throw "非法的 TPKT 长度：$tpktLen（目标端口可能不是 RDP/VRDE 服务）" }

    $restLen = $tpktLen - 4

    $restBuf = Read-ExactBytes $tcpStream $restLen 12000

    $msX = New-Object System.IO.MemoryStream

    $msX.Write($tpkt, 0, 4); $msX.Write($restBuf, 0, $restBuf.Length)

    $x224Resp = $msX.ToArray()

    # X.224 CC 固定头 6 字节（0xD0 + dst-ref(2) + src-ref(2) + class(1)），RDP_NEG_RSP 通常位于偏移 11；

    # 扫描 type(2/3) + length(LE=8) 双校验以兼容含可变参数的响应。

    $pPos = 11

    for ($i = 5; $i -le $x224Resp.Length - 8; $i++) {

        if (($x224Resp[$i] -eq 2 -or $x224Resp[$i] -eq 3) -and [BitConverter]::ToUInt16($x224Resp, $i + 2) -eq 8) {

            $pPos = $i

            break

        }

    }

    $selProto = 0

    if ($pPos + 8 -le $x224Resp.Length) {

        $negoType = [int]$x224Resp[$pPos]

        if ($negoType -eq 2) {

            $selProto = [BitConverter]::ToUInt32($x224Resp, $pPos + 4)

        } elseif ($negoType -eq 3) {

            $failCode = [BitConverter]::ToUInt32($x224Resp, $pPos + 4)

            $reason = switch ($failCode) {

                1 { '目标服务器强制要求 TLS 安全层（SSL_REQUIRED_BY_SERVER），请在安全层下拉框切换为 TLS。' }

                2 { '目标服务器不允许 TLS（SSL_NOT_ALLOWED_BY_SERVER），请使用标准 RDP 安全层。' }

                3 { '服务器没有可用的 TLS 证书（SSL_CERT_NOT_ON_SERVER）。请确认 VRDE PEM 证书已生效，或保持默认 TLS 选项让桥接自动生成证书。' }

                4 { '安全协议标志不一致（INCONSISTENT_FLAGS）。' }

                5 { '服务器强制要求 NLA/CredSSP（HYBRID_REQUIRED_BY_SERVER），请在安全层下拉框切换为「TLS + CredSSP/NLA」。' }

                default { "X.224 安全协商被服务器拒绝，RDP_NEG_FAILURE 代码：$failCode" }

            }

            $Sync['LastRdpError'] = $reason

            Write-ProxyLog $reason

            Send-RdcFailure 2 502 $reason

            return

        }

    }

    $useTls = (($selProto -band 1) -ne 0)

    $transport = $tcpStream

    $certSeq = $null

    if ($useTls) {

        Write-ProxyLog "X.224 已选定 PROTOCOL_SSL（0x$('{0:x8}' -f $selProto)），正在与 $destination 建立 TLS 通道..."

        $rdpStage = 'tls'

        try {

            $cb = [System.Net.Security.RemoteCertificateValidationCallback]{ param($s, $c, $ch, $e) return $true }

            $ssl = New-Object System.Net.Security.SslStream($tcpStream, $false, $cb)

            $ssl.AuthenticateAsClient($destHost)

        } catch {

            $Sync['LastRdpError'] = "与 $destination 的 TLS 握手失败：$($_.Exception.Message)。若目标刚修改证书或重启了 VRDE，请重试一次连接。"

            Send-RdcFailure 2 502 $Sync['LastRdpError']

            return

        }

        $transport = $ssl

        $cert2 = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($ssl.RemoteCertificate)

        $certSeqMs = New-Object System.IO.MemoryStream

        try {

            $chain = New-Object System.Security.Cryptography.X509Certificates.X509Chain

            [void]$chain.Build($cert2)

            foreach ($el in $chain.ChainElements) {

                $co = ConvertTo-DerNode 4 $el.Certificate.RawData

                $certSeqMs.Write($co, 0, $co.Length)

            }

        } catch {}

        if ($certSeqMs.Length -eq 0) {

            $co = ConvertTo-DerNode 4 $cert2.RawData

            $certSeqMs.Write($co, 0, $co.Length)

        }

        $certSeq = ConvertTo-DerNode 48 $certSeqMs.ToArray()

        $statusText = "已连接 $destination（TLS 通道已建立）"

    } else {

        $certSeq = ConvertTo-DerNode 48 ([byte[]]@())

        $statusText = "已连接 $destination（未协商到 TLS 的直连模式）"

        Write-ProxyLog "X.224 已选定标准 RDP 安全层（selectedProtocol=$selProto），目标未选择 TLS（selectedProtocol=$selProto）。"

    }



    $respMs = New-Object System.IO.MemoryStream

    foreach ($node in @(

        (ConvertTo-DerInt 0 3390),

        (ConvertTo-DerOctet 6 $x224Resp),

        (ConvertTo-DerNode 0xA7 $certSeq),

        (ConvertTo-DerUtf8 9 $destination)

    )) { $respMs.Write($node, 0, $node.Length) }

    $respPdu = ConvertTo-DerNode 48 $respMs.ToArray()

    Send-WebSocketFrame 2 $respPdu

    $Sync['LastRdpError'] = ''

    $Sync['LastRdpStatus'] = $statusText

    Write-ProxyLog "RDCleanPath 握手完成（$statusText），进入双向转发。"



    $rdpStage = 'relay'

    $inBuf = New-Object byte[] 65536

    $inTask = $transport.ReadAsync($inBuf, 0, $inBuf.Length)

    $lastIo = Get-Date

    $wsFrames = 0; $tlsChunks = 0

    $closing = $false

    while ($true) {

        $active = $false

        if ($Client.Available -gt 0) {

            $tmp = New-Object byte[] ([Math]::Min($Client.Available, 65536))

            $nr = $ws.Read($tmp, 0, $tmp.Length)

            if ($nr -le 0) { break }

            for ($z = 0; $z -lt $nr; $z++) { $script:WsIn.Add($tmp[$z]) }

            $active = $true

        }

        while ($true) {

            $msg = Get-NextWsFrame

            if ($null -eq $msg) { break }

            if ($msg.Close) { $closing = $true; break }

            if ($msg.Op -eq 2 -and $msg.Data.Length -gt 0) {

                $transport.Write($msg.Data, 0, $msg.Data.Length)

                $transport.Flush()

                $wsFrames++

                $active = $true

            }

        }

        if ($closing) { break }

        if ($inTask.IsCompleted) {

            if ($inTask.IsFaulted -or $inTask.IsCanceled) { break }

            $n = $inTask.GetAwaiter().GetResult()

            if ($n -le 0) { break }

            if ($n -eq $inBuf.Length) { Send-WebSocketFrame 2 $inBuf }

            else { $part = New-Object byte[] $n; [Array]::Copy($inBuf, 0, $part, 0, $n); Send-WebSocketFrame 2 $part }

            $tlsChunks++

            $inTask = $transport.ReadAsync($inBuf, 0, $inBuf.Length)

            $active = $true

        }

        $now = Get-Date

        if ($active) { $lastIo = $now }

        elseif (($now - $lastIo).TotalMinutes -gt 60) { break }

        if (-not $active) { Start-Sleep -Milliseconds 2 }

        if (($wsFrames + $tlsChunks) -gt 0 -and (($wsFrames + $tlsChunks) % 500 -eq 0)) {

            $Sync['LastRdpLog'] = "RDP 转发统计：WS→TLS $wsFrames 帧，TLS→WS $tlsChunks 块"

        }

    }

    Write-ProxyLog "RDP 会话已正常结束。"

} catch {

    $errText = $_.Exception.Message

    $exType = $_.Exception.GetType().FullName

    $hresult = $null

    try { $hresult = ('0x{0:X8}' -f $_.Exception.HResult) } catch {}

    if ($rdpStage -eq 'relay') {

        Write-ProxyLog "RDP 会话断开（阶段=$rdpStage 类型=$exType HR=$hresult）：$errText"

        try { Write-ProxyLog ("脚本堆栈：" + $_.ScriptStackTrace) } catch {}

    }

    else {

        Write-ProxyLog "RDP 握手失败（阶段=$rdpStage 类型=$exType）：$errText"

        try { Send-RdcFailure 1 502 "[$rdpStage] $errText" } catch {}

    }

} finally {

    try { if ($null -ne $ssl) { $ssl.Dispose() } } catch {}

    try { if ($null -ne $targetTcp) { $targetTcp.Close() } } catch {}

    try { $Client.Close() } catch {}

    try { $Sync['ActiveSessions'] = [Math]::Max(0, [int]$Sync['ActiveSessions'] - 1) } catch {}

}

'@

$script:RdpPool = [runspacefactory]::CreateRunspacePool(1, 32)

$script:RdpPool.Open()

if ($ListenAddress) {

    try { $script:BindIp = [System.Net.IPAddress]::Parse($ListenAddress) }

    catch { throw "-ListenAddress 必须是合法 IP 地址，例如 0.0.0.0 或 192.168.1.10；当前值：$ListenAddress" }

} elseif ($Lan) {

    $script:BindIp = [System.Net.IPAddress]::Any

} else {

    $script:BindIp = [System.Net.IPAddress]::Loopback

}

$bindLabel = if ($LanMode) { '所有网卡(0.0.0.0)' } else { '回环(127.0.0.1)' }

$tcp = New-Object System.Net.Sockets.TcpListener($script:BindIp, $Port)

try { $tcp.Start() } catch { throw "无法监听 $bindLabel`:$Port（端口可能被占用）：$($_.Exception.Message)" }



$lanIps = @(Get-LocalHostIps)

Write-Host ''

Write-Host '============================================================' -ForegroundColor Cyan

Write-Host '  VBoxDeck - Windows VirtualBox 桥接已启动' -ForegroundColor Green

Write-Host "  本机地址：  http://127.0.0.1:$Port/" -ForegroundColor Yellow

if ($LanMode) {

    if ($lanIps.Count -gt 0) {

        foreach ($lip in $lanIps) { Write-Host "  局域网地址：http://$lip`:$Port/  （手机/其他电脑用此地址）" -ForegroundColor Yellow }

    } else {

        Write-Host '  局域网模式已开启，但未枚举到 IPv4 地址；请用 ipconfig 查看本机 IP。' -ForegroundColor DarkYellow

    }

    Write-Host "  计算机名：  http://$env:COMPUTERNAME`:$Port/  （同网段支持 NetBIOS 解析时可用）" -ForegroundColor Yellow

}

Write-Host "  访问保护：  已启用安装密码登录（会话默认 $script:SessionHours 小时）" -ForegroundColor Green

Write-Host "  密码配置：  $(Get-VBoxDeckAuthConfigPath)" -ForegroundColor Gray

Write-Host "  远程桌面：  内置 IronRDP（WebSocket /rdp → VRDE TLS 代理）" -ForegroundColor Cyan

if ($LanMode) {

    Write-Host '  监听范围：  局域网开放（0.0.0.0）。首次需放行 Windows 防火墙入站 TCP' -ForegroundColor Red

    Write-Host "              $Port（可双击 allow-lan-firewall.cmd，或管理员执行：" -ForegroundColor Red

    Write-Host "              netsh advfirewall firewall add rule name=`"VBoxDeck $Port`" dir=in action=allow protocol=TCP localport=$Port）" -ForegroundColor Red

    Write-Host '  安全提醒：  同一局域网内能访问该端口的设备必须输入正确访问密码后才能控制' -ForegroundColor Red

    Write-Host '              VirtualBox（含开关机/终端/注入）。请勿在公共 Wi-Fi 或不可信网络使用；' -ForegroundColor Red

    Write-Host '              用完关闭本窗口即停止。仅本机使用请运行 start-vbox-web.cmd（不加 -Lan）。' -ForegroundColor Red

} else {

    Write-Host '  安全限制：仅监听本机回环地址；所有页面、RPC、上传和远程桌面均强制登录，并校验' -ForegroundColor Gray

    Write-Host '            安装时设置的访问密码与会话令牌；VirtualBox 控制仍受前置门禁限制。' -ForegroundColor Gray

    Write-Host '            需要手机/其他电脑访问时，请运行 start-vbox-web-lan.cmd。' -ForegroundColor Gray

}

Write-Host '  关闭此窗口即可停止桥接服务。' -ForegroundColor Gray

Write-Host '============================================================' -ForegroundColor Cyan

Write-Host ''



if (-not $NoBrowser) { Start-Process "http://127.0.0.1:$Port/" }



while ($true) {

    Clear-FinishedRdpJobs

    $client = $tcp.AcceptTcpClient()

    $handedOff = $false

    try {

        $stream = $client.GetStream()

        $req = Read-HttpRequestHeaders $stream

        $hostHeader = [string]($req.headers['host'])

        if (-not (Test-BridgeHostAllowed $hostHeader)) {

            $b = [Text.Encoding]::UTF8.GetBytes('{"ok":false,"error":"非法 Host 请求头；局域网访问请使用桥接窗口打印的本机 IP 地址，或用 -AllowedHosts 添加自定义域名。"}')

            Send-HttpResponse $stream 403 'application/json; charset=utf-8' $b $null

            continue

        }

        $origin = [string]($req.headers['origin'])

        $reqPath = ($req.path -split '\?')[0]

        $clientIp = ''
        try { $clientIp = (($client.Client.RemoteEndPoint -as [System.Net.IPEndPoint]).Address).ToString() } catch {}

        if (($req.method -eq 'GET') -and $reqPath -eq '/alert-voice.wav') {
            $alertVoicePath = Join-Path $PSScriptRoot 'alert-voice.wav'
            if (Test-Path -LiteralPath $alertVoicePath) {
                $voiceBytes = [IO.File]::ReadAllBytes($alertVoicePath)
                $voiceHeaders = @{ 'Cache-Control' = 'no-cache'; 'Accept-Ranges' = 'bytes' }
                Send-HttpResponse $stream 200 'audio/wav' $voiceBytes $voiceHeaders
            } else {
                $b = [Text.Encoding]::UTF8.GetBytes('Not Found')
                Send-HttpResponse $stream 404 'text/plain; charset=utf-8' $b $null
            }
            continue
        }

        if ($reqPath -eq '/api/login' -or $reqPath -eq '/api/logout') {

            Handle-AuthHttpRequest $stream $req $origin $clientIp

            continue

        }

        if ($reqPath -eq '/api/upload') {

            Handle-UploadHttpRequest $stream $req $origin

            continue

        }

        if ($reqPath -eq '/rdp') {

            $upgrade = [string]($req.headers['upgrade'])

            $wsKey = [string]($req.headers['sec-websocket-key'])

            if ($upgrade -ne 'websocket' -or -not $wsKey) {

                $b = [Text.Encoding]::UTF8.GetBytes('Expected WebSocket upgrade')

                Send-HttpResponse $stream 400 'text/plain; charset=utf-8' $b $null

                continue

            }

            if (-not (Test-BridgeOriginAllowed $origin $false)) {

                $b = [Text.Encoding]::UTF8.GetBytes('Origin not allowed')

                Send-HttpResponse $stream 403 'text/plain; charset=utf-8' $b $null

                continue

            }

            if ($script:RdpJobs.Count -ge 32) {

                $b = [Text.Encoding]::UTF8.GetBytes('Too many active RDP sessions')

                Send-HttpResponse $stream 503 'text/plain; charset=utf-8' $b $null

                continue

            }

            $sha1 = [System.Security.Cryptography.SHA1]::Create()

            try { $hash = $sha1.ComputeHash([Text.Encoding]::ASCII.GetBytes($wsKey + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11')) } finally { $sha1.Dispose() }

            $accept = [Convert]::ToBase64String($hash)

            $respHead = "HTTP/1.1 101 Switching Protocols`r`nUpgrade: websocket`r`nConnection: Upgrade`r`nSec-WebSocket-Accept: $accept`r`n`r`n"

            $headBytes = [Text.Encoding]::ASCII.GetBytes($respHead)

            $stream.Write($headBytes, 0, $headBytes.Length)

            $stream.Flush()

            $handedOff = $true

            Start-RdpProxySession $client $script:RdpWorkerCode

            continue

        }

        if ($req.path -eq '/api/rpc') {

            $cors = @{}

            if ($origin -and (Test-BridgeOriginAllowed $origin $true)) {

                $cors['Access-Control-Allow-Origin'] = $origin

                $cors['Access-Control-Allow-Headers'] = 'Content-Type, X-VBox-Token'

                $cors['Access-Control-Allow-Methods'] = 'POST, OPTIONS'

                $cors['Access-Control-Allow-Private-Network'] = 'true'

                $cors['Vary'] = 'Origin'

            }

            if ($req.method -eq 'OPTIONS') {

                Send-HttpResponse $stream 204 'application/json; charset=utf-8' ([byte[]]@()) $cors

                continue

            }

            if ($req.method -ne 'POST') {

                Send-HttpResponse $stream 405 'application/json; charset=utf-8' ([byte[]]@()) $cors

                continue

            }

            if (-not (Test-BridgeRequestAuthorized $req)) {

                $b = [Text.Encoding]::UTF8.GetBytes('{"ok":false,"unauthorized":true,"error":"未登录或登录会话已过期，请重新输入访问密码。"}')

                Send-HttpResponse $stream 401 'application/json; charset=utf-8' $b $cors

                continue

            }

            try {

                $bodyBytes = Read-HttpRequestBody $stream $req.contentLength 5242880

                $bodyText = [Text.Encoding]::UTF8.GetString($bodyBytes)

                $payload = $bodyText | ConvertFrom-Json

                $action = [string]$payload.action

                $result = Invoke-RpcAction $action $payload.params

                $respObj = [pscustomobject]@{ ok = $true; data = $result }

            } catch {

                $errMsg = $_.Exception.Message

                Write-Host "[$(Get-Date -Format 'HH:mm:ss')] RPC 错误: $errMsg" -ForegroundColor DarkYellow

                $respObj = [pscustomobject]@{ ok = $false; error = $errMsg }

            }

            $json = $respObj | ConvertTo-Json -Depth 10 -Compress

            $respBytes = [Text.Encoding]::UTF8.GetBytes($json)

            Send-HttpResponse $stream 200 'application/json; charset=utf-8' $respBytes $cors

        } elseif (($req.method -eq 'GET') -and ($reqPath -eq '/' -or $reqPath -eq '/index.html')) {

            $pageToken = Get-BridgeRequestToken $req

            if (Test-BridgeSessionToken $pageToken) {

                $html = [System.IO.File]::ReadAllText($htmlPath, [Text.Encoding]::UTF8)

                $meta = '<meta name="vbox-bridge-token" content="' + $pageToken + '">'

                $html = $html -replace '</head>', ($meta + '</head>')

                $htmlBytes = [Text.Encoding]::UTF8.GetBytes($html)

                Send-HttpResponse $stream 200 'text/html; charset=utf-8' $htmlBytes $null

            } else {

                $loginBytes = [Text.Encoding]::UTF8.GetBytes((Get-BridgeLoginHtml))

                Send-HttpResponse $stream 200 'text/html; charset=utf-8' $loginBytes $null

            }

        } else {

            $b = [Text.Encoding]::UTF8.GetBytes('Not Found')

            Send-HttpResponse $stream 404 'text/plain; charset=utf-8' $b $null

        }

    } catch {

        Write-Host "请求处理异常：$($_.Exception.Message)" -ForegroundColor DarkGray

    } finally {

        if (-not $handedOff) { try { $client.Close() } catch {} }

    }

}

