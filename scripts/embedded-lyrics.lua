-- embedded-lyrics.lua
-- 自动提取音乐文件内嵌歌词并在 mpv 中以平滑滚动 OSD Overlay 渲染（亦支持回退传统字幕轨）
-- 支持：MP3 / FLAC / OGG / M4A 等内嵌 LRC 歌词（含 A2 增强 LRC 逐字标签）及纯文本歌词
-- 视觉与动效特性：
--   1. OSD Overlay 自绘多行滚动列表（上文 1 句 + 当前聚焦句 + 下文 2 句）
--   2. 按需 30fps Ease-Out Cubic 平滑上推、缩放聚焦与透明度渐变（切行动画结束即停表；逐字渐亮期间按 ~28fps 节流重绘）
--   3. 实色颜色插值逐字渐亮（默认 char）：告别半透明白在亮色封面上透出黑边发脏的问题
--   4. 内置柔和羽化暗底托（bg_dim）与多套配色主题（ice / gold / silver），适配亮暗各种封面
--   5. 零临时文件架构：ffmpeg ffmetadata 走 stdout 管道捕获，导出 ASS 仍完整保留
-- 依赖：系统需安装 ffmpeg 且在 PATH 中
-- 安装：放入便携版 portable_config/scripts/ 或 %APPDATA%\mpv\scripts\

local mp      = require 'mp'
local options = require 'mp.options'

-- ======= 可配置项（对应 script-opts/embedded_lyrics.conf）=======
local o = {
    font_name           = "Noto Sans CJK SC", -- 字体名
    font_size           = 76,                 -- 当前主歌词行字号（1920x1080 基准，随窗口等比缩放）
    enabled             = true,               -- 默认是否启用（false = 启动时不自动加载）
    bilingual_gap       = 2.0,                -- 双语合并最大时间间隔（秒），超过此值不合并
    max_line_duration   = 10.0,               -- 单行歌词最大显示时长（秒），间奏期超时结束防长驻留
    show_load_osd       = false,              -- 自动加载成功时是否弹左上角 OSD 提示
    karaoke_approx      = "char",             -- 无 A2 标签时的近似模式：char（默认）| syllable | off
    show_context_lines  = true,               -- 是否显示上下文歌词行
    fade_duration       = 0.2,                -- 传统字幕轨模式的淡入淡出时长（秒）

    -- OSD Overlay 滚动模式专属配置
    osd_mode            = true,               -- true = OSD 自绘滚动歌词；false = 回退传统 sub-add memory://
    color_theme         = "ice",              -- 配色主题：ice（冰蓝→纯白）| gold（银灰→暖金）| silver（银灰→纯白）
    bg_dim              = true,               -- 是否在歌词区域底层绘制柔和羽化暗底托（大幅提升亮色封面可读性）
    anim_duration       = 0.28,               -- 切行滚动过渡动画时长（秒），0 = 关闭动画
    overlay_y_ratio     = 0.72,               -- 当前聚焦行中心垂直位置（0.50 = 屏幕正中，0.72 = 中下方）
    context_lines_above = 1,                  -- 当前行上方显示的已唱句数
    context_lines_below = 2,                  -- 当前行下方显示的待唱句数
    line_gap_ratio      = 0.42,               -- 句与句之间的额外呼吸间距比例（相对 font_size）
}

options.read_options(o, "embedded_lyrics")

if o.max_line_duration < 0.5 then o.max_line_duration = 0.5 end
if o.anim_duration < 0 then o.anim_duration = 0 end
if o.overlay_y_ratio < 0.2 then o.overlay_y_ratio = 0.2 end
if o.overlay_y_ratio > 0.9 then o.overlay_y_ratio = 0.9 end

if o.karaoke_approx ~= "off" and o.karaoke_approx ~= "char"
   and o.karaoke_approx ~= "syllable" then
    mp.msg.warn("karaoke_approx 非法值：" .. tostring(o.karaoke_approx) .. "，已回落 off")
    o.karaoke_approx = "off"
end

-- 配色主题表（RGB 分量，渲染时自动转为 ASS BGR）
local THEMES = {
    ice = {
        sung   = {255, 255, 255}, -- 已唱：纯净白
        unsung = {150, 210, 255}, -- 未唱：清透冰蓝（实色不发脏）
        trans  = {224, 232, 242}, -- 译文：冷调柔白
        ctx    = {195, 205, 218}, -- 上下文：浅银灰
    },
    gold = {
        sung   = {255, 228, 150}, -- 已唱：暖香槟金
        unsung = {210, 214, 220}, -- 未唱：柔银灰
        trans  = {232, 232, 234}, -- 译文：柔白
        ctx    = {195, 198, 205}, -- 上下文：浅灰
    },
    silver = {
        sung   = {255, 255, 255}, -- 已唱：纯白
        unsung = {172, 180, 192}, -- 未唱：中银灰
        trans  = {222, 226, 232}, -- 译文：浅灰白
        ctx    = {188, 194, 204}, -- 上下文：浅灰
    },
}
local active_theme = THEMES[o.color_theme] or THEMES.ice

local AUDIO_EXTS = {
    mp3=true, flac=true, ogg=true, oga=true,
    m4a=true, aac=true, opus=true, wav=true,
    wma=true, ape=true, wv=true, mka=true,
}

-- 渲染与缓存状态
local current_ass_content = nil
local current_audio_path  = nil
local loaded_sub_id       = nil

