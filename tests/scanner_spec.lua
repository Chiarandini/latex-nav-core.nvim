-- Run with: tests/run.sh

local scanner = require("latex_nav_core.latex_labels.scanner")

local CONFIG = {
  recursive = true,
  transformations = { thm = "th:" },
  patterns = {
    { pattern = "\\begin{(%w+)}{(.-)}{(.-)}", type = "environment" },
    { pattern = "\\label{(.-)}", type = "standard" },
  },
}

--- Write `files` (name -> lines) into a fresh directory and return the
--- absolute path of the first name given.
local function project(files)
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  for name, lines in pairs(files) do
    vim.fn.writefile(lines, dir .. "/" .. name)
  end
  return dir
end

local function ids(results)
  return vim.tbl_map(function(e) return e.id end, results)
end

describe("scanner.scan_project", function()
  it("finds every \\label on a line, in order", function()
    local dir = project({ ["main.tex"] = {
      "\\section{Intro}",
      "\\label{here1}\\label{here2}",
    } })
    local results = scanner.scan_project(dir .. "/main.tex", CONFIG)
    assert.same({ "here1", "here2" }, ids(results))
    assert.equal(2, results[1].line)
    assert.equal(2, results[2].line)
    assert.equal("Intro", results[2].context)
  end)

  it("keeps a \\label that shares its line with a theorem", function()
    local dir = project({ ["main.tex"] = {
      "\\begin{thm}{Snake}{snakeLem}\\label{eq:snake}",
    } })
    local results = scanner.scan_project(dir .. "/main.tex", CONFIG)
    assert.same({ "th:snakeLem", "eq:snake" }, ids(results))
  end)

  it("gives overlapping text to the earlier pattern only", function()
    local dir = project({ ["main.tex"] = { "\\label{a}" } })
    local config = vim.tbl_extend("force", CONFIG, { patterns = {
      { pattern = "\\label{(.-)}", type = "standard" },
      { pattern = "{(.-)}", type = "standard" },
    } })
    assert.same({ "a" }, ids(scanner.scan_project(dir .. "/main.tex", config)))
  end)

  it("does not let an untransformed environment hide a label", function()
    local dir = project({ ["main.tex"] = {
      "\\begin{tcolorbox}{x}{y}\\label{box}",
    } })
    assert.same({ "box" }, ids(scanner.scan_project(dir .. "/main.tex", CONFIG)))
  end)

  it("follows every \\input on a line, in document order", function()
    local dir = project({
      ["main.tex"] = { "\\label{before}\\input{a}\\input{b}\\label{after}" },
      ["a.tex"] = { "\\label{in-a}" },
      ["b.tex"] = { "\\label{in-b}" },
    })
    local results = scanner.scan_project(dir .. "/main.tex", CONFIG)
    assert.same({ "before", "in-a", "in-b", "after" }, ids(results))
  end)
end)
