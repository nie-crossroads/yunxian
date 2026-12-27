# Android 分流验收应用

这是一个独立 UID 的调试应用，包名为 `com.yunxian.routeprobe`。需要 Android 10 及以上系统。仅在本人授权的测试手机安装，验收后卸载。它不随云弦发布。

在仓库根目录运行 `./tool/android_route_probe/build.ps1`，使用 JDK 21、本地 Android 36 平台、Build Tools 36.0.0 和 Android 调试证书生成 `.cache/wg73/route-probe.apk`。签名时由 apksigner 询问口令，也可通过当前进程的 `YUNXIAN_DEBUG_KS_PASS` 提供。不要把口令写入脚本或提交到仓库。

安装后，打开“云弦分流验收”并选择 ipify 或 AWS 检测。也可以每次选用下面一条命令。第一条只请求 `https://api.ipify.org/`，第二条只请求 `https://checkip.amazonaws.com/`。

```powershell
adb shell am start -W -n com.yunxian.routeprobe/.MainActivity -a com.yunxian.routeprobe.PROBE
adb shell am start -W -n com.yunxian.routeprobe/.MainActivity -a com.yunxian.routeprobe.AWS_CHECK
```

每次检测只使用本应用的默认网络，所选服务会看到请求的出口地址。应用拒绝跳转，不接受外部 URL 参数。检测期间默认网络变更会导致本次失败。界面显示检测状态和系统报告的默认网络类型。默认网络类型本身无法证明出口是否正确。

每次检测先清除旧结果，成功后把本次 IPv4 存入应用私有缓存。`cache/outcome.txt` 只记录 HTTP 状态码或异常类名，`200` 表示已验证并写入本次结果。检测完成后再读取，结果只读入变量，与已在内存中的预期出口比较，仅记录匹配与否。

```powershell
$outcome = & adb exec-out run-as com.yunxian.routeprobe cat cache/outcome.txt 2>$null
if ($LASTEXITCODE -ne 0 -or $outcome -ne '200') { throw '检测未完成或失败，请检查 outcome.txt' }
$actual = & adb exec-out run-as com.yunxian.routeprobe cat cache/probe.txt 2>$null
if ($LASTEXITCODE -ne 0 -or !$actual -or !$expected) { throw '检测或读取失败' }
$actual.Trim() -eq $expected
```

检测结束后卸载此调试应用，清除本机缓存。
