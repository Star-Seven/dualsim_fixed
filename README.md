# dualsim_fixed

Exynos 9825 / One UI 9.5 双卡 vendor 配置补丁。

当前验证环境：`SM-N976N (d2xks)` + One UI 9.5 / Android 17 (API 37)。
补丁只处理双卡所需的 vendor 配置、SIM 槽位属性和 modem 辅助服务，不替换整个 vendor。

## 快速使用

```bash
# 只检查，不修改
./apply.sh --check /path/to/rom-tree

# 先看会改什么
./apply.sh --dry-run /path/to/rom-tree

# 正式应用
./apply.sh /path/to/rom-tree
```

`rom-tree` 可以是：

```text
rom-tree/
├── system/
│   └── system/        # Star7ROM 的 work_dir 布局
├── vendor/
└── configs/           # 可选，存在时自动补 fs_config / file_context
```

也支持普通分区目录：

```text
rom-tree/
├── system/            # 直接是 /system
└── vendor/
```

应用后可以重新打包，或直接把 work_dir 交给现有 ROM 构建流程。

## 它改什么

| 位置 | 改动 |
| --- | --- |
| `vendor/build.prop` | 写入 `ro.multisim.simslotcount=2` |
| `vendor/etc/init/init.vendor.rilchip.rc` | 删除单卡专用的 `ril-daemon1` service |
| `vendor/etc/init/init.vendor.rilcommon.rc` | 删除 `simslotcount=1` 时停止 `ril-daemon1` 的动作，补上 `ro.telephony.sim_slots.count` 属性传递 |
| `vendor/bin/secril_config_svc` | 替换为双卡配置服务 |
| `system/bin/zToolBoot`、`loideptraiboot`、`zToolD` | 安装无信号辅助服务 |
| `system/etc/init/*.rc` | 安装辅助服务启动脚本 |
| `configs/fs_config-*`、`configs/file_context-*` | 补文件权限和 SELinux 标签 |

所有 payload 都在 `payload/`，校验和见 `payload/SHA256SUMS`。

## 前置条件

`apply.sh --check` 会检查：

- vendor VINTF manifest 引入 `radio_manifest_ds.xml`
- radio / sehradio manifest 声明 `slot2`
- vendor 有 `rild`、`libsec-ril.so`、`libsecril-client.so`、`libSemTelephonyProps.so`、radio 1.5/1.6、radio config 1.3
- `init.baseband.rc` 处理 `ro.vendor.multisim.simslotcount`
- system 的 `compatibility_matrix.device.xml` 声明 `android.hardware.radio` 和 `slot2`

不满足时脚本直接退出，不会写入。

## FAQ

### 这是什么？

把当前已验证的双卡配置从 ROM 构建树中抽出来，做成可直接应用到任意已解包 ROM 目录的独立补丁。

### 为什么单独建仓库？

双卡配置只涉及少量 vendor/init 文件和三个辅助二进制。放在独立仓库里可以固定 payload 哈希、单独更新，也方便其他 ROM 或构建脚本复用，不必跟着主 ROM 仓库一起变动。

### 支持哪些设备？

当前只在 `SM-N976N (d2xks)` + One UI 9.5 上验证。
Exynos 9825 Note10 系列的 vendor 结构相近，但其他机型必须先跑 `--check`，再在设备上验证。不要把补丁当作所有三星机型的通用双卡开关。

### 会不会影响单卡？

不运行补丁时完全不影响。
运行后会强制发布 2 个 SIM 槽位，所以只应该用在确实有双卡硬件/双卡 vendor 栈的机器上。

### 需要 Magisk 或 root 吗？

构建阶段不需要。
`zToolD` 的 rc 使用 `u:r:su:s0`，目标 ROM 需要 KernelSU-Next 或等价的 `su` 域；如果 ROM 没有 root，使用：

```bash
./apply.sh --no-helpers /path/to/rom-tree
```

这样只安装 vendor 双卡配置，不安装 zTool 辅助服务。

### zToolBoot、loideptraiboot、zToolD 是做什么的？

它们是当前双卡配置配套的无信号辅助服务，用来处理 modem 初始化后的状态同步。
默认会安装；如果目标 ROM 不需要，或者没有 `su` 域，使用 `--no-helpers` 跳过。

### 为什么还要改 init.vendor.rilcommon.rc？

只替换 `secril_config_svc` 不够：

- 单卡 init 会在 `simslotcount=1` 时停掉 `ril-daemon1`
- Settings/Telephony 读取的是 `ro.multisim.simslotcount` 和 `ro.telephony.sim_slots.count`

所以脚本同时清理单卡动作，并补上槽位数量传递。

### 为什么不直接替换整个 vendor？

当前配置只用到少量 SIM 相关文件。整包替换会把音频、相机、AI、display、cpuset 等无关差异一起带进来，风险更大，也不方便审查。

### 可以只手动复制文件吗？

可以。`payload/` 是最终文件，`configs/*.add` 是对应的权限/SELinux 片段。
但建议至少用 `--check` 验证目标 vendor 的 radio 前置条件，否则只复制文件可能在开机后仍然只有单卡。

### 怎么回滚？

脚本第一次修改文件时会保留：

```text
vendor/build.prop.dualsim.bak
vendor/etc/init/init.vendor.rilchip.rc.dualsim.bak
vendor/etc/init/init.vendor.rilcommon.rc.dualsim.bak
```

恢复这些文件即可。
如果目标目录是 git 管理的，也可以直接 `git checkout` 对应文件。
`--no-backup` 会关闭备份。

### 怎么验证双卡生效？

构建并刷入后检查：

```bash
getprop ro.multisim.simslotcount
getprop ro.telephony.sim_slots.count
getprop ro.vendor.multisim.simslotcount
```

预期前两个为 `2`。
再到设置里确认两张 SIM 都能识别，并检查移动网络/通话/短信。

### 重复运行会叠加吗？

不会。脚本是幂等的：

- `build.prop` 属性会替换为 `2`
- init 块只在存在时删除
- 槽位传递只在缺失时追加
- `fs_config` / `file_context` 条目去重

### 为什么 payload 有固定哈希？

防止误用旧版或不完整的 `secril_config_svc` / zTool 文件。
`apply.sh` 在写入前会执行 `sha256sum -c payload/SHA256SUMS`，不匹配直接退出。

### 这个仓库和主 ROM 仓库是什么关系？

它是从主 ROM 的双卡实现中抽出的独立版本。
主 ROM 继续按自己的构建流程使用；这个仓库用于复用、审查和单独分发。两边 payload 更新时应保持哈希一致。

## 目录结构

```text
.
├── apply.sh
├── configs/
│   ├── file_context-system.add
│   ├── file_context-vendor.add
│   ├── fs_config-system.add
│   └── fs_config-vendor.add
├── payload/
│   ├── SHA256SUMS
│   ├── system/
│   │   ├── bin/
│   │   └── etc/init/
│   └── vendor/bin/
└── tests/
    └── test_apply.py
```

## 测试

```bash
python3 -m unittest discover -s tests -v
```

测试会构造一个最小 ROM 树，覆盖：

- `--check` 不写文件
- 正式应用后的 payload、属性、init 和 metadata
- 幂等重复执行
- `--no-helpers`
- `--dry-run`
- 缺少 `slot2` 时中止

## 许可

脚本和文档使用 MIT。
`payload/` 中的 Samsung vendor 二进制来自设备固件，仅用于对应设备的 ROM 修改，权利归原厂所有。
