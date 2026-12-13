-- modules/utils.lua — 工具函数

local M = {}

local collate = require "modules.collate"

function M.url_decode(str)
    str = string.gsub(str, "+", " ")
    str = string.gsub(str, "%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
    return str
end

--- 按字节对 URL userinfo（用户名 / 密码）做百分号编码：
--- 保留 RFC 3986 unreserved 字符 [A-Za-z0-9-._~]，其余字节（含 @ : # ? / % " 空格及非 ASCII）
--- 全部编码为 %XX，防止构造带凭据播放 URL 时截断路径或引发认证失败。
--- 对 nil / 非字符串 / 空串安全返回 ""。
function M.pct_encode_userinfo(s)
    if type(s) ~= "string" or s == "" then return "" end
    return (s:gsub("[^A-Za-z0-9%-%.%_%~]", function(c)
        return string.format("%%%02X", string.byte(c))
    end))
end

--- 严格按 RFC 3986 解码百分号序列 %XX，不将 '+' 视作空格。
--- 专用于从用户输入 URL 中提取内嵌 userinfo 时还原明文凭据（保护含 '+' 的密码），
--- 与面向表单/路径的 url_decode 严格区分。对 nil / 非字符串 / 空串安全返回 ""。
function M.pct_decode_raw(s)
    if type(s) ~= "string" or s == "" then return "" end
    return (s:gsub("%%(%x%x)", function(h)
        return string.char(tonumber(h, 16))
    end))
end

--- 剥离 http(s):// URL authority 中的 userinfo（按最后一个 '@' 切分，兼容账号/密码含 '@'），
--- 返回无凭据的规范 URL（保留 path 与 query/fragment 原文）。
--- 非 http(s)://、无主机名或 '@' 后无主机名时返回 nil。
function M.strip_url_userinfo(url)
    if type(url) ~= "string" or url == "" then return nil end
    local protocol, authority, rest = url:match("^(https?://)([^/?#]*)(.*)$")
    if not protocol or not authority or authority == "" then return nil end
    if authority:find("@", 1, true) then
        local hostport = authority:match("@([^@]+)$")
        if not hostport or hostport == "" then return nil end
        return protocol .. hostport .. rest
    end
    return url
end

--- 解析用户输入的完整 WebDAV URL（支持内嵌明文或百分号编码的 userinfo，且兼容邮箱账号含 '@'）。
--- 处理规则：
---   1. 剥离协议后，按首个 [/?#] 切出 authority 与 tail；
---   2. 若 authority 含 '@'，贪婪锚定最后一个 '@' 切分凭据与 hostport；
---   3. 凭据按首个 ':' 切分 raw_u / raw_p，分别经 pct_decode_raw 还原为明文 user / pass。
--- @return table|nil { protocol, hostport, tail, user, pass, had_userinfo }
--- @return string|nil 失败原因："invalid_url" | "missing_host"
function M.parse_webdav_input_url(raw_url)
    if type(raw_url) ~= "string" or raw_url == "" then
        return nil, "invalid_url"
    end
    local protocol, rest = raw_url:match("^(https?://)(.*)$")
    if not protocol or rest == "" then
        return nil, "invalid_url"
    end
    local authority, tail = rest:match("^([^/?#]*)(.*)$")
    local user, pass, had_userinfo = "", "", false
    local hostport = authority
    if authority:find("@", 1, true) then
        had_userinfo = true
        local creds, hp = authority:match("^(.*)@([^@]+)$")
        if not hp or hp == "" then
            return nil, "missing_host"
        end
        hostport = hp
        local raw_u, raw_p = creds:match("^([^:]*):(.*)$")
        if not raw_u then
            raw_u, raw_p = creds, ""
        end
        user = M.pct_decode_raw(raw_u)
        pass = M.pct_decode_raw(raw_p)
    end
    if not hostport or hostport == "" then
        return nil, "missing_host"
    end
    return {
        protocol = protocol,
        hostport = hostport,
        tail = tail,
        user = user,
        pass = pass,
        had_userinfo = had_userinfo,
    }
end

--- 解码 XML 实体，弥补 regex 解析 XML 时不会自动反转义的缺陷。
--- WebDAV 服务器（如 OpenList/AList，基于 Go golang.org/x/net/webdav）
--- 在 href 中使用原始字符（不做 URL 编码），仅依赖 XML 转义。
--- 例如目录名 "A&B" 在 XML 中写作 <D:href>/path/A&amp;B/</D:href>，
--- 若不解码 &amp;，构造的 URL 会包含字面 "&amp;"，导致服务器返回 404。
--- 支持：&amp; &lt; &gt; &quot; &apos; &#NN; &#xNN;
--- 注意必须单次扫描解码（gsub 一遍完成）：若分多次 gsub，前一遍的解码产物
--- 会被后一遍当成新实体再次解码（如 &amp;lt; 被过度解码为 <，正确结果应为字面 &lt;）。
local xml_entities = { amp = "&", lt = "<", gt = ">", quot = '"', apos = "'" }
function M.xml_decode(str)
    if not str then return str end
    return (str:gsub("&(#?[%w]+);", function(e)
        if e:sub(1, 1) == "#" then
            -- 数字实体 &#NN; / &#xNN;；值域限制在单字节（0-255），
            -- 越界保留原文避免 string.char 抛错中断解析循环
            local is_hex = e:sub(2, 2):lower() == "x"
            local v = tonumber(e:sub(is_hex and 3 or 2), is_hex and 16 or 10)
            if v and v <= 255 then return string.char(v) end
        elseif xml_entities[e] then
            return xml_entities[e]
        end
        return "&" .. e .. ";" -- 未知/越界实体保留原文
    end))
end

function M.format_size(bytes_str)
    local n = tonumber(bytes_str)
    if not n or n == 0 then return "" end
    if n >= 1073741824 then return string.format("%.1f GB", n / 1073741824)
    elseif n >= 1048576 then return string.format("%.1f MB", n / 1048576)
    elseif n >= 1024    then return string.format("%.1f KB", n / 1024)
    else return n .. " B" end
end

function M.copy_items(src)
    local dst = {}
    for i, item in ipairs(src or {}) do
        dst[i] = item
    end
    return dst
end

--- 名称比较（a 是否排在 b 前）：Windows 下与资源管理器一致（中文拼音、
--- 数字段按数值、英文大小写不敏感）；原生比较器不可用时回退纯 Lua 自然排序。
function M.natural_compare(a, b)
    if collate.available then
        return collate.compare(a, b) < 0
    end
    return M.natural_compare_lua(a, b)
end

--- 纯 Lua 自然排序：ASCII 大小写归一 + 文本/数字块交替比较。
--- collate 不可用时的回退实现。
function M.natural_compare_lua(a, b)
    local function split(s)
        local t = {}
        for text, num in s:lower():gmatch("(%D*)(%d*)") do
            if text ~= "" then table.insert(t, text) end
            if num  ~= "" then table.insert(t, tonumber(num)) end
        end
        return t
    end
    local ta, tb = split(a), split(b)
    for i = 1, math.max(#ta, #tb) do
        local va, vb = ta[i], tb[i]
        if va == nil then return true end
        if vb == nil then return false end
        if type(va) ~= type(vb) then return tostring(va) < tostring(vb) end
        if va ~= vb then return va < vb end
    end
    return false
end

function M.parse_lastmod(s, month_map)
    if not s or s == "" then return 0 end
    local day, mon, year, h, m = s:match("(%d+)%s+(%a+)%s+(%d+)%s+(%d+):(%d+):")
    if not day then return 0 end
    return (tonumber(year) or 0) * 100000000
         + (month_map[mon] or 0) * 1000000
         + tonumber(day) * 10000
         + tonumber(h) * 100
         + tonumber(m)
end

--- 将 WebDAV lastmod 格式化为简短时间显示，供 hint 使用。
--- 输入: "Thu, 15 Jun 2025 14:30:00 GMT"
--- 输出: "06-15 14:30"
function M.format_lastmod(s, month_map)
    if not s or s == "" then return "" end
    local day, mon, year, h, m = s:match("(%d+)%s+(%a+)%s+(%d+)%s+(%d+):(%d+):")
    if not day then return "" end
    local mon_num = month_map[mon]
    if not mon_num then return "" end
    return string.format("%04d/%02d/%02d %02d:%02d", tonumber(year), mon_num, tonumber(day), tonumber(h), tonumber(m))
end

function M.slang_match(tag, name)
    if tag:find("&", 1, true) then
        for part in tag:gmatch("[^&]+") do
            if not name:find(part, 1, true) then return false end
        end
        return true
    else
        return name:find(tag, 1, true) ~= nil
    end
end

function M.slang_priority(name, slang)
    local lower = name:lower()
    for i, tag in ipairs(slang) do
        if M.slang_match(tag, lower) then return i end
    end
    return #slang + 1
end

--- 判断候选附属文件（外挂音轨/字幕）是否与视频主干匹配。
--- @param vstem_lower string 视频去扩展名后的小写主干
--- @param candidate_name string 候选文件名（含扩展名）
--- @param strict_prefix boolean true=外挂音轨严格前缀+ASCII分隔符白名单；false=外挂字幕子串包含+前后非数字边界
function M.match_sidecar_stem(vstem_lower, candidate_name, strict_prefix)
    if type(vstem_lower) ~= "string" or vstem_lower == "" then return false end
    if type(candidate_name) ~= "string" or candidate_name == "" then return false end
    local sstem = (candidate_name:match("^(.+)%.[^%.]+$") or candidate_name):lower()
    if sstem == "" then return false end

    if strict_prefix then
        -- 音轨必须以视频主干开头，且紧随字节仅允许空串或纯 ASCII 分隔符白名单；
        -- 严禁使用 [^%w]，否则 UTF-8 汉字首字节会命中，导致「东.mkv」误挂「东京.flac」。
        if sstem:sub(1, #vstem_lower) ~= vstem_lower then return false end
        local next_char = sstem:sub(#vstem_lower + 1, #vstem_lower + 1)
        return next_char == "" or next_char:match("^[%.%_%-%s%[%(%~]") ~= nil
    end

    -- 字幕保留子串包含兼容（如带字幕组前缀），但前后均不能紧邻数字，防「1.mkv」误挂「11.ass/21.ass」
    local pos = 1
    while true do
        local start_pos = sstem:find(vstem_lower, pos, true)
        if not start_pos then return false end
        local prev_char = start_pos > 1 and sstem:sub(start_pos - 1, start_pos - 1) or ""
        local next_char = sstem:sub(start_pos + #vstem_lower, start_pos + #vstem_lower)
        local prev_ok = (prev_char == "" or not prev_char:match("%d"))
        local next_ok = (next_char == "" or not next_char:match("%d"))
        if prev_ok and next_ok then return true end
        pos = start_pos + 1
    end
end

--- 按 URL 前缀批量失效缓存表中的条目（如 dir_cache / sub_folder_cache）。
--- 先收集待删键再置 nil，避免遍历过程中变更表键引发异常。
function M.invalidate_prefix_cache(cache_tbl, prefix_url)
    if type(cache_tbl) ~= "table" or type(prefix_url) ~= "string" or prefix_url == "" then
        return
    end
    local plen = #prefix_url
    local to_delete = {}
    for k in pairs(cache_tbl) do
        if type(k) == "string" and k:sub(1, plen) == prefix_url then
            table.insert(to_delete, k)
        end
    end
    for _, k in ipairs(to_delete) do
        cache_tbl[k] = nil
    end
end

return M