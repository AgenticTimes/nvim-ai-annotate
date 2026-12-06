-- annotate 测试套件: nvim --headless -u NONE -l tests/qa_test.lua

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
vim.opt.runtimepath:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path

local M = {}

M.root = root

function M.assert_truthy(v, msg)
  if not v then
    error(msg or "assertion failed", 2)
  end
end

function M.assert_eq(a, b, msg)
  if a ~= b then
    error(("%s: %s != %s"):format(msg or "assert_eq", tostring(a), tostring(b)), 2)
  end
end

-- 造一个临时 git 项目，返回 root
function M.temp_project()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  vim.fn.mkdir(dir .. "/.git", "p")
  local f = io.open(dir .. "/.git/HEAD", "w")
  f:write("ref: refs/heads/main\n")
  f:close()
  return dir
end

-- 在项目里开一个文件 buffer
function M.open_buf(dir, rel, lines)
  local path = dir .. "/" .. rel
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  if lines then
    local out = io.open(path, "w")
    out:write(table.concat(lines, "\n") .. "\n")
    out:close()
  end
  local b = vim.fn.bufadd(path)
  vim.fn.bufload(b)
  vim.api.nvim_set_current_buf(b)
  vim.api.nvim_win_set_buf(0, b)
  return b
end

return M
