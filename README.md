# XDS_nvme_pt 内核模块构建仓

本仓库只负责构建内核模块 `p2p_dev.ko`，不涉及用户态库。

不同内核版本要求模块的版本信息、配置和符号信息匹配，所以不能只编译一个
`p2p_dev.ko` 给所有机器使用。本仓库把每个目标内核需要的内核包地址、
校验值和构建参数，以及所有目标共用的 OLK-26.09 NDS 源码路径信息，
记录在 `targets.json` 中。运行 `build.sh` 即可完成下载、校验、解包、编译和产物检查。

## 快速使用

```bash
# 构建全部目标
./build.sh

# 只构建一个目标
./build.sh --target_id oe-22.03-sp4-216
./build.sh --target_id kylin-v10-sp2-25.45
./build.sh --target_id ubuntu-22.04-5.15.0-25

# 构建多个目标
./build.sh --target_id oe-22.03-sp4-216 --target_id kylin-v10-sp2-25.45

# 同时生成测试模块：CRC 版 p2p_dev-crc.ko
./build.sh --test --target_id oe-22.03-sp4-216

# 指定 make 并行数；默认是 CPU 核数的一半，最少 4
./build.sh --jobs 16

# 查看帮助
./build.sh --help
```

默认构建产物位置：

```text
ko/<target-id>/p2p_dev.ko
```

每个目标目录只放正常使用的 `p2p_dev.ko`。`--test` 生成的
`p2p_dev-crc.ko` 放在单独的：

```text
ko_test/<target-id>/
```

## 仓库文件

| 文件 | 作用 |
|---|---|
| `build.sh` | 唯一的构建脚本，负责检查环境、下载校验、解包和编译 |
| `targets.json` | 目标清单和 OLK-26.09 NDS 源码路径信息 |
| `olk-26.09/` | 指向 OLK-26.09 的 sparse submodule，只检出 NDS 相关路径 |
| `.gitignore` | 忽略本地缓存和生成目录 |
| `README.md` | 使用说明和原理说明 |

本地自动生成、不提交到 git 的目录：

| 目录 | 内容 | 能否删除 |
|---|---|---|
| `packages/` | 下载的 `kernel-devel` RPM 和 Ubuntu headers deb 缓存 | 可以，脚本会重新下载 |
| `work/kernel_tree/<target-id>/` | 解包后的发行版内核包内容 | 可以，脚本会重新解包 |
| `work/driver_build/<target-id>/` | 从 submodule 导出的 OLK NDS 源码、模块编译入口和编译生成的 `.o` 文件 | 可以，脚本会重新导出 |
| `work/logs/<target-id>.log` | 该目标 `make` 的完整输出 | 可以，下次构建会重写 |
| `ko/<target-id>/p2p_dev.ko` | 最终使用的正常模块 | 可以，重新编译即可 |
| `ko_test/<target-id>/` | 仅 `--test` 生成的 `p2p_dev-crc.ko` 测试模块 | 可以，不影响正常产物 |

## 原理

### 1. 为什么需要下载发行版内核包

编译一个内核模块，除了驱动自己的源码，还必须知道目标内核的以下信息：

- 内核配置 `.config`；
- 内核头文件；
- 内核导出的符号和版本 CRC；
- 编译内核模块用的 kbuild 脚本。

这些文件由发行版的 `kernel-devel` 包或 Ubuntu 的 `linux-headers` 包提供。
把包解包后会得到一棵目录树，里面包含：

```text
Makefile
.config
include/generated/autoconf.h
include/config/kernel.release
Module.symvers
scripts/
```

这棵用于编译模块的内核构建树，脚本里简称为 **`KSRC`**。
`KSRC` 不是一个单独的文件，而是一个目录，里面有目标内核的头文件、配置和
编译脚本。

`work/kernel_tree/<target-id>/` 下面保存的就是解包后的内容，其中
`targets.json` 里的 `ksrc` 字段指向真正作为 `KSRC` 使用的子目录。

