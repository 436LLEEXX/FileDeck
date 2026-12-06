# 构建依赖 / Build dependencies

仓库包含 FileDeck 源码、扩展和能从源码编译的 Rust 桥接层。生成 Xcode 工程前，请在以下位置准备 iOS XCFramework。

This tree contains the application, extensions, and Rust bridge source. Prepare the iOS XCFrameworks below before generating the Xcode project.

| 路径 / Path | 来源 / Source |
| --- | --- |
| `vendor/Archive/FileDeckArchive.xcframework` | `bash scripts/build-archive-engine.sh` |
| `vendor/BiliRqbit/BiliRqbit.xcframework` | `bash scripts/build_librqbit.sh all` |
| `vendor/Python.xcframework` | [BeeWare Python Apple Support](https://github.com/beeware/Python-Apple-support), CPython 3.14 |
| `vendor/libvlc.xcframework` | [VideoLAN VLC](https://code.videolan.org/videolan/vlc), static iOS build with headers and required architectures |

`Resources/python/lib/python3.14` also requires the matching CPython standard library, yt-dlp and its Python dependencies. After assembly, `scripts/setup_python_runtime.sh` copies target-specific extension modules from the framework.

`Resources/python/lib/python3.14` 需要对应的 CPython 标准库、yt-dlp 及其 Python 依赖。装配后，`scripts/setup_python_runtime.sh` 从框架复制目标平台需要的扩展模块。

当前发布候选仍缺少固定版本的 Python 和 VLC 自动装配流程。尚未验证全新机器从仓库直接构建。

This release candidate still needs pinned, automated Python and VLC setup. A clean-machine build from this tree has yet to be verified.
