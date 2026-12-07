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

-- Settings for naming work streams after issues.
local workstream = {
  -- Goes in front of every issue branch: ems/INF-1234-fix-login.
  prefix = "ems",

  -- The command that prints a Linear API key, such as
  --   { "op", "read", "op://Private/Linear API key/credential" }
  -- While this is nil, Linear issues are not listed or looked up, and a typed
  -- ID such as INF-1234 becomes ems/INF-1234 with no title.
  linear_key_command = nil,

  -- The longest title slug, in characters.
  slug_length = 40,
}

-- Commands run with Rex's own environment, which may lack Homebrew's
-- directories, where op and gh usually are.
local exec_path = (os.getenv("PATH") or "/usr/bin:/bin") ..
  ":/opt/homebrew/bin:/usr/local/bin"

-- Runs a command and returns its output without the final newline, or nil
-- and a message that says what failed.
local function run(argv, opts)
  opts = opts or {}
  opts.env = opts.env or {}
  opts.env.PATH = exec_path
  opts.timeout = opts.timeout or 20
  local r, err = rex.exec(argv, opts)
  if r == nil then return nil, argv[1] .. ": " .. err end
  if r.timed_out then
    return nil, argv[1] .. ": no answer after " .. opts.timeout .. " seconds"
  end
  if not r.ok then
    local said = r.stderr ~= "" and r.stderr or r.stdout
    return nil, argv[1] .. ": " .. said:gsub("%s+$", "")
  end
  return (r.stdout:gsub("%s+$", ""))
end

-- "Fix: the Login page!" becomes "fix-the-login-page".
local function slug(title)
  local s = title:lower():gsub("[^%w]+", "-"):gsub("^%-+", "")
  s = s:sub(1, workstream.slug_length):gsub("%-+$", "")
  return s
end

-- The branch and worktree name for an issue: ems/INF-1234-fix-login.
local function issue_name(id, title)
  local name = workstream.prefix .. "/" .. id
  local s = title and slug(title) or ""
  if s ~= "" then name = name .. "-" .. s end
  return name
end

-- Sends Linear a GraphQL query. The key goes to curl on standard input so it
-- never appears in a process list.
local function linear_query(query, variables)
  local key, err = run(workstream.linear_key_command)
  if key == nil then return nil, "Linear API key: " .. err end

  local body
  body, err = rex.json.encode({ query = query, variables = variables })
  if body == nil then return nil, "Linear: " .. err end

  local out
  out, err = run({
    "curl", "--silent", "--show-error", "--max-time", "15",
    "--header", "@-",
    "--header", "Content-Type: application/json",
    "--data", body,
    "https://api.linear.app/graphql",
  }, { stdin = "Authorization: " .. key .. "\n" })
  if out == nil then return nil, "Linear: " .. err end

  local reply
  reply, err = rex.json.decode(out)
  if reply == nil then return nil, "Linear: unreadable reply: " .. err end
  if reply.errors ~= nil and reply.errors[1] ~= nil then
    return nil, "Linear: " .. tostring(reply.errors[1].message)
  end
  if reply.data == nil then return nil, "Linear: reply has no data" end
  return reply.data
end

-- The open issues assigned to you in Linear, most recently updated first.
local function linear_issues()
  local data, err = linear_query([[
    query {
      viewer {
        assignedIssues(
          first: 50
          orderBy: updatedAt
          filter: { state: { type: { in: ["backlog", "unstarted", "started"] } } }
        ) {
          nodes { identifier title state { name } }
        }
      }
    }
  ]])
  if data == nil then return nil, err end
  return data.viewer.assignedIssues.nodes
end

local function linear_issue(id)
  local data, err = linear_query(
    "query($id: String!) { issue(id: $id) { identifier title } }",
    { id = id })
  if data == nil then return nil, err end
  if data.issue == nil then return nil, "Linear: no issue " .. id end
  return data.issue
end

-- GitHub issues come from `gh`, run in the repository's directory. Lua runs
-- on the machine showing the palette, so that only works when the session is
-- on that machine too, and only for a repository whose origin is on GitHub.
local function github_available(ctx, dir)
  if ctx.server ~= nil then return false end
  local url = run({ "git", "-C", dir, "remote", "get-url", "origin" })
  return url ~= nil and url:find("github.com", 1, true) ~= nil
end

-- The open GitHub issues assigned to you in the repository at dir.
local function github_issues(dir)
  local out, err = run({
    "gh", "issue", "list", "--assignee", "@me", "--state", "open",
    "--limit", "50", "--json", "number,title",
  }, { cwd = dir })
  if out == nil then return nil, "GitHub: " .. err end
  local issues
  issues, err = rex.json.decode(out)
  if issues == nil then return nil, "GitHub: unreadable reply: " .. err end
  return issues
end