Ubuntu 没有 RPM，所以每个 Ubuntu 目标需要两个 deb：

- `linux-headers-<版本>_..._all.deb`：公共头文件；
- `linux-headers-<版本>-generic_..._arm64.deb`：generic flavor 的配置、
  符号表和顶层构建文件。

两个 deb 都解包后才能组成完整的 `KSRC`。

### 2. 为什么不同内核要分别编译

内核模块加载时会检查模块里的 `vermagic` 字段，例如：

```text
5.10.0-216.0.0.115.oe2203sp4.aarch64 SMP mod_unload modversions aarch64
```

它包含内核版本、SMP、preempt、modversions 和 CPU 架构等信息。不同发行版
或不同内核版本通常不能共用同一个 `.ko`，所以每个目标要使用自己的 `KSRC`
单独编译。

`targets.json` 中每个目标记录的字段：

| 字段 | 含义 |
|---|---|
| `id` | 目标唯一标识，用于命令行参数和输出目录 |
| `distro` | 发行版名称，用于显示 |
| `target_arch` | 目标 CPU 架构，例如 `arm64` |
| `kernel_release` | 目标内核版本 |
| `ksrc` | 解包后的内核构建树相对路径 |
| `flavor` | 驱动兼容头类型：`openeuler`、`kylin` 或 `ubuntu` |
| `packages` | 需要的包、下载地址、大小和 SHA256 |

### 3. 编译命令做了什么

脚本先更新 `olk-26.09/` sparse submodule，再导出所需路径到
`work/driver_build/<target-id>/`，生成外部模块编译用的 `Makefile`，然后
调用内核的 kbuild：

```bash
make -C <KSRC> M=<驱动源码目录> \
	KERNEL_FLAVOR=<flavor> ARCH=<目标架构> \
	CROSS_COMPILE=<交叉编译器前缀> p2p_dev.ko
```

其中：

- `-C <KSRC>`：进入目标内核的构建树；
- `M=<驱动源码目录>`：告诉 kbuild 外部模块源码在哪里；
- `ARCH`：目标架构；
- `CROSS_COMPILE`：交叉编译器前缀，只有在需要交叉编译时才设置；
- `KERNEL_FLAVOR`：选择驱动里的 `compat_*.h` 兼容头；
- `p2p_dev.ko`：只编译正常模块，不编译测试用的 CRC 版本。

OLK 的驱动源码位于 `drivers/nds/`，UAPI 头位于
`include/uapi/linux/nds_p2p.h`。`export_src()` 生成的 `Makefile` 通过 `-I`
把导出的源码目录里的 UAPI 目录加入头文件搜索路径，并把 `drivers/nds/` 下的
源文件组合成 `p2p_dev.ko`。

编译完成后，脚本用 `modinfo` 检查模块名和 `vermagic`，确认内核版本和架构
都匹配，再把模块复制到 `ko/<target-id>/p2p_dev.ko`。

### 4. 为什么需要 qemu 和 sysroot

`kernel-devel` 包里自带一些预编译好的构建工具，例如：

```text
scripts/basic/fixdep
scripts/mod/modpost
```

当前主机是 x86_64，而目标内核是 arm64 时，这些工具是 aarch64 程序，不能
直接在 x86_64 主机上运行。所以跨架构编译需要：

- `qemu-aarch64-static` 用户态模拟器；
- 内核里的 binfmt_misc 注册项，让系统自动用 qemu 执行 aarch64 程序；
- 一个包含 aarch64 动态库的 sysroot，通过 `QEMU_LD_PREFIX` 指定。

脚本会自动检查这些条件并尝试常见路径。如果主机架构和目标架构相同，例如
x86_64 主机编译 x86_64 目标，就不需要交叉编译器、qemu 和 sysroot。

### 5. 为什么只拉取 NDS 相关源码

