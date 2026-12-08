local M = {}

local function shellQuote(s)
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function decodeFileUrl(url)
  local path = url:match("^file://[^/]*(/.*)$")
  if not path then return nil end
  return (path:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

local function isFile(path)
  local attrs = hs.fs.attributes(path)
  return attrs ~= nil and attrs.mode == "file"
end

local function clipboardFiles(cfg)
  local files = {}
  for _, url in ipairs(hs.pasteboard.readURL(nil, true) or {}) do
    local path = type(url) == "table" and (url.filePath or decodeFileUrl(url.url or "")) or decodeFileUrl(url)
    if path and isFile(path) then table.insert(files, path) end
  end
  if #files > 0 then return files end

  local text = hs.pasteboard.readString()
  if text then
    local path = text:gsub("^%s+", ""):gsub("%s+$", ""):gsub("^~", os.getenv("HOME"))
    if path:sub(1, 1) == "/" and isFile(path) then return { path } end
  end

  local image = hs.pasteboard.readImage()
  if image then
    local path = string.format("%s/clipboard-%s.png", cfg.stagingDir, os.date("%Y%m%d-%H%M%S"))
    hs.fs.mkdir(cfg.stagingDir)
    if image:saveToFile(path) then return { path } end
  end

  return files
end

function M.remoteName(path, taken)
  local base = path:match("([^/]+)$"):gsub("[^%w%._%-]", "_")
  local stem, ext = base:match("^(.-)(%.[^%.]*)$")
  if not stem or stem == "" then stem, ext = base, "" end
  local name, n = base, 1
  while taken[name] do
    n = n + 1
    name = string.format("%s-%d%s", stem, n, ext)
  end
  taken[name] = true
  return name
end

local function run(cfg, command, args, done)
  local task = hs.task.new(command, function(code, _, stderr) done(code == 0, stderr) end, args)
  local env = task:environment()
  for k, v in pairs(cfg.environment) do env[k] = v end
  task:setEnvironment(env)
  task:start()
end

local function send(cfg, host, files, window)
  local taken, targets = {}, {}
  for _, file in ipairs(files) do
    table.insert(targets, cfg.remoteDir .. "/" .. M.remoteName(file, taken))
  end

  local alert = hs.alert.show(string.format("Copying %d file(s) to %s…", #files, host), "")
  local function fail(stderr)
    hs.alert.closeSpecific(alert)
    hs.alert.show("paste-remote to " .. host .. " failed:\n" .. (stderr or ""), 6)
  end

  run(cfg, cfg.ssh, { "-o", "BatchMode=yes", host, "mkdir -p " .. shellQuote(cfg.remoteDir) }, function(ok, stderr)
    if not ok then return fail(stderr) end
    local pending = #files
    local failed = false
    for i, file in ipairs(files) do
      run(cfg, cfg.scp, { "-q", "-B", file, host .. ":" .. targets[i] }, function(copied, err)
        if failed then return end
        if not copied then failed = true return fail(err) end
        pending = pending - 1
        if pending == 0 then
          hs.alert.closeSpecific(alert)
          if window then window:focus() end
          hs.timer.doAfter(0.1, function() hs.eventtap.keyStrokes(table.concat(targets, " ")) end)
        end
      end)
    end
  end)
end

function M.start(cfg)
  cfg.environment = cfg.environment or {}
  cfg.stagingDir = cfg.stagingDir or (os.getenv("TMPDIR") or "/tmp") .. "/paste-remote"

  local files, window
  local chooser = hs.chooser.new(function(choice)
    if choice then send(cfg, choice.host, files, window) end
  end)
  chooser:placeholderText("Host to copy the clipboard's files to")

  local function choicesFor(query)
    local host = query:gsub("^%s+", ""):gsub("%s+$", "")
    if host == "" then return {} end
    return { {
      text = host,
      subText = string.format("Copy %d file(s) to %s:%s and type the path(s)", #files, host, cfg.remoteDir),
      host = host,
    } }
  end
  chooser:queryChangedCallback(function(query) chooser:choices(choicesFor(query)) end)

  M.hotkey = hs.hotkey.bind(cfg.mods, cfg.key, function()
    files = clipboardFiles(cfg)
    if #files == 0 then
      hs.alert.show("paste-remote: no file or image on the clipboard")
      return
    end
    window = hs.window.focusedWindow()
    chooser:query(cfg.host)
    chooser:choices(choicesFor(cfg.host))
    chooser:show()
  end)
  M.chooser = chooser
end

return M
