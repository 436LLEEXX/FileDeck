//
//  BiliSavePro-Bridging-Header.h
//  把 Python C API 暴露给 Swift。
//
//  Python.framework 由 BeeWare 的 Python-Apple-support 提供（PSF License），
//  是 iOS 上运行 yt-dlp 的前提。
//

#include <Python/Python.h>

// librqbit 的 FFI：把磁力/种子下载能力暴露给 Swift。
// 头文件在 Packages/BiliRqbit/include，由 HEADER_SEARCH_PATHS 引入。
#include "bilisave_rqbit.h"

// libVLC 的 C API：全格式播放（mkv/avi/ts 等 AVPlayer 不支持）。
// 头文件在 vendor/libvlc.xcframework/.../Headers。
#include <vlc/vlc.h>

// Keep zlib available for the legacy ZIP reader and other local codecs.
#include <zlib.h>
#include <CommonCrypto/CommonCryptor.h>

#include "ArchiveBridge.h"
