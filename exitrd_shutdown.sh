#!/bin/sh

# exec > /dev/console 2>&1
# /bin/mount -o remount,x-initrd.mount /var

cd /run/initramfs
# lz4cat /boot/exitrd |cpio -idm
unmkinitramfs /boot/initrd.img-$(uname -r) /run/initramfs
[ -d main ] && mv main/* ./

cat << 'EOF' > /run/initramfs/shutdown
#!/bin/sh
ACTION="$1"
exec > /dev/console 2>&1

echo "[EXITRD] Switched to exitrd!"

# 1. 递归把 oldroot 彻底解挂
# mount_real --make-rprivate /oldroot
umount /oldroot/usr
mount -o move /oldroot/run/initramfs/dataroot /dataroot
mount -o move /oldroot/run /run
mount -o move /oldroot/sys /sys
mount -o move /oldroot/dev /dev
mount -o move /oldroot/proc /proc
umount /oldroot

# 2. 断开 NBD 与底层 NTFS
# nbd-client -d /dev/nbd0
vdpa dev del vduse-disk0

#!/bin/bash

QEMU_STORAGE_DAEMON_PID=$(cat /run/initramfs/qemu-storage-daemon.pid 2>/dev/null)

kill -SIGTERM "$QEMU_STORAGE_DAEMON_PID"

retries=10
while [ "$retries" -gt 0 ] && [ -d "/proc/${QEMU_STORAGE_DAEMON_PID}" ]; do
    echo "Waiting for device vda..."
    sleep 1
    retries=$((retries - 1))
done

if [ -d "/proc/${QEMU_STORAGE_DAEMON_PID}" ]; then
    echo "Warning: Process still alive after 10 seconds, force killing..."
    kill -SIGKILL "$QEMU_STORAGE_DAEMON_PID"
fi

umount /dataroot
umount /dataroot

if [ "$ACTION" = "reboot" ]; then
    exec reboot -f
else
    exec poweroff -f
fi
EOF

# 4. 赋予执行权限
chmod +x /run/initramfs/shutdown
/bin/mount -o remount,exec /run
