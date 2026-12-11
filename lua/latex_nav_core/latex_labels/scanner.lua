local M = {}

-- How many preceding lines to inspect when inferring context for a bare \label{}
local LOOKBACK_SIZE = 8

---Extract a human-readable context string from a single line of LaTeX source.
---Priority order:
---  1. First brace group content  : \cmd{context}  or  \begin{env}{context}
---  2. First bracket group content: \cmd[context]
---  3. Command name alone         : \cmd
---  4. Raw text (truncated to 80 chars)
---@param line string
---@return string
local function extract_line_context(line)
  local trimmed = vim.trim(line)

  -- 1. First non-empty brace group
  local brace = trimmed:match("{(.-)}")
  if brace and vim.trim(brace) ~= "" then return vim.trim(brace) end

  -- 2. First bracket group (optional arguments like \Question[Short title])
  local bracket = trimmed:match("%[(.-)%]")
  if bracket and vim.trim(bracket) ~= "" then return vim.trim(bracket) end

  -- 3. Command name
  local cmd = trimmed:match("^\\(%a+)")
  if cmd then return "\\" .. cmd end

  -- 4. Raw text
  return trimmed:sub(1, 80)
end

---Walk a rolling lookback buffer (oldest-first) in reverse and return the
---context string from the first non-blank, non-comment line found.
---Returns "Label" if no useful line is found.
---@param buf table  List of lines, oldest at index 1.
---@return string
local function lookback_context(buf)
  for i = #buf, 1, -1 do
    local trimmed = vim.trim(buf[i])
    if trimmed ~= "" and trimmed:sub(1, 1) ~= "%" then
      return extract_line_context(trimmed)
    end
  end
  return "Label"
end

---Resolve an \include / \input argument to an absolute path.
---Appends ".tex" when no extension is present (standard LaTeX behaviour).
---@param root_dir string  Directory of the project root file.
---@param inc string       Raw argument from \include or \input.
---@return string
local function resolve_inc(root_dir, inc)
  local path = root_dir .. "/" .. vim.trim(inc)
  if not path:match("%.%w+$") then
    path = path .. ".tex"
  end
  return path
end

---Every match of `pattern` in `line`, left to right.
---
---`string.match` stops at the first, and a line routinely holds more than
---one of a thing: `\label{a}\label{b}`, or `\input{a}\input{b}`.
---@param line    string
---@param pattern string
---@return { s: integer, e: integer, caps: string[] }[]
local function find_all(line, pattern)
  local out, init = {}, 1
  while init <= #line do
    local found = { line:find(pattern, init) }
    local s, e = found[1], found[2]
    if not s then break end
    table.insert(out, { s = s, e = e, caps = { unpack(found, 3) } })
    -- max(): an empty match ends before it starts, and must still advance.
    init = math.max(s, e) + 1
  end
  return out
end

---Whether the span `m` overlaps any span in `taken`.
---@param taken { s: integer, e: integer }[]
---@param m     { s: integer, e: integer }
---@return boolean
local function overlaps(taken, m)
  for _, t in ipairs(taken) do
    if m.s <= t.e and t.s <= m.e then return true end
  end
  return false
end

---Recursively scan one file, appending label entries to `results`.
---@param filepath string   Absolute path to the file to scan.
---@param root_dir string   Directory of the project root (for resolving includes).
---@param config   table    Plugin configuration.
---@param results  table    Accumulator list.
---@param visited  table    Set of already-visited absolute paths (cycle guard).
local function scan(filepath, root_dir, config, results, visited)
  local abs_path = vim.fn.fnamemodify(filepath, ":p")

  if visited[abs_path] then return end
  visited[abs_path] = true

  local f = io.open(abs_path, "r")
  if not f then return end

  local lnum   = 0
  local recent = {}  -- Rolling lookback buffer (oldest at index 1)

  for line in f:lines() do
    lnum = lnum + 1

    -- Maintain rolling buffer (trim to LOOKBACK_SIZE)
    table.insert(recent, line)
    if #recent > LOOKBACK_SIZE then
      table.remove(recent, 1)
    end

    -- Everything on the line is collected first and handled left to right,
    -- so a file pulled in by \input lands between the labels on either side
    -- of it, as it does in the document.
    local events = {}

    -- 1. Recursion via \include / \input / \subfile
    if config.recursive then
      for _, cmd in ipairs({ "include", "input", "subfile" }) do
        for _, m in ipairs(find_all(line, "\\" .. cmd .. "%s*{(.-)}")) do
          local inc = m.caps[1]
          if inc and vim.trim(inc) ~= "" then
            table.insert(events, { s = m.s, include = resolve_inc(root_dir, inc) })
          end
        end
      end
    end

    -- 2. Pattern matching. Every match counts, not just the first, but a
    -- stretch of text gives at most one label: where two patterns match
    -- overlapping text, the earlier pattern in config.patterns has it.
    local taken = {}
    local context -- the standard lookback, computed once per line if needed
    for _, p in ipairs(config.patterns) do
      for _, m in ipairs(find_all(line, p.pattern)) do
        if not overlaps(taken, m) then
          local entry

          if p.type == "environment" then
            -- Expected format on one line: \begin{env}{Title}{label}
            local env, title, label = m.caps[1], m.caps[2], m.caps[3]
            local prefix = env and config.transformations[env]
            if prefix and label and vim.trim(label) ~= "" then
              entry = {
                line     = lnum,
                id       = prefix .. vim.trim(label),
                context  = (vim.trim(title or "") ~= "" and vim.trim(title)) or env,
                filename = abs_path,
              }
            end

          elseif p.type == "standard" then
            -- \label{id}  — context derived by looking back through recent lines
            local label = m.caps[1]
            if label and vim.trim(label) ~= "" then
              if not context then
                -- Lookback buffer excluding the current line
                local buf = {}
                for i = 1, #recent - 1 do
                  buf[i] = recent[i]
                end
                context = lookback_context(buf)
              end
              entry = {
                line     = lnum,
                id       = vim.trim(label),
                context  = context,
                filename = abs_path,
              }
            end
          end

          if entry then
            table.insert(taken, m)
            table.insert(events, { s = m.s, entry = entry })
          end
        end
      end
    end

    table.sort(events, function(a, b) return a.s < b.s end)
    for _, ev in ipairs(events) do
      if ev.include then
        scan(ev.include, root_dir, config, results, visited)
      else
        table.insert(results, ev.entry)
      end
    end
  end

  f:close()
end

---Scan a LaTeX project starting from `root_file`, recursively following
---\include and \input directives (when config.recursive is true).
---
---@param root_file string  Absolute path to the root .tex file.
---@param config    table   Plugin configuration.
---@return table  List of { line, id, context, filename }.
M.scan_project = function(root_file, config)
  local results  = {}
  local visited  = {}
  local root_dir = vim.fn.fnamemodify(root_file, ":h")
  scan(root_file, root_dir, config, results, visited)
  return results
end

return M
