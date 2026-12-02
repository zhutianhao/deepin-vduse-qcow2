#!/bin/bash
# 把本目录下的脚本/配置安装到 deepin 系统的正确位置。
# 在真机首次启动进入 deepin、完成初始设置后，以 root 运行：
#   sudo bash install.sh
#
# 设计要点（deepin 磐石系统）：
#   /usr /bin /lib 是只读挂载，修改层只有 /etc /opt ；
#   /var 是独立持久分区、不在修改层，所以把 hook 的源文件放在 /var/lib/deepin-vduse。

set -e

SRC="$(cd "$(dirname "$0")" && pwd)"
DATADIR=/var/lib/deepin-vduse
KVER="$(uname -r)"

die() { echo "ERROR: $*" >&2; exit 1; }

if [ "$(id -u)" -ne 0 ]; then
    die "请用 sudo 以 root 运行本脚本"
fi

echo "源目录：$SRC"
echo "数据目录：$DATADIR"

# 依赖检查：hook 用 copy_exec 从系统路径取这几个程序，缺了后面 update-initramfs 会失败
for p in /usr/bin/qemu-storage-daemon /usr/sbin/vdpa /usr/bin/bash /usr/bin/ntfs-3g; do
    [ -x "$p" ] || die "缺少依赖程序：$p"
done
# 本仓库的源文件也必须齐全，避免装到一半才发现缺文件
for f in mount.ntfs3g exitrd_shutdown.sh scripts_qemu-vda hooks_qemu-vda \
         modules conf.d_resume exitrd.service; do
    [ -r "$SRC/$f" ] || die "缺少源文件：$SRC/$f"
done

# 0. 持久数据目录：hook 的源文件（不能在只读的 /usr 下）
mkdir -p "$DATADIR"
install -m 755 "$SRC/mount.ntfs3g"       "$DATADIR/mount.ntfs3g"
install -m 755 "$SRC/exitrd_shutdown.sh" "$DATADIR/exitrd_shutdown.sh"

# 1. initramfs-tools 启动脚本与 hook
mkdir -p /etc/initramfs-tools/scripts /etc/initramfs-tools/hooks /etc/initramfs-tools/conf.d
install -m 755 "$SRC/scripts_qemu-vda" /etc/initramfs-tools/scripts/qemu-vda
install -m 755 "$SRC/hooks_qemu-vda"   /etc/initramfs-tools/hooks/qemu-vda

# 3. 模块：只做去重追加，不整体覆盖 /etc/initramfs-tools/modules
#    原文件里可能有厂商/用户自己加的驱动，覆盖会让新 initrd 缺模块。
MODULES_FILE=/etc/initramfs-tools/modules
if [ -f "$MODULES_FILE" ] && [ ! -f "$MODULES_FILE.orig" ]; then
    cp -p "$MODULES_FILE" "$MODULES_FILE.orig"
    echo "已备份原有 modules -> $MODULES_FILE.orig"
fi
touch "$MODULES_FILE"
while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
        ''|'#'*) continue ;;
    esac
    grep -qxF "$line" "$MODULES_FILE" 2>/dev/null \
        || printf '%s\n' "$line" >> "$MODULES_FILE"
done < "$SRC/modules"

# 4. resume 配置
#    仓库自带的 conf.d_resume 是 RESUME=none（禁用休眠恢复），文件不存在时才安装它；
#    已有带 UUID 的配置一律保留，并校验它是否指向物理设备。
#    swap 放在 qcow2 内（/dev/vd*）会在 S4 时因用户态后端被冻结而死锁。
#    未配置、或配置仍指向 qcow2 内设备时，末尾会打印迁移 swap 的配置方法。
RESUME_FILE=/etc/initramfs-tools/conf.d/resume
RESUME_HINT=0
if [ -f "$RESUME_FILE" ] && grep -q 'UUID=' "$RESUME_FILE"; then
    ruuid=$(sed -n 's/.*UUID=\([^[:space:]]*\).*/\1/p' "$RESUME_FILE" | head -n1)
    rdev=$(blkid -U "$ruuid" 2>/dev/null) || rdev=""
    if [ -n "$rdev" ]; then
        case "$rdev" in
            /dev/vd*)
                echo "警告：现有 resume 指向 qcow2 内设备 $rdev，swap 在 qcow2 里会导致 S4 死锁！" >&2
                echo "       请改用物理分区上的 swapfile 后重跑（本次仍保留原配置）。" >&2
                RESUME_HINT=1
                ;;
        esac
        echo "保留现有 $RESUME_FILE（resume 设备 $rdev）"
    else
        echo "警告：现有 resume 的 UUID=$ruuid 未找到对应块设备，请核对" >&2
        echo "保留现有 $RESUME_FILE"
    fi
