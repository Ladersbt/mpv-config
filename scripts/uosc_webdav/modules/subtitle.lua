-- modules/subtitle.lua — 字幕匹配与自动挂载
-- 支持同目录平级字幕 + 子文件夹扫描（sub, subs, subtitle, subtitles, 字幕, 外挂字幕 等）

local msg = require 'mp.msg'
local options = require "modules.options"
local utils = require "modules.utils"

local M = {}

local state = nil

function M.init(s)
    state = s
end

-- ======== 平级字幕匹配（来自 cached_dir_items） ========

--- 从 state.cached_dir_items 中选出与视频同名的字幕文件。
--- 返回按 slang 优先级排序的 item 列表。
local function match_sidecar_subs(video_name)
    local vstem = video_name:match("^(.+)%.[^%.]+$") or video_name
    if vstem == "" then return {} end

    local matched = {}
    local vstem_lower = vstem:lower()
    for _, item in ipairs(state.cached_dir_items) do
        if item.is_sub then
            local sstem = (item.name:match("^(.+)%.[^%.]+$") or item.name):lower()
            local start_pos = sstem:find(vstem_lower, 1, true)
            if start_pos then
                local next_char = sstem:sub(start_pos + #vstem_lower, start_pos + #vstem_lower)
                if next_char == "" or not next_char:match("%d") then
                    table.insert(matched, item)
                end
            end
        end
    end
    return matched
end

local function sort_by_slang(items)
    table.sort(items, function(a, b)
        return utils.slang_priority(a.name, options.slang) < utils.slang_priority(b.name, options.slang)
    end)
end

local function mount_subs(items)
    for i, item in ipairs(items) do
        local flag = (i == 1) and "select" or "auto"
        mp.commandv("sub-add", item.play_url, flag, item.name)
    end
    if #items > 0 then
        msg.info(string.format("视频已挂载 %d 条外挂字幕", #items))
    end
end

-- ======== 手动挂载（菜单「挂载」按钮入口） ========

--- 从菜单手动挂载单个字幕文件并选中（条目「挂载」按钮入口，main.lua mount_sub 分支调用）。
--- `cached` 标志：同一 URL 已添加过则直接选中已有轨，不叠加重复轨——重复点击、
--- 或该字幕已被本模块 attach_subs_for 自动挂载过，两种场景都命中此去重，
--- 与自动挂载路径天然互认（同一 play_url 形态，见 browse.lua 的 auth_prefix 拼接）。
--- track-list 预查（track-list/N/external-filename）只为 OSD 措辞分流（区分「新挂载」与
--- 「选中已有」），不是去重手段——去重完全由 sub-add cached 原生保证。
--- mpv 对 http URL 轨返回的 external-filename 就是 play_url 原文（带凭据形态，
--- 与比对值同形态），预查必然命中，「选中已有」措辞分流成立。
function M.mount_single_sub(play_url, name)
    local already = false
    local count = mp.get_property_number("track-list/count") or 0
    for i = 0, count - 1 do
        if mp.get_property(string.format("track-list/%d/external-filename", i)) == play_url then
            already = true
            break
        end
    end
    mp.commandv("sub-add", play_url, "cached", name)
    if already then
        mp.osd_message("ℹ️ 已选中已有字幕轨：" .. name, 2)
    else
        mp.osd_message("✅ 字幕已挂载：" .. name, 3)
    end
    msg.info((already and "选中已有字幕轨: " or "挂载字幕: ") .. name)
end

-- ======== 字幕文件夹扫描（通过 curl PROPFIND，异步） ========

--- 从完整 URL 反解服务器上下文（protocol/domain/凭据）。
--- 字幕扫描由 file-loaded 触发，此时 play_url 已带 browse 期写入的凭据快照；
--- 按 URL 反查比读 state.current_server 可靠——播放旧服务器文件时
--- （播放列表残留）即使已切服务器，字幕请求仍用对凭据。
--- 按「服务器根 URL 前缀」匹配（srv.url 带尾斜杠，folder_url 必然以它开头），
--- 命中多台时取最长前缀——同 host:port 不同根（/dav/A/ vs /dav/B/）不会串。
local function ctx_from_url(url)
    local protocol, domain = url:match("^(https?://)([^/]+)")
    if not protocol or not domain then return nil end
    local best_ctx, best_srv, best_len = nil, nil, 0
    for _, srv in ipairs(state.servers or {}) do
        local ctx = options.server_ctx(srv)
        if ctx then
            -- match_url 带尾斜杠（缺则补），folder_url 若属于这台必然以它为前缀
            local prefix = ctx.match_url
            if url:sub(1, #prefix) == prefix and #prefix > best_len then
                best_ctx, best_srv, best_len = ctx, srv, #prefix
            end
        end
    end
    if best_ctx then return best_ctx, best_srv end
    -- 列表里找不到（URL 不属于任何已知服务器根）：无凭据的裸 ctx，公开目录仍可用
    return { protocol = protocol, domain = domain, auth_prefix = protocol .. domain }, nil
end

--- 解析 PROPFIND 响应，返回字幕文件列表（同步纯解析，不发请求）。
--- @param ok boolean command_native_async 回调的 ok
--- @param res table|nil subprocess 结果
--- @param folder_url string 字幕文件夹的完整 WebDAV URL
--- @return table { name, play_url, file_url }[]
local function parse_sub_props(ok, res, folder_url)
    if not ok or not res or res.status ~= 0 then return {} end

    local body, http_code_str = res.stdout:match("^(.*)\n---HTTP_CODE---(%d+)$")
    if not body then
        body = res.stdout
        http_code_str = "0"
    end
    local http_code = tonumber(http_code_str) or 0
    if http_code ~= 207 then return {} end

    local ctx = ctx_from_url(folder_url)
    if not ctx then return {} end

    local folder_path_decoded = utils.url_decode(folder_url:match("https?://[^/]+(/.*)") or "/")
    local norm_folder = folder_path_decoded:gsub("/$", "")

    local subs = {}
    for block in body:gmatch("<[Dd]:[Rr]esponse>(.-)</[Dd]:[Rr]esponse>") do
        local raw_href = block:match("<[Dd]:[Hh]ref>([^<]+)</[Dd]:[Hh]ref>")
        if not raw_href then goto continue end

        if raw_href:match("^https?://") then
            raw_href = raw_href:match("https?://[^/]+(/.*)")
        end

        -- 解码 XML 实体（&amp; → & 等），与 browse.lua 保持一致
        raw_href = utils.xml_decode(raw_href)
        local decoded_href = utils.url_decode(raw_href)
        local norm_decoded = decoded_href:gsub("/$", "")

        -- 跳过文件夹自身
        if norm_decoded == norm_folder then goto continue end
        -- 跳过子文件夹（只取平级文件）
        if raw_href:sub(-1) == "/" then goto continue end

        local name = decoded_href:match("([^/]+)$") or ""
        local ext = name:match("%.([^%.]+)$")
        if ext and options.sub_exts[ext:lower()] then
            table.insert(subs, {
                name     = name,
                play_url = ctx.auth_prefix .. raw_href,
                file_url = ctx.protocol .. ctx.domain .. raw_href,
            })
        end

        ::continue::
    end

    return subs
end

--- 异步扫描单个字幕文件夹，完成后 callback(subs)。
--- 不阻塞 file-loaded：视频先播，字幕扫描结果晚到再挂载。
local function scan_sub_folder_async(folder_url, callback)
    -- 凭据随 URL 走（见 ctx_from_url 注释），不读 state.current_server
    local ctx, srv = ctx_from_url(folder_url)
    if not ctx then
        callback({})
        return
    end
    local args = {
        "curl", "-s",
        "--connect-timeout", "5",
        "-w", "\n---HTTP_CODE---%{http_code}",
        "-X", "PROPFIND",
    }
    -- 反查不到服务器（URL 不属于任何已知根）、或反查到的那台本来就没有凭据时，
    -- 都不附 -u——空凭据（":"）等于匿名，发不发认证头行为一样，但显式省略更干净。
    --
    -- 凭据取 ctx.user/pass 而不是 srv.user/pass：
    -- 老配置可能把凭据写在 url 里（http://user:pass@host/）而 user/pass
    -- 字段留空，此时 folder_url 是用 ctx.domain（已剥净）拼的；若仍读 srv 字段会拿到
    -- 空串 → 匿名 → 字幕 PROPFIND 401 → parse_sub_props 判 http_code ~= 207 直接返回空
    -- → 用户看到「字幕文件夹在但扫不出字幕」，且无任何报错或日志提示。
    if srv and (ctx.user ~= "" or ctx.pass ~= "") then
        table.insert(args, "-u")
        table.insert(args, ctx.user .. ":" .. ctx.pass)
    end
    table.insert(args, "-H")
    table.insert(args, "Depth: 1")
    table.insert(args, "--max-time")
    table.insert(args, "10")
    table.insert(args, folder_url)

    mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = args
    }, function(ok, res)
        callback(parse_sub_props(ok, res, folder_url))
    end)
end

--- 挂载前确认播放的仍是发起扫描时的那个文件：
--- 异步扫描期间用户可能已切集，迟到的结果挂到新文件上会张冠李戴。
local function mount_if_still_current(video_play_url, items)
    if (mp.get_property("path") or "") ~= video_play_url then
        msg.verbose("字幕扫描回调到达时已换文件，丢弃")
        return
    end
    mount_subs(items)
end

--- 在当前目录的 cached_dir_items 中查找字幕文件夹，并行扫描，全部返回后挂载。
--- @param video_name string 视频文件名（含扩展名）
--- @param video_play_url string 发起时的视频 play_url，用于换集守卫
function M.attach_subs_from_folders(video_name, video_play_url)
    local vstem = video_name:match("^(.+)%.[^%.]+$") or video_name
    if vstem == "" then return end
    local vstem_lower = vstem:lower()

    local folders = {}
    for _, item in ipairs(state.cached_dir_items) do
        if item.is_dir then
            local dir_lower = item.name:lower()
            for _, dir_name in ipairs(options.sub_dir_names) do
                if dir_lower == dir_name then
                    table.insert(folders, item)
                    break
                end
            end
        end
    end
    if #folders == 0 then return end

    -- 并行发起所有字幕文件夹的 PROPFIND，计数器等全部返回再统一排序挂载
    local matched_subs = {}
    local pending = #folders
    local any_scanned = false

    for _, folder in ipairs(folders) do
        scan_sub_folder_async(folder.url, function(subs)
            if #subs > 0 then any_scanned = true end
            for _, sub in ipairs(subs) do
                local sstem = (sub.name:match("^(.+)%.[^%.]+$") or sub.name):lower()
                local start_pos = sstem:find(vstem_lower, 1, true)
                if start_pos then
                    local next_char = sstem:sub(start_pos + #vstem_lower, start_pos + #vstem_lower)
                    if next_char == "" or not next_char:match("%d") then
                        table.insert(matched_subs, sub)
                    end
                end
            end

            pending = pending - 1
            if pending == 0 then
                if #matched_subs == 0 then
                    if any_scanned then
                        msg.verbose("字幕文件夹存在但未找到匹配视频的字幕文件")
                    end
                    return
                end
                sort_by_slang(matched_subs)
                mount_if_still_current(video_play_url, matched_subs)
            end
        end)
    end
end

-- ======== 统一入口 ========

--- 从平级文件和字幕文件夹中自动挂载外挂字幕。
--- @param video_play_url string 视频的 play_url（含 auth_prefix）
function M.attach_subs_for(video_play_url)
    local vname = video_play_url:match("([^/?#]+)%??[^/]*$") or ""
    vname = utils.url_decode(vname)
    if vname == "" then return end

    -- 1) 平级字幕
    local sidecar = match_sidecar_subs(vname)
    if #sidecar > 0 then
        sort_by_slang(sidecar)
        mount_if_still_current(video_play_url, sidecar)
        -- 有平级字幕时不扫描文件夹（平级优先级更高）
        return
    end

    -- 2) 平级无匹配，尝试字幕文件夹
    M.attach_subs_from_folders(vname, video_play_url)
end

return M