编译 `p2p_dev.ko` 只需要 NDS 驱动、UAPI 头文件和用户态库这些路径，不需要
OLK-26.09 的其余内核源码，也不需要完整的提交历史。OLK-26.09 是完整内核
仓库，直接 clone 或 checkout 整个 submodule 会下载完整仓库历史和整个
工作区，占用大量网络和磁盘空间。因此构建仓使用指向
`https://atomgit.com/openeuler/kernel.git` 的 sparse submodule，并通过
`targets.json` 的 `source.paths` 配置 sparse-checkout，只检出 NDS 相关
路径。

`.gitmodules` 声明 submodule 的地址是
`https://atomgit.com/openeuler/kernel.git`，目标分支是
`openEuler-26.09`，并设置：

- `shallow = true`：使用 submodule 相关命令时按浅克隆处理；
- `update = none`：直接执行 `git submodule update` 时跳过该 submodule，
  避免拉取整套内核。

构建时 `build.sh` 自动完成 submodule 初始化或更新：

1. 如果 `olk-26.09/` 不存在，使用 partial clone 初始化 submodule；
2. 按 `targets.json` 的 `source.paths` 配置 `git sparse-checkout`；
3. 执行 `git fetch --depth 1 --filter=blob:none origin openEuler-26.09`：
   `--depth 1` 只取该分支最新 commit，`--filter=blob:none` 只取 commit 和
   目录树（tree）元数据，不下载文件 blob；
4. 检出该 commit 时，Git 按 sparse-checkout 规则只检出 `source.paths`
   中的路径，并按需拉取这些路径对应的文件 blob；同时强制丢弃本地修改、
   清理未跟踪文件，最后由 `build.sh` 复制这些路径到构建目录。

每次构建都会按上述步骤获取一次 `openEuler-26.09` 最新 commit，不需要额外
的同步脚本，也不需要在 `targets.json` 中固定 commit。`targets.json` 的
`source` 字段记录路径、分支和过滤目录：

```json
"source": {
  "path": "olk-26.09",
  "repo": "https://atomgit.com/openeuler/kernel.git",
  "branch": "openEuler-26.09",
  "paths": ["drivers/nds", "include/uapi/linux/nds_p2p.h",
            "tools/include/uapi/linux/nds_p2p.h", "tools/lib/nds"]
}
```

导出源码时直接复制 sparse checkout 中的 `source.paths` 路径到
`work/driver_build/<target-id>/`，并生成外部模块编译用的 `Makefile`。
导出过程不会触发 git 懒加载其他内核文件，`olk-26.09/` 工作区保持为最新
OLK commit。

`tools/lib/nds/` 保存了 OLK 里的用户态库源码；本仓库的 `build.sh` 仍然只
构建 `p2p_dev.ko` 和 `p2p_dev-crc.ko`。

### 6. 包下载和校验

`packages/` 只是本地缓存，不提交到 git。`targets.json` 记录了每个包的
官方下载地址、文件大小和 SHA256：

1. 已有包先检查大小和 SHA256，匹配就直接使用；
2. 缺失或不匹配时下载到 `<文件名>.part`，失败会自动重试和断点续传；
3. 下载完成后再次检查大小和 SHA256，匹配才改名为正式文件；
4. 校验失败或所有地址都下载失败时直接报错，不会继续编译。

包里如果提供的是 RPM，使用 `rpm2cpio` 和 `cpio` 解包；如果是 deb，使用
`ar` 取出 `data.tar.*`，再按压缩格式用 `tar` 解包。所有解包操作都在
`work/kernel_tree/` 下完成，不需要 root 权限，也不会安装到系统里。

如果要把包放到镜像，设置 `PACKAGE_MIRROR_URL`，脚本会先尝试镜像地址：

```bash
PACKAGE_MIRROR_URL=https://example.com/packages \
	./build.sh
```

### 7. 测试模块 `p2p_dev-crc.ko` 是干什么的

