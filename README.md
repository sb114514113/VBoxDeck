# VBoxDeck for Windows

VBoxDeck 是面向 **Oracle VM VirtualBox 7.0.10 (r158379)** 的网页控制台与浏览器远程桌面方案。桥接程序运行在 Windows 宿主机上，浏览器通过本机或局域网访问。

---

# 中文说明

## 1. 主要功能

- 浏览器内真实 RDP 远程桌面，使用 IronRDP WebAssembly 客户端，通过桥接连接 VirtualBox VRDE/VRDP。
- 虚拟机启动、关闭、配置修改、快照、存储、网络和性能监控等管理功能。
- 文件和文件夹上传，支持拖放、目录结构、上传进度和同名自动编号。
- 手机/触屏支持触控板模式、触摸直点模式、本地光标和常用手势。
- 宿主机 COM 键鼠注入通道，用于绕开部分 VRDP 输入兼容问题。
- 强制网页访问密码、登录会话、HttpOnly Cookie、`X-VBox-Token` 和 RDP WebSocket 会话校验。
- 登录失败锁定、Windows 主机通知、网页安全公告和告警语音。
- NSIS EXE 安装器、卸载清理脚本、密码重置脚本和局域网防火墙脚本。

## 2. 安装与启动

### 2.1 使用 EXE 安装版

1. 运行 `VBoxDeck-Setup-r49.exe`。
2. 按向导选择安装目录并设置至少 6 位的网页访问密码。
3. 安装完成后，从桌面或开始菜单快捷方式启动 VBoxDeck。
4. 浏览器访问：

   ```text
   http://127.0.0.1:18888/
   ```

5. 输入安装时设置的密码登录。

密码以 PBKDF2 哈希形式保存在：

```text
C:\ProgramData\VBoxDeck\auth.json
```

安装器不保存明文密码。忘记密码时，可运行安装目录中的 `reset-password.cmd`，或重新运行安装器设置新密码；重置后需要重启桥接程序。

### 2.2 使用 ZIP 免安装版

