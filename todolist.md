# reader × 词汇学习 / 双语阅读迁移清单

> 结论：**不迁移 WordCard 的代码与 UI，从 0 重写需要的功能。**
> WordCard 只作为行为参考和 StaticPy 语言管线的调用方；reader 保持原生 C + LuaJIT + SDL2 的轻量架构。

---

## 0. 目标与非目标

### 目标

在 reader 内实现：

1. **边读边查**：选中单词/段落 → 释义或翻译。
2. **边读边记**：一键加入生词；自动记录书名、句子上下文。
3. **SM-2 复习**：到期队列、0–5 评分、下次复习时间。
4. **双语阅读**：段落原文 + 按需译文，不打断阅读流。
5. **对外 Agent API**：上述能力全部可被外部 Agent 调用。

### 非目标（暂不做）

- 不迁移 WordCard 的 Flutter UI、数据库结构、任务/卡片/口语体系。
- 不复制 WordCard 的 C 源码；SM-2 按公开算法重写。
- 首期不做 OCR、TTS、ASR、卡片导出、微信/语音。
- 不引入 WebView / Electron / Flutter。

---

## 1. 总体架构

```text
reader UI (SDL2)
  ├─ lua/core/vocab.lua        生词/掌握度/SM-2（自己实现）
  ├─ lua/core/translate.lua    翻译/释义适配层
  │    └─ StaticPy 语言管线（优先）
  │         ├─ wc_translate    OpenAI 兼容 /v1/chat/completions
  │         └─ wc_define       词典 + 可选 LLM
  ├─ lua/core/store.lua        原子持久化（复用）
  └─ automation/agent.lua      对外 API
```

原则：

- **优先集成 StaticPy 管线**：先进程调用，稳定后再考虑 FFI。
- 翻译/查词失败不阻断阅读；超时/取消必须可用。
- 所有新能力都同时暴露 CLI + Agent API。

---

## 2. 优先级 P0：集成 StaticPy 语言流水线

### 2.1 先确认可用的入口

参考路径（只调用，不复制实现）：

```bash
# 翻译：text -> out.txt；url/model 可省略
native/staticpy/translate/wc_translate "text" /tmp/out.txt \
  http://127.0.0.1:8081/v1/chat/completions deepseek-flash

# 查词：支持多个词、词典 TSV、可选 LLM
native/staticpy/define/wc_define abandon --dict data/wordlists/cet4.tsv

# 电子书解析（reader 已有 MuPDF，可后置）
native/staticpy/ebook_text/wc_ebook_text <book>
```

环境变量：

- `WC_LLM_URL`：默认 `http://127.0.0.1:8081/v1/chat/completions`
- `WC_LLM_MODEL` / `DEEPSEEK_MODEL`
- `DEEPSEEK_API_KEY`（可选）
- `READER_STATICPY_ROOT`：StaticPy 根目录，默认 `/opt/WordCard/native/staticpy`
- 运行 `wc_define`/`wc_translate` 时需带对应 `LD_LIBRARY_PATH`

### 2.2 写适配层（不依赖 WordCard 源码）

新增：

```text
lua/core/staticpy.lua     # 进程调用、超时、临时文件、错误归一化
lua/core/translate.lua    # translate.text / translate.paragraph
```

要求：

- [ ] `translate.text(text, opts)` → `{ ok, text, error }`
- [ ] 支持 `url/model/dict` 覆盖
- [ ] 超时（默认 90s）与取消
- [ ] 失败返回空译文，不抛到 UI
- [ ] 不在主线程长时间阻塞：先 `busy` 状态，后续可换后台进程/FIFO
- [ ] 临时文件落在 `$XDG_RUNTIME_DIR` 或 `/tmp/opencode`，用完删除

### 2.3 对外 API（P0 验收）

```json
{"cmd":"call","fn":"translate.text","args":{"text":"hello","url":"..."}}
{"cmd":"call","fn":"vocab.lookup","args":{"word":"abandon"}}
```

Agent/CLI：

```bash
reader-agent translate "hello world"
reader-agent lookup abandon
```

验收：

- [ ] 本机 llama-server 或 DeepSeek 可用时，能返回中文
- [ ] 服务不可用时返回清晰错误，不崩溃
- [ ] Agent 与 UI 使用同一个适配层

