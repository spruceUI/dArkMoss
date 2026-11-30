#!/bin/bash
# dArkMoss: hand the boot off to spruce on TF2 instead of EmulationStation.
#
# spruce is the whole frontend and brings its own emulators from TF2, so the ES
# build is stripped out of every build_<unit>.sh. This installs a systemd
# service that, once the base system is up, mounts the spruce card (TF2) at
# /mnt/SDCARD and execs spruce's own runtime.sh.

echo -e "Wiring the spruce hand-off...\n\n"

# The TF2 mount helper and the launcher unit.
sudo cp scripts/spruce/mount-spruce.sh Arkbuild/usr/local/sbin/mount-spruce.sh
sudo chmod 0755 Arkbuild/usr/local/sbin/mount-spruce.sh

# Detaches fbcon from the panel so the console cannot show through between the
# frontend and a game. Run as an ExecStartPre of the unit below.
sudo cp scripts/spruce/console-blank.sh Arkbuild/usr/local/sbin/console-blank.sh
sudo chmod 0755 Arkbuild/usr/local/sbin/console-blank.sh
sudo cp scripts/spruce/spruce-launch.service Arkbuild/etc/systemd/system/spruce-launch.service
# At shutdown, ends what still holds the card before its mount stops: spruce-launch stops only
# runtime.sh, and a plain "systemctl reboot" skips spruce's own shutdown altogether.
sudo cp scripts/spruce/darkmoss-card-release.sh Arkbuild/usr/local/sbin/darkmoss-card-release.sh
sudo chmod 0755 Arkbuild/usr/local/sbin/darkmoss-card-release.sh
sudo cp scripts/spruce/darkmoss-card-release.service Arkbuild/etc/systemd/system/darkmoss-card-release.service
# Opt-in: units whose power-off stalls with fbcon unbound bind it again at the very end of the
# shutdown, from a system-shutdown hook, so nothing on screen changes before the power cut.
case "$UNIT" in
  g350)
    sudo mkdir -p Arkbuild/usr/lib/systemd/system-shutdown
    sudo cp scripts/spruce/fbcon-restore Arkbuild/usr/lib/systemd/system-shutdown/fbcon-restore
    sudo chmod 0755 Arkbuild/usr/lib/systemd/system-shutdown/fbcon-restore
    ;;
esac

# spruce expects the card at /mnt/SDCARD; mount-spruce.sh mounts TF2 there.
sudo mkdir -p Arkbuild/mnt/SDCARD

# EmulationStation is not built into dArkMoss, but mask it defensively so
# nothing can pull it in, and enable our launcher in its place.
sudo chroot Arkbuild/ bash -c "systemctl mask emulationstation.service 2>/dev/null; systemctl enable spruce-launch.service darkmoss-card-release.service"

# The spruce SSH account, baked into the image.
#
# Every other spruce device offers the same login - user "spruce", password
# "happygaming", root-equivalent - and the Network Settings screen prints
# exactly that. On the other platforms spruce fabricates it at boot by
# bind-mounting an augmented /etc/passwd and /etc/shadow over the base image's,
# because it does not own those images. Here it does, so create the account
# properly and delete the hack from RGB30.sh.
#
# Two things the bind-mount version could not fix from outside:
#
#   Debian's sshd defaults to PermitRootLogin prohibit-password, so a uid 0
#   account is refused a password login however correct the password is. The
#   failure surfaces as a plain pam_unix authentication failure, which sends
#   you looking at the hash rather than at the policy.
#
#   Its home was /storage, a JELOS path that does not exist on Debian, so even
#   a successful login landed on "Could not chdir to home directory".
echo -e "Creating the spruce SSH account...\n\n"

# bash -s reading a quoted heredoc, NOT bash -c '...'. A single-quoted -c string
# cannot contain an apostrophe: the "systemd's" in the comment below closed the
# quote early, the parser desynced, and the whole logging block further down was
# swallowed as quoted text and never ran - so darkmoss-debug shipped absent on
# RGB30 and Miniloong for weeks, silently, because this build has no set -e. A
# quoted heredoc passes the body to bash verbatim, apostrophes and all.
sudo chroot Arkbuild/ bash -s <<'SPRUCE_SSH'
    set -e

    if ! grep -q "^spruce:" /etc/passwd; then
        # uid 0 with its own name: root-equivalent, matching the rest of the
        # fleet, but distinguishable from root in the auth log.
        useradd -o -u 0 -g 0 -M -d /root -s /bin/bash spruce
    fi

    echo "spruce:happygaming" | chpasswd

    mkdir -p /etc/ssh/sshd_config.d
    cat > /etc/ssh/sshd_config.d/10-spruce.conf <<EOF
