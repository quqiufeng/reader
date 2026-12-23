# AGENTS.md — native_reader Agent 双规范（开发 + 使用）

> **本文件是 Agent 进入本目录后的第一份必读文件。**
> 打开目录后先读本文件，再读 `native_reader.md`。本文件是开发 / 测试 / 验证的权威规范；与其它文档冲突时以本文件为准。
>
> 目标：Agent **自己设计、自己构建、自己运行、自己操作、自己截图、自己读图、自己验证、自己迭代**，尽量不打断人。只有产品取舍 / 模糊需求才问人。

---

## 这份规范怎么用

本文件是 **Agent 双规范**，对内开发、对外使用都走自动化：

- **Part I — 全自动开发测试规范（§0–§9）**
  给要改代码的 Agent：构建、运行、截图读图、回归、失败处理、代码与产物规范。
- **Part II — 对外自动化操作规范（§10）**
  给只使用阅读器的外部 Agent：`reader-agent` / `reader-lua` / `agent.lua` 的入口、命令表、示例和截图规范。
- **附录（§11–§12）**：常用命令与参考。

> 改代码的 Agent：先按 Part I 跑通 `./tools/test.sh`。
> 只读内容的 Agent：直接跳到 §10，用 `reader-agent` 或 `reader-lua -e`。

---

## 0. 启动检查（每次打开目录先做）

1. 读本文件 + `native_reader.md`。
2. `git status` 确认工作区；不要覆盖用户未提交的改动。
3. 检查工具链：`cmake`、`luajit`、`pkg-config`、`SDL2`、`mupdf`、`libmobi`、`libchmlib`、`libzip`、`freetype`、`harfbuzz`、`sqlite3`。
4. 构建：
   ```bash
   ./tools/build.sh
   ```
5. 跑全量回归：
   ```bash
   ./tools/test.sh
   ```
6. 以上都通过，才开始改代码。

> 当前仓库已实现可运行的 native reader；外部 Agent 直接读第 10 节，用 `reader-agent` / `reader-lua` 操作和读取内容。

---

## 1. 铁律（MUST / MUST NOT）

### MUST

- 每次改动后**重新构建**并跑相关测试；不跑不算完成。
- UI / 交互 / 视觉改动必须**截图 + Read 读图**验收。
- 操作走 `automation/reader.lua`（Unix socket `click` / `call`），不靠像素猜坐标。
- 书内容截图用 `app.snapshot`（只含页面内容）；UI 验收用 `app.capture`（整窗）。X11 截图只作兜底。
- 失败时保存 `state_before.json`、`state_after.json`、`screenshot.png`、`app.log` 到 `artifacts/`。
- C ABI 变更同步更新 LuaJIT `ffi.cdef` 与 `native_reader.md`。
- 提交信息用约定式：`feat/fix/style/docs/chore(scope): ...`。
- **只有用户明确要求时才 `git commit` / `git push`。**

### MUST NOT

- 不使用 **Chrome / WebView / CEF / Electron**。
- 不启动 `xdotool` / `wmctrl` / `import` 等外部进程；窗口控制用 `automation/x11.lua` + `automation/xdo.lua`（LuaJIT FFI）。
- 不用 `systemd --user` 启动 UI。
- 不用 `pkill -f`（会误杀自身）；用 `pkill -x` 或 `'name[r]'` 括号技巧。
- 不在没有截图 / 测试证据时宣称“完成”。

---

## 2. 全自动闭环

```text
设计 → 构建 → 会话内运行 → LuaJIT FFI 驱动 → 截图 → Read 读图
  ▲                                                        │
  └──────────────── 定位差异 ← 改代码 ←────────────────────┘
```

- **操作零推理**：能 `click(id)` / `call(fn,args)` 就不猜像素。
- **视觉只在验收期**：截图 + 读图，不做每一步的“看屏—猜动作”。
- 每次循环把证据落到 `artifacts/<timestamp>/<case>/`。

---

## 3. 构建、运行与测试

```bash
# 构建（会自动检查/构建 shared MuPDF）
./tools/build.sh
# MuPDF 库不存在或刚重装过源码时：SUDO=1 ./tools/build_mupdf_shared.sh
#   （自动打「整段不跨页」补丁，幂等；SKIP_PATCH=1 跳过补丁）

# 运行（推荐）
./tools/run.sh                  # 书库
./tools/run.sh /path/book.epub  # 直接打开

# 本机全量回归（Xvfb + 独立数据目录）
./tools/test.sh
# 包含：core / Agent API / 格式 smoke
```

- MuPDF 默认使用 `/opt/mupdf/build/shared-release/libmupdf.so`；可用 `MUPDF_ROOT` / `MUPDF_LIB` 覆盖。
- LuaJIT 已静态编入 `native-reader`，cjson 已随包内置，不需要系统 luajit。
- 发布包：`./tools/package.sh` 只生成 `dist/`；需要可分发安装时再执行 `./tools/install.sh`（安装到 `~/.local/share/native-reader`，覆盖应用文件、保留数据）。
- 安装会保留 `settings.lua` / `state.lua` / `window.lua`。

### 3.1 启动版本规则（桌面/命令启动 = 仓库最新构建）

