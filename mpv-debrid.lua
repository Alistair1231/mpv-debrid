local mp = require("mp")
local msg = require("mp.msg")
local utils = require("mp.utils")
local options = require("mp.options")

local settings = {
  debrid_provider = "auto",
  debrid_provider_order = "alldebrid,realdebrid",
  alldebrid_token = "",
  realdebrid_token = "",
  prefer_streaming = true,
  poll_interval = 5,
  torrent_timeout = 3600,
  media_extensions = "mkv,mp4,avi,webm,mov,m4v,ts,m2ts,mpg,mpeg,wmv",
}

options.read_options(settings, "mpv-debrid")

local ad_base = "https://api.alldebrid.com"
local rd_base = "https://api.real-debrid.com/rest/1.0"

local resolving = false
local skip_paths = {}

math.randomseed(os.time())

local function osd(message, duration)
  mp.osd_message(message, duration or 3)
end

local function url_encode(value)
  return (tostring(value):gsub("([^%w%-._~])", function(c)
    return string.format("%%%02X", string.byte(c))
  end))
end

local function build_query(pairs)
  local parts = {}
  for _, pair in ipairs(pairs) do
    table.insert(parts, url_encode(pair[1]) .. "=" .. url_encode(pair[2]))
  end
  return table.concat(parts, "&")
end

local function run_curl(args)
  local result = utils.subprocess({ args = args, cancellable = false })
  if result.status ~= 0 then
    return nil, (result.stderr or "curl failed")
  end
  local body = result.stdout or ""
  local code = body:match("\nCURLSTATUS:(%d%d%d)%s*$")
  if code then
    body = body:gsub("\nCURLSTATUS:%d%d%d%s*$", "")
  end
  return { status = tonumber(code) or 0, body = body }
end

local function http_request(method, url, headers, data, timeout)
  local args = {
    "curl",
    "-sS",
    "-L",
    "-X",
    method,
    "--max-time",
    tostring(timeout or 30),
    "-w",
    "\nCURLSTATUS:%{http_code}",
  }

  if headers then
    for _, header in ipairs(headers) do
      table.insert(args, "-H")
      table.insert(args, header)
    end
  end

  if data then
    table.insert(args, "--data")
    table.insert(args, data)
  end

  table.insert(args, url)
  return run_curl(args)
end

local function http_request_binary(method, url, headers, file_path, timeout)
  local args = {
    "curl",
    "-sS",
    "-L",
    "-X",
    method,
    "--max-time",
    tostring(timeout or 60),
    "--data-binary",
    "@" .. file_path,
    "-w",
    "\nCURLSTATUS:%{http_code}",
  }

  if headers then
    for _, header in ipairs(headers) do
      table.insert(args, "-H")
      table.insert(args, header)
    end
  end

  table.insert(args, url)
  return run_curl(args)
end

local function http_request_form(method, url, headers, form_pairs, timeout)
  local args = {
    "curl",
    "-sS",
    "-L",
    "-X",
    method,
    "--max-time",
    tostring(timeout or 60),
    "-w",
    "\nCURLSTATUS:%{http_code}",
  }

  if headers then
    for _, header in ipairs(headers) do
      table.insert(args, "-H")
      table.insert(args, header)
    end
  end

  for _, pair in ipairs(form_pairs or {}) do
    table.insert(args, "-F")
    table.insert(args, pair)
  end

  table.insert(args, url)
  return run_curl(args)
end

local function parse_json(text)
  if not text or text == "" then
    return nil
  end
  return utils.parse_json(text)
end

local function html_unescape(value)
  if not value then
    return value
  end
  return value:gsub("&amp;", "&")
end

local function command_exists(name)
  local result = utils.subprocess({ args = { "which", name }, cancellable = false })
  return result.status == 0
end

