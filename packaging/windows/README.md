# 云弦 Windows x64 发布

[个人使用手册](Manual.txt) · [安装脚本](Yunxian.iss) · [阶段计划](../../docs/roadmap.md)

## 构建

本机验证环境为 Windows 11 Pro 25H2、Flutter 3.50.3、Dart 3.14.3、Visual Studio C++ x64、Windows SDK、.NET Framework 4.x 和 Inno Setup 6.7.4。先按仓库内的构建说明准备固定内核和区域数据。以下命令从仓库根目录运行。使用其他 Flutter SDK 时把它的目录传给 `-FlutterRoot`。本机缓存使用 pub.flutter-io.cn，首次下载需与锁文件来源和校验值一致。

```powershell
$env:Path = "$((Resolve-Path .flutter-sdk\flutter\bin).Path);$env:Path"
$env:PUB_CACHE = (Resolve-Path .flutter-sdk\pub-cache).Path
$env:PUB_HOSTED_URL = 'https://pub.flutter-io.cn'
Push-Location client
flutter pub get --offline --enforce-lockfile
flutter analyze --no-pub
flutter test --no-pub
Pop-Location
$iscc = 'E:\buildTools\Inno\Inno6\ISCC.exe'
.\packaging\windows\build.ps1 -IsccPath $iscc
```

编译前从托盘退出从构建目录运行的客户端。默认脚本先执行 `flutter build windows --release --no-pub`，再用系统 x64 C# 编译器构建 `YunxianBackup.exe`。若已经单独编译过同一份源码，可加 `-SkipBuild`。版本取自 `client/pubspec.yaml`。Flutter、Dart、依赖图及二进制需来自同一次构建。先结束测试再打包，两个命令会共用并重写部分原生资源清单。

输出位于 `dist/windows/<公开版本>/`，包含安装程序、`YunxianBackup.exe`、`SHA256SUMS.txt`、`release.json`、`Dependencies.txt` 和 `Manual.txt`。从免安装版迁移前，退出托盘，核对校验文件后可直接运行同目录的备份工具。它与安装包内的工具完全一致。安装程序内含项目、Flutter、Dart、插件、内核、区域数据及 Inno Setup 许可。VC 运行库取自本机 Visual Studio Redist 并随应用安装。

Windows 客户端仅支持手动更新。请独立保存每次构建的 `SHA256SUMS.txt`，供升级和回滚前核对。发布前检查输出目录，只交付本次生成的文件。

例如 `pubspec.yaml` 中的 `0.6.4+10` 生成 `dist/windows/0.6.4/Yunxian-0.6.4-windows-x64-setup.exe`。安装向导、应用列表、产品版本、发行清单及依赖说明显示 `0.6.4`。Windows 资源管理器按四段显示数字文件版本 `0.6.4.0`。安装器和客户端的数字产品版本、备份工具的程序集版本保留内部编号 `0.6.4.10`，打包时按完整编号校验。同一公开版本的多次构建共用输出目录，可按校验值区分文件。

`stage-release.ps1` 核对依赖图和锁文件、主程序和备份工具版本、x64 架构、文件集合、固定资源、Dart AOT、插件及 Flutter 资源，拒绝额外文件和重解析点。Inno 的文件条目由全新暂存目录的清单生成，编译时再次校验哈希。发布前在同一卷准备整套文件，再替换版本目录。已有目录中发现无关文件时停止发布。同版本重建后，原目录保留在 `.cache/phase6-build-<标识>/previous`，切换失败时尝试还原。

首次安装时，可在“选择安装目录”页浏览磁盘或直接输入路径。默认位置为 `%LOCALAPPDATA%\Programs\Yunxian`，可改为有写入权限的新目录或空文件夹。交互向导会在目录非空时提示重新选择。升级和回滚自动沿用已登记位置，如需换盘，请备份后卸载并重新安装。更改程序位置不迁移用户数据。

