# MuPDF 补丁（整段不跨页）

`mupdf-para-keep.patch` 是 native-reader 对 MuPDF 的两个本地补丁，用于
「段落整段不跨页」——页尾最后一段装不下时整段挪到下一页，而不是从段落中间断页。
双语对照时右栏译文也据此对齐。

- `source/html/html-layout.c`：`layout_block` 的子块循环里，`BOX_BLOCK`（段落）
  与 `BOX_TABLE`（表格）先试排，如果整块装得进一页、只是当前页剩余空间不够，
  就把整块内容下移 `下一页页顶 - 当前 y0`。唯一例外是「块本身高过一整页」——
  这种块从页顶重排也会溢出，挪了只会死循环，因此保持原样跨页。
- `source/html/txt.c`：TXT 转 HTML 时每个自然段单独一个 `<pre>` 块
  （空行分段），换页符（form feed）用 `<pre class="ff">` 保留强制分页。
  此前整本书是一个 `<pre>`，段落无法成为独立块，也就无法整段挪页。

应用方式：**跟着构建脚本走，不要手动打**。

```bash
SUDO=1 ./tools/build_mupdf_shared.sh     # 自动打补丁（没打才打）+ 重建
```

脚本是幂等的：反向 dry-run 判断补丁是否已应用，已打就跳过、只补建库；
没打就 `patch --forward` 打上并强制重新编译。所以重装 / 重编 MuPDF 之后
再跑一次这条命令即可，源码被还原的补丁会自动补回。

- `SKIP_PATCH=1` 跳过补丁（只需要上游原版行为的场合）。
- `MUPDF_SRC=/path` 指定源码目录（默认 `/opt/mupdf`）。
- `SUDO=1` 或 `SUDO="sudo -n"` 需要 root 写入时用。

手工等价操作：

```bash
sudo patch -p1 -d /opt/mupdf < tools/patches/mupdf-para-keep.patch
sudo make -C /opt/mupdf shared=yes build=release -j"$(nproc)"
```

重新构建后，重排缓存要失效：`lua/ui/reader.lua` 里 `LAYOUT_REV` 已随分页算法
升级（当前 `p3`），旧 `.accel/*.bin` 会自动作废。