### 2.4 打包策略（后续）

- 开发期：`READER_STATICPY_ROOT=/opt/WordCard/native/staticpy`
- 发布期：只打包实际用到的二进制 + 依赖 `.so` + 词表
- 模型不打包；通过 `WC_LLM_URL` 连接本地 llama-server
- 明确许可证：StaticPy 产物、词典、模型各自独立

---

## 3. P1：生词与 SM-2（从 0 实现）

### 3.1 数据结构

```lua
vocab = {
  ["word|book"] = {
    word = "abandon",
    lemma = "abandon",
    phonetic = "",
    definition = "",
    sentence = "",          -- 原文上下文
    book = "/path/book.epub",
    page = 12,
    created = 0,
    updated = 0,
    due = 0,                -- unix 秒
    interval = 1,           -- 天
    ease = 2.5,
    reps = 0,
    lapses = 0,
    status = "new",         -- new/learning/review/mastered
  }
}
```

存储：

- [ ] `~/.local/share/native-reader/vocab.lua`（原子写入，复用 `ui/store.lua` 风格）
- [ ] 不塞进现有 `state.lua`，避免阅读进度和词库互相影响

### 3.2 SM-2（自己写）

规则：

- [ ] quality 0–5；`quality < 3` 视为忘记
- [ ] 首次记住：interval = 1 天；第二次 = 6 天；之后 `interval * ease`
- [ ] 忘记：reps=0，interval=1，lapses+1
- [ ] `ease = ease + (0.1 - (5-q)*(0.08 + (5-q)*0.02))`，下限 1.3
- [ ] `due = now + interval*86400`
- [ ] 连续 reps≥5 且 interval≥21 天 → mastered

单元测试：

- [ ] 固定输入序列，断言 interval/ease/due
- [ ] 不依赖时间：注入 `now`
- [ ] 不依赖 WordCard 实现

### 3.3 API

```text
vocab.add {word,definition,sentence,book,page}
vocab.lookup {word}
vocab.due {limit}
vocab.review {word|id, quality}
vocab.stats
vocab.remove {word|id}
```

- [ ] Agent 方法：`addWord/lookupWord/dueWords/reviewWord/vocabStats/removeWord`
- [ ] CLI：`reader-agent vocab.add ...` 等
- [ ] 先无 UI，用 API 测试闭环

---

## 4. P2：阅读页交互

### 4.1 选词

- [ ] 单击词：选中并显示释义/翻译浮层
- [ ] 拖选/双词短语：先支持单词，短语后置
- [ ] 键盘：`V` 查词、`Ctrl+Enter` 加入生词
- [ ] 仅对文本来源（EPUB/MOBI/AZW3/TXT）启用；PDF 扫描版后置

### 4.2 翻译

- [ ] 段落“译”按钮 → 下方插入译文
- [ ] 按需翻译，不预翻译整章
- [ ] loading/失败/重试
- [ ] 双语模式可开关

### 4.3 生词面板

- [ ] 当前书生词
- [ ] 到期复习队列
- [ ] 0–5 评分
- [ ] 删除/重置
- [ ] 全部走 SDL 面板，不引入新 UI 框架

---

## 5. P3：性能、测试、发布

- [ ] 翻译进程异步化，避免阻塞 SDL 主循环
- [ ] 查词结果缓存（word+dict）
- [ ] 翻译缓存（段落 hash）
- [ ] `tools/auto_vocab.lua`：SM-2 + 假翻译服务回归
- [ ] `tools/test.sh` 纳入词汇/翻译测试
- [ ] 打包：`wc_translate`/`wc_define` + 依赖 + 词表；模型外置
- [ ] AGENTS.md 增补“词汇/翻译”对外 API

---

## 6. 实施顺序（严格按此推进）

1. [ ] `lua/core/staticpy.lua` + `lua/core/translate.lua`
2. [ ] `reader-agent translate` / `lookup` + 假服务测试
3. [ ] `lua/core/sm2.lua` + 单元测试
4. [ ] `lua/core/vocab.lua` + 存储 + Agent API
5. [ ] 阅读页查词/翻译弹窗
6. [ ] 生词面板 + 复习队列
7. [ ] 双语段落模式
8. [ ] 缓存、异步、打包、文档

---

## 7. 风险

