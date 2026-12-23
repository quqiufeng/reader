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
- [x] `.txt` 词表走同一归一化
- [x] `.xls`（BIFF8）**自写解析器** `lua/core/xls.lua`：CFB/OLE2 → `Workbook` 流 → BIFF8 记录（SST/CONTINUE 跨段、LABELSST/RSTRING/LABEL、RK、MULRK、NUMBER、FORMULA+STRING）；多工作表逐张抽再按词合并。不依赖 soffice / xlrd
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
| 转换成功 | **967 份（全部）** |
| 累计词条 | **2,125,851** |
| 输出体积 | 175 MB / 968 个 TSV |
| 失败 | 0 |

分科目：中小学 328、考研 190、其他 93、大学英语 69、高考 47、六级 46、四级 30、雅思 28、托福 21、扇贝IT 18(转15)、新概念 16、专四 15、专八 14、国际英语 12、新世纪英专 12、中考 9、研究生 9、考博 6、商务英语 4。

含补转的 3 份 `.xls`：计算机 1641、JAVA 2688、Python 1595（源 1641 行内 46 条重复已合并）= +5924 词。

抽检 400 份 / 71 万词条：**音标覆盖 94.4%、中文释义 100%**；被标为「怪词」的多是 `in one's absence`、`can't help but` 这类**词组条目**，属正常内容。

已知遗留（P1 再处理，不影响 P0）：
1. ~~3 份 `.xls`（BIFF8）未转~~ **已解决**：`lua/core/xls.lua` 自写 CFB+BIFF8 解析，三份全部转出（+5924 词）。
   坑记在这里：① LuaJIT `bit.*` 返回**有符号 int32**，`ENDCHAIN/FREESECT` 必须用 `-2/-1` 比较；
   ② `cfb.read(wb)` 是**点号**调用（冒号会把 cfb 自己当流参数）；③ SST 段会被下一条记录清空，必须离开 SST 时立即解析；
   ④ BIFF 列号 **0 基**，要 +1 才对得上 xlsx 的 1 基；⑤ 表头文字常缺失（这三份表就靠内容推断列）。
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

1. ~~3 份 `.xls` 未转~~ 已补完，见上。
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
> 载入 3.5 s 是阅读时不该付的代价 → 已改为**二进制 + mmap 零解析**（见下）。

### 词库二进制格式 `.rvd`（P0-3b，已落地）

```text
[header 64B][entries n×32B][buckets nb×4B][string pool]
```

- 写入侧 `tools/vocab_build.lua`：全库合并 → 按词排序 → 字段落进字符串池 → 开放寻址填桶（2 倍扩容，装载 ~0.31）→ 原子 `rename` 落盘，写完自检 4 个常用词。
- 读取侧 `lua/core/vocab_bin.lua`：`mmap(MAP_PRIVATE/只读)` 后**不建任何 Lua 表**；查词 = 哈希取桶 + `memcmp` 比池内字节，全程零分配。
- 两侧共用 `lua/core/vocab_norm.lua`（归一 / 折叠 / 分词 / 哈希），保证覆盖率与 TSV 版逐位一致。
- `V.load()` 已有 `.rvd` 就用二进制，没有回落到 TSV；`V.load(nil,{tsv=true})` 强制 TSV（对比 / 校验用）。

实测（同一份 80,047 词）：

| | TSV 全库 | `.rvd` mmap |
|---|---:|---:|
| 打开/载入 | 3.68 s | **0.028 ms** |
| 占盘 | 175 MB（964 份） | **7.6 MB**（池 4.2 MB） |
| 查词 | 1.0 表查找 | 128 万次/秒 |
| 覆盖率 | 93.0% / 85.2% / 286 | **93.0% / 85.2% / 286（一致）** |

#### 与 lite 记忆底座的对照（`~/.local/share/lite/lua/core/{memory,memdb,memory_io}.lua`）

lite 自己的记忆是一套成熟方案：`mem.bin`（mmap 二进制 + `mem.lock` flock 独占写）+ `memdb`
（append-only JSONL）。词库是**只读**，所以整套锁机制都不需要，但有四条直接沿用：

