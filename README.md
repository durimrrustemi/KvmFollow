# KvmFollow

Makes a Logitech mouse and a DDC/CI monitor follow the keyboard's Easy-Switch,
so one keyboard + mouse + monitor work as a software KVM between two computers.

The Easy-Switch keys never reach the computer, so the trigger is the keyboard's
Bluetooth link dropping. When the keyboard leaves a computer, KvmFollow on that
computer:

1. tells the mouse to jump to the other Easy-Switch channel (HID++ 2.0 feature `0x1814`), and
2. tells the monitor to change input (DDC/CI VCP code `0x60`).

Run one copy on each computer, each with its own config.

## Current setup

| Easy-Switch slot | Computer | Monitor input (Dell U2725QE) | App | Config |
|---|---|---|---|---|
| 1 | MacBook (Apple Silicon) | `0x19` USB-C / Thunderbolt | [`mac/`](mac/) | [`mac/config.ini`](mac/config.ini) |
| 2 | Windows laptop | `0x11` HDMI | [`KvmFollow.ps1`](KvmFollow.ps1) | [`config.ini`](config.ini) |

Devices: MX Mechanical Mini keyboard (`B367`), MX Master 3 mouse (`B023`), both over Bluetooth.
Pair both devices with the Mac on slot 1 and with the Windows laptop on slot 2.

## Windows

No build needed: `KvmFollow.ps1` compiles `KvmFollow.cs` inside PowerShell at start.

```powershell
.\KvmFollow.ps1               # start the tray app (or double-click "Start KvmFollow.cmd")
.\KvmFollow.ps1 --status      # devices, mouse channel, monitor input (changes nothing)
.\KvmFollow.ps1 --switch      # do the configured switch now
.\KvmFollow.ps1 --mouse 1     # send the mouse to Easy-Switch channel 1
.\KvmFollow.ps1 --input 0x19  # switch the monitor input
.\KvmFollow.ps1 --toggle      # PBP toggle
```

Autostart: tray icon → **Start with Windows**.

## macOS

Native Swift menu-bar app (keyboard icon). Needs the Xcode Command Line Tools.

```sh
mac/build.sh                  # builds mac/KvmFollow
mac/KvmFollow                 # start the menu-bar app
mac/KvmFollow --status        # same test commands as on Windows
```

- Allow **Input Monitoring** for `mac/KvmFollow` (System Settings → Privacy & Security),
  otherwise the mouse cannot be switched. Re-grant it after every rebuild.
- Autostart: menu-bar icon → **Start at login** (adds `~/Library/LaunchAgents/local.kvmfollow.plist`).
- DDC uses the Apple Silicon `IOAVService` API; Intel Macs are not supported.

## Config

Both apps read `config.ini` next to them and only at start, so restart after editing.

| Key | Meaning |
|---|---|
| `targetHost` | Easy-Switch channel (1-3) the mouse is sent to when the keyboard leaves |
| `monitorInput` | monitor input to switch to at the same time |
| `ownInput` | this computer's own monitor input (used by the PBP toggle) |
| `switchMouse` / `switchMonitor` | turn either half off |
| `pbpCheck` / `pbpCode` | leave the monitor alone while Picture-by-Picture is on |
| `toggleHotkey` / `pbpOnValue` | shortcut that toggles PBP on, or off + full screen on `ownInput` (assign to a mouse button in Logi Options+) |
| `pollMs` | how often the keyboard link is checked |

Each app logs to `KvmFollow.log` next to it.
