#!/bin/sh
# Populate the ZTS rootfs for the NEON runs. Make the rootfs first (as root, on the build host):
#   mmdebstrap --mode=root --variant=extract --architectures=arm64 --components=main,contrib \
#     --include='?essential' --include='zfs-test,zfsutils-linux,ksh,sudo,util-linux,procps,python3,bc,e2fsprogs,parted,gdisk,acl,attr,kmod,openssl,xxd,fio,lsscsi,file,net-tools,iproute2,libpam-modules,mawk,mount,cpio,jq,pax,iputils-ping,rsync,openssh-client,bsdextrautils,xxhash,cryptsetup-bin,passwd,xfsprogs,pamtester,sysstat,busybox,libcurl4t64' \
#     sid zts-root.tar http://deb.debian.org/debian ; tar -C zts-root -xf zts-root.tar
# then this script, then: qemu-aarch64-static -L zts-root zts-root/usr/sbin/ldconfig -r zts-root
#   truncate -s 16G zts-root.img; mkfs.ext4 -q -F -L ztsroot -d zts-root zts-root.img
# Test VM only: PAM permits everything (sudo for the zts user without a password).
set -eu
R=/var/tmp/zfs-accel/neon/zts-root
KR=7.3.8-qnap-ts932px+
cp $R/usr/share/base-passwd/passwd.master $R/etc/passwd
cp $R/usr/share/base-passwd/group.master $R/etc/group
echo 'zts:x:1000:1000:zts:/home/zts:/bin/bash' >> $R/etc/passwd
echo 'zts:x:1000:' >> $R/etc/group
awk -F: '{print $1":*:20000:0:99999:7:::"}' $R/etc/passwd > $R/etc/shadow; chmod 640 $R/etc/shadow
awk -F: '{print $1":*::"}' $R/etc/group > $R/etc/gshadow
mkdir -p $R/home/zts && chown 1000:1000 $R/home/zts
printf 'zts ALL=(ALL) NOPASSWD: ALL\nDefaults !requiretty\n' > $R/etc/sudoers.d/zts; chmod 440 $R/etc/sudoers.d/zts
ln -sf ksh93 $R/usr/bin/ksh; ln -sf mawk $R/usr/bin/awk
echo zts-vm > $R/etc/hostname; printf '127.0.0.1 localhost zts-vm\n' > $R/etc/hosts
mkdir -p $R/usr/lib/modules
cp -a /var/tmp/zfs-accel/neon/kmods/lib/modules/$KR $R/usr/lib/modules/
mkdir -p $R/usr/lib/modules/$KR/extra; cp /var/tmp/zfs-accel/neon/zmods/modules/*.ko $R/usr/lib/modules/$KR/extra/
/usr/sbin/depmod -b $R $KR
for t in account auth password; do echo "$t sufficient pam_permit.so" > $R/etc/pam.d/common-$t; done
for f in session session-noninteractive; do echo "session optional pam_permit.so" > $R/etc/pam.d/common-$f; done
mkdir -p $R/neon/zfs-neon $R/neon/zfs-noneon
cp /var/tmp/zfs-accel/neon/zmods/modules/*.ko $R/neon/zfs-neon/
cp /var/tmp/zfs-accel/neon/zmods/modules-noneon/*.ko $R/neon/zfs-noneon/
cp /var/tmp/zfs-accel/neon/t/neon-init /var/tmp/zfs-accel/neon/t/neon.run $R/neon/; chmod 755 $R/neon/neon-init
