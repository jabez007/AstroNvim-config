local Config = require "sidekick.config"
local Session = require "sidekick.cli.session"

local M = { priority = 50, external = false }
M.__index = M

-- Keep standalone Neovim sessions separate from the user's default Herdr session.
local standalone = vim.env.HERDR_ENV ~= "1"
local function command(...)
  local cmd = { "herdr" }
  if standalone then vim.list_extend(cmd, { "--session", "nvim-sidekick" }) end
  return vim.list_extend(cmd, { ... })
end

local function run(...)
  local result = vim.system(command(...), { text = true }):wait(1500)
  -- pane run succeeds with empty stdout. Only queries return JSON.
  if result.code == 0 then return result.stdout end
  return nil, result.stderr ~= "" and result.stderr or "Herdr command timed out"
end

local function query(...)
  local output, err = run(...)
  if not output then return nil, err end
  local ok, data = pcall(vim.json.decode, output)
  if ok and type(data) == "table" and data.result then return data.result end
  return nil, "Unexpected Herdr response"
end

local function ensure_server()
  if not standalone or query("pane", "list") then return end
  local job = vim.fn.jobstart(command "server", { detach = true })
  if job <= 0 or not vim.wait(2000, function() return query("pane", "list") ~= nil end, 50) then
    error "Could not start the nvim-sidekick Herdr server"
  end
end

-- A restored workspace can contain a fresh shell. Never send editor text to
-- a terminal just because its label survived the server restart.
local function tool_pid(pane, tool)
  local result = query("pane", "process-info", "--pane", pane.pane_id)
  local info = result and result.process_info
  if not info then return end
  for _, proc in ipairs(info.foreground_processes or {}) do
    -- Herdr can report just a PID and name during shell startup.
    if proc.pid == info.shell_pid and proc.cmdline then
      if proc.name == vim.fs.basename(tool.cmd[1]) or tool:is_proc { cmd = proc.cmdline } then return proc.pid end
    end
  end
end

-- Sidekick deduplicates its embedded terminal and the underlying session by PID.
local function session_pids(pid, terminal_id)
  local pids = require("sidekick.cli.procs").pids(pid)
  for _, terminal in pairs(require("sidekick.cli.terminal").terminals) do
    if terminal.mux_backend == "herdr" and terminal.mux_session == terminal_id then
      vim.list_extend(pids, terminal.pids or {})
    end
  end
  return pids
end

function M.sessions()
  local result = query("pane", "list")
  local sessions = {}
  local tools = Config.tools()
  for _, pane in ipairs(result and result.panes or {}) do
    local name = (pane.label or ""):match "^sidekick:(.+)$"
    local tool = tools[name]
    local pid = tool and tool_pid(pane, tool)
    if pid and pane.terminal_id then
      table.insert(sessions, {
        id = "herdr " .. pane.terminal_id,
        mux_session = pane.terminal_id,
        pane_id = pane.pane_id,
        cwd = pane.cwd,
        tool = tool,
        pids = session_pids(pid, pane.terminal_id),
      })
    end
  end
  return sessions
end

-- Sidekick wraps this client in its own terminal and handles paste, submit,
-- focus and detach. Never take over another client's input or resize rights.
function M:attach() return { cmd = command("terminal", "attach", self.mux_session) } end

local function launch_commands(tool, cwd, label)
  local args = { "workspace", "create", "--cwd", cwd, "--label", label, "--no-focus" }
  -- Replace the pane shell so exiting the tool also retires the terminal.
  local launch = { "exec", "env" }
  for key, value in pairs(tool.env or {}) do
    if value == false then
      vim.list_extend(launch, { "-u", vim.fn.shellescape(key) })
    else
      vim.list_extend(args, { "--env", key .. "=" .. value })
    end
  end
  for i, arg in ipairs(tool.cmd) do
    if i == 1 then
      arg = vim.fn.exepath(arg)
      if arg == "" then error("Missing executable for " .. tool.name) end
    end
    if arg:find "%c" then error "Herdr pane commands cannot contain control characters" end
    table.insert(launch, vim.fn.shellescape(arg))
  end
  return args, table.concat(launch, " ")
end

function M:start()
  local label = "sidekick:" .. self.tool.name
  local args, launch = launch_commands(self.tool, self.cwd, label)
  ensure_server()
  local result, err = query(unpack(args))
  if not result then error("Herdr workspace creation failed: " .. err) end
  local pane = result.root_pane
  self.pane_id = pane.pane_id
  self.mux_session = pane.terminal_id
  local ok, reason = run("pane", "run", self.pane_id, launch)
  if not ok then error("Herdr launch failed: " .. reason) end
  if not vim.wait(2000, function() return tool_pid(pane, self.tool) ~= nil end, 50) then
    error("Herdr could not confirm " .. self.tool.name .. " in " .. self.pane_id)
  end
  assert(run("pane", "rename", self.pane_id, label))
  return self:attach()
end

function M:dump() return run("pane", "read", self.pane_id, "--lines", tostring(Config.cli.mux.dump), "--format", "ansi") end

function M.setup()
  if vim.system({ "herdr", "terminal", "attach", "--help" }):wait(1000).code ~= 0 then return end
  -- Sidekick auto-registers every installed mux. An existing session for this
  -- directory in another mux would hide the option to launch here.
  Session.setup()
  Session.backends.tmux = nil
  Session.backends.zellij = nil
  Session.register("herdr", M)
  -- Sidekick validates only its built-in mux names in a scheduled callback.
  vim.schedule(function()
    ---@diagnostic disable-next-line: assign-type-mismatch
    Config.cli.mux.backend = "herdr"
    Config.cli.mux.enabled = true
  end)
end

return M
