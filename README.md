# 云弦 · 个人网络客户端

云弦是面向个人自建 Oracle Cloud 服务器的网络客户端项目。优先开发 Windows 桌面版，后续适配 Android。

**Windows 本机引擎与恢复机制已完成第 2 阶段受控验收。** Flutter 源码在 [client/](client/)，固定 Mihomo 内核与区域数据的清单在 [client/assets/core/](client/assets/core/manifest.json)，验收脚本与报告见 [tool/](tool/)。第 3 阶段的真实 Oracle 联调尚未开始。本地工作区的构建步骤和离线原型见 `docs/testing.md` 和 `preview/index.html`。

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
