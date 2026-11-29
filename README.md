# 在真机上直接运行 QEMU 安装的 deepin 镜像

> 适用场景：已经用 QEMU 装好一套 deepin，希望把它当成真机的日常系统直接启动，同时保留 qcow2 的快照、迁移和回滚能力。  
> 本文基于 Surface Pro 9 真机、内核 `6.18.56-amd64-desktop-rolling`、deepin rolling 的实测环境。

## 0. 为什么要这么做

常规做法有两条路，但都有明显代价：

- **直接在真机安装**：会改动现有磁盘分区，可能影响现有系统，通常需要一整块空闲硬盘，或至少单独划出一块空闲分区。
- **一直跑在虚拟机里**：确实不碰现有系统，但性能受虚拟化层限制，真机硬件能力打折，交互有明显的延迟感。

这里采用第三条路：

- **QEMU 只负责"安装"**：在虚拟环境里把 deepin 装进一个 qcow2 文件，装完后 QEMU 就不再参与日常运行。
- **真机直接启动这个 qcow2**：真机内核启动时，在 initrd 阶段拉起一个用户态的 **vduse-blk 后端**，把 qcow2 暴露成内核可见的 `/dev/vda`，然后 `switch_root` 进去。

这样得到的是一个"跑在真机硬件上的 qcow2 系统"：性能比虚拟机强，使用起来几乎没有延迟感；同时不影响现有系统、不需要独立的空闲分区，镜像文件可以 snapshots、可以拷贝到别的机器、可以在出问题时直接回滚。镜像文件甚至可以放在 NTFS 分区上与 Windows 共存，连单独给 Linux 留一块分区都省了。

还有一点很实用：QEMU 里只做到初始安装、不做用户名密码等用户设置，这份"未初始化"的 qcow2 就是一张干净的初始镜像。把它分发给多个人，各自拷到自己的机器上按第 2 节的流程引导，首次启动时各设各的账户，就能实现快速安装；系统用乱了要重置，也只需换回这份初始镜像（或对它做快照回滚），不必重装整个系统。

而且 qcow2 是稀疏文件：创建时指定一个较大的容量（比如 200G）只是上限，并不会立刻占满磁盘，只按实际写入的数据增长。整条存储链路支持 discard，系统里删除或不用的空间会自动回收，所以既不用为它预留同等大小的物理空间，也不会随着使用把磁盘一点点吃满。

一个必须先记住的结论（后文详述）：**swap 绝对不能放在这个 qcow2 里面**，否则休眠必死。

## 1. 整体启动链路

```mermaid
flowchart LR
    A[真机固件 / GRUB] --> B[initrd 启动]
    B --> C[加载 nvme / ext4 / vduse-blk 模块]
    C --> D[挂载物理数据分区到 /root]
    D --> E[启动用户态 vduse 后端<br/>加载 qcow2]
    E --> F[内核出现 /dev/vda<br/>识别其中分区]
    F --> G[mount --move /root /run/initramfs/dataroot<br/>把物理分区挪走]
    G --> H[按 realroot=UUID 把 qcow2 根分区挂到 /root]
    H --> I[switch_root 进入 deepin]
```

关键点在于：**"启动用户态 vduse 后端、把 qcow2 导出成 `/dev/vda`"这一步运行在用户态**，而不是内核态。这是整个方案最特殊的地方，也是后面休眠死锁的根源。

当然，也可以把镜像转换成 raw 格式，用 `losetup` 挂载成 `/dev/loopN`，这样全程在内核态完成、不需要用户态程序，休眠死锁也就不存在了。但代价是失去 qcow2 的快照和 discard 等特性——稀疏性其实是宿主文件系统提供的，raw 文件初始时同样可以不占满全部空间，只是不支持 discard，删除数据后无法自动回收。这就是本方案在"保留 qcow2 能力"和"避免用户态依赖"之间做的取舍。

## 2. 用 QEMU 安装出可启动的 qcow2

```bash
# 200G 是镜像上限，不是预分配大小；qcow2 只会按实际写入增长。
# 整条存储链路支持 discard，删除或不用的空间会自动回收，不用预留额外磁盘。
qemu-img create -f qcow2 deepin.qcow2 200G

qemu-system-x86_64 -enable-kvm -m 8192 -smp 4 \
  -drive file=deepin.qcow2,if=virtio,cache=writeback \
  -cdrom deepin-desktop-community-25.3.0-amd64.iso -boot d \
  -net nic -net user
```

分区不用特别规划，按 deepin 安装提示一路装完即可。QEMU 里**只做安装**：装完重启一次后直接关掉虚拟机，用户名、密码、语言等初始设置留到真机首次启动时再做。

之后**不用再回到虚拟机里改任何东西**。真机引导只需要三个文件，都放到真机的 `/deepin_img/`（或任意固定目录）：