| 借鉴点 | lite 的做法 | 词库的落地 |
|---|---|---|
| 二进制是派生产物 | `memory_io` 导出 JSONL，理由写明「二进制带指针/偏移，跨版本不保证能读」 | **TSV 是权威，`.rvd` 是缓存**：`V.load` 遇到 magic/版本/entry_size 不符就静默回落 TSV 解析，builder 可从 TSV 随时重建 |
| 自检函数 | `cache_check(db_dir)` 只读校验 | `deck:verify()`：magic / 偏移覆盖 / 桶指向 / 字段越界 / **字母序**，builder 落盘后自动跑一遍，坏了直接退出码 1 |
| 前缀/模糊搜索 | `cache_search_prefix` / `_fuzzy` / `_range`（C 里维护索引） | entries 构建时已按字母序，**二分即可**（80k 词 ≈17 次比较，0.03 ms），无需额外索引；fuzzy 用带状编辑距离，主动查错拼时才跑（37–77 ms） |
| 坏数据只丢一行 | memdb「一行坏了只丢那一行，scan 跳过即可」 | builder 字段超长跳过并计数，不再 `error()` 整批失败 |

**故意没抄的**：

- **不做写锁/多写者**：词库只读，写只发生在离线构建；重建用 `rename` 原子替换，
  正跑着的进程持有旧 inode 的 mmap 照常读，不需要 `mem.lock`（也就不会踩 lite 那个
  `O_CLOEXEC` 忘加 → 残留子进程霸占 flock → 静默降级 readonly 的坑）。
- **不用 TTL / 命名空间**：不需要过期，科目信息已在词条 `votes` 与源目录里。
- **用户态数据（生词本 / 查词历史 / 掌握度）将来仍走 memdb 那套 append-only JSONL**：
  那些是热数据、可人工改、要跨机同步，跟只读词库是两类东西，不该混进 `.rvd`。

顺带修掉两个折叠 bug（TSV 版同样存在）：
`stem:sub(-2)` 是**最后两个字符**不是倒数第二个 → 双写还原 `stopped→stop` 从未生效，改 `sub(-2,-2)`；
`used/using` 剥完只剩 `us` 会撞上代词 us → 裸词干要求 ≥3 字母，`using→use`。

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

- [x] 单击查词浮层（本地词表；`rd_word_at` 取文字层精确命中，方案 A）
      —— 卡片只显示 单词 / 音标 / 中文释义 / 按钮，**不显示属于哪份词表**
- [x] 「＋ 加入待记忆」按钮（`A` / `Enter` 同效）；再点移出，按钮状态自解释
- [x] `vocab_memo.lua` 持久化：append-only TSV（`A`/`D` 两行式），带书名 + 页号
- [x] **生词本改 binary + mmap**（和 `vocab.rvd` 同一套路）：`core/memo_bin.lua` 写
      `memo.bin`（`MAGIC "RDRMEMO\0"`、header 96 B + 16 B entry + 哈希桶 + intern 池），
      `vocab_memo` 保留 journal 为真相；journal size/mtime 变或快照坏 → 自动回放重建。
      实测 2000 词：快照 64 KB，重开 0.02 ms（回放 TSV 5.6 ms），`has()` 2.5 µs；测试 +10 条断言
- [x] **待记列表（复习队列的输入层）**：`vocab.memo.list{full=true}` 带释义、
      `order="asc"` 先来先背、`vocab.memo.stats` 概况、
      `vocab.memo.export{format=md|tsv|json}` 导出清单
- [x] SM-2 变体调度 + 单元测试（`review_index.lua` 日桶索引 + `vocab_review.lua`，
      `R` 行 append-only 存 reps/lapses/interval/ease/due）
- [x] `vocab.due` / `vocab.review` / `vocab.review.stats` / `vocab.review.log`
      （消费待记列表的调度层；`again/hard/good/easy` 四值，面板对外只给三档）
- [x] 复习面板（`R` 键）：词 / 音标 / 释义 / 出处页，**三档反馈**（没记住 / 还模糊 /
      已经记住，键 `1 2 3` 或点按钮），`G` 跳回原书页；
      会话语义「直到全部通过」（again 回队尾，20 轮护栏）
- [x] 三档反馈对齐记忆曲线：新词 again 10 分钟 / hard **当天 4 小时** / good 明天，
      老词 hard 间隔 ×1.2；学习期（iv<1）的 good 只上 1 天台阶；
      面板 flash 用 `interval` 说「4 小时后」而不是取整后的「10 分钟后」
- [x] `vocab.session` / `vocab.recall` / `app.review` / `app.review_grade` 经 socket
- [x] 正文英文标注（红下划线）：`underline` = `off`/`core`(高质量词)/`hit`(词库命中)/`new`(生词)，
      默认 `core`：`votes ≥ ceil(0.8×max_votes=422)` = 338（全库约 800 词 / top 1%），
      「80% 的词典都收录」按相对最强收录度落地（本库没有词能到 774 票）；
      设置面板第 8 行 + `U` 键循环 + `settings.set`；`rd.page_words` 取整页词矩形，
      `has_word` 判定（含词形折叠），只标 4–32 长的纯英文词；`app.capture` 走绘制层、
      `app.snapshot` 用 `paint_rgba` 画进像素，两路一致；双栏两侧都标，TXT 不标
