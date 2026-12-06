-- Rex configuration, migrated from Ghostty (~/.config/ghostty/config).
-- No Ghostty key binding had a Rex counterpart, so there are no rex.bind lines yet.
-- cmd+k keeps Rex's default: the session picker (session.switch).

-- Work streams: one Rex session per git worktree, with Claude Code running in
-- it.
--
-- The actions only ask questions and create terminals. The git work is done by
-- the `workstream` and `workstream-finish` shell functions (zsh/workstream.zsh
-- in the dotfiles), typed into a terminal of the session. That keeps it on the
-- machine that owns the session: Rex for Mac runs this file on the Mac even
-- when the focused session is on another host, so running git from here with
-- rex.exec would act on the wrong machine.

local terminal = "com.superlogical.terminal"
local shell = "com.superlogical.terminal.shell"

-- The working directory of the terminal the action was run from.
local function focused_dir(ctx)
  if ctx.block_id == nil then
    error("run this from a terminal inside the repository", 0)
  end
  local r, err = rex.block.call(terminal, "pwd", { block_id = ctx.block_id })
  if r == nil then error(err, 0) end
  if r.pwd == nil or r.pwd == "" then
    error("the focused terminal has not reported a working directory", 0)
  end
  -- A terminal reports either a plain path or, from OSC 7, a
  -- file://host/path URL with percent-encoded characters.
  local path, was_url = r.pwd:gsub("^file://[^/]*", "")
  if was_url > 0 then
    path = path:gsub("%%(%x%x)", function(hex)
      return string.char(tonumber(hex, 16))
    end)
  end
  return path
end

rex.action{
  name        = "workstream_new",
  title       = "Workstream: New Session…",
  description = "Open a session in a git worktree of the focused terminal's repository and start Claude Code there.",
  keywords    = "worktree claude branch",
  args        = { name = "string?" },
  run         = function(ctx, args)
    local dir = focused_dir(ctx)

    local name = args.name
    if name == nil then
      local why, detail
      name, why, detail = rex.ui.input{
        title       = "New work stream",
        placeholder = "branch name, such as fix-login",
        confirm     = "Create worktree and session",
      }
      if name == nil then
        if why == "cancelled" then return end
        error("no work stream name: " .. why .. " " .. (detail or ""), 0)
      end
    end

    -- The name is typed into a shell, so only accept what needs no quoting.
    -- git-workstream checks it again, as a branch name.
    if not name:match("^[%w][%w%._/-]*$") then
      error("invalid name '" .. name ..
        "': use letters, digits, '.', '_', '-' and '/'", 0)
    end

    -- `workstream -l` relabels the session "<repo>/<name>" once git has
    -- found the repository.
    local created, err = rex.call("session.create", {
      label = name,
      initial_windows = {
        {
          window_label = "claude",
          layout = rex.layout.block{
            flavor  = shell,
            options = {
              cwd           = dir,
              initial_input = "workstream -l " .. name .. "\n",
            },
          },
        },
      },
    })
    if created == nil then error(err, 0) end

    -- Only switch for a person at a client. From the CLI or a script there
    -- may be no client, and nobody asked to change what is on screen.
    if ctx.origin == "key" or ctx.origin == "palette" then
      rex.client.queue("session.select", { session_id = created.session_id })
    end
    return { session_id = created.session_id }
  end,
}

rex.action{
  name        = "workstream_finish",
  title       = "Workstream: Finish…",
  description = "Remove the focused terminal's worktree and end this session. The branch is kept, and git refuses if there are uncommitted changes.",
  keywords    = "worktree remove close",
  args        = { confirm = "boolean?" },
  run         = function(ctx, args)
    local dir = focused_dir(ctx)

    if not args.confirm then
      local choice, why, detail = rex.ui.pick{
        title = "Remove the worktree at " .. dir .. " and end this session?",
        items = { { id = "finish", title = "Remove worktree and end session" } },
      }
      if choice == nil then
        if why == "cancelled" then return end
        error("not confirmed: " .. why .. " " .. (detail or ""), 0)
      end
    end

    -- If git refuses, its message stays on screen in this window and the
    -- session is left alone.
    local w, err = rex.session.new_window{
      window_label = "finish",
      layout = rex.layout.block{
        flavor  = shell,
        options = {
          cwd           = dir,
          initial_input = "workstream-finish\n",
        },
      },
    }
    if w == nil then error(err, 0) end
  end,
}
