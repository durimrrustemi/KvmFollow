# KvmFollow for macOS

Mac twin of the Windows `KvmFollow.ps1`. Easy-Switch slot 1 = this Mac (USB-C, input 0x19),
slot 2 = Windows laptop (HDMI, input 0x11). Settings live in `config.ini` next to the binary.

    ./build.sh                 build (Xcode Command Line Tools)
    ./KvmFollow                start the menu-bar app (keyboard icon)
    ./KvmFollow --status       show devices, mouse channel and monitor input (changes nothing)
    ./KvmFollow --switch       do the configured switch now
    ./KvmFollow --mouse 2      send the mouse to Easy-Switch channel 2
    ./KvmFollow --input 0x11   switch the monitor input
    ./KvmFollow --toggle       PBP toggle

First run: allow **Input Monitoring** for KvmFollow (System Settings > Privacy & Security),
otherwise the mouse cannot be told to switch. Rebuilding may require re-granting it.
"Start at login" in the menu adds a LaunchAgent (`~/Library/LaunchAgents/local.kvmfollow.plist`).
