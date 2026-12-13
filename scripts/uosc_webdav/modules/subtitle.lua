-- modules/subtitle.lua — 外挂字幕与外挂音轨匹配、目录缓存与自动/手动挂载
-- 支持同目录平级文件 + 子文件夹扫描（sub/subs/字幕、audio/audios/音轨 等）

local msg = require 'mp.msg'
local options = require "modules.options"
local utils = require "modules.utils"

local M = {}

local state = nil
-- 在途子目录扫描请求合并表：folder_url -> { callback1, callback2, ... }
-- 防止同一时刻重复 PROPFIND 同一目录（如 "外挂" 同时命中字幕目录与音轨目录）。
local in_flight_scans = {}

function M.init(s)
    state = s
end

-- ======== 轨道查询与挂载防重辅助 ========

--- 扫描当前 track-list 中指定类型的外挂轨道（external-filename 集合）及内封选中状态。
--- 注意：mpv 属性 track-list/N/external 与 selected 的字符串值为 "yes" / "no"。
local function collect_existing_external_tracks(track_type)
    local existing = {}
    local has_selected_internal = false
    local count = mp.get_property_number("track-list/count") or 0
    for i = 0, count - 1 do
        if mp.get_property(string.format("track-list/%d/type", i)) == track_type then
            local ext_file = mp.get_property(string.format("track-list/%d/external-filename", i))
            if ext_file and ext_file ~= "" then
                existing[ext_file] = true
            end
            if mp.get_property(string.format("track-list/%d/external", i)) ~= "yes"
               and mp.get_property(string.format("track-list/%d/selected", i)) == "yes" then
                has_selected_internal = true
            end
        end
    end
    return existing, has_selected_internal
end

local function sort_by_slang(items)
    table.sort(items, function(a, b)
        local pa = utils.slang_priority(a.name, options.slang)
        local pb = utils.slang_priority(b.name, options.slang)
        if pa ~= pb then return pa < pb end
        return utils.natural_compare(a.name, b.name)
    end)
end

local function is_commentary_track(name)
    local lower = name:lower()
    return lower:find("commentary", 1, true) ~= nil
        or lower:find("comment", 1, true) ~= nil
        or lower:find("评论", 1, true) ~= nil
        or lower:find("副音轨", 1, true) ~= nil
end

local function sort_audios(items)
    table.sort(items, function(a, b)
        local ca, cb = is_commentary_track(a.name), is_commentary_track(b.name)
        if ca ~= cb then return not ca end
        local pa = utils.slang_priority(a.name, options.alang)
        local pb = utils.slang_priority(b.name, options.alang)
        if pa ~= pb then return pa < pb end
        return utils.natural_compare(a.name, b.name)
    end)
end

local function mount_subs(items)
    if #items == 0 then return end
    local existing = collect_existing_external_tracks("sub")
    local added = 0
    for i, item in ipairs(items) do
        if i == 1 then
            -- 首选字幕用 cached：未挂载则加载并选中，已挂载则直接选中不叠轨
            mp.commandv("sub-add", item.play_url, "cached", item.name)
            if not existing[item.play_url] then
                existing[item.play_url] = true
                added = added + 1
            end
        elseif not existing[item.play_url] then
            mp.commandv("sub-add", item.play_url, "auto", item.name)
            existing[item.play_url] = true
            added = added + 1
        end
    end
    if added > 0 then
        msg.info(string.format("视频已挂载 %d 条外挂字幕", added))
    end
end

