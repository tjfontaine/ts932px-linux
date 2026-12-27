# ts-lib.sh: shell functions shared by the TS-932PX initramfs init and the image's ts-init
# (busybox sh). Sourced, not run. Callers set LOG (the boot log, /run/boot.log).

say() { echo "[${TS_WHO:-init} $(cut -d' ' -f1 /proc/uptime)] $*" | tee -a "${LOG:-/dev/null}" > /dev/kmsg; }

# Network: several ports share one subnet, so answer ARP only for the port's own address and use it
# as the ARP source (the gateway logged an IP conflict in a18 otherwise). DHCP on every port that
# gets a carrier; ports and carrier are re-checked for 60 s (a NIC can appear or link up late).
# Physical ports only (a /sys/class/net/<n>/device link): Docker's bridges and veths appear inside
# that window when apps start at boot, and a DHCP client there flushed the bridge's address, so
# published ports stopped answering (m14 trial, 2026-12-12).
net_sysctls() {
  for f in all default; do
    echo 1 > /proc/sys/net/ipv4/conf/$f/arp_ignore
    echo 2 > /proc/sys/net/ipv4/conf/$f/arp_announce
  done
  for n in /sys/class/net/*; do
    n=${n##*/}; [ "$n" = lo ] || ip link set "$n" up 2>/dev/null
  done
  ip link set lo up
}
netup() {
  t=0
  while [ $t -lt 60 ]; do
    for n in /sys/class/net/*; do
      n=${n##*/}; [ "$n" = lo ] && continue
      [ -e /sys/class/net/$n/device ] || continue
      [ -e /run/dhcp.$n ] && continue
      ip link set "$n" up 2>/dev/null
      if [ "$(cat /sys/class/net/$n/carrier 2>/dev/null)" = 1 ]; then
        # in the background: udhcpc -b only detaches after its first round (up to 30 s), and one port
        # without a DHCP answer must not hold up the others (a28: eth3 waited 30 s behind a dead eth1)
        udhcpc -i "$n" -b -t 10 -T 3 -s /etc/udhcpc.script -x hostname:ts932px-linux -p /run/udhcpc.$n.pid >/dev/null 2>&1 &
        touch /run/dhcp.$n; say "dhcp started on $n ($(cat /sys/class/net/$n/speed 2>/dev/null) Mb/s) at ${t}s"
      fi
    done
    sleep 2; t=$((t + 2))
  done
  for n in /sys/class/net/*; do n=${n##*/}; [ -e /sys/class/net/$n/device ] || continue; [ -e /run/dhcp.$n ] || say "no carrier on $n after 60 s"; done
}

# net_macs [file]: set ports' MAC addresses from a local file (default /var/lib/ts932px/macs on
# ts-state; never in git), one "<pci-address> <mac>" per line, e.g. "0000:00:02.0 xx:xx:...".
# Why: the SoC's al_eth ports take their MAC from controller registers. QTS programs QNAP's own
# addresses there, so a boot through QTS (hook, kexec) inherits them; a native boot through stage-1
# gets U-Boot's env addresses instead (12-11), and DHCP then hands out a different lease. A port
# whose address changes loses its DHCP client and its /run/dhcp.<port> mark, so netup starts DHCP
# on it again with the right address. Addresses are not logged.
net_macs() {
  _f=${1:-/var/lib/ts932px/macs}
  [ -s "$_f" ] || return 0
  while read -r _pci _mac _rest; do
    case $_pci in ''|'#'*) continue ;; esac
    _n=
    for _d in /sys/class/net/*; do
      [ "$(basename "$(readlink -f "$_d/device" 2>/dev/null)")" = "$_pci" ] && _n=${_d##*/}
    done
    [ -n "$_n" ] || { say "mac: no port at $_pci"; continue; }
    [ "$(cat /sys/class/net/$_n/address)" = "$_mac" ] && continue
    [ -s /run/udhcpc.$_n.pid ] && kill "$(cat /run/udhcpc.$_n.pid)" 2>/dev/null
    ip addr flush dev "$_n" 2>/dev/null
    ip link set "$_n" down
    if ip link set "$_n" address "$_mac"; then say "mac: $_n ($_pci) set from $_f"
    else say "mac: $_n ($_pci): could not set the address from $_f"; fi
    ip link set "$_n" up
    rm -f /run/dhcp.$_n
  done < "$_f"
}

