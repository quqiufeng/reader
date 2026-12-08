#!/usr/bin/env bash
set -euo pipefail

SRC="${MUPDF_SRC:-/opt/mupdf}"
LIB="$SRC/build/shared-release/libmupdf.so"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PATCH="$ROOT/tools/patches/mupdf-para-keep.patch"

# SUDO 有两种写法：SUDO=1 表示用 sudo，也可以写整条前缀（SUDO="sudo -n"）。
# 走数组，免得 "sudo -n" 被当成一个命令名。
SUDO_CMD=()
case "${SUDO:-}" in
    ""|0) ;;
    1) SUDO_CMD=(sudo) ;;
    *) read -r -a SUDO_CMD <<< "$SUDO" ;;
esac

as_root() {
    if [ "${#SUDO_CMD[@]}" -gt 0 ]; then "${SUDO_CMD[@]}" "$@"; else "$@"; fi
}

if [ ! -f "$SRC/Makefile" ]; then
    echo "MuPDF source not found: $SRC" >&2
    echo "set MUPDF_SRC=/path/to/mupdf" >&2
    exit 1
fi

need_build=0
[ -e "$LIB" ] || need_build=1

# 「整段不跨页」补丁：没打就补上，打过了就跳过，并让库重新编译。
# 重装 / 重建 MuPDF 会把源码还原，所以这一步必须跟着构建脚本走，
# 不能只在文档里写「自己手动打个补丁」。
# SKIP_PATCH=1 可跳过（只需要上游原版行为的场合）。
if [ -f "$PATCH" ] && [ -z "${SKIP_PATCH:-}" ]; then
    rc=0
    as_root patch -p1 -d "$SRC" --reverse --dry-run --silent < "$PATCH" \
        >/dev/null 2>&1 || rc=$?
    # patch 的退出码：0=反向能打（说明已打上），1=反向打不上（还没打），>1=出错
    if [ "$rc" -eq 0 ]; then
        echo "patch: already applied"
    elif [ "$rc" -eq 1 ]; then
        echo "patch: applying $(basename "$PATCH")"
        rc=0
        # --forward：已打过的 hunk 跳过而不是回滚（跳过时退出码为 1）
        as_root patch -p1 -d "$SRC" --forward --silent < "$PATCH" || rc=$?
        if [ "$rc" -gt 1 ]; then
            echo "patch failed (rc=$rc)，源码可能已被改动，请人工确认" >&2
            exit 1
        fi
        need_build=1
    else
        echo "patch: 无法判断补丁状态（rc=$rc），检查 $SRC 与 $PATCH" >&2
        exit 1
    fi
else
    echo "patch: skipped"
fi

if [ "$need_build" -eq 1 ]; then
    echo "building shared MuPDF: $SRC"
    as_root make -C "$SRC" shared=yes build=release -j"$(nproc)"
else
    echo "shared MuPDF up to date: $LIB"
fi

ls -lh "$LIB"