- [x] 待记忆的词（没记住的）在任何标注模式下都标，画成红色短长方形
      （词首 35% / 最短 8px / 厚 3px）；memo 条数变化即失效缓存重算，
      `paint_rgba` 与绘制层同参（`MEMO_BAR/MEMO_MIN_W/MEMO_THICK`）
- [ ] trans 兜底：本地词库没收录的长尾词走翻译

#### P1 踩坑记录

- **新词 hard 与 good 同一天**：原来 hard 一律 `interval×1.2`，新词 interval=0 时
  被兜成 1 天，和 good 完全一样 → 三档里有档对队列毫无影响。改为 `iv<1` 走
  `HARD_SOON=4h` 当场复习；随后 `iv<1` 的 good 也必须只上 1 天（否则 4 小时内 1→6 天）。
- **flash 把 4 小时说成「10 分钟后」**：`due_in_days` 是取整的天数（0.166→0），
  文案要先用 `interval`（天，可为小数）判小时档。
- **回归污染真实生词本**：`vocab_memo` / `vocab_review` 走 `$HOME`，而 `tools/test.sh`
  只隔离了 `XDG_DATA_HOME` → `auto_agent.lua` 把测试词写进用户 `memo.tsv`，
  还会让 `memo.list full` 的「认死 words[1]」偶发失败。现在 `test.sh` 显式导出
  `READER_MEMO_FILE` / `READER_REVIEW_FILE` 到临时目录，测试改为按词名查找。

- 卡片压在词下方遮正文 → 改贴词侧边（右优先、左兜底），纵向与词居中。
- 词库 `def` 本身带词性（`n. 算法`），再加 `pos` 前缀会成 `n  n. 算法` → 判断前缀。
- 元信息挤一行会被折行从数字中间截断（`25 / 份词表`）→ 每项独立成行。
  后来干脆整块删掉：用户只要中文意思。
- 卡片半透明（alpha 248）正文透上来 → 用不透明 `theme.card` + 255。
- 二次点同词看着"没反应"：关掉又立刻重开 → 点卡片外只关卡片并 `return`。
- 切主题后卡片不重建：`settingsctl` 的 ctx 表**没有** `wordbox` 字段，
  `ctx.wordbox` 恒为 nil → 补 `get_wordbox`，并按 `style_changed` 分岔
  （主题→`refresh()` 重做纹理，字号/行距→`close()` 因为词位已移动）。
- 待记忆记下空书名和 page=1：`ctx.v` 是视图状态表，没有 `book`/`page`，
  要用 `get_reader()` 拿 reader 实例 `R`。
- `core.vocab_memo` 与裸名 `vocab_memo` 会各持一份状态（测试 `set_path` 影响不到
  另一边）→ `memo_mod()` 先查 `package.loaded` 复用已加载实例。
- **socket 的 args 是白名单**：`lua/core/automation.lua` 逐字段 `jget`，没列进去的
  字段静默消失（`"full":true` 就这么没了，接口看着"不生效"）→ 补 `jgetbool`，
  新增参数必须同时加到白名单，并在 `tools/auto_agent.lua` 留一条 socket 侧断言。
- **`SDLK_*` 常量缺失 = 按键静默无效**：数字键 `1-4` 和 `R`/`G` 在
  `lua/ffi/sdl2.lua` 里没有定义，比到的都是 `nil`，四个评分键和开面板的 `R`
  按下去毫无反应（面板看着"能开"其实是上一次没关）→ 补齐 `SDLK_0..9`、`R/G/H/...`，
  并加循环生成数字键；新增快捷键先确认常量存在。
- **回归测试自污染**：`app.review` 断言先塞一个词再查会话，但上一轮已把该词评成
  good（明天才到期），第二次跑会话就是空的 → 每次运行用带时间戳的新词。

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
| `.xls` 无 soffice | 已自写 BIFF8 解析（`lua/core/xls.lua`），不再依赖外部转换器；遇加密（FILEPASS）明确报错 |
| 状态文件与阅读进度耦合 | 单独 `vocab_state.lua`，任何异常都不得影响 `state.lua` |

## 8.12 与已完成的双语功能的关系

