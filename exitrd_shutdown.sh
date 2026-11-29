#!/bin/sh
# 关机阶段：把运行内核对应的 initrd 解包到 /run/initramfs，
# 生成 /run/initramfs/shutdown，供 systemd-shutdown pivot 回 initramfs 后执行。
# 由 exitrd.service 的 ExecStop 以 /bin/bash 调用（语法保持 POSIX 兼容）。

set -e

die() {
    echo "[EXITRD] FATAL: $*" >&2
    echo "[EXITRD] FATAL: $*" > /dev/console 2>/dev/null || true
    exit 1
}

RUNINITRD=/run/initramfs
[ -d "$RUNINITRD" ] || die "$RUNINITRD 不存在"

# 优先用启动阶段固化的路径（scripts/qemu-vda 写入），避免"升级内核后未重启
# 就关机"时按关机瞬间的 uname -r 解错 initrd。
if [ -r "$RUNINITRD/boot-initrd" ]; then
    INITRD=$(cat "$RUNINITRD/boot-initrd")
else
    INITRD="/boot/initrd.img-$(uname -r)"
fi
[ -r "$INITRD" ] || die "找不到可解包的 initrd：$INITRD"

# 先解包到独立临时目录，再用 cp -a --no-preserve=timestamps "$TMP/main/."
# 单向合并进 /run/initramfs（时间戳对 initrd 无用，保留反而有风险，见下）。
# 原写法（在 /run/initramfs 里直接解包 + `mv main/* ./`）有两个坑：
#   1) `main/*` 由 shell 展开成条目名逐个 rename。目标已有同名目录时 GNU mv
#      报 "无法覆盖 ... 目录非空"而部分失败，且 `*` 不匹配 . 开头的隐藏文件，
#      main/ 里还会残留没搬走的内容。cp -a 是复制而非 rename，同名目录递归
#      合并、重复执行幂等；且必须写成 `main/.`（复制目录内容、含隐藏文件），
#      只把 mv 换成 `cp -a main/* ./` 仍会漏掉隐藏文件。
#   2) 解包直接落在运行时目录，会残留 main/、early* 等中间目录，与
#      qemu-storage-daemon.pid 和 dataroot 挂载点混在一起；mv 删源、中途失败
#      无法回滚。临时目录里解包后只合并最终内容，失败 rm -rf "$TMP" 即可，
#      运行时状态（pidfile / 挂载点）不受影响。
TMP=$(mktemp -d "$RUNINITRD/.unpack.XXXXXX") || die "mktemp 失败"
# unmkinitramfs 内部给 cpio 传了 --preserve-modification-time，解包时同样要
# utimensat；真实系统以 root 在 tmpfs 上运行没问题，受限环境才可能失败。
# 失败时先清掉临时目录再 die，避免在 /run/initramfs 残留 .unpack.* 。
if ! unmkinitramfs "$INITRD" "$TMP"; then
    rm -rf "$TMP"
    die "unmkinitramfs 失败：$INITRD"
fi
if [ ! -d "$TMP/main" ]; then
    rm -rf "$TMP"
    die "initrd 中没有 main/ 段（不是 initramfs-tools 格式？）"
fi
# -a 保留 mode / suid / 属主 / 符号链接 / 硬链接，这些对 initrd 都是必需的；
# 但 --preserve=all 里的 timestamps 毫无用途——内核解包 cpio 不读 mtime，
# 脚本也不依赖它。utimensat 一旦在受限环境（容器 / seccomp / sandbox）返回
# EPERM，GNU cp 就把退出码置 1，实测此时连 mode 都可能没设完；顶层 set -e
# 加下面的 || die 会中断整个 exitrd 准备（shutdown 不生成、/run 不 remount
# exec），代价远大于保留 mtime。所以显式去掉时间戳，其余属性一个不少。
# 这里由 exitrd.service 的 ExecStop 在正常系统里执行，用的是 GNU coreutils
# 的 cp；生成的 shutdown 在 exitrd 里执行，其中没有任何 cp，不受此选项影响。
cp -a --no-preserve=timestamps "$TMP/main/." "$RUNINITRD/" || die "复制 main/ 到 $RUNINITRD 失败"
rm -rf "$TMP"

# 生成 exitrd 的 shutdown。这里刻意不使用 set -e：关机流程里个别挂载失败
# 是可容忍的，必须保证脚本一定走到最后的 reboot/poweroff，否则会卡在 exitrd。
# 所有失败都显式打日志，便于从控制台复盘。
cat << 'EOF' > "$RUNINITRD/shutdown"
#!/bin/sh
# 由 systemd-shutdown 在 pivot 回 initramfs 后执行；$1 = 关机动作
ACTION="$1"
exec > /dev/console 2>&1