local function github_issue(dir, number)
  local out, err = run({
    "gh", "issue", "view", number, "--json", "number,title",
  }, { cwd = dir })
  if out == nil then return nil, "GitHub: " .. err end
  local issue
  issue, err = rex.json.decode(out)
  if issue == nil then return nil, "GitHub: unreadable reply: " .. err end
  return issue
end

-- Turns what a person typed into a work stream name:
--   INF-1234  a Linear issue: ems/INF-1234-<title>, or ems/INF-1234 when no
--             Linear key is configured
--   #12       a GitHub issue of this repository: ems/12-<title>
--   anything else is used as typed
local function expand_name(ctx, dir, text)
  text = text:gsub("^%s+", ""):gsub("%s+$", "")

  local team, number = text:match("^(%a%w*)%-(%d+)$")
  if team ~= nil then
    local id = team:upper() .. "-" .. number
    if workstream.linear_key_command == nil then return issue_name(id) end
    local issue, err = linear_issue(id)
    if issue == nil then error(err, 0) end
    return issue_name(issue.identifier, issue.title)
  end

  number = text:match("^#(%d+)$")
  if number ~= nil then
    if not github_available(ctx, dir) then
      error(text .. " needs a session on this machine, in a repository " ..
        "whose origin is on GitHub", 0)
    end
    local issue, err = github_issue(dir, number)
    if issue == nil then error(err, 0) end
    return issue_name(tostring(issue.number), issue.title)
  end

  return text
end

-- The rows of the issue picker. A tracker that could not be read becomes a
-- row that shows why, so the others, and typing a name, still work.
local function issue_items(ctx, dir)
  local items = {}

  local function add_failure(source, err)
    items[#items + 1] = {
      id       = "error:" .. err,
      title    = source .. " issues are unavailable",
      subtitle = err,
      icon     = "globe",
    }
  end

  if workstream.linear_key_command ~= nil then
    local issues, err = linear_issues()
    if issues == nil then
      add_failure("Linear", err)
    else
      for _, issue in ipairs(issues) do
        items[#items + 1] = {
          id       = "name:" .. issue_name(issue.identifier, issue.title),
          title    = issue.identifier .. "  " .. issue.title,
          subtitle = issue_name(issue.identifier, issue.title),
          detail   = issue.state and issue.state.name or nil,
          icon     = "tag",
        }
      end
    end
  end

  if github_available(ctx, dir) then
    local issues, err = github_issues(dir)
    if issues == nil then
      add_failure("GitHub", err)
    else
      for _, issue in ipairs(issues) do
        local id = tostring(issue.number)
        items[#items + 1] = {
          id       = "name:" .. issue_name(id, issue.title),
          title    = "#" .. id .. "  " .. issue.title,
          subtitle = issue_name(id, issue.title),
          detail   = "GitHub",
          icon     = "tag",
        }
      end
    end
  end

  return items
end

-- Asks which work stream to open: an issue from the picker, or a typed name.
-- Returns nil when the person cancelled.
local function ask_name(ctx, dir)
  local items = issue_items(ctx, dir)

  local answer, why, detail
  if #items == 0 then
    answer, why, detail = rex.ui.input{
      title       = "New work stream",
      placeholder = "branch name, INF-1234 or #12",
      confirm     = "Create worktree and session",
    }
  else
    answer, why, detail = rex.ui.pick{
      title       = "New work stream",
      placeholder = "Filter issues, or type a branch name, INF-1234 or #12",
      items       = items,
      allow_other = true,
    }
  end

  if answer == nil then
    if why == "cancelled" then return nil end
    error("no work stream name: " .. why .. " " .. (detail or ""), 0)
  end

  if type(answer) == "table" then return expand_name(ctx, dir, answer.text) end
  if answer:sub(1, 6) == "error:" then error(answer:sub(7), 0) end
  if answer:sub(1, 5) == "name:" then return answer:sub(6) end
  return expand_name(ctx, dir, answer)
end

rex.action{
  name        = "workstream_new",
  title       = "Workstream: New Session…",
  description = "Open a session in a git worktree of the focused terminal's repository and start Claude Code there. Name it after a Linear or GitHub issue, or type a branch name.",
  keywords    = "worktree claude branch issue linear github",
  args        = { name = "string?", dry_run = "boolean?" },
  run         = function(ctx, args)
    local dir = focused_dir(ctx)

    local name
    if args.name ~= nil then
      name = expand_name(ctx, dir, args.name)
    else
      name = ask_name(ctx, dir)
      if name == nil then return end
    end

    -- The name is typed into a shell, so only accept what needs no quoting.
    -- git-workstream checks it again, as a branch name.
    if not name:match("^[%w][%w%._/-]*$") then
      error("invalid name '" .. name ..
        "': use letters, digits, '.', '_', '-' and '/'", 0)
    end

    -- dry_run reports the name an issue would get without creating anything.
    if args.dry_run then return { name = name } end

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
