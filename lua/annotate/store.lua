-- 存储层: 项目级 JSON 持久化（<git-root>/.annotate/qa.json）
-- entry 结构:
--   { id, path (repo 相对), start, end_ (0-based 闭区间), hash (锚行指纹),
--     rounds = { {q, a, model, ts} }, shown (1-based 当前轮), ts, error }

local M = {}

local opts = { data_dir = ".annotate" }

-- 项目根 → 数据表（内存中的运行时态；entry 附带 buf/mark 等瞬态字段）
---@type table<string, {file: string, data: table}>
local projects = {}

-- trace 结构（mock 数据注释，与 QA entries 分开存）：
--   { id, path, start, end_ (0-based 闭区间), items = { {line (0-based), text} }, model, ts }

-- 单调计数器 + 时间戳生成 id
local seq = 0
local function new_id()
  seq = seq + 1
  return string.format("%08x%d", os.time() % 0xffffffff, seq)
end

local function git_root(path)
  local dir = vim.fs.dirname(vim.fn.fnamemodify(path, ":p"))
  local root = vim.fs.root(dir, { ".git" })
  return root or vim.fn.fnamemodify(path or vim.fn.getcwd(), ":p"):gsub("[/\\]$", "")
end

---path 规范化为「相对项目根」的 key；返回 root, rel
local function project_of(path)
  local abs = vim.fn.fnamemodify(path, ":p")
  local root = git_root(abs)
  local rel = vim.fs.relpath(root, abs)
  return root, rel
end

local function state_for(root, create)
  if projects[root] then
    return projects[root]
  end
  local dir = vim.fs.joinpath(root, opts.data_dir)
  local file = vim.fs.joinpath(dir, "qa.json")
  local data = nil
  if vim.fn.filereadable(file) == 1 then
    local ok, decoded = pcall(vim.json.decode, table.concat(vim.fn.readfile(file), "\n"))
    if ok and type(decoded) == "table" and type(decoded.entries) == "table" then
      decoded.traces = type(decoded.traces) == "table" and decoded.traces or {}
      data = decoded
    end
  end
  if data == nil then
    if not create then
      return nil
    end
    -- 无数据文件/解析失败: 仅在写路径（create）时落空表
    data = { version = 1, entries = {}, traces = {} }
  end
  projects[root] = { file = file, data = data, dir = dir }
  return projects[root]
end

function M.setup(user_opts)
  opts = vim.tbl_extend("force", opts, user_opts or {})
end

---测试用：清空运行时缓存（不动磁盘）
function M._reset()
  projects = {}
  seq = 0
end

---buffer 是否有已存在的注释（用于 BufReadPost 时判断要不要渲染）
function M.has_annotations(path)
  if not path or path == "" then
    return false
  end
  local root, rel = project_of(path)
  local st = state_for(root, false)
  if not st then
    return false
  end
  for _, en in ipairs(st.data.entries) do
    if en.path == rel then
      return true
    end
  end
  -- trace（mock 数据注释）也算：重开文件要恢复渲染
  for _, tr in ipairs(st.data.traces or {}) do
    if tr.path == rel then
      return true
    end
  end
  return false
end

