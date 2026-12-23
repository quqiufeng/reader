-- lua/core/card.lua — Markdown / HTML → 长图 PNG / 矢量 PDF（md4c + litehtml + cairo）
--
-- 搬自 lite（helper/md2png.lua + src/html/），四层依赖：
--   ① 解析 libmd4c.so.0（FFI 回调拼 HTML，GFM：表格/删除线/任务列表）
--   ② 布局 build/libreader_card.so（C ABI 与 lite 的 lite_html_* 同名）
--   ③ 字体 assets/fonts（TsangerJinKai02，READER_CARD_FONT_DIR 可覆盖）
--   ④ 色系真源 lua/ui/themes.lua（THEMES 8 槽 → CSS :root 令牌）
--
--   local card = require("core.card")
--   card.markdown({ path="a.md", out="/tmp/a.png", width=820, scale=2, theme="light" })
--   card.html("<p>hi</p>", { out="/tmp/h.png", theme="moon" })

local ffi = require("ffi")
local M = {}

local function cdef()
  if not pcall(ffi.typeof, "MD_PARSER") then
    ffi.cdef[[
      typedef struct MD_PARSER {
        unsigned abi_version; int flags;
        int (*enter_block)(int, void*, void*);
        int (*leave_block)(int, void*, void*);
        int (*enter_span)(int, void*, void*);
        int (*leave_span)(int, void*, void*);
        int (*text)(int, const char*, unsigned, void*);
        void (*debug_log)(const char*, void*);
        void (*syntax)(void*);
      } MD_PARSER;
      int md_parse(const char*, unsigned, const MD_PARSER*, void*);
    ]]
  end
  if pcall(ffi.typeof, "reader_card_declared_t") then return end
  ffi.cdef[[
    int lite_html_render(const char*, const char*, int, int, double);
    int lite_html_render_pdf(const char* const*, int, const char*, int, int, double,
                             int*, int*);
    const char* lite_html_error(void);
    void lite_html_set_base_dir(const char*);
    typedef int reader_card_declared_t;
  ]]
end

local function cdef_attr()
  if pcall(ffi.typeof, "MD_ATTR_PIECES") then return end
  ffi.cdef[[
    typedef struct MD_OFFSET_PIECE { unsigned first; unsigned last; } MD_OFFSET_PIECE;
    typedef struct MD_ATTR_PIECES {
      const char* text;
      unsigned size;
      unsigned substr_count;
      const int* substr_types;
      const MD_OFFSET_PIECE* substr_offsets;
    } MD_ATTR_PIECES;
  ]]
end

local BLOCK = { DOC=0, QUOTE=1, UL=2, OL=3, LI=4, HR=5, H=6, CODE=7, HTML=8, P=9,
                TABLE=10, THEAD=11, TBODY=12, TR=13, TH=14, TD=15 }
local SPAN = { EM=0, STRONG=1, A=2, IMG=3, CODE=4, DEL=5, LATEXMATH=6, LATEXMATH_DISPLAY=7,
               WIKILINK=8, U=9 }

local function esc(s)
  s = s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;")
  return s
end

local ENTITIES = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'", nbsp = " " }

local function decode_entity(piece)
  local body = piece:match("^&(.-);$") or piece:match("^&?(.-);?$") or piece
  local named = ENTITIES[body]
  if named then return named end
  local dec = body:match("^#(%d+)$")
  if dec then return utf8.char(tonumber(dec)) end
  local hex = body:match("^#[xX](%x+)$")
  if hex then return utf8.char(tonumber(hex, 16)) end
  return body
end