# spruce ships a documented root-equivalent login and the UI tells people to
# use it, so password auth for uid 0 has to be allowed. This is a handheld on
# a home network, not a server.
PermitRootLogin yes
PasswordAuthentication yes
EOF

    # Host keys at build time, so turning SSH on is never a first-run surprise.
    ssh-keygen -A >/dev/null 2>&1 || true

    # Debian 13 runs SSH socket-activated: ssh.socket listens and spawns
    # sshd@.service per connection. Do NOT enable ssh.service alongside it -
    # the two conflict, and the result is a socket that answers with a banner
    # and then resets the connection during key exchange, which reads like a
    # broken host key rather than a unit conflict. Learned the hard way.
    #
    # Nothing else to do here: spruce asks for the unit by the name this
    # platform reports from get_ssh_service_name, which is "ssh", so no alias
    # is needed and systemd's own arrangement is left alone. SSH stays off
    # until spruce turns it on from Network Settings, as dArkOS shipped it.
    systemctl disable ssh.service 2>/dev/null || true
    systemctl disable ssh.socket 2>/dev/null || true
SPRUCE_SSH

# --- logging ---------------------------------------------------------------
# Two layers, because they answer different questions.
#
# Always on: a persistent journal. Upstream deletes /var/log/journal in
# cleanup_filesystem.sh, so this device forgets everything at every reboot -
# which on a handheld we debug by pulling the card has cost whole sessions, the
# GBM/EGL hunt among them. Capped at 64M so it cannot eat the rootfs or thrash
# the card.
echo -e "Enabling the persistent journal...\n\n"
sudo mkdir -p Arkbuild/var/log/journal
sudo mkdir -p Arkbuild/etc/systemd/journald.conf.d
cat <<EOF | sudo tee Arkbuild/etc/systemd/journald.conf.d/10-darkmoss.conf >/dev/null
# dArkMoss: keep logs across reboots, but bounded. See darkmoss-debug.sh for
# getting them off the card without SSH.
[Journal]
Storage=persistent
SystemMaxUse=64M
SystemMaxFileSize=8M
SystemMaxFiles=8
EOF

# Opt in: export those logs to /boot as plain text. /boot is the FAT partition,
# so "turn on logging" is creating an empty file on the card from any PC and
# "read the logs" is opening /boot/logs on the same PC. Gated behind the flag
# because writing to /boot on a device with an unclean shutdown path is a real
# risk, and a dirty /boot does not boot.
sudo cp scripts/spruce/darkmoss-debug.sh Arkbuild/usr/local/sbin/darkmoss-debug.sh
sudo chmod 0755 Arkbuild/usr/local/sbin/darkmoss-debug.sh
sudo cp scripts/spruce/darkmoss-debug.service Arkbuild/etc/systemd/system/darkmoss-debug.service
# Enabled, but inert: the unit's ConditionPathExists means it does nothing at
# all until /boot/darkmoss-debug exists, and systemd re-checks every boot.
sudo chroot Arkbuild/ bash -c "systemctl enable darkmoss-debug.service"

# The user-facing README for this lives on the FAT partition and is written in
# finishing_touches(-rk3566).sh, the last place the boot partition is mounted.
# --- end logging -----------------------------------------------------------

# Stamp an identifier spruce's platform detection keys off. The rk3566 units
# share their cpuinfo signature (0xd05) with the Miyoo Flip and the rk3326 ones
# theirs (0xd04) with the GKD Pixel 2, so spruce reads os-release to tell them
# apart. spruce's helperFunctions.sh must match DARKMOSS in both cases;
# SPRUCE_PLATFORM below says which dArkMoss unit it is.
if ! grep -q '^OS_NAME=' Arkbuild/etc/os-release 2>/dev/null; then
  echo 'OS_NAME="DARKMOSS"' | sudo tee -a Arkbuild/etc/os-release >/dev/null
fi

