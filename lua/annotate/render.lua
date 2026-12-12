-- 渲染层: 每条注释一个 extmark（sign + virt_lines），跟随编辑移动。
-- 展示当前轮问答；折叠模式只留 sign + 行尾一行摘要。

local store = require("annotate.store")

local M = {}

local ns_id ---@type integer|nil
local opts = { wrap_width_max = 88 }
-- 每文件展开态(默认折叠: 行尾一行摘要, ,zt 展开)
local expanded = {} ---@type table<integer, boolean> buf → 展开态

function M.ns()
  if not ns_id then
    ns_id = vim.api.nvim_create_namespace("annotate")
  end
  return ns_id
end

local trace_ns ---@type integer|nil

---trace 注释（mock 数据）用的独立 namespace，与问答 extmark 互不干扰
function M.trace_ns()
  if not trace_ns then
    trace_ns = vim.api.nvim_create_namespace("annotate_trace")
  end
  return trace_ns
end

function M.setup(user_opts)
  opts = vim.tbl_extend("force", opts, user_opts or {})
  local hl = vim.api.nvim_set_hl
  hl(0, "AnnotateQuestion", { link = "SpecialComment" })
  hl(0, "AnnotateAnswer", { link = "Comment" })
  hl(0, "AnnotateMeta", { link = "NonText" })
  hl(0, "AnnotateError", { link = "DiagnosticError" })
  hl(0, "AnnotateSign", { link = "DiagnosticInfo" })
  hl(0, "AnnotateSignPending", { link = "DiagnosticWarn" })
  hl(0, "AnnotateTraceMark", { link = "DiagnosticOk" })
  hl(0, "AnnotateTraceText", { link = "Comment" })
  hl(0, "AnnotateBorder", { link = "NonText" })
end

function M.toggle(buf)
  expanded[buf] = not expanded[buf]
end

---显式设置展开态(测试/跳转预展开用)
function M.expand(buf, on)
  expanded[buf] = on and true or nil
end


function M.entry_clear(en)
  if en.mark and en.buf and vim.api.nvim_buf_is_valid(en.buf) then
    pcall(vim.api.nvim_buf_del_extmark, en.buf, M.ns(), en.mark)
  end
  en.mark = nil
end

-- ── 文本工具 ──────────────────────────────────────────────────────