1. 将压缩包完整解压到固定目录，例如 `C:\VBoxDeck\`。
2. 双击 `start-vbox-web.cmd`。该脚本默认启用局域网模式，监听 `0.0.0.0:18888`。
3. 首次启动时按窗口提示设置访问密码。
4. 只允许本机访问时，运行 `start-vbox-web-local.cmd`。
5. `start-vbox-web-lan.cmd` 是显式局域网入口，与默认启动脚本等价。

也可以通过命令设置密码：

```powershell
powershell -ExecutionPolicy Bypass -File .\vbox-bridge.ps1 -SetPassword
```

自动化部署可使用 `-PasswordFile <文件>` 或 `-Password <密码>`。命令行密码可能出现在进程参数或历史记录中，推荐优先使用安装向导或密码文件。

## 3. 局域网访问

1. 在 Windows 宿主机上右键以管理员身份运行一次 `allow-lan-firewall.cmd`，为 TCP `18888` 添加防火墙入站规则。
2. 启动桥接后，窗口会显示本机和各网卡的局域网地址，例如：

   ```text
   http://192.168.1.10:18888/
   ```

3. 手机或其他电脑连接同一局域网后，用浏览器打开该地址并输入访问密码。
4. 远程桌面 WebSocket 也通过同一个 `18888` 端口由桥接转发到 VRDE，不需要把 VRDE 端口直接暴露给局域网或公网。

可选启动参数：

- `-ListenAddress <IP>`：只绑定指定网卡地址。
- `-AllowedHosts <域名>`：增加允许的 Host 或域名。
- `-Port <端口>`：修改桥接端口，默认 `18888`。

> 安全建议：只在可信家庭或办公网络中使用，不要把 `18888` 直接映射到公网。访问密码不能替代防火墙、网络隔离和系统补丁。

## 4. VirtualBox 7.0.10 前置条件

1. 已安装 Oracle VM VirtualBox 7.0.10，版本 revision 为 158379。
2. 已安装版本完全匹配的 Extension Pack 7.0.10。VRDE/VRDP 服务端模块由 Extension Pack 提供。
3. 使用前先启动 VirtualBox 主程序，或在网页中点击启动 VirtualBox。
4. 客户端使用现代 Chrome、Edge 或其他支持 WebAssembly 和 DecompressionStream 的浏览器。

检查扩展包时，桥接按 7.0.10 输出格式识别：

```text
VRDE Module: VBoxVRDP
Usable: true
```

如确认扩展包已安装但检测异常，可在界面中临时勾选跳过 Extension Pack 检测。

## 5. 远程桌面

1. 确认 VirtualBox 主程序已启动。
2. 打开虚拟机的“远程桌面（真实 RDP）”面板。
3. 一般保持默认设置，点击“连接远程桌面”。
4. 默认 VRDE 端口为 `3390`；若端口被占用，桥接会尝试选择邻近空闲端口。
5. VRDE 认证类型支持：
   - `Null`：免二次 VRDE 认证，适合首次测试。
   - `External`：使用 Windows 主机账号和 VBoxAuth。
   - `Simple`：桥接生成 VBoxAuthSimple 用户和密码哈希。

桥接会自动处理 TLS 证书、VRDE 安全属性、运行中虚拟机重启 VRDE、关机虚拟机参数写入以及 headless 启动。运行中虚拟机的部分认证属性可能需要关机后才能完整写入，界面会明确提示。

### 5.1 画面、缩放和分辨率

- 首次连接以 `1280×720` 发起 RDP 显示请求，之后以 VRDE/IronRDP 实际回传帧缓冲为准。
- 远程画面在应用窗口内等比缩放，支持浏览器缩放、触屏捏合和自由拉伸窗口。
- 窗口尺寸稳定 1 秒后会自动按新尺寸重连；该功能始终开启，没有开关按钮。
- 如果客户机未安装匹配的 Guest Additions，客户机真实分辨率可能不会随 RDP 桌面尺寸改变，此时仍按真实帧缓冲等比显示。
- 页面显示实时 FPS。RDP/VRDE 按画面变化推帧，静止桌面 FPS 很低属于正常现象。

### 5.2 鼠标、键盘和触屏

- 电脑端点击画面获得焦点后可直接操作鼠标和键盘。
- 提供 `Ctrl+Alt+Del`、`Win`、`Alt+F4` 等快捷按钮。
- 手机端支持：
  - 触控板模式：滑动移动鼠标，轻点左键，双指轻点右键，长按拖动，双指滚动。
  - 触摸模式：手指位置直接映射为光标位置。
  - 本地光标：由网页立即绘制指针，减少远程光标延迟影响。
- 键鼠固定使用宿主机 COM 注入通道时，需要桥接与 VirtualBox 位于同一台 Windows 主机，且虚拟机处于运行状态。

### 5.3 mstsc 备用连接

页面可以显示和复制宿主机 IP、VRDE 端口，并下载不含密码的 `.rdp` 文件。使用 Windows 自带“远程桌面连接”打开该文件后，手动输入客户机账号密码即可。

## 6. 文件上传和监控

- 上传文件默认保存到：

  ```text
  D:\VBoxDeck-Uploads
  ```

  没有 D 盘时保存到当前用户目录下的 `VBoxDeck-Uploads`。

- 同名文件自动追加 `(1)`、`(2)` 等编号，不覆盖原文件。
- 上传目标是 Windows 宿主机目录，不会自动进入虚拟机，也不会自动挂载为磁盘或光盘。
- 监控页显示宿主机 CPU、内存、磁盘、网络、系统版本、运行时间，以及运行中虚拟机的真实指标。VirtualBox 未返回的数据显示为 `—`，不使用随机模拟数据。

## 7. 登录锁定、通知和语音

r49 的登录失败策略如下：

| 失败次数 | 锁定时间 | 其他动作 |
|---|---:|---|
| 第 1–8 次 | 10 秒 | 第 6–8 次同时触发主机通知 |
| 第 9 次 | 沿用升级锁定策略，默认 60 秒 | 主机通知 |
| 第 10 次及以上 | 默认 900 秒 | 主机通知、网页公告、主机播放告警语音 |

说明：

- 锁定期间提交的请求会直接返回 `429`，不会继续增加失败计数。
- 锁定到期后，下一次错误密码才会增加计数。
- 登录成功后失败计数清零。
- 第 10 次及以后，网页登录页会显示中英文安全公告并尝试播放 `alert-voice.wav`；浏览器拦截自动播放时，可点击手动播放按钮。
- Windows 主机通过默认播放器直接打开 `alert-voice.wav`；播放失败时回退到系统提示音。
- 告警语音仅为 VBoxDeck 自身安全提示，不代表任何政府机关、考试机构或学校。

相关参数：

```powershell
-LoginEarlyLockSeconds 10
-LoginEarlyLockMaxCount 8
-LoginLockSeconds 60
-LoginEscalatedLockSeconds 60
-LoginAudioLockSeconds 900
-LoginNotifyThreshold 6
-LoginAudioThreshold 10
```

## 8. 卸载

r35 及以后版本的卸载程序会：

- 停止仍在运行的 VBoxDeck 桥接进程。
- 删除 `VBoxDeck*` 防火墙规则。
- 删除程序文件、开始菜单和桌面快捷方式。
- 删除卸载注册表项。
- 默认删除 `C:\ProgramData\VBoxDeck`、桥接缓存和日志。

卸载时可选择是否删除上传目录。上传文件属于用户数据，该选项默认不勾选。卸载不会删除 VirtualBox 虚拟机、虚拟磁盘或虚拟机配置。

## 9. 常见问题

- **提示 VirtualBox 未启动**：先启动 `VirtualBox.exe`，或在网页中启动 VirtualBox。
- **提示 Extension Pack 不可用**：确认安装的是与 VirtualBox 完全相同的 7.0.10 r158379 扩展包。
- **能看到画面但无法操作键鼠**：确认虚拟机正在运行、COM 注入权限正常，并查看桥接日志。
- **远程桌面很快断开**：避免在已连接时重复保存 VRDE 配置；手动重启 VRDE 会断开当前会话。
- **手机无法访问**：确认手机和 Windows 主机在同一局域网，防火墙已放行 `18888`，桥接使用局域网模式启动。
- **网页没有声音**：浏览器可能拦截自动播放，点击登录页的播放按钮；Windows 主机还需要正确关联 WAV 默认播放器。

主要日志位置：

```text
C:\ProgramData\VBoxWebBridge\bridge-rdp.log
C:\ProgramData\VBoxDeck\logs\
```

## 10. 源码文件

| 文件 | 说明 |
|---|---|
| `vbox-bridge.ps1` | PowerShell 本地桥接、HTTP 服务、鉴权、锁定、VRDE/RDP 代理和 VirtualBox 控制 |
| `virtualbox-console.html` | 网页控制台、登录页、远程桌面和全部前端逻辑 |
| `installer.nsi` | NSIS Windows 安装器脚本 |
| `uninstall-cleanup.ps1` | 卸载清理脚本 |
| `reset-password.cmd` | Windows 密码重置入口 |
| `start-vbox-web.cmd` | 默认局域网启动脚本 |
| `start-vbox-web-lan.cmd` | 显式局域网启动脚本 |
| `start-vbox-web-local.cmd` | 仅本机访问启动脚本 |
| `allow-lan-firewall.cmd` | 添加防火墙入站规则 |
| `alert-voice.wav` | 登录安全告警语音 |
| `alert-voice-script.txt` | 告警语音中英文案原文 |
| `IronRDP-LICENSE.txt` | IronRDP MIT 许可证 |

## 11. 验证范围和限制

发布前已在 Linux 测试环境完成：

- PowerShell Parser 语法检查。
- 登录页和主页面 JavaScript `node --check`。
- 未登录访问、错误密码、登录会话、RPC/上传鉴权测试。
- 第 1–8 次短锁定参数和第 9 次升级锁定的 HTTP 序列测试。
- 网页公告、音频资源和登录页前端测试。
- NSIS 安装器交叉编译。

以下项目仍需在真实 Windows 主机验证：

- NSIS 安装、UAC、卸载和文件占用处理。
- Windows 防火墙、ProgramData 权限和 `msg.exe`/Toast 通知。
- 默认 WAV 播放器和浏览器自动播放策略。
- 真实 VirtualBox COM、VRDE、Guest Additions、分辨率同步和 RDP 输入。
- 大文件上传、真实虚拟机指标和局域网手机访问。

---


# English Documentation

## 1. Overview

VBoxDeck is a web console and browser-based remote desktop solution for **Oracle VM VirtualBox 7.0.10 (r158379)**. The PowerShell bridge runs on the Windows host and serves the browser interface over localhost or the local network.

Key features:

- Real in-browser RDP display through IronRDP WebAssembly and a WebSocket-to-VRDE bridge.
- Virtual machine power control, configuration, storage, network, snapshots, and monitoring.
- File and folder uploads with drag-and-drop, directory structure, progress, and automatic filename numbering.
- Touchpad and direct-touch modes, local cursor rendering, and mobile gestures.
- Optional host-side COM keyboard/mouse injection.
- Mandatory web access password, session cookies, CSRF-style token checks, and RDP WebSocket authentication.
- Login lockout, Windows host notifications, web announcements, and alert audio.
- NSIS installer, uninstall cleanup, password reset, and firewall helper scripts.

## 2. Installation and Startup

### 2.1 EXE installer

1. Run `VBoxDeck-Setup-r49.exe`.
2. Choose an installation directory and set a web password with at least 6 characters.
3. Start VBoxDeck from the desktop or Start Menu shortcut.
4. Open:

   ```text
   http://127.0.0.1:18888/
   ```

5. Sign in with the password set during installation.

The password is stored as a PBKDF2 hash in:

```text
C:\ProgramData\VBoxDeck\auth.json
```

The installer never stores the plaintext password. If the password is lost, run `reset-password.cmd` from the installation directory or run the installer again, then restart the bridge.

### 2.2 Portable ZIP package

1. Extract the ZIP to a permanent directory such as `C:\VBoxDeck\`.
2. Run `start-vbox-web.cmd`. This starts LAN mode and listens on `0.0.0.0:18888`.
3. Set the password when prompted on first launch.
4. Use `start-vbox-web-local.cmd` for localhost-only access.
5. `start-vbox-web-lan.cmd` is an explicit LAN entry point equivalent to the default script.

You can also set the password from PowerShell:

```powershell
powershell -ExecutionPolicy Bypass -File .\vbox-bridge.ps1 -SetPassword
```

For automation, use `-PasswordFile <file>` or `-Password <password>`. Command-line passwords may appear in process arguments or shell history, so the installer or a password file is preferred.

## 3. LAN Access

1. Right-click `allow-lan-firewall.cmd` and run it as administrator once to allow inbound TCP port `18888`.
2. After startup, the bridge prints localhost and LAN URLs such as:

   ```text
   http://192.168.1.10:18888/
   ```

3. Open that URL from another computer or phone on the same network and sign in.
4. The RDP WebSocket also uses port `18888`; the bridge forwards it to VRDE internally. The VRDE port does not need to be exposed directly.

Optional parameters:

- `-ListenAddress <IP>`: bind to one network interface.
- `-AllowedHosts <domain>`: allow an additional Host header or domain.
- `-Port <port>`: change the default port `18888`.

> Security notice: use VBoxDeck only on a trusted home or office network. Do not expose port `18888` directly to the public Internet. A password does not replace firewall rules, network isolation, or system updates.

## 4. VirtualBox Requirements

1. Install Oracle VM VirtualBox 7.0.10, revision 158379.
2. Install the matching VirtualBox Extension Pack 7.0.10. The VRDE/VRDP server module is provided by the Extension Pack.
3. Start the VirtualBox manager before using control features, or start it from the web interface.
4. Use a current version of Chrome, Edge, or another browser supporting WebAssembly and DecompressionStream.

For VirtualBox 7.0.10, the bridge checks for:

```text
VRDE Module: VBoxVRDP
Usable: true
```

If the Extension Pack is installed but detection fails, you can temporarily enable the option to skip the Extension Pack check.

## 5. Remote Desktop

1. Make sure VirtualBox is running.
2. Open the VM’s remote desktop panel.
3. Keep the default settings and click **Connect Remote Desktop**.
4. The default VRDE port is `3390`. If it is occupied, the bridge selects a nearby free port.
5. Supported VRDE authentication modes:
   - `Null`: no second VRDE credential; convenient for initial testing.
   - `External`: Windows host accounts through VBoxAuth.
   - `Simple`: VBoxAuthSimple users and password hashes generated by the bridge.

The bridge handles TLS certificates, VRDE security properties, VRDE restart for running VMs, offline `modifyvm` settings, and headless startup. Some authentication properties cannot be changed while a VM is running and may require a shutdown.

### 5.1 Display, scaling, and resolution

- The first RDP request uses `1280×720`; later dimensions follow the actual framebuffer returned by VRDE/IronRDP.
- The remote image scales proportionally inside the application window. Browser zoom, pinch-to-zoom, and window resizing are supported.
- One second after the display size becomes stable, the client automatically reconnects at the new size. This behavior is always enabled and has no toggle.
- Without matching Guest Additions, the guest resolution may not follow the RDP desktop size; the framebuffer is still scaled proportionally.
- The page displays the actual rendered FPS. Low FPS on a static desktop is normal because RDP/VRDE transmits screen updates on demand.

### 5.2 Input and touch

- On desktop, click inside the remote screen to focus it, then use the mouse and keyboard.
- Buttons are provided for `Ctrl+Alt+Del`, `Win`, and `Alt+F4`.
- Mobile gestures:
  - Trackpad mode: drag to move, tap for left click, two-finger tap for right click, long-press drag for left-button dragging, and two-finger scroll.
  - Touch mode: map the touched position directly to the cursor.
  - Local cursor: render the pointer immediately in the web page to reduce remote cursor lag.
- Host COM injection requires the bridge and VirtualBox to be on the same Windows host and the VM to be running.

### 5.3 Native mstsc fallback

The page can display and copy the host IP and VRDE port and download an `.rdp` file without a password. Open the file with Windows Remote Desktop Connection and enter the guest credentials manually.

## 6. Uploads and Monitoring

- Uploads are saved by default to:

  ```text
  D:\VBoxDeck-Uploads
  ```

  If drive D: does not exist, the bridge uses `VBoxDeck-Uploads` in the current user profile.

- Existing filenames receive `(1)`, `(2)`, and later suffixes instead of being overwritten.
- Files are uploaded to the Windows host. They are not automatically copied into the guest or mounted as a disk or ISO.
- The monitoring page shows real host CPU, memory, disk, network, OS, and uptime data, plus metrics for running VMs. Unavailable VirtualBox metrics are shown as `—`; random values are never used.

## 7. Login Lockout, Notifications, and Voice

The r49 lockout policy is:

| Failed attempts | Lock duration | Additional action |
|---|---:|---|
| Attempts 1–8 | 10 seconds | Attempts 6–8 also trigger a host notification |
| Attempt 9 | Escalated lockout, 60 seconds by default | Host notification |
| Attempts 10 and above | 900 seconds by default | Host notification, web announcement, and host voice playback |

Notes:

- Requests made while locked return HTTP `429` and do not increase the failure count.
- After the lock expires, the next incorrect password advances the count.
- A successful login clears the failure count.
- From attempt 10 onward, the login page displays a bilingual announcement and attempts to play `alert-voice.wav`. If the browser blocks autoplay, use the manual play button.
- The Windows host opens `alert-voice.wav` with the default player. If playback fails, it falls back to a system sound.
- The alert is only a VBoxDeck security notice. It does not represent a government agency, school, or examination authority.

Related parameters:

```powershell
-LoginEarlyLockSeconds 10
-LoginEarlyLockMaxCount 8
-LoginLockSeconds 60
-LoginEscalatedLockSeconds 60
-LoginAudioLockSeconds 900
-LoginNotifyThreshold 6
-LoginAudioThreshold 10
```

## 8. Uninstall

The uninstaller introduced in r35:

- Stops running VBoxDeck bridge processes.
- Removes `VBoxDeck*` firewall rules.
- Removes program files, shortcuts, and the uninstall registry entry.
- Removes `C:\ProgramData\VBoxDeck`, bridge caches, and logs by default.

The upload directory can optionally be deleted. It is not selected by default because it contains user data. Uninstalling VBoxDeck does not delete VirtualBox virtual machines, virtual disks, or VM configurations.

## 9. Troubleshooting

- **VirtualBox is not running**: start `VirtualBox.exe` or start it from the web page.
- **Extension Pack error**: install the exact Extension Pack for VirtualBox 7.0.10 r158379.
- **Video works but input does not**: verify that the VM is running, COM permissions are correct, and inspect the bridge log.
- **Remote desktop disconnects quickly**: avoid saving VRDE settings repeatedly while connected; manually restarting VRDE disconnects the current session.
- **Mobile access fails**: verify the phone and Windows host are on the same LAN, port `18888` is allowed by the firewall, and LAN startup mode is used.
- **No web audio**: the browser may block autoplay; click the play button. Windows also needs a valid default association for WAV files.

Log locations:

```text
C:\ProgramData\VBoxWebBridge\bridge-rdp.log
C:\ProgramData\VBoxDeck\logs\
```

## 10. Source Files

| File | Purpose |
|---|---|
| `vbox-bridge.ps1` | PowerShell bridge, HTTP server, authentication, lockout, VRDE/RDP proxy, and VirtualBox control |
| `virtualbox-console.html` | Web console, login page, remote desktop UI, and frontend logic |
| `installer.nsi` | NSIS Windows installer script |
| `uninstall-cleanup.ps1` | Uninstall cleanup script |
| `reset-password.cmd` | Windows password reset entry point |
| `start-vbox-web.cmd` | Default LAN startup script |
| `start-vbox-web-lan.cmd` | Explicit LAN startup script |
| `start-vbox-web-local.cmd` | Localhost-only startup script |
| `allow-lan-firewall.cmd` | Adds the inbound firewall rule |
| `alert-voice.wav` | Login security alert audio |
| `alert-voice-script.txt` | Chinese/English alert script text |
| `IronRDP-LICENSE.txt` | IronRDP MIT license |

## 11. Verification and Limitations

The following checks were performed in a Linux test environment:

- PowerShell Parser validation.
- `node --check` for login and main-page JavaScript.
- Unauthenticated access, wrong passwords, session login, RPC, and upload authorization tests.
- HTTP lockout sequence tests for attempts 1–8 and the escalated ninth attempt using shortened test durations.
- Web announcement, audio resource, and login-page frontend tests.
- NSIS installer cross-compilation.

The following still require verification on a real Windows host:

- NSIS installation, UAC, uninstallation, and locked-file handling.
- Windows Firewall, ProgramData permissions, `msg.exe`, and toast notifications.
- Default WAV playback and browser autoplay behavior.
- Real VirtualBox COM, VRDE, Guest Additions, resolution synchronization, and RDP input.
- Large uploads, real VM metrics, and LAN access from physical phones.

> （注：部分内容由豆包 AI 生成）
