-- Search all ghq roots on the host that owns the current session.
local terminal = "com.superlogical.terminal"

local function pick_repository(exec)
  local result, err = exec({ "ghq", "list", "-p" }, { timeout = 5 })
  -- A non-interactive shell may omit ~/go/bin. rex.exec.session reports
  -- command-not-found as exit 127; rex.exec returns nil. Use the pane's host.
  if not result or result.code == 127 then
    local process = rex.block.call(terminal, "process", {})
    local home = process and process.home
    if home and home:sub(1, 1) == "/" then
      result, err = exec({ home .. "/go/bin/ghq", "list", "-p" }, { timeout = 5 })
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

  local path, why, detail = rex.ui.pick{
    title = "Go to ghq Repository",
    placeholder = "Filter repositories…",
    items = items,
  }
  if why == "cancelled" then return end
  if not paths[path] then error(detail or why or "Invalid repository selection") end
  return path
end

local function shell_at_prompt(exec)
  local process = rex.block.call(terminal, "process", {})
  local fg = process and process.foreground
  if not fg or not fg.name then return end
  local name = fg.name:lower()
  if name ~= "zsh" and name ~= "winzsh.exe" then return end
  local modes = rex.block.call(terminal, "modes", {})
  if not modes or modes.screen ~= "primary" then return end

  if name == "winzsh.exe" then
    -- ConPTY can still report winzsh as foreground while a child is running.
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
    -- Local process checks don't need a temporary terminal.
    local check_exec = ctx.server and exec or rex.exec
    local pid = shell_at_prompt(check_exec)
    if not pid and ctx.origin == "key" then
      -- Keep Ctrl+] available to editors and other foreground programs.
      return rex.client.queue("pane.send_key", { key = "ctrl+]" })
    end
    local path = pick_repository(exec)
    if not path then return end
    if not pid or shell_at_prompt(check_exec) ~= pid then
      -- Palette outside a shell, or a job started while the picker was open.
      rex.session.new_window{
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
