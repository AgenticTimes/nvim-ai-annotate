-- annotate: 代码内 AI 问答注释（受 punchlist.nvim 启发）
-- 注释锚定在行/选区上（extmark 跟随编辑移动），AI 回答直接渲染为 virtual
-- text，持久化到项目目录，重开文件后依然可见。支持多轮追问优化答案。
--
-- 数据: <git-root>/.annotate/qa.json
-- 键位: <localleader>z 家族（注释）（,za 提问 / ,zp 查看 / ,zx 删除 / ,zr 重新锚定…）

local store = require("annotate.store")
local render = require("annotate.render")
local ai = require("annotate.ai")
local ui = require("annotate.ui")

local M = {}

---@class annotate.Options
---@field data_dir? string     注释目录（相对 git root），默认 ".annotate"
---@field model? string        传给 pi 的 --model，默认用 pi 全局默认模型
---@field keymaps? boolean     默认 true，注册 <localleader>z 家族
---@field wrap_width_max? number  virt_lines 换行最大宽度，默认 88
---@field tools? string|false  传给 pi 的 --tools 只读工具白名单；nil=默认只读集，
---                            false=完全禁用工具（--no-tools）
local opts = {
  data_dir = ".annotate",
  model = nil,
  keymaps = true,
  wrap_width_max = 88,
  tools = nil,
}

-- ── 范围与定位 ────────────────────────────────────────────────────

---取可视或普通模式下的行范围（0-based, 闭区间）。`range` 显式给出时直接用。
---@return integer buf, integer s, integer e
local function current_range(range)
  local buf = vim.api.nvim_get_current_buf()
  if range then
    return buf, range[1], range[2]
  end
  local mode = vim.fn.mode()
  local s, e
  if mode == "v" or mode == "V" or mode == "\22" then
    s = vim.fn.line("v") - 1
    e = vim.fn.line(".") - 1
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "n", false)
  else
    s = vim.fn.line(".") - 1
    e = s
  end
  if s > e then
    s, e = e, s
  end
  return buf, s, e
end

---entry 的实际起始行（优先 extmark 实时位置）
function M.entry_start(en)
  if en.mark and vim.api.nvim_buf_is_valid(en.buf) then
    local ok, pos = pcall(vim.api.nvim_buf_get_extmark_by_id, en.buf, render.ns(), en.mark, {})
    -- 不存在的 mark（如 JSON 里泄漏的失效 id）返回空表 {}，必须检查 pos[1]
    if ok and pos and pos[1] then
      return pos[1]
    end
  end
  return en.start
end

---行上的现有注释 entry（start..end 覆盖 `row` 即命中）
function M.entry_at(buf, row)
  for _, en in ipairs(store.entries_for(buf)) do
    local start = M.entry_start(en)
    if start and row >= start and row <= store.entry_end(en, start) then
      return en
    end
  end
  return nil
end

function M.at_cursor(buf)
  return M.entry_at(buf or vim.api.nvim_get_current_buf(), vim.fn.line(".") - 1)
end

-- ── 入口: 在当前行/选区上提问（行上已有注释则进入追问优化） ──────────

