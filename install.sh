#!/bin/bash
# 把本目录下的脚本/配置安装到 deepin 系统的正确位置。
# 在真机首次启动进入 deepin、完成初始设置后，以 root 运行：
#   sudo bash install.sh
#
# 设计要点（deepin 磐石系统）：
#   /usr /bin /lib 是只读挂载，修改层只有 /etc /opt /usr；
#   /var 是独立持久分区、不在修改层，所以把 hook 的源文件放在 /var/lib/deepin-vduse。

set -e

SRC="$(cd "$(dirname "$0")" && pwd)"
DATADIR=/var/lib/deepin-vduse

if [ "$(id -u)" -ne 0 ]; then
    echo "请用 sudo 以 root 运行本脚本" >&2
    exit 1
fi

echo "源目录：$SRC"
echo "数据目录：$DATADIR"

# 依赖检查：hook 用 copy_exec 从系统路径取这几个程序，缺了后面 update-initramfs 会失败
for p in /usr/bin/qemu-storage-daemon /usr/sbin/vdpa /usr/bin/bash; do
    [ -x "$p" ] || { echo "缺少依赖程序：$p" >&2; exit 1; }
done

# 0. 持久数据目录：hook 的源文件（不能在只读的 /usr 下）
mkdir -p "$DATADIR"
install -m 755 "$SRC/mount.ntfs3g"       "$DATADIR/mount.ntfs3g"
install -m 755 "$SRC/exitrd_shutdown.sh" "$DATADIR/exitrd_shutdown.sh"

# 1. initramfs-tools 启动脚本与 hook
mkdir -p /etc/initramfs-tools/scripts /etc/initramfs-tools/hooks /etc/initramfs-tools/conf.d
install -m 755 "$SRC/scripts_qemu-vda" /etc/initramfs-tools/scripts/qemu-vda
install -m 755 "$SRC/hooks_qemu-vda"   /etc/initramfs-tools/hooks/qemu-vda

# 3. 需要在 initrd 阶段加载的模块
install -m 644 "$SRC/modules" /etc/initramfs-tools/modules

# 4. resume 配置：若系统里已有带 UUID 的休眠配置则保留，不覆盖
if [ -f /etc/initramfs-tools/conf.d/resume ] \
   && grep -q 'UUID=' /etc/initramfs-tools/conf.d/resume; then
    echo "保留现有 /etc/initramfs-tools/conf.d/resume（检测到 UUID 配置）"
else
    install -m 644 "$SRC/conf.d_resume" /etc/initramfs-tools/conf.d/resume
fi

# 5. 关机保护服务
install -m 644 "$SRC/exitrd.service" /etc/systemd/system/exitrd.service
systemctl daemon-reload
systemctl enable exitrd.service

# 6. 重建 initrd
update-initramfs -u -k "$(uname -r)"

echo
echo "完成。下一步："
echo "  1) 把新生成的 /boot/initrd.img-$(uname -r) 复制到"
echo "     /run/initramfs/dataroot/deepin_img/ 覆盖旧文件；"
echo "  2) 回到原物理系统，编辑 /etc/grub.d/40_custom 删掉增量包那行 initrd，"
echo "     再执行 sudo update-grub。"