- **本地模型依赖**：没有 llama-server/网络时翻译不可用，必须有清晰降级。
- **阻塞**：`wc_translate` 是同步 HTTP 调用，先 busy 状态，后续进程化。
- **许可证**：StaticPy 二进制、词典、模型分别确认。
- **PDF 选词**：PDF 文本层可做；扫描版需要 OCR，首期不做。
- **数据迁移**：不迁移 WordCard 数据；从空词库开始。

---

# 第二部分 · 辞典项目：书为主，词表退居幕后

> 一句话：**不安排你读什么，只告诉你读得够不够、记没记住。**
> 词表负责统计与回顾，阅读负责动力与上下文。

## 8.0 状态

已完成（本文件上半部分 §2–§5 里真正落地的部分）：

- [x] 双语并排阅读（左英右中），顶栏「双语」按钮切换，`lua/ui/bilingual.lua`
- [x] 本机翻译后端：进程内直链 libllama + Hunyuan-MT-7B，`src/trans/llama_local.cpp`
- [x] 在线翻译后端：OpenAI 兼容 HTTP，C 线程 + libcurl 异步，`src/trans/api_client.cpp`
- [x] 后端四档 auto/local/api/off，本机译不出自动转在线（`f9306dd`）
- [x] 段落/表格整块不跨页（MuPDF 层补丁，全格式生效）

未开工：查词、生词、SM-2、词表挂载 —— 即下文 §8.1–§8.11。

## 8.1 要解决的问题

| 现状 | 症状 |
|---|---|
| 只靠读电纸书记词 | 遇到什么记什么，无覆盖度概念，记了也不知道够不够 |
| 只背词表 | 有系统但枯燥，脱离上下文，第 3 天放弃 |
| 二者割裂 | 读书时不复习，复习时不读书，两套进度互不相认 |

关键判断：这是**动力问题**，不是记忆问题。所以词表要退到统计层，
不要变成「今天必须背完 50 个」的第二份工作。

## 8.2 设计原则（硬约束）

1. **阅读零打扰**：翻页路径上不准弹窗、不准自动查词、不准自动发音。
2. **词表不排课表**：没有「今日任务」，没有连续打卡，没有未完成红点。
3. **只在两个时机回顾**：章节末、退出 App。错过就错过，下次再说。
4. **例句用书中原文**：不用词表自带例句，用你刚读过的那一句。
5. **可完全关闭**：不用这功能的人，界面与现在逐像素一致。
6. **不引新依赖**：词表 1 万行 TSV 载入 7.4 ms、查词 0.1 ms，
   用 Lua table + 现有 `store.lua` 原子写即可，**不引入 sqlite**。

## 8.3 数据源：lilinji/English

- 仓库 https://github.com/lilinji/English ，960+ 份词表，2169 stars，~508 MB
- 统一 schema 四列：`单词 / 音标(IPA) / 释义 / 例句(可选)`
- 分类目录：中小学同步 328、中考 9、高考 47、大学英语 69、四级 30、专四 15、
  六级 46、专八 14、考研 190、研究生 9、考博 6、雅思 28、托福 21、
  商务 BEC 4、国际英语 12、新世纪英专 12、新概念 16(+108 篇精讲)、
  IT/扇贝 18、其他 93
- **许可证：无 LICENSE 文件**，README 声明「聚合自公开材料，仅限个人非商业学习」
  → 只能本机自用与功能验证，**禁止打进 `dist/` 发布包**；禁止公开转载词表。
- 格式：`.xlsx` 为主，少量 `.xls`（BIFF 二进制）、`.txt`
- 精讲笔记 `.docx` / `.pdf`（新概念 3/4 册，108 篇）—— 后续可当书读

### 首期选定词表

- 默认 **考研 5500**（`5.考研/`）：词量适中、覆盖学术与一般文本
- 备选 **雅思 8000**（`7.雅思/`）：覆盖面最广
- 不选新概念：教材词与小说/纪实文本重合度低，覆盖率数字会很差，打击动力

## 8.4 数据管线（开发期工具，不进发布包）

```text
tools/vocab_import.lua
  xlsx(解 zip) → 定位 sharedStrings.xml + sheet1.xml → 抽四列 → 归一化
  → ~/.local/share/native-reader/vocab/<deck>.tsv
```

