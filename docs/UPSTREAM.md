# 上游 AutoSZUWeb 对照

2026 年 12 月 10 日核对。原作者 ATMLuck 的最新正式发布是 [v1.5.1](https://github.com/ATMLuck/AutoSZUWeb/releases/tag/v1.5.1)，发布于 12 月 6 日，对应[提交 e62f525](https://github.com/ATMLuck/AutoSZUWeb/commit/e62f525b6f86ef25227b0a37fea20583658c1905)。当天随后的 [main 快照 93e412e](https://github.com/ATMLuck/AutoSZUWeb/tree/93e412e7c434fbbb6f094c338606616741a69490) 多了两笔提交，其中一笔改 Windows 下载通道，一笔更新说明。下表以本项目原有的 macOS 内核 1.7.6-szu 为基线。两条维护线分别编号。

## 本次吸收的修复

**1.7.7-szu 限制了校园门户回复中可以进入日志和界面的内容。** 上游在[完整 CLI 提交](https://github.com/ATMLuck/AutoSZUWeb/commit/66d12fd4791b4cdc9597f5e79e026057bd5d9a0d)里，同时收紧了教学区和宿舍区的错误消息。1.7.6-szu 已会遮盖当前账号、密码及其编码形式，但门户还可能返回与这两个字段无关的私有文字。

本版在内存里依据原回复区分密码错误、账号受限、服务端故障等情况，沿用各自的重试和停止条件。用户看到的是本地定义的结果说明。宿舍区仅额外保留短数字状态码，教学区保留已识别的 E2901，HTTP 状态和传输错误仍可用于诊断。门户的自由文本不会作为认证拒绝原因传到状态栏、事件或日志。这项变更不迁移凭据，也不改变是否提交认证的判断。诊断中原有的本机网络信息仍应在分享前核对。

## 其余差异与取舍

| 范围 | 上游证据 | 本项目处理 |
| --- | --- | --- |
| 认证与断网恢复 | [v1.4 至 v1.5.1 源码差异](https://github.com/ATMLuck/AutoSZUWeb/compare/5a43d4f1d4e740fa8050f498e0c39c6e16922fca...e62f525b6f86ef25227b0a37fea20583658c1905)中，SRun 和 ePortal 的协议文件改动集中在输出消息。[上游运行说明](https://github.com/ATMLuck/AutoSZUWeb/blob/93e412e7c434fbbb6f094c338606616741a69490/README.md)描述了先试教学区、再回退宿舍区的工作方式。 | 保留本项目的门户识别、切网取消、直接联网复核与恢复策略。这些与宿主状态同步相关，升级无需更换认证流程。 |
| CLI 与配置 | [v1.5.1 CLI](https://github.com/ATMLuck/AutoSZUWeb/blob/e62f525b6f86ef25227b0a37fea20583658c1905/src/commands.cpp)增加状态、配置、后台管理和 JSON 输出。[最后一笔变更](https://github.com/ATMLuck/AutoSZUWeb/commit/e62f525b6f86ef25227b0a37fea20583658c1905)还细化了凭据写入失败的信息。 | 已有状态、只读诊断、凭据保存、显式认证和后台管理命令，配置写入保留未知字段，沿用本机原有数据及加密密钥。宿主调用的指令和退出码保持兼容。此次无需引入另一套命令注册或改写存储格式。 |
| 测试隔离 | [e62f525 的 CLI 测试](https://github.com/ATMLuck/AutoSZUWeb/blob/e62f525b6f86ef25227b0a37fea20583658c1905/tests/cli_integration.py)把临时 shell 目录与 macOS 安全服务使用的 HOME 分开。 | 现有 CLI 回归已将命令链接、数据和 LaunchAgent 定向到临时目录，保留实际 HOME 供系统框架定位。保留这一隔离方式。本次另补充了针对认证回复的合成样例。 |
| macOS 更新及签名 | [v1.5.0 更新实现](https://github.com/ATMLuck/AutoSZUWeb/commit/a3b86838320c9c090dee4e2cab7236abcb843d00)区分平台策略。[启动检查与提示](https://github.com/ATMLuck/AutoSZUWeb/commit/b5a66a7a1a71484f51cb99847760e67b3b7a33ab)在上游独立 Mac 程序启动时检查一次新版，发现后请用户前往发布页。[打包回归](https://github.com/ATMLuck/AutoSZUWeb/commit/04144f7393fa10263ab9901740cd5ffceba79c32)演练安装后的启动与恢复。 | 助手和嵌入内核作为同一应用更新。宿主使用 Sparkle 和本项目自己的签名更新清单。内核无需另查上游版本、弹更新窗口或自行替换可执行文件。本版沿用了从打包产物验证的思路，新增离线换包、启动和损坏回退测试。两者的签名格式、版本通道和信任密钥各自独立。 |
| 平台与最近提交 | [WinHTTP 提交](https://github.com/ATMLuck/AutoSZUWeb/commit/82b92196c1b7efc954a28becbd0aac809df46390)改动 Windows 签名更新下载；[后续说明](https://github.com/ATMLuck/AutoSZUWeb/commit/93e412e7c434fbbb6f094c338606616741a69490)记录当前能力。上游 v1.5.1 发布中有 Windows x64 正式文件及名称标明 Test 的两种 Mac 架构压缩包。 | 本发行的内核和随包动态库均为 arm64，最低部署目标为 macOS 14。Windows 下载改动不应用于本项目，Intel 支持须有单独的工具链、依赖和实机验证。 |

## 验证与后续同步

内核的教学区回归分别模拟挑战阶段和登录阶段的拒绝，检查故障分类保持不变且不显示虚构的私有文本。宿舍区回归覆盖合法数字状态码、文本状态字段和过长字段。可运行根目录的 `./test.sh` 和 `./build.sh` 复核。本次核验在禁用外网的临时目录编译了全部 20 个测试程序，运行其中 18 个，另外两个图形交互程序仅验证编译。认证回复和 HTTP 服务使用合成数据或本机回环，不需要学校账号。随后重建了 1.7.7-szu 安装包中的内核并验证签名。未进行真实校园网认证。

更新安装另用 Sparkle 2.10.1 的验证器和安装器做了隔离测试。两个临时应用使用同一更新公钥和 bundle ID，分别做 ad-hoc 签名，代码签名哈希不同。正确的清单和 ZIP 通过验证，清单改动一字节后被拒绝。安装器把临时目录中的旧版换成新版，替换后的可执行文件与新包一致。该项测试不涵盖 Gatekeeper、设备管理策略或系统权限弹窗。

后续同步应保留仓库内的 `src-tree/src/srun.cpp`、`src-tree/src/web.cpp`、`src-tree/include/eportal_response.h` 及对应测试。请从新的上游提交逐项比较并重建随包内核。直接复制早于 1.7.7-szu 的源码目录或旧版二进制会重新带回原有的日志行为。
