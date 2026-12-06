-- AI 层: pi 问答（pi --mode rpc --no-session --no-tools）
-- 流式: message_update/text_delta 增量回调 on_chunk（节流渲染），
-- agent_end → on_done(err, answer, model)。注入的旧式后端
-- (prompt, on_done_fn) 仍然兼容。

local store = require("annotate.store")

local M = {}

local opts = { model = nil, tools = nil }
local jobs = {} ---@type table<string, any> entry.id → system handle

-- 只读工具白名单：基础读文件 + （有索引时）codegraph 定位。
-- 绝不含 edit/write/bash —— annotate 只读代码、不改代码。
local BASE_READ_TOOLS = { "read", "grep", "find", "glob", "ls" }
local CODEGRAPH_TOOLS = {
  "codegraph_status", "codegraph_search", "codegraph_explore", "codegraph_node",
  "codegraph_callers", "codegraph_callees", "codegraph_impact", "codegraph_files",
}

--- 当前 cwd（向上）是否有 codegraph 索引。没有就不下发 codegraph_* 工具，
--- 免得模型对着不存在的索引反复失败、空转拖慢。
local function codegraph_available()
  local ok, found = pcall(vim.fs.find, ".codegraph", {
    upward = true, path = vim.fn.getcwd(), type = "directory",
  })
  return ok and found and found[1] ~= nil
end

function M.setup(user_opts)
  opts = vim.tbl_extend("force", opts, user_opts or {})
end

-- 默认后端；测试可注入替换
local backend

local function anchor_line(buf, row)
  return vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
end

---取代码片段（带行号），供提示词使用
local function snippet(buf, en, start_row)
  local from = start_row
  local to = math.min(store.entry_end(en, start_row), vim.api.nvim_buf_line_count(buf) - 1)
  local lines = vim.api.nvim_buf_get_lines(buf, from, to + 1, false)
  local out = {}
  for i, l in ipairs(lines) do
    out[i] = string.format("%d: %s", from + i, l)
  end
  return table.concat(out, "\n")
end

