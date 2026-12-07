# DSU 与 mode-2 的 first-stage AVB 兼容性

旧版 mode-2 默认启用 patch11，向 Android 交接 locked/green，会影响
first-stage init 的 DSU 校验策略。当前默认已改为不打 patch11，仍保留
TEE/SPU 的独立 profile 伪装。下文失败分析针对旧镜像或显式启用
patch11 的镜像；GBL 成功交接内核并不能排除后续状态交接问题。

fairlady 的一次失败已经定位到：缺少可信 GSI 公钥，独立 vbmeta 遭拒后
回退使用宿主系统的 hashtree 校验 GSI，最终 `/system` 挂载失败、PID 1
退出并触发 panic/watchdog。输入、校验结果和限制见
[实机转储验证记录](../archive/validation/2026-12-06-dsu-avb.md)。

## 为什么正常系统可启动，DSU 却失败

1. 失败时使用的 GBL mode-2 启用了 patch11b，将 orange/yellow 状态
   字符串重定向到 green。
   这覆盖 Android bootconfig 及 Oplus 命令行镜像等共同消费者。
2. AOSP `IsDeviceUnlocked()` 读取 `verifiedbootstate`，仅在 `orange` 时
   返回 true；`vbmeta.device_state` 或后续属性修改不能替代这个判断。
3. first-stage init 的 `UseDsuIfPresent()` 读取 DSU 元数据并映射 GSI。
   `TransformFstabForDsu()` 把 `/system` 块设备改为 `system_gsi`，同时将
   `avb_keys` 指向 ramdisk 中的 `/avb` 目录。
4. init 首先验证 GSI 自己的 AVB footer、vbmeta 签名及其公钥。若 ramdisk
   没有匹配的可信公钥，严格策略打印 `Unknown public key is not allowed`。
5. 当该 fstab 条目还保留原来的 `avb=vbmeta_system` 时，独立校验失败会
   回退到宿主 vbmeta handle 的 hashtree。块设备已替换为 GSI，描述符
   却来自宿主系统，数据布局和 root digest 通常不同。
6. verity 报校验失败并返回 EIO，init 无法挂载必要的 `/system`。PID 1
   退出使内核 panic；平台可继续触发 watchdog 和崩溃转储。

正常启动仍读取宿主 system，其 hashtree 与宿主 vbmeta 匹配，因此缺少
GSI 公钥不一定影响日常启动。`Fallback to built-in hashtree` 后的
`metadata block ... is corrupted` 也不能单独证明 GSI 文件损坏；必须
使用 GSI 自己的 AVB 元数据独立验证。

## 当前默认：分离系统状态与 TEE/SPU profile

`gbl patch --mode 2` 和 `efisp-package.py --mode 2` 默认不打
patch11a/11b/11c，设备端动态回退也不再以 `WantProfileSpoof` 启用它们。
TEE/SPU profile 及其有效性检查保持不变；manifest 仍为 `0x02`，没有
新增位或容器格式变更。在真实解锁设备上，Android 应沿用 ABL 原有的
unlocked/orange 交接，具体 bootconfig 和 DSU 启动结果仍需实机确认。
这不自动修改 vbmeta flags，也不保证任意 GSI 兼容。

若明确需要原 locked/green 交接，可在主机补丁或拼接时显式传入
`--mode 2 --require-patch11`，同时启用并要求 11a/11b/11c 全部成功。
该选项只影响主机准备的缓存 ABL；设备动态回退仍不打 patch11。
mode-0 / mode-1 拒绝该参数。

旧 EFISP 已缓存的补丁不能通过切换运行时模式撤销；必须使用正确的
原厂 ABL、新主机工具和新基础 EFI 重新拼接，不能只替换基础 EFI 后
复用旧 overlay。旧测试包和 recovery 预构建文件也不会自动更新。

## 保留 green 的替代修复：信任所选 GSI 的公钥

对签名、hashtree 完整且满足宿主 SPL 策略的 GSI，可补齐 first-stage
可见的 `/avb/<name>.avbpubkey`，保留显式启用 patch11 的 locked/green 交接。
此路径仍验证 GSI 的真实签名和其自己的 hashtree，不需要关闭 verity。

- 从用户明确选择的 GSI 的嵌入 vbmeta 提取原始 AVB 公钥 blob。格式是
  AVB RSA 公钥结构，不能直接拿 PEM、DER 或证书替代。
- 使用 `avbtool verify_image --image system.img` 验证嵌入签名和 hashtree。
  默认校验使用镜像自带公钥，能检查内容一致性，但不独立证明发行者身份；
  是否信任该发行者及该公钥仍是显式的输入选择。
- 公钥必须在 first-stage 挂载 `/system` 之前可读，通常作为当前版本的
  `init_boot` ramdisk 补充文件。目录采用 root:root、0755，公钥采用
  root:root、0644。
- 需要覆盖实际根目录切换：若 `androidboot.force_normal_boot=1` 使 init
  `SwitchRoot("/first_stage_ramdisk")`，对应输入路径是
  `first_stage_ramdisk/avb/<name>.avbpubkey`；不切换时是
  `avb/<name>.avbpubkey`。可在 ramdisk 两处放置相同公钥以覆盖两条路径。
  必须基于目标版本的实际 ramdisk 布局确认，而非只按文件名猜测。
- 保留原 ramdisk 的 init、KernelSU 入口、模块、fstab 和其他文件。
  修改 ramdisk 会改变 init_boot 内容与原厂 AVB 摘要，重打包时必须记录
  该事实及原有启动策略依赖；本修复不会获得 OEM 私钥或恢复原厂签名。
- `TransformFstabForDsu()` 使用 `/avb` 目录扫描，公钥文件名无需匹配
  原厂正常启动 fstab 中列出的 q/r/s 等历史 GSI 名称。

`/metadata/gsi/dsu/avb/` 中的副本服务于 DSU 安装时的公钥撤销检查；仅把
公钥放到该目录，不会满足启动时 ramdisk `/avb` 的信任检查。
`CopyDsuAvbKeys()` 的复制失败本身是非致命错误，不能把修复元数据目录
等同于修复 first-stage 公钥信任。

KernelSU 的常规 `post-fs-data`、`service.sh` 和启动后属性伪装发生得太晚，
无法挽救本例约 0.777 秒时的 first-stage 挂载失败。若通过 KSU 配合，
需要直接处理 ramdisk 或它的 early-init 路径。

## 补公钥之后还需要满足的条件

- GSI 的 footer、vbmeta 签名及 hashtree 必须完整。损坏、无签名或签名
  不一致的镜像不能仅靠添加公钥修复。
- 严格路径还执行 `IsStandaloneImageRollback()`：宿主和 GSI 的
  `com.android.build.system.security_patch` 必须存在，且 GSI 不得早于
  宿主。必须读取宿主 system 对应的 AVB 属性，不能用 init_boot SPL
  代替。签名属性不能在没有对应签名密钥时任意改写。
- 通过 `/system` 的 first-stage 挂载只解决此次明确的失败点；vendor
  兼容性、VINTF、加密、SELinux、其他 DSU 分区及 Android 后续启动仍需验证。
- 增加公钥会信任该密钥签署的符合策略的镜像，而不只是某一个文件的
  SHA-256。应明确记录所选公钥指纹。

## 参考实现：gbl_root_canoe 的 mode-2

对照 `1vivy/gbl_root_canoe` 的固定提交
`fdd087bdf072f443b6debe467c0cdb596a8f8477`。其当前 mode-2 已将 ABL 的
真实解锁视图与 KeyMint/SPU profile 分开：

| 通路 | 上游 mode-2 行为 |
| --- | --- |
| ABL 读取 DeviceInfo / VBDeviceInit | 保留真实 unlocked 状态；locked 投影仅在 mode-1 启用 |
| ABL 向 Android 生成启动状态 | 当前补丁集合不再改写 device_state 或强制 verifiedbootstate 颜色；在真实解锁设备上应沿用 unlocked/orange，仍需核对实际 bootconfig |
| KeyMaster 请求 | mode-2 重写 SET_ROT、SET_VERSION、SET_BOOTSTATE、SET_VBH，使用独立 profile |
| SPU 镜像 | mode-2 按同一 profile 重写 SPSS ShareKeyMintInfo |

最直接的设计声明位于
[SuperFbMenu.h:135](https://github.com/1vivy/gbl_root_canoe/blob/fdd087bdf072f443b6debe467c0cdb596a8f8477/submodules/uefi/edk2/QcomModulePkg/Application/LinuxLoader/SuperFbMenu.h#L135)：
`Keep ABL unlocked and project a locked/green KeyMint profile.`

生产实现依据：

- [VerifiedBootHook.c:309](https://github.com/1vivy/gbl_root_canoe/blob/fdd087bdf072f443b6debe467c0cdb596a8f8477/submodules/uefi/edk2/QcomModulePkg/Application/LinuxLoader/Hook/VerifiedBootHook.c#L309)：READ_CONFIG 的 locked 投影仅限 `SfbBootModeAblFakeLocked`；`VBDeviceInit` 的条件也相同。
- [QseecomHook.c:126](https://github.com/1vivy/gbl_root_canoe/blob/fdd087bdf072f443b6debe467c0cdb596a8f8477/submodules/uefi/edk2/QcomModulePkg/Application/LinuxLoader/Hook/QseecomHook.c#L126)：mode-2 选择 profile 重写；读取设备状态的 locked 投影只在 mode-1 选择。
- [SuperFbProfile.c:38](https://github.com/1vivy/gbl_root_canoe/blob/fdd087bdf072f443b6debe467c0cdb596a8f8477/submodules/uefi/edk2/QcomModulePkg/Application/LinuxLoader/Hook/SuperFbProfile.c#L38)：profile 验证要求 `IsUnlocked=0`、`Color=GREEN`。
- [SuperFbProfileRewrite.c:35](https://github.com/1vivy/gbl_root_canoe/blob/fdd087bdf072f443b6debe467c0cdb596a8f8477/submodules/uefi/edk2/QcomModulePkg/Application/LinuxLoader/Hook/SuperFbProfileRewrite.c#L35)：独立写入 KeyMaster 的锁状态、颜色、签名公钥摘要、版本及 SPL；SPSS 使用同类转换。
- [core.c:112](https://github.com/1vivy/gbl_root_canoe/blob/fdd087bdf072f443b6debe467c0cdb596a8f8477/submodules/patcher/src/patchs/core.c#L112)：当前 ABL 补丁入口不包含本项目 patch11a/11b 那种 locked/green 交接改写；旧 boot-state 特征仅供定位。
- [test_hooks.c:938](https://github.com/1vivy/gbl_root_canoe/blob/fdd087bdf072f443b6debe467c0cdb596a8f8477/submodules/uefi/tests/test_hooks.c#L938)：测试明确断言 mode-2 的 DeviceInfo 读取与 VBDeviceInit 仍得到 unlocked 状态。本次仅核对测试源码，未运行上游测试。

这比“只改 Android 颜色为 orange、仍强制 device_state=locked”更完整：
它保留系统侧真实状态，把 locked/green profile 限定在安全处理器通路。
本项目旧版同时启用 profile 和 patch11a/11b/11c；当前默认已拆开主机
缓存补丁和设备端动态回退的选择，profile 不再隐式启用 patch11。
这仍不能在运行时撤销已经打进旧缓存 ABL 的补丁。

源码能证明通路分离的实现存在；本次未找到可据以断言 fairlady DSU 已
实机验证成功的专项证据。上游通用 mode-2 行为不能直接替代本机 DSU、
原有密钥和数据解密验证。

## mode-2 profile 的 `vbh` 必须覆盖整条 vbmeta 链

KeyMint 的 `SET_VBH` 和 bootconfig 的 `androidboot.vbmeta.digest` 来自
同一个值。ABL 在 `VerifiedBoot.c` 的 `ComputeVbMetaDigest()` 里按顺序
对内存中的**每一个** vbmeta 镜像做 SHA-256：根 vbmeta 之后依次是链式
描述符指向的 `boot`、`dtbo`、`recovery`、`vbmeta_system`、
`vbmeta_vendor`。`avb_cmdline.c` 把同一摘要写成
`androidboot.vbmeta.digest`，并把各镜像大小之和写成
`androidboot.vbmeta.size`。

因此只在根 vbmeta 上算 `vbh` 的 profile 与设备不一致：安全处理器里的
值会和 `ro.boot.vbmeta.digest`（以及 attestation 的
`verifiedBootHash`）不同。只要检测方把两者放在一起比对，这就是一个
明显的篡改信号，即使 `verifiedbootstate` / `device_state` 属性已被
投影成 locked/green。

fairlady PLZ110（系统 17.0.1.200、ABL 16.0.5.701）实测：

| 口径 | 值 |
| --- | --- |
| 设备 `ro.boot.vbmeta.digest` | `9d6a1953…6d75046c` |
| 设备 `ro.boot.vbmeta.size` | 19520 = 8192 + 2368 + 2240 + 2240 + 2624 + 1856 |
| 仅根 vbmeta（旧 profile） | `c8f299d8…3dc3b640` |

工具已按链路计算，`--chain` 可重复传入，每项可以是独立的 vbmeta 镜像
或末尾带 AVB footer 的整分区镜像（按 footer 里的 offset/size 切片）：
`gbl mode2 derive|build --chain …`、`scripts/mode2-profile.py derive
--chain …`、`scripts/efisp-package.py --chain …`。省略 `--chain` 时，
若根 vbmeta 含链式描述符，工具会在 stderr 明确警告生成值不会匹配设备。
主机测试 `tests/host/124_mode2_chain_vbh.sh` 固定了切片、footer、
截断拒绝与 Python/Rust 一致性。

注意：链摘要取决于设备上实际的 `boot`/`dtbo`/`recovery`/`vbmeta_*`。
系统更新改变这些分区后，profile 的 `vbh` 必须用新镜像重新生成；该值
本身是公开摘要，不泄露签名私钥。

## 其他方案的取舍

| 方案 | 效果与限制 |
| --- | --- |
| 默认不打 patch11，保留 TEE/SPU profile | 当前选择；让 Android 沿用原状态，不再强制系统侧 locked/green，DSU 仍待实机验证 |
| 在 first-stage ramdisk 增加所选 GSI 公钥 | 对已签名且 SPL 兼容的 GSI，保留显式启用 patch11 时的 green 交接和真实内容校验 |
| 显式启用 patch11 | 主机使用 `--mode 2 --require-patch11`；旧 green 交接仍需匹配 first-stage 信任策略，设备动态回退不启用 |
| 全局关闭 AVB/verity 或改宿主 vbmeta flags | 改变更广的完整性策略，超出本次缺失公钥所需的修复范围 |
| 仅替换宿主公钥摘要/profile 或 mode-2 KeyMint 数据 | 不会把 GSI 公钥安装到 Android first-stage 的 `/avb` 信任集合 |

通用的“自动识别 DSU 后切换 bootconfig 状态”需要单独设计：DSU 的实际
选择发生在 init 读取 `/metadata/gsi/dsu` 后，通常比 bootloader 交接晚；
不能从普通 `_a` 槽启动或 `SnapshotMergeStatus` 推断是否使用 DSU。
因此当前采用无须识别 DSU 的统一默认策略，缓存 ABL 和动态补丁路径
均跳过 patch11，并保留显式启用时的 mode-2 边界。

## 验证边界

离线可验证 GSI 签名/hashtree、公钥 blob、ramdisk 文件放置和重打包前后
既有文件的一致性；这些不构成实机启动成功证明。实机验收应至少看到：

```text
DSU slot: ...
Created logical partition system_gsi ...
Returning avb_handle for '/system' with status: Success
```

并确认不再出现该分区的未知公钥拒绝、宿主 hashtree 回退和 verity EIO，
最后通过 DSU 运行属性及实际 system 挂载确认已进入所选 GSI。
按仓库设备安全要求，镜像部署和设备操作必须与用户协调；离线研究不隐含
授权刷写 init_boot、切槽或清除分区。

## 对照源码

以下以 AOSP `android16-release` 为对照；Oplus 定制 init 的全部实现并未
取得，应结合实际固件和日志验证，不能把源码对照当作逐字节等价证明。

- [util.cpp — IsDeviceUnlocked](https://android.googlesource.com/platform/system/core/+/refs/heads/android16-release/fs_mgr/libfs_avb/util.cpp)
- [fs_avb.cpp — IsAvbPermissive、IsPublicKeyMatching、LoadAndVerifyVbmeta](https://android.googlesource.com/platform/system/core/+/refs/heads/android16-release/fs_mgr/libfs_avb/fs_avb.cpp)
- [first_stage_mount.cpp — DSU、SPL 与 hashtree 回退](https://android.googlesource.com/platform/system/core/+/refs/heads/android16-release/init/first_stage_mount.cpp)
- [first_stage_init.cpp — ForceNormalBoot 与根目录切换](https://android.googlesource.com/platform/system/core/+/refs/heads/android16-release/init/first_stage_init.cpp)
- [fstab.cpp — TransformFstabForDsu](https://android.googlesource.com/platform/system/core/+/refs/heads/android16-release/fs_mgr/libfstab/fstab.cpp)
- [locked_handoff.rs — GBL patch11 实现](../../crates/patch-engine/src/mode2/locked_handoff.rs)