local function sha1_hex(data)
  if type(data) ~= "string" or data == "" then
    return nil
  end

  local tmp_path = "/tmp/mpv-debrid-sha1-" .. tostring(os.time()) .. "-" .. tostring(math.random(1000, 9999))
  local file = io.open(tmp_path, "wb")
  if not file then
    return nil
  end
  file:write(data)
  file:close()

  local hash
  if command_exists("sha1sum") then
    local result = utils.subprocess({ args = { "sha1sum", tmp_path }, cancellable = false })
    if result.status == 0 and result.stdout then
      hash = result.stdout:match("^([a-fA-F0-9]+)")
    end
  end

  if not hash and command_exists("openssl") then
    local result = utils.subprocess({ args = { "openssl", "sha1", tmp_path }, cancellable = false })
    if result.status == 0 and result.stdout then
      hash = result.stdout:match("=%s*([a-fA-F0-9]+)")
    end
  end

  os.remove(tmp_path)
  if hash then
    return hash:lower()
  end
  return nil
end

local function bdecode(input)
  local index = 1

  local function parse_item()
    local char = input:sub(index, index)
    if char == "i" then
      index = index + 1
      local end_pos = input:find("e", index, true)
      local number = tonumber(input:sub(index, end_pos - 1))
      index = end_pos + 1
      return number
    elseif char == "l" then
      index = index + 1
      local list = {}
      while input:sub(index, index) ~= "e" do
        table.insert(list, parse_item())
      end
      index = index + 1
      return list
    elseif char == "d" then
      index = index + 1
      local dict = {}
      while input:sub(index, index) ~= "e" do
        local key = parse_item()
        dict[key] = parse_item()
      end
      index = index + 1
      return dict
    elseif char:match("%d") then
      local colon = input:find(":", index, true)
      local len = tonumber(input:sub(index, colon - 1))
      index = colon + 1
      local str = input:sub(index, index + len - 1)
      index = index + len
      return str
    end
    return nil
  end

  return parse_item()
end