local function mount_audios(items)
    if #items == 0 then return end
    local existing, has_selected_internal = collect_existing_external_tracks("audio")
    local added = 0
    for i, item in ipairs(items) do
        if i == 1 then
            if is_commentary_track(item.name) and has_selected_internal then
                -- 已有选中的内封主音轨且首选外挂仅为评论/副音轨：以 auto 挂载备选，不抢主音轨
                if not existing[item.play_url] then
                    mp.commandv("audio-add", item.play_url, "auto", item.name)
                    existing[item.play_url] = true
                    added = added + 1
                end
            else
                -- 首选外挂音轨（或无内封音轨的分离式 BDrip）：必须用 cached 才能在 file-loaded 立即选中出声
                mp.commandv("audio-add", item.play_url, "cached", item.name)
                if not existing[item.play_url] then
                    existing[item.play_url] = true
                    added = added + 1
                end
            end
        elseif not existing[item.play_url] then
            mp.commandv("audio-add", item.play_url, "auto", item.name)
            existing[item.play_url] = true
            added = added + 1
        end
    end
    if added > 0 then
        msg.info(string.format("视频已挂载 %d 条外挂音轨", added))
    end
end

-- ======== 手动挂载（菜单点击 / 按钮入口） ========

--- 预查 track-list 只为 OSD 措辞分流（新挂载 / 选中已有）；去重由 cached 标志原生保证：
--- 同一 URL 已挂载过则直接选中已有轨，不叠加重复轨。
local function mount_single_track(track_type, add_cmd, already_label, new_label, play_url, name)
    local already = false
    local count = mp.get_property_number("track-list/count") or 0
    for i = 0, count - 1 do
        if mp.get_property(string.format("track-list/%d/type", i)) == track_type
           and mp.get_property(string.format("track-list/%d/external-filename", i)) == play_url then
            already = true
            break
        end
    end
    mp.commandv(add_cmd, play_url, "cached", name)
    if already then
        mp.osd_message("ℹ️ 已选中已有" .. already_label .. "：" .. name, 2)
    else
        mp.osd_message("✅ " .. new_label .. "已挂载：" .. name, 3)
    end
    msg.info((already and ("选中已有" .. already_label .. ": ") or ("挂载" .. new_label .. ": ")) .. name)
end

--- 从菜单手动挂载单个字幕文件并选中（条目主行点击 / 右侧「挂载」按钮共用入口）。
function M.mount_single_sub(play_url, name)
    mount_single_track("sub", "sub-add", "字幕轨", "字幕", play_url, name)
end

--- 从菜单手动挂载单个外挂音轨并选中（音频条目右侧「挂载音轨」按钮入口）。
function M.mount_single_audio(play_url, name)
    mount_single_track("audio", "audio-add", "音轨", "音轨", play_url, name)
end

-- ======== 子文件夹通用扫描（带 sub_folder_cache 与在途合并） ========

