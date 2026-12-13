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

要点：

- [ ] xlsx 就是 zip：用已有 `libzip`（`CMakeLists.txt:16` 已 REQUIRED）解包
- [ ] `sharedStrings.xml` 是字符串池，`sheet1.xml` 里 `t="s"` 的 `<v>` 是池下标
- [ ] 也要处理 `t="inlineStr"` 与富文本 `<r><t>` 多段拼接
- [ ] 单元格按 `r="B7"` 的列字母定位，不能假设连续（空列会缺）
- [ ] 表头识别：首行含「单词/音标/释义/例句」或 `Word/Phonetic/Definition`
- [ ] 归一化：去零宽字符、全角转半角、音标统一包 `/.../`、
      释义拆出词性前缀 `n./v./adj.`、单词转小写（保留原文大写备用）
- [ ] 去重：同词多义合并为一条，释义用 `；` 连接
- [ ] 输出 TSV：`word \t phonetic \t definition \t pos`
- [ ] `.txt` 词表（每行一词或 `word\tdesc`）直接走同一归一化
- [ ] `.xls`（BIFF）：系统无 `soffice`，**首期不支持**，提示用户自行另存为 xlsx

不做：运行时解析 xlsx（导入一次即转 TSV，阅读时只读 TSV）。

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
