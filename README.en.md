# FileDeck / FileDeck Pro

[简体中文](README.md)

FileDeck is a local iOS toolbox for downloads, file organization, media tools, and long screenshots. Both editions share one codebase. Pro adds the system Share extension and a download Live Activity for Dynamic Island. Its WidgetKit extension also provides a long screenshot control.

This project is still in personal use and testing, so expect bugs. Please open a GitHub issue with the app build, iOS version, and steps to reproduce. I’ll use your feedback to improve the app. Forks, modifications, and pull requests are welcome. Remove credentials, private links, and personal files before posting.

## Screenshots

<img src="docs/screenshots/home.png" alt="Workbench" width="270"> <img src="docs/screenshots/downloading.png" alt="Download in progress" width="270">

<img src="docs/screenshots/island.png" alt="Download Live Activity in Dynamic Island" width="540">

Captured in the iPhone simulator while FileDeck was downloading a local test file.

## Build

Install Xcode and XcodeGen, prepare the [build dependencies](BUILD.md), then generate the project for your edition.

- Standard uses `xcodegen generate --spec project-standard.yml`.
- Pro uses `xcodegen generate --spec project-extensions.yml`. For a physical device, configure your own bundle identifiers and signing for the app, Share extension, and WidgetKit extension.

## License and acknowledgments

FileDeck is open source under GNU AGPL v3. You may modify and redistribute it under that license. Third-party components retain their licenses and notices.

- Thanks to [Cloudn](https://github.com/mengangs/Cloudn) for the resolver, cloud storage, and download workspace code. FileDeck integrates and modifies portions of that project. See the [upstream notice](Packages/CloudnUpstream/ORIGIN.md) for the revision and license.
- Thanks to [iTorrent](https://github.com/XITRIX/iTorrent) and [Mori](https://github.com/coflyn/Mori) for inspiring torrent file selection, streaming while downloading, and batch link workflows.
- Thanks to [LinkSwift](https://github.com/hmjz100/LinkSwift) for its cloud storage userscript and [librqbit](https://github.com/ikatson/rqbit) for the BitTorrent engine.