### 实测格式（218 份真实样本，必须按此实现）

| 实测项 | 结论 |
|---|---|
| `sharedStrings.xml` | **只有 6/218 份有**；其余 97% 是 `t="inlineStr"` 内联字符串 |
| 中文与音标编码 | 全是 **XML 数字实体**（`&#21333;&#35789;` = 单词），必须先解码再比对 |
| 列结构 | 常见「单词 / **英音** / **美音** / 释义」四列（两列音标！），README 说的「单词/音标/释义/例句」不是主流 |
| 表头文字 | 单词 / 英音 / 美音 / 释义；也有 Word/Phonetic/Definition |
| 单元格定位 | 按 `r="B7"` 列字母解析，不能假设连续（空列会缺） |

### 实现（已完成，`tools/vocab_import.lua`，16.8 KB）

- [x] xlsx 即 zip：LuaJIT FFI 直调 `libzip`（`zip_open/get_name/fopen/fread`），无新依赖
- [x] 双路取文本：`t="inlineStr"` 拼 `<t>` 多段；`t="s"` 走 `sharedStrings` 池下标
- [x] 实体解码：`&#NNN;` / `&#xHH;` / `&amp;` 等，自带 UTF-8 编码器（Lua 5.1 无 utf8 库）
- [x] **按表头文字匹配列**，不按列号；英音取 `phon`，美音列忽略（避免两列音标打架）
- [x] 表头认不出 → 启发式推断（英文词列 ≥70% / `[..]` 音标列 / 最长中文列），并打印警告
- [x] 归一化：去零宽字符、压缩空白、行首序号、音标统一包 `/.../`、释义提词性前缀
- [x] 去重：同词多义合并，释义用 `；` 连接（2023 卷合并 577 条）
- [x] 输出 TSV：`word \t phonetic \t definition \t pos`，先写 `.tmp` 再 rename（原子）
- [x] `.txt` 词表走同一归一化；`.xls`（BIFF）明确报错提示另存为 xlsx
- [x] `--limit N` 试跑、`-o` 指定输出、默认落 `~/.local/share/native-reader/vocab/<deck>.tsv`

### 首批转换结果

| 词表 | 词条 | 合并重复 | 备注 |
|---|---:|---:|---|
| 2023考研英语真题5500词 | **5189** | 577 | 首选：无音标 8.9%，释义 100% 含中文，无非英文词 |
| 2013考研词汇正序版 | 6393 | 597 | 覆盖更全，重词多 |
| 2019考研高频核心词汇速记 | 2995 | 10 | 只核心词，干净 |
| 2022墨墨深度记忆 核心词 | 2023 | 0 | 太小，作补充 |

### 全量转换结果（967 份全跑，已完成）

代码拆成两层：`lua/core/vocab_import.lua`（库，可 `require("core.vocab_import")`）+ `tools/vocab_import.lua`（CLI/批量驱动）。

```bash
luajit tools/vocab_import.lua --all /home/quqiufeng/Downloads/English-wordlists [-o 输出根] [--force]
```

- 输出根：`~/.local/share/native-reader/vocab/all/`，**按原科目目录层级保留**（`1.全国各大教材版本中小学同步/人教版/…tsv`）
- 索引：`all/INDEX.tsv`（`file 	 words 	 rows`）
- 增量：目标 TSV 的 mtime ≥ 源文件时跳过，重跑只补新/改动文件

| 结果 | 数值 |
|---|---:|
| 转换成功 | **964 份**（源共 967，3 份旧版 .xls 未转） |
| 累计词条 | **2,119,927** |
| 输出体积 | 175 MB / 968 个 TSV |
| 失败 | 0 |

分科目：中小学 328、考研 190、其他 93、大学英语 69、高考 47、六级 46、四级 30、雅思 28、托福 21、扇贝IT 18(转15)、新概念 16、专四 15、专八 14、国际英语 12、新世纪英专 12、中考 9、研究生 9、考博 6、商务英语 4。

抽检 400 份 / 71 万词条：**音标覆盖 94.4%、中文释义 100%**；被标为「怪词」的多是 `in one's absence`、`can't help but` 这类**词组条目**，属正常内容。