---发起提问/追问。`question` 为 nil 时弹输入框；给出时直接执行（测试/命令用）。
---@param question? string
---@param range? integer[]  0-based {s,e}，显式指定锚定范围
function M.ask(question, range)
  local buf, s, e = current_range(range)
  local existing = M.entry_at(buf, s)
  local entry = existing

  local function submit(q)
    q = vim.trim(q or "")
    -- 空提交：新注释默认问"解释这段代码"（选中即提问的工作流）
    if q == "" then
      if entry then
        return
      end
      q = (e and e > s) and "解释这段代码：做什么、怎么做的" or "解释这行代码"
    end
    if entry then
      store.add_round(entry, q)
    else
      entry = store.add_entry(buf, s, e, q)
    end
    store.save()
    render.entry(entry)
    ai.ask(entry, function()
      -- 回答/失败也要落盘：否则重启后丢答案
      store.save()
      render.entry(entry)
      vim.notify(("annotate: %s"):format(entry.error and "AI 调用失败，,za 可重试" or "回答完成"),
        entry.error and vim.log.levels.ERROR or vim.log.levels.INFO)
      -- 回答完成不再自动弹浮框（需要查看用 ,qp peek）
    end)
  end

  if question then
    submit(question)
  else
    -- 新提问时展示锚定的代码预览：明确"将要问的是什么"
    local preview = nil
    if not entry and buf and vim.api.nvim_buf_is_valid(buf) then
      local n = math.min((e or s) - s + 1, 3)
      local lines = vim.api.nvim_buf_get_lines(buf, s, s + n, false)
      local joined = table.concat(lines, " ⏎ ")
      if vim.fn.strdisplaywidth(joined) > 60 then
        joined = vim.fn.strcharpart(joined, 0, 59) .. "…"
      end
      local rel = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ":.")
      preview = ("锚定 %s:%d-%d\n%s"):format(rel, s + 1, (e or s) + 1, joined)
    end
    ui.input({
      title = entry and " annotate · 追问优化 " or " annotate · 提问 ",
      hint = (entry and "在原问答基础上继续追问（上下文自动带上）")
        or preview
        or "回车提交 · Ctrl-J 换行 · 空提交 = 解释这段代码",
      on_submit = submit,
    })
  end
  return entry
end

-- ── 其余操作 ──────────────────────────────────────────────────────

function M.peek()
  local en = M.at_cursor()
  if not en then
    vim.notify("annotate: 此行没有注释", vim.log.levels.WARN)
    return
  end
  ui.peek(en)
end

-- ── 复制（,zy / :AnnotateCopy）: 注释内容无法 yank（是 virtual text），
--    这里把全部问答轮次拼成纯文本放进系统剪贴板 ────────────────────