--- 从完整 URL 反解服务器上下文（protocol/domain/凭据）。
--- 按「服务器根 URL 最长前缀」匹配，同 host:port 不同根不串。
--- 不读 state.current_server 而按 URL 反查：播放旧服务器文件时（播放列表残留）
--- 即使已切服务器，字幕/音轨请求仍用对凭据。
local function ctx_from_url(url)
    local bare = utils.strip_url_userinfo(url) or url
    local protocol, domain = bare:match("^(https?://)([^/]+)")
    if not protocol or not domain then return nil end
    local best_ctx, best_srv, best_len = nil, nil, 0
    for _, srv in ipairs(state.servers or {}) do
        local ctx = options.server_ctx(srv)
        if ctx then
            local prefix = ctx.match_url
            if bare:sub(1, #prefix) == prefix and #prefix > best_len then
                best_ctx, best_srv, best_len = ctx, srv, #prefix
            end
        end
    end
    if best_ctx then return best_ctx, best_srv end
    -- 列表里找不到（URL 不属于任何已知服务器根）：无凭据的裸 ctx，公开目录仍可用
    return {
        protocol    = protocol,
        domain      = domain,
        has_auth    = false,
        user        = "",
        pass        = "",
        auth_prefix = protocol .. domain,
    }, nil
end

--- 解析子文件夹 PROPFIND 响应，返回与 dir_cache.items 文件项同构的媒体文件列表。
--- @return table items { is_dir = false, name, play_url, file_url, is_sub, is_audio }[]
--- @return boolean parse_ok 仅 HTTP 207 成功解析时为 true（用于决定是否写入 sub_folder_cache）
local function parse_folder_props(ok, res, folder_url)
    if not ok or not res or res.status ~= 0 then return {}, false end

    local body, http_code_str = res.stdout:match("^(.*)\n---HTTP_CODE---(%d+)$")
    if not body then
        body = res.stdout
        http_code_str = "0"
    end
    local http_code = tonumber(http_code_str) or 0
    if http_code ~= 207 then return {}, false end

    local ctx = ctx_from_url(folder_url)
    if not ctx then return {}, false end

    local folder_path_decoded = utils.url_decode(folder_url:match("https?://[^/]+(/.*)") or "/")
    local norm_folder = folder_path_decoded:gsub("/$", "")

    local items = {}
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

        -- 跳过文件夹自身与子文件夹（只取平级文件）
        if norm_decoded == norm_folder then goto continue end
        if raw_href:sub(-1) == "/" then goto continue end

        local name = decoded_href:match("([^/]+)$") or ""
        local ext = name:match("%.([^%.]+)$")
        local ext_lower = ext and ext:lower()
        local is_sub = ext_lower and options.sub_exts[ext_lower] or false
        local is_audio = ext_lower and options.audio_exts[ext_lower] or false
        if is_sub or is_audio then
            table.insert(items, {
                is_dir   = false,
                name     = name,
                play_url = ctx.auth_prefix .. raw_href,
                file_url = ctx.protocol .. ctx.domain .. raw_href,
                is_sub   = is_sub,
                is_audio = is_audio,
            })
        end

        ::continue::
    end

    return items, true
end

--- 异步扫描单个媒体子文件夹（字幕/音轨共用），支持 dir_cache / sub_folder_cache 复用与并发合并。
local function scan_media_folder_async(folder_url, callback)
    if state.dir_cache and state.dir_cache[folder_url] then
        callback(state.dir_cache[folder_url].items or {})
        return
    end
    if state.sub_folder_cache and state.sub_folder_cache[folder_url] then
        callback(state.sub_folder_cache[folder_url])
        return
    end
    if in_flight_scans[folder_url] then
        table.insert(in_flight_scans[folder_url], callback)
        return
    end

    local ctx, srv = ctx_from_url(folder_url)
    if not ctx then
        callback({})
        return
    end

    local waiters_ref = { callback }
    in_flight_scans[folder_url] = waiters_ref

    local args = {
        "curl", "-s",
        "--connect-timeout", "5",
        "-w", "\n---HTTP_CODE---%{http_code}",
        "-X", "PROPFIND",
    }
    -- 凭据取 ctx.user/pass 而不是 srv.user/pass：老配置可能把凭据写在 url 里
    -- 而 user/pass 字段留空，读 srv 字段会拿到空串 → 匿名 → PROPFIND 401，
    -- 表现为「字幕文件夹在但扫不出字幕」且无任何报错。
    if srv and ctx.has_auth then
        table.insert(args, "-u")
        table.insert(args, ctx.user .. ":" .. ctx.pass)
    end
    table.insert(args, "-H")
    table.insert(args, "Depth: 1")
    table.insert(args, "--max-time")
    table.insert(args, "10")
    table.insert(args, folder_url)

    local handle = mp.command_native_async({
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = args
    }, function(ok, res)
        -- 必须在唤醒等待队列之前先行摘除在途记录，防止回调内部重入或异常导致队列永久悬空
        if in_flight_scans[folder_url] ~= waiters_ref then return end
        in_flight_scans[folder_url] = nil

        local items, parse_ok = parse_folder_props(ok, res, folder_url)
        if parse_ok and state.sub_folder_cache then
            -- 仅在 HTTP 207 成功时缓存；失败不写负缓存，便于后续切集自愈重试
            state.sub_folder_cache[folder_url] = items
        end
        for _, cb in ipairs(waiters_ref) do
            cb(items)
        end
    end)

    if not handle then
        if in_flight_scans[folder_url] == waiters_ref then
            in_flight_scans[folder_url] = nil
        end
        for _, cb in ipairs(waiters_ref) do
            cb({})
        end
    end
end

--- 挂载前确认播放的仍是发起扫描时的那个文件，防异步扫描期间换集张冠李戴。
local function mount_if_still_current(video_play_url, items, mount_fn)
    if (mp.get_property("path") or "") ~= video_play_url then
        msg.verbose("媒体扫描回调到达时已换文件，丢弃")
        return
    end
    mount_fn(items)
end

local function find_matching_folders(dir_names)
    local folders = {}
    for _, item in ipairs(state.cached_dir_items) do
        if item.is_dir then
            local dir_lower = item.name:lower()
            for _, dir_name in ipairs(dir_names) do
                if dir_lower == dir_name then
                    table.insert(folders, item)
                    break
                end
            end
        end
    end
    return folders
end

--- 收集平级 + 匹配子文件夹中的外挂媒体（按 play_url 去重合并）。
--- 若不存在匹配子文件夹（#folders == 0），平级匹配结果立即同步回调，零额外延迟。
local function collect_matching_media(video_name, flag_field, strict_prefix, dir_names, on_done)
    local vstem = video_name:match("^(.+)%.[^%.]+$") or video_name
    if vstem == "" then return end
    local vstem_lower = vstem:lower()

    local merged = {}
    local seen_urls = {}
    local function add_if_match(item)
        if not item.is_dir and item[flag_field]
           and item.play_url and not seen_urls[item.play_url]
           and utils.match_sidecar_stem(vstem_lower, item.name, strict_prefix) then
            seen_urls[item.play_url] = true
            table.insert(merged, item)
        end
    end

    for _, item in ipairs(state.cached_dir_items) do
        add_if_match(item)
    end

    local folders = find_matching_folders(dir_names)
    if #folders == 0 then
        if #merged > 0 then
            on_done(merged)
        end
        return
    end

    local pending = #folders
    for _, folder in ipairs(folders) do
        scan_media_folder_async(folder.url, function(items)
            for _, item in ipairs(items) do
                add_if_match(item)
            end
            pending = pending - 1
            if pending == 0 and #merged > 0 then
                on_done(merged)
            end
        end)
    end
end

-- ======== 统一入口 ========

local function extract_decoded_filename(play_url)
    if type(play_url) ~= "string" or play_url == "" then return "" end
    local clean = play_url:match("^[^?#]*") or play_url
    local name = clean:match("([^/]+)$") or ""
    return utils.url_decode(name)
end

--- 从平级文件和字幕文件夹中合并扫描并自动挂载外挂字幕。
--- @param video_play_url string 视频的 play_url（含 auth_prefix）
function M.attach_subs_for(video_play_url)
    local vname = extract_decoded_filename(video_play_url)
    if vname == "" then return end

    collect_matching_media(vname, "is_sub", false, options.sub_dir_names, function(items)
        sort_by_slang(items)
        mount_if_still_current(video_play_url, items, mount_subs)
    end)
end

--- 从平级文件和音轨文件夹中合并扫描并自动挂载外挂音轨（支持分离式 BDrip .mka/.flac 等）。
--- 若当前正在播放的文件本身为音频文件（扩展名命中 audio_exts），立即退出防串轨。
--- @param video_play_url string 视频的 play_url（含 auth_prefix）
function M.attach_audios_for(video_play_url)
    local vname = extract_decoded_filename(video_play_url)
    if vname == "" then return end

    -- 纯音频自播守卫：直接听歌/听 ASMR 时绝不把同目录其他音轨挂到当前歌曲上
    local vext = vname:match("%.([^%.]+)$")
    if vext and options.audio_exts[vext:lower()] then
        return
    end

    collect_matching_media(vname, "is_audio", true, options.audio_dir_names, function(items)
        sort_audios(items)
        mount_if_still_current(video_play_url, items, mount_audios)
    end)
end

return M