- 双语（左英右中）负责**当下读懂**；辞典负责**长期记住**，互不干扰
- 共用同一份 `trans` 后端与 cache（释义兜底、例句翻译都走它）
- 双语状态与词表状态分离：关双语不动 `vocab_state`，反之亦然
- 不因为加辞典而改变单栏/双栏页数（硬要求：不改原文断行与分页）

## 8.13 词库 namespace 与搜索（对照 lite 的 ns/搜索语义）

**namespace = 科目**，不额外建元数据：词表目录第一级（`5.考研/` → `考研`），
`clean_ns` 去掉 `N.` 前缀；每词存一个 u64 位掩码，一个词可同时属于多个科目，
查归属 O(1)。最多 64 个科目（现在 19 个）。

- `ns_list()` → `[{name, words, rows}]`，按**名字字节序**排，bit 由此固定，
  两次构建出的 `.rvd` 逐字节可比。
- `ns_mask(spec)`：`"考研"` / `{"考研","雅思"}` → 位掩码；未知名字返回 0（不回落全库）。
- `ns_names(mask)` → 名字数组，按 bit 序。
- `lookup(w, {ns=...})`、`coverage(text, {ns=...})`、`search(q, {ns=...})` 三处同口径。

**搜索**（`vocab_norm.search` 是唯一实现，两后端共用）：

| mode | 说明 |
|---|---|
| `prefix`（默认） | 整词命中标 `exact` 并排最前，其余按前缀 |
| `exact` | 整词相等 |
| `substring` | 包含 |
| `regex` | Lua 模式，非法正则返回 `{}, 0, err` |
| `fuzzy` | 带状 DP 编辑距离，阈值按长度 1/2/3 |
| `scope` | `word`（默认）/ `def` / `any`；中文查询自动切 `def` |

排序：`exact > prefix > substring|regex|def > fuzzy`；同级 **votes 降、词字母升**。
返回 `hits, total`（两个值，不是字段），`max_results` 默认 20、上限 500。

### 这轮修掉的两个真 bug

1. **bin 的 prefix 快路径没排序**：二分定位到前缀区间后按文件序直接返回，
   而 TSV 后端按 votes 降序 → 同一查询两后端结果顺序不同（`aband` 对得上，
   `a`/`pre` 就对不上）。改为先全收再调共享的 `norm.sort_hits`。
2. **prefix 模式整词命中的标签不一致**：bin 标 `exact`、TSV 标 `prefix`，
   导致 `pre` 在 bin 排第 1、在 TSV 排第 6（被 limit 截掉）。统一为：
   prefix 模式下 `w == needle` 即 `exact`。

### 回归

`tools/auto_vocab.lua`（新增，接进 `tools/test.sh` 的 `== vocab ==` 段）：
临时造 3 个科目的小样本 → 真实 `vocab_build` 生成 `.rvd` →
**62 项断言**：ns 名去前缀与字节序、同科目重复只计一次、ns 过滤/并集/未知 ns、
五种搜索模式 + 中文释义 + total + max_results、两后端逐条一致（含顺序）、
覆盖率同口径、`verify()` 自检、magic 不符拒载。

`./tools/test.sh`：unit 30 / vocab 62 / core 7 / agent 18 / smoke 7，全 0 fail。

## 8.14 词库 v3：`.rvd` 兼作权威源（175 MB TSV → 10.5 MB 单文件）

**问题**：967 份 TSV 共 175 MB，但唯一词只有 80,563；`tar.xz` 能压到 10.4 MB
（重复率 96.1%），说明磁盘上的 175 MB 基本是同一批词重复 26 遍。运行期只读
`.rvd`（8.3 MB），TSV 纯属"中间产物 + 人工可读备份"，却占着 20 倍空间。

**做法**：把"每份词表收录了哪些词"也编进 `.rvd`（v3 deck 段），让 `.rvd`
同时是权威源和运行索引：

```text
[header 144B][entries n×40B][buckets nb×4B][ns nns×16B]
[decks nd×24B][deck word ids delta-varint][string pool]
```

- `rv_deck_t{name_off,name_len,nsbit,words,rows,off,size}`：一份源词表一行；
  名字进同一个字符串池，`nsbit` 记住所属科目（反导出/分组用）。
- id 列表用 **delta-varint**（字母序 id 的递增差，LEB128）：212 万条收录
  压到 2.1 MB，平均每条约 1 字节。打开时不解析，首次访问某份词表才解码那一段。
- 全量：80,563 词 / 967 份 / 2,125,803 条收录 → **10.5 MB**（池 4.3 + deck 2.1）。

