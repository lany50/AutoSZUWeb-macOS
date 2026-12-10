# 发布合并版

1. 更新 `assistant/SZUReservationAssistant.xcodeproj` 的 `MARKETING_VERSION` 和 `CURRENT_PROJECT_VERSION`。每次发布，后者必须高于上一公开版。提交源码，确保远端 main 指向用于构建的提交。
2. 在维护者的 Apple Silicon Mac 上运行 `./assistant/scripts/build_release.sh`。新版本沿用 `com.szu.reservation-assistant` 的 bundle ID、应用文件名、更新清单地址和公钥。
3. 在提交前准备好对应版本的 Markdown 说明，然后执行以下命令。签名工具锁定为 Sparkle 2.10.1 并核对其 SHA-256。默认只在本机准备发行物；最后一行才上传并设为 GitHub 最新正式发布。

```sh
export SZU_RELEASE_NOTES="$PWD/docs/releases/2.0.0.md"
./assistant/scripts/create_update.sh
./assistant/scripts/publish_update.sh 2.0.0 "$SZU_RELEASE_NOTES"
```

维护者私钥由 Sparkle 的 `generate_keys` 保存在钥匙串，账号名为 `com.szu.reservation-assistant.updates`。脚本只使用已匹配的原密钥。**不要重新生成密钥、提交私钥、把密钥放进发布包，或手工改写已签名 XML。** 换发布机时，应通过 Sparkle 官方工具安全转移原钥匙串条目；离线备份由维护者保管。

每个正式 Release 都必须同时附上已签名的 `appcast.xml`、带版本的 arm64 ZIP、DMG 和 `SHA256SUMS`。清单中的 ZIP 地址固定到该 tag，客户端则从 `releases/latest/download/appcast.xml` 检查最新清单。发布脚本先创建草稿并验证 GitHub 上传摘要，再整体公开。勿将没有 appcast 的独立版或实验版本标为 Latest。

目前未使用 Apple Developer ID 证书或公证。Ed25519 签名验证应用更新，不能代替首次安装的 Apple 公证。不要在项目文档中要求全局关闭系统的安全检查。

## 检查实际发行物

解压带版本号的 ZIP 后，把得到的应用路径传给 `assistant/scripts/test_packaged_app.sh`。可选的第二个参数是上一个发行版的解压副本。测试在独立的临时目录换包、启动并验证回退，不访问校园网。公开发行包须来自干净的 Git 提交，发布脚本会比对包内记录的源码提交、远端 main、版本号和清单。

发布后可运行以下命令验证正式更新地址。SDK 路径指向签名工具压缩包内带 Headers 的 Sparkle.framework。第二条用旧构建号模拟已具备更新功能的客户端，只检查能否发现新版。

```sh
python3 assistant/scripts/probe_update.py "$APP" --sdk-framework "$SPARKLE_SDK/Sparkle.framework"
python3 assistant/scripts/probe_update.py "$APP" --sdk-framework "$SPARKLE_SDK/Sparkle.framework" --as-build 7
```
