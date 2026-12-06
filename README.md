# FileDeck / FileDeck Pro

[English](README.en.md)

FileDeck 是一个 iOS 本地工具箱，包含下载、文件整理、媒体工具与长截图。普通版和 Pro 共用源码。Pro 附加系统分享扩展及下载灵动岛，后者也包含长截图的控制中心入口。

目前仍处于个人自用和测试阶段，可能有 Bug。遇到问题欢迎开 GitHub Issue，留下版本、iOS 版本和复现步骤，我会根据反馈修正。也欢迎 fork、修改和提交 PR。请在提交前移除账号凭证、私密链接和个人文件。

## 实际运行截图

<img src="docs/screenshots/home.png" alt="工作台" width="270"> <img src="docs/screenshots/downloading.png" alt="下载中" width="270">

<img src="docs/screenshots/island.png" alt="下载灵动岛" width="540">

在 iPhone 模拟器运行 FileDeck 并下载本地测试文件时截取。

## 构建

安装 Xcode 与 XcodeGen，准备 [构建依赖](BUILD.md)，再按需生成工程。

- 普通版运行 `xcodegen generate --spec project-standard.yml`。
- Pro 运行 `xcodegen generate --spec project-extensions.yml`。真机需为主 App、分享扩展和 WidgetKit 扩展配置自己的 Bundle ID 和签名。

## 许可与致谢

FileDeck 在 GNU AGPL v3 下开源，允许修改和再分发。第三方组件沿用各自的许可证与声明。

- 感谢 [Cloudn](https://github.com/mengangs/Cloudn) 的解析、网盘和下载工作台源码。本项目使用并修改了其中部分代码，修订版本和授权见 [上游说明](Packages/CloudnUpstream/ORIGIN.md)。
- 感谢 [iTorrent](https://github.com/XITRIX/iTorrent) 与 [Mori](https://github.com/coflyn/Mori) 为种子文件选择、边下边播及批量解析流程提供参考。
- 感谢 [LinkSwift](https://github.com/hmjz100/LinkSwift) 的网盘用户脚本，以及 [librqbit](https://github.com/ikatson/rqbit) 的 BT 引擎。