已知遗留（P1 再处理，不影响 P0）：
1. **3 份 `.xls`（BIFF8）未转**：`9.扇贝英语（IT）/{Python词汇（基础版）, JAVA程序员英语通关单词, 计算机专业英语词汇}.xls`。批量驱动已改为明确列入「未转换」清单，不再误交给 txt 解析器（此前会产生乱码 TSV）。要吃得写个极简 BIFF 解析（BOF/SST/LABELSST/RK），或人工另存 xlsx。
2. **`2.高考/Word It! 优先顺序高考单词.xlsx` 只有 1 词**：源文件 220 行释义列（D 列）全为空，是源数据缺陷，不是解析 bug。
3. 34 份表头无法识别、走内容推断（日志里有 `警告：表头未识别`），抽检结果正常。

### 逐份校验（`tools/vocab_check.lua`，964 份全过）

```bash
luajit tools/vocab_check.lua [词表根目录]     # 明细落 ~/.local/share/native-reader/vocab/CHECK.tsv
```

| 检查项 | 结果 |
|---|---|
| 文件数 / 总词条 | 964 / 2,119,927 |
| 损坏 / 空文件 | **0 / 0** |
| 乱码行（控制符、U+FFFD） | **0** |
| 列数异常行 | **0** |
| 非法单词（非 ASCII 词形） | **0** |
| 文件内重复词 | **0** |
| 无中文释义 | 91 条（0.004%），全是 `abbr. (=blood group)`、`＝ appearance money` 这类正常的英文缩写释义 |
| 无音标 | 185,911（8.77%）；59 份覆盖 100%，14 份整份无音标（完全版四/六/考研考纲、语料库5000 等） |

OK 894 份 / WARN 70 份（WARN 全部只因上述 91 条英文缩写释义）/ BROKEN 0 / EMPTY 0。

**载入压测**（全量合并）：2,119,927 行 → **去重后 80,146 个词**，`os.clock` 2.2 秒，内存约 39 MB；抽样查词全部命中。

### 校验中发现并修掉的缺陷

- **GBK 编码的 txt 会整份乱码**：`9.扇贝英语（IT）/雅思NAWL学术词汇.txt` 是 GBK（15 份 txt 里唯一一份）。
  已在库里加编码探测 `read_text_utf8()`：UTF-8 直通 → BOM/UTF-16 剥壳 → 非 UTF-8 用 **LuaJIT FFI 调 libc `iconv`** 依 GB18030/GBK/BIG5 回退（无外部进程、无新依赖）。修后 963 词中文释义全正常。
- **批量驱动把 `.xls` 当 txt 读**：产出过 3 份乱码 TSV，已删；现在 `.xls` 单独列进「未转换」清单，不再静默产出坏数据。

### 仍存在的缺口（都可接受，已确认非解析 bug）

1. 3 份 `.xls`（BIFF8）未转 —— 见上。
2. `2.高考/Word It! 优先顺序高考单词.xlsx` 只 1 词 —— 源文件 220 行释义列全空。
3. 跨表合并时同一个词会命中几十份词表（重复率 96%：212 万行 → 8 万词），
   P0-4 查词必须定**词表优先级**（考研/雅思 → 四六级 → 教材 → 其他），
   否则 `abandon` 的释义来源会随文件遍历顺序漂到「人教版高中英语」这种冷门表。

不做：运行时解析 xlsx（导入一次即转 TSV，阅读时只读 TSV）。

### 封面图（`tools/vocab_covers.lua`）

源项目**没有**按科目的封面素材：顶层只有 1 张总览图（`Gemini_Generated_Image_*.png`）和 12 张宣传 SVG（`assets/slides/P01–P12.svg`，是项目介绍页不是科目封面），抽查 85 份 xlsx 的 `xl/media/` 也全为空。所以封面**自己生成**，数字全部来自真实统计。

**粒度是「一册一张封面」，不是「一科一张」** —— 共 964 份词表 = 964 张卡，另附 1 张 19 科总览。

```bash
luajit tools/vocab_covers.lua --overview   # 只出 19 科总览（1 张）
luajit tools/vocab_covers.lua --books      # 只出每册封面（按科目分图）
luajit tools/vocab_covers.lua              # 两种都出（默认）→ ~/vocab-covers/
```