- 桌面图标、`~/.local/bin/native-reader` 指向仓库 `tools/launch.sh` → `tools/run.sh` → `build/native-reader` + 仓库 `lua/` / `assets/`。
- 所以 `./tools/build.sh` 后**重启 app** 就用最新二进制；`./tools/run.sh` 与桌面启动是同一份，不再有“旧安装快照”。
- `./tools/package.sh` 只生成 `dist/` 发布包，不覆盖运行版本；需要安装到 `~/.local/share/native-reader` 时才用 `./tools/install.sh`。
- 数据目录仍是 `~/.local/share/native-reader/`（`state.lua` / `settings.lua` / `window.lua`）；清理该目录里的应用文件时不要删这三个。
- 仓库路径变化后，要同步更新：`~/.local/bin/native-reader` 软链、桌面文件 `Exec` / `Icon`。
- 验收：`readlink -f ~/.local/bin/native-reader` 应指向仓库 `tools/launch.sh`；C 改动后必须 `./tools/build.sh` 重编 `build/native-reader`。
- 自动化验收优先用 `app.snapshot`（书内容）或 `app.capture`（整窗）。

## 4. 截图与视觉验收

- **书内容验收**：`app.snapshot` → 只截页面内容，双栏合成一张，保存到 `$HOME`。
- **UI 验收**：`app.capture` → 截整个窗口（含工具栏/页脚），用于调试布局。
- **兜底**：`automation/x11.lua` 的 `w:capture(path)`（FFI `ak_capture`）。
- 截图后用 **Read 读图**，检查：布局、字体、图片、主题、分页、目录。
- 关键画面存 golden：`testdata/golden/<backend>/<case>.png`；视觉变更需人工确认后再更新 golden。
- 失败时同时保存 `expected.png` 与 `actual.png`。

---

## 5. 测试分层

1. **本机全量**：`./tools/test.sh`（core + Agent API + 格式 smoke）。
2. **格式冒烟**：`pdf / epub / mobi / azw3 / txt / chm / cbz` 各一个最小样本：
   打开 → 页数 > 0 → 渲染第 0 页 → 渲染输出非空 → 目录 / 元数据。
   - 本机样本：`/home/quqiufeng/Downloads/book`，清单 `testdata/samples.lua`；
     `READER_BOOK_DIR` 可覆盖；不把电子书复制进仓库。
   - 当前样本：2×PDF、1×EPUB、2×MOBI、1×AZW3（均无 DRM）。
3. **交互**：next / prev、goto、TOC、书签、主题 / 字体、缩放、双页、RTL。
4. **视觉**：关键页截图 + golden 对比 / 读图。
5. **回归矩阵**：格式 × 功能 × 主题。
6. **健壮性**：损坏文件、超大文件、缺字体、DRM、路径穿越、ZIP 炸弹（限制解压大小 / 比例）。

### Definition of Done

1. 构建通过、无 warning；
2. 格式冒烟全过；
3. 关键视觉截图已 Read 验收；
4. `state` 断言通过；
5. 失败产物已归档；
6. 文档 / `ffi.cdef` 已同步；
7. （用户要求提交时）提交信息符合约定。

---

## 6. 失败处理

- 失败先复现、再定位；保存：
  ```text
  artifacts/<timestamp>/<case>/
  ├── state_before.json
  ├── state_after.json
  ├── screenshot.png
  ├── expected.png        # 视觉失败时
  ├── actual.png
  ├── app.log
  └── result.json
  ```
- 能自己修就自己修；修完重跑全链路。
- 只有**产品取舍 / 需求不明确 / 需要外部资源**时才问人；问时带上证据和已尝试的方案。

---

## 7. 代码规范

- C：`cmake --build` 无 warning；C ABI 稳定；资源生命周期放 C shim。
- Lua：模块化；自动化脚本不启动外部进程；统一走 `automation/reader.lua`。
- 复用而非重写：解析 / 渲染调 C 库（MuPDF / libmobi / libchmlib / libzip / litehtml）。
- GUI：SDL2 + SDL2_ttf 直接绘制，页面为 RGBA 纹理；事件驱动重绘，空闲不重绘。
- 不引入 Chrome / WebView / CEF / Electron。
- 字体：默认仓耳今楷02（`assets/fonts/TsangerJinKai02-W04.ttf` / `W05`）；`READER_FONT` / `READER_FONT_BOLD` 可覆盖。
- 提交信息：`feat/fix/style/docs/chore(scope): ...`。

---

## 8. 目录与产物

```text
native-reader/
├── AGENTS.md               # 本文件（权威规范）
├── native_reader.md        # 设计与迁移文档
├── CMakeLists.txt
├── src/                    # C 核心 + shim + worker
├── lua/                    # ui / core / render / ffi
├── assets/fonts/           # 仓耳今楷02（UI/TXT 字体）
├── automation/             # reader.lua / x11.lua / xdo.lua / native_demo.lua
├── tools/                  # auto_smoke.lua / auto_visual.lua / run_headless.sh
├── testdata/               # 格式样本 + golden
├── artifacts/              # 测试证据
└── build/                  # 构建产物
```

---

## 9. 当前里程碑（Agent 从这里开始）

1. **P0 骨架**：`CMakeLists.txt`、`src/main.c`（SDL2 窗口 + LuaJIT）、`src/shim/reader_api.c`、`lua/ui/app.lua`。
2. **P0 PDF**：MuPDF 打开 / 渲染 / 翻页 / 目录 / 进度。
3. **P0 TXT**：编码探测、分页、字体设置。
4. **P1 EPUB**：MuPDF 先行；复杂排版接 litehtml。
5. **P1 MOBI/AZW3**：libmobi → EPUB。
6. **P1 自动化**：socket + `automation/reader.lua` + `tools/auto_smoke.lua`。
7. **P2 CHM / 漫画**。
8. **P2 搜索 / 书签 / 高亮 / 主题 / 双页**。
9. **P3 打包**：AppImage / Flatpak。

---

## 10. 对外自动化操作规范（Part II）

