#!/bin/sh
set -eu
R=/var/tmp/zfs-accel/ztsroot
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
cp -a /var/tmp/zfs-accel/payload/modules/lib/modules/$KR $R/usr/lib/modules/
mkdir -p $R/usr/lib/modules/$KR/extra; cp /var/tmp/zfs-accel/payload/zfs-kcapi/*.ko $R/usr/lib/modules/$KR/extra/
/usr/sbin/depmod -b $R $KR
mkdir -p $R/zts; cp /var/tmp/zfs-accel/zts/zfs-accel.run $R/zts/
cp /var/tmp/zfs-accel/zts/pam/common-* $R/etc/pam.d/
cp /var/tmp/zfs-accel/zts/zts-init $R/zts-init; chmod 755 $R/zts-init