-- OSD Overlay 状态
local overlay             = mp.create_osd_overlay("ass-events")
overlay.res_x             = 1920
overlay.res_y             = 1080
local osd_entries         = nil
local osd_karaoke_on      = false
local osd_swap            = false
local osd_cur_idx         = 0
local osd_last_k_draw     = 0
local osd_anim_from       = 0
local osd_anim_start      = 0
local osd_anim_timer      = nil
local osd_active          = false

local function is_audio(path)
    if not path then return false end
    local ext = path:match("%.([^%.]+)$")
    return ext and AUDIO_EXTS[ext:lower()]
end

local function has_lrc_timestamps(text)
    return text:match("%[%d+:%d+[%.:%d]*%]") ~= nil
end

local function ass_escape(s)
    if not s then return "" end
    s = s:gsub("\\", "\\\\")
    s = s:gsub("{", "\\{")
    s = s:gsub("}", "\\}")
    return s
end

local function rgb_to_ass(r, g, b)
    return string.format("&H%02X%02X%02X&", b, g, r)
end

-- 从 ffmetadata 提取歌词标签（stdout 管道捕获，零临时文件）
local function extract_lyrics_via_ffmetadata(path)
    local r = mp.command_native({
        name = "subprocess",
        args = {"ffmpeg", "-v", "quiet", "-i", path, "-f", "ffmetadata", "pipe:1"},
        capture_stdout = true, capture_stderr = false, playback_only = false,
    })
    if not r or r.status ~= 0 or not r.stdout or #r.stdout == 0 then
        return nil
    end
    local raw = r.stdout

    local joined = raw:gsub("\\\n", "<<NL>>")
    local lyrics = nil
    for line in (joined .. "\n"):gmatch("([^\n]*)\n") do
        local k, v = line:match("^([^=]+)=(.*)$")
        if k and (k:lower() == "lyrics" or k:lower() == "unsyncedlyrics"
                  or k:lower():match("^lyrics%-")) then
            -- 反转义须单趟扫描完成，分步 gsub 有顺序陷阱：先解 \n 会把字面量
            -- \n（ffmetadata 写作 \\n）误展开成换行；先解 \\ 又会吃掉刚生成的
            -- \n。单趟规则对每个序列只处理一次，且顺带覆盖 \= 等 ffmetadata
            -- 全部特殊字符（\ = ; # 换行）的转义
            local val = v:gsub("<<NL>>", "\n")
            val = val:gsub("\\(.)", function(c)
                if c == "n" then return "\n" end
                return c
            end)
            val = val:match("^%s*(.-)%s*$") or val
            -- 空/短标签不采信，继续扫描后续标签（如 ID3 USLT 空 + SYLT 完整、
            -- lyrics-eng 语言后缀族），避免「有歌词却误报未找到」
            if #val > 5 then
                lyrics = val
                break
            end
        end
    end
    return lyrics
end

