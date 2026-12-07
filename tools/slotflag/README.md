# gbl-slotflag — 槽属性工具与用户态状态投影

一个 KernelSU 模块，两件事：

1. **AB 槽属性**：读写 `boot_a` / `boot_b` GPT 条目里的 Qualcomm 槽属性
   （优先级、active、重试计数、successful、unbootable），用来在台架上复现
   patch12 / patch13 的场景，而不是靠刷砖验证。实现在 `gbl slot`
   （`tools/gbl/src/commands/slot.rs`），模块里带的是同一个二进制。
2. **boot state 投影**：mode-2 默认不再打 patch11，ABL 会把真实的
   unlocked/orange 交给 Android；本模块在 **post-fs-data**（first-stage
   已做完决策、zygote 尚未启动）把三个属性投影回 locked/green，并且先把
   真实交接值记录到日志。

```
tools/slotflag/
├── build.sh                  # 交叉编译 + 校验 + 打包 dist/gbl-slotflag-<ver>.zip
├── webui-test.js             # jsdom 无头测试（node + npm i jsdom）
└── module/
    ├── module.prop
    ├── system.prop           # 三个属性（KernelSU 用 resetprop -n 加载）
    ├── post-fs-data.sh       # 记录真实 handoff 后覆盖
    ├── action.sh             # 管理器按钮：槽状态 + boot state
    ├── customize.sh
    ├── uninstall.sh
    ├── bin/gbl               # 打包时从 cargo 构建产物拷入
    ├── bin/slotctl           # WebUI/命令行包装（state|set|backup|backups|restore|bootstate）
    └── webroot/index.html    # WebUI：槽属性编辑 + boot state 卡片
```

## 投影的属性和时序

| 属性 | 值 |
| --- | --- |
| `ro.boot.vbmeta.device_state` | `locked` |
| `ro.boot.verifiedbootstate` | `green` |
| `ro.boot.flash.locked` | `1` |

KernelSU 的 post-fs-data 先跑各模块的 `post-fs-data.sh`，再加载
`system.prop`（等价 `resetprop -n --file`）。所以脚本先看到真实的
`ro.boot.*` 并把 `/proc/bootconfig`、`/proc/cmdline` 的相关行写进
`/data/adb/gbl-slotflag/bootstate.log`，随后 system.prop 覆盖它们；脚本自己
也用 `resetprop -n` 再写一次兜底。

`resetprop -n` 直接写属性区，是唯一能改已存在 `ro.*` 的方式。post-fs-data
阶段**绝不能**用 `setprop`（死锁），`build.sh` 会在打包时拒绝这种脚本，并
拒绝白名单以外的属性。

也可以不重启立即投影：`slotctl bootstate apply`（管理器里的 "Apply now"）。

`ro.boot.vbmeta.digest` / `ro.boot.vbmeta.size` 保持固件原值：摘要由 ABL
对整条 vbmeta 链计算，必须与 KeyMint 的 `verifiedBootHash`（`SET_VBH`）
一致，本模块只记录、不改写。日志里的 `pre`/`keep` 两行可用于确认没有其他
模块动过它。mode-2 的 EFISP 必须用 `--chain` 生成同一摘要，见
[docs/research/dsu-mode2-avb.md](../../docs/research/dsu-mode2-avb.md#mode-2-profile-的-vbh-必须覆盖整条-vbmeta-链)。

## 改不了什么

- `/proc/bootconfig`、`/proc/cmdline`（含 `oplusboot.verifiedbootstate`）、
  dmesg：仍含真实 unlocked/orange，读这些的检测不受影响。需要 cmdline
  伪装或内核层方案。
- `/sys/module/oplusboot/parameters/*`：Oplus 把真实状态作为模块参数加载。
- first-stage 的决策：DSU、AVB、FBE 已在 post-fs-data 之前完成，本模块不会
  修复也不会破坏它们——这正是把 patch11 拆出去的目的。
- TEE/KeyMint：mode-2 的 profile 伪装仍由 EFISP 负责。

## 构建与安装

```bash
cargo test --release -p gbl                  # 含 slot 的 13 个单测
bash tools/slotflag/build.sh                 # 需要 aarch64-linux-gnu-gcc
# dist/gbl-slotflag-v1.2.zip -> 用 KernelSU 管理器刷入
```

设备上验证：

```bash
adb shell getprop ro.boot.verifiedbootstate      # green
adb shell getprop ro.boot.vbmeta.device_state    # locked
adb shell cat /data/adb/gbl-slotflag/bootstate.log
adb shell su -c '/data/adb/modules/gbl-slotflag/bin/slotctl bootstate state'
```

`bootstate state` 会同时给出 `now.*`（应用后）、`handoff.*`（固件真实值）和
`log.*`（上次启动的日志尾部）。如果 `handoff` 里出现未覆盖的解锁痕迹
（例如 `ro.secureboot.lockstate=unlocked`），先确认原厂锁定机是否也发布该
属性且为 `locked`，再决定是否加入 `system.prop` 与 `build.sh` 白名单。