echo "[EXITRD] Switched to exitrd!"

# 1. 搬移 oldroot 上的挂载，腾出根并保留宿主分区 / 后端 pidfile
#    exitrd 的 root 就是启动时那个 initramfs 运行环境（systemd 由 /run/initramfs
#    保留），并不是从 cpio 重新解包出来的干净 rootfs。启动时 scripts/qemu-vda
#    mkdir 出来的 /dataroot 连同其上的物理分区挂载都还在，pivot 回来后路径只是从
#    /run/initramfs/dataroot 变成 /dataroot，因此这里不需要（也不应）再 mkdir；
#    /run /sys /dev /proc 同样早已存在，不必重建。
umount /oldroot/usr 2>/dev/null || echo "[EXITRD] note: /oldroot/usr not a separate mount" >&2
mount -o move /oldroot/run/initramfs/dataroot /dataroot || echo "[EXITRD] WARN: move dataroot failed" >&2
mount -o move /oldroot/run /run             || echo "[EXITRD] WARN: move /run failed" >&2
mount -o move /oldroot/sys /sys             || echo "[EXITRD] WARN: move /sys failed" >&2
mount -o move /oldroot/dev /dev             || echo "[EXITRD] WARN: move /dev failed" >&2
mount -o move /oldroot/proc /proc           || echo "[EXITRD] WARN: move /proc failed" >&2
umount /oldroot 2>/dev/null                 || echo "[EXITRD] WARN: umount /oldroot failed" >&2

# 2. 先摘掉 vduse export，再让后端正常退出并 flush qcow2
vdpa dev del vduse-disk0 2>/dev/null || echo "[EXITRD] WARN: vdpa dev del failed" >&2

PID=$(cat /run/initramfs/qemu-storage-daemon.pid 2>/dev/null)
if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
    kill -TERM "$PID" 2>/dev/null || true
    retries=10
    while [ "$retries" -gt 0 ] && kill -0 "$PID" 2>/dev/null; do
        echo "[EXITRD] Waiting for backend pid $PID ..."
        sleep 1
        retries=$((retries - 1))
    done
    if kill -0 "$PID" 2>/dev/null; then
        echo "[EXITRD] WARN: backend still alive, sending SIGKILL" >&2
        kill -KILL "$PID" 2>/dev/null || true
        sleep 1
    fi
else
    # pidfile 缺失/陈旧时按 argv[0] 兜底。不能用 [ -d /proc/$PID ] 判断存活：
    # PID 为空时它会变成 /proc/ 而恒为真，导致整个等待被跳过、后端没被确认退出。
    # initrd 里的 busybox 不一定带 pkill applet，所以直接扫 /proc，不依赖外部命令。
    echo "[EXITRD] WARN: pidfile missing or stale, scanning /proc for backend" >&2
    for p in /proc/[0-9]*; do
        [ -r "$p/cmdline" ] || continue
        c=$(tr '\0' '\n' < "$p/cmdline" 2>/dev/null | head -n1) || continue
        case "$c" in
            @qemu-storage-daemon*|qemu-storage-daemon*)
                kill -TERM "${p##*/}" 2>/dev/null || true
                ;;
        esac
    done
    sleep 2
fi

# 3. 卸载宿主分区。必须 umount 两次：
#    启动时物理分区已挂在 initramfs 侧的 /run/initramfs/dataroot（pivot 回来后
#    即 /dataroot），上面第 1 步又从 /oldroot 侧 move 了一份到同一路径，
#    于是 /dataroot 上叠加了两层挂载（实测 MS_MOVE 到已有挂载点会 stacked，
#    单次 umount 只摘掉最上面一层）。后端已退出、qcow2 已 flush，此时卸载安全。
umount /dataroot 2>/dev/null || echo "[EXITRD] WARN: first umount /dataroot failed" >&2
umount /dataroot 2>/dev/null || echo "[EXITRD] WARN: second umount /dataroot failed" >&2

if [ "$ACTION" = "reboot" ]; then
    exec reboot -f
else
    exec poweroff -f
fi
EOF

chmod +x "$RUNINITRD/shutdown" || die "chmod shutdown 失败"
/bin/mount -o remount,exec /run || die "remount,exec /run 失败"