### 10.1 入口与前提

```text
高层 Agent API：automation/agent.lua      require("agent")
底层客户端：    automation/reader.lua     require("reader")
命令行：        tools/agent_reader.lua    -> 安装后的 reader-agent
动态 -e：       reader-lua -e '...'       （自带 LuaJIT）
```

- 默认 socket：`/tmp/native-reader-automation.sock`。
- `open` 支持本地路径，也支持 `file://` / `dav://` / `davs://` / `smb://` / `sftp://`；后四者会自动转成 GVFS 挂载路径。
- `reader-agent open <path> [page]` 会在阅读器未运行时**自动拉起**，再打开指定书；`reader-agent launch` 启动书库。
- 可用 `READER_AUTOMATION_SOCK=/path.sock` 指定其他实例。
- 仓库内直接用 `./tools/reader-agent`、`./tools/reader-lua`；安装后是 `~/.local/bin/reader-agent`、`~/.local/bin/reader-lua`。
- 截图默认保存到 `$HOME`，文件名：`书名_左页_右页.png`（单页为 `书名_页.png`，同名自动 `-1`、`-2`）。

### 10.2 最快用法

```bash
# 已运行阅读器后
reader-agent open /path/book.epub 1   # 没运行会自动启动
reader-agent launch                   # 只启动书库
reader-agent state
reader-agent text
reader-agent read 5
reader-agent toc.open
reader-agent toc.select 3
reader-agent toc.activate 3
reader-agent open 'dav://192.168.1.53:5005/share/book.mobi' 25
reader-agent history.clear
reader-agent snapshot          # 只截书的内容页
reader-agent markdown          # 当前页存成 ~/书名_页码.md（扫描页自动 OCR）
reader-agent card a.md out.png # Markdown/HTML → 长图 PNG（md4c + litehtml + cairo，可换主题）
reader-agent zoom 1.25
reader-agent pan 80
reader-agent dual              # 双栏/单栏切换（默认就是双栏：有版面的格式打开即左右两页）
reader-agent quit
```

```lua
-- reader-lua -e '...'
local A = require("agent")
local a = assert(A.new())
print(a:state().state.page)
print(a:text().text)
a:next()
local path = a:snapshot()      -- 返回内容页截图路径
print(path.path)
a:close()
```

### 10.3 操作表（真实支持）

点击动作（`click(id)` / `reader-agent click <id>`）：
`reader.next` `reader.prev` `app.toc` `app.bookmarks` `app.settings`
`app.library` `app.fullscreen` `app.maximize` `app.dual`
`app.eye` `app.quit` `app.home`（回启动首页）