正常运行只需要 `p2p_dev.ko`。`--test` 会额外构建 CRC 测试模块，放在
`ko_test/<target-id>/p2p_dev-crc.ko`，不会放进 `ko/<target-id>/`。

它是用额外编译参数 `KCFLAGS=-DCALC_CRC32` 重新编译出来的 `p2p_dev.ko` 副本。
开启 `CALC_CRC32` 后，驱动会在读写数据时计算 CRC32，供测试程序核对数据
是否完整。因为会增加额外计算，影响性能，所以不用于正常环境，只用于
读写和回读校验测试。

默认模式不构建它，正常输出目录里只有 `p2p_dev.ko`。

## 主机依赖

构建和同步源码需要：

```text
jq
curl
git
make
sha256sum
tar
zstd
ar
rpm2cpio
cpio
modinfo
```

跨架构编译还需要对应架构的交叉编译器和 qemu-user，例如 x86_64 主机构建
arm64 目标时需要：

```text
aarch64-linux-gnu-gcc
qemu-aarch64-static
aarch64 sysroot
```

环境变量：

| 变量 | 含义 |
|---|---|
| `BUILD_JOBS` | 每个目标 make 的并行数，默认 CPU 核数的一半，最少 4 |
| `CROSS_COMPILE` | 交叉编译器前缀，不设置时按目标架构自动选择 |
| `HOSTCC` / `HOSTCXX` | 构建目标内核时在主机上运行的工具编译器 |
| `HOSTCFLAGS` | host 编译参数，默认 `-fcommon` |
| `QEMU_LD_PREFIX` | 跨架构时使用的 sysroot |
| `PACKAGE_MIRROR_URL` | 包镜像目录 |

## 目标列表

当前共 16 个目标：

- openEuler 24.03 LTS SP4：`6.6.0-159.4.3.154.oe2403sp4.aarch64`
- openEuler 24.03 LTS SP1：`6.6.0-72.0.0.76.oe2403sp1.aarch64`
- openEuler 22.03 LTS SP4：`5.10.0-302.0.0.205.oe2203sp4.aarch64`
- openEuler 22.03 LTS SP4：`5.10.0-216.0.0.115.oe2203sp4.aarch64`
- openEuler 22.03 LTS SP4 64K：`5.10.0-244.0.0.147.oe2203sp464kb.aarch64`
- openEuler 22.03 LTS SP1：`5.10.0-136.12.0.86.oe2203sp1.aarch64`
- openEuler 22.03 LTS：`5.10.0-60.18.0.50.oe2203.aarch64`
- Kylin V11：`6.6.0-32.12.v2505.ky11.aarch64`
- Kylin V11：`6.6.0-32.7.v2505.ky11.aarch64`
- Kylin V10 SP3 2403：`4.19.90-89.11.v2401.ky10.aarch64`
- Kylin V10 SP3：`4.19.90-52.22.v2207.ky10.aarch64`
- Kylin V10 SP2：`4.19.90-25.45.v2101.ky10.aarch64`
- Kylin V10 SP2：`4.19.90-24.4.v2101.ky10.aarch64`
- Kylin V10 GFB：`4.19.90-25.10.v2101.ky10.aarch64`
- Ubuntu 22.04：`5.15.0-118-generic`
- Ubuntu 22.04：`5.15.0-25-generic`

查看完整字段：

```bash
jq -r '.targets[] | [.id, .distro, .kernel_release, .flavor] | @tsv' targets.json
```

## 包来源和许可

包从发行版官方仓库下载，未做修改：

- openEuler：`repo.openeuler.org`，RPM 元数据 License 为 `GPLv2`；
- Kylin：`update.cs2c.com.cn`，RPM 元数据 License 为
  `GPLv2 and Redistributable, no modification permitted`；
- Ubuntu：`archive.ubuntu.com` 和 Launchpad，头文件包内 copyright
  文件说明为 GPLv2。