---当前注释的可复制纯文本（位置头 + 每轮 问/答）
local function entry_text(en)
  local start = M.entry_start(en)
  local out = {
    ("%s:%d-%d"):format(en.path, start + 1, store.entry_end(en, start) + 1),
  }
  for i, r in ipairs(en.rounds or {}) do
    out[#out + 1] = ""
    out[#out + 1] = ("轮次 %d"):format(i)
    out[#out + 1] = "问: " .. (r.q or "")
    local a = r.a
    if a == nil then
      a = r.err and ("⚠ " .. r.err) or "⏳ 思考中…"
    end
    out[#out + 1] = "答: " .. a
  end
  return table.concat(out, "\n")
end

---当前光标注释的可读文本（全部轮次）；无注释返回 nil。
---供复制 / 打开 pi 聊天预填输入框等外部集成使用。
function M.text()
  local en = M.at_cursor()
  if not en then
    return nil
  end
  return entry_text(en)
end

function M.copy()
  local text = M.text()
  if not text then
    vim.notify("annotate: 此行没有注释", vim.log.levels.WARN)
    return
  end
  local en = M.at_cursor()
  local has_clip = vim.fn.has("clipboard") == 1
  if has_clip then
    pcall(vim.fn.setreg, "+", text, "v")
  end
  pcall(vim.fn.setreg, '"', text, "v")
  local n = #(en.rounds or {})
  vim.notify(
    has_clip and ("annotate: 已复制 %d 轮问答到系统剪贴板"):format(n)
      or ("annotate: 已复制 %d 轮问答到寄存器 \"（无系统剪贴板）"):format(n),
    vim.log.levels.INFO)
end

-- ── 打开 DeepSeek（,qw）: 复制段落代码+全部问答到系统剪贴板，并打开网页 ──

---把当前注释所在段落的代码 + 问答复制到系统剪贴板，并打开 chat.deepseek.com，
---方便直接粘贴追问（DeepSeek 网页不读剪贴板，需手动 Cmd+V）。
function M.deepseek()
  local en = M.at_cursor()
  if not en then
    vim.notify("annotate: 此行没有注释", vim.log.levels.WARN)
    return
  end
  local start = M.entry_start(en)
  local e = store.entry_end(en, start)
  local parts = { "请根据下面的代码和已有的问答继续解答。", "" }
  if en.buf and vim.api.nvim_buf_is_valid(en.buf) then
    local code = vim.api.nvim_buf_get_lines(en.buf, start, e + 1, false)
    parts[#parts + 1] = ("文件: %s:%d-%d"):format(en.path, start + 1, e + 1)
    parts[#parts + 1] = "```"
    for _, l in ipairs(code) do
      parts[#parts + 1] = l
    end
    parts[#parts + 1] = "```"
    parts[#parts + 1] = ""
  end
  parts[#parts + 1] = entry_text(en)
  local text = table.concat(parts, "\n")

  local has_clip = vim.fn.has("clipboard") == 1
  if has_clip then
    pcall(vim.fn.setreg, "+", text, "v")
  end
  pcall(vim.fn.setreg, '"', text, "v")

  local url = "https://chat.deepseek.com"
  local opened = false
  if vim.ui and vim.ui.open then
    local ok, obj = pcall(vim.ui.open, url)
    opened = ok and obj ~= nil
  end
  if not opened then
    local cmd = vim.fn.has("mac") == 1 and { "open", url } or { "xdg-open", url }
    pcall(vim.fn.jobstart, cmd)
  end

  vim.notify(
    has_clip and "annotate: 已复制代码+问答，已打开 DeepSeek，粘贴（Cmd+V）即可"
      or "annotate: 已复制到寄存器 \"（无系统剪贴板），已打开 DeepSeek",
    vim.log.levels.INFO)
end

-- ── trace 模式（,zd）: 函数内关键行 mock 数据注释 ────────────────

-- treesitter 的函数类节点类型（尽力覆盖主流语言；不认识的走段落回退）
local FUNC_TYPES = {
  function_declaration = true, method_declaration = true,
  function_definition = true, ["function"] = true, func = true,
  func_literal = true, funcdef = true, local_function = true,
  arrow_function = true, function_expression = true, lambda = true,
  method = true, method_definition = true, constructor = true,
  impl_item = true,
}

---检测光标所在函数的范围（0-based 闭区间行号）
---优先 treesitter；失败/无解析器时回退到空行界定的段落
local function function_range(buf, row)
  local ok, parser = pcall(vim.treesitter.get_parser, buf)
  if ok and parser then
    local pok, trees = pcall(function()
      return parser:parse()
    end)
    if pok and trees and trees[1] then
      local nok, node = pcall(function()
        return trees[1]:root():descendant_for_range(row, 0, row, 0)
      end)
      if nok and node then
        local n = node
        while n do
          if FUNC_TYPES[n:type()] then
            local s, _, e = n:range()
            return s, e
          end
          n = n:parent()
        end
      end
    end
  end
  -- 回退: 光标上下扩展到最近的空行（段落 ≈ 函数体）
  local count = vim.api.nvim_buf_line_count(buf)
  local s, e = row, row
  while s > 0 and vim.trim(vim.api.nvim_buf_get_lines(buf, s - 1, s, false)[1] or "x") ~= "" do
    s = s - 1
  end
  while e < count - 1 and vim.trim(vim.api.nvim_buf_get_lines(buf, e + 1, e + 2, false)[1] or "x") ~= "" do
    e = e + 1
  end
  return s, e
end

function M.trace()
  local buf = vim.api.nvim_get_current_buf()
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  local s, e = function_range(buf, row)
  if not s or e - s < 1 then
    vim.notify("annotate: 未检测到函数范围，光标放到函数内再试", vim.log.levels.WARN)
    return
  end
  if e - s > 400 then
    e = s + 400
  end
  local code_lines = vim.api.nvim_buf_get_lines(buf, s, e + 1, false)
  local ft = vim.bo[buf].filetype
  -- 已有 trace: 重按 = 重新生成（覆盖式）
  store.delete_trace(buf)
  render.trace_pending(buf, s, true)
  ai.trace(code_lines, ft, function(err, items, model)
    if err then
      render.trace_pending(buf, s, false)
      vim.notify(("annotate: trace 生成失败（%s）"):format(err), vim.log.levels.ERROR)
      return
    end
    -- 落在函数范围内的行才保留（AI 偶发越界行号）
    local ok_items = {}
    for _, it in ipairs(items) do
      if it.line >= s and it.line <= e then
        ok_items[#ok_items + 1] = it
      end
    end
    if #ok_items == 0 then
      render.trace_pending(buf, s, false)
      vim.notify("annotate: trace 行号全部越界，代码结构可能变了，重试一次", vim.log.levels.WARN)
      return
    end
    store.add_trace(buf, s, e, ok_items, model)
    store.save()
    render.trace_pending(buf, s, false)
    vim.notify(("annotate: trace 完成（%d 行 mock 数据 · %s）"):format(#ok_items, model or "?"))
  end, s + 1)
end

-- ── 注释列表（,zl 本文件 / ,zL 整个项目）────────────────────────

local function status_char(en)
  if en.error or store.is_stale(en) then
    return "!"
  end
  local r = (en.rounds or {})[#(en.rounds or {})]
  if r == nil or (r.a == nil and not r.err) then
    return "◇"
  end
  return "◆"
end

local function build_items(entries, with_path)
  local items = {}
  for _, en in ipairs(entries) do
    local q = ((en.rounds or {})[1] or {}).q or ""
    local maxlen = with_path and 26 or 40
    if vim.fn.strdisplaywidth(q) > maxlen then
      q = vim.fn.strcharpart(q, 0, maxlen - 1) .. "…"
    end
    local loc = with_path
        and string.format("%s:%d", en.path, M.entry_start(en) + 1)
        or string.format("L%-4d", M.entry_start(en) + 1)
    local prefix = string.format("%-28s %s ", loc, status_char(en))
    items[#items + 1] = {
      prefix .. string.format("×%-2d %s", #(en.rounds or {}), q),
      prefix = vim.fn.strdisplaywidth(prefix),
      en = en,
    }
  end
  return items
end

---跳到注释位置（跨文件时自动 edit）并弹出 glance
function M._goto(en)
  if not en then
    return
  end
  local root = store.project_root(0)
  if root then
    local full = vim.fs.normalize(root .. "/" .. en.path)
    if vim.fs.normalize(vim.api.nvim_buf_get_name(0)) ~= full then
      vim.cmd("edit " .. vim.fn.fnameescape(full))
    end
  end
  local row = M.entry_start(en) or en.start or 0
  vim.api.nvim_win_set_cursor(0, { row + 1, 0 })
  pcall(vim.cmd, "normal! zv")
  vim.schedule(function()
    local at = M.at_cursor()
    if at then
      pcall(ui.glance, at)
    end
  end)
end

---@param scope "buffer"|"project"
function M.list(scope)
  scope = (scope == "project") and "project" or "buffer"
  local entries
  if scope == "project" then
    entries = store.entries_all(0)
    table.sort(entries, function(a, b)
      if a.path ~= b.path then
        return a.path < b.path
      end
      return (a.start or 0) < (b.start or 0)
    end)
  else
    entries = store.entries_for(0)
    table.sort(entries, function(a, b)
      return (a.start or 0) < (b.start or 0)
    end)
  end
  if #entries == 0 then
    vim.notify(scope == "project" and "annotate: 项目里还没有注释" or "annotate: 本文件没有注释", vim.log.levels.WARN)
    return
  end
  local items = build_items(entries, scope == "project")
  -- fzf-lua picker(与 <Leader>sp 同款实时过滤); 不可用回退自定义浮窗
  local ok, fz = pcall(require, "fzf-lua")
  if ok and fz.fzf_exec then
    local lines = vim.tbl_map(function(x) return x[1] end, items)
    -- 选中行 → entry → 该处代码上下文(fzf 右侧预览实时跟随光标)
    local by_line = {}
    for _, it in ipairs(items) do
      by_line[it[1]] = it.en
    end
    local root = store.project_root(0)
    local function preview_for(line)
      local en = line and by_line[line]
      if not en then
        return "（无注释）"
      end
      local path = vim.fs.normalize((root and root .. "/" or "") .. en.path)
      local f = io.open(path)
      if not f then
        return "（文件不存在: " .. en.path .. "）"
      end
      local all = f:read("*a")
      f:close()
      local src = vim.split(all, "\n", { plain = true })
      local anchor = (M.entry_start(en) or 0) + 1
      local ctx = 6
      local lo = math.max(1, anchor - ctx)
      local hi = math.min(#src, anchor + ctx)
      local out = {}
      for i = lo, hi do
        local mark = i == anchor and "▸ " or "  "
        out[#out + 1] = ("%5d │ %s%s"):format(i, mark, src[i] or "")
      end
      local q = ((en.rounds or {})[en.shown or #en.rounds] or {}).q or ""
      table.insert(out, 1, "❓ " .. q)
      return out
    end
    fz.fzf_exec(lines, {
      prompt = scope == "project" and "annotate 项目注释❯ " or "annotate 注释❯ ",
      fzf_opts = { ["--header"] = ("共 %d 条 · 回车跳转"):format(#entries) },
      winopts = {
        width = 0.95,
        height = 0.75,
        preview = { default = "right", layout = "flex", flip_columns = 110 },
      },
      preview = preview_for,
      actions = {
        ["default"] = function(sel)
          local line = sel and sel[1]
          if not line then
            return
          end
          local en = by_line[line]
          if en then
            M._goto(en)
          end
        end,
      },
    })
    return
  end
  ui.list(items, {
    title = ("annotate · %d 条注释 · %s"):format(#entries, scope == "project" and "项目" or "当前文件"),
    on_select = M._goto,
  })
end

function M.delete()
  local en = M.at_cursor()
  if not en then
    -- 本文件有 trace 时，,zx 删除 trace（mock 数据注释）
    if store.delete_trace(vim.api.nvim_get_current_buf()) then
      store.save()
      render.trace_buffer(vim.api.nvim_get_current_buf())
      vim.notify("annotate: 已删除 trace", vim.log.levels.INFO)
    end
    return
  end
  ai.cancel(en)
  store.delete_entry(en)
  store.save()
  render.entry_clear(en)
  vim.notify("annotate: 已删除", vim.log.levels.INFO)
end

---重新锚定到当前行（,zr）：extmark 漂移/文件外部改动后使用
function M.reanchor(range)
  local buf, s, e = current_range(range)
  local en = M.entry_at(buf, s) or M.entry_at(buf, vim.fn.line(".") - 1)
  if not en then
    return
  end
  store.reanchor(en, s, e)
  store.save()
  render.entry(en)
end

---切换当前 buffer 所有注释的展开/折叠
function M.toggle()
  render.toggle(vim.api.nvim_get_current_buf())
  render.buffer(vim.api.nvim_get_current_buf())
end

---在多轮回答间循环（,zo 下一轮 / ,zO 上一轮）
function M.cycle(delta)
  local en = M.at_cursor()
  if not en then
    return
  end
  store.cycle(en, delta)
  store.save()
  render.entry(en)
end

local function jump(dir)
  local buf = vim.api.nvim_get_current_buf()
  local starts = {}
  for _, en in ipairs(store.entries_for(buf)) do
    starts[M.entry_start(en)] = true
  end
  local row = vim.fn.line(".") - 1 + dir
  local count = vim.api.nvim_buf_line_count(buf)
  while row >= 0 and row < count do
    if starts[row] then
      vim.api.nvim_win_set_cursor(0, { row + 1, 0 })
      return
    end
    row = row + dir
  end
end

function M.next()
  jump(1)
end

function M.prev()
  jump(-1)
end

function M.refresh()
  render.buffer(vim.api.nvim_get_current_buf())
end

-- ── 命令 / 键位 / 自动命令 ─────────────────────────────────────────

local function default_keymaps()
  local map = function(lhs, rhs, desc, modes)
    vim.keymap.set(modes or "n", lhs, rhs, { silent = true, desc = desc })
  end
  map("<localleader>za", function()
    M.ask(nil)
  end, "annotate: AI 提问/追问", { "n", "v" })
  map("<localleader>zp", M.peek, "annotate: 查看问答")
  map("<localleader>zy", M.copy, "annotate: 复制问答内容到剪贴板")
  map("<localleader>zx", M.delete, "annotate: 删除注释")
  map("<localleader>zr", function()
    M.reanchor(nil)
  end, "annotate: 重新锚定", { "n", "v" })
  map("<localleader>zt", M.toggle, "annotate: 展开或折叠")
  map("<localleader>z]", M.next, "annotate: 下一个注释")
  map("<localleader>z[", M.prev, "annotate: 上一个注释")
  map("<localleader>zo", function()
    M.cycle(1)
  end, "annotate: 下一轮回答")
  map("<localleader>zO", function()
    M.cycle(-1)
  end, "annotate: 上一轮回答")
  map("<localleader>zd", function()
    M.trace()
  end, "annotate: 函数 trace mock 数据（关键行 输入→输出）")
  map("<localleader>zl", function()
    M.list("buffer")
  end, "annotate: 注释列表并跳转")
  map("<localleader>zL", function()
    M.list("project")
  end, "annotate: 项目全部注释列表")
end

local function command_specs()
  return {
    { "AnnotateAsk", function(info)
      local range = (info.range == 2 or (info.range == 1 and info.line1 ~= info.line2))
          and { info.line1 - 1, info.line2 - 1 } or nil
      M.ask(info.args ~= "" and info.args or nil, range)
    end, { range = true, nargs = "?", desc = "annotate: 提问/追问（AI 回答成注释）" } },
    { "AnnotatePeek", M.peek, { desc = "annotate: 查看全部问答轮次" } },
    { "AnnotateCopy", M.copy, { desc = "annotate: 复制当前注释问答到剪贴板" } },
    { "AnnotateDelete", M.delete, { desc = "annotate: 删除本行注释" } },
    { "AnnotateReanchor", function(info)
      local range = (info.range == 2 or (info.line1 ~= info.line2)) and { info.line1 - 1, info.line2 - 1 } or nil
      M.reanchor(range)
    end, { range = true, desc = "annotate: 重新锚定到当前行" } },
    { "AnnotateToggle", M.toggle, { desc = "annotate: 展开或折叠本文件注释" } },
    { "AnnotateRound", function(info)
      M.cycle(info.bang and -1 or 1)
    end, { bang = true, desc = "annotate: 切换回答轮次（! 反向）" } },
    { "AnnotateNext", M.next, { desc = "annotate: 下一个注释" } },
    { "AnnotatePrev", M.prev, { desc = "annotate: 上一个注释" } },
    { "AnnotateList", function(info)
      M.list(info.args == "project" and "project" or "buffer")
    end, { nargs = "?", desc = "annotate: 注释列表并跳转（args=project 跨文件）" } },
    { "AnnotateTrace", M.trace, { desc = "annotate: 函数 trace mock 数据（关键行 输入→输出）" } },
    { "AnnotateRefresh", M.refresh, { desc = "annotate: 重新渲染本文件注释" } },
  }
end

function M.setup(user_opts)
  opts = vim.tbl_extend("force", opts, user_opts or {})
  store.setup(opts)
  render.setup(opts)
  ai.setup(opts)

  for _, c in ipairs(command_specs()) do
    vim.api.nvim_create_user_command(c[1], function(info)
      c[2](info)
    end, c[3])
  end
  if opts.keymaps then
    default_keymaps()
  end

  local augroup = vim.api.nvim_create_augroup("annotate", { clear = true })
  vim.api.nvim_create_autocmd({ "BufReadPost", "BufNewFile" }, {
    group = augroup,
    callback = function(ev)
      if vim.bo[ev.buf].buftype ~= "" then
        return
      end
      vim.schedule(function()
        if vim.api.nvim_buf_is_valid(ev.buf) and store.has_annotations(vim.api.nvim_buf_get_name(ev.buf)) then
          render.buffer(ev.buf)
        end
      end)
    end,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = augroup,
    callback = function()
      ai.cancel_all()
    end,
  })
end

-- 测试辅助：注入假 AI 后端，避免测试时真实调用 pi
function M._set_ai_backend(fn)
  ai.set_backend(fn)
end

function M._options()
  return opts
end

return M