local function attr_string(p)
  if p == nil then return "" end
  local a = ffi.cast("MD_ATTR_PIECES*", p)
  if a.text == nil or a.size == 0 then return "" end
  if a.substr_count == 0 or a.substr_types == nil or a.substr_offsets == nil then
    return ffi.string(a.text, a.size)
  end
  local acc = {}
  for i = 0, a.substr_count - 1 do
    local t = a.substr_types[i]
    local beg, fin = a.substr_offsets[i].first, a.substr_offsets[i].last
    if fin > beg then
      local s = ffi.string(a.text + beg, fin - beg)
      if t == 1 then s = nil
      elseif t == 5 then acc[#acc + 1] = decode_entity(s)
      else acc[#acc + 1] = s end
    end
  end
  return table.concat(acc)
end

local function load_md4c()
  local root = os.getenv("READER_ROOT") or "."
  for _, so in ipairs({ root .. "/build/libmd4c.so.0", "libmd4c.so.0", "libmd4c.so", "md4c" }) do
    local ok, l = pcall(ffi.load, so)
    if ok then return l end
  end
  error("缺 libmd4c（apt install libmd4c0；或把 libmd4c.so.0 放进 build/）")
end

function M.md_to_html(src)
  cdef(); cdef_attr()
  local md = load_md4c()
  local out = {}
  local function emit(s) out[#out+1] = s end
  local raw = ffi.new("char[?]", #src + 1, src)

  local hlevels = {}
  local cb_enter_block = ffi.cast("int (*)(int,void*,void*)", function(t, d)
    if t == BLOCK.H then
      local lvl = 1
      if d ~= nil then lvl = ffi.cast("unsigned*", d)[0] end
      if lvl < 1 or lvl > 6 then lvl = 1 end
      hlevels[#hlevels + 1] = lvl
      emit("<h" .. lvl .. ">")
    elseif t == BLOCK.P then emit("<p>")
    elseif t == BLOCK.LI then emit("<li>")
    elseif t == BLOCK.UL then emit("<ul>")
    elseif t == BLOCK.OL then emit("<ol>")
    elseif t == BLOCK.QUOTE then emit("<blockquote>")
    elseif t == BLOCK.HR then emit("<hr>")
    elseif t == BLOCK.CODE then emit("<pre><code>")
    elseif t == BLOCK.TABLE then emit("<table>")
    elseif t == BLOCK.THEAD then emit("<thead>")
    elseif t == BLOCK.TBODY then emit("<tbody>")
    elseif t == BLOCK.TR then emit("<tr>")
    elseif t == BLOCK.TH then emit("<th>")
    elseif t == BLOCK.TD then emit("<td>") end
    return 0
  end)

  local cb_leave_block = ffi.cast("int (*)(int,void*,void*)", function(t)
    if t == BLOCK.H then
      local lvl = table.remove(hlevels) or 1
      emit("</h" .. lvl .. ">")
    elseif t == BLOCK.P then emit("</p>")
    elseif t == BLOCK.LI then emit("</li>")
    elseif t == BLOCK.UL then emit("</ul>")
    elseif t == BLOCK.OL then emit("</ol>")
    elseif t == BLOCK.QUOTE then emit("</blockquote>")
    elseif t == BLOCK.CODE then emit("</code></pre>")
    elseif t == BLOCK.TABLE then emit("</table>")
    elseif t == BLOCK.THEAD then emit("</thead>")
    elseif t == BLOCK.TBODY then emit("</tbody>")
    elseif t == BLOCK.TR then emit("</tr>")
    elseif t == BLOCK.TH then emit("</th>")
    elseif t == BLOCK.TD then emit("</td>") end
    return 0
  end)

  local img_depth, img_src, img_alt = 0, "", nil
  local cb_enter_span = ffi.cast("int (*)(int,void*,void*)", function(t, d)
    if t == SPAN.EM then emit("<em>") elseif t == SPAN.STRONG then emit("<strong>")
    elseif t == SPAN.DEL then emit("<del>") elseif t == SPAN.CODE then emit("<code>")
    elseif t == SPAN.IMG then
      img_depth = img_depth + 1
      img_src = attr_string(d)
      img_alt = {}
    end
    return 0
  end)
  local cb_leave_span = ffi.cast("int (*)(int,void*,void*)", function(t)
    if t == SPAN.EM then emit("</em>") elseif t == SPAN.STRONG then emit("</strong>")
    elseif t == SPAN.DEL then emit("</del>") elseif t == SPAN.CODE then emit("</code>")
    elseif t == SPAN.IMG then
      img_depth = img_depth - 1
      local alt = img_alt and table.concat(img_alt) or ""
      if img_src ~= "" then
        emit('<img src="' .. esc(img_src):gsub('"', "&quot;") .. '" alt="' .. esc(alt) .. '">')
      elseif alt ~= "" then emit(esc(alt)) end
      img_src, img_alt = "", nil
    end
    return 0
  end)
  local cb_text = ffi.cast("int (*)(int,const char*,unsigned,void*)", function(tt, p, n)
    local s = ffi.string(p, n)
    if img_depth > 0 and img_alt then img_alt[#img_alt + 1] = s return 0 end
    if tt == 4 or tt == 6 then emit(s) elseif tt == 2 then emit("<br>")
    elseif tt == 3 then emit(" ") else emit(esc(s)) end
    return 0
  end)

  local parser = ffi.new("MD_PARSER")
  parser.abi_version = 0
  parser.flags = 0x0100 + 0x0200 + 0x0800   -- TABLES | STRIKETHROUGH | TASKLISTS
  parser.enter_block = cb_enter_block
  parser.leave_block = cb_leave_block
  parser.enter_span = cb_enter_span
  parser.leave_span = cb_leave_span
  parser.text = cb_text
  local rc = md.md_parse(raw, #src, parser, nil)
  return table.concat(out), rc
end

-- 色系真源：lua/ui/themes.lua 的 THEMES（8 槽）→ CSS :root 令牌（名字对齐 lite 的 kami.css）
local function rgb(c) return string.format("#%02x%02x%02x", c[1], c[2], c[3]) end

local function theme_root(name)
  local ok, th = pcall(require, "ui.themes")
  if not ok then ok, th = pcall(require, "themes") end
  if not ok then error("card: 读不到 themes.lua（色系真源）") end
  local T = th.THEMES or {}
  local t = T[name or ""] or T.moon or T.light
  if not t then error("card: themes.THEMES 为空") end
  local m, l = t.muted, t.line
  local stone = {
    math.floor(m[1] + (l[1] - m[1]) * 0.42 + 0.5),
    math.floor(m[2] + (l[2] - m[2]) * 0.42 + 0.5),
    math.floor(m[3] + (l[3] - m[3]) * 0.42 + 0.5),
  }
  -- cairo toy font 只认单族名 → 给读者字体 + 系统兜底（同理 lite 的 TYPO.serif）
  local serif = '"TsangerJinKai02","Noto Serif CJK SC","Noto Sans CJK SC","Droid Sans Fallback"'
  local mono = '"DejaVu Sans Mono","Maple Mono NF CN",monospace'
  return table.concat({
    ":root{",
    "--parchment:" .. rgb(t.paper) .. "; --ivory:" .. rgb(t.card) .. ";",
    "--brand:" .. rgb(t.ink) .. "; --ink:" .. rgb(t.text) .. ";",
    "--muted:" .. rgb(t.muted) .. "; --stone:" .. rgb(stone) .. ";",
    "--hairline:" .. rgb(t.line) .. "; --tint:" .. rgb(t.sel) .. ";",
    "--serif:" .. serif .. "; --mono:" .. mono .. ";",
    "--fs-h1:33px; --fs-h2:25px; --fs-h3:20px; --fs-body:16px; --fs-small:14px;",
    "--lh-tight:1.25; --lh-head:1.3; --lh-body:1.65;",
    "}",
  }, "\n")
end

local function expand(css)
  local defs = {}
  local root = css:match(":root%s*{([^}]*)}")
  if root then
    for k, v in root:gmatch("%-%-([%w%-_]+)%s*:%s*([^;]+);") do
      defs[k] = v:gsub("^%s+", ""):gsub("%s+$", "")
    end
  end
  return (css:gsub("var%(%s*%-%-([%w%-_]+)%s*%)", function(k) return defs[k] or "inherit" end))
end

-- 版式：色走 var(--token)，只写排版规则（lite 的 MD_CSS 同构）
local MD_CSS = [[
body{margin:0;background:var(--parchment);color:var(--text);font-family:"TsangerJinKai02";font-size:16px;line-height:1.65}
.page{width:auto;padding:44px 52px}
h1,h2,h3,h4{font-family:"TsangerJinKai02";color:var(--brand);line-height:1.3;margin:1.4em 0 .6em}
h1{font-size:33px;border-bottom:1px solid var(--hairline);padding-bottom:.3em;margin-top:0}
h2{font-size:25px}h3{font-size:20px}h4{font-size:17px}
p{margin:.75em 0}strong{color:var(--brand)}
a{color:var(--brand);text-decoration:none}
code{font-family:"DejaVu Sans Mono";font-size:14px;background:var(--tint);padding:1px 5px;border-radius:3px}
pre{background:var(--tint);border:1px solid var(--hairline);border-radius:5px;padding:14px 16px;overflow:hidden}
pre code{background:none;padding:0;font-size:13.5px;line-height:1.5}
blockquote{margin:.9em 0;padding:.2em 1em;border-left:3px solid var(--brand);color:var(--muted);background:var(--tint)}
ul,ol{margin:.7em 0;padding-left:1.6em}li{margin:.28em 0}
hr{border:0;border-top:1px solid var(--hairline);margin:1.5em 0}
table{border-collapse:collapse;margin:1em 0;width:100%}
th,td{border:1px solid var(--hairline);padding:7px 11px;text-align:left;font-size:14.5px}
th{background:var(--tint);color:var(--brand)}
img{max-width:100%}
]]

function M.theme_css(body_css, name)
  return expand(theme_root(name) .. (body_css or MD_CSS))
end

local base_dir = ""

-- 字体目录：cairo toy font 只认族名，统一在进程级把 assets/fonts 挂给 fontconfig。
-- 不依赖 cwd（安装后从任何目录启动都能拿到仓耳今楷02）。
if not os.getenv("READER_CARD_FONT_DIR") then
  local root = os.getenv("READER_ROOT") or "."
  pcall(ffi.cdef, "int setenv(const char*, const char*, int);")
  pcall(function() ffi.C.setenv("READER_CARD_FONT_DIR", root .. "/assets/fonts", 0) end)
end

local function load_lib()
  cdef()
  local root = os.getenv("READER_ROOT") or "."
  local cands = { root .. "/build/libreader_card.so", root .. "/lib/libreader_card.so",
                  "libreader_card.so" }
  for _, p in ipairs(cands) do
    local ok, l = pcall(ffi.load, p)
    if ok then return l end
  end
  error("缺 libreader_card.so（./tools/build.sh，需 litehtml + cairo）")
end

function M.render_png(html, out, w, h, scale)
  local lib = load_lib()
  lib.lite_html_set_base_dir(base_dir)
  if lib.lite_html_render(html, out, w or 820, h or 0, scale or 2) ~= 0 then
    error("lite_html_render 失败（检查 PNG 路径可写、assets/fonts 存在）: "
      .. tostring(ffi.string(lib.lite_html_error())))
  end
end

function M.render_pdf(htmls, out_pdf, w, h, pt_per_px)
  if type(htmls) == "string" then htmls = { htmls } end
  if type(htmls) ~= "table" or #htmls == 0 then error("render_pdf: htmls 需要非空数组") end
  local lib = load_lib()
  lib.lite_html_set_base_dir(base_dir)
  local n = #htmls
  local arr = ffi.new("const char*[?]", n)
  local keep = {}
  for i = 1, n do
    local s = tostring(htmls[i])
    keep[i] = ffi.new("char[?]", #s + 1, s)
    arr[i - 1] = keep[i]
  end
  local ph = ffi.new("int[?]", n)
  local ch = ffi.new("int[?]", n)
  local rc = lib.lite_html_render_pdf(arr, n, out_pdf, w or 820, h or 0,
                                      tonumber(pt_per_px) or 0.75, ph, ch)
  if rc ~= 0 then
    error(("lite_html_render_pdf 失败 rc=%d: %s"):format(
      rc, tostring(ffi.string(lib.lite_html_error()))))
  end
  local page_hs, content_hs = {}, {}
  for i = 1, n do page_hs[i] = ph[i - 1]; content_hs[i] = ch[i - 1] end
  return page_hs, content_hs
end

function M.png_size(path)
  local f = io.open(path, "rb")
  if not f then return 0, 0 end
  local d = f:read(24) f:close()
  if not d or #d < 24 then return 0, 0 end
  local b = { d:byte(17, 24) }
  local function be(i) return ((b[i] * 256 + b[i+1]) * 256 + b[i+2]) * 256 + b[i+3] end
  return be(1), be(5)
end

-- HTML → PNG（可选带 md 源：markdown() 走这里）
function M.html(html_body, opts)
  opts = opts or {}
  local out = opts.out or (os.getenv("HOME") or "/tmp") .. "/card.png"
  base_dir = opts.base_dir or base_dir
  local css = M.theme_css(opts.css or MD_CSS, opts.theme)
  local html = "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><style>" .. css ..
               "</style></head><body><div class=\"page\">" .. html_body .. "</div></body></html>"
  local hp = out:gsub("%.png$", "") .. ".html"
  local hf = io.open(hp, "wb")
  if hf then hf:write(html) hf:close() end
  M.render_png(html, out, tonumber(opts.width) or 820, tonumber(opts.height) or 0,
               tonumber(opts.scale) or 2)
  local pw, ph = M.png_size(out)
  return { ok = true, path = out, html = hp, width = pw, height = ph }
end

-- Markdown → PNG
function M.markdown(opts)
  if type(opts) == "string" then opts = { path = opts } end
  opts = opts or {}
  local src
  if opts.text then src = opts.text
  else
    if not opts.path then error("card.markdown: 需要 path 或 text") end
    local f = assert(io.open(opts.path, "rb"), "读不到 " .. opts.path)
    src = f:read("*a") f:close()
    base_dir = opts.base_dir or opts.path:match("^(.*)/") or ""
  end
  if opts.base_dir then base_dir = opts.base_dir end
  local body, rc = M.md_to_html(src)
  if rc < 0 then error("md_parse 失败 rc=" .. rc) end
  local home = os.getenv("HOME") or "/tmp"
  local name = opts.path and (opts.path:match("([^/]+)%.%a+$") or "md") or "card"
  opts.out = opts.out or (home .. "/" .. name .. ".png")
  return M.html(body, opts)
end

M.available = function()
  local ok = pcall(load_lib)
  return ok
end

return M