# Declare the hardware for PortMaster. harbourmaster reads HW_DEVICE out of
# os-release and runs it through its pattern_to_device table. The match is
# exact, so the value has to be the plain model name, not the DT model string
# ("Powkiddy RGB30 aka wonderfully weird unit").
#
# rgb30: "powkiddy rgb30" maps to its rgb30 profile - 720x720, rk3566, 1GB,
# two sticks. Without it the device resolves to "unknown" and harbourmaster
# falls back to a 640x480 4:3 default on a 720x720 1:1 panel, which also drops
# the "rgb30" capability that port compatibility keys on. Verified live on
# hardware: with this set, device_info() returns rgb30 / (720,720) / rk3566.
#
# miniloong: harbourmaster has no Miniloong entry yet (checked 2026-09-07), so
# any value resolves to "unknown" today. The name is stamped anyway, in dArkOS's
# own wording, so that a future PortMaster profile matches without an image
# rebuild, and so spruce can read which rk3566 unit it is on.
case "$UNIT" in
  rgb30)     HW_DEVICE_NAME="Powkiddy RGB30" ;;
  miniloong) HW_DEVICE_NAME="Miniloong Pocket 1" ;;
  353m)      HW_DEVICE_NAME="Anbernic RG353M" ;;
  a10mini)   HW_DEVICE_NAME="A10 Mini" ;;
  g350)      HW_DEVICE_NAME="G350" ;;
  v10)       HW_DEVICE_NAME="Powkiddy V10" ;;
  rg351p)    HW_DEVICE_NAME="Anbernic RG351P" ;;
  xumini)    HW_DEVICE_NAME="XU Mini M" ;;
  e5plus)    HW_DEVICE_NAME="GameMT E5 Plus" ;;
  xu10)      HW_DEVICE_NAME="XU10" ;;
  *)         HW_DEVICE_NAME="" ;;
esac
if [ -n "$HW_DEVICE_NAME" ] && ! grep -q '^HW_DEVICE=' Arkbuild/etc/os-release 2>/dev/null; then
  echo "HW_DEVICE=\"$HW_DEVICE_NAME\"" | sudo tee -a Arkbuild/etc/os-release >/dev/null
fi

# The spruce platform name for this unit, so spruce needs no table of its own
# to map HW_DEVICE strings: a new unit is one line here and its platform files
# on the card.
case "$UNIT" in
  rgb30)     SPRUCE_PLATFORM_NAME="RGB30" ;;
  miniloong) SPRUCE_PLATFORM_NAME="Miniloong" ;;
  353m)      SPRUCE_PLATFORM_NAME="RG353M" ;;
  a10mini)   SPRUCE_PLATFORM_NAME="A10Mini" ;;
  g350)      SPRUCE_PLATFORM_NAME="G350" ;;
  v10)       SPRUCE_PLATFORM_NAME="V10" ;;
  rg351p)    SPRUCE_PLATFORM_NAME="RG351P" ;;
  xumini)    SPRUCE_PLATFORM_NAME="XUMiniM" ;;
  e5plus)    SPRUCE_PLATFORM_NAME="E5Plus" ;;
  xu10)      SPRUCE_PLATFORM_NAME="XU10" ;;
  *)         SPRUCE_PLATFORM_NAME="" ;;
esac
if [ -n "$SPRUCE_PLATFORM_NAME" ] && ! grep -q '^SPRUCE_PLATFORM=' Arkbuild/etc/os-release 2>/dev/null; then
  echo "SPRUCE_PLATFORM=\"$SPRUCE_PLATFORM_NAME\"" | sudo tee -a Arkbuild/etc/os-release >/dev/null
fi

# What spruce shows as the firmware version. The release tag when CI passes
# one (DARKMOSS_VERSION), the build date otherwise.
if ! grep -q '^OS_VERSION=' Arkbuild/etc/os-release 2>/dev/null; then
  echo "OS_VERSION=\"${DARKMOSS_VERSION:-$BUILD_DATE}\"" | sudo tee -a Arkbuild/etc/os-release >/dev/null
fi

# spruce names the device (Settings > Network Settings > Device name). No
# static /etc/hostname, which NetworkManager would put back and send with DHCP
# in its place; NetworkManager leaves the hostname alone; and libnss-myhostname
# resolves whatever name is current, so sudo does not complain about it.
sudo rm -f Arkbuild/etc/hostname
sudo mkdir -p Arkbuild/etc/NetworkManager/conf.d
printf '[main]\nhostname-mode=none\n' | sudo tee Arkbuild/etc/NetworkManager/conf.d/spruce-hostname.conf >/dev/null
if ! grep -q '^hosts:.*myhostname' Arkbuild/etc/nsswitch.conf; then
  sudo sed -i 's/^hosts:\(\s*\)files/hosts:\1files myhostname/' Arkbuild/etc/nsswitch.conf
fi

