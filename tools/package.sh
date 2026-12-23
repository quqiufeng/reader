#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/build"
DIST="$ROOT/dist/native-reader-linux-x64"

rm -rf "$DIST"
mkdir -p "$DIST/lib" "$DIST/lua" "$DIST/assets" "$DIST/testdata" "$DIST/tools"

cp "$BUILD/native-reader" "$DIST/"
cp "$BUILD/libreader_native.so" "$BUILD/libreader_ctl.so" "$DIST/lib/"
# OCR 为可选组件：没有 ONNX Runtime 时构建不出 reader_ocr.so
if [ -f "$BUILD/libreader_ocr.so" ]; then
    cp "$BUILD/libreader_ocr.so" "$DIST/lib/"
fi
# 在线 API 翻译后端为可选组件：没有 libcurl 时构建不出 reader_api.so
if [ -f "$BUILD/libreader_api.so" ]; then
    cp "$BUILD/libreader_api.so" "$DIST/lib/"
fi
# 翻译为可选组件：找不到 libllama.so 时构建不出 reader_trans.so（双语右栏失效）
if [ -f "$BUILD/libreader_trans.so" ]; then
    cp "$BUILD/libreader_trans.so" "$DIST/lib/"
fi
# 卡片出图（md2png）：libreader_card.so + 它自带的 litehtml/gumbo（$ORIGIN 解析，
# 目标机没有 /opt/litehtml 也能用）
if [ -f "$BUILD/libreader_card.so" ]; then
    cp "$BUILD/libreader_card.so" "$DIST/lib/"
    for so in liblitehtml.so.0 libgumbo.so.0; do
        [ -f "$BUILD/$so" ] && cp -L "$BUILD/$so" "$DIST/lib/"
    done
fi
cp -r "$ROOT/lua/." "$DIST/lua/"
cp -r "$ROOT/assets/." "$DIST/assets/"
# OCR 模型（PP-OCRv4）随包走，安装后无需系统路径；源目录可用 READER_OCR_MODELS 覆盖。
OCR_MODELS="${READER_OCR_MODELS:-/data/models/ocr}"
if [ -f "$BUILD/libreader_ocr.so" ] && [ -d "$OCR_MODELS" ]; then
    mkdir -p "$DIST/assets/models/ocr"
    cp "$OCR_MODELS"/*.onnx "$OCR_MODELS"/*.txt "$DIST/assets/models/ocr/"
fi
cp "$ROOT/testdata/sample.txt" "$DIST/testdata/"

# 词库为可选组件：有就带上，安装后自成一体（<app>/vocab/vocab.rvd，mmap 打开）
if [ -f "$ROOT/vocab-data/vocab.rvd" ]; then
    mkdir -p "$DIST/vocab"
    cp "$ROOT/vocab-data/vocab.rvd" "$DIST/vocab/"
fi
cp -r "$ROOT/automation" "$DIST/automation"
cp "$ROOT/tools/run.sh" "$DIST/run.sh"
cp "$ROOT/tools/launch.sh" "$DIST/launch.sh"
cp "$ROOT/tools/install.sh" "$DIST/install.sh"
cp "$ROOT/tools/reader-agent" "$DIST/reader-agent"
cp "$ROOT/tools/reader-lua" "$DIST/reader-lua"
cp "$ROOT/tools/agent_reader.lua" "$DIST/tools/agent_reader.lua"
cp "$ROOT/third_party/luajit/src/luajit" "$DIST/lib/luajit"
CJSON_SO="$ROOT/third_party/cjson/lua/5.1/cjson.so"
if [ ! -f "$CJSON_SO" ]; then
    CJSON_SO="$(luajit -e 'local p=package.cpath; for pat in p:gmatch("[^;]+") do local f=pat:gsub("%?", "cjson"); local h=io.open(f,"rb"); if h then h:close(); print(f); break end end' 2>/dev/null)"
fi
if [ -n "$CJSON_SO" ] && [ -f "$CJSON_SO" ]; then
    mkdir -p "$DIST/lib/lua/5.1"
    cp -L "$CJSON_SO" "$DIST/lib/lua/5.1/cjson.so"
fi
"$ROOT/tools/bundle_runtime.sh" "$DIST" "$BUILD"

chmod +x "$DIST/native-reader" "$DIST/run.sh" "$DIST/launch.sh" "$DIST/install.sh" "$DIST/reader-agent" "$DIST/reader-lua" "$DIST/lib/luajit"

# 去掉调试符号，缩减包体；保留动态符号。
if command -v strip >/dev/null 2>&1; then
    find "$DIST/lib" -maxdepth 1 -type f -name '*.so*' \
        -exec strip --strip-unneeded {} + 2>/dev/null || true
    find "$DIST/lib/lua" -type f -name '*.so' \
        -exec strip --strip-unneeded {} + 2>/dev/null || true
    strip --strip-debug "$DIST/native-reader" 2>/dev/null || true
    strip --strip-debug "$DIST/lib/libreader_native.so" \
        "$DIST/lib/libreader_ctl.so" 2>/dev/null || true
    strip --strip-debug "$DIST/lib/luajit" 2>/dev/null || true
fi
tar -C "$ROOT/dist" -czf "$ROOT/dist/native-reader-linux-x64.tar.gz" native-reader-linux-x64

echo "package: $ROOT/dist/native-reader-linux-x64.tar.gz"
