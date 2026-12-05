-- daily_calendar.lua : calendrier mensuel des daily notes.
-- Utilise le même emplacement que obsidian.nvim : <vault>/<folder>/<format>.md
-- soit ~/Garden/4 Journal/2026/12/2026-12-05 Sat.md

local M = {}

local cfg = {
  vault = "~/Garden",
  folder = "4 Journal",
  -- %Y %m %d et %a (jour abrégé EN, comme dans le vault : "Sat")
  format = "%Y/%m/%Y-%m-%d %a",
}

local DAYS = { "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" }
local DAYS_FR = { "Lu", "Ma", "Me", "Je", "Ve", "Sa", "Di" }
local MONTHS = {
  "Janvier", "Février", "Mars", "Avril", "Mai", "Juin",
  "Juillet", "Août", "Septembre", "Octobre", "Novembre", "Décembre",
}

local ns = vim.api.nvim_create_namespace("daily_calendar")

---------------------------------------------------------------------------
-- Dates
---------------------------------------------------------------------------

-- Date à midi (évite les soucis de changement d'heure).
local function ts(y, m, d)
  return os.time({ year = y, month = m, day = d, hour = 12 })
end

local function days_in_month(y, m)
  return os.date("*t", ts(y, m + 1, 0)).day
end

-- 1 = lundi ... 7 = dimanche
local function iso_wday(y, m, d)
  local w = os.date("*t", ts(y, m, d)).wday -- 1 = dimanche
  return (w + 5) % 7 + 1
end

local function add_days(t, n)
  return os.date("*t", ts(t.year, t.month, t.day + n))
end

local function note_path(t)
  local rel = cfg.format
    :gsub("%%Y", string.format("%04d", t.year))
    :gsub("%%m", string.format("%02d", t.month))
    :gsub("%%d", string.format("%02d", t.day))
    :gsub("%%a", DAYS[iso_wday(t.year, t.month, t.day)])
  return vim.fn.expand(cfg.vault) .. "/" .. cfg.folder .. "/" .. rel .. ".md"
end

local function exists(t)
  return vim.uv.fs_stat(note_path(t)) ~= nil
end

-- Date de la note ouverte si c'est une daily note, sinon nil.
local function date_of_buffer(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  local y, m, d = name:match("(%d%d%d%d)%-(%d%d)%-(%d%d) %a%a%a%.md$")
  if y and name:find(vim.fn.expand(cfg.vault) .. "/" .. cfg.folder, 1, true) then
    return { year = tonumber(y), month = tonumber(m), day = tonumber(d) }
  end
end

---------------------------------------------------------------------------
-- Ouvrir une note (ne l'écrit sur disque qu'au :w si elle n'existe pas)
---------------------------------------------------------------------------

function M.open(t, cmd)
  local path = note_path(t)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local is_new = vim.uv.fs_stat(path) == nil
  vim.cmd((cmd or "edit") .. " " .. vim.fn.fnameescape(path))
  if is_new and vim.api.nvim_buf_line_count(0) == 1 and vim.fn.getline(1) == "" then
    local id = vim.fn.fnamemodify(path, ":t:r")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, {
      "---",
      "id: " .. id,
      "aliases: []",
      "tags: []",
      "---",
      "",
    })
    vim.api.nvim_win_set_cursor(0, { 6, 0 })
    vim.notify("Nouvelle note du jour (pas encore enregistrée) : " .. id)
  end
end

function M.today()
  M.open(os.date("*t"))
end

-- Note du jour d'avant / d'après (par rapport à la note ouverte, sinon aujourd'hui).
function M.step(n)
  local cur = date_of_buffer(0) or os.date("*t")
  M.open(add_days(cur, n))
end

-- Prochaine / précédente note qui existe vraiment (saute les jours vides).
function M.step_existing(n)
  local cur = date_of_buffer(0) or os.date("*t")
  for i = 1, 400 do
    local t = add_days(cur, n * i)
    if exists(t) then
      M.open(t)
      return
    end
  end
  vim.notify("Aucune autre note du jour trouvée", vim.log.levels.INFO)
end

---------------------------------------------------------------------------
-- Fenêtre calendrier
---------------------------------------------------------------------------

local state = {}

local function render()
  local y, m = state.year, state.month
  local buf = state.buf
  local today = os.date("*t")
  local lines = {}
  local title = string.format("%s %d", MONTHS[m], y)
  local pad = math.floor((20 - vim.fn.strdisplaywidth(title)) / 2)
  lines[1] = " " .. string.rep(" ", math.max(pad, 0)) .. title
  lines[2] = " " .. table.concat(DAYS_FR, " ")
  local marks = {}
  local first = iso_wday(y, m, 1)
  local n = days_in_month(y, m)
  local row = {}
  for _ = 1, first - 1 do
    row[#row + 1] = "  "
  end
  local rownum = 3
  for d = 1, n do
    row[#row + 1] = string.format("%2d", d)
    local col = (#row - 1) * 3 + 1
    local t = { year = y, month = m, day = d }
    local hl
    if exists(t) then
      hl = "DailyCalNote"
    end
    if d == today.day and m == today.month and y == today.year then
      hl = "DailyCalToday"
    end
    if hl then
      marks[#marks + 1] = { rownum - 1, col, col + 2, hl }
    end
    if #row == 7 or d == n then
      lines[rownum] = " " .. table.concat(row, " ")
      row = {}
      rownum = rownum + 1
    end
  end
  while #lines < 8 do
    lines[#lines + 1] = ""
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = " ⏎ ouvrir  h/l jour  j/k sem."
  lines[#lines + 1] = " H/L mois  t auj.  q fermer"

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  vim.api.nvim_buf_add_highlight(buf, ns, "Title", 0, 0, -1)
  vim.api.nvim_buf_add_highlight(buf, ns, "Comment", 1, 0, -1)
  vim.api.nvim_buf_add_highlight(buf, ns, "Comment", #lines - 2, 0, -1)
  vim.api.nvim_buf_add_highlight(buf, ns, "Comment", #lines - 1, 0, -1)
  for _, mk in ipairs(marks) do
    vim.api.nvim_buf_add_highlight(buf, ns, mk[4], mk[1], mk[2], mk[3])
  end
  -- curseur sur le jour sélectionné
  local w = iso_wday(y, m, state.day)
  local r = 3 + math.floor((first - 1 + state.day - 1) / 7)
  local c = 1 + (w - 1) * 3
  vim.api.nvim_win_set_cursor(state.win, { r, c })
end

local function clamp_day()
  state.day = math.min(state.day, days_in_month(state.year, state.month))
end

local function select(t)
  state.year, state.month, state.day = t.year, t.month, t.day
  render()
end

local function move_days(n)
  select(add_days({ year = state.year, month = state.month, day = state.day }, n))
end

local function move_month(n)
  local t = os.date("*t", ts(state.year, state.month + n, 1))
  state.year, state.month = t.year, t.month
  clamp_day()
  render()
end

function M.close()
  if state.win and vim.api.nvim_win_is_valid(state.win) then
    vim.api.nvim_win_close(state.win, true)
  end
  state.win = nil
end

local function pick(cmd)
  local t = { year = state.year, month = state.month, day = state.day }
  M.close()
  M.open(t, cmd)
end

function M.toggle()
  if state.win and vim.api.nvim_win_is_valid(state.win) then
    M.close()
    return
  end
  vim.api.nvim_set_hl(0, "DailyCalNote", { default = true, bold = true, underline = true })
  vim.api.nvim_set_hl(0, "DailyCalToday", { default = true, reverse = true, bold = true })

  local start = date_of_buffer(0) or os.date("*t")
  state.buf = vim.api.nvim_create_buf(false, true)
  vim.bo[state.buf].bufhidden = "wipe"
  vim.bo[state.buf].filetype = "dailycalendar"
  state.win = vim.api.nvim_open_win(state.buf, true, {
    relative = "editor",
    width = 24,
    height = 11,
    row = math.floor((vim.o.lines - 11) / 2),
    col = math.floor((vim.o.columns - 24) / 2),
    style = "minimal",
    border = "rounded",
    title = "  Journal ",
    title_pos = "center",
  })
  vim.wo[state.win].cursorline = false
  select(start)

  local function map(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = state.buf, nowait = true, silent = true })
  end
  map("h", function() move_days(-1) end)
  map("l", function() move_days(1) end)
  map("<Left>", function() move_days(-1) end)
  map("<Right>", function() move_days(1) end)
  map("j", function() move_days(7) end)
  map("k", function() move_days(-7) end)
  map("<Down>", function() move_days(7) end)
  map("<Up>", function() move_days(-7) end)
  map("H", function() move_month(-1) end)
  map("L", function() move_month(1) end)
  map("[", function() move_month(-1) end)
  map("]", function() move_month(1) end)
  map("t", function() select(os.date("*t")) end)
  map("<CR>", function() pick("edit") end)
  map("s", function() pick("split") end)
  map("v", function() pick("vsplit") end)
  map("q", M.close)
  map("<Esc>", M.close)
  -- clic souris : sélectionne le jour sous le curseur et ouvre
  map("<LeftMouse>", function()
    local pos = vim.fn.getmousepos()
    if pos.winid ~= state.win then
      return
    end
    local line = vim.api.nvim_buf_get_lines(state.buf, pos.line - 1, pos.line, false)[1] or ""
    local first = iso_wday(state.year, state.month, 1)
    local slot = math.floor((pos.column - 2) / 3)
    if pos.line < 3 or slot < 0 or slot > 6 or line:sub(1, 1) ~= " " then
      return
    end
    local d = (pos.line - 3) * 7 + slot + 1 - (first - 1)
    if d >= 1 and d <= days_in_month(state.year, state.month) then
      state.day = d
      pick("edit")
    end
  end)
end

---------------------------------------------------------------------------

function M.setup(opts)
  cfg = vim.tbl_extend("force", cfg, opts or {})
  local map = vim.keymap.set
  map("n", "<leader>dc", M.toggle, { silent = true, desc = "Calendrier des daily notes" })
  map("n", "<leader>d[", function() M.step(-1) end, { silent = true, desc = "Daily note du jour d'avant" })
  map("n", "<leader>d]", function() M.step(1) end, { silent = true, desc = "Daily note du jour d'après" })
  map("n", "<leader>d{", function() M.step_existing(-1) end, { silent = true, desc = "Daily note existante précédente" })
  map("n", "<leader>d}", function() M.step_existing(1) end, { silent = true, desc = "Daily note existante suivante" })
  vim.api.nvim_create_user_command("DailyCalendar", M.toggle, {})
end

return M
