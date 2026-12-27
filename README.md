# 云弦 · 个人网络客户端

云弦是面向个人自建 WireGuard 服务器的网络客户端。Windows 和 Android 均支持真实连接。

**Android 7.3**　[手机界面](client/lib/mobile/) · [VPN 服务](client/android/app/src/main/kotlin/com/yunxian/client/) · [分流引擎](client/android/routing/) · [构建脚本](tool/build-android.ps1) · [环境与构建](docs/android-environment.md) · [原型](docs/android.html)

**Windows x64 自用版**　[安装与使用手册](packaging/windows/Manual.txt) · [构建与验收](packaging/windows/README.md) · [Flutter 客户端](client/) · [验收工具](tool/)

[查看四页布局](preview/pages.png) · [概览大图](preview/yunxian.png) · [下拉菜单](preview/menus.png)

![云弦明暗主题预览](preview/compare.png)

## 开发文档

开发 Agent 从 [AGENTS.md](AGENTS.md) 开始。当前进度、下一项任务和交付条件见[阶段计划](docs/roadmap.md)。

| 文档 | 解决的问题 |
| --- | --- |
| [功能规格](docs/features.md) | 用户能做什么，哪些功能仍是模拟 |
| [界面规范](docs/ui.md) | 页面布局、视觉和交互如何验收 |
| [系统架构](docs/architecture.md) | 模块如何协作，连接和恢复如何发生 |
| [技术设计](docs/technical-design.md) | 采用什么技术，接口和数据如何组织 |
| [项目目录](docs/project-structure.md) | 已有文件和后续代码分别放在哪里 |
| [验证与测试](docs/testing.md) | 如何检查原型、构建工程和记录验收结果 |