调用函数（`call(fn,args)`）：
| 函数 | 参数 / 说明 |
|---|---|
| `reader.open` | `{path, page}`，page 从 1 开始；EPUB/MOBI/AZW3 的 page 为章内页 |
| `reader.close` | 关闭当前书 |
| `reader.state` / `app.state` | PDF/TXT：全书页码/页数；EPUB/MOBI/AZW3：`page`/`pages` 为章内页，另含 `chapter`、`chapters`、`chapter_pages` |
| `reader.next` / `reader.prev` | 翻页（双栏按 2 页步进；章末自动切到下一章） |
| `reader.goto` | `{page}` 当前章内页；`{chapter, page}` 跳到指定章；PDF/TXT 仍为全书页号 |
| `reader.text` | `{page}` 可省略，返回整页纯文本（重排格式为章内页） |
| `reader.scroll` | `{dy}` 或 `{delta}` 滚动 |
| `reader.zoom` | `{zoom}` 或 `{z}`，0.5–3.0 |
| `reader.pan` | `{dx}` 水平平移 |
| `reader.toc` | 不打开面板；PDF/TXT 返回 `{page,title}`，EPUB/MOBI/AZW3 返回 `{chapter,title}` |
| `reader.bookmark.add/list/remove` | `{note}` / 无 / `{index}`；重排格式书签含 `chapter` |
| `settings.get` / `settings.set` | 主题、font_size、line_factor、margin |
| `library.scan/select/activate/close` | 书库 |
| `history.remove` | `{index}` 或 `{path}`，清除阅读历史（保留书签） |
| `history.clear` | 清空全部阅读历史（保留书签） |
| `toc.open/select/activate/close` | 目录面板 |
| `bookmark.open/select/activate/close` | 书签面板 |
| `settings.open/adjust/close` | 设置面板 |
| `app.capture` | `{path}` 截整个窗口（调试用） |
| `app.snapshot` | `{path}` 只截书的内容页；不传 path 自动命名 |
| `app.markdown` | `{path}` 把当前页（双栏含右页）导出 Markdown 到 `$HOME`；无文本层时自动 OCR；返回 `{ok, path}` |
| `vocab.stats` | 词库概况 `{ok, words, decks, nns, ns, bytes}`（80,563 词 / 967 份词表 / 19 科） |
| `vocab.attach` | `{path}` 挂 `.rvd` 或 TSV 目录；省略挂默认全库 |
| `vocab.lookup` | `{word, ns?}` → `{ok, found, word, direct, phon, pos, def, votes, forms, ns}`；`direct=false` 为词形折叠命中 |
| `vocab.search` | `{q, mode, scope, ns, limit}`，mode=prefix/exact/substring/regex/fuzzy |
| `vocab.coverage` | `{text?, page?}` → `{total, known, ratio, percent, unique, unknown[]}`；不给 text 取当前页 |
| `vocab.ns_list` | 可用科目名，供 Agent 发现 `ns` |
| `vocab.cover` | `{name, size?, out?, theme?, scale?, force?}` → 不给 size/out 出两张：`{ok, path, path_large, path_small, large, small}`（小图 420×580 / 大图 840×1168，缓存在 `~/.local/share/native-reader/covers/`）；给 `size="small"\|"large"` 或 `out` 只出一张。**辞典封面模板**，走 `core/vocab_card.lua` |
| `vocab.wordcard` | `{word, out?, theme?, book?, page?, ns?, scale?}` → `{ok, path, width, height, bytes}`；**单词卡片模板**（词/音标/词性+释义/科目/出处），`reader-agent vocab-wordcard <word> [out]` |
| `vocab.memo.add` | `{word, book?, page?}` → `{ok, added, has, count}`；重复加入幂等（`added=false`） |
| `vocab.memo.remove` | `{word}` → `{ok, removed, has, count}` |
| `vocab.memo.toggle` | `{word, book?, page?}` → `{ok, has, count}`，加入/移出二合一 |
| `vocab.memo.list` | `{limit?, order?, full?, ns?}` → `{ok, count, words[], path}`；默认最近在前，`order="asc"` 先来先背，`full=true` 逐词 join 词库补 `phon/pos/def/forms/ns`（`enriched/hit/miss` 报告补到几个） |
| `vocab.memo.stats` | `{}` → `{ok, count, path, oldest, newest}`，页脚/复习队列摘要用 |
| `vocab.memo.export` | `{format?="md"\|"tsv"\|"json", path?, order?}` → `{ok, count, path, format, hit, miss}`；默认落 `$HOME/待记单词_<日期>.md` |
| `vocab.memo.has` | `{word}` → `{ok, has}` |
| `vocab.due` | `{limit?, now?, full?, include_future?, skip_leech?, ns?}` → `{ok, count, total, counts{new,learning,mature,leech,due,future}, today, reviewed, words[]}`；**到期复习队列**，逾期最久在前，新词按加入时间；`full` 默认 true 逐词补 `phon/pos/def` |
| `vocab.review` | `{word, grade, book?, page?, ts?}` → `{ok, word, added, grade, grade_name, reps, lapses, interval, ease, due, due_in_days, next_in, leech}`；grade=`0..3` / `again|hard|good|easy` / `忘记|模糊|认识|简单`；词不在待记里自动加入 |
| `vocab.review.stats` | `{}` → `{ok, total, new, learning, review, mature, leech, due, today, reviewed, path}`，复习入口/页脚摘要用 |
| `vocab.review.log` | `{word?, limit?}` → `{ok, count, records[{word, ts, grade, grade_name}]}`，评分流水倒序 |
| `app.card` | `{path?\|markdown?\|html?, out?, base_dir?, width?, height?, scale?, theme?}` → `{ok, path, html, width, height}`；Markdown/HTML → PNG（md4c 解析 → litehtml 布局 → cairo 光栅化，色系取自 UI 主题或 `theme`）；`reader-agent card <md> [out]` |
| `app.maximize/fullscreen/dual/eye` | 视图切换；`state.dual` 是开关值，默认 `true`（是否真的左右两页看 `state.spread`；TXT 重排恒单栏） |
| `app.quit` | 退出 |

### 10.3.1 启动首页（历史书籍 + 单词库）

启动即进入 `lua/ui/home.lua`（`panel="home"`，`state.mode` = `home` / `more` / `detail`）：

- 上半部分：**阅读历史**（最近打开的书，点条目继续读，「更多」进书库，「清空」清历史）。
- 下半部分：**单词库封面**（按难度降序的前 10 份）＋「更多」按钮 → 分页网格（4×3，共 81 页 / 967 份）。
- 点封面 → 词表详情：难度 / 词数 / 科目 / 类型 / 排名 / 学习进度条（已学×词数×百分比、到期词数）/「开始学习」按钮 → 打开复习面板并限定该词表（`vocab.session {restart=true, deck=…}`）。
- `Esc` / 右键：详情 → 更多 → 首页逐级回退；首页再返回 = 退出。
- `app.capture` 只截整窗；首页截图验收就是 `app.capture`。
- 窗口启动规则（防「界面和桌面错乱」）：`window.lua` 里存的几何恢复时按
  `SDL_GetDisplayUsableBounds` 夹 x/y/w/h（尺寸 ≥ 可用区 96% 当最大化）；退出保存前同样夹一遍。
  建窗走 `WINDOW_HIDDEN`，等首帧 `draw()` 完成后再 `sdl.show_window(win)`（再按 `v.max`/`v.fs`
  补 maximize/fullscreen）——否则 SDL 第一次 present 前窗口区域是未绘制的，桌面会从窗口里漏出来一大块。
- 复习面板排版（两栏自适应）：**左边界 = 内容块左边**（返回按钮 / 标题同一线，不居中）。
  左卡按可用高（`ch = H - px(92,s) - px(72,s)`）尽量放大出图，1:1 贴图贴在左边界；
  **右栏紧跟卡片右边**（`rx = bx + dw + gapx`，`gapx = clamp(cw*0.045, px(48,s), px(140,s))`），
  按钮宽度吃掉右侧剩余空间、上限 `px(760,s)`；三档按钮竖排 + 下方键位提示整组垂直居中。
  卡片装不下时回落纯文本左栏（词/音标/释义/出处）。
- socket 额外动作：`app.home`（回首页）、`home.more`、`home.page {page}`、`home.deck {name}`、`home.study {name}`、`home.back`；
  底层数据接口：`vocab.decks {page, per}`（`{ok,total,page,pages,items[rank,name,score,words,ns,kind,bucket]}`，按难度降序）与
  `vocab.deck_detail {name}`（`{ok,name,rank,rank_total,score,kind,bucket,ns,words,learned,due,percent}`）。
