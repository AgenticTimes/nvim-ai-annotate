-- UI 层: 提问输入浮窗（多行）、peek 浮窗（查看全部轮次）、glance 浮框（回答完成自动弹出）

local store = require("annotate.store")
local render = require("annotate.render")

local M = {}

-- 输入浮窗 hint 用的 extmark 命名空间（ns_id=-1 非法，必须显式建）
local hint_ns = vim.api.nvim_create_namespace("annotate_input_hint")

-- ── 提问输入浮窗 ──────────────────────────────────────────────────

---@param cfg {title: string, hint?: string, on_submit: fun(text: string)}
function M.input(cfg)
  local b = vim.api.nvim_create_buf(false, true)
  vim.bo[b].buftype = "nofile"
  vim.bo[b].filetype = "markdown"
  local width = math.min(64, math.max(40, math.floor(vim.o.columns * 0.6)))
  local row = math.floor((vim.o.lines - 9) / 2)
  local col = math.floor((vim.o.columns - width) / 2)
  local w = vim.api.nvim_open_win(b, true, {
    relative = "editor",
    width = width,
    height = 5,
    row = math.max(0, row),
    col = math.max(0, col),
    style = "minimal",
    border = "rounded",
    title = " " .. cfg.title .. " ",
    title_pos = "center",
    zindex = 200,
  })
  vim.wo[w].wrap = true

  local function close()
    -- 退出插入模式再关窗：输入浮窗关闭后若残留 insert，光标会落回代码缓冲区
    -- 继续处于编辑态，误触即改动代码。插入态只应存在于输入浮窗内。
    pcall(vim.cmd, "stopinsert")
    if vim.api.nvim_win_is_valid(w) then
      vim.api.nvim_win_close(w, true)
    end
    if vim.api.nvim_buf_is_valid(b) then
      vim.api.nvim_buf_delete(b, { force = true })
    end
  end
  local function submit()
    local lines = vim.api.nvim_buf_get_lines(b, 0, -1, false)
    local text = table.concat(lines, "\n")
    close()
    cfg.on_submit(text)
  end

  local opts = { buffer = b, nowait = true, silent = true }
  vim.keymap.set({ "n", "i" }, "<CR>", submit, opts)
  vim.keymap.set({ "n", "i" }, "<C-s>", submit, opts)
  vim.keymap.set({ "n", "i" }, "<Esc>", close, opts)
  vim.keymap.set("n", "q", close, opts)
  vim.keymap.set("i", "<C-j>", function()
    local r, c = unpack(vim.api.nvim_win_get_cursor(0))
    vim.api.nvim_buf_set_text(b, r - 1, c, r - 1, c, { "", "" })
    vim.api.nvim_win_set_cursor(0, { r + 1, 0 })
  end, opts)

  vim.api.nvim_buf_set_lines(b, 0, -1, false, { "" })
  if cfg.hint then
    -- hint 以悬浮虚线放在第一行下方，不进正文；支持多行
    local vl = {}
    for _, l in ipairs(vim.split(cfg.hint, "\n", { plain = true })) do
      vl[#vl + 1] = { { "  " .. l, "AnnotateMeta" } }
    end
    vim.api.nvim_buf_set_extmark(b, hint_ns, 0, 0, { virt_lines = vl })
  end
  vim.cmd("startinsert!")
  vim.api.nvim_create_autocmd("BufLeave", { buffer = b, once = true, callback = close })
end

-- ── 注释列表浮窗（,zl/,zL: 逐位置列出 + 跳转）────────────────────

---@param items {[1]:string, prefix?:number, en:table}[] 每行文本 + 前缀宽度
---@param cfg {title: string, on_select: fun(en: table)}
function M.list(items, cfg)
  local b = vim.api.nvim_create_buf(false, true)
  vim.bo[b].buftype = "nofile"
  vim.api.nvim_buf_set_lines(b, 0, -1, false, vim.tbl_map(function(x)
    return x[1]
  end, items))
  for i, x in ipairs(items) do
    local plen = x.prefix or 0
    if plen > 0 then
      vim.api.nvim_buf_add_highlight(b, -1, "AnnotateMeta", i - 1, 0, plen)
      vim.api.nvim_buf_add_highlight(b, -1, "AnnotateQuestion", i - 1, plen, -1)
    end
  end
  local width = math.min(78, vim.o.columns - 4)
  local height = math.min(math.max(3, #items + 2), math.floor(vim.o.lines * 0.6))
  local w = vim.api.nvim_open_win(b, true, {
    relative = "editor",
    anchor = "NW",
    row = math.max(0, math.floor((vim.o.lines - height) / 2)),
    col = math.max(0, math.floor((vim.o.columns - width) / 2)),
    width = width,
    height = height,
    style = "minimal",
    border = "rounded",
    title = " " .. cfg.title .. " ",
    title_pos = "center",
    zindex = 200,
  })
  vim.wo[w].cursorline = true
  vim.wo[w].wrap = false
  vim.bo[b].modifiable = false

  local closed = false
  local function close()
    if closed then
      return
    end
    closed = true
    if vim.api.nvim_win_is_valid(w) then
      vim.api.nvim_win_close(w, true)
    end
    if vim.api.nvim_buf_is_valid(b) then
      vim.api.nvim_buf_delete(b, { force = true })
    end
  end
  vim.keymap.set("n", "q", close, { buffer = b, nowait = true, silent = true })
  vim.keymap.set("n", "<Esc>", close, { buffer = b, nowait = true, silent = true })
  vim.keymap.set("n", "<CR>", function()
    local row = vim.api.nvim_win_get_cursor(w)[1]
    local it = items[row]
    local en = it and it.en
    close()
    if en then
      cfg.on_select(en)
    end
  end, { buffer = b, nowait = true, silent = true })
  return w
end

-- ── Peek / Glance 浮窗 ────────────────────────────────────────────
---entry 锚定行在屏幕上的位置（找不到返回 nil）
local function entry_screen_pos(en)
  if en.buf and vim.api.nvim_buf_is_valid(en.buf) and en.mark then
    local ok, pos = pcall(vim.api.nvim_buf_get_extmark_by_id, en.buf, render.ns(), en.mark, {})
    if ok and pos and pos[1] then
      for _, w in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_buf(w) == en.buf then
          local sp = vim.fn.screenpos(w, pos[1] + 1, 1)
          if sp and sp.row and sp.row > 0 then
            return { row = sp.row, col = math.max(1, sp.col - 4) }
          end
        end
      end
    end
  end
  return nil
end

---@param en table entry
---@param cfg {autoclose?: boolean, at_entry?: boolean, title?: string}
local function open_entry_float(en, cfg)
  local lines = {}
  local function add(txt, hl)
    lines[#lines + 1] = { { txt, hl } }
  end
  add(string.format("❖ %s:%d-%d  %d 轮问答", en.path, en.start + 1, (en.end_ or en.start) + 1, #(en.rounds or {})),
    "AnnotateMeta")
  add("", nil)
  for i, r in ipairs(en.rounds or {}) do
    local cur = (en.shown == i) and " ●" or "  "
    add(string.format("轮次 %d%s %s", i, cur, os.date("%Y-%m-%d %H:%M", r.ts or os.time())), "AnnotateQuestion")
    add("问: " .. (r.q or ""), "AnnotateQuestion")
    if r.err then
      add("答: ⚠ " .. r.err, "AnnotateError")
    elseif r.a == nil then
      add("答: ⏳ 思考中…", "AnnotateMeta")
    else
      for _, l in ipairs(vim.split(r.a, "\n", { plain = true })) do
        add("    " .. l, "AnnotateAnswer")
      end
    end
    add("", nil)
  end

  local b = vim.api.nvim_create_buf(false, true)
  vim.bo[b].buftype = "nofile"
  vim.api.nvim_buf_set_lines(b, 0, -1, false, vim.tbl_map(function(x)
    return x[1] and x[1][1] or ""
  end, lines))
  for i, x in ipairs(lines) do
    if x[1] then
      vim.api.nvim_buf_add_highlight(b, -1, x[1][2] or "Normal", i - 1, 0, -1)
    end
  end

  local width = math.min(78, vim.o.columns - 4)
  local height = math.min(math.max(8, #lines + 2), math.floor(vim.o.lines * 0.6))
  -- glance: 钉在注释行正下方；否则（peek）光标下方
  local anchor_opts
  if cfg.at_entry then
    local sp = entry_screen_pos(en)
    if sp then
      anchor_opts = { relative = "editor", anchor = "NW", row = sp.row, col = sp.col }
    end
  end
  anchor_opts = anchor_opts or { relative = "cursor", anchor = "SW", row = -1, col = 0 }
  local w = vim.api.nvim_open_win(b, false, vim.tbl_extend("force", {
    width = width,
    height = height,
    style = "minimal",
    -- pi.nvim thinking-box 风格虚线: N NE E SE S SW W NW
    border = { "╭", "┄", "╮", "┊", "╯", "┄", "╰", "┊" },
    title = " " .. (cfg.title or "annotate · 问答记录") .. " ",
    title_pos = "center",
    zindex = 200,
  }, anchor_opts))
  vim.wo[w].wrap = true
  vim.bo[b].modifiable = false
  local closed = false
  local function close()
    if closed then
      return
    end
    closed = true
    if vim.api.nvim_win_is_valid(w) then
      vim.api.nvim_win_close(w, true)
    end
    if vim.api.nvim_buf_is_valid(b) then
      vim.api.nvim_buf_delete(b, { force = true })
    end
  end
  vim.keymap.set("n", "q", close, { buffer = b, nowait = true, silent = true })
  vim.keymap.set("n", "<Esc>", close, { buffer = b, nowait = true, silent = true })
  if cfg.autoclose then
    -- glance 模式: 用户一有任何动作/换窗就自动收起; 2 分钟兜底
    vim.api.nvim_create_autocmd(
      { "CursorMoved", "CursorMovedI", "WinLeave", "WinClosed", "ModeChanged" },
      { once = true, callback = close }
    )
    vim.defer_fn(close, 120000)
  end
  return w
end

---@param en table entry  查看全部问答轮次（,zp）
function M.peek(en)
  return open_entry_float(en, {})
end

---@param en table entry  回答完成时的自动浮框：钉在注释行旁、光标一动即收
function M.glance(en)
  return open_entry_float(en, {
    autoclose = true,
    at_entry = true,
    title = "annotate · 回答",
  })
end

return M