local function dw(s, i0)
  -- strdisplaywidth 的子串版本（跳过已计部分）
  return vim.fn.strdisplaywidth(s, i0 or #s)
end

---按显示宽度换行（按字符迭代，绝不从多字节字符中间切开）。
---贪心填充；溢出时优先回退到行内最后一个空白（弃空白）或 CJK 标点
---（含标点），找不到则硬切 —— 零宽/宽字符都安全，单字宽超限也独占一行。
local function wrap(text, width)
  local out = {}
  local pos = vim.str_utf_pos(text) -- 每个字符的起始字节位（无结尾哨兵）
  local chars = {}
  for i = 1, #pos do
    local stop = (pos[i + 1] or #text + 1) - 1
    chars[i] = text:sub(pos[i], stop)
  end
  local i = 1
  while i <= #chars do
    local cur, cur_w = {}, 0
    -- 贪心填充一行
    while i <= #chars do
      local cw = vim.fn.strdisplaywidth(chars[i])
      if cur_w + cw > width and #cur > 0 then
        break
      end
      cur[#cur + 1] = chars[i]
      cur_w = cur_w + cw
      i = i + 1
    end
    -- 回退找断点：行内最后一个空白 / CJK 标点
    if i <= #chars then -- 行被宽度截断，才需要找断点
      local brk = nil
      for j = #cur, 1, -1 do
        local c = cur[j]
        if c:match("[ \t]") then
          brk = j
          break
        elseif c:match("[,，;；:：]") and j < #cur then
          brk = j + 1 -- 断点含标点之后
          break
        end
      end
      if brk and brk > 0 and brk < #cur then
        local line = table.concat(cur, "", 1, brk - 1):gsub("[ \t]+$", "")
        out[#out + 1] = line ~= "" and line or table.concat(cur, "", 1, brk - 1)
        i = i - (#cur - brk + 1) -- 从断点字符重新开始
      else
        out[#out + 1] = table.concat(cur)
      end
    else
      out[#out + 1] = table.concat(cur)
    end
  end
  if #out == 0 then
    out[1] = ""
  end
  return out
end

---窗口显示宽度（取展示该 buffer 的第一个窗口，否则用全局列数）
local function display_width(buf)
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_buf(w) == buf then
      return vim.api.nvim_win_get_width(w)
    end
  end
  return vim.o.columns
end

function M._wrap(text, width)
  return wrap(text, width)
end

-- ── 单条渲染 ──────────────────────────────────────────────────────

function M.entry(en)
  local buf = en.buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  M.entry_clear(en)

  local count = vim.api.nvim_buf_line_count(buf)
  local row = math.min(en.start, count - 1)
  local width = math.max(24, math.min(opts.wrap_width_max, display_width(buf) - 6))
  local stale = store.anchor_hash(buf, row) ~= en.hash
  local round = (en.rounds or {})[en.shown or #en.rounds] or (en.rounds or {})[1]
  local pending = round and round.a == nil and not round.err
  local failed = en.error or (round and round.err)

  local lines = {} ---@type table<table> -- { text, hl } 原始内容(无前缀), 收集后统一画框
  local function add(txt, hl)
    for _, seg in ipairs(wrap(txt, width)) do
      lines[#lines + 1] = { seg, hl }
    end
  end
  local function add1(txt, hl)
    lines[#lines + 1] = { txt, hl }
  end

  -- 回答内容收集(问题收集后画框时进标题, 不走这里)
  if pending and round.stream then
    -- 流式接收中: 渲染已有部分答案
    local sl = vim.split(round.stream, "\n", { plain = true })
    for i, l in ipairs(sl) do
      if i == #sl then
        l = l .. " ▌"
      end
      add(l, "AnnotateAnswer")
    end
  elseif pending then
    add1("⏳ AI 正在回答…", "AnnotateMeta")
  elseif failed then
    add1("⚠ " .. tostring(failed), "AnnotateError")
  else
    for _, l in ipairs(vim.split(round.a or "", "\n", { plain = true })) do
      add(l, "AnnotateAnswer")
    end
  end

  if not expanded[buf] then
    -- 折叠(默认): 行尾一行摘要
    local summary
    local q = (round and round.q or ""):gsub("\n", " ")
    if pending and round.stream then
      summary = q .. " ⇒ " .. round.stream
    elseif pending then
      summary = q .. " ⏳"
    elseif failed then
      summary = q .. " ⚠ 调用失败"
    else
      summary = q .. " ⇒ " .. (round and round.a or ""):gsub("\n", " ")
    end
    summary = vim.fn.strdisplaywidth(summary) > width and vim.fn.strcharpart(summary, 0, width - 1) .. "…" or summary
    en.mark = vim.api.nvim_buf_set_extmark(buf, M.ns(), row, 0, {
      sign_text = stale and "!" or (pending and "◇" or "◆"),
      sign_hl_group = pending and "AnnotateSignPending" or "AnnotateSign",
      virt_text_pos = "eol",
      virt_text = { { "❓ " .. summary, "AnnotateMeta" } },
      hl_mode = "combine",
      undo_restore = false,
    })
    return
  end

  -- ── pi.nvim thinking-box 风格虚线框: 顶=问题 底=meta 侧=┊ ──
  local BORDER = "AnnotateBorder"
  local function dw(s)
    return vim.fn.strdisplaywidth(s)
  end
  local function pad_to(s, w)
    local d = dw(s)
    if d >= w then
      return s
    end
    return s .. string.rep(" ", w - d)
  end
  local function cap_to(s, w)
    -- 按显示宽截断(wrap 产物一般不超, 这是兜底)
    if dw(s) <= w then
      return s
    end
    local n = vim.fn.strchars(s)
    local hi = n
    while hi > 0 and dw(vim.fn.strcharpart(s, 0, hi)) > w do
      hi = hi - 1
    end
    return vim.fn.strcharpart(s, 0, hi)
  end

  local qsegs = wrap("❓ " .. (round and round.q or ""), width)
  local title = cap_to(qsegs[1] or "", width - 1)
  local boxed = {}
  local k = math.max(1, width - 1 - dw(title))
  boxed[#boxed + 1] = {
    { "╭─ ", BORDER }, { title, "AnnotateQuestion" }, { " " .. string.rep("┄", k) .. "╮", BORDER },
  }
  -- 问题与答案之间的横向虚线分隔 (┈ 比 ┄ 更轻, 与边框区分)
  boxed[#boxed + 1] = {
    { "┊ ", BORDER }, { string.rep("┈", width), BORDER }, { " ┊", BORDER },
  }
  for i = 2, #qsegs do
    lines[#lines + 1] = { qsegs[i], "AnnotateQuestion" }
  end
  for _, seg in ipairs(lines) do
    boxed[#boxed + 1] = {
      { "┊ ", BORDER }, { pad_to(seg[1], width), seg[2] }, { " ┊", BORDER },
    }
  end
  local footer = {}
  if stale then
    footer[#footer + 1] = "⚠ 已漂移 · ,zr 重新锚定"
  end
  if #(en.rounds or {}) > 1 then
    footer[#footer + 1] = ("×%d/%d · ,zo 切换轮次"):format(en.shown or 1, #en.rounds)
  end
  if round and round.model then
    footer[#footer + 1] = round.model
  end
  local ftxt = cap_to(table.concat(footer, "  "), width - 1)
  local kf = math.max(1, width - dw(ftxt))
  if #ftxt > 0 then
    boxed[#boxed + 1] = {
      { "╰ ", BORDER }, { ftxt, "AnnotateMeta" }, { " " .. string.rep("┄", kf) .. "╯", BORDER },
    }
  else
    boxed[#boxed + 1] = {
      { "╰" .. string.rep("┄", width + 2) .. "╯", BORDER },
    }
  end

  en.mark = vim.api.nvim_buf_set_extmark(buf, M.ns(), row, 0, {
    sign_text = stale and "!" or (pending and "◇" or "◆"),
    sign_hl_group = pending and "AnnotateSignPending" or "AnnotateSign",
    virt_lines = boxed,
    undo_restore = false,
  })
end

---渲染 buffer 全部注释 + trace
function M.buffer(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  -- 清掉旧 mark（可能残留失效条目）
  vim.api.nvim_buf_clear_namespace(buf, M.ns(), 0, -1)
  for _, en in ipairs(store.entries_for(buf)) do
    en.mark = nil
    M.entry(en)
  end
  M.trace_buffer(buf)
end

-- ── trace（mock 数据注释）渲染 ────────────────────────────────────
-- 每条 item 一个行尾 virt_text，纯显示层，不改 buffer 内容

---渲染该文件全部 trace（一条 trace = 一组逐行 mock 数据）
---放得下 → 行尾内联；放不下 → 移到下一行虚拟行显示全文（不截断、不折行）
function M.trace_buffer(buf)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  vim.api.nvim_buf_clear_namespace(buf, M.trace_ns(), 0, -1)
  local count = vim.api.nvim_buf_line_count(buf)
  local win = vim.fn.bufwinid(buf)
  local width = (win ~= -1 and vim.fn.winwidth(win) or vim.o.columns) or 80
  local wrap_w = math.max(24, math.min(opts.wrap_width_max, width - 8))
  for _, tr in ipairs(store.traces_for(buf)) do
    for _, it in ipairs(tr.items or {}) do
      local row = it.line
      if type(row) == "number" and row >= 0 and row < count then
        local code = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
        local avail = width - vim.fn.strdisplaywidth(code) - 6
        local text = it.text
        if avail >= 8 and vim.fn.strdisplaywidth(text) <= avail then
          -- 剩余宽度足够: 行尾内联
          vim.api.nvim_buf_set_extmark(buf, M.trace_ns(), row, 0, {
            virt_text = {
              { "⇄ ", "AnnotateTraceMark" },
              { text, "AnnotateTraceText" },
            },
            virt_text_pos = "eol",
            hl_mode = "combine",
            undo_restore = false,
          })
        else
          -- 放不下: 移到下一行，全文显示（CJK 安全折行）
          local segs = wrap(text, wrap_w)
          local vls = {
            { { "  ⇄ ", "AnnotateTraceMark" }, { segs[1], "AnnotateTraceText" } },
          }
          for i = 2, #segs do
            vls[i] = { { "      ", "AnnotateTraceText" }, { segs[i], "AnnotateTraceText" } }
          end
          vim.api.nvim_buf_set_extmark(buf, M.trace_ns(), row, 0, {
            virt_lines = vls,
            undo_restore = false,
          })
        end
      end
    end
  end
end

---trace 生成中的占位提示（on=false 清除）
function M.trace_pending(buf, row, on)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local ns = M.trace_ns()
  if not on then
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    M.trace_buffer(buf)
    return
  end
  local count = vim.api.nvim_buf_line_count(buf)
  row = math.min(math.max(row, 0), count - 1)
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  vim.api.nvim_buf_set_extmark(buf, ns, row, 0, {
    virt_text = { { "⇄ ⏳ trace 生成中…  ", "AnnotateTraceMark" } },
    virt_text_pos = "eol",
    hl_mode = "combine",
    undo_restore = false,
  })
end

return M