# sata_up: the disk-free rescue (initramfs init, rescue mode) loads no SATA driver at boot; tools that
# need the disks (ts-reinstall) call this first: insmod the initramfs's SATA modules as init's
# satamods does (legacy INTx, command-line module parameters), then wait up to 60 s for ts-boot.
sata_up() {
  [ -n "$(partbyname ts-boot)" ] && return 0
  for _m in libahci ahci_alpine ahci; do
    [ -f /lib/modules/$_m.ko ] || continue
    grep -q "^$_m " /proc/modules && continue
    case $_m in ahci_alpine) _a="use_msix=0" ;; *) _a= ;; esac
    _a="$_a $(tr ' ' '\n' < /proc/cmdline | sed -n "s/^$_m\.\([a-z_]*=[^ ]*\)$/\1/p" | tr '\n' ' ')"
    insmod /lib/modules/$_m.ko $_a 2>/dev/null && say "sata_up: insmod $_m $_a"
  done
  _i=0; while [ $_i -lt 30 ] && [ -z "$(partbyname ts-boot)" ]; do sleep 2; _i=$((_i + 1)); done
  [ -n "$(partbyname ts-boot)" ]
}

# partbyname <GPT partition name>: print /dev/<part> if exactly one partition has that name.
partbyname() {
  _hits=
  for u in /sys/class/block/*/uevent; do
    grep -qx "PARTNAME=$1" "$u" 2>/dev/null || continue
    _d=$(sed -n 's/^DEVNAME=//p' "$u"); _hits="$_hits /dev/$_d"
  done
  set -- $_hits
  [ $# = 1 ] && echo "$1"
}

# Disk logger. Kernel log copies go to the log disk (the freed SSD partition named by GUID below):
# 1 MiB slots at 512 MiB, every 10 s; the boot counter at 576 MiB; ramoops from the previous kernel
# is copied once per boot to 600 MiB + 4 MiB x slot. Every disk read has a timeout; if one still
# hangs, only this job stops. The slot chosen at boot is kept in /run/logslot, so the logger of the
# switched root (/run moves with it) carries on in the same slot. /run/disklog.pause pauses writes.
LOG_GUID_HEX=8c9e3dc9214f244386bbff1171047550   # C93D9E8C-4F21-4324-86BB-FF1171047550
LOG_OFFSET_MIB=512                               # slots 512..575, boot counter 576, pstore copies 600..855 MiB
disklog() {
  LOGDEV=; slot=; b=
  if [ -s /run/logslot ] && [ -s /run/logdev ]; then
    read -r LOGDEV < /run/logdev; read -r slot b < /run/logslot
    say "log disk: $LOGDEV, carrying on in slot $slot (boot $b)"
  else
    i=0
    while [ $i -lt 150 ] && [ -z "$LOGDEV" ]; do
      for d in /sys/block/sd*; do
        d=${d##*/}
        [ -b /dev/$d ] || continue
        l=$(timeout 10 dd if=/dev/$d bs=512 skip=2 count=32 2>/dev/null | hexdump -v -e '16/1 "%02x" "\n"' \
            | grep -n "^$LOG_GUID_HEX\$" | head -1 | cut -d: -f1)
        [ -n "$l" ] || continue
        n=$(( (l - 1) / 8 + 1 ))
        [ -b /dev/$d$n ] && { LOGDEV=/dev/$d$n; break; }
      done
      [ -n "$LOGDEV" ] || { sleep 2; i=$((i + 1)); }
    done
    if [ -z "$LOGDEV" ]; then say "log disk: not found after 300 s"; return; fi
    say "log disk: $LOGDEV (offset ${LOG_OFFSET_MIB} MiB)"
    echo "$LOGDEV" > /run/logdev

    # A fresh slot per boot: the boot counter lives at 512 + 64 MiB.
    b=$(timeout 10 dd if=$LOGDEV bs=1048576 skip=$((LOG_OFFSET_MIB + 64)) count=1 2>/dev/null | head -c 32 | sed -n 's/^BOOTCOUNT \([0-9]*\).*/\1/p')
    b=$(( ${b:-0} + 1 ))
    printf 'BOOTCOUNT %d\n' $b | timeout 10 dd of=$LOGDEV bs=1048576 seek=$((LOG_OFFSET_MIB + 64)) conv=notrunc,fsync 2>/dev/null
    slot=$(( (b - 1) % 64 ))
    echo "$slot $b" > /run/logslot
    say "boot count $b, log slot $slot"

    # Ramoops from the previous kernel (QTS's last words before the jump, or ours after a reset).
    if ls /sys/fs/pstore/* >/dev/null 2>&1; then
      { echo "TS932PX-PSTORE v1 slot=$slot uptime=$(cut -d' ' -f1 /proc/uptime)"
        for f in /sys/fs/pstore/*; do echo "=== $f"; cat "$f"; done; echo "--- end ---"; } | head -c 4190000 > /run/pstore.txt
      head -c 4194304 /dev/zero > /run/pstorebuf; dd if=/run/pstore.txt of=/run/pstorebuf conv=notrunc 2>/dev/null
      timeout 20 dd if=/run/pstorebuf of=$LOGDEV bs=1048576 count=4 seek=$((600 + 4 * slot)) conv=notrunc,fsync 2>/dev/null
      rm -f /run/pstorebuf
      say "pstore: saved $(ls /sys/fs/pstore | wc -l) records ($(ls /sys/fs/pstore | tr '\n' ' '))"
    else
      say "pstore: nothing from the previous kernel"
    fi
  fi

  while :; do
    if [ ! -e /run/disklog.pause ]; then
      { echo "TS932PX-LOG v1 slot=$slot boot=$b uptime=$(cut -d' ' -f1 /proc/uptime) kernel=$(uname -r) root=$(cat /run/ts-slot 2>/dev/null || echo initramfs)"
        dmesg; echo "--- init log ---"; cat $LOG; echo "--- ip ---"; ip -4 addr 2>&1
        echo "--- end ---"; } | head -c 1040000 > /run/snap
      head -c 1048576 /dev/zero > /run/slotbuf
      dd if=/run/snap of=/run/slotbuf conv=notrunc 2>/dev/null
      timeout 20 dd if=/run/slotbuf of=$LOGDEV bs=1048576 count=1 seek=$((LOG_OFFSET_MIB + slot)) conv=notrunc,fsync 2>/dev/null
    fi
    sleep 10
  done
}

# netcon <dev> <ip> <mac> <port>: send kernel messages to a UDP listener (netconsole, configfs
# target "ts"), so the log up to a panic or a watchdog reset reaches another host. The parameters
# come from ts-state (/var/lib/ts932px/netconsole: one line "dev ip mac port") or, in the kdump
# capture kernel, from ts.netcon=dev,ip,mac,port: never from the image (no addresses in git).
netcon() {
  [ $# = 4 ] || return 1
  grep -q ' /sys/kernel/config ' /proc/mounts || mount -t configfs configfs /sys/kernel/config 2>/dev/null
  t=/sys/kernel/config/netconsole/ts
  [ -d /sys/kernel/config/netconsole ] || { say "netconsole: not in this kernel"; return 1; }
  [ -d $t ] && echo 0 > $t/enabled 2>/dev/null
  mkdir -p $t 2>/dev/null
  echo "$1" > $t/dev_name && echo "$2" > $t/remote_ip && echo "$3" > $t/remote_mac &&
    echo "$4" > $t/remote_port && echo 1 > $t/enabled 2>/dev/null &&
    { say "netconsole: kernel log to UDP port $4 via $1"; return 0; }
  say "netconsole: could not enable (is $1 up?)"; return 1
}