**两处重构**（为了不再有第二套合并逻辑）：

1. `vocab.lua`：抽出 `M.merger()`（`deck_for/add/finish`），TSV 载入与
   `vocab_build --from` 原始词表共用同一份语义（投票取释义、科目掩码、
   deck 归属）。`M.load(paths,{tsv=true,decks=true})` 也走它。
2. `vocab_build.lua`：新增 `--from <原始词表根>`（xlsx/xls/txt 直编，跳过
   175 MB 中间 TSV）、`--export-tsv <目录>`（从 deck 段反导出 TSV，按科目
   分目录）、`--no-decks`（只要索引不要归属）。坏行只丢该行，并用 remap
   修正 deck id，不会留下指向空洞的 id。

**验证**：

- 同一科目两条路径逐位一致：高考 47 份 → raw 与 TSV 都是 14,261 词 /
  154,277 条收录 / 池 956.7~956.8 KB。
- 全量覆盖率不退化：Algorithms 30–40 页 3,780 词次 **93.41%**、
  词形 963/1123 = **85.8%**、变形还原 284（v2 为 93.0% / 85.2% / 286）。
- `--export-tsv` 抽查专四：15 份 / 72,843 行，词/音标/释义/词性齐全。
- `./tools/test.sh`：unit 30 / **vocab 85**（新增 7 项 deck 断言）/ core 7 /
  agent 18 / smoke 7，**0 fail**。

**遗留**：`vocab/all` 的 175 MB TSV 仍在原处（未删：不可逆操作留给人决定）。
`.rvd` 已能完全重建它们，需要腾空间时：

```bash
tar -cJf ~/vocab-tsv-backup.tar.xz -C ~/.local/share/native-reader/vocab all  # 10.4 MB 备份
rm -rf ~/.local/share/native-reader/vocab/all                                  # 省 175 MB
# 需要时还原： luajit tools/vocab_build.lua --export-tsv /tmp/vocab-tsv
```

## 8.15 词库 v4：科目掩码去重（entry 40 B → 32 B）

**问题**：v2 起每个词条带 8 字节 `u64 ns_mask`（19 个科目的位掩码）。
8 万词 × 8 B = **629 KB**，但实测只有 **6,209 种不同组合**——因为高度长尾：

```text
1 科 47,668 词（59.2%）  2 科 9,501   3 科 4,648   4 科 2,946
5 科 2,043  10 科 858   15 科 1,380   18 科 637   19 科全占 29
```

即 59% 的词在 8 字节里只表达 1 个比特。

**做法**：唯一组合表 + u16 下标。

```text
[header 144B][entries n×32B][buckets nb×4B][ns nns×16B]
[科目组合表 ncombo×8B][decks nd×24B][deck ids][pool]
```

- `rv_entry_t` 重排为 **32 B**（4×u32 偏移 + def_len + 6×u16），
  末尾 `uint16_t nsidx` 取代 `uint64_t ns_mask`；32 B 正好 8 个词一条 cache line。
- header 的 `_reserved[32]` 腾出 `off_nscombo` / `ncombo`，`HEADER_SIZE` 不变。
- 对外语义**零变化**：`lookup()` 返回的 `entry.ns_mask` 仍是 u64 位掩码
  （`emask(self, e)` 内部查表）；`ns_names()` / `ns_list()` / ns 过滤全不动。
- `verify()` 新增：组合表必须紧接 ns 段、首项必须是空掩码、
  每个 entry 的 `nsidx < ncombo` 且掩码至少一位落在已知 ns 上。

**收益**：掩码 629 KB → 205 KB（组合表 49 KB + 下标 158 KB）+ entry 结构
本身省 129 KB → 文件 **10.5 MB → 9.9 MB**（-6%，`-from` 全量重建 120.75 s）。

**同步测了一个反向方案（未采纳，记录证据）**：把 deck 段从「正排（每份词表
存自己的 id 列表）」改成「倒排（每词存所属词表集合）+ 集合去重」：

| 方案 | 体积 | decks_of(w) |
|---|---|---|
| 正排（现） | 2,172 KB | 要扫 967 段 |
| 倒排 + 去重 | **2,213 KB**（更大） | O(1) |

原因：33574 个唯一集合占词的 41.7%，但集合平均含 **61.2 个** deck、id 合计
2,056,106，去重省下的边被 "词 → 集合" 的 157 KB 索引吃光。**边数（212.6 万）
才是信息主体**，除非做「词表 ⊂ 词表」的差集编码（要 O(967²) 相似度 + DAG
解码），否则 deck 段压不动 → 保持正排。