| 文件                                               | 来源                                       | 说明                                              |
| ------------------------------------------------ | ---------------------------------------- | ----------------------------------------------- |
| `vmlinuz-6.18.56-amd64-desktop-rolling`          | qcow2 内 `LABEL="Boot"` 分区（用 qemu-nbd 取出） | 内核原样取出，无需改动                                     |
| `initrd.img-6.18.56-amd64-desktop-rolling`       | qcow2 内 `LABEL="Boot"` 分区（用 qemu-nbd 取出） | **原始** initrd，即未加入启动脚本的那个                       |
| `initrd.img-6.18.56-amd64-desktop-rolling-delta` | [本仓库直接下载](https://github.com/zhutianhao/deepin-vduse-qcow2/raw/refs/heads/master/initrd.img-6.18.56-amd64-desktop-rolling-delta) | 内含 vduse 后端、`qemu-storage-daemon`、ntfs-3g 等启动组件 |

增量包以**第二个 initrd** 的形式追加在原始 initrd 后面，省去了在虚拟机里放脚本、跑 `update-initramfs` 的步骤；内核启动时会把两个 cpio 流依次解开，合并成同一套 initrd。它已经包含了 `kernel/drivers/vdpa/` 等目录条目和完整的模块索引文件，直接下载使用即可：

```bash
cd /deepin_img
sudo curl -fL -o initrd.img-6.18.56-amd64-desktop-rolling-delta \
  https://github.com/zhutianhao/deepin-vduse-qcow2/raw/refs/heads/master/initrd.img-6.18.56-amd64-desktop-rolling-delta
```

下载链接也放在仓库根目录，浏览器打开 [文件页面](https://github.com/zhutianhao/deepin-vduse-qcow2/blob/master/initrd.img-6.18.56-amd64-desktop-rolling-delta) 后点 "Raw" / "Download raw file" 同样可以拿到。注意增量包与内核版本绑定，换内核版本时不能用这个旧包。

GRUB 的 `search` 只能按**文件**、卷标或文件系统 UUID 定位分区，没有"按目录名查找"的选项。因此在 `/deepin_img/` 下放一个空文件作为定位标记，让 GRUB 不必写死 `(hd0,gptN)` 这样的设备名。这里特意用一个空文件，而不是直接拿 `/deepin_img/deepin.qcow2` 来识别分区——有些版本的 GRUB 对大文件的识别有 bug，用空标记文件最稳妥：

```bash
sudo touch /deepin_img/.deepin_img_root
```

### 用 qemu-nbd 取出内核/initrd，并获取两个 UUID

装完系统后不用再启动虚拟机，在真机上用 `qemu-nbd` 把 qcow2 挂成块设备即可。这一步同时完成两件事：取出内核和原始 initrd，查到 `realroot` 需要的 UUID。

```bash
# 加载 nbd 模块（max_part=8 保证分区可见），再接上镜像
sudo modprobe nbd max_part=8
sudo qemu-nbd --connect=/dev/nbd0 /deepin_img/deepin.qcow2

lsblk -f /dev/nbd0          # 确认 nbd0p1、nbd0p2 等分区都已出现，看清 Boot 和 Roota 各是哪个
```

先挂 `LABEL="Boot"` 分区取出两个启动文件（注意 Boot 是单独的引导分区，不是根分区）：

```bash
sudo mkdir -p /mnt/qcow2
sudo mount /dev/nbd0p1 /mnt/qcow2      # 按 lsblk 结果换成 Boot 对应的分区号
sudo cp /mnt/qcow2/vmlinuz-6.18.56-amd64-desktop-rolling \
        /mnt/qcow2/initrd.img-6.18.56-amd64-desktop-rolling \
        /deepin_img/
sudo umount /mnt/qcow2
```

这里取出的 initrd 是**未加入启动脚本的原始版本**，正好配合增量包使用。

接着用 `blkid` 取两个 UUID：

```bash
# ① /deepin_img 所在物理分区的 UUID -> root=UUID=...
sudo blkid -o value -s UUID $(findmnt -no SOURCE -T /deepin_img)

# ② Roota 分区（nbd 上的 qcow2 根分区）的 UUID -> realroot=UUID=...
sudo blkid -o value -s UUID -t LABEL=Roota
# 或直接用上一步 lsblk 查到的设备名，例如 Roota 是 nbd0p3：
sudo blkid -o value -s UUID /dev/nbd0p3
```

注意 `-L Roota` 是"把 LABEL 转换成设备名"，返回的是 `/dev/nbd0p3` 这样的路径，**不是 UUID**；要按卷标取 UUID 得用 `-t LABEL=Roota`。第一条查的是 `/deepin_img/` 所在物理文件系统，`findmnt -T` 会自动定位到它所在的设备；第二条取的是 qcow2 内根分区的 UUID——和取启动文件用的 Boot 分区是两个不同的分区。这一步不需要 GRUB 参与，GRUB 阶段其实也读不到，因为那时 vduse 后端还没启动，qcow2 尚未导出成块设备。

取完文件的收尾，务必断开 nbd：

```bash
sudo qemu-nbd --disconnect /dev/nbd0
```

只要不重建 qcow2 内的文件系统，Roota 的 UUID 就固定不变；物理分区 UUID 在格式化该分区前也不会变。两处填进 GRUB 启动项即可。

### 添加 GRUB 启动项

在真机上编辑 `/etc/grub.d/40_custom`，追加一条 `menuentry`：

```bash
menuentry 'Deepin (qcow2 / vduse)' {
    search --file --set=root /deepin_img/.deepin_img_root
    linux /deepin_img/vmlinuz-6.18.56-amd64-desktop-rolling \
        root=UUID=600CAACC0CAA9C92 rw \
        realroot=UUID=bd9f085b-df8e-460c-91c0-77cf236902f2 \
        boot=qemu-vda \
        imgfile=/deepin_img/deepin.qcow2 \
        video=efifb:nobgrt \
        loglevel=7 ignore_loglevel
    initrd /deepin_img/initrd.img-6.18.56-amd64-desktop-rolling \
           /deepin_img/initrd.img-6.18.56-amd64-desktop-rolling-delta
}
```

其中第二个 `initrd` 就是上一节下载的[增量包](https://github.com/zhutianhao/deepin-vduse-qcow2/raw/refs/heads/master/initrd.img-6.18.56-amd64-desktop-rolling-delta)，两个文件名和路径必须与 `/deepin_img/` 下实际放置的一致。

然后重新生成 GRUB 配置：

```bash
sudo update-grub
```

重启时在 GRUB 菜单选择这一项即可，QEMU 不再参与日常运行。上面几处需要按自己的机器改：

- `search --file --set=root /deepin_img/.deepin_img_root`：靠刚才那个标记文件自动定位承载分区，不用写死 `(hd0,gptN)`，换盘或调整分区顺序也不会失效；它设的是 **GRUB 的 root**，和内核参数里的 `root=UUID=...`（initrd 第一阶段挂载点）是两回事，但都应指向同一物理分区；
- `root=UUID=...`：`/deepin_img/` 所在物理分区的 UUID，用上面 `blkid -o value -s UUID $(findmnt -no SOURCE -T /deepin_img)` 获取；也可在 GRUB 里用 `probe --fs-uuid --set=phuuid $root` + `root=UUID=$phuuid` 不写死；
- `realroot=UUID=...`：qcow2 **内部** `LABEL="Roota"` 根分区的 UUID，用上面 nbd 挂载后的 `blkid -o value -s UUID -t LABEL=Roota` 获取（`-L Roota` 只返回设备名，不是 UUID；内核/initrd 则在 Boot 分区，不是这里）；
- `imgfile=...`：镜像相对该物理分区根目录的路径；
- 内核/initrd 的文件名与版本：换内核版本时三者必须配套，增量包也需对应版本重做；
- 镜像放在 NTFS 分区且内核较老（< 25.3.0）时，追加 `rootfstype=ntfs3g` 走用户态 ntfs-3g。

调试期保留 `loglevel=7 ignore_loglevel`，出问题时才能看到 initrd 和内核的日志。

### 首次启动后的收尾：转正 initrd，去掉增量包

增量包只是让系统**第一次能起来**。真机按上面的启动项进入 deepin、完成用户名密码等初始设置后，还要做一次收尾，把启动能力"固化"进系统自身。注意这一步分两个环境操作：**前三步在刚启动的 deepin 系统里做**，**后两步要回到原物理系统里做**。

**在 deepin 系统里：**

1. 把 `deepin_vduse_qcow2` 目录复制到家目录，打开终端，用随附的 `install.sh` 一键安装所有脚本和配置：

   ```bash
   cd ~/deepin_vduse_qcow2
   sudo bash install.sh
   ```

   脚本会按下列对应关系安装，不必手动逐个复制：

   | 源文件 | 安装位置 | 说明 |
   | --- | --- | --- |
   | `scripts_qemu-vda` | `/etc/initramfs-tools/scripts/qemu-vda` | 启动脚本，`init` 通过 `boot=qemu-vda` 加载 |
   | `hooks_qemu-vda` | `/etc/initramfs-tools/hooks/qemu-vda` | initrd 构建钩子，把数据目录里的程序打进 initrd |
   | `modules` | `/etc/initramfs-tools/modules` | 加载 `vduse`、`virtio_vdpa` |
   | `conf.d_resume` | `/etc/initramfs-tools/conf.d/resume` | 已有带 UUID 的休眠配置时会保留、不覆盖 |
   | `exitrd.service` | `/etc/systemd/system/exitrd.service` | 并自动 `systemctl enable` |
   | `mount.ntfs3g`、`exitrd_shutdown.sh` | `/var/lib/deepin-vduse/` | hook 的源文件，供 `copy_exec` 打进 initrd |

   为什么这两个源文件放 `/var/lib/deepin-vduse/` 而不是 `/usr/sbin/`：磐石系统下 `/usr` 是只读挂载，而 `/var` 是独立持久分区、不在修改层，升级和快照回滚都不会清掉它们。hook 里写死这个目录，`install.sh` 负责把文件放进去，路径固定不依赖用户名。`cmdline` 和 ISO 文件不安装，仅作参考。

2. `install.sh` 最后已自动执行 `update-initramfs -u`，无需再手动运行。

3. 把新生成的 initrd 覆盖物理分区上的旧文件，替换掉原来那个从 qcow2 里取出的原始文件。目标目录是 `/run/initramfs/dataroot/deepin_img/`——启动脚本在 initrd 阶段会把承载 qcow2 的物理分区移到 `/run/initramfs/dataroot/`，所以物理分区上的 `/deepin_img/` 在这个系统里对应 `/run/initramfs/dataroot/deepin_img/`：
   ```bash
   sudo cp /boot/initrd.img-6.18.56-amd64-desktop-rolling \
        /run/initramfs/dataroot/deepin_img/
   ```

**回到原物理系统里：**

4. 修改 `/etc/grub.d/40_custom`，删掉 `initrd` 那行的第二项（增量包），只保留一个 initrd：

   ```bash
       initrd /deepin_img/initrd.img-6.18.56-amd64-desktop-rolling
   ```
5. 重新生成 GRUB 配置：
   ```bash
   sudo update-grub
   ```

之后每次启动只剩一个自带 vduse 后端的 initrd，不再依赖增量包。

以后**每次升级内核**都要重复第 3、4、5 步中的相关动作：在 deepin 系统里 `update-initramfs` 生成新 initrd 后（`install.sh` 已安装好 hook，升级时会自动把 vduse 组件打进新 initrd），把它复制到 `/run/initramfs/dataroot/deepin_img/` 覆盖旧文件；再回到原物理系统，修改 GRUB 启动项里的内核与 initrd 文件名指向新版本。（增量包只在首次引导时使用，升级后同样不需要，也不用再跑 `install.sh`。）

## 3. initrd 是关键：把 qcow2 变成真机的块设备

首次引导用的增量包已经把 `~/deepin_vduse_qcow2` 里的启动脚本和 vduse 相关工具一起打进去了；按上一节收尾后，系统自己的 initrd 也会包含这些组件。这套 initrd 的执行顺序大致是：

1. 加载 `nvme`、`ext4`、`vduse-blk` 等模块；
2. 把承载 qcow2 的物理分区（本机为 `UUID=bd576f2c-e2ac-475f-a323-83a6b45f3e8e`，即内核参数 `root=` 指定的分区）挂到 `/root`——这是 initramfs-tools 挂载第一阶段根分区的标准位置；
3. 启动用户态 vduse 后端，把 `/root/deepin_img/deepin.qcow2`（即 `/root` + `imgfile=` 路径）导出为 virtio 块设备；
4. `udevadm settle`，等待 `/dev/vda` 及其分区出现；
5. `mount --move /root /run/initramfs/dataroot`，把物理分区整体挪到 `/run/initramfs/dataroot`，腾出 `/root`；
6. 按 `realroot=UUID=...` 把 qcow2 内的根分区挂到 `/root`，再 `switch_root` 进入 deepin。

正因为做了第 5 步，进入系统后物理分区上的 `/deepin_img/` 才会变成 `/run/initramfs/dataroot/deepin_img/`——这也是第 2 节收尾时 initrd 要覆盖到那个路径的原因。

示意代码（参数名以你实际使用的 QEMU / libvduse 版本为准，`~/deepin_vduse_qcow2` 里的脚本才是最权威的参考）：

```bash
modprobe nvme
modprobe ext4
modprobe vduse-blk

# root= 指定的物理分区先挂到 /root（initramfs-tools 的标准位置）
mkdir -p /root
mount -t ext4 UUID=bd576f2c-e2ac-475f-a323-83a6b45f3e8e /root

# 镜像路径 = /root + 内核参数 imgfile= 的值
qemu-storage-daemon \
  --blockdev file,filename=/root/deepin_img/deepin.qcow2,node-name=hd0 \
  --export vduse-blk,id=vduse0,node-name=hd0 \
  &

udevadm settle
# 此时应能看到 /dev/vda1 /dev/vda2 ...

# 物理分区让位：整体挪到 dataroot，腾出 /root 给真正的系统根分区
mkdir -p /run/initramfs/dataroot
mount --move /root /run/initramfs/dataroot

# qcow2 内的根分区接手 /root，随后由 initramfs-tools 执行 switch_root
mount -t ext4 UUID=<realroot=的UUID> /dev/vdaN /root
```

### 内核命令行参数

实测使用的 cmdline 中，与这套方案直接相关的几个参数：

| 参数                                 | 作用                                |
| ---------------------------------- | --------------------------------- |
| `boot=qemu-vda`                    | 告诉 initrd 走 vduse 路径，而不是普通的真机根分区  |
| `imgfile=/deepin_img/deepin.qcow2` | qcow2 在物理文件系统上的位置                 |
| `realroot=UUID=...`                | 最终要切过去的、qcow2 内部的 deepin 根分区 UUID |
| `root=UUID=...`                    | initrd 第一阶段的根/引导分区                |
| `video=efifb:nobgrt`               | 避免 efifb 读 EDID 失败导致早期黑屏          |

调试期务必把 `loglevel=0` 改成 `loglevel=7 ignore_loglevel`，否则内核把 PM 日志全吞掉，出问题只能看到黑屏。

### 把镜像放在 NTFS 分区，与 Windows 共存

qcow2 只是一个普通文件，所以它完全可以放在 NTFS 分区上，直接和 Windows 共存。initrd 里挂载承载镜像的分区时，有两条路：

- **老版本内核**：内核态 NTFS 驱动不太好用于这个场景，因此 `~/deepin_vduse_qcow2` 中放了一个 `mount.ntfs3g` 脚本，用用户态的 `ntfs-3g` 来挂载。需要时在启动参数里加 `rootfstype=ntfs3g`，initrd 就会走这个脚本。
- **新版本内核**：在最新版本（25.3.0）中，内核 NTFS 驱动已经可以正常使用，直接挂载即可，不需要再启用 `mount.ntfs3g` 脚本，启动参数里也不用加 `rootfstype=ntfs3g`。

也就是说，内核参数表里还可以按版本选择性地加一行：

| 参数                  | 作用                                       |
| ------------------- | ---------------------------------------- |
| `rootfstype=ntfs3g` | 老版本内核使用用户态 `ntfs-3g` 脚本挂载 NTFS 分区；新版本不需要 |

这样整套方案对现有 Windows 系统几乎零侵入：不改动分区表，不单独划 Linux 分区，只是多了一个镜像文件。

## 4. 一个必踩的坑：休眠（S4）一定死锁

### 现象

- S3 待机、唤醒完全正常；
- S4 休眠黑屏卡死，只能长按电源键；
- `/sys/power/disk` 改成 `shutdown` 没用，`test_resume` 也一样卡。

### 原因

内核 `hibernate()` 的顺序是：

```
freeze_processes()
  → suspend_devices_and_enter()
  → swsusp_write() 写约 6 GiB 镜像到 swap
  → 断电
```

如果 swap 是 qcow2 里的 `/dev/vda3`，那么写镜像所需的块 I/O 必须由**用户态的 vduse 后端**来完成。但 `freeze_processes()` 刚刚把所有用户态进程冻住了——包括这个后端。

于是形成循环等待：

- 内核等 I/O 完成才能写完镜像；
- I/O 等服务进程处理；
- 服务进程已被冻结，永远处理不了。

S3 不受影响，是因为它不往磁盘写几 GiB 的镜像，冻结期间不需要后端做任何 I/O。

顺带排除两个常见怀疑：

- 不是 LZO 压缩的问题。LZO 是默认算法，`image_size` 约 5.96 GiB、swap 10 GiB，空间充足。LZ4 只是解压更快，解决不了死锁。
- 不是固件 S4 的问题。`platform` 和 `shutdown` 模式在写镜像这一步是完全相同的，两者都卡说明卡点更靠前。

### 解法：swap 放到物理磁盘上，且 resume 参数写全

在承载 qcow2 的**物理 ext4 分区**上建 16 GiB swapfile（本机挂载在 `/media/tianhao/bd576f2c-e2ac-475f-a323-83a6b45f3e8e`）：

```bash
HOST=/media/tianhao/bd576f2c-e2ac-475f-a323-83a6b45f3e8e
FSUUID=bd576f2c-e2ac-475f-a323-83a6b45f3e8e

sudo fallocate -l 16G "$HOST/swapfile"
sudo chmod 600 "$HOST/swapfile"
sudo mkswap "$HOST/swapfile"
sudo swapon "$HOST/swapfile"

OFF=$(sudo filefrag -v "$HOST/swapfile" | awk '$1=="0:"{gsub(/\.\.$/,"",$4); print $4; exit}')
echo "resume=UUID=$FSUUID resume_offset=$OFF"
```

`OFF` 取的是 `filefrag -v` 第 0 行 `physical_offset` 的起点，即 **swapfile 第 0 块（swap header）所在的物理块号**——这是 `resume_offset` 唯一需要的值。

**swapfile 不需要物理连续。** `resume_offset` 只用于定位 swap header：写镜像时内核经 `swap_extent` 把每个 swap slot 映射成块设备上的物理块号，并以 `sector_t` 数组固化在 swap map 里（见 `kernel/power/swap.c` 的 `struct swap_map_page`、`alloc_swapdev_block()`、`mark_swapfiles()`，其中 `swsusp_header->image` 指向第一个 map 页）；resume 时内核打开块设备、读 header，再按 map 里记录的物理位置直接读，全程不经过文件系统。内核源码树里的 `Documentation/power/swsusp-and-swap-files.rst` 也明确写着 `swap files need not be contiguous`。

所以 `filefrag -v` 的 `expected:` 列出现数值（表示 extent 之间物理不连续、有碎片）是允许的，只影响休眠读写的 I/O 性能；`fallocate` 产生的 `unwritten` extent 同样没问题——内核直接按块号发 bio，不会更新 ext4 的 extent 元数据。真正要守的是**别让 swapfile 的物理块位置发生变化**：

- 不要重建、移动 swapfile，也不要对它做 `e4defrag`、`resize2fs`、备份还原等会搬动已分配块的操作（ext4 正常不会自己搬动）；
- image 必须完整放进这一个 swap 区，不能跨多个 swap 分区/文件；
- 一旦物理位置变了，`OFF` 就失效，必须重算并只更新 `conf.d/resume`（见下文）。

配置是否真的可用，用下一节「验证」里的 `test_resume` 实测即可。

**fstab 要同时保证父挂载和 swap 的启用顺序**（`/media/...` 这种路径通常是桌面运行时挂载，不在 fstab 里就会找不到）：

```bash
sudo mkdir -p "$HOST"
echo "UUID=$FSUUID $HOST ext4 defaults,nofail 0 2" | sudo tee -a /etc/fstab
echo "$HOST/swapfile none swap sw,x-systemd.requires-mounts-for=$HOST 0 0" | sudo tee -a /etc/fstab
```

**resume 信息只需写进 `conf.d/resume`**：

```bash
printf 'RESUME=UUID=%s resume_offset=%s\n' "$FSUUID" "$OFF" \
  | sudo tee /etc/initramfs-tools/conf.d/resume
sudo update-initramfs -u -k all
```

不必再往 GRUB 的 `/etc/default/grub` 里加 `resume=`：qcow2 内执行
`update-grub` 改不到真机实际使用的宿主 `40_custom` 启动项；`conf.d/resume`
在构建 initrd 时并入 `/conf/conf.d/resume`，`/init` 据此让 `/bin/resume`
写 `/sys/power/resume` 与 `resume_offset`，单这一处即可完成恢复。
（需要看内核启动日志时，另在宿主 `40_custom` 里把 `loglevel=0` 改成
`loglevel=7 ignore_loglevel` 即可，与 resume 无关。）

注意：`resume` 阶段不读 fstab，它在 initramfs 里读的是构建时并入 `/conf/conf.d/resume` 的 `conf.d/resume`（内核 cmdline 也能给 `resume=`，但本方案不依赖它）；fstab 只负责正常启动后的 `swapon` 以及 logind 对 `CanHibernate` 的判断。

### 验证

```bash
grep swapfile /etc/fstab
cat /etc/initramfs-tools/conf.d/resume
cat /sys/power/resume /sys/power/resume_offset
swapon --show

echo test_resume | sudo tee /sys/power/disk
echo disk | sudo tee /sys/power/state
```

`test_resume` 能瞬间回到桌面，就说明死锁已解除。之后正常 `systemctl hibernate` 即可。

`OFF` 取自 swapfile 的第 0 块，只要不重建或搬动 swapfile（见上面关于 `OFF` 的说明）它就不变；一旦物理位置变化，必须重算并只更新 `conf.d/resume`。

## 5. 日常维护建议

- **内核升级要同步**：这套方案的内核和 initrd 放在物理分区的 `/deepin_img/` 下。每次升级内核后，在 deepin 系统里把 `/boot/` 下新生成的 initrd 复制到 `/run/initramfs/dataroot/deepin_img/` 覆盖旧文件（该路径是物理分区被启动脚本移入后的位置），再回到原物理系统修改 GRUB 启动项里的内核与 initrd 文件名指向新版本；确认 vduse 后端脚本和工具已打进新 initrd（见第 2 节收尾步骤）。
- **用快照代替重装**：系统出问题时直接对 `deepin.qcow2` 做 `qemu-img snapshot` 回滚，比在真机上重装省事得多。
- **I/O 缓存**：后端建议使用 `cache=writeback`、多队列 vduse，避免单队列成为性能瓶颈。
- **不要把任何启动关键组件放进 qcow2**：除了 swap，initrd 阶段需要访问的所有东西（内核模块、固件、resume 设备）都必须在物理分区上。

## 6. 小结

这套方案的本质是：**用 QEMU 完成安装和镜像制作，用 initrd + vduse 把 qcow2 变成真机可启动的根文件系统**。它兼顾了真机硬件体验和虚拟机的可快照性，但引入了一个不那么直观的约束——任何在冻结用户态期间仍需要块 I/O 的东西，都不能依赖用户态后端。swap 只是这个约束最典型的受害者。把这个边界划清楚，剩下的就是常规的内核命令行和 resume 配置问题。

---

## 附录 A：自制 initrd 增量包

仓库里提供的 `initrd.img-6.18.56-amd64-desktop-rolling-delta` 就是按下面的步骤做出来的。换内核版本、或想自己重建时照此操作即可。这里的路径和版本号按本文示例写，实际替换成你自己的。

### A.1 思路

增量包本质是一个**独立的 cpio 归档**，里面只放"原始 initrd 里没有、但启动 vduse 后端必须要有"的文件。GRUB 的 `initrd` 行可以写多个文件，固件/GRUB 会把它们顺序拼成一块连续缓冲区，内核的 initramfs 解包器依次解开各个 cpio 流，后一个的内容覆盖或补充前一个。于是：

- qcow2 里的原始 initrd 保持原样，可以直接分发；
- 所有新增组件集中在增量包里，单独替换、不用回虚拟机里跑 `update-initramfs`；
- 首次进去后按第 2 节收尾步骤把组件固化进系统自己的 initrd，就能彻底去掉增量包。

### A.2 素材源：先做一份"完整 initrd"

增量包里的文件不是凭空造的，而是从一份**已经包含全部组件**的完整 initrd 里挑出来的。制作方法是：在 QEMU 虚拟机里按第 2 节收尾步骤把脚本、hook、工具装好，确认 `/etc/initramfs-tools/modules` 里是下面两行：

```
vduse
virtio_vdpa
```

然后重新生成 initrd 并留一份副本：

```bash
sudo update-initramfs -c -k 6.18.56-amd64-desktop-rolling
cp /boot/initrd.img-6.18.56-amd64-desktop-rolling \
   ~/initrd_delta/initrd.img-6.18.56-amd64-desktop-rolling.new
```

这份 `.new` 就是后面提取组件的素材源。

### A.3 解包 `.new`，取出组件

`.new` 不是单个 cpio，而是"微码 cpio + 零填充 + LZ4 压缩的主 cpio"拼接而成，直接用 `cpio -t` 只能看到最前面的微码段。用 `unmkinitramfs` 一次解开：

```bash
mkdir -p /tmp/new_extract
unmkinitramfs ~/initrd_delta/initrd.img-6.18.56-amd64-desktop-rolling.new /tmp/new_extract
```

解包后 `early/` 是微码，`main/` 是完整的 initrd rootfs。后面都从 `main/` 里取文件。

> 如果 `unmkinitramfs` 因文件时间戳/属主权限报错（在受限环境里会遇到），可以跳过它，直接从 `.new` 里定位 LZ4 段（magic `02 21 4c 18`）单独解压，效果一样。

### A.4 搭 staging 目录

建一个暂存目录，按下面的清单从 `main/` 拷贝，**保持相对路径不变**；唯一例外是 `conf/conf.d/resume`，它取自本仓库而不是 `.new`：

```bash
V=6.18.56-amd64-desktop-rolling
SRC=/tmp/new_extract/main
STAGE=~/initrd_delta/stage2
mkdir -p "$STAGE"
cd "$SRC"
cp -a --parents \
  conf/modules \
  scripts/qemu-vda \
  usr/bin/qemu-storage-daemon \
  usr/sbin/vdpa \
  usr/sbin/mount.ntfs3g \
  usr/sbin/exitrd_shutdown.sh \
  usr/lib/x86_64-linux-gnu/libmnl.so.0 \
  usr/lib/x86_64-linux-gnu/libmnl.so.0.2.0 \
  usr/lib/x86_64-linux-gnu/libnuma.so.1 \
  usr/lib/x86_64-linux-gnu/libnuma.so.1.0.0 \
  usr/lib/x86_64-linux-gnu/liburing.so.2 \
  usr/lib/x86_64-linux-gnu/liburing.so.2.8 \
  usr/lib/modules/$V/kernel/drivers/vdpa/vdpa.ko \
  usr/lib/modules/$V/kernel/drivers/vdpa/vdpa_user/vduse.ko \
  usr/lib/modules/$V/kernel/drivers/virtio/virtio_vdpa.ko \
  usr/lib/modules/$V/modules.* \
  "$STAGE"

# conf/conf.d/resume 不要从 .new 里拷：那份带本机 UUID 和 resume_offset，
# 不能进分发包。用仓库里的 RESUME=none 默认配置，首次引导显式禁用休眠恢复
# （/init 读到 RESUME=none 会设 noresume=y，不尝试恢复）。
mkdir -p "$STAGE/conf/conf.d"
install -m 644 ~/deepin_vduse_qcow2/conf.d_resume "$STAGE/conf/conf.d/resume"
chmod 755 "$STAGE/conf/conf.d"    # 与基础 initrd 里的目录权限一致
```

内容分四类：

| 类别 | 条目 | 作用 |
| ---- | ---- | ---- |
| 启动脚本与工具 | `conf/modules`、`scripts/qemu-vda`、`usr/bin/qemu-storage-daemon`、`usr/sbin/vdpa`、`usr/sbin/mount.ntfs3g`、`usr/sbin/exitrd_shutdown.sh` | initrd 阶段拉起 vduse 后端、挂载分区、关机清理 |
| resume 配置 | `conf/conf.d/resume`（取自仓库 `conf.d_resume`，`RESUME=none`） | 首次引导禁用休眠恢复，且不写入机器特定的 UUID / offset；系统装好后按第 4 节另行配置带 UUID 的 resume，`install.sh` 会保留它 |
| 动态库 | `libmnl` / `libnuma` / `liburing` 的 `.so` 及符号链接 | `qemu-storage-daemon` 的依赖 |
| 内核模块与索引 | 三个 `.ko` 加全部 13 个 `modules.*` | vduse 后端与 virtio 设备驱动，以及 modprobe 依赖表 |

`conf/modules` 明确写成两行，不要加 `vdpa`、`vhost_iotlb` 之类的显式加载——依赖由完整的 `modules.dep*` 自动解析：

```bash
printf 'vduse\nvirtio_vdpa\n' > "$STAGE/conf/modules"
```

### A.5 关键坑：目录条目必须打进去

**内核的 initramfs 解包器不会替文件自动创建父目录。** 基础 initrd 里本来就有 `kernel/drivers/virtio/`，所以 `virtio_vdpa.ko` 能正常解出；但它没有 `kernel/drivers/vdpa/`，如果增量包的 cpio 里只有 `.ko` 文件条目，这两个文件会被静默丢弃，启动时就是那句：

```
virtio_vdpa: Unknown symbol vdpa_unregister_driver (err -2)
```

排查时进 initrd shell 会发现 `kernel/drivers/vdpa/` 目录根本不存在，很容易误判成模块加载顺序或 `conf/modules` 的问题。

所以打包时用 `find . -mindepth 1`（把目录一起列出来），而不是 `find . -type f`，这就是下面命令的写法。同理，13 个 `modules.*` 索引文件也要从 `.new` 里原样带上，否则 modprobe 读到的还是基础 initrd 里那份不认识新模块的旧依赖表。

### A.6 打包、压缩、加零头

```bash
cd "$STAGE"
find . -mindepth 1 -print0 | \
  cpio --null -o --format=newc --quiet > \
  ~/initrd_delta/initrd.img-$V-delta.cpio

cd ~/initrd_delta
{
  printf '\0\0\0\0'
  lz4 -l -q -c initrd.img-$V-delta.cpio
} > initrd.img-$V-delta
```

三个细节：

- **`--format=newc`**：生成 `070701` 头的新 cpio 格式，内核 initramfs 解包器认识它；
- **`lz4 -l`**：LZ4 legacy 格式（magic `02 21 4c 18`），内核内置解压器直接支持，不需要用户态工具；
- **前 4 字节零**：GRUB 加载多个 `initrd` 文件时会在文件间按 4 字节对齐填充，开头这四个零保证 LZ4 流从对齐边界开始，内核解包器跳过零后能正确识别下一个压缩流。少了它，多段 initrd 的拼接可能解不开。

### A.7 校验

```bash
# 应输出 44：29 个文件/符号链接 + 15 个目录
tail -c +5 initrd.img-$V-delta | lz4 -dc - | cpio -t | wc -l

# 确认 vdpa 的目录条目和 .ko 都在
tail -c +5 initrd.img-$V-delta | lz4 -dc - | cpio -tv | grep 'drivers/vdpa'

# 确认 conf/modules 是两行
tail -c +5 initrd.img-$V-delta | lz4 -dc - | cpio -i --to-stdout conf/modules

# 确认 resume 是 RESUME=none（不能带 UUID / resume_offset）
tail -c +5 initrd.img-$V-delta | lz4 -dc - | cpio -i --to-stdout conf/conf.d/resume
```

把做好的文件放到 `/deepin_img/`，GRUB 里作为第二个 `initrd` 引用即可。增量包与内核版本是绑定的：换内核要用新版本那份 `.new` 重新走一遍上面的流程。