- **总览** `00-overview.png`（1684×1074）：19 科各 1 卡，给短名 / 英文代号 / 词条数 / 册数 / 占比条 / 3 个不重复样词。
- **单册封面** `NN-科目.png`：每册 1 卡，给书名（最多 3 行自动折行）、样词、词条数。按科目分图，共 31 张（19 科，超 48 册的科目分页）。
  - 中小学同步 328 册 → 7 张；考研 190 → 4 张；其他专项 93 → 2 张；大学英语 69 → 2 张；其余各 1 张。
  - 每张最多 4 列 × 12 行 = 48 卡，避免出现 6000px 长条图（初版考研一张图 6490px 高）。
- 数据源 `vocab/all/INDEX.tsv`（`file\twords\trows`），按目录聚合，不二次扫描 TSV。
- 样词取法：**从文件 1/3 处开始扫**（不是从第 1 行），否则所有册都会取到开头的 `abandon`；同科内去重。
- 渲染链：生成 SVG → ImageMagick `convert` 出 PNG。自定义字体需先注册 fontconfig，否则 IM 会**静默丢弃**该行文字（无报错）：
  `cp assets/fonts/TsangerJinKai02-W0*.ttf ~/.local/share/fonts/ && fc-cache -f`。
- 产物：`artifacts/covers/`（31 张，已 Read 验收）。

19 科规模（册数 / 词条）：中小学同步 328/75026、高考 47/154310、中考 9/17411、四级 30/98002、六级 46/152215、专四 15/72843、专八 14/82337、考研 190/768983、考博 6/45185、研究生 9/53226、托福 21/78428、雅思 28/97483、大学英语 69/77848、商务 4/10282、国际英语 12/7386、新概念 16/7421、新世纪英专 12/6304、其他 93/275455、扇贝 IT 15/39782。合计 **964 册 / 2,119,927 词条**（与 `INDEX.tsv` 逐行求和一致）。

### 运行时词库（`lua/core/vocab.lua`，P0-3，纯内存、无 sqlite）

阅读时要做的就是「查词 + 覆盖率」，全内存足够，不引入 sqlite（10 万词级 TSV 本来就只有十几万行）。

```lua
local V = require("vocab")
local v = V.load({ "~/.local/share/native-reader/vocab/all/5.考研" })  -- 目录或文件
v:lookup("abandoned")   -- → {word,def,phon,pos,votes,forms}, 命中的归一形
v:coverage(text)        -- → {total,known,ratio,unique,unique_ratio,lemma_hits,unknown,lemma}
```

- **合并规则 = 多数票**：分歧词里多数版压倒性（`process` 387 份 vs 其他 2–9 份），
  实测 88.5% 词释义全库一致、11.5% 分歧以排版差异为主 → 取「被最多份词表采用的释义」，
  不按科目人工排优先级（§8.4 早前担心的「遍历顺序漂移」由此自动消除）。`votes` 即收录份数，
  可当可信度用。
- **词形折叠**：复数/三单 `-s/-es/-ies`、过去 `-ed/-ied`（含双写还原 `stopped→stop`）、
  进行 `-ing`、比较级 `-er/-est`；先精确命中，未中再折叠。`coverage` 把「折叠才命中」单独记进
  `lemma_hits/lemma`，不再混进「未收录」。
- **归一**：小写、剥首尾标点、弯撇号 `’→'`（`here’s`、`it’s` 直接踩过坑）。

实测（`Algorithms-JeffE.pdf` 抽 11 页正文，3,780 词次）：

| 指标 | 数值 |
|---|---:|
| 全库载入（964 份 / 212 万行 → 80,047 词） | **3.5 s** |
| 词次覆盖率 | **93.0%**（3,514 / 3,780） |
| 词形覆盖率 | 85.1%（956 / 1,123） |
| 变形命中 | 285 次 |
| 未收录 top | 全是书里的歌谣/算法术语：`alouette`、`recursion`、`asymptotic` 等 |

> P0 验收门槛「覆盖率 <30% 就换词表」→ **93.0% 远超，全库合并方案成立**。
> 载入 3.5 s 是阅读时不该付的代价；接 UI 时先只载当前科目的目录（商务 4 份 = 10,282 行几乎瞬时），
> 或把合并结果落成一份缓存 TSV 再按需载入（P1）。

## 8.5 数据模型