**兼容**：v3 文件留在 `vocab.rvd.v3`（11.0 MB），v2 留 `vocab.rvd.v2`；
version 不符会静默回落 TSV，不会读坏。

**验证**：`./tools/test.sh` → unit 30 / **vocab 85** / core 7 / agent 18 /
smoke 7，**0 fail**；`algorithm` → 6 科目 35 份词表、`process` → 17 科目 400 份，
与 v3 逐项一致；`coverage` 与 `search({ns=...})` 正常。

## 8.16 P0-5 真实书覆盖率验收（《乔布斯传》英文版）

**取书**：本机没有，NAS 上有。WebDAV `192.168.1.53:5005` 已挂在
`/run/user/1000/gvfs/dav:host=192.168.1.53,port=5005,ssl=false/`，路径
`sata11-18072858035/book/Steve Jobs(乔布斯传英文版正版).mobi`（4.4 MB）。

**取文本**：没有 `mobitool`，直接复用仓库自己的 `src/shim/mobi_epub.c`
编了个 6 行 CLI（`cc … mobi_epub.c libmobi.a -lzip -lz`）→ MOBI 转 EPUB
→ `sed 's/<[^>]*>/ /g'` 去标签 → 1.4 MB 纯文本。**不引入新依赖**。

**结果**（`vocab.rvd` v4，19 科目 967 份词表，217,641 词次）：

| 指标 | 值 |
|---|---|
| 词次覆盖 | **94.49%**（205,657 / 217,641） |
| 词形覆盖 | 79.7%（12,410 / 15,569） |
| 变形还原命中 | 3,045 |

**未收录的 11,984 词次拆开看**：

| 类别 | 词次 | 占未收录 |
|---|---|---|
| 专名（原文首字母大写：Sculley、Wozniak、Hertzfeld、Amelio、Markkula…） | 9,857 | **82.3%** |
| 所有格 `xxx's`（去 `'s` 后词库有基词） | 1,098 | 9.2% |
| **真正缺词** | **1,029** | 8.6% |

→ 撇开专名与所有格，**有效覆盖 99.53%**。

**结论**：词表对叙事体英文的覆盖比技术书还干净（Algorithms 93.41%）。
词形覆盖率低（79.7% vs 技术书 85.8%）不是缺陷，是传记里人名密集。
真缺的 1,029 词次才是词表该补的（考纲词表天然不含人名/公司名）。

**两个真问题**（P0-6 候选）：

1. **所有格 `'s` 没做折形**：`apple's` / `jobs's` / `object's` 全算未收录，
   1,098 词次、228 词形。`lemma_candidates` 应加一条「剥 `'s` 再试」。
2. **HTML 实体**：EPUB 原文有 13,907 处数字实体（`&#8212;` 等），去标签后
   变成数字 token 或粘连词。`coverage()` 若面向任意文本，需要先做实体归一
   （阅读器走 MuPDF 不受影响，只在外部喂原始 XHTML 时踩）。

**踩坑记录**：自写正则 `[A-Za-z][A-Za-z']*` 做分词时把弯撇号 `’` 当分隔符，
`didn't` 被切成 `didn` + `ve`，覆盖率算成 89.57%（假低 5 个点）。
必须用 `vocab_norm.tokens()`（`[%a][%a%-'’]*`）分词，别自己写。

### 8.16.1 修复（两个真问题 + 一个顺带挖出的字节级坑）

**1. 所有格 `'s` 不做词形折叠** → `lua/core/vocab_norm.lua` `lemma_candidates`
加一条：`word's → word`，并**限深一层递归**（`jobs's → jobs → job`，
因为 `jobs` 不收录、`job` 收录）。`s'` 不用单独处理 —— `norm_word` 已经
把词尾标点剥掉了，落到复数列。顺带在候选过滤里排掉尾撇号（`jobs's` 会同时
折出 `jobs'`，纯噪声）。

**2. HTML 命名实体变伪词** → 新增 `decode_entities()`，接在 `tokens()` 里
（所有走 tokens 的统计一次修完）：
- 认识的命名实体转真字符（`&amp; &lt; &gt; &nbsp; &mdash; &rsquo; …` 共 34 个）
- **不认识的直接变空格**（宁可丢一个符号，也不要 `nbsp` 这种伪词进分母）
- 数字实体 `&#8212;` / `&#x2014;` 转 UTF-8
- 无 `&` 时 `find` 快路径直接返回，普通文本零开销

