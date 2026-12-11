# 深大助手 · AutoSZUWeb-macOS

深大助手把校园网认证和深大场地预约放进同一枚 Mac 菜单栏图标。可以预约图书馆、体育场馆和学生社区空间。这个仓库保留 AutoSZUWeb 的 macOS 内核、原有提交和 1.x 发布。深大助手 2.x 面向 Apple Silicon。

**[下载最新正式版](https://github.com/lany50/AutoSZUWeb-macOS/releases/latest)**　·　[从独立校园网工具迁移](assistant/docs/MIGRATION.md)　·　[查看所有版本](https://github.com/lany50/AutoSZUWeb-macOS/releases)

[v2.3.0 发布说明](docs/releases/2.3.0.md) · [下载 v2.3.0 安装包（DMG）](https://github.com/lany50/AutoSZUWeb-macOS/releases/download/v2.3.0/SZUAssistant-2.3.0-macOS-arm64.dmg)。已安装 v2.2.1 或 v2.0.0 的用户可在助手中点「检查更新」。

## 2.3.0 的改动

- 如果学校收到了预约、回执却未抵达，助手会只读核对同一账号、场地和时段。仍无法确认时可去学校记录查看，重新核对不会再次提交预约或打开支付。
- 图书馆暂时断网时会保留登录状态和上次可约信息。体育订单共用一份记录，同步失败的待支付数标为待核对，发起支付前会单独核验订单号。
- 学生社区预约现在能进入「我的预约」、菜单栏和到场提醒。第一次打开社区学校页面并匹配到已保存的本人账号后开始同步。不会从勾选时段或打开表单推断预约成功。
- 校园网状态变化时立即写入，空闲时每 30 秒更新一次。宿主仍检查进程状态，超过 90 秒未收到更新会提示状态过期。

## 安装

需要 Apple Silicon（M 系列）和 macOS 14 或更新版本。首次安装请下载 `SZUAssistant-版本号-macOS-arm64.dmg`，打开后将应用拖到「应用程序」，再从那里启动。仓库的 Source code 压缩包供开发者使用。

当前发布使用本地 ad-hoc 代码签名，没有 Apple Developer ID 签名，也未经 Apple 公证，首次打开可能被系统拦截。请从本仓库下载。可在下载目录执行 `shasum -a 256 SZUAssistant-*-macOS-arm64.dmg`，对照同一 Release 附带的 SHA256SUMS。确认来源与校验值后，若仍需系统批准，可在「系统设置 → 隐私与安全性」只对这个应用选择「仍要打开」。更新包和更新清单另有独立的 Ed25519 签名，由客户端自动校验。

第一次从独立版迁移需要手动安装。未迁移前，助手不会强行停止正在管理校园网的旧版，也不会删除其账号和设置。需要回退时可继续使用原来的 [1.x 安装包](https://github.com/lany50/AutoSZUWeb-macOS/releases/tag/v1.7.0-szu)。

## 日常使用

- **校园网**可看认证状态、启动本人配置的认证、主动诊断。新用户保存账号后再启用；同时运行旧校园网工具时，按界面提示选择哪个程序管理网络。
- **图书馆**按校区、日期、人数和早晚查看可约时段，核对实际起止时间后提交。**体育场馆**可筛选项目、场次、时间和场地。涉及付款时，助手定位到选中的学校订单，验证码及最终确认由本人完成。
- **学生社区空间**可从菜单栏「约学生社区空间」或主窗口的 `⌘5` 进入。按社区、类型筛选，或搜索「有钢琴」「面试」等关键词。选好场地和日期后，可勾选 1 至 4 个半小时时段，连续或分开均可。再点一次取消，底部会显示总时长。按「预约所选时段」一起办理。开启自动登录并已保存校园账号时，助手会尝试登录学校系统；本人确认使用须知后，助手会把所选时段带入学校表单。最终提交由本人完成。[更多使用说明](assistant/README.md#学生社区空间)
- **我的预约**汇总图书馆、体育场馆和已核对账号的学生社区预约。要核对社区订单原文，可从「学生社区空间 → 预约记录」打开学校页面。
- **软件更新**在菜单栏面板或「设置 → 通用」点「检查更新」。默认每天检查，自动下载并安装可在设置中开启。发现兼容的新版本后，Sparkle 校验并安排安装。检查更新会访问 GitHub，不向更新服务上传校园账号、密码或预约记录。

| 菜单栏快看 | 主窗口（演示数据） |
| --- | --- |
| ![菜单栏](assistant/docs/screenshots/v2.2/quick.png) | ![体育场馆](assistant/docs/screenshots/v2.2/sports.png) |

在[设置预览](assistant/docs/screenshots/v2.0/settings.png)中可以看到两个更新开关。截图来自不联网的演示模式，更新控件在此模式下置灰。

学生事务中心的场地服务、图书馆预约服务及其校外代理使用 HTTP。请在可信校园网或学校认可的安全接入方式下使用。如需登录，请先核对学校页面的域名。

## 与原作者版本怎么选

在 M 系列 Mac 上同时用校园网、场馆和图书馆，推荐下载本仓库的合并版。Windows 用户可以直接用原作者的 [v1.5.1](https://github.com/ATMLuck/AutoSZUWeb/releases/tag/v1.5.1)。Intel Mac 用户可以尝试该发行页标注为 Test 的 x86_64 包。两个项目分别编号，不能靠版本号判断哪一个更稳定。本版保留了 Mac 切网、唤醒后的恢复逻辑，并采纳了上游对认证失败日志的隐私改进。详见[逐项对照与验证范围](docs/UPSTREAM.md)。

## 从源码构建

在 Apple Silicon Mac 安装完整 Xcode 和 Command Line Tools。当前发布使用 Xcode 27.2，Swift 6。首次构建需要下载锁定版本的 Sparkle。

```sh
./assistant/scripts/build_release.sh
```

该脚本校验并编译本仓库的 C++/Objective-C++ 校园网内核，运行 Swift 测试，再将内核、依赖与许可装入 `assistant/dist/SZUReservationAssistant.app`。单独编译独立校园网工具可执行 `./build.sh`。运行内核测试可用 `AUTOSZUWEB_SKIP_UI_TESTS=1 ./test.sh`。发布版生成方法见[维护者发布说明](docs/RELEASING.md)。

## 项目与许可

校园网工具基于 [ATMLuck/AutoSZUWeb](https://github.com/ATMLuck/AutoSZUWeb)，保留原作者版权与 [MIT 许可](LICENSE)。本项目由个人维护，不是深圳大学官方软件。学校标识归原权利人，第三方依赖有各自的许可。详见[依赖声明](THIRD_PARTY_NOTICES.md)及 [Sparkle 许可](assistant/Resources/Distribution/LICENSE-Sparkle.txt)。报告问题时请遮盖个人账号、订单号、凭据及网络日志中的个人信息。