主程序、备份工具、安装与卸载程序共用会话互斥量，并检查数据目录的实例锁。恢复记录存在或路径异常时，须先在已有客户端完成系统设置恢复。允许补装丢失的程序以便恢复。卸载仅清理与安装路径完全匹配的当前用户启动命令，保留数据。

本机构建完成后也可直接运行 `client\build\windows\x64\runner\Release\yunxian.exe`，保留同目录的 DLL、`core`、`data` 和其他运行文件。开发版与安装版默认使用同一套个人数据和单实例锁。构建目录会被后续编译更新，重新构建前请先从托盘退出。其他电脑可能缺少 VC 运行库，安装包会将所需的运行库放到程序目录。

## 离线验证

```powershell
$release = 'client\build\windows\x64\runner\Release'
.\packaging\windows\test-stage-release.ps1 -ReleaseDir $release -IsccPath $iscc
$bundle = '.\dist\windows\0.6.4'
$baseline = '.\dist\windows\0.6.3'
.\packaging\windows\test-backup.ps1 -BackupExe "$bundle\YunxianBackup.exe" -LegacyBackupExe "$baseline\YunxianBackup.exe"
.\packaging\windows\test-install.ps1 -Bundle $bundle -BaselineBundle $baseline -BaselineReleaseDir .\.cache\phase6-baseline\Release -IdleSeconds 120
```

安装回归请在未安装云弦、无同名开始菜单文件夹、未运行客户端的测试用户下执行。脚本临时建立真实卸载记录和快捷方式，使用独立安装和数据目录启动隐藏的空闲客户端，只结束本轮创建的测试进程。无连接操作，不写实际 Run 值，不请求重启。核对安装前后的代理、路由、相关服务和启动项，输出脱敏结果到 `.cache/phase6-install-<版本>.json`。本机测试不能替代干净系统及长时间联网验收。

旧包参数均可省略。`-BaselineBundle` 指向保留的完整旧版发行目录，校验后用于实际升级、回滚和备份兼容测试。`-BaselineReleaseDir` 指向保留的旧版 Flutter Release 目录，须通过当前文件清单及内核校验，用于生成将 Run 检查定向到临时注册表键的专用包，分别核对自启项归属和外部值保留。该包只在 `.cache` 中生成，沿用当前维护工具和依赖清单，禁止分发。仅传后一个参数时也会用它模拟升级和回滚。

`test-backup.ps1` 用两份合成资料核对偏好恢复。第一份省略系统代理、虚拟网卡、分流模式和局域网直连四项，由 `-LegacyBackupExe` 指定的旧版工具导出，未指定时用当前工具。恢复时检查已有字段被写入，缺少的字段保留目标端原值。第二份由当前工具完整导出并恢复，核对四项偏好及其余允许备份的内容。

可在已安装且退出云弦的环境运行以下互操作验证。工具仅处理自动生成的临时测试资料，核对恢复后派生的设备公钥、服务器和规则。命令行备份工具还支持 `--backup <新文件.yxbak>` 和 `--restore <已有文件.yxbak>`，成功返回 0，数据或系统错误返回 1，参数错误返回 2。恢复会覆盖备份内的项目。

```powershell
Push-Location client
dart tool/phase6_backup.dart "$env:LOCALAPPDATA\Programs\Yunxian\YunxianBackup.exe"
Pop-Location
```

备份格式 v1 使用本机和当前用户双层 DPAPI。归档上限 16 MiB，单个业务 JSON 上限 4 MiB，最多 256 个在用设备密钥。导出与恢复均核对服务器字段、密钥引用及密文可读性、规则与偏好。规则主文件缺失或内容损坏时，导出可采用通过验证的备用文件，图形界面会提示。恢复逐项写入临时文件并替换，最后发布服务器清单。普通写入异常逆序回退，未承诺断电时跨文件原子性。恢复前请另存现状，保留工具报告的未回退文件。
