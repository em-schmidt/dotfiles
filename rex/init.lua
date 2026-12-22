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

  -- The command that prints a Linear API key. This one reads the macOS login
  -- keychain, which stays unlocked while you are logged in, so it also works
  -- when the action is run from another device. Store the key once with:
  --   security add-generic-password -s linear-api-key -a "$USER" -w
  -- Set this to nil to turn Linear off: issues are then not listed or looked
  -- up, and a typed ID such as INF-1234 becomes ems/INF-1234 with no title.
  linear_key_command = { "security", "find-generic-password", "-s", "linear-api-key", "-w" },

  -- The longest title slug, in characters.
  slug_length = 40,
}

-- Commands run with Rex's own environment, which may lack Homebrew's
-- directories, where op and gh usually are.
local exec_path = (os.getenv("PATH") or "/usr/bin:/bin") ..
  ":/opt/homebrew/bin:/usr/local/bin"

-- The full path of a program found in exec_path, or the name unchanged when
-- it has a slash or is not found (rex.exec then reports that it is missing).
-- Rex looks a bare name up in its own PATH, not in the PATH given to the
-- command, so the lookup has to happen here.
local function find_program(name)
  if name:find("/", 1, true) then return name end
  for dir in exec_path:gmatch("[^:]+") do
    local candidate = dir .. "/" .. name
    local file = io.open(candidate, "r")
    if file ~= nil then
      file:close()
      return candidate
    end
  end
  return name
end

-- Runs a command and returns its output without the final newline, or nil
-- and a message that says what failed.
local function run(argv, opts)
  opts = opts or {}
  opts.env = opts.env or {}
  opts.env.PATH = exec_path
  opts.timeout = opts.timeout or 20
  argv = { find_program(argv[1]), unpack(argv, 2) }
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

-- Whether issue "#12" can be looked up with `gh` in the repository at dir.
-- Lua runs on the machine showing the palette, so that only works when the
-- session is on that machine too, and only for a repository whose origin is
-- on GitHub.
local function github_available(ctx, dir)
  if ctx.server ~= nil then return false end
  local url = run({ "git", "-C", dir, "remote", "get-url", "origin" })
  return url ~= nil and url:find("github.com", 1, true) ~= nil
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

-- The Linear issue ID in what a person typed, such as INF-1234, or nil when
-- it is not one.
local function linear_id(text)
  local team, number = text:match("^%s*(%a%w*)%-(%d+)%s*$")
  if team == nil then return nil end
  return team:upper() .. "-" .. number
end

-- Turns what a person typed into a work stream name:
--   INF-1234  a Linear issue: ems/INF-1234-<title>, or ems/INF-1234 when no
--             Linear key is configured
--   #12       a GitHub issue of the repository at dir: ems/12-<title>
--   anything else is used as typed
local function expand_name(ctx, dir, text)
  text = text:gsub("^%s+", ""):gsub("%s+$", "")

  local id = linear_id(text)
  if id ~= nil then
    if workstream.linear_key_command == nil then return issue_name(id) end
    local issue, err = linear_issue(id)
    if issue == nil then error(err, 0) end
    return issue_name(issue.identifier, issue.title)
  end

  local number = text:match("^#(%d+)$")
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