**3. 顺带挖出的字节级坑（比前两个更阴）**：原分词字符类是
`[%a][%a%-'’]*`，Lua 模式**按字节**匹配，`’` 的三个字节 `E2 80 99` 会
**各自成为类成员**。于是一个真破折号 `—`（`E2 80 94`）前两字节被当成词内
字符吞进 token：`one—two` → `one\226\128` + `two`，垃圾字节直接进词形统计。
修法：`tokens()` 里先把 `’` `‘` 归一成 ASCII `'`，字符类收缩成
`[%a][%a%-']*`（纯 ASCII，多字节标点一律是分隔符）。
**这也是我之前分析里那句「数字实体变成数字 token」的更正** —— 数字实体本来
首位是数字、压根不成 token，真正捣乱的是命名实体和上面这个字节混入。

**效果**（同一份输入，改前 vs 改后）：

| 书 | 词次覆盖 | 词形覆盖 | 变形还原 | 所有格未收录 |
|---|---|---|---|---|
| 乔布斯传（英文） | 94.96% → **95.30%** | 84.4% → 84.0%* | 3,055 → 3,276 | 1,098 → **2** 词次 |
| Django 6（EPUB 原文） | 92.01% → **93.69%** | 77.1% | 1,077 | — |

\* 词形覆盖率微降是因为分母里多了 366 个原来被字节 bug 切碎的碎片词形，
分子却实打实多了 248 个命中（3,055→3,276 变形还原）。

**乔布斯传未收录 10,231 词次的新拆解**：专名 8,818（86.2%）、所有格 2、
**真缺词 1,411** → 有效覆盖 **99.35%**。高频未收录 Top20 现在全是人名/公司名
（sculley / wozniak / pixar / hertzfeld / disney / ive / amelio …），词库侧
已经没什么可挑的了。

**回归**：`tools/auto_vocab.lua` 加 10 条断言（所有格 4 + 分词 4 + coverage 2）
→ **95 项**；`./tools/test.sh` → unit 30 / **vocab 95** / core 7 / agent 18 /
smoke 7，**0 fail**。

---

## 8.17 P0-4 完成：词库进入 Agent API（`vocab.*`）

**目标**：外部 Agent 能像 `reader.text` 一样直接查词/搜词/算覆盖率，不碰 UI，
也不把整本词库塞进上下文。

**分层**（照 `pair.*` 的既有做法，monkey-patch `remote.call`）：

```
外部 Agent  →  reader-agent vocab-lookup algorithm
           →  automation/agent.lua      :vocabLookup/vocabSearch/vocabCoverage/vocabStats/vocabAttach/vocabNs
           →  lua/core/automation.lua   :jget 解析 + args 白名单
           →  lua/ui/app.lua            :fn:sub(1,6)=="vocab." → 惰性 require vocab_api
           →  lua/core/vocab_api.lua    :纯函数语义层（stats/attach/lookup/search/coverage/ns_list/state/dispatch）
           →  lua/core/vocab.lua        :mmap .rvd
```

**返回值都是裁剪过的**：`lookup` 只给 `{word, direct, phon, pos, def, votes, forms, ns}`，
`coverage` 只给 `unknown_top30` 而非全量未收录表，避免 Agent 上下文被词库撑爆。
`vocab.coverage` 不传 `text` 时由 App 侧补当前页正文（双栏含右页）。

**踩到的三个坑**：

1. `jget` 正则 `((\\.|[^"\\])*)` —— **Lua 模式不支持对捕获组重复**，`*` 落在
   `)` 后面变成字面量，于是所有带字符串参数的调用全部取不到值，`reader.open`
   静默失败 11 项。改成逐字符扫描器，顺带支持 `\uXXXX` → UTF-8（BMP）。
   > 教训：改 JSON 解析这种公共路径，必须跑 agent 段；单测词库看不出来。
2. `d.stats()` 少了冒号 → `attempt to index local 'self' (a nil value)`。
3. **模块搜索路径**：`lua/core/` 内部彼此用裸名 require（`vocab_norm`/`vocab_bin`），
   tools 侧本来就把 `lua/core` 放进 `package.path`，但 **App 进程只有 `lua/?.lua`**，
   于是 `core.vocab_api` 在 App 里加载失败、`vocab.*` 整段被 SKIP（测试没报 FAIL，
   是静默跳过 —— 这种“绿着跳过”最危险）。修法：模块自己在加载时从现有 path 模板
   派生 `core/?.lua` 变体补进 `package.path`，不依赖启动方式或 cwd。

**验证**（不只看单测，走真实 App socket）：