- 封面用**辞典封面模板出的 PNG**：首页/更多页卡片画小图（420×580，`size="small"`），
  词表详情页画大图（840×1168，`size="large"`）；图片落在 `~/.local/share/native-reader/covers/`
  （按需生成、复用），解码走 `lua/ffi/png.lua`（libpng，零新 C 依赖）。未用 `vocab-data/covers/*.png`。

### 10.4 Agent 高层方法

```lua
local A = require("agent")
local a = assert(A.new())

a:openBook(path, page)   a:closeBook()      a:state()
a:next()                 a:prev()           a:goto(page) / a:gotoChapter(ch, page)
a:text(page)             a:scroll(dy)      a:zoom(z)       a:pan(dx)
a:toc()                  a:tocOpen()        a:tocSelect(i)  a:tocActivate(i)
a:bookmarks()            a:bookmarkAdd(note) a:bookmarkRemove(index)
a:settings()             a:setSettings(t)   a:settingsOpen(row) a:settingsAdjust(row, delta)
a:library()              a:libraryOpen()    a:librarySelect(i)  a:libraryActivate(i)
a:removeHistory(i, path) a:clearHistory()
a:dual()                 a:maximize()       a:fullscreen()      a:eye()
a:capture(path)          a:snapshot(path)   a:markdown(path)   a:quit()
a:read(count, opts)      a:turn(n, delay)   a:close()
```

- `read(count)` 会按当前布局读取连续页；双栏时同时返回右页。
- `snapshot` 只包含书的页面内容，不含工具栏、页脚、背景。
- `markdown` 导出当前页纯文本为 Markdown（标题 + 页码/章节/来源元信息 + 按页分段），
  文件名 `<书名>_<左页>_<右页>.md`（单页 `<书名>_<页>.md`），同名自动 `-1`、`-2`；
  文本优先取内嵌文本层，扫描页（无文字层且 `ffi/ocr` 可用）自动回落到 OCR。
  UI 上对应顶栏「文字」按钮（`click text`）。
- `app.capture` 仍保留，用于 UI 验收/调试；内容页给 Agent 用 `snapshot`。

### 10.4.1 桌面查词卡片（P1）

正文单击英文词 → 浮出卡片：**单词 / 音标 / 中文释义 / 「＋ 加入待记忆」按钮**。
不显示「属于哪份词表」（想知道词汇量用 `C` 看覆盖率）。卡片优先贴词的右侧，
放不下转左侧，纵向与词居中；同词再点或 `Esc` 关闭。

- 点按钮或按 `A` / `Enter` → 加入待记忆，按钮变「√ 已在待记忆（点此移除）」，再点移除。
- `C` → toast 显示本页覆盖率（本页 N 词、认识 K、比例）。
- 待记忆**两层存储**（跟 `vocab.rvd` 同一套思路：真相在文本、读取走 mmap 二进制）：
  - **journal（真相）**：`$READER_MEMO_FILE` 或 `~/.local/share/native-reader/vocab/memo.tsv`，
    append-only TSV（`A/D` 两行式），与只读的 `vocab.rvd` 解耦：
    `A<TAB>word<TAB>ts<TAB>book<TAB>page`，移除写 `D<TAB>word<TAB>ts<TAB>-<TAB>-`。
    每条记录都带书名与页号（1 基），供复习队列跳回原文；后行覆盖前行。
  - **快照（索引）**：同目录 `memo.bin`（`core/memo_bin.lua`），header 96 B 记
    `nwords/nbuckets/nbooks/池大小/journal 的 inode 与 size+mtime`，后接 16 B 定长 entry
    （`word_off/word_len/ts/book_id/page`）、开放寻址哈希桶（FNV-1a，零分配比较）、
    字符串池（词 + intern 过的书名）。打开 = `mmap` 一次，`has()` 不解析 TSV 也不分配。
  - **一致性**：journal 的 size/mtime 变了（外部追加、换文件）或快照坏（magic/version/
    截断）→ 自动回放 journal 重建快照；写路径永远先追加 journal 再更新内存，
    崩在两者之间只丢最后一行的索引，下次打开自愈。`MB.compact()` 可显式重建。
  - 2000 词实测：`memo.bin` 64 KB，重开走快照 0.02 ms，回放 TSV 5.6 ms，`has()` 2.5 µs/次。
- 命令行：`reader-agent vocab-memo [limit] [full]` / `vocab-memo-add <word>` /
  `vocab-memo-remove <word>` / `vocab-memo-toggle <word>` /
  `vocab-memo-stats` / `vocab-memo-export [path] [md|tsv|json]`。

### 10.4.1.1 词库两个出图模板（`lua/core/vocab_card.lua`）

- **辞典封面** `vocab.cover{name}`：**两个尺寸**（一张词表两张图）——
  `size="small"` 小图 210×290 逻辑 ×2 → **420×580 px**（只留科目/标题/难度/词数·排名，字号大，
  给首页/更多页的卡片），`size="large"` 大图 420×580 逻辑 ×2 → **840×1168 px**（完整版式，
  给词表详情页）。不给 `size`/`out` 时**两张一起出**：返回 `{ok, path, path_large, path_small,
  large={..}, small={..}}`；落盘到封面缓存目录 `$READER_COVER_DIR` 或
  `~/.local/share/native-reader/covers/v<版式版本>_<size>_<词表名>.png`
  （`core/vocab_card.lua` 的 `cover_dir()/cover_path(name,size)/ensure_cover/cover_pair`，
  已存在就复用，`force=true` 强制重画；改版式时把 `COVER_VER` +1）。
  科目配色来自 `core/deck_style.lua`（19 科 hex + 短名/英文代号，首页封面与出图共用同一套色）。