-- The git repositories under ~/workspace, as picker rows whose id is the
-- repository's path.
local function workspace_repositories()
  local workspace = (os.getenv("HOME") or "") .. "/workspace"
  local out, err = run({
    "find", workspace, "-maxdepth", "4", "-name", ".git",
    "-not", "-path", "*/.worktrees/*",
  })
  if out == nil then return nil, err end
  local repos = {}
  for line in out:gmatch("[^\n]+") do
    local dir = line:gsub("/%.git$", "")
    repos[#repos + 1] = {
      id       = dir,
      title    = dir:sub(#workspace + 2),
      subtitle = dir,
      icon     = "folder",
    }
  end
  table.sort(repos, function(a, b) return a.title < b.title end)
  return repos
end

-- Asks which repository under ~/workspace a work stream is for; a path can
-- be typed instead. Returns nil when the person cancelled.
local function pick_repository(title)
  local repos, err = workspace_repositories()
  if repos == nil then error("listing repositories: " .. err, 0) end

  local answer, why, detail = rex.ui.pick{
    title       = title,
    placeholder = "Filter repositories, or type a path",
    items       = repos,
    allow_other = true,
  }
  if answer == nil then
    if why == "cancelled" then return nil end
    error("no repository: " .. why .. " " .. (detail or ""), 0)
  end
  if type(answer) == "table" then
    local path = answer.text:gsub("^%s+", ""):gsub("%s+$", "")
    path = path:gsub("^~", os.getenv("HOME") or "~")
    return path
  end
  return answer
end

-- The github.com accounts `gh` is logged in to, each as { login, token }, the
-- active one first. `gh` only ever uses its active account, so an issue that
-- another account was assigned (a personal one, say, while the work one is
-- active) is only found by asking as each of them.
local function github_accounts()
  local out, err = run({ "gh", "auth", "status", "--json", "hosts" })
  if out == nil then return nil, "GitHub: " .. err end
  local status
  status, err = rex.json.decode(out)
  if status == nil then return nil, "GitHub: unreadable reply: " .. err end
  local listed = status.hosts and status.hosts["github.com"]
  if listed == nil or #listed == 0 then
    return nil, "GitHub: gh is not logged in to github.com"
  end

  local accounts, errors = {}, {}
  for _, account in ipairs(listed) do
    local token
    if account.state ~= "success" then
      err = tostring(account.error or account.state)
    else
      token, err = run({
        "gh", "auth", "token", "--hostname", "github.com",
        "--user", account.login,
      })
    end
    if token == nil then
      errors[#errors + 1] = "GitHub account " .. tostring(account.login) ..
        ": " .. err
    else
      local entry = { login = account.login, token = token }
      if account.active then
        table.insert(accounts, 1, entry)
      else
        accounts[#accounts + 1] = entry
      end
    end
  end
  return accounts, errors
end

-- Runs `gh api` as an account from github_accounts and returns the decoded
-- JSON reply.
local function github_api(account, ...)
  local out, err = run({ "gh", "api", ... },
    { env = { GH_TOKEN = account.token } })
  if out == nil then return nil, err end
  local reply
  reply, err = rex.json.decode(out)
  if reply == nil then return nil, "unreadable reply: " .. err end
  return reply
end

-- The open GitHub issues that are one account's to work on, each as
-- { number, title, repository = { nameWithOwner } }:
--   - assigned to it, in any repository, an organization's included
--   - written by it, in any repository
--   - in a repository it owns, whoever wrote them and assigned or not
--
-- None of this uses GitHub's search, whose index can be minutes behind, so a
-- new issue or a new assignment shows at once. The limits are 100 assigned
-- issues, 50 written by the account, and 20 for each of the 100 repositories
-- it pushed to most recently.
local function github_account_issues(account)
  -- The REST list also returns pull requests, marked with a pull_request key.
  local assigned, err = github_api(account,
    "/issues?filter=assigned&state=open&per_page=100")
  if assigned == nil then return nil, err end

  local reply
  reply, err = github_api(account, "graphql", "-f", "query=" .. [[
    query {
      viewer {
        issues(first: 50, states: OPEN,
               orderBy: { field: UPDATED_AT, direction: DESC }) {
          nodes { number title repository { nameWithOwner } }
        }
        repositories(first: 100, ownerAffiliations: OWNER,
                     orderBy: { field: PUSHED_AT, direction: DESC }) {
          nodes {
            issues(first: 20, states: OPEN,
                   orderBy: { field: UPDATED_AT, direction: DESC }) {
              nodes { number title repository { nameWithOwner } }
            }
          }
        }
      }
    }
  ]])
  if reply == nil then return nil, err end
  if reply.data == nil or reply.data.viewer == nil then
    return nil, "reply has no viewer"
  end
  local viewer = reply.data.viewer

  local issues = {}
  local function add(number, title, repo)
    issues[#issues + 1] = {
      number = number, title = title, repository = { nameWithOwner = repo },
    }
  end

  for _, issue in ipairs(assigned) do
    if issue.pull_request == nil then
      add(issue.number, issue.title, issue.repository.full_name)
    end
  end
  for _, issue in ipairs(viewer.issues.nodes) do
    add(issue.number, issue.title, issue.repository.nameWithOwner)
  end
  for _, repo in ipairs(viewer.repositories.nodes) do
    for _, issue in ipairs(repo.issues.nodes) do
      add(issue.number, issue.title, issue.repository.nameWithOwner)
    end
  end
  return issues
end

-- The open GitHub issues that are yours to work on, from every account `gh`
-- is logged in to, and a list of messages, one for each account that could
-- not be read. Returns nil and a message when the accounts cannot be listed.
local function github_all_issues()
  local accounts, errors = github_accounts()
  if accounts == nil then return nil, errors end

  -- An issue can be in more than one list, and seen by more than one
  -- account; keep its first mention.
  local issues, seen = {}, {}
  for _, account in ipairs(accounts) do
    local found, err = github_account_issues(account)
    if found == nil then
      errors[#errors + 1] = "GitHub account " .. account.login .. ": " .. err
    else
      for _, issue in ipairs(found) do
        local key = issue.repository.nameWithOwner .. "#" .. issue.number
        if not seen[key] then
          seen[key] = true
          issues[#issues + 1] = issue
        end
      end
    end
  end
  return issues, errors
end

-- The rows of the issue picker. A tracker that could not be read becomes a
-- row that shows why, so the others, and typing a name, still work.
--
-- A Linear row's id is "linear:branch-name". GitHub issues are the ones
-- github_all_issues finds, and each row's id carries the repository so its
-- clone can be found: "github:owner/name:branch-name". The list is the same
-- from any machine, so it is also shown for a session on another host.
local function issue_items()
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
          id       = "linear:" .. issue_name(issue.identifier, issue.title),
          title    = issue.identifier .. "  " .. issue.title,
          subtitle = issue_name(issue.identifier, issue.title),
          detail   = issue.state and issue.state.name or nil,
          icon     = "tag",
        }
      end
    end
  end

  local issues, errors = github_all_issues()
  if issues == nil then
    add_failure("GitHub", errors)
  else
    -- An account that could not be read does not hide the others' issues.
    for _, err in ipairs(errors) do
      add_failure("GitHub", err)
    end
    for _, issue in ipairs(issues) do
      local id = tostring(issue.number)
      local repo = issue.repository.nameWithOwner
      items[#items + 1] = {
        id       = "github:" .. repo .. ":" .. issue_name(id, issue.title),
        title    = "#" .. id .. "  " .. issue.title,
        subtitle = issue_name(id, issue.title),
        detail   = repo,
        icon     = "tag",
      }
    end
  end

  return items
end

-- Whether dir, a directory on this machine, is inside a git work tree. Any
-- git failure other than "not a git repository" is an error, not a no.
local function in_repository(dir)
  -- LC_ALL=C keeps git's message in English so it can be recognised.
  local out, err = run(
    { "git", "-C", dir, "rev-parse", "--show-toplevel" },
    { env = { LC_ALL = "C" } })
  if out ~= nil then return true end
  if err:find("not a git repository", 1, true) then return false end
  error(err, 0)
end

-- Fails when there is no directory to start from and none can be asked for:
-- the repository picker lists this machine's repositories, which are not the
-- ones a session on another host would use.
local function need_local_picker(ctx)
  if ctx.server ~= nil then
    error("run this from a terminal inside the repository, " ..
      "or pick a GitHub issue", 0)
  end
end

-- The work stream name and repository directory for typed text, or nil when
-- the person cancelled the repository picker.
--
-- A Linear issue says nothing about its repository, so the repository is
-- always asked for. Anything else uses dir, the focused terminal's
-- repository, and asks only when there is none. A session on another host
-- cannot be asked (see need_local_picker) and keeps its terminal's directory.
local function typed_workstream(ctx, dir, text)
  if dir == nil then need_local_picker(ctx) end
  if dir == nil or (ctx.server == nil and linear_id(text) ~= nil) then
    dir = pick_repository("Repository for " .. text)
    if dir == nil then return nil end
  end
  return expand_name(ctx, dir, text), dir
end

-- Asks which work stream to open. Returns nil when the person cancelled, and
-- otherwise the name followed by where its repository is: a directory, or
-- for a GitHub issue nil and the repository as "owner/name".
--
-- The issue comes first. A GitHub issue is opened in the clone of its own
-- repository, whatever terminal is focused; the `workstream` shell function
-- finds the clone, on the machine that owns the session. A Linear issue is
-- followed by the repository picker. Typed text is handled by
-- typed_workstream. dir is the focused terminal's repository, or nil.
local function ask_workstream(ctx, dir)
  local items = issue_items()

  local answer, why, detail
  if #items == 0 then
    answer, why, detail = rex.ui.input{
      title       = "New work stream",
      placeholder = "branch name, INF-1234 or #12",
      confirm     = "Continue",
    }
    if answer ~= nil then answer = { text = answer } end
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

  if type(answer) ~= "string" then
    return typed_workstream(ctx, dir, answer.text)
  end

  if answer:sub(1, 6) == "error:" then error(answer:sub(7), 0) end

  local repo, name = answer:match("^github:([^:]+):(.+)$")
  if repo ~= nil then return name, nil, repo end

  name = answer:match("^linear:(.+)$")
  if name == nil then error("unexpected picker answer: " .. answer, 0) end
  if dir == nil then need_local_picker(ctx) end
  if ctx.server == nil then
    dir = pick_repository("Repository for " .. name)
    if dir == nil then return nil end
  end
  return name, dir
end

rex.action{
  name        = "workstream_new",
  title       = "Workstream: New Session…",
  description = "Open a session in a git worktree and start Claude Code there. Pick a GitHub issue to use the clone of its repository, a Linear issue and then a repository, or type a branch name for the focused terminal's repository.",
  keywords    = "worktree claude branch issue linear github",
  args        = { name = "string?", dry_run = "boolean?" },
  run         = function(ctx, args)
    -- dir is the focused terminal's directory when that is inside a
    -- repository, and nil otherwise, such as on the iOS session list. It is
    -- only used for a typed branch name or "#12": a GitHub issue from the
    -- list goes to the clone of its repository, and for a Linear issue, or
    -- when dir is nil, the repository is asked for.
    --
    -- The directory is checked, and the repositories are listed, on the
    -- machine running this file, so that only works when the new session
    -- will be on it too. A terminal on another host is taken at its word and
    -- nothing is asked. A GitHub issue works on any host, because its clone
    -- is found by the shell of the new session.
    local dir
    if ctx.block_id ~= nil then
      dir = focused_dir(ctx)
      if ctx.server == nil and not in_repository(dir) then dir = nil end
    end

    -- repo is set instead of dir for a GitHub issue from the list.
    local name, repo
    if args.name ~= nil then
      name, dir = typed_workstream(ctx, dir, args.name)
    else
      name, dir, repo = ask_workstream(ctx, dir)
    end
    if name == nil then return end

    -- The name and the repository are typed into a shell, so only accept
    -- what needs no quoting. git-workstream checks both again.
    if not name:match("^[%w][%w%._/-]*$") then
      error("invalid name '" .. name ..
        "': use letters, digits, '.', '_', '-' and '/'", 0)
    end
    if repo ~= nil and not repo:match("^[%w][%w%._-]*/[%w%._-]+$") then
      error("invalid repository '" .. repo .. "': expected owner/name", 0)
    end

    -- dry_run reports the name an issue would get without creating anything.
    if args.dry_run then return { name = name, dir = dir, repo = repo } end

    -- With a repository, the shell starts in the home directory and
    -- `workstream -r` moves to the clone.
    local command = "workstream -l "
    if repo ~= nil then command = command .. "-r " .. repo .. " " end
    command = command .. name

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
              initial_input = command .. "\n",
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
      -- The picker gives the title and each line of a row one line of
      -- about fifty characters, and cuts off what does not fit. So the
      -- title is a fixed question, and the path is split over the row: the
      -- worktree's name, then the directory it is in, shortened with ~.
      local home = os.getenv("HOME") or ""
      local shown = dir:gsub("/+$", "")
      if home ~= "" and shown:sub(1, #home + 1) == home .. "/" then
        shown = "~" .. shown:sub(#home + 1)
      end
      local parent, name = shown:match("^(.*)/([^/]+)$")
      local choice, why, detail = rex.ui.pick{
        title = "Remove this worktree and end the session?",
        items = {
          {
            id       = "finish",
            title    = name or shown,
            subtitle = parent and ("in " .. parent) or nil,
            icon     = "branch",
          },
        },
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