---某 buffer 的全部 entry（懒加载项目状态并绑定 buf 瞬态字段）
function M.entries_for(buf)
  local path = vim.api.nvim_buf_get_name(buf)
  if path == "" then
    return {}
  end
  local root, rel = project_of(path)
  local st = state_for(root, true)
  local out = {}
  for _, en in ipairs(st.data.entries) do
    if en.path == rel then
      en.buf = buf
      out[#out + 1] = en
    end
  end
  return out
end

---当前 buffer 所属项目的根目录（无文件时 nil；,zL 列表跳转用）
function M.project_root(buf)
  local path = vim.api.nvim_buf_get_name(buf or 0)
  if path == "" then
    return nil
  end
  return (project_of(path))
end

---当前项目的全部 entry（跨文件；按 path+行排序，跳转时按需 edit）
function M.entries_all(buf)
  local path = vim.api.nvim_buf_get_name(buf or 0)
  if path == "" then
    return {}
  end
  local root = project_of(path)
  local st = state_for(root, true)
  return vim.list_extend({}, st.data.entries)
end

function M.entry_end(en, start)
  start = start or en.start
  if en.end_ == nil or en.end_ == en.start then
    return start
  end
  -- 范围与锚点一起移动：保留原始跨度
  return start + (en.end_ - en.start)
end

function M.anchor_hash(buf, row)
  local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
  return vim.fn.sha256(vim.trim(line))
end

local anchor_hash = M.anchor_hash

---@return table entry
function M.add_entry(buf, s, e, question)
  local path = vim.api.nvim_buf_get_name(buf)
  local root, rel = project_of(path)
  local st = state_for(root, true)
  local en = {
    id = new_id(),
    path = rel,
    start = s,
    end_ = e,
    hash = anchor_hash(buf, s),
    rounds = { { q = question, a = nil, model = nil, ts = os.time() } },
    shown = 1,
    ts = os.time(),
  }
  table.insert(st.data.entries, en)
  en.buf = buf
  return en
end

function M.add_round(en, question)
  en.rounds = en.rounds or {}
  en.rounds[#en.rounds + 1] = { q = question, a = nil, ts = os.time() }
  en.shown = #en.rounds
  en.ts = os.time()
  en.error = nil
end

function M.delete_entry(en)
  for root, st in pairs(projects) do
    for i, cand in ipairs(st.data.entries) do
      if cand == en or cand.id == en.id then
        table.remove(st.data.entries, i)
        return
      end
    end
  end
end

function M.reanchor(en, s, e)
  local buf = en.buf
  if buf and vim.api.nvim_buf_is_valid(buf) then
    en.hash = M.anchor_hash(buf, s)
  end
  en.start = s
  en.end_ = math.max(s, e or s)
  en.ts = os.time()
end

function M.cycle(en, delta)
  local n = #(en.rounds or {})
  if n <= 1 then
    return
  end
  en.shown = ((en.shown or n) - 1 + delta) % n + 1
end

---entry 当前是否「漂移」：锚行内容与创建时不同
function M.is_stale(en)
  local buf = en.buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return false
  end
  local count = vim.api.nvim_buf_line_count(buf)
  if en.start >= count then
    return true
  end
  return anchor_hash(buf, en.start) ~= en.hash
end

---递归建目录（vim.uv 实现，可在 luv 回调上下文安全调用）
local function mkdirp(path)
  local cur = ""
  for seg in path:gmatch("[^/]+") do
    cur = cur .. "/" .. seg
    vim.uv.fs_mkdir(cur, 493) -- 已存在时静默失败
  end
end

-- 持久化字段白名单：mark/buf 是运行时状态，绝不能落盘
-- （泄漏的失效 mark 会让 entry_start 拿到空表误判 nil）
local PERSIST_KEYS = { "id", "path", "start", "end_", "hash", "rounds", "shown", "ts" }
local ROUND_KEYS = { "q", "a", "model", "ts", "err" }

local function to_persist(en)
  local o = {}
  for _, k in ipairs(PERSIST_KEYS) do
    o[k] = en[k]
  end
  if o.rounds then
    local rs = {}
    for i, r in ipairs(o.rounds) do
      local c = {}
      for _, k in ipairs(ROUND_KEYS) do
        c[k] = r[k]
      end
      rs[i] = c
    end
    o.rounds = rs
  end
  return o
end

-- ── trace（mock 数据注释）──────────────────────────────────────

---添加/替换一条 trace（同文件同 start 直接覆盖，,zd 重按 = 重新生成）
function M.add_trace(buf, s, e, items, model)
  local path = vim.api.nvim_buf_get_name(buf)
  local root, rel = project_of(path)
  local st = state_for(root, true)
  -- 同文件旧 trace: 覆盖式替换
  for i, tr in ipairs(st.data.traces) do
    if tr.path == rel then
      table.remove(st.data.traces, i)
      break
    end
  end
  local tr = {
    id = new_id(),
    path = rel,
    start = s,
    end_ = e,
    items = items,
    model = model,
    ts = os.time(),
  }
  table.insert(st.data.traces, tr)
  tr.buf = buf
  return tr
end

---该文件全部 trace（附 buf 运行时字段）
function M.traces_for(buf)
  local path = vim.api.nvim_buf_get_name(buf)
  if path == "" then
    return {}
  end
  local root, rel = project_of(path)
  local st = state_for(root, true)
  local out = {}
  for _, tr in ipairs(st.data.traces) do
    if tr.path == rel then
      tr.buf = buf
      out[#out + 1] = tr
    end
  end
  return out
end

---删除该文件的 trace，返回被删的（无则 nil）
function M.delete_trace(buf)
  local path = vim.api.nvim_buf_get_name(buf)
  if path == "" then
    return nil
  end
  local root, rel = project_of(path)
  local st = state_for(root, false)
  if not st then
    return nil
  end
  for i, tr in ipairs(st.data.traces) do
    if tr.path == rel then
      table.remove(st.data.traces, i)
      return tr
    end
  end
  return nil
end

function M.save()
  for _, st in pairs(projects) do
    -- 只写白名单字段；mark/buf 等运行时状态留在内存里
    local payload = { version = st.data.version, entries = {}, traces = {} }
    for _, en in ipairs(st.data.entries) do
      payload.entries[#payload.entries + 1] = to_persist(en)
    end
    for _, tr in ipairs(st.data.traces or {}) do
      payload.traces[#payload.traces + 1] = {
        id = tr.id, path = tr.path, start = tr.start, end_ = tr.end_,
        items = tr.items, model = tr.model, ts = tr.ts,
      }
    end
    local json = vim.json.encode(payload)
    mkdirp(st.dir)
    local f = io.open(st.file, "w")
    if f then
      f:write(json)
      f:close()
    end
  end
end

return M