- **单词卡片** `vocab.wordcard{word}`：760 宽、高度自适应（scale=2），内容：单词 / 音标 /
  按词性拆分的中文释义（`n. v. vt. adj.` 拆行 + 色块徽标）/ 科目 · 票数 · 词形 · 出处（书名·页）。
  词不在词库里返回 `{ok=false, error="not found: ..."}`。
- 两者都是 `core.card.html()`（md4c+prepass+litehtml+cairo）出图，同级落 `.html` 便于调版；
  也可命令行：`reader-agent vocab-cover <词表名>`（默认出小图+大图两张到缓存目录，
  `vocab-cover <词表名> small|large [out.png] [theme]` 只出一张）/ `vocab-wordcard <word> [out.png]`。
- 阅读器内首页/更多页/详情页**直接显示这两张 PNG**：`lua/ui/home.lua` 的 `draw_cover` 走
  `ffi/png.lua`（libpng simplified API `png_image_begin_read_from_file` / `finish_read`
  → RGBA 缓冲 → `sdl.create_texture` + `update_texture`，LRU 48 张纹理缓存）；
  缓存 PNG 不存在就当场用模板画（≈50 ms/张）再读；模板或 libpng 不可用时回落程序化绘制 `draw_card`。
  缩小用 `SDL_RENDER_SCALE_QUALITY=1` 线性缩放。

**待记列表 = 复习队列的输入**：`vocab.memo.list{full=true}` 就是「该背什么」的
权威数据源（词 / 音标 / 词性 / 释义 / 出处页码），`order="asc"` 先来先背，
`vocab.memo.export` 落到手机或别的背单词软件。

### 10.4.2 记忆调度（SM-2 变体）

`vocab.memo` 回答「背哪些词」，`vocab.review` 回答「今天背哪几个」。

- **两层存储、互不覆盖**：`memo.tsv`（`A`/`D` 两行式，只有词+出处）与
  `review.tsv`（`R` 行，只存调度结果）都 append-only，改算法不用重写生词本。
- **`review.tsv` 一行一个状态**：
  `R<TAB>word<TAB>ts<TAB>grade<TAB>reps<TAB>lapses<TAB>interval<TAB>ease<TAB>due`，
  后行覆盖前行 → O(1) 恢复、崩溃只丢最后一行。
- **三档反馈（人给）**：`没记住` = again(0) / `还模糊` = hard(1) / `已经记住` = good(2)。
  面板上只有这三个按钮与 `1 2 3`；`easy`(3) 仍可由 Agent / 命令行评分，但不给按钮。
  - again：reps 归零、lapses+1、ease−0.20、**10 分钟后**再来（当天会重新进队列）；
  - hard：**还没上日台阶（iv<1，新词或刚忘过的词）→ 当天 4 小时后再考一次**；
    已上台阶（iv≥1）→ 间隔 ×1.2；两种情况都 ease−0.15；
  - good：iv<1（学习期）→ 1 天；否则 1 → 6 → interval×ease（SM-2 原式）；
  - easy：新词 4 天，否则 interval×ease×1.3、ease+0.15。
  - **评分即改权重**：一次评分写回该词的 `interval / ease / lapses / due`，
    下次取词按 `worth()` 排序，队列顺序随之变化（不需要单独「调权重」接口）。
  - 验收口径：新词三档必须互不相同 —— again 当日 10 分钟、hard 当日 4 小时、
    good 明天；「还模糊」再「已经记住」应落在 1 天，不许 4 小时内跳到 6 天。
- **护栏**：ease 夹在 [1.3, 2.8]；间隔 ≤730 天；1/6 天台阶不抖动，
  一周以上才 ±5% 稳定抖动（按词哈希，可复现），避免同一天挤爆；
  lapses ≥8 → `leech`（顽固词，可 `skip_leech` 跳过）。
- **队列排序**：到期词按 due 升序（逾期最久在前），新词按加入时间；
  `include_future=true` 可预览未到期的。
- 命令行：`reader-agent vocab-due [limit] [plain|future|no-leech]` /
  `vocab-review <word> <again|hard|good|easy|0..3>` /
  `vocab-review-stats` / `vocab-review-log [word] [limit]`。

### 10.4.3 复习面板与会话（R 键）

`R` 打开复习面板（也可 `app.review {open=true}`），一次只出一个词：

- 卡片内容：**单词 / 音标 / 词性+中文释义 / 出处（书名·页号）**，
  上一词的评分结果与到期预告做一行灰字提示（「认识 · 明天 · algorithm」），
  顶部进度 `复习 1/4 · 剩 2`。
- 三档反馈：键 `1 2 3`（= 没记住 / 还模糊 / 已经记住）或直接**点按钮**；
  空格 = 跳过（不计分）。`a h g e` 等字符串评分仍可由 `vocab.review` 传，
  但 `easy` 没有按钮。
- `G` 跳回该词原书页并关面板（`reader.goto` 同一个落点），`Esc` 关面板。
- 会话语义：一轮过完所有到期词，`again` 回队尾，hard/good/easy 即通过；
  `done` = 队列空且本轮无 again；20 轮护栏防死循环。
