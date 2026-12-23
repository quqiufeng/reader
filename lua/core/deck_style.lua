-- lua/core/deck_style.lua — 词表科目的视觉标识（配色 + 短名 + 英文代号）
-- 单点真源：ui/home.lua（首页封面）与 core/vocab_card.lua（封面模板出图）共用。
local M = {}

-- 19 科主题色（与 tools/vocab_covers.lua 的 THEME 同一套色相）
M.NS_HEX = {
    ["其他（更多）"] = "#4f5b7a", ["新世纪英专"] = "#7d4a5c", ["考研"] = "#2f6f6b",
    ["专八"] = "#64468a", ["托福"] = "#8a6234", ["大学英语"] = "#3a6485",
    ["高考"] = "#2f7a4c", ["雅思"] = "#8a4242", ["新概念英语"] = "#46788a",
    ["商务英语"] = "#6b6440", ["四级"] = "#3a4f8a", ["考博"] = "#8a5634",
    ["六级"] = "#46634a", ["专四"] = "#7a4665", ["扇贝英语（IT）"] = "#356b6b",
    ["全国各大教材版本中小学同步"] = "#8a7a42", ["国际英语"] = "#54478a",
    ["研究生"] = "#46635a", ["中考"] = "#6b5638",
}
M.FALLBACK = "#4a5568"

M.NS_EN = {
    ["其他（更多）"] = "GRE · SAT · 专项", ["新世纪英专"] = "NEW CENTURY",
    ["考研"] = "KAOYAN", ["专八"] = "TEM-8", ["托福"] = "TOEFL",
    ["大学英语"] = "COLLEGE ENGLISH", ["高考"] = "GAOKAO", ["雅思"] = "IELTS",
    ["新概念英语"] = "NEW CONCEPT", ["商务英语"] = "BEC", ["四级"] = "CET-4",
    ["考博"] = "PhD ENTRANCE", ["六级"] = "CET-6", ["专四"] = "TEM-4",
    ["扇贝英语（IT）"] = "SHANBAY IT", ["全国各大教材版本中小学同步"] = "K-12",
    ["国际英语"] = "INTERNATIONAL", ["研究生"] = "GRADUATE", ["中考"] = "ZHONGKAO",
}

function M.hex(ns) return M.NS_HEX[ns] or M.FALLBACK end
function M.en(ns) return M.NS_EN[ns] or "VOCABULARY" end
function M.short(ns) return (tostring(ns or ""):gsub("（.*）$", "")) end

-- "#rrggbb" → {r,g,b}；按 mul 系数变亮/变暗
function M.rgb(hexstr)
    local h = tostring(hexstr or ""):gsub("#", "")
    if #h ~= 6 then h = "4a5568" end
    return tonumber(h:sub(1, 2), 16), tonumber(h:sub(3, 4), 16), tonumber(h:sub(5, 6), 16)
end

function M.mix(hexstr, mul, add)
    local r, g, b = M.rgb(hexstr)
    add = add or 0
    local function c(v)
        local x = math.floor(v * (mul or 1) + add + 0.5)
        if x < 0 then x = 0 elseif x > 255 then x = 255 end
        return x
    end
    return string.format("#%02x%02x%02x", c(r), c(g), c(b))
end

function M.fmt(n)
    local s = tostring(math.floor(tonumber(n) or 0))
    return (s:reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", ""))
end

return M