local function bencode(value)
  local value_type = type(value)
  if value_type == "string" then
    return tostring(#value) .. ":" .. value
  elseif value_type == "number" then
    return "i" .. tostring(value) .. "e"
  elseif value_type == "table" then
    local is_array = (#value > 0)
    if is_array then
      local out = { "l" }
      for _, item in ipairs(value) do
        table.insert(out, bencode(item))
      end
      table.insert(out, "e")
      return table.concat(out, "")
    end
    local out = { "d" }
    local keys = {}
    for key in pairs(value) do
      table.insert(keys, key)
    end
    table.sort(keys)
    for _, key in ipairs(keys) do
      table.insert(out, bencode(key))
      table.insert(out, bencode(value[key]))
    end
    table.insert(out, "e")
    return table.concat(out, "")
  end
  return ""
end

local function torrent_info_hash(file_path)
  local file = io.open(file_path, "rb")
  if not file then
    return nil
  end
  local content = file:read("*all")
  file:close()
  if not content or content == "" then
    return nil
  end

  local data = bdecode(content)
  if not data or not data.info then
    return nil
  end
  local encoded = bencode(data.info)
  if type(encoded) ~= "string" or encoded == "" then
    return nil
  end
  local hash = sha1_hex(encoded)
  if hash then
    msg.info("Computed torrent info hash: " .. hash)
  end
  return hash
end

local function has_token(provider)
  if provider == "alldebrid" then
    return settings.alldebrid_token ~= ""
  elseif provider == "realdebrid" then
    return settings.realdebrid_token ~= ""
  end
  return false
end

local function is_http_url(path)
  return path and path:match("^https?://") ~= nil
end

local function is_magnet(path)
  return path and html_unescape(path):match("^magnet:") ~= nil
end

local function is_torrent_path(path)
  return path and path:match("%.torrent$") ~= nil
end

local function extract_btih(magnet)
  if not magnet then
    return nil
  end
  local decoded = html_unescape(magnet)
  local hash = decoded:match("btih:([A-Fa-f0-9]+)")
  if not hash then
    return nil
  end
  return hash:lower()
end

local function media_extension_set()
  if settings.media_extensions:lower() == "all" then
    return { all = true }
  end
  local set = {}
  for ext in settings.media_extensions:gmatch("[^,%s]+") do
    set[ext:lower()] = true
  end
  return set
end

local function is_media_file(path, ext_set)
  if ext_set.all then
    return true
  end
  local ext = path:match("%.([^.]+)$")
  if not ext then
    return false
  end
  return ext_set[ext:lower()] == true
end

local function download_torrent(url)
  local tmp_path = "/tmp/mpv-debrid-" .. tostring(os.time()) .. "-" .. tostring(math.random(1000, 9999)) .. ".torrent"
  local args = {
    "curl",
    "-sS",
    "-L",
    "-o",
    tmp_path,
    url,
  }
  local result = utils.subprocess({ args = args, cancellable = false })
  if result.status ~= 0 then
    return nil, "failed to download torrent"
  end
  return tmp_path
end

local function ad_request(method, path, headers, data, timeout)
  local hdrs = {}
  if headers then
    for _, header in ipairs(headers) do
      table.insert(hdrs, header)
    end
  end
  table.insert(hdrs, "Authorization: Bearer " .. settings.alldebrid_token)
  return http_request(method, ad_base .. path, hdrs, data, timeout)
end

local function rd_request(method, path, headers, data, timeout)
  local hdrs = {}
  if headers then
    for _, header in ipairs(headers) do
      table.insert(hdrs, header)
    end
  end
  table.insert(hdrs, "Authorization: Bearer " .. settings.realdebrid_token)
  return http_request(method, rd_base .. path, hdrs, data, timeout)
end

local function ad_upload_magnet(magnet)
  local params = build_query({ { "magnets[]", magnet } })
  local resp, err = ad_request("POST", "/v4.1/magnet/upload", { "Content-Type: application/x-www-form-urlencoded" }, params, 60)
  if not resp then
    return nil, err
  end
  local data = parse_json(resp.body)
  if not data or data.status ~= "success" then
    return nil, (data and data.error and data.error.message) or "alldebrid magnet upload failed"
  end
  return data.data and data.data.magnets and data.data.magnets[1]
end

local function ad_upload_torrent_file(file_path)
  local resp, err = http_request_form(
    "POST",
    ad_base .. "/v4.1/magnet/upload/file",
    { "Authorization: Bearer " .. settings.alldebrid_token },
    { "files[]=@" .. file_path },
    60
  )
  if not resp then
    return nil, err
  end
  local data = parse_json(resp.body)
  if not data or data.status ~= "success" then
    return nil, (data and data.error and data.error.message) or "alldebrid torrent upload failed"
  end
  return data.data and data.data.files and data.data.files[1]
end

local function ad_magnet_status(magnet_id)
  local params = build_query({ { "id", tostring(magnet_id) } })
  local resp, err = ad_request("POST", "/v4.1/magnet/status", { "Content-Type: application/x-www-form-urlencoded" }, params, 30)
  if not resp then
    return nil, err
  end
  local data = parse_json(resp.body)
  if not data or data.status ~= "success" then
    return nil, (data and data.error and data.error.message) or "alldebrid status failed"
  end
  local magnets = data.data and data.data.magnets
  if type(magnets) == "table" and magnets[1] then
    return magnets[1]
  end
  if type(magnets) == "table" then
    return magnets
  end
  return nil, "invalid alldebrid status response"
end

local function ad_magnet_files(magnet_id)
  local params = build_query({ { "id[]", tostring(magnet_id) } })
  local resp, err = ad_request("POST", "/v4.1/magnet/files", { "Content-Type: application/x-www-form-urlencoded" }, params, 30)
  if not resp then
    return nil, err
  end
  local data = parse_json(resp.body)
  if not data or data.status ~= "success" then
    return nil, (data and data.error and data.error.message) or "alldebrid files failed"
  end
  return data.data and data.data.magnets and data.data.magnets[1]
end

local function ad_unlock_link(link)
  local params = build_query({ { "link", link } })
  local resp, err = ad_request("POST", "/v4.1/link/unlock", { "Content-Type: application/x-www-form-urlencoded" }, params, 30)
  if not resp then
    return nil, err
  end
  local data = parse_json(resp.body)
  if not data or data.status ~= "success" then
    return nil, (data and data.error and data.error.message) or "alldebrid unlock failed"
  end
  return data.data
end

local function ad_streaming_link(stream_id, stream_token)
  local params = build_query({ { "id", stream_id }, { "stream", stream_token } })
  local resp, err = ad_request("POST", "/v4/link/streaming", { "Content-Type: application/x-www-form-urlencoded" }, params, 30)
  if not resp then
    return nil, err
  end
  local data = parse_json(resp.body)
  if not data or data.status ~= "success" then
    return nil, (data and data.error and data.error.message) or "alldebrid streaming failed"
  end
  return data.data
end

local function ad_delayed_link(delayed_id)
  local params = build_query({ { "id", tostring(delayed_id) } })
  local resp, err = ad_request("POST", "/v4/link/delayed", { "Content-Type: application/x-www-form-urlencoded" }, params, 30)
  if not resp then
    return nil, err
  end
  local data = parse_json(resp.body)
  if not data or data.status ~= "success" then
    return nil, (data and data.error and data.error.message) or "alldebrid delayed failed"
  end
  return data.data
end

local function rd_add_magnet(magnet)
  local params = build_query({ { "magnet", magnet } })
  local resp, err = rd_request("POST", "/torrents/addMagnet", { "Content-Type: application/x-www-form-urlencoded" }, params, 30)
  if not resp then
    return nil, err
  end
  if resp.status ~= 201 and resp.status ~= 200 then
    return nil, "realdebrid add magnet failed"
  end
  local data = parse_json(resp.body)
  return data and data.id
end

local function rd_add_torrent_file(file_path)
  local resp, err = http_request_binary(
    "PUT",
    rd_base .. "/torrents/addTorrent",
    { "Authorization: Bearer " .. settings.realdebrid_token, "Content-Type: application/octet-stream" },
    file_path,
    60
  )
  if not resp then
    return nil, err
  end
  if resp.status ~= 201 and resp.status ~= 200 then
    return nil, "realdebrid add torrent failed"
  end
  local data = parse_json(resp.body)
  return data and data.id
end

local function rd_torrent_info(torrent_id)
  local resp, err = rd_request("GET", "/torrents/info/" .. torrent_id, nil, nil, 30)
  if not resp then
    return nil, err
  end
  local data = parse_json(resp.body)
  if not data then
    return nil, "realdebrid info failed"
  end
  if data.error then
    return nil, data.error
  end
  return data
end

local function rd_select_files(torrent_id, files)
  local params = build_query({ { "files", files } })
  local resp, err = rd_request("POST", "/torrents/selectFiles/" .. torrent_id, { "Content-Type: application/x-www-form-urlencoded" }, params, 30)
  if not resp then
    return nil, err
  end
  return true
end

local function rd_unrestrict(link)
  local params = build_query({ { "link", link } })
  local resp, err = rd_request("POST", "/unrestrict/link", { "Content-Type: application/x-www-form-urlencoded" }, params, 30)
  if not resp then
    return nil, err
  end
  local data = parse_json(resp.body)
  if not data then
    return nil, "realdebrid unrestrict failed"
  end
  if data.error then
    return nil, data.error
  end
  return data
end

local function flatten_ad_files(files, parent, out)
  out = out or {}
  for _, file in ipairs(files or {}) do
    local name = parent and (parent .. "/" .. file.n) or file.n
    if file.l then
      table.insert(out, { path = name, link = file.l, size = file.s or 0 })
    elseif file.e then
      flatten_ad_files(file.e, name, out)
    end
  end
  return out
end

local function pick_media_files(files)
  local ext_set = media_extension_set()
  local media = {}
  for _, file in ipairs(files) do
    if is_media_file(file.path, ext_set) then
      table.insert(media, file)
    end
  end
  if #media > 0 then
    return media
  end
  return files
end

local function load_playlist(links)
  if #links == 0 then
    return
  end

  for _, link in ipairs(links) do
    skip_paths[link] = true
  end

  mp.commandv("loadfile", links[1], "replace")
  for i = 2, #links do
    mp.commandv("loadfile", links[i], "append")
  end
end

local function wait_sleep(seconds)
  mp.wait_event(seconds)
end

local function ad_wait_for_ready(magnet_id)
  local start_time = os.time()
  while true do
    if os.time() - start_time > settings.torrent_timeout then
      return nil, "alldebrid timeout"
    end
    local status, err = ad_magnet_status(magnet_id)
    if not status then
      return nil, err
    end
    local progress = status.processingPerc or 0
    osd("AllDebrid: downloading " .. tostring(progress) .. "%", settings.poll_interval)
    if status.statusCode == 4 or status.status == "Ready" then
      return status
    end
    if status.status == "Error" or status.status == "Dead" then
      return nil, "alldebrid download error"
    end
    wait_sleep(settings.poll_interval)
  end
end

local function rd_wait_for_ready(torrent_id)
  local start_time = os.time()
  while true do
    if os.time() - start_time > settings.torrent_timeout then
      return nil, "realdebrid timeout"
    end
    local info, err = rd_torrent_info(torrent_id)
    if not info then
      return nil, err
    end
    local progress = info.progress or 0
    local status = info.status or ""
    osd("RealDebrid: " .. status .. " " .. tostring(progress) .. "%", settings.poll_interval)
    if status == "downloaded" then
      return info
    end
    if status == "error" or status == "virus" or status == "dead" then
      return nil, "realdebrid download error"
    end
    wait_sleep(settings.poll_interval)
  end
end

local function resolve_ad_direct(link)
  local data, err = ad_unlock_link(link)
  if not data then
    return nil, err
  end
  if settings.prefer_streaming and data.streams and #data.streams > 0 then
    local stream_token = data.streams[1]
    local stream_data, stream_err = ad_streaming_link(data.id, stream_token)
    if stream_data then
      if stream_data.delayed then
        local delayed, delayed_err = ad_delayed_link(stream_data.delayed)
        if delayed and delayed.link then
          return delayed.link
        end
        return nil, delayed_err
      end
      if stream_data.link then
        return stream_data.link
      end
    end
    msg.warn("AllDebrid streaming failed: " .. tostring(stream_err))
  end
  if data.delayed then
    local delayed, delayed_err = ad_delayed_link(data.delayed)
    if delayed and delayed.link then
      return delayed.link
    end
    return nil, delayed_err
  end
  return data.link
end

local function resolve_rd_direct(link)
  local data, err = rd_unrestrict(link)
  if not data then
    return nil, err
  end
  if settings.prefer_streaming and data.alternative and data.alternative[1] then
    return data.alternative[1].download
  end
  return data.download
end

local function resolve_ad_magnet(magnet)
  local upload, err = ad_upload_magnet(magnet)
  if not upload or not upload.id then
    return nil, err or "alldebrid magnet upload failed"
  end

  if not upload.ready then
    local status, status_err = ad_wait_for_ready(upload.id)
    if not status then
      return nil, status_err
    end
  end

  local files_data, files_err = ad_magnet_files(upload.id)
  if not files_data then
    return nil, files_err
  end
  local flat = flatten_ad_files(files_data.files or {})
  if #flat == 0 then
    return nil, "alldebrid returned no files"
  end
  local selected = pick_media_files(flat)
  local links = {}
  for _, file in ipairs(selected) do
    table.insert(links, file.link)
  end
  return links
end

local function resolve_ad_torrent_file(file_path)
  local upload, err = ad_upload_torrent_file(file_path)
  if not upload or not upload.id then
    return nil, err or "alldebrid torrent upload failed"
  end

  if not upload.ready then
    local status, status_err = ad_wait_for_ready(upload.id)
    if not status then
      return nil, status_err
    end
  end

  local files_data, files_err = ad_magnet_files(upload.id)
  if not files_data then
    return nil, files_err
  end
  local flat = flatten_ad_files(files_data.files or {})
  if #flat == 0 then
    return nil, "alldebrid returned no files"
  end
  local selected = pick_media_files(flat)
  local links = {}
  for _, file in ipairs(selected) do
    table.insert(links, file.link)
  end
  return links
end

local function resolve_rd_magnet_or_torrent(magnet, torrent_file)
  local torrent_id
  if magnet then
    torrent_id = rd_add_magnet(magnet)
  else
    torrent_id = rd_add_torrent_file(torrent_file)
  end
  if not torrent_id then
    return nil, "realdebrid add failed"
  end

  local info, err = rd_torrent_info(torrent_id)
  if not info then
    return nil, err
  end

  local select_value = "all"
  if info.files and #info.files > 0 then
    local ext_set = media_extension_set()
    local media_ids = {}
    for _, file in ipairs(info.files) do
      if is_media_file(file.path or "", ext_set) then
        table.insert(media_ids, tostring(file.id))
      end
    end
    if #media_ids > 0 then
      select_value = table.concat(media_ids, ",")
    end
  end

  rd_select_files(torrent_id, select_value)

  local ready, ready_err = rd_wait_for_ready(torrent_id)
  if not ready then
    return nil, ready_err
  end

  if not ready.links or #ready.links == 0 then
    return nil, "realdebrid returned no links"
  end

  local resolved_links = {}
  local ext_set = media_extension_set()
  local selected_links = {}
  if select_value ~= "all" and ready.files and #ready.files > 0 then
    local id_set = {}
    for id in string.gmatch(select_value, "[^,]+") do
      id_set[tonumber(id)] = true
    end
    for index, file in ipairs(ready.files) do
      if id_set[file.id] then
        table.insert(selected_links, { link = ready.links[index], path = file.path })
      end
    end
  end

  if #selected_links == 0 then
    local files = ready.files or info.files
    for index, link in ipairs(ready.links) do
      local path = files and files[index] and files[index].path or ""
      if path == "" or is_media_file(path, ext_set) or select_value == "all" then
        table.insert(selected_links, { link = link, path = path })
      end
    end
  end

  for _, item in ipairs(selected_links) do
    local unrestrict, unrestrict_err = rd_unrestrict(item.link)
    if unrestrict and unrestrict.download then
      table.insert(resolved_links, unrestrict.download)
    else
      msg.warn("RealDebrid unrestrict failed: " .. tostring(unrestrict_err))
    end
  end
  if #resolved_links == 0 then
    return nil, "realdebrid unrestrict returned no links"
  end
  return resolved_links
end

local function resolve_direct_link(path)
  if settings.debrid_provider == "realdebrid" then
    if not has_token("realdebrid") then
      return nil, "realdebrid token missing"
    end
    local link, err = resolve_rd_direct(path)
    if link then
      return { link }
    end
    if has_token("alldebrid") then
      local fallback, fallback_err = resolve_ad_direct(path)
      if fallback then
        return { fallback }
      end
      return nil, fallback_err or err
    end
    return nil, err
  end

  if settings.debrid_provider == "alldebrid" then
    if not has_token("alldebrid") then
      return nil, "alldebrid token missing"
    end
    local link, err = resolve_ad_direct(path)
    if link then
      return { link }
    end
    if has_token("realdebrid") then
      local fallback, fallback_err = resolve_rd_direct(path)
      if fallback then
        return { fallback }
      end
      return nil, fallback_err or err
    end
    return nil, err
  end

  local providers = {}
  for name in settings.debrid_provider_order:gmatch("[^,%s]+") do
    table.insert(providers, name:lower())
  end

  for _, provider in ipairs(providers) do
    if provider == "alldebrid" and has_token("alldebrid") then
      local link, err = resolve_ad_direct(path)
      if link then
        return { link }
      end
      msg.warn("AllDebrid unlock failed: " .. tostring(err))
    elseif provider == "realdebrid" and has_token("realdebrid") then
      local link, err = resolve_rd_direct(path)
      if link then
        return { link }
      end
      msg.warn("RealDebrid unlock failed: " .. tostring(err))
    end
  end

  return nil, "no debrid token configured"
end

local function resolve_magnet(path)
  path = html_unescape(path)
  if settings.debrid_provider == "alldebrid" then
    if not has_token("alldebrid") then
      return nil, "alldebrid token missing"
    end
    return resolve_ad_magnet(path)
  end

  if settings.debrid_provider == "realdebrid" then
    if not has_token("realdebrid") then
      return nil, "realdebrid token missing"
    end
    return resolve_rd_magnet_or_torrent(path, nil)
  end

  local providers = {}
  for name in settings.debrid_provider_order:gmatch("[^,%s]+") do
    table.insert(providers, name:lower())
  end

  for _, provider in ipairs(providers) do
    if provider == "alldebrid" and has_token("alldebrid") then
      local links, err = resolve_ad_magnet(path)
      if links then
        return links
      end
      msg.warn("AllDebrid magnet failed: " .. tostring(err))
    elseif provider == "realdebrid" and has_token("realdebrid") then
      local links, err = resolve_rd_magnet_or_torrent(path, nil)
      if links then
        return links
      end
      msg.warn("RealDebrid magnet failed: " .. tostring(err))
    end
  end

  return nil, "no debrid token configured"
end

local function resolve_torrent_file(path)
  if settings.debrid_provider == "alldebrid" then
    if not has_token("alldebrid") then
      return nil, "alldebrid token missing"
    end
    return resolve_ad_torrent_file(path)
  end

  if settings.debrid_provider == "realdebrid" then
    if not has_token("realdebrid") then
      return nil, "realdebrid token missing"
    end
    return resolve_rd_magnet_or_torrent(nil, path)
  end

  local providers = {}
  for name in settings.debrid_provider_order:gmatch("[^,%s]+") do
    table.insert(providers, name:lower())
  end

  for _, provider in ipairs(providers) do
    if provider == "alldebrid" and has_token("alldebrid") then
      local links, err = resolve_ad_torrent_file(path)
      if links then
        return links
      end
      msg.warn("AllDebrid torrent failed: " .. tostring(err))
    elseif provider == "realdebrid" and has_token("realdebrid") then
      local links, err = resolve_rd_magnet_or_torrent(nil, path)
      if links then
        return links
      end
      msg.warn("RealDebrid torrent failed: " .. tostring(err))
    end
  end

  return nil, "no debrid token configured"
end

local function handle_path(path)
  path = html_unescape(path)
  if is_magnet(path) then
    return resolve_magnet(path)
  end

  if is_torrent_path(path) then
    if is_http_url(path) then
      local tmp_path, err = download_torrent(path)
      if not tmp_path then
        return nil, err
      end
      local links, resolve_err = resolve_torrent_file(tmp_path)
      os.remove(tmp_path)
      return links, resolve_err
    end
    return resolve_torrent_file(path)
  end

  if is_http_url(path) then
    return resolve_direct_link(path)
  end

  return nil, "unsupported path"
end

local function should_skip(path)
  if skip_paths[path] then
    skip_paths[path] = nil
    return true
  end
  return false
end

local function get_input_path()
  local path = mp.get_property("stream-open-filename")
  if path and path ~= "" then
    return path
  end
  return mp.get_property("path")
end

mp.add_hook("on_load", 5, function(hook)
  if resolving then
    hook:cont()
    return
  end

  local path = get_input_path()
  if not path then
    hook:cont()
    return
  end

  path = html_unescape(path)
  if should_skip(path) then
    hook:cont()
    return
  end

  if not (is_magnet(path) or is_torrent_path(path) or is_http_url(path)) then
    hook:cont()
    return
  end

  resolving = true
  hook:defer()
  osd("Resolving via debrid...", 2)

  local ok, links, err = pcall(function()
    return handle_path(path)
  end)

  if ok and links and #links > 0 then
    local url = links[1]
    skip_paths[url] = true
    mp.set_property("stream-open-filename", url)
    for i = 2, #links do
      mp.commandv("loadfile", links[i], "append")
    end
  else
    local message = err or "unknown error"
    if not ok then
      message = tostring(links or "unknown error")
    end
    osd("Debrid error: " .. tostring(message), 5)
    msg.error("Debrid failed: " .. tostring(message))
  end

  resolving = false
  hook:cont()
end)

mp.register_event("on_load_fail", function()
  if resolving then
    return
  end

  local path = get_input_path()
  if not path then
    return
  end

  path = html_unescape(path)
  if should_skip(path) then
    return
  end

  if not (is_magnet(path) or is_torrent_path(path) or is_http_url(path)) then
    return
  end

  resolving = true
  osd("Resolving via debrid...", 2)

  local ok, links, err = pcall(function()
    return handle_path(path)
  end)

  if ok and links and #links > 0 then
    load_playlist(links)
  else
    local message = err or "unknown error"
    if not ok then
      message = tostring(links or "unknown error")
    end
    osd("Debrid error: " .. tostring(message), 5)
    msg.error("Debrid failed: " .. tostring(message))
  end

  resolving = false
end)
