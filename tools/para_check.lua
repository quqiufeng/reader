-- 段落完整性检查：判断页边界是否把一个段落切成两半。
--
-- 判定（三条件同时成立才算断段）：
--   1) 上一页最后一个非空行不以句末标点结尾；
--   2) 该行顶到行宽（>= 本页最长行的 92%）——被打断的行才写满整行，
--      目录/列表/短段落末行都是短行；
--   3) 下一页首行是正文续接（小写拉丁或中文），不是标题/新条目。
--
-- 用法：luajit tools/para_check.lua        （默认查前 20 个页边界）
--       PARA_CHECK_PAGES=60 luajit tools/para_check.lua
package.path = "./lua/?.lua;./?.lua;" .. package.path
local rd = require("ffi.reader")

-- 句末标点，按后缀串比对（中文标点是多字节，直接写字面量最省事且不会错）
local TERM = {
  ".", "!", "?", '"', "”", "’", ")", "。", "！", "？", "…",
  "」", "』", "）", "】", "：", "；", ":", ";",
}

local function lines(t)
  local out = {}
  for l in t:gmatch("[^\n]+") do
    if l:match("%S") then out[#out + 1] = l end
  end
  return out
end

local function lastline(t)
  local ls = lines(t)
  return ls[#ls]
end

local function firstline(t)
  local ls = lines(t)
  return ls[1]
end

local function maxlen(t)
  local m = 0
  for _, l in ipairs(lines(t)) do
    local n = #l:gsub("%s", "")
    if n > m then m = n end
  end
  return m
end

local function terminal(line)
  local s = line:gsub("%s+$", "")
  if s == "" then return true end
  for _, suf in ipairs(TERM) do
    if s:sub(-#suf) == suf then return true end
  end
  return false
end

-- 下一页首行是否为正文续接
local function continues(line)
  local s = line:gsub("^%s+", "")
  local b = s:sub(1, 1)
  if b == "" then return false end
  if b:match("%l") then return true end            -- 小写拉丁
  if b:match("[\228-\233]") then                   -- UTF-8 CJK 首字节
    return not (s:match("^第[一二三四五六七八九十百%d]+[章节]")
      or s:match("^[%d%s%.、]+$"))
  end
  return false
end

local files = {
  { "epub", "/home/quqiufeng/Downloads/book/Web.Development.with.Django.6.3rd.2026.3.epub" },
  { "pdf",  "/home/quqiufeng/Downloads/book/Algorithms-JeffE.pdf" },
  { "mobi", "/home/quqiufeng/Steve Jobs.mobi" },
  { "mobi", "/home/quqiufeng/Downloads/book/耶路撒冷三千年.mobi" },
  { "azw3", "/home/quqiufeng/Downloads/book/A01075. Linux内核API完全参考手册.B009WMAZ02.azw3" },
  { "txt",  "testdata/sample.txt" },
}

local LIMIT = tonumber(os.getenv("PARA_CHECK_PAGES") or "20")
local total_cut = 0
for _, f in ipairs(files) do
  local ok, h = pcall(rd.open, f[2])
  if not ok then
    print(string.format("%-5s OPEN FAIL %s", f[1], tostring(h)))
  else
    local n = rd.layout(h, 600, 820, 12, 1.6, 20)
    local texts = {}
    for p = 0, math.min(n - 1, LIMIT) do texts[p] = rd.page_text(h, p) or "" end
    local cut, samples = 0, {}
    for p = 0, math.min(n - 2, LIMIT - 1) do
      local cur, nxt = texts[p], texts[p + 1]
      local l1, l2 = lastline(cur), firstline(nxt)
      local full = l1 and maxlen(cur) > 0
        and #l1:gsub("%s", "") >= maxlen(cur) * 0.92
      if l1 and l2 and full and not terminal(l1) and continues(l2) then
        cut = cut + 1
        if #samples < 2 then
          samples[#samples + 1] = string.format("    p%d 尾:[%s] -> p%d 头:[%s]",
            p + 1, l1:gsub("%s+", " "):sub(-44), p + 2, l2:gsub("%s+", " "):sub(1, 34))
        end
      end
    end
    total_cut = total_cut + cut
    print(string.format("%-5s pages=%-5d 检查%d个页边界 断段=%d",
      f[1], n, math.min(n - 1, LIMIT), cut))
    for _, s in ipairs(samples) do print(s) end
    rd.close(h)
  end
end
print("TOTAL 断段 " .. total_cut)
