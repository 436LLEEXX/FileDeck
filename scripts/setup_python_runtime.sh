#!/usr/bin/env bash
# 装配内嵌 Python 运行时里与架构相关的那部分。
#
# 背景：Python-Apple-support 把纯 Python 标准库放在 xcframework/lib/python3.14，
# 而 C 扩展（_ssl / _socket / zlib / _hashlib ...）是分架构编译的，放在
# ios-arm64/lib-arm64/python3.14/lib-dynload（设备）或
# ios-arm64_x86_64-simulator/lib-{arm64,x86_64}/python3.14/lib-dynload（模拟器）。
#
# 设计：两套 .so **分目录共存**（dynload-device / dynload-sim），都挂到 PYTHONPATH 上。
# CPython 按 `_imp.extension_suffixes()` 匹配文件名后缀
# （`.cpython-314-iphoneos.so` / `.cpython-314-iphonesimulator.so`），
# 后缀不匹配的会被直接忽略，因此不需要在切换目标时删除任何文件。
# 打真机 IPA 时由 build_ipa_manual.sh 用 rsync 排除 sim 目录，体积不受影响。
#
# 用法：
#   scripts/setup_python_runtime.sh            # 默认 simulator
#   scripts/setup_python_runtime.sh device     # 真机

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="${1:-simulator}"
XCF="$ROOT/vendor/Python.xcframework"
BASE="$ROOT/Resources/python/lib/python3.14"

# yt-dlp + TLS 实际会 import 到的 C 扩展。
# 故意不带的：_test*、xx*、_lsprof、_remote_debugging、_dbm、mmap、termios、
# _ctypes_test、_zstd（2MB，只在处理 zstd 编码的 HTTP 时才用到）、
# _sqlite3（App 自己的数据不落 SQLite）。
WANTED=(
  _ssl _hashlib _socket _json zlib binascii _struct _random
  _sha1 _sha2 _sha3 _md5 _blake2 _hmac
  math cmath array select fcntl unicodedata _decimal
  pyexpat _elementtree _pickle _bisect _heapq _statistics _uuid
  _lzma _bz2 _asyncio _queue _multibytecodec _zoneinfo resource
  _codecs_cn _codecs_hk _codecs_jp _codecs_kr _codecs_tw _codecs_iso2022
)

case "$TARGET" in
  simulator)
    SUB="dynload-sim"
    SLICES=("$XCF/ios-arm64_x86_64-simulator/lib-arm64/python3.14/lib-dynload"
            "$XCF/ios-arm64_x86_64-simulator/lib-x86_64/python3.14/lib-dynload")
    SYSROOT_DATA="$XCF/ios-arm64_x86_64-simulator/lib-arm64/python3.14"
    ;;
  device)
    SUB="dynload-device"
    SLICES=("$XCF/ios-arm64/lib-arm64/python3.14/lib-dynload")
    SYSROOT_DATA="$XCF/ios-arm64/lib-arm64/python3.14"
    ;;
  *)
    echo "未知目标：$TARGET（只接受 simulator / device）" >&2
    exit 2
    ;;
esac

for s in "${SLICES[@]}"; do
  [[ -d "$s" ]] || { echo "缺少 lib-dynload 目录：$s" >&2; exit 1; }
done

DEST="$BASE/$SUB"
mkdir -p "$DEST"

copied=0
for mod in "${WANTED[@]}"; do
  hit=""
  for s in "${SLICES[@]}"; do
    f=$(ls "$s"/${mod}.*.so 2>/dev/null | head -1 || true)
    if [[ -n "$f" ]]; then hit="$f"; break; fi
  done
  if [[ -z "$hit" ]]; then
    echo "  ! 未找到 $mod（跳过）" >&2
    continue
  fi
  cp -f "$hit" "$DEST/"
  copied=$((copied + 1))
done

# sysconfig 的数据文件，setuptools/部分库会读
cp -f "$SYSROOT_DATA"/_sysconfigdata_*.py "$BASE/" 2>/dev/null || true

echo "Python C 扩展已装配（${TARGET} → ${SUB}）：${copied} 个模块，$(du -sh "$DEST" | cut -f1)"