---为 entry 组装提问提示词；追问轮次自动带上之前的问答
local function build_prompt(en, round)
  local render = require("annotate.render")
  local live_row = en.start
  if en.mark and en.buf and vim.api.nvim_buf_is_valid(en.buf) then
    local ok, pos = pcall(vim.api.nvim_buf_get_extmark_by_id, en.buf, render.ns(), en.mark, {})
    if ok and pos and pos[1] then
      live_row = pos[1]
    end
  end
  local parts = {
    "请阅读以下代码并回答问题。你只有只读工具（codegraph_* 用于定位代码在项目中的位置/调用关系，read/grep/find/glob/ls 用于读取代码），可按需读代码理解上下文；禁止编辑或修改任何文件。用中文、精炼、直接给结论，不要客套。回答将被当作代码内联注释展示：多行答案可以，但每行独立完整；不要输出工具调用格式的文本。",
    "",
    "文件: " .. en.path .. ":" .. (live_row + 1) .. "-" .. (store.entry_end(en, live_row) + 1),
  }
  local buf = en.buf
  if buf and vim.api.nvim_buf_is_valid(buf) then
    parts[#parts + 1] = ""
    parts[#parts + 1] = "```"
    parts[#parts + 1] = snippet(buf, en, live_row)
    parts[#parts + 1] = "```"
  end
  local prior = {}
  for i, r in ipairs(en.rounds or {}) do
    if r.a and i < #en.rounds then
      prior[#prior + 1] = string.format("问 %d: %s\n答 %d: %s", i, r.q, i, r.a)
    end
  end
  if #prior > 0 then
    parts[#parts + 1] = ""
    parts[#parts + 1] = "之前的问答（上下文）:"
    parts[#parts + 1] = table.concat(prior, "\n")
  end
  parts[#parts + 1] = ""
  parts[#parts + 1] = "问题: " .. round.q
  return table.concat(parts, "\n")
end

---默认后端: pi --mode rpc 流式问答。prompt → {on_chunk, on_done}
---兼容旧签名 (prompt, on_done_fn)。返回 {kill=fun()}。
local function default_backend(prompt, cfg)
  local arg = cfg
  if type(cfg) == "function" then
    arg = { on_done = cfg }
  end

  local acc = {}          -- text_delta 增量累积
  local final_text        -- message_end 兜底全文
  local model
  local done = false
  local line_buf = ""
  local job_id

  local function finish(err, answer)
    if done then
      return
    end
    done = true
    if not err and not answer and final_text then
      answer = final_text
    end
    if not err and not answer then
      err = "pi 未返回文本"
    end
    arg.on_done(err, answer, model)
  end

  local function handle_event(ev)
    if type(ev) ~= "table" then
      return
    end
    local t = ev.type
    if t == "message_update" and type(ev.assistantMessageEvent) == "table" then
      local a = ev.assistantMessageEvent
      if a.type == "text_delta" and a.delta and a.delta ~= "" then
        acc[#acc + 1] = a.delta
        if arg.on_chunk then
          arg.on_chunk(a.delta)
        end
      elseif a.type == "error" then
        finish(a.message or a.delta or "流式错误", nil)
      end
    elseif t == "message_end" then
      local msg = ev.message
      if type(msg) == "table" then
        if msg.model then
          model = msg.model
        end
        -- content 可能是 table（assistant/user 多段）也可能是 string（tool 结果），
        -- 只解析 table；string 跳过，避免 ipairs 报错。
        local content = msg.content
        if type(content) == "table" then
          for _, c in ipairs(content) do
            if type(c) == "table" and c.type == "text" and c.text and c.text:match("%S") then
              final_text = c.text
            end
          end
        end
      end
    elseif t == "agent_end" then
      -- 启用工具后一次回答可能有多轮（先调用工具再答复）：优先用最后一条
      -- assistant 消息的完整文本（final_text），避免把调用工具前的旁白也带进来。
      finish(nil, final_text or table.concat(acc))
    elseif t == "error" then
      finish(tostring(ev.message or ev.error or "pi rpc 错误"), nil)
    end
  end

  local function feed(chunk)
    -- JSONL: 按行切割，行可能被 on_stdout 分块截断
    line_buf = line_buf .. chunk
    while true do
      local nl = line_buf:find("\n", 1, true)
      if not nl then
        break
      end
      local line = line_buf:sub(1, nl - 1)
      line_buf = line_buf:sub(nl + 1)
      if line:match("%S") then
        local ok, ev = pcall(vim.json.decode, line)
        if ok then
          handle_event(ev)
        end
      end
    end
  end

  local stderr_tail = ""
  local cmd = { "pi", "--mode", "rpc", "--no-session" }
  if arg.no_tools or opts.tools == false then
    cmd[#cmd + 1] = "--no-tools"
  else
    local tools = opts.tools
    if type(tools) ~= "string" then
      local list = vim.deepcopy(BASE_READ_TOOLS)
      if codegraph_available() then
        vim.list_extend(list, CODEGRAPH_TOOLS)
      end
      tools = table.concat(list, ",")
    end
    cmd[#cmd + 1] = "--tools"
    cmd[#cmd + 1] = tools
  end
  if opts.model then
    cmd[#cmd + 1] = "--model"
    cmd[#cmd + 1] = opts.model
  end
  job_id = vim.fn.jobstart(cmd, {
    on_stdout = function(_, data)
      -- jobstart 交付的 data 元素本身是行（\n 已剥），逐行补 \n 喂给 feed
      for _, line in ipairs(data or {}) do
        if line ~= "" then
          feed(line .. "\n")
        end
      end
    end,
    on_stderr = function(_, data)
      for _, chunk in ipairs(data or {}) do
        stderr_tail = (stderr_tail .. chunk):sub(-300)
      end
    end,
    on_exit = function(_, code)
      if code ~= 0 and not done then
        finish(("pi rpc 退出码 %s: %s"):format(code, stderr_tail), nil)
      elseif not done then
        finish(nil, table.concat(acc))
      end
    end,
  })
  if not job_id or job_id <= 0 then
    arg.on_done("pi 启动失败", nil, nil)
    return nil
  end
  vim.fn.chansend(job_id, vim.json.encode({ type = "prompt", message = prompt }) .. "\n")

  -- 180s 超时兜底
  local timer = vim.loop.new_timer()
  timer:start(180000, 0, vim.schedule_wrap(function()
    pcall(vim.fn.jobstop, job_id)
    finish("pi 超时 (180s)", nil)
  end))

  return {
    kill = function()
      if timer then
        timer:stop()
        timer:close()
      end
      if job_id then
        pcall(vim.fn.jobstop, job_id)
      end
    end,
  }
end

function M.set_backend(fn)
  backend = fn
end

function M._backend()
  return backend or default_backend
end

---回调分发: luv 回调上下文（真实 pi 调用）转投主循环；测试同步路径直跑
local function dispatch(fn)
  if vim.in_fast_event() then
    vim.schedule(fn)
  else
    fn()
  end
end

---流式增量接收: 累积到 round.stream，节流重渲染
local function make_stream_sink(en, round)
  local acc = ""
  local flush_pending = false
  return function(delta)
    acc = acc .. delta
    round.stream = acc
    if not flush_pending then
      flush_pending = true
      vim.defer_fn(function()
        flush_pending = false
        if en.buf and vim.api.nvim_buf_is_valid(en.buf) then
          local ok = pcall(require("annotate.render").entry, en)
          if not ok then
            round.stream = nil
          end
        end
      end, 100)
    end
  end
end

---对 entry 的当前（最后一个）提问轮次发起 AI 回答
function M.ask(en, on_done)
  local round = en.rounds and en.rounds[#en.rounds]
  if not round then
    return
  end
  local prompt = build_prompt(en, round)
  local h = M._backend()(prompt, {
    on_chunk = make_stream_sink(en, round),
    on_done = function(err, answer, model)
      dispatch(function()
        round.stream = nil
        if err then
          round.err = err
        else
          round.a = answer
          round.model = model
        end
        jobs[en.id] = nil
        if on_done then
          on_done()
        end
      end)
    end,
  })
  if h and h.kill then
    jobs[en.id] = h
  end
end

---trace 模式: 给函数代码生成逐行 mock 数据（输入→输出）
---返回 items = { {line (0-based), text} }，经 dispatch 调度回调。
local function parse_trace_items(answer)
  if type(answer) ~= "string" then
    return nil, "AI 返回为空"
  end
  local text = answer
  -- 剥掉 markdown 围栏
  text = text:gsub("```[%w%-]*%s*", ""):gsub("```", "")
  -- 先整体尝试；再退回 [..] 片段（取第一个 [ 到最后一个 ]，避免 text 里
  -- 出现 "a[0]" 这类内层 ] 把 JSON 提前截断导致解析失败）
  local ok, decoded = pcall(vim.json.decode, text)
  if not (ok and type(decoded) == "table") then
    local i = text:find("[", 1, true)
    local j = text:match(".*()%]")
    if not i or not j or j <= i then
      return nil, "AI 返回中未找到 JSON 数组"
    end
    ok, decoded = pcall(vim.json.decode, text:sub(i, j))
  end
  if not ok or type(decoded) ~= "table" then
    return nil, "JSON 解析失败"
  end
  local items = {}
  for _, it in ipairs(decoded) do
    if type(it) == "table" and type(it.line) == "number" and type(it.text) == "string" then
      local text2 = vim.trim(it.text)
      if text2 ~= "" and #items < 20 then
        if vim.fn.strdisplaywidth(text2) > 120 then
          text2 = vim.fn.strcharpart(text2, 0, 119) .. "…"
        end
        items[#items + 1] = { line = it.line - 1, text = text2 }
      end
    end
  end
  if #items == 0 then
    return nil, "trace 数据为空"
  end
  return items
end

function M.trace(code_lines, ft, cb, first_line)
  first_line = first_line or 1
  local numbered = {}
  for i, l in ipairs(code_lines) do
    numbered[#numbered + 1] = string.format("%3d| %s", first_line + i - 1, l)
  end
  local prompt = table.concat({
    "你是代码执行模拟器。你只有只读工具（codegraph_* 用于定位符号/类型/调用关系，read/grep/find/ls 用于读取相关代码），可按需读取被调用函数、结构体/类型定义来让 mock 数据更准确；禁止编辑或修改任何文件。",
    "尽量少查：能直接从函数体推断的就不要调用工具；确需读取被调函数/类型时，最多查 2-3 处关键定义，避免拖慢。",
    "",
    "下面是函数代码（带行号，行号是该文件的真实行号，从 1 开始）。请为其中的**关键行**模拟一次执行的 mock 数据：",
    "变量赋值、条件分支、函数调用、循环、return 等处各选一行（总数不超过 12 行），",
    "每条给一行『输入→输出』式的 mock 数据，例如: `x=3, y=5 → sum=8`、`len(items)=4 → i=0..3`。",
    "",
    "规则:",
    "1. 只输出一个 JSON 数组，不要任何解释文字、不要 markdown 围栏",
    '2. 数组元素形如 {"line": 行号, "text": "mock 数据"}',
    "3. line 必须是代码里真实存在的行号",
    "4. text 用中文+代码式短串，45 字以内",
    "5. 数据要具体合理（贴合该行真实语义），不要泛泛的描述",
    "",
    "文件类型: " .. (ft or "未知"),
    "```",
    table.concat(numbered, "\n"),
    "```",
  }, "\n")
  local h = M._backend()(prompt, {
    -- 与解释模式一致：允许只读工具（settings 里 tools=false 时仍会关掉），
    -- 让它能读被调函数/类型定义，从而提高逐行 mock 数据的准确性。
    on_done = function(err, answer, model)
      dispatch(function()
        if err then
          cb(err, nil, model)
          return
        end
        local items, perr = parse_trace_items(answer)
        cb(perr, items, model)
      end)
    end,
  })
  return h
end

function M.cancel(en)
  local h = jobs[en.id]
  if h then
    pcall(function()
      h:kill()
    end)
    jobs[en.id] = nil
  end
end

function M.cancel_all()
  for _, h in pairs(jobs) do
    pcall(function()
      h:kill()
    end)
  end
  jobs = {}
end

return M
