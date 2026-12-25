-- Search Git repositories in all ghq roots on the session's host.
local terminal = "com.superlogical.terminal"
local cache = {}
local cache_seconds = 5 * 60

local function list_repositories(exec)
  local args = { "ghq", "list", "-p", "--vcs", "git" }
  local options = { timeout = 10 }
  local result, err = exec(args, options)
  -- A non-interactive shell may omit ~/go/bin. rex.exec.session reports
  -- command-not-found as exit 127; rex.exec returns nil. Use the pane's host.
  if not result or result.code == 127 then
    local process = rex.block.call(terminal, "process", {})
    local home = process and process.home
    if home and home:sub(1, 1) == "/" then
      args[1] = home .. "/go/bin/ghq"
      result, err = exec(args, options)
    end
  end
  if not result then error(err) end
  if result.timed_out then error("ghq list timed out") end
  if not result.ok then error("ghq list failed: " .. (result.stderr or result.output)) end
  if result.truncated then error("Incomplete ghq list") end

  local items, paths = {}, {}
  for path in (result.stdout or result.output):gmatch("[^\r\n]+") do
    local absolute = path:match("^/") or path:match("^%a:[/\\]") or path:match("^\\\\")
    if absolute and not paths[path] and not path:find("%c") then
      paths[path] = true
      local name = path:gsub("\\", "/"):match("([^/]+/[^/]+)$")
      items[#items + 1] = { id = path, title = name or path, subtitle = path, icon = "folder" }
    end
  end
  if #items == 0 then error("No repositories found by ghq") end
  if #items > 2000 then error("Too many repositories for Rex's 2,000-item picker") end

  return { items = items, paths = paths, expires = os.time() + cache_seconds }
end

local function pick_repository(exec, host)
  local repos = cache[host]
  if not repos or os.time() >= repos.expires then
    repos = list_repositories(exec)
    cache[host] = repos
  end

  local path, why, detail = rex.ui.pick{
    title = "Go to ghq Repository",
    placeholder = "Filter repositories…",
    items = repos.items,
  }
  if why == "cancelled" then return end
  if not repos.paths[path] then error(detail or why or "Invalid repository selection") end
  return path
end

local function shell_pid(exec)
  local process = rex.block.call(terminal, "process", {})
  local fg = process and process.foreground
  if not fg or not fg.name then return end
  local name = fg.name:lower()
  if name ~= "zsh" and name ~= "winzsh.exe" then return end
  local modes = rex.block.call(terminal, "modes", {})
  if not modes or modes.screen ~= "primary" then return end

  if name == "winzsh.exe" then
    -- Defer PowerShell until selection. ConPTY may report winzsh even
    -- while a child is running, so check for children before sending cd.
    if not exec then return fg.pid end
    local check = string.format([[
      $ErrorActionPreference = 'Stop'
      if (Get-CimInstance Win32_Process -Filter 'ParentProcessId=%d') { exit 1 }
    ]], fg.pid)
    local result = exec({ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", check }, { timeout = 3 })
    if result and result.ok then return fg.pid end
  else
    -- ZLE enables bracketed paste while editing the command line.
    for _, mode in ipairs(modes.modes) do
      if mode.name == "bracketed_paste" and mode.set then return fg.pid end
    end
  end
end

rex.action{
  name = "ghq_open",
  title = "Go to ghq Repository…",
  run = function(ctx)
    -- Older servers only have rex.exec, which runs on the config host.
    local exec = rex.exec.session
    if not exec then
      if ctx.server then error("Remote ghq requires Rex with rex.exec.session") end
      exec = rex.exec
    end
    local pid = shell_pid()
    local path = pick_repository(exec, ctx.server or "")
    if not path then return end
    -- Never send cd to a running app or a job started while picking.
    local check_exec = ctx.server and exec or rex.exec
    if not pid or shell_pid(check_exec) ~= pid then
      rex.session.new_split{
        anchor_id = ctx.block_id,
        direction = "horizontal",
        side = "after",
        focus = true,
        layout = rex.layout.block{
          flavor = "com.superlogical.terminal.shell", options = { cwd = path },
        },
      }
      return
    end
    -- Cancel the unfinished line first. Quote apostrophes for both shells.
    local quoted = "'" .. path:gsub("'", "'\"'\"'") .. "'"
    rex.block.call(terminal, "write", { data = "\003cd " .. quoted .. "\r" })
  end,
}