-- 解析行内 A2 增强 LRC 逐字标签：<mm:ss.xx>
local function parse_enhanced(content, base_t)
    if not content:find("<", 1, true) then return nil end
    if not content:match("<%d+:%d+[%.%d]*>") then return nil end

    local syls, plain = {}, {}
    local pos   = 1
    local cur_t = base_t
    while true do
        local s, e, tag = content:find("<(%d+:%d+[%.%d]*)>", pos)
        if not s then
            local tail = content:sub(pos)
            if tail ~= "" then
                table.insert(syls, {t = cur_t, text = tail})
                plain[#plain+1] = tail
            end
            break
        end
        local seg = content:sub(pos, s - 1)
        if seg ~= "" then
            table.insert(syls, {t = cur_t, text = seg})
            plain[#plain+1] = seg
        end
        local min, sec = tag:match("^(%d+):(%d+%.?%d*)$")
        cur_t = tonumber(min) * 60 + tonumber(sec)
        pos   = e + 1
    end
    if #syls == 0 then return nil end
    return syls, table.concat(plain, "")
end

-- 解析 LRC，返回 { {time=秒, lines={"行1","行2",...}, syls=...|nil}, ... }
local function parse_lrc(text)
    local time_to_lines = {}
    local time_to_syls  = {}
    local time_order    = {}
    local seen_times    = {}

    local offset_sec = (tonumber(text:lower():match("%[offset:%s*([%-%+]?%d+%.?%d*)%s*%]")) or 0) / 1000

    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
        local tags    = {}
        local content = line
        while true do
            local m, rest = content:match("^%s*%[([^%]]+)%](.*)$")
            if m then table.insert(tags, m); content = rest
            else break end
        end

        if #tags > 0 and content:match("%S") then
            local content_plain = content:gsub("<%d+:%d+[%.%d]*>", "")
            content_plain = content_plain:match("^%s*(.-)%s*$") or ""

            if content_plain ~= "" then
                local base_t
                for _, tag in ipairs(tags) do
                    local min, sec = tag:match("^(%d+):(%d+%.?%d*)$")
                    if min and sec then base_t = tonumber(min) * 60 + tonumber(sec) break end
                end

                for _, tag in ipairs(tags) do
                    local min, sec = tag:match("^(%d+):(%d+%.?%d*)$")
                    if min and sec then
                        local raw_t = tonumber(min) * 60 + tonumber(sec)
                        local t     = raw_t - offset_sec
                        if t >= 0 then
                            local key = string.format("%.3f", t)
                            if not seen_times[key] then
                                seen_times[key] = true
                                table.insert(time_order, t)
                                time_to_lines[key] = {}
                                time_to_syls[key]  = {}
                            end
                            local idx = #time_to_lines[key] + 1
                            table.insert(time_to_lines[key], content_plain)
                            local syls = base_t and parse_enhanced(content, base_t) or nil
                            if syls then
                                local shift = raw_t - base_t
                                local s = {}
                                for _, u in ipairs(syls) do
                                    table.insert(s, {t = u.t + shift - offset_sec, text = u.text})
                                end
                                time_to_syls[key][idx] = s
                            end
                        end
                    end
                end
            end
        end
    end

    table.sort(time_order)
    local result = {}
    for _, t in ipairs(time_order) do
        local key = string.format("%.3f", t)
        if time_to_lines[key] then
            local entry = {time = t, lines = time_to_lines[key]}
            for idx, s in pairs(time_to_syls[key]) do
                if not entry.syls then entry.syls = {} end
                entry.syls[idx] = s
            end
            table.insert(result, entry)
        end
    end
    return result
end

-- ===== 语言字符统计（UTF-8 码点遍历）=====
local function utf8_codepoints(s)
    local cps = {}
    local i, n = 1, #s
    while i <= n do
        local b = s:byte(i)
        local cp, len
        if     b < 0x80 then cp, len = b, 1
        elseif b < 0xE0 then cp, len = ((b % 0x20)*64 + (s:byte(i+1) or 0)%64), 2
        elseif b < 0xF0 then cp, len = (((b%0x10)*64 + (s:byte(i+1) or 0)%64)*64 + (s:byte(i+2) or 0)%64), 3
        else                 cp, len = ((((b%0x08)*64 + (s:byte(i+1) or 0)%64)*64 + (s:byte(i+2) or 0)%64)*64 + (s:byte(i+3) or 0)%64), 4
        end
        table.insert(cps, cp)
        i = i + len
    end
    return cps
end

local function detect_lang(line)
    local kana, hangul, cjk, ascii = 0, 0, 0, 0
    for _, cp in ipairs(utf8_codepoints(line)) do
        if (cp >= 0x3040 and cp <= 0x30FF) or (cp >= 0x31F0 and cp <= 0x31FF) then
            kana = kana + 1
        elseif (cp >= 0xAC00 and cp <= 0xD7AF) or (cp >= 0x1100 and cp <= 0x11FF) then
            hangul = hangul + 1
        elseif (cp >= 0x4E00 and cp <= 0x9FFF) or (cp >= 0x3400 and cp <= 0x4DBF) then
            cjk = cjk + 1
        elseif (cp >= 0x41 and cp <= 0x5A) or (cp >= 0x61 and cp <= 0x7A) then
            ascii = ascii + 1
        end
    end
    if kana   >= 2 then return "ja" end
    if hangul >= 2 then return "ko" end
    if kana   >= 1 and cjk >= 1 then return "ja" end
    if cjk    >= 2 and kana == 0 then return "zh" end
    if ascii  >= 3 then return "en" end
    return "other"
end

local function merge_adjacent_bilingual(entries)
    local merged = {}
    local i = 1
    while i <= #entries do
        local cur = entries[i]
        if #cur.lines == 1 and i + 1 <= #entries and #entries[i+1].lines == 1 then
            local nxt      = entries[i+1]
            local gap      = nxt.time - cur.time
            local lang_cur = detect_lang(cur.lines[1])
            local lang_nxt = detect_lang(nxt.lines[1])
            if lang_cur ~= lang_nxt
                and lang_cur ~= "other" and lang_nxt ~= "other"
                and gap < o.bilingual_gap
            then
                local m = {
                    time  = cur.time,
                    lines = { cur.lines[1], nxt.lines[1] }
                }
                if cur.syls or nxt.syls then
                    m.syls = { cur.syls and cur.syls[1] or nil,
                               nxt.syls and nxt.syls[1] or nil }
                end
                table.insert(merged, m)
                i = i + 2
            else
                table.insert(merged, cur)
                i = i + 1
            end
        else
            table.insert(merged, cur)
            i = i + 1
        end
    end
    return merged
end

local function detect_swap(entries)
    local votes = {}
    for _, entry in ipairs(entries) do
        if #entry.lines >= 2 then
            local l1 = entry.lines[1]
            local has_colon = l1:find("：", 1, true) ~= nil or l1:find(":", 1, true) ~= nil
            local is_meta = (has_colon and #l1 < 40) or l1:match("^%-%-%-") ~= nil
            if not is_meta then
                local lang = detect_lang(l1)
                votes[lang] = (votes[lang] or 0) + 1
            end
        end
    end

    local dominant = "zh"
    local best = votes["zh"] or 0
    for lang, n in pairs(votes) do
        if n > best then dominant, best = lang, n end
    end
    return (dominant ~= "zh")
end

local function is_identical(a, b)
    return (a:match("^%s*(.-)%s*$")) == (b:match("^%s*(.-)%s*$"))
end

-- ===== 逐字单元拆分 =====
local function split_approx_units(text, mode)
    local units = {}
    local i, n = 1, #text
    while i <= n do
        local b = text:byte(i)
        local len
        if     b >= 0xF0 then len = 4
        elseif b >= 0xE0 then len = 3
        elseif b >= 0xC0 then len = 2
        else                  len = 1 end
        local ch = text:sub(i, i + len - 1)
        if ch == " " or ch == "\t" then
            if #units > 0 then
                units[#units].text = units[#units].text .. ch
                units[#units].latin = nil
            end
        elseif mode == "char" then
            table.insert(units, {t = 0, text = ch})
        else
            local is_latin = (b >= 0x41 and b <= 0x5A) or (b >= 0x61 and b <= 0x7A)
                             or (b >= 0x30 and b <= 0x39)
            if is_latin and #units > 0 and units[#units].latin then
                units[#units].text = units[#units].text .. ch
            else
                table.insert(units, {t = 0, text = ch, latin = is_latin or nil})
            end
        end
        i = i + len
    end
    return (#units > 0) and units or nil
end

local function orig_line_idx(entry, karaoke_on)
    if #entry.lines < 2 then return 1 end
    if entry.syls then
        if entry.syls[2] and not entry.syls[1] then return 2 end
        return 1
    end
    if karaoke_on then
        local l1 = detect_lang(entry.lines[1])
        if l1 == "zh" then
            local l2 = detect_lang(entry.lines[2])
            if l2 == "ja" or l2 == "ko" or l2 == "en" then return 2 end
        end
    end
    return 1
end

local function approx_units(text, start_t, end_t)
    if o.karaoke_approx == "off" or end_t <= start_t then return nil end
    local units = split_approx_units(text, o.karaoke_approx)
    if not units then return nil end
    local step = (end_t - start_t) / #units
    for k, u in ipairs(units) do u.t = start_t + step * (k - 1) end
    return units
end

-- ===== OSD Overlay 预处理与自绘滚动渲染 =====

local function prepare_osd_entries(raw_entries)
    local entries = merge_adjacent_bilingual(raw_entries)
    local swap    = detect_swap(entries)
    local has_syls = false
    for _, e in ipairs(entries) do
        if e.syls then has_syls = true break end
    end
    local karaoke_on = has_syls or (o.karaoke_approx ~= "off")

    local prepared = {}
    for i, entry in ipairs(entries) do
        local end_t = (i < #entries) and entries[i+1].time or (entry.time + 5)
        if end_t <= entry.time then end_t = entry.time + 0.5 end
        if end_t - entry.time > o.max_line_duration then
            end_t = entry.time + o.max_line_duration
        end

        local lns = entry.lines
        local main_text, trans_text, main_syls
        if #lns == 1 then
            main_text = lns[1]:match("^%s*(.-)%s*$") or ""
            main_syls = entry.syls and entry.syls[1] or approx_units(main_text, entry.time, end_t)
        elseif #lns >= 2 then
            local raw1 = lns[1]:match("^%s*(.-)%s*$") or ""
            local raw2 = lns[2]:match("^%s*(.-)%s*$") or ""
            local up, dn, up_syls
            if karaoke_on then
                local oi = orig_line_idx(entry, karaoke_on)
                if oi == 2 then up, dn = raw2, raw1 else up, dn = raw1, raw2 end
                up_syls = entry.syls and entry.syls[oi] or nil
            else
                up, dn = raw1, raw2
            end
            main_text = up
            if not is_identical(up, dn) then
                trans_text = dn
            end
            main_syls = up_syls or approx_units(main_text, entry.time, end_t)
        end

        -- 末单元渐亮终点：按前序音节间隔中位数外推后钳到行末，避免真实 A2
        -- 标签早于行末时渐亮被拉长到整行显示期；char/syllable 近似模式下
        -- last.t + step 恰等于 end_t，钳制不改变取值。预计算一次，渲染帧与
        -- 重绘早退共用，避免 28fps 每帧重算中位数
        local last_t_next = end_t
        if main_syls and #main_syls >= 2 then
            local gaps = {}
            for k = 2, #main_syls do
                local d = main_syls[k].t - main_syls[k - 1].t
                if d > 0 then gaps[#gaps + 1] = d end
            end
            if #gaps > 0 then
                table.sort(gaps)
                local step = gaps[math.ceil(#gaps / 2)]
                last_t_next = math.min(end_t, main_syls[#main_syls].t + step)
            end
        end

        table.insert(prepared, {
            time         = entry.time,
            end_time     = end_t,
            main         = main_text or "",
            trans        = trans_text,
            units        = main_syls,
            last_t_next  = last_t_next,
        })
    end
    return prepared, karaoke_on, swap
end

local function find_entry_index(entries, t)
    if not entries or #entries == 0 then return 0 end
    if t < entries[1].time then return 0 end
    local lo, hi, ans = 1, #entries, 0
    while lo <= hi do
        local mid = math.floor((lo + hi) / 2)
        if entries[mid].time <= t then
            ans = mid
            lo = mid + 1
        else
            hi = mid - 1
        end
    end
    if ans > 0 and t <= entries[ans].end_time then
        return ans
    end
    return 0
end

local function lerp(a, b, t)
    return a + (b - a) * t
end

local function lerp_bgr(c1, c2, t)
    local r = math.floor(lerp(c1[1], c2[1], t) + 0.5)
    local g = math.floor(lerp(c1[2], c2[2], t) + 0.5)
    local b = math.floor(lerp(c1[3], c2[3], t) + 0.5)
    return rgb_to_ass(r, g, b)
end

local function ease_out_cubic(t)
    if t <= 0 then return 0 end
    if t >= 1 then return 1 end
    local inv = 1 - t
    return 1 - inv * inv * inv
end

local function entry_block_height(entry, scale)
    local fs_main  = o.font_size * scale
    local fs_trans = fs_main * 0.62
    local h = fs_main * 1.18
    if entry.trans then
        h = h + fs_trans * 1.25
    end
    return h + o.font_size * o.line_gap_ratio * scale
end

-- 上下文行不透明度保持较高（过低在浅色封面上只剩黑框），层级靠字号与色彩区分
local function get_slot_style(offset)
    local abs_off = math.abs(offset)
    if abs_off == 0 then
        return 1.0, 0x00, 0x08
    elseif abs_off == 1 then
        return 0.62, 0x45, 0x55
    else
        return 0.54, 0x72, 0x82
    end
end

-- 用实色颜色插值实现逐字顺滑过渡（保持高不透明度，在白底封面上也不会透出黑边发脏）
local function build_smooth_karaoke_body(entry, t, a_main)
    local units  = entry.units
    local parts  = {}
    local c_sung   = rgb_to_ass(active_theme.sung[1], active_theme.sung[2], active_theme.sung[3])
    local c_unsung = rgb_to_ass(active_theme.unsung[1], active_theme.unsung[2], active_theme.unsung[3])

    -- 末单元终点由 prepare_osd_entries 预计算（按音节间隔中位数外推并钳到行末），
    -- 渲染帧直接取用：真实 A2 末字渐亮止于行末前，char/syllable 近似下恒等于 end_time
    local last_t_next = entry.last_t_next or entry.end_time

    for k, u in ipairs(units) do
        local next_t = (k < #units) and units[k + 1].t or last_t_next
        local col
        if t >= next_t then
            col = c_sung
        elseif t <= u.t then
            col = c_unsung
        else
            local dur = math.max(next_t - u.t, 0.04)
            local p   = math.min(math.max((t - u.t) / dur, 0), 1)
            col = lerp_bgr(active_theme.unsung, active_theme.sung, ease_out_cubic(p))
        end
        table.insert(parts, string.format("{\\1c%s\\1a&H%02X&}%s", col, a_main, ass_escape(u.text)))
    end
    return table.concat(parts)
end

local function render_osd_frame(t, ease, prev_idx)
    if not osd_active or not osd_entries or #osd_entries == 0 then
        overlay:remove()
        return
    end

    local cur = osd_cur_idx
    if cur == 0 then
        overlay:remove()
        return
    end

    local anchor_x = overlay.res_x / 2
    local anchor_y = overlay.res_y * o.overlay_y_ratio
    local above_n  = o.show_context_lines and o.context_lines_above or 0
    local below_n  = o.show_context_lines and o.context_lines_below or 0

    local function calc_y_map(center_idx)
        local ymap = {}
        ymap[center_idx] = anchor_y
        local y_up = anchor_y
        local half_cur = entry_block_height(osd_entries[center_idx], 1.0) / 2
        y_up = y_up - half_cur
        for d = 1, above_n + 1 do
            local idx = center_idx - d
            if idx >= 1 then
                local sc = get_slot_style(-d)
                local bh = entry_block_height(osd_entries[idx], sc)
                ymap[idx] = y_up - bh / 2
                y_up = y_up - bh
            end
        end
        local y_dn = anchor_y + half_cur
        for d = 1, below_n + 1 do
            local idx = center_idx + d
            if idx <= #osd_entries then
                local sc = get_slot_style(d)
                local bh = entry_block_height(osd_entries[idx], sc)
                ymap[idx] = y_dn + bh / 2
                y_dn = y_dn + bh
            end
        end
        return ymap
    end

    local target_y = calc_y_map(cur)
    local from_y   = (ease < 1 and prev_idx > 0) and calc_y_map(prev_idx) or target_y

    local min_idx = math.max(1, cur - above_n - (ease < 1 and 1 or 0))
    local max_idx = math.min(#osd_entries, cur + below_n + (ease < 1 and 1 or 0))

    local ass_lines = {}

    -- 柔和羽化暗底托：在亮色/白底封面上也能稳住文字对比度与通透感
    if o.bg_dim then
        local top_y = (target_y[min_idx] or anchor_y) - 110
        local bot_y = (target_y[max_idx] or anchor_y) + 110
        top_y = math.max(0, math.floor(top_y))
        bot_y = math.min(overlay.res_y, math.floor(bot_y))
        local scrim = string.format(
            "{\\an7\\pos(0,0)\\bord0\\shad0\\1c&H000000&\\1a&HA4&\\blur60\\p1}m -80 %d l 2000 %d 2000 %d -80 %d{\\p0}",
            top_y, top_y, bot_y, bot_y
        )
        table.insert(ass_lines, scrim)
    end

    local c_sung  = rgb_to_ass(active_theme.sung[1], active_theme.sung[2], active_theme.sung[3])
    local c_ctx   = rgb_to_ass(active_theme.ctx[1], active_theme.ctx[2], active_theme.ctx[3])
    local c_trans = rgb_to_ass(active_theme.trans[1], active_theme.trans[2], active_theme.trans[3])

    for idx = min_idx, max_idx do
        local entry  = osd_entries[idx]
        local off_to = idx - cur
        local sc_to, a_main_to, a_tr_to = get_slot_style(off_to)
        if off_to < -above_n or off_to > below_n then
            a_main_to, a_tr_to = 0xFF, 0xFF
        end

        local y, sc, a_main, a_tr
        if ease < 1 and prev_idx > 0 then
            local off_from = idx - prev_idx
            local sc_from, a_main_from, a_tr_from = get_slot_style(off_from)
            if off_from < -above_n or off_from > below_n then
                a_main_from, a_tr_from = 0xFF, 0xFF
            end
            local y1 = from_y[idx] or (off_from < 0 and (anchor_y - 260) or (anchor_y + 260))
            local y2 = target_y[idx] or (off_to < 0 and (anchor_y - 260) or (anchor_y + 260))
            y      = lerp(y1, y2, ease)
            sc     = lerp(sc_from, sc_to, ease)
            a_main = math.floor(lerp(a_main_from, a_main_to, ease) + 0.5)
            a_tr   = math.floor(lerp(a_tr_from, a_tr_to, ease) + 0.5)
        else
            y, sc, a_main, a_tr = target_y[idx], sc_to, a_main_to, a_tr_to
        end

        if a_main < 0xF8 and y then
            local fs_main  = math.floor(o.font_size * sc + 0.5)
            local fs_trans = math.floor(fs_main * 0.62 + 0.5)
            local bord     = string.format("%.2f", 1.20 * sc)
            local shad     = string.format("%.2f", 1.50 * sc)
            local bold     = (idx == cur) and 1 or 0

            local y_main = entry.trans and (y - fs_trans * 0.52) or y
            local y_tr   = y + fs_main * 0.56

            local main_body
            if idx == cur and entry.units then
                main_body = build_smooth_karaoke_body(entry, t, a_main)
            else
                local col = (idx == cur) and c_sung or c_ctx
                main_body = string.format("{\\1c%s\\1a&H%02X&}%s", col, a_main, ass_escape(entry.main))
            end

            local outline_a = math.min(0xFF, math.floor(lerp(0x55, 0xFF, a_main / 255) + 0.5))
            local shadow_a  = math.min(0xFF, math.floor(lerp(0x78, 0xFF, a_main / 255) + 0.5))
            local prefix_main = string.format(
                "{\\an5\\pos(%.1f,%.1f)\\fn%s\\fs%d\\b%d\\3c&H000000&\\4c&H000000&\\3a&H%02X&\\4a&H%02X&\\bord%s\\shad%s\\blur0.6}",
                anchor_x, y_main, o.font_name, fs_main, bold, outline_a, shadow_a, bord, shad
            )
            table.insert(ass_lines, prefix_main .. main_body)

            if entry.trans and a_tr < 0xF8 then
                local prefix_tr = string.format(
                    "{\\an5\\pos(%.1f,%.1f)\\fn%s\\fs%d\\b0\\1c%s\\1a&H%02X&\\3c&H000000&\\4c&H000000&\\3a&H%02X&\\4a&H%02X&\\bord%.2f\\shad%.2f\\blur0.5}",
                    anchor_x, y_tr, o.font_name, fs_trans, c_trans, a_tr,
                    math.min(0xFF, outline_a + 0x15), math.min(0xFF, shadow_a + 0x15),
                    0.85 * sc, 1.0 * sc
                )
                table.insert(ass_lines, prefix_tr .. ass_escape(entry.trans))
            end
        end
    end

    if #ass_lines == 0 then
        overlay:remove()
    else
        overlay.data = table.concat(ass_lines, "\n")
        overlay:update()
    end
end

local function stop_anim_timer()
    if osd_anim_timer then
        osd_anim_timer:kill()
        osd_anim_timer = nil
    end
end

local function clear_osd_lyrics()
    stop_anim_timer()
    osd_active      = false
    osd_entries     = nil
    osd_cur_idx     = 0
    osd_last_k_draw = 0
    osd_anim_from   = 0
    overlay:remove()
end

local function on_time_update(_, t)
    if not osd_active or not osd_entries or not t then return end

    local new_idx = find_entry_index(osd_entries, t)
    if new_idx ~= osd_cur_idx then
        local prev_idx  = osd_cur_idx
        osd_cur_idx     = new_idx
        osd_last_k_draw = 0

        stop_anim_timer()
        if o.anim_duration > 0 and new_idx > 0 and prev_idx > 0
           and math.abs(new_idx - prev_idx) <= 3 then
            osd_anim_from  = prev_idx
            osd_anim_start = mp.get_time()
            render_osd_frame(t, 0, prev_idx)
            osd_anim_timer = mp.add_periodic_timer(0.033, function()
                local cur_t = mp.get_property_number("playback-time") or t
                local p = (mp.get_time() - osd_anim_start) / o.anim_duration
                if p >= 1 then
                    stop_anim_timer()
                    render_osd_frame(cur_t, 1, osd_anim_from)
                else
                    render_osd_frame(cur_t, ease_out_cubic(p), osd_anim_from)
                end
            end)
        else
            render_osd_frame(t, 1, 0)
        end
        return
    end

    if not osd_anim_timer and osd_cur_idx > 0 then
        local entry = osd_entries[osd_cur_idx]
        -- 全部单元已唱完（颜色不再变化）后停止重绘：真实 A2 数据下末单元
        -- 终点远早于行末，若继续按 0.035s 重建 overlay（含 blur60 scrim）是空转；
        -- char/syllable 近似下 last_t_next == end_time，t 到点即行末换行，早退无影响
        if entry.units and t < (entry.last_t_next or entry.end_time) then
            local now = mp.get_time()
            if now - osd_last_k_draw >= 0.035 then
                osd_last_k_draw = now
                render_osd_frame(t, 1, 0)
            end
        end
    end
end

-- ===== 传统 ASS / SRT 导出与回退渲染（供 embedded-lyrics-save 与 osd_mode=no 使用）=====

local function to_ass_time(sec)
    if sec < 0 then sec = 0 end
    local h  = math.floor(sec / 3600)
    local m  = math.floor((sec % 3600) / 60)
    local s  = math.floor(sec % 60)
    local cs = math.floor((sec % 1) * 100 + 0.5)
    if cs >= 100 then cs = 99 end
    return string.format("%d:%02d:%02d.%02d", h, m, s, cs)
end

local function build_karaoke_text(units, end_t)
    local parts = {}
    for i, u in ipairs(units) do
        local nt  = (i < #units) and units[i+1].t or end_t
        local dur = math.max(nt - u.t, 0)
        local kf  = math.floor(dur * 100)
        if kf > 0 then
            table.insert(parts, string.format("{\\kf%d}%s", kf, u.text))
        else
            table.insert(parts, u.text)
        end
    end
    return table.concat(parts)
end

local function with_fad(text)
    if o.fade_duration and o.fade_duration > 0 then
        local ms = math.floor(o.fade_duration * 1000)
        return string.format("{\\fad(%d,%d)}%s", ms, ms, text)
    end
    return text
end

local function build_ass(entries)
    entries = merge_adjacent_bilingual(entries)
    local swap = detect_swap(entries)

    local has_syls = false
    for _, e in ipairs(entries) do
        if e.syls then has_syls = true break end
    end
    local karaoke_on = has_syls or (o.karaoke_approx ~= "off")

    local function context_text(entry)
        if #entry.lines == 1 then return entry.lines[1] end
        if karaoke_on then return entry.lines[orig_line_idx(entry, karaoke_on)] end
        return swap and entry.lines[2] or entry.lines[1]
    end

    local lines      = {}
    local fs         = o.font_size
    local fs_trans   = math.floor(fs * 0.62 + 0.5)
    local fs_ctx     = math.floor(fs * 0.56 + 0.5)
    local mv_next    = math.floor(fs * 0.45 + 0.5)
    local mv_trans   = math.floor(fs * 1.45 + 0.5)
    local mv_default = math.floor(fs * 2.15 + 0.5)
    local mv_prev    = math.floor(fs * 3.55 + 0.5)

    local c_sung   = rgb_to_ass(active_theme.sung[1], active_theme.sung[2], active_theme.sung[3])
    local c_unsung = rgb_to_ass(active_theme.unsung[1], active_theme.unsung[2], active_theme.unsung[3])
    local c_trans  = rgb_to_ass(active_theme.trans[1], active_theme.trans[2], active_theme.trans[3])

    table.insert(lines, "[Script Info]")
    table.insert(lines, "Title: Embedded Lyrics")
    table.insert(lines, "ScriptType: v4.00+")
    table.insert(lines, "PlayResX: 1920")
    table.insert(lines, "PlayResY: 1080")
    table.insert(lines, "WrapStyle: 0")
    table.insert(lines, "")
    table.insert(lines, "[V4+ Styles]")
    table.insert(lines, "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding")
    table.insert(lines, string.format(
        "Style: Default,%s,%d,%s,%s,&H50000000,&H80000000,1,0,0,0,100,100,0,0,1,1.6,1.2,2,5,5,%d,-1",
        o.font_name, fs, c_sung, c_unsung, mv_default
    ))
    table.insert(lines, string.format(
        "Style: Trans,%s,%d,%s,&HF0000000,&H60000000,&H80000000,0,0,0,0,100,100,0,0,1,1.0,1.0,2,5,5,%d,-1",
        o.font_name, fs_trans, c_trans, mv_trans
    ))
    table.insert(lines, string.format(
        "Style: Ctx,%s,%d,&H45FFFFFF,&H45FFFFFF,&H70101010,&H00000000,0,0,0,0,100,100,0,0,1,1.0,0.8,2,5,5,%d,-1",
        o.font_name, fs_ctx, mv_prev
    ))
    table.insert(lines, "")
    table.insert(lines, "[Events]")
    table.insert(lines, "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text")

    for i, entry in ipairs(entries) do
        local end_time
        if i < #entries then end_time = entries[i+1].time
        else end_time = entry.time + 5 end
        if end_time <= entry.time then end_time = entry.time + 0.5 end
        if end_time - entry.time > o.max_line_duration then
            end_time = entry.time + o.max_line_duration
        end

        local start_str = to_ass_time(entry.time)
        local end_str   = to_ass_time(end_time)
        local lns       = entry.lines

        if o.show_context_lines and #entries > 1 then
            if i > 1 then
                table.insert(lines, string.format(
                    "Dialogue: 2,%s,%s,Ctx,,0,0,%d,,%s",
                    start_str, end_str, mv_prev, with_fad(context_text(entries[i-1]))))
            end
            if i < #entries then
                table.insert(lines, string.format(
                    "Dialogue: 2,%s,%s,Ctx,,0,0,%d,,%s",
                    start_str, end_str, mv_next, with_fad(context_text(entries[i+1]))))
            end
        end

        if #lns == 1 then
            local units = entry.syls and entry.syls[1] or approx_units(lns[1], entry.time, end_time)
            local text  = units and build_karaoke_text(units, end_time) or lns[1]
            table.insert(lines, string.format(
                "Dialogue: 0,%s,%s,Default,,0,0,0,,%s",
                start_str, end_str, with_fad(text)
            ))
        elseif #lns >= 2 then
            local raw1 = lns[1]:match("^%s*(.-)%s*$")
            local raw2 = lns[2]:match("^%s*(.-)%s*$")
            local up, dn, up_syls
            if karaoke_on then
                local oi = orig_line_idx(entry, karaoke_on)
                if oi == 2 then up, dn = raw2, raw1 else up, dn = raw1, raw2 end
                up_syls = entry.syls and entry.syls[oi] or nil
            else
                up = swap and raw2 or raw1
                dn = swap and raw1 or raw2
            end

            if is_identical(up, dn) then
                local units = up_syls or approx_units(up, entry.time, end_time)
                local text  = units and build_karaoke_text(units, end_time) or up
                table.insert(lines, string.format(
                    "Dialogue: 0,%s,%s,Default,,0,0,0,,%s",
                    start_str, end_str, with_fad(text)
                ))
            else
                local units   = up_syls or approx_units(up, entry.time, end_time)
                local up_text = units and build_karaoke_text(units, end_time) or up
                table.insert(lines, string.format(
                    "Dialogue: 0,%s,%s,Default,,0,0,0,,%s",
                    start_str, end_str, with_fad(up_text)
                ))
                table.insert(lines, string.format(
                    "Dialogue: 1,%s,%s,Trans,,0,0,0,,%s",
                    start_str, end_str, with_fad(dn)
                ))
            end
        end
    end

    return table.concat(lines, "\n") .. "\n"
end

local function plain_lyrics_to_entries(text, total_dur)
    local lines = {}
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
        line = line:match("^%s*(.-)%s*$")
        if line ~= "" then table.insert(lines, line) end
    end
    if #lines == 0 then return nil end
    local lead, tail = 0.5, 2.0
    local step = 3
    if total_dur and total_dur > lead + tail + #lines * 1.5 then
        step = (total_dur - lead - tail) / #lines
    end
    local entries = {}
    for i, line in ipairs(lines) do
        table.insert(entries, {
            time  = lead + (i - 1) * step,
            lines = { line },
        })
    end
    return entries, step
end

local function lyrics_to_srt(text, total_dur)
    local entries, step = plain_lyrics_to_entries(text, total_dur)
    if not entries then return nil end
    local srt = {}
    for i, e in ipairs(entries) do
        local s = e.time
        local en = s + step
        local function fmt(sec)
            local ms = math.floor((sec % 1) * 1000 + 0.5)
            if ms >= 1000 then ms = 999 end
            local t = math.floor(sec)
            return string.format("%02d:%02d:%02d,%03d",
                math.floor(t / 3600), math.floor((t % 3600) / 60), t % 60, ms)
        end
        table.insert(srt, tostring(i))
        table.insert(srt, fmt(s) .. " --> " .. fmt(en))
        table.insert(srt, e.lines[1])
        table.insert(srt, "")
    end
    return table.concat(srt, "\n")
end

local function load_subtitle_mem(content, title)
    local count_before = mp.get_property_number("track-list/count") or 0
    mp.commandv("sub-add", "memory://" .. content, "select", title, "und")
    local count_after = mp.get_property_number("track-list/count") or 0
    for idx = count_before, count_after - 1 do
        local sid = mp.get_property_number("track-list/" .. idx .. "/id")
        if sid then
            loaded_sub_id = sid
            break
        end
    end
end

-- ===== 核心加载函数 =====
local function load_lyrics(path, interactive)
    clear_osd_lyrics()
    current_ass_content = nil
    loaded_sub_id       = nil

    local lyrics = extract_lyrics_via_ffmetadata(path)
    if not lyrics or #lyrics <= 5 then
        mp.msg.info("未找到内嵌歌词")
        if interactive then
            mp.osd_message("♪ 未找到内嵌歌词", 3)
        end
        return
    end

    if has_lrc_timestamps(lyrics) then
        local entries = parse_lrc(lyrics)
        if entries and #entries > 0 then
            current_ass_content = build_ass(entries)
            if o.osd_mode then
                osd_entries, osd_karaoke_on, osd_swap = prepare_osd_entries(entries)
                osd_active = true
                local t = mp.get_property_number("playback-time") or 0
                on_time_update(nil, t)
            else
                load_subtitle_mem(current_ass_content, "内嵌歌词")
            end
            if interactive or o.show_load_osd then
                mp.osd_message("♪ 已加载内嵌歌词", 3)
            end
        end
    else
        local dur = mp.get_property_number("duration")
        if o.osd_mode then
            local entries = plain_lyrics_to_entries(lyrics, dur)
            if entries and #entries > 0 then
                osd_entries, osd_karaoke_on, osd_swap = prepare_osd_entries(entries)
                osd_active = true
                local t = mp.get_property_number("playback-time") or 0
                on_time_update(nil, t)
                if interactive or o.show_load_osd then
                    mp.osd_message("♪ 已加载内嵌歌词（纯文本，按歌曲时长均分展示）", 4)
                end
            end
        else
            local srt = lyrics_to_srt(lyrics, dur)
            if srt then
                load_subtitle_mem(srt, "内嵌歌词")
                if interactive or o.show_load_osd then
                    mp.osd_message("♪ 已加载内嵌歌词（纯文本，按歌曲时长均分展示）", 4)
                end
            end
        end
    end
end

-- ===== 事件与脚本消息 =====
mp.observe_property("playback-time", "number", on_time_update)

mp.register_event("file-loaded", function()
    clear_osd_lyrics()
    current_ass_content = nil
    current_audio_path  = nil
    loaded_sub_id       = nil
    if not o.enabled then return end
    local path = mp.get_property("path")
    if is_audio(path) then
        current_audio_path = path
        load_lyrics(path, false)
    end
end)

mp.register_event("end-file", function()
    clear_osd_lyrics()
end)

mp.register_script_message("embedded-lyrics-toggle", function()
    o.enabled = not o.enabled
    if o.enabled then
        mp.osd_message("♪ 内嵌歌词：已启用", 3)
        local path = mp.get_property("path")
        if path and is_audio(path) then
            current_audio_path = path
            load_lyrics(path, true)
        end
    else
        mp.osd_message("♪ 内嵌歌词：已禁用", 3)
        clear_osd_lyrics()
        if loaded_sub_id then
            mp.commandv("sub-remove", loaded_sub_id)
            loaded_sub_id = nil
        end
    end
end)

mp.register_script_message("embedded-lyrics-save", function()
    if not current_ass_content or not current_audio_path then
        mp.osd_message("♪ 当前没有可保存的 ASS 歌词", 3)
        return
    end
    local save_path = current_audio_path:gsub("%.[^%.]+$", "") .. "_lyrics.ass"
    local f = io.open(save_path, "w")
    if not f then
        mp.osd_message("♪ 保存失败（无写入权限？）", 3)
        return
    end
    f:write(current_ass_content)
    f:close()
    mp.osd_message("♪ 歌词已保存：" .. save_path, 4)
    mp.msg.info("已保存 ASS 歌词字幕到: " .. save_path)
end)