# Boot trims, measured with systemd-analyze blame on the V10 and Miniloong:
#   welcome-message  3.1-3.6 s, prints "Welcome to dArkOS" and sleeps
#   networking, NetworkManager-wait-online, wifi_importer: ifupdown has no
#     interfaces file, nothing waits for network-online, spruce owns WiFi setup
#   keyboard-setup   0.6 s, no keyboard on a handheld
#   wpa_supplicant (V10 and RG351P): no Wi-Fi chip (the RG351P takes only a USB
#     dongle); NM dbus-activates it if ever needed
sudo chroot Arkbuild/ bash -c "systemctl disable welcome-message networking wifi_importer NetworkManager-wait-online 2>/dev/null; systemctl mask keyboard-setup.service" || true
if [ "$UNIT" == "v10" ] || [ "$UNIT" == "rg351p" ]; then
  sudo chroot Arkbuild/ bash -c "systemctl disable wpa_supplicant 2>/dev/null" || true
fi
# RG351P: the pad is a USB HID device, "OpenSimHardware OSH PB Controller"
# (1209:3100), that also declares a keyboard collection (the kernel logs it as
# "USB HID v1.11 Keyboard"). systemd's input_id (257) sees its keyboard keys
# (LEFTCTRL, CAPSLOCK, NUMLOCK, INSERT...) and decides it is "a keyboard, not a
# joystick", so ID_INPUT_JOYSTICK is never set. RetroArch's udev joypad driver
# and SDL's joystick scan only open devices udev calls joysticks: the menus
# (which read the node directly) worked and every game had no controls. ArkOS's
# older udev had no such heuristic. Restore the joystick tag after input_id
# (60-input-id.rules) has run.
if [ "$UNIT" == "rg351p" ]; then
  cat <<'EOF' | sudo tee Arkbuild/etc/udev/rules.d/70-rg351p-joypad.rules >/dev/null
# dArkMoss: the RG351P's internal pad is a joystick, not a keyboard.
SUBSYSTEM=="input", ATTRS{idVendor}=="1209", ATTRS{idProduct}=="3100", ENV{ID_INPUT_JOYSTICK}="1", ENV{ID_INPUT_KEYBOARD}=""
ACTION=="add", SUBSYSTEM=="input", KERNEL=="event*", ATTRS{idVendor}=="1209", ATTRS{idProduct}=="3100", RUN+="/usr/local/bin/rg351p-norepeat $devnode"
EOF
  # The same keyboard collection makes hid-input set EV_REP, so a held button
  # also sends value-2 repeats (~33 ms) that scripts matching "key N" without a
  # value treat as fresh presses. Turn autorepeat off on the pad itself
  # (EVIOCSREP delay=0 period=0); the rule above re-runs it on every
  # re-enumeration, resume included. SDL/RetroArch/PyUI never need value 2.
  cat <<'EOF' | sudo tee Arkbuild/usr/local/bin/rg351p-norepeat >/dev/null
#!/usr/bin/python3 -I
# Disable kernel autorepeat (EVIOCSREP delay=0 period=0) on the RG351P pad; its HID keyboard collection makes hid-input set EV_REP.
import fcntl, struct, sys
with open(sys.argv[1], 'rb') as f:
    fcntl.ioctl(f, 0x40084503, struct.pack('II', 0, 0))
EOF
  sudo chmod 755 Arkbuild/usr/local/bin/rg351p-norepeat
  # Headphones: spktoggle.sh (@reboot cron) sets 'Playback Path' SPK_HP, then
  # restores the seeded /var/local/asound.state, whose SPK put the first boot
  # back to speaker only. Seed SPK_HP, the path spruce sets.
  sudo sed -i "/name 'Playback Path'/{n;s/value SPK$/value SPK_HP/}" Arkbuild/var/local/asound.state
  if ! grep -A1 "name 'Playback Path'" Arkbuild/var/local/asound.state | grep -q "value SPK_HP$"; then
    echo "setup_spruce_handoff: could not seed 'Playback Path' SPK_HP in asound.state" >&2
    exit 1
  fi
  # Wi-Fi (USB dongle only): power save off; it adds latency and drops
  # connections on these dongles.
  sudo mkdir -p Arkbuild/etc/NetworkManager/conf.d
  printf '[connection]\nwifi.powersave = 2\n' | sudo tee Arkbuild/etc/NetworkManager/conf.d/rg351p-wifi-powersave.conf >/dev/null
fi
# fstab: the 4.4 kernel has no compression levels, so "compress=zlib:1" made
# systemd-remount-fs fail on every boot; plain "zlib" is the same algorithm.
if [ "$CHIPSET" == "rk3326" ]; then
  sudo sed -i 's/compress=zlib:1/compress=zlib/' Arkbuild/etc/fstab
fi