| 层 | 数量 | 结果 |
|---|---|---|
| `tools/auto_vocab.lua`（纯函数层，5 词 fixture + 真库） | 95 → **121** | 0 fail |
| `tools/auto_agent.lua`（Xvfb + socket + 真库 80,563 词） | 18 → **26** | 0 fail |
| `./tools/test.sh` 全量 | unit 30 / vocab 121 / core 7 / agent 26 / smoke 7 | **0 fail** |

**真库实测**（App 内走 socket 调 `vocab.*`）：

- `stats`：80,563 词 / 967 份词表 / 19 科目 / 10,405,298 B / mmap 0.03 ms
- `lookup`：`Ability' ` → `ability`（归一化）、`stopped→stop`、`algorithms→algorithm`、
  `jobs's→jobs`（`direct=false` 标识折叠命中）、`ns="考研"` 收窄生效、`zzzqx` 未收录
- `search`：prefix `algor`（9 条，limit 5 生效）、中文释义 `放弃`、fuzzy `quixotc→quixotic`
- `coverage`：乔布斯传当前页 **95.30%**，未收录 Top 全是专名

**CLI**：`reader-agent vocab-stats | vocab-lookup <word> [ns] | vocab-search <q> [mode] [scope] [limit]
| vocab-coverage [page] | vocab-ns | vocab-attach [path]`。

**文档**：`AGENTS.md` §10.3 与 `native_reader.md` 函数表已加 6 行 `vocab.*`。

**遗留**：词库目前不跟书架联动（`vocab.coverage` 需要外部传 text 或用当前页）；
生词本（把未收录词 + 例句落地成可复习队列）留给 P1。
- 踩坑：日桶曾用 `floor(now/86400)`（UTC 日）→ 东八区本地 08:00 翻桶，同一自然日
  两个桶、`forecast.overdue` 上午虚高（整桶计入）。改本地日历日 + 逐条 `due <= now`，
  快照 VERSION 1→2 作废旧快照；时区偏移用 `now - os.time(os.date("!*t", now))`
  （两头都用 `*t` 恒得 0）。

## 默认双栏（2026-12-20）

- 需求：打开书默认就是双栏。
- 改：`lua/ui/app.lua` `v.dual` 默认 `false` → `true`；`lua/ui/window.lua` `toggle_max`
  不再无脑 `v.dual = v.max`，改成和 `apply_resize` 对齐的 `auto_dual`（最大化记原状态再开双栏，还原时恢复）。
- 真实效果：`spread_mode()` 里 TXT 恒单栏（`not R.is_txt`），PDF/EPUB 打开即两页。
- 回归：`tools/auto_agent.lua` 的 `dual.default/dual.toggle/dual.restore` 按 `state.format ~= "txt"`
  自适应；`./tools/test.sh` unit 65 / vocab 245 / core 7 / agent 49 / smoke 7 全 0 fail。
- 验收：Xvfb 起 `Algorithms-JeffE.pdf` → `state{format=doc, dual=true, spread=true}`，
  `app.snapshot` 读图确认为左右两页并排（第 8 页 左 iv / 右 v）。

## 卡片出图移植（2026-12-22）

- 需求：把 lite 的 `md2png`（Markdown→HTML→PNG，md4c + litehtml + cairo）迁进 reader。
- 改：`src/card/*.cpp`（原样搬 lite `src/html`）、CMake 目标 `reader_card` +
  POST_BUILD 拷 `liblitehtml.so.0`/`libgumbo.so.0` 进 `build/`（RPATH `$ORIGIN`，随包自解析）；
  `lua/core/card.lua`（md4c FFI + 主题 CSS，字体目录 setenv `READER_CARD_FONT_DIR`）；
  `lua/core/automation.lua` 白名单加 `out/html/base_dir/width/height/scale`
  （漏字段会静默 nil）；`app.card` / `Agent:card` / `reader-agent card <md> [out]`。
- 验收：`/tmp/card_test.md` 出图读图确认中文（仓耳今楷02）、表格、行内代码、
  引用块、主题换色（light/moon/dark 三份 hash 不同）；`render_pdf` 出 1 页 PDF；
  在 `/tmp` cwd 下也能出图（字体不依赖 cwd）；`dist` 包内单独跑 `core.card` 成功。
- 回归：`./tools/test.sh` 全绿（unit 65 / vocab 245 / core 7 / agent 49 / smoke 7）；
  `./tools/package.sh` 重打 x64 dist（lib 里含 card/litehtml/gumbo）。
- 遗留：arm64 包未重打/未部署到 129；`/tmp/opencode` 的修复未 commit。