- 只读的 `vocab.due` / `vocab.recall` 用于 Agent 自己排计划；面板只是它的 UI。
- **日界按本地日历日**：日桶键 = `floor((now + tz_offset) / 86400)`，与
  `vocab.review.stats.today`（本地午夜起算）口径一致；不要再按 `floor(now/86400)`
  切桶——东八区会在本地 08:00 翻页，把一个自然日劈成两桶，且上午把「今晚才到期」
  的词算成逾期。`forecast.overdue` 与 `recall` 必须是同一个数。

```lua
local a = assert(require("agent").new())
a:call("app.review", {restart=true})            -- 开会话 → {ok, open, progress}
local r = a:call("app.review", {})               -- 当前词 + 进度
a:call("app.review_grade", {grade="good"})       -- 评分 → 自动进下一词
a:call("app.review", {open=false})               -- 关面板
```

> 键位依赖 `lua/ffi/sdl2.lua` 的 `SDLK_*` 常量；缺常量时按键**静默无效**
> （数字键与 `R`/`G` 曾因此失效），新增快捷键先确认常量存在。

### 10.4.4 正文英文标注（红下划线）

英文书里把「认识的词」或「生词」直接标在正文下，一眼看出该背哪些。

- **设置项 `underline`** 四档（循环顺序）：`off`（关）→ `core`（高质量词）→
  `hit`（词库命中）→ `new`（词库查不到 = 生词），默认 `core`。
  三处都能改：设置面板第 8 行「英文标注」、`U` 键循环、
  `settings.set {underline=...}`（socket 白名单里，漏加字段会静默变 nil）。
  唯一真源是 `ui/word_mark.ORDER/NAMES`，其余地方都从它读，别再各写一份。
- **`core` 的口径**：词库 `votes` = 有多少份词表收录该词（本库 967 份 / 80563 词），
  实测最强收录度 `max_votes=422`（43.6%），**没有词能到「80% 的词表」= 774**，
  所以 80% 落到**相对最强收录度**：`vocab_api.core_votes(0.8)` = `ceil(0.8×max)` = 338，
  全库约 800 词（top 1%）。一页 134 个不同词里命中 15 个，
  典型如 `study / obtain / positive / performs / transforms`，而 `algorithm / recursion`
  这类反而不够 —— 这就是用户要的「大多数词典都收的高质量词」。
- 判定走 `vocab_api.has_word(word, min_votes)`（`deck:lookup`，含词形折叠：
  `Algorithms` 命中 `algorithm`），词形先用小写再查一次；`min_votes=0` 即任意收录。
- **待记忆的词永远标，画成红色短长方形**（词首 35%、最短 8px、厚 3px，不是整词下划线）：`memo.tsv` 里的词（点「＋ 加入待记忆」
  加进去的、你还没记住的）不管当前是 `core` 还是 `hit` 模式都要标出来，`new` 模式下也照样加粗；
  「我正在背的词，翻到原文必须一眼认出来」。待记忆清单变化（加/移）会让标注缓存失效，
  按 memo 条数判定，不用重启。memo 判定含词形折叠，442 次 `pcall(m.has)` ≈ 0.15 ms/页。
- 只标**纯英文词**：长度 4–32、`[%a][%a%-']*`（允许 `well-known` / `don't`），
  中文、数字、断词残留（末尾连字符）一律跳过；太短的 `a/is/of` 不标，否则糊住正文。
- 画法：`rd.page_words` 一次吐整页词矩形（一页 3.8 ms，首页 58 ms 含 stext 首建），
  Lua 侧判定后按 `页:布局签名:模式` 缓存，绘制层在页纹理之后叠红色线（`MARK_INK`），
  不影响分页与翻页。
- `core` 模式的阈值每个 `word_mark` 实例只算一次（`attest` 扫全库 56 ms，
  由 `vocab_api.core_votes` 内部缓存）；词库没挂上时整页不标，不崩。
- 截图两路都覆盖：`app.capture` 走 SDL 绘制层本来就有；`app.snapshot` 是重新
  `rd.render_page` 拼像素、绕过绘制层，所以额外用 `wmark:paint_rgba` 把线画进缓冲——
  **两条路必须一致**，只改绘制层会让截图丢标注。
- 双栏时左右页都标（右页 = 下一页）；双语对照（`v.bil`）只标原文侧，避免译文串行。
- TXT 文档不标（无文字层矩形信息）。

```lua
local a = assert(require("agent").new())
a:setSettings({underline="core"})  -- 默认：只标高质量词（top 1% 收录度）
a:setSettings({underline="hit"})   -- 只要词库收录就标
a:setSettings({underline="new"})   -- 只看生词
local p = a:snapshot()             -- 截图里也有下划线
a:setSettings({underline="off"})
```

### 10.5 原始协议

Unix socket，JSON Lines：

```json
{"cmd":"state"}
{"cmd":"list"}
{"cmd":"click","id":"reader.next"}
{"cmd":"call","fn":"reader.open","args":{"path":"/books/a.epub","page":1}}
{"cmd":"call","fn":"reader.zoom","args":{"zoom":1.25}}
{"cmd":"call","fn":"app.snapshot","args":{}}
```

### 10.6 窗口兜底

`automation/x11.lua` / `automation/xdo.lua` 仅用于窗口定位、激活、X11 截图兜底；
正常操作优先走 `reader-agent` / `agent.lua`，不要像素猜坐标。

### 10.7 底层原理：LuaJIT FFI + X11 / libxdo / 截图

外部自动化有两层，优先级从高到低：