```text
~/.local/share/native-reader/
├── vocab/<deck>.tsv          # 只读词表，导入产物，约 300 KB / 万词
└── vocab_state.lua           # 学习状态，原子写，复用 store.lua 风格
```

```lua
vocab_state = {
  deck = "kaoyan5500",
  words = {
    ["resilience"] = {
      seen   = 3,             -- 在书里遇到过几次
      first  = 1700000000,    -- 首次遇到的 unix 秒
      last   = 1700000000,
      status = "new",         -- new / learning / review / mastered / ignored
      -- SM-2 字段
      reps = 0, lapses = 0, ease = 2.5, interval = 1, due = 0,
      -- 上下文
      ctx = { { book = "...", page = 90, sentence = "..." } },  -- 最多留 3 条
      marked = false,         -- 用户主动标记「要记」
    },
  },
  ignored = { ["the"] = true },  -- 用户点了「不要提示」
}
```

- [ ] 单个 `vocab_state.lua`，与 `state.lua`（阅读进度）、`settings.lua` 分离
- [ ] 写盘节流：改动标脏，退出/关书时写一次；崩溃最多丢一次会话的状态
- [ ] 词表切换不清空状态（同一词在不同词表间共享 `seen`）

## 8.6 三处 UI 触点（全部轻量，可一键关闭）

### 触点 1 · 页脚统计（只读，不打扰）

- [ ] 页脚现有行右侧追加浅色小字：`本页 12 词在表内 · 全书覆盖 63%`
- [ ] 覆盖度 = 全书不重复命中词 / 词表总词数，渲染完一页增量更新，不重扫全书
- [ ] 首帧无数据时不显示，避免 `0 词` 这种打击性文案

### 触点 2 · 页内极轻标记

- [ ] 命中词、且 `status ~= "ignored"`，在词下画 2px 浅色短横（主题色降饱和）
- [ ] **默认关闭**，设置里开「标记词表中的词」才显示
- [ ] 不弹窗、不自动查词；想看释义仍是现有的双击查词（§8.7）
- [ ] `status == "review"` 且 `due <= now` 的到期词，用更深的颜色（这是唯一
      主动提示，且只提示你本来就要复习的词）

### 触点 3 · 章节末 / 退出时回顾

- [ ] 触发：翻到章末页、或 `app.quit` / 关书且本章有新词未回顾
- [ ] 内容：3–5 个「本章新遇到且未掌握」的词
- [ ] 每个词显示：单词 / 音标 / 释义 / **书中原文那一句**（高亮该词）
- [ ] 交互：`认识` / `模糊` / `忘了` 三档（映射到 SM-2 的 5 / 3 / 1）
- [ ] 90 秒内可完成，`Esc` 直接跳过本轮，跳过不惩罚、不记录欠账
- [ ] 同一章不重复弹（记住 `reviewed_chapters`）

### 触点 4 · 反向认可（闭环关键）

- [ ] 背过的词（`reps >= 1`）第一次在正文真实出现 → 该词短暂加深一次
- [ ] 页脚临时一行：`这个词你背过 —— 终于见到了`，3 秒后消失
- [ ] 每本书最多触发 20 次，防止满屏提示

## 8.7 查词（复用现有能力，最小改动）

- [ ] 双击单词 → 先查本地词表（O(1) 命中即返，0.1 ms）
- [ ] 未命中 → 走 `trans` 现有后端（本机 Hunyuan / 在线 API）得中文释义
- [ ] 释义浮层：词 / 音标 / 词性释义 / 「加入生词」按钮 / 「不要提示」
- [ ] 已有词形还原：仅做后缀剥离（`-s/-es/-ed/-ing/-ly/-er/-est`）+ 不规则表
      （约 200 条常见动词/名词），够用且零依赖；查不到宁可未命中，不瞎猜
- [ ] 查词结果缓存到 `vocab_cache.tsv`（word → definition），与翻译 cache 同目录

## 8.8 SM-2 调度（自己实现，不抄 WordCard）