else
    if [ ! -f "$RESUME_FILE" ]; then
        install -m 644 "$SRC/conf.d_resume" "$RESUME_FILE"
        echo "已安装默认 $RESUME_FILE（RESUME=none，禁用休眠恢复）"
    else
        echo "保留现有 $RESUME_FILE（未配置 resume 设备）"
    fi
    RESUME_HINT=1
fi

# 5. 关机保护服务
install -m 644 "$SRC/exitrd.service" /etc/systemd/system/exitrd.service
systemctl daemon-reload
systemctl enable exitrd.service

# 6. 重建 initrd：-u 只能更新已存在的 initrd，新内核/首次收尾时用 -c
INITRD="/boot/initrd.img-$KVER"
if [ -f "$INITRD" ]; then
    update-initramfs -u -k "$KVER"
else
    update-initramfs -c -k "$KVER"
fi

# 7. 校验产物：hook 失败被吞掉时会生成残缺 initrd，必须在这里拦住，
#    否则直到下次重启才会发现起不来。
[ -r "$INITRD" ] || die "未生成 $INITRD"
command -v lsinitramfs >/dev/null 2>&1 || die "缺少 lsinitramfs（initramfs-tools）"
LIST=$(lsinitramfs "$INITRD" 2>/dev/null) || die "无法列出 $INITRD 内容"
check_entry() {
    printf '%s\n' "$LIST" | grep -qE "(^|/)$1$" || die "initrd 缺少组件：$1"
}
check_entry 'scripts/qemu-vda'
check_entry 'usr/bin/qemu-storage-daemon'
check_entry 'usr/sbin/vdpa'
check_entry 'usr/bin/ntfs-3g'
check_entry 'usr/bin/bash'
check_entry 'usr/sbin/mount.ntfs3g'
check_entry 'usr/sbin/exitrd_shutdown.sh'
for m in vduse.ko virtio_vdpa.ko vdpa.ko; do
    printf '%s\n' "$LIST" | grep -qE "(^|/)${m}$" || die "initrd 缺少内核模块：$m"
done
echo "initrd 组件校验通过"

echo
echo "完成。下一步："
echo "  1) 把新生成的 /boot/initrd.img-$(uname -r) 复制到"
echo "     /run/initramfs/dataroot/deepin_img/ 覆盖旧文件；"
echo "  2) 回到原物理系统，编辑 /etc/grub.d/40_custom 删掉增量包那行 initrd，"
echo "     再执行 sudo update-grub。"

# 8. 休眠配置提示：仓库自带的 conf.d_resume 是 RESUME=none，只保证系统能正常启动，
#    不代表休眠可用。未配置 resume（或仍指向 qcow2 内设备）时，把配置方法打印出来
#    交给用户自行决定，脚本不擅自改动用户的 swap 布局。
if [ "$RESUME_HINT" -eq 1 ]; then
    cat <<'EOF'

================ 休眠（S4）配置提示 ================
当前 initrd 的 resume 未指向物理 swap（默认 RESUME=none）。
原因：qcow2 的块 I/O 依赖用户态 vduse 后端，而 hibernate() 会冻结所有用户态
进程；swap 若留在 qcow2 内，写镜像时会因后端被冻结而死锁。

两个选择：
  1) 需要休眠：把 swap 迁到物理 ext4 分区，按下面的方法配置 resume 并重建 initrd；
  2) 不需要休眠：直接关闭休眠功能，避免误触发：
       sudo systemctl mask hibernate.target hybrid-sleep.target

参考配置（HOST / FSUUID 按自己机器替换；若承载 qcow2 的分区是 NTFS，
请把 swapfile 建在另一块 ext4 分区上，并相应修改 HOST）：

HOST=/run/initramfs/dataroot    # 本方案里物理分区的挂载点，可改成自己的 ext4 挂载点
FSUUID=$(sudo blkid -o value -s UUID $(findmnt -no SOURCE -T "$HOST"))

sudo fallocate -l 16G "$HOST/swapfile"
sudo chmod 600 "$HOST/swapfile"
sudo mkswap "$HOST/swapfile"
sudo swapon "$HOST/swapfile"

OFF=$(sudo filefrag -v "$HOST/swapfile" | awk '$1=="0:"{gsub(/\.\.$/,"",$4); print $4; exit}')
echo "RESUME=UUID=$FSUUID resume_offset=$OFF"

printf 'RESUME=UUID=%s resume_offset=%s\n' "$FSUUID" "$OFF" \
  | sudo tee /etc/initramfs-tools/conf.d/resume
sudo update-initramfs -u -k all

另外记得把 swapfile 写进 /etc/fstab，保证每次开机自动 swapon。
======================================================
EOF
fi