1. **应用内语义 API（首选）**：`lua/core/automation.lua` 在 App 进程内监听 Unix socket；`src/ctl/*_ctl.c` 提供 `ctl_open/call/state` 等 C ABI；Lua 通过 `ffi.load("lib*_ctl.so")` 连接。操作是 `click(id)` / `call(fn,args)`，不碰像素。
2. **X11 兜底（无应用 API 时）**：LuaJIT 直接 FFI 调 `libX11` / `libXtst` / `libxdo` 做窗口查找、激活、鼠标/键盘注入。

#### FFI 原理

LuaJIT FFI 不需要写 C 扩展：用 `ffi.cdef` 声明 C 结构/函数，用 `ffi.load` 加载 `.so`，之后像调用 Lua 函数一样调用 C。

```lua
local ffi = require("ffi")
ffi.cdef[[
typedef unsigned long Window;
typedef struct xdo xdo_t;
xdo_t *xdo_new(const char *display);
int xdo_move_mouse(const xdo_t *xdo, int x, int y, int screen);
int xdo_click_window(const xdo_t *xdo, Window window, int button);
int xdo_send_keysequence_window(const xdo_t *xdo, Window window,
    const char *keysequence, unsigned int delay);
]]
local xdo = ffi.load("xdo")          -- libxdo.so
local h = xdo.xdo_new(nil)            -- nil = 使用当前 DISPLAY
xdo.xdo_move_mouse(h, 300, 200, 0)    -- 绝对坐标
xdo.xdo_click_window(h, win, 1)       -- 窗口内点击
xdo.xdo_send_keysequence_window(h, win, "ctrl+l", 0)
```

#### 用到的底层库

| 库 | 作用 |
|---|---|
| `libX11.so.6` | `XOpenDisplay`、`_NET_CLIENT_LIST`、`_NET_WM_NAME`、`XGetClassHint`、`XGetGeometry`、`XTranslateCoordinates`、`XSync/XFlush` |
| `libXtst.so.6` | `XTestFakeButtonEvent` / `XTestFakeKeyEvent` / `XTestFakeMotionEvent`，底层输入注入 |
| `libxdo.so`（libxdo3） | 对 X11/XTest 的高层封装：窗口查找、激活、移动、点击、按键、输入文本 |
| `libagentkit.so` | `ak_capture(x,y,w,h,out.png)`，X11 root/窗口截图兜底；路径 `/opt/my-agent/agentkit/lib/libagentkit.so` |
| SDL2 + `stb_image_write` | 应用自截图：`SDL_RenderReadPixels` → `stbi_write_png`，确定性最好 |

#### 窗口定位与坐标

- 窗口列表：`_NET_CLIENT_LIST`；标题：`_NET_WM_NAME` / `XFetchName`；形态：`XClassHint` 的 `res_name/res_class`。
- 使用 **WM_CLASS** 优先于标题，避免误认终端/浏览器。
- 客户区坐标：`XGetGeometry` + `XTranslateCoordinates` 到 root；WM 装饰、reparent、最大化会改变几何，点击前必须 `refresh()`。
- 点击流程：`activate()` → `raise()` → `refresh()` → 窗口内相对坐标点击。
- 合成鼠标移动可能不触发 hover/tooltip；需要 hover 时用真实 motion 序列或改用应用 API。

#### 自动 UI 检测

- **语义检测优先**：`state()` 返回书名/页码/进度/面板状态；`actions()` 列出可点击动作。用它判断操作是否成功，不靠猜。
- **视觉检测兜底**：`app.snapshot`（只含书页内容）或 `app.capture`（整窗）→ PNG → Agent Read 读图。
- X11 截图仅在应用自截图不可用时使用 `Win:capture()` / `capture_screen()`。
- 失败证据存 `artifacts/<timestamp>/`：`state_before.json`、`state_after.json`、`screenshot.png`、`app.log`。

#### 新应用复用清单

要把一个 App 接入这套自动化，复制/实现这些关键件：

```text
automation/xdo.lua        # FFI：X11 + Xtst + libxdo，窗口/鼠标/键盘
automation/x11.lua        # 窗口对象：activate/center/move/click/key/type/capture
lua/core/automation.lua   # 应用内 Unix socket JSON 服务（模板）
src/ctl/*_ctl.c           # C ABI：ctl_open/call/state/click（模板）
automation/reader.lua     # Lua FFI 客户端（改名复用）
automation/agent.lua      # 高层语义 API（改名复用）
tools/agent_reader.lua    # JSON CLI（改名复用）
```

可选依赖：`libagentkit.so`（截图兜底）。只要保持 `state / actions / click / call` 与 JSON 返回结构一致，上层 Agent 就能像管道一样组合不同小应用。

## 11. 常用命令速查

```bash
./tools/build.sh                # 编译；桌面启动直接用它（重启 app 生效）
./tools/run.sh                  # 开发运行（仓库 build/）
./tools/test.sh
./tools/package.sh              # 只生成发布包 dist/
./tools/install.sh              # 可选：把发布包安装到 ~/.local/share/native-reader

./tools/reader-agent open /path/book.epub 1   # 自动拉起 + 打开
./tools/reader-agent launch
./tools/reader-agent state
./tools/reader-agent text
./tools/reader-agent read 5
./tools/reader-agent snapshot
./tools/reader-agent zoom 1.25
./tools/reader-agent pan 80
./tools/reader-agent quit

./tools/reader-lua -e 'local A=require("agent"); local a=assert(A.new());
  print(a:state().state.page); print(a:text().text); a:close()'
```

## 12. 参考

- `native_reader.md`（尤其附录 A：全自动开发/测试规范）
- `/opt/WordCard/AGENTS.md`
- `/opt/WordCard/automation.md`
- `automation/xdo.lua`、`automation/x11.lua`（复用 WordCard，已适配 native_reader）
