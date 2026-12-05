-- branch.lua : écrire en "cartes" (heading + texte) dans du Markdown pur.
-- Inspiré du plugin Obsidian "Branch Writing". Aucune dépendance (render-markdown
-- est utilisé seulement s'il est installé, pour le toggle de rendu).
--
-- Une carte = un heading et tout ce qui est dessous jusqu'au prochain heading de
-- même niveau ou plus haut (donc ses sous-cartes suivent quand on la déplace).

local M = {}

local ns = vim.api.nvim_create_namespace("branch_numbers")
local cache = {}
local numbers_on = {}

---------------------------------------------------------------------------
-- Analyse du buffer
---------------------------------------------------------------------------

-- Liste des headings du buffer (hors frontmatter et blocs de code), mise en cache
-- par changedtick. Renvoie list, map (ligne -> niveau), fm (nb de lignes de frontmatter).
local function parse(buf)
  local tick = vim.b[buf].changedtick
  local c = cache[buf]
  if c and c.tick == tick then
    return c.list, c.map, c.fm
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local first = 1
  if lines[1] == "---" then
    for j = 2, #lines do
      if lines[j] == "---" or lines[j] == "..." then
        first = j + 1
        break
      end
    end
  end
  local list, map = {}, {}
  local fence
  for n = first, #lines do
    local l = lines[n]
    local f = l:match("^%s*(```)") or l:match("^%s*(~~~)")
    if f then
      if not fence then
        fence = f
      elseif f == fence then
        fence = nil
      end
    elseif not fence then
      local h, t = l:match("^(#+)%s+(.*)$")
      if h and #h <= 6 then
        list[#list + 1] = { line = n, level = #h, text = t }
        map[n] = #h
      end
    end
  end
  cache[buf] = { tick = tick, list = list, map = map, fm = first - 1 }
  return list, map, first - 1
end

local function current_index(list, row)
  local idx
  for i, h in ipairs(list) do
    if h.line <= row then
      idx = i
    else
      break
    end
  end
  return idx
end

-- Dernière ligne de la carte list[idx] (sous-cartes comprises).
local function section_end(list, idx, buf)
  local lvl = list[idx].level
  for k = idx + 1, #list do
    if list[k].level <= lvl then
      return list[k].line - 1
    end
  end
  return vim.api.nvim_buf_line_count(buf)
end

local function is_blank(s)
  return s:match("^%s*$") ~= nil
end

-- Sépare un bloc de lignes en (contenu, nb de lignes vides finales).
local function strip_trailing(block)
  local n = #block
  local t = 0
  while n > 0 and is_blank(block[n]) do
    n = n - 1
    t = t + 1
  end
  return vim.list_slice(block, 1, n), t
end

local function blanks(n)
  local r = {}
  for _ = 1, n do
    r[#r + 1] = ""
  end
  return r
end

---------------------------------------------------------------------------
-- Déplacer une carte
---------------------------------------------------------------------------

-- dir = 1 (vers le bas) ou -1 (vers le haut). Renvoie true si la carte a bougé.
local function move(dir, quiet)
  local buf = vim.api.nvim_get_current_buf()
  local list = parse(buf)
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local idx = current_index(list, row)
  if not idx then
    if not quiet then
      vim.notify("Branch : pas de carte ici", vim.log.levels.WARN)
    end
    return false
  end
  local lvl = list[idx].level
  local s = list[idx].line
  local e = section_end(list, idx, buf)

  local a_s, a_e, b_s, b_e -- deux blocs adjacents, A au-dessus de B
  if dir > 0 then
    local k = idx + 1
    while k <= #list and list[k].level > lvl do
      k = k + 1
    end
    if k > #list or list[k].level ~= lvl then
      if not quiet then
        vim.notify("Branch : déjà en bas", vim.log.levels.INFO)
      end
      return false
    end
    a_s, a_e, b_s, b_e = s, e, list[k].line, section_end(list, k, buf)
  else
    local j = idx - 1
    while j >= 1 and list[j].level > lvl do
      j = j - 1
    end
    if j < 1 or list[j].level ~= lvl then
      if not quiet then
        vim.notify("Branch : déjà en haut", vim.log.levels.INFO)
      end
      return false
    end
    a_s, a_e, b_s, b_e = list[j].line, s - 1, s, e
  end

  local A = vim.api.nvim_buf_get_lines(buf, a_s - 1, a_e, false)
  local B = vim.api.nvim_buf_get_lines(buf, b_s - 1, b_e, false)
  local Ac, sepA = strip_trailing(A)
  local Bc, sepB = strip_trailing(B)
  -- Les séparateurs gardent leur place : celui du haut reste entre les deux blocs,
  -- celui du bas reste en fin de zone (évite de casser les lignes vides).
  local out = {}
  vim.list_extend(out, Bc)
  vim.list_extend(out, blanks(sepA))
  vim.list_extend(out, Ac)
  vim.list_extend(out, blanks(sepB))
  vim.api.nvim_buf_set_lines(buf, a_s - 1, b_e, false, out)

  local offset = row - s
  local new_row
  if dir > 0 then
    new_row = a_s + #Bc + sepA + offset
  else
    new_row = a_s + offset
  end
  vim.api.nvim_win_set_cursor(0, { new_row, 0 })
  return true
end

function M.move_down()
  move(1)
end
function M.move_up()
  move(-1)
end
function M.move_bottom()
  local n = 0
  while move(1, true) and n < 1000 do
    n = n + 1
  end
end
function M.move_top()
  local n = 0
  while move(-1, true) and n < 1000 do
    n = n + 1
  end
end

---------------------------------------------------------------------------
-- Niveau (promouvoir / rétrograder, avec les sous-cartes)
---------------------------------------------------------------------------

local function shift_level(delta)
  local buf = vim.api.nvim_get_current_buf()
  local list = parse(buf)
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local idx = current_index(list, row)
  if not idx then
    return
  end
  local e = section_end(list, idx, buf)
  local maxl = 0
  for k = idx, #list do
    if list[k].line > e then
      break
    end
    maxl = math.max(maxl, list[k].level)
  end
  if delta < 0 and list[idx].level + delta < 1 then
    vim.notify("Branch : déjà au niveau 1", vim.log.levels.INFO)
    return
  end
  if delta > 0 and maxl + delta > 6 then
    vim.notify("Branch : niveau 6 atteint", vim.log.levels.INFO)
    return
  end
  for k = idx, #list do
    local h = list[k]
    if h.line > e then
      break
    end
    local l = vim.api.nvim_buf_get_lines(buf, h.line - 1, h.line, false)[1]
    vim.api.nvim_buf_set_lines(
      buf,
      h.line - 1,
      h.line,
      false,
      { string.rep("#", h.level + delta) .. l:sub(h.level + 1) }
    )
  end
end

function M.promote()
  shift_level(-1)
end
function M.demote()
  shift_level(1)
end

---------------------------------------------------------------------------
-- Créer une carte
---------------------------------------------------------------------------

local function add(kind)
  local buf = vim.api.nvim_get_current_buf()
  local list = parse(buf)
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local idx = current_index(list, row)
  local lvl, at
  if not idx then
    lvl = 1
    at = vim.api.nvim_buf_line_count(buf)
  else
    lvl = list[idx].level + (kind == "child" and 1 or 0)
    if lvl > 6 then
      vim.notify("Branch : niveau 6 atteint", vim.log.levels.INFO)
      return
    end
    at = section_end(list, idx, buf)
  end
  -- on se place après la dernière ligne non vide de la carte
  local lines = vim.api.nvim_buf_get_lines(buf, 0, at, false)
  while at > 0 and is_blank(lines[at]) do
    at = at - 1
  end
  local prefix = string.rep("#", lvl) .. " "
  vim.api.nvim_buf_set_lines(buf, at, at, false, { "", prefix })
  vim.api.nvim_win_set_cursor(0, { at + 2, #prefix })
  vim.cmd("startinsert!")
end

function M.add_sibling()
  add("sibling")
end
function M.add_child()
  add("child")
end

---------------------------------------------------------------------------
-- Navigation
---------------------------------------------------------------------------

function M.next_heading()
  local list = parse(vim.api.nvim_get_current_buf())
  local row = vim.api.nvim_win_get_cursor(0)[1]
  for _, h in ipairs(list) do
    if h.line > row then
      vim.api.nvim_win_set_cursor(0, { h.line, 0 })
      return
    end
  end
end

function M.prev_heading()
  local list = parse(vim.api.nvim_get_current_buf())
  local row = vim.api.nvim_win_get_cursor(0)[1]
  for i = #list, 1, -1 do
    if list[i].line < row then
      vim.api.nvim_win_set_cursor(0, { list[i].line, 0 })
      return
    end
  end
end

function M.parent()
  local list = parse(vim.api.nvim_get_current_buf())
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local idx = current_index(list, row)
  if not idx then
    return
  end
  for j = idx - 1, 1, -1 do
    if list[j].level < list[idx].level then
      vim.api.nvim_win_set_cursor(0, { list[j].line, 0 })
      return
    end
  end
end

function M.outline()
  local buf = vim.api.nvim_get_current_buf()
  local list = parse(buf)
  local items = {}
  for _, h in ipairs(list) do
    items[#items + 1] = {
      bufnr = buf,
      lnum = h.line,
      text = string.rep("  ", h.level - 1) .. h.text,
    }
  end
  vim.fn.setloclist(0, {}, " ", { title = "Plan", items = items })
  vim.cmd("lopen")
end

---------------------------------------------------------------------------
-- Vue : folds sur les headings ("cartes"), rendu, numéros de section
---------------------------------------------------------------------------

function M.foldexpr(lnum)
  local buf = vim.api.nvim_get_current_buf()
  local _, map, fm = parse(buf)
  if lnum <= fm then
    return "0"
  end
  local lvl = map[lnum]
  if lvl then
    return ">" .. lvl
  end
  return "="
end

function M.foldtext()
  local line = vim.fn.getline(vim.v.foldstart)
  local n = vim.v.foldend - vim.v.foldstart
  return line .. "  ··· " .. n
end

local cards_level = 1
local depth_cycle = { 99, 0, 1, 2, 3 }

-- Cartes <-> document ouvert.
function M.toggle_cards()
  if vim.wo.foldlevel >= 99 then
    vim.wo.foldlevel = cards_level
    vim.notify("Branch : vue cartes (niveau " .. cards_level .. ")")
  else
    vim.wo.foldlevel = 99
    vim.notify("Branch : document ouvert")
  end
end

-- Cycle de profondeur : ouvert -> titres seuls -> 1 -> 2 -> 3 -> ouvert.
function M.cycle_depth()
  local cur = vim.wo.foldlevel
  local nxt = depth_cycle[1]
  for i, v in ipairs(depth_cycle) do
    if v == cur then
      nxt = depth_cycle[(i % #depth_cycle) + 1]
    end
  end
  vim.wo.foldlevel = nxt
  if nxt > 0 and nxt < 99 then
    cards_level = nxt
  end
  vim.notify("Branch : profondeur " .. (nxt >= 99 and "tout" or tostring(nxt)))
end

function M.toggle_render()
  local ok, rm = pcall(require, "render-markdown")
  if not ok then
    vim.notify("Branch : render-markdown absent", vim.log.levels.WARN)
    return
  end
  rm.buf_toggle()
end

local function draw_numbers(buf)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  local list = parse(buf)
  local counters = { 0, 0, 0, 0, 0, 0 }
  for _, h in ipairs(list) do
    counters[h.level] = counters[h.level] + 1
    for l = h.level + 1, 6 do
      counters[l] = 0
    end
    local parts = {}
    for l = 1, h.level do
      if counters[l] > 0 then
        parts[#parts + 1] = counters[l]
      end
    end
    pcall(vim.api.nvim_buf_set_extmark, buf, ns, h.line - 1, h.level + 1, {
      virt_text = { { table.concat(parts, ".") .. " ", "Comment" } },
      virt_text_pos = "inline",
    })
  end
end

function M.toggle_numbers()
  local buf = vim.api.nvim_get_current_buf()
  numbers_on[buf] = not numbers_on[buf]
  if numbers_on[buf] then
    draw_numbers(buf)
    vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "BufWritePost" }, {
      buffer = buf,
      group = vim.api.nvim_create_augroup("branch_numbers_" .. buf, { clear = true }),
      callback = function()
        if numbers_on[buf] then
          draw_numbers(buf)
        end
      end,
    })
  else
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    pcall(vim.api.nvim_del_augroup_by_name, "branch_numbers_" .. buf)
  end
end

---------------------------------------------------------------------------
-- Raccourcis et mise en place
---------------------------------------------------------------------------

local function attach(buf)
  vim.api.nvim_buf_call(buf, function()
    vim.opt_local.foldmethod = "expr"
    vim.opt_local.foldexpr = "v:lua.require'branch'.foldexpr(v:lnum)"
    vim.opt_local.foldtext = "v:lua.require'branch'.foldtext()"
    vim.opt_local.foldlevel = 99
    vim.opt_local.foldenable = true
    vim.opt_local.fillchars:append({ fold = " " })
  end)

  local function map(modes, lhs, fn, desc)
    vim.keymap.set(modes, lhs, fn, { buffer = buf, silent = true, desc = "Branch : " .. desc })
  end

  -- Créer
  map("n", "<leader>bs", M.add_sibling, "nouvelle carte (même niveau)")
  map("n", "<leader>bc", M.add_child, "nouvelle sous-carte")
  map({ "n", "i" }, "<A-CR>", M.add_sibling, "nouvelle carte (même niveau)")

  -- Déplacer (avec les sous-cartes)
  map("n", "<leader>bj", M.move_down, "descendre la carte")
  map("n", "<leader>bk", M.move_up, "monter la carte")
  map("n", "<leader>bJ", M.move_bottom, "carte tout en bas")
  map("n", "<leader>bK", M.move_top, "carte tout en haut")
  map("n", "<A-j>", M.move_down, "descendre la carte")
  map("n", "<A-k>", M.move_up, "monter la carte")
  map("n", "<A-J>", M.move_bottom, "carte tout en bas")
  map("n", "<A-K>", M.move_top, "carte tout en haut")

  -- Niveau
  map("n", "<leader>bh", M.promote, "promouvoir (niveau - 1)")
  map("n", "<leader>bl", M.demote, "rétrograder (niveau + 1)")
  map("n", "<A-h>", M.promote, "promouvoir (niveau - 1)")
  map("n", "<A-l>", M.demote, "rétrograder (niveau + 1)")

  -- Navigation
  map("n", "]]", M.next_heading, "carte suivante")
  map("n", "[[", M.prev_heading, "carte précédente")
  map("n", "<leader>bu", M.parent, "carte parente")
  map("n", "<leader>bo", M.outline, "plan (liste des cartes)")

  -- Vue
  map("n", "<leader>bt", M.toggle_cards, "toggle cartes / document")
  map("n", "<leader>bf", M.cycle_depth, "profondeur des cartes")
  map("n", "<leader>br", M.toggle_render, "toggle rendu markdown")
  map("n", "<leader>bN", M.toggle_numbers, "toggle numéros de section")
end

function M.setup()
  local group = vim.api.nvim_create_augroup("branch_writing", { clear = true })
  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = "markdown",
    callback = function(ev)
      attach(ev.buf)
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(ev)
      cache[ev.buf] = nil
      numbers_on[ev.buf] = nil
    end,
  })
end

return M