- [ ] `lua/core/sm2.lua` 纯函数：`sm2.next(state, quality, now)` → 新 state
- [ ] `q < 3` 忘记：`reps=0, interval=1, lapses+1`
- [ ] 记住：首次 1 天、第二次 6 天、之后 `interval * ease`
- [ ] `ease += 0.1 - (5-q)*(0.08 + (5-q)*0.02)`，下限 1.3
- [ ] `reps >= 5 and interval >= 21` → `mastered`（不再进回顾队列）
- [ ] 三档映射：`认识=5` `模糊=3` `忘了=1`
- [ ] 单元测试注入 `now`，固定序列断言 `interval/ease/due`

## 8.9 对外 API（与 UI 共用同一实现）

```text
vocab.attach {deck}             # 挂词表
vocab.stats                     # {deck, total, known, covered, page_hits}
vocab.lookup {word}             # TSV 命中 + 注释义兜底
vocab.mark {word, ignore}       # 忽略/取消忽略
vocab.due {limit}               # 到期队列（供回顾与外部 Agent）
vocab.review {word, quality}    # 三档评分
vocab.export {path, format}     # csv/anki，字段 单词⇥音标⇥释义⇥例句
vocab.detach
```

- [ ] `automation/agent.lua` 对应方法
- [ ] `reader-agent vocab.attach <deck>` / `vocab.stats` / `vocab.due` 等 CLI 子命令
- [ ] 全部走 `reader.call`，不碰像素

## 8.10 里程碑

### P0 · 先把数字跑出来（不动界面，1 天）

- [ ] `tools/vocab_import.lua`：xlsx → TSV，含表头识别与归一化
- [ ] 下载考研 5500 + 雅思 8000 两份，导入成 TSV，人工抽检 30 词
- [ ] `lua/core/vocab.lua`：载入 TSV、查词、覆盖度统计（纯内存，无 UI）
- [ ] `vocab.attach` / `vocab.stats` / `vocab.lookup` 三个 Agent 函数
- [ ] **验收**：读 Steve Jobs 一章，`vocab.stats` 报出「本页 N 词、覆盖 M%」

> 只有这一步做完，判断「读小说到底在涨不涨考研词」，再决定是否继续。
> 若覆盖率 < 30%，换雅思 8000 或换书，**不要急着做界面**。

### P1 · 查词与生词（最小可用）

- [ ] 双击查词浮层（本地词表 + trans 兜底）
- [ ] 「加入生词」/「不要提示」
- [ ] `sm2.lua` + 单元测试
- [ ] `vocab_state.lua` 持久化 + `vocab.due` / `vocab.review`

### P2 · 三处触点

- [ ] 页脚覆盖统计
- [ ] 页内轻标记（默认关闭）
- [ ] 章节末回顾面板 + 退出时回顾
- [ ] 反向认可提示

### P3 · 收尾

- [ ] `vocab.export` CSV（Anki 可直接吃）
- [ ] 新概念 108 篇精讲 PDF 当书读（走现有书库，零改动）
- [ ] `tools/test.sh` 纳入：sm2 单测、导入器单测、假的 vocab_state 回归
- [ ] AGENTS.md §10 增补 vocab API
- [ ] 截图读图验收：页脚统计、标记、回顾面板、查词浮层四张

## 8.11 风险与取舍

| 风险 | 处理 |
|---|---|
| 词表无许可证 | 仅本机自用，不进 `dist/`，不公开转载；导入器读到 `assets/` 也不打包 |
| 覆盖率数字太低打击动力 | P0 先看数字再定词表；文案避免「你只认识 30%」式表达 |
| 词形还原不完美 | 只做保守后缀剥离 + 200 条不规则表；查不到就算未命中 |
| 回顾变负担 | 严格限两处触发、每轮 ≤5 词、`Esc` 可跳、跳过不记账 |
| xlsx 变体多 | 导入器失败时打印具体缺失（sheet/sharedStrings/表头），让人工能救 |
| `.xls` 无 soffice | 首期不支持，提示另存为 xlsx |
| 状态文件与阅读进度耦合 | 单独 `vocab_state.lua`，任何异常都不得影响 `state.lua` |

## 8.12 与已完成的双语功能的关系

- 双语（左英右中）负责**当下读懂**；辞典负责**长期记住**，互不干扰
- 共用同一份 `trans` 后端与 cache（释义兜底、例句翻译都走它）
- 双语状态与词表状态分离：关双语不动 `vocab_state`，反之亦然
- 不因为加辞典而改变单栏/双栏页数（硬要求：不改原文断行与分页）
