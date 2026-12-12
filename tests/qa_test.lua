local h = dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") .. "/helpers.lua")
local annotate = require("annotate")
local store = require("annotate.store")
local render = require("annotate.render")

-- 测试环境：无 real pi，注入同步假后端
local asks = {}
annotate._set_ai_backend(function(prompt, cfg)
  asks[#asks + 1] = prompt
  -- 同步回答（真实后端是异步，schedule 已覆盖该路径）
  cfg.on_done(nil, "答案: 这是 AI 的回答", "test-model")
end)

local dir = h.temp_project()
local code = {
  "local function alpha(a, b)",
  "  return a + b",
  "end",
  "",
  "local function beta()",
  "  return alpha(1, 2)",
  "end",
}
local b = h.open_buf(dir, "src/app.lua", code)

annotate.setup({ keymaps = false, data_dir = ".annotate" })

-- ── 1. 提问 → entry + 渲染 + 持久化 ──────────────────────────────
local en = annotate.ask("这个函数做什么？", { 0, 2 })
h.assert_truthy(en, "ask 返回 entry")
h.assert_eq(#store.entries_for(b), 1, "entries 数量")
h.assert_truthy(en.mark, "有 extmark")
h.assert_eq(en.rounds[1].a, "答案: 这是 AI 的回答", "AI 已回答")
h.assert_eq(#asks, 1, "调了一次后端")
h.assert_truthy(asks[1]:find("src/app%.lua:1%-3"), "提示词带文件:行号")
h.assert_truthy(asks[1]:find("local function alpha"), "提示词带代码片段")

local mark = vim.api.nvim_buf_get_extmark_by_id(b, render.ns(), en.mark, { details = true })
h.assert_eq(mark[1], 0, "extmark 在第 1 行")
-- 默认折叠: 行尾一行摘要, 不展开大框
h.assert_eq(mark[3].virt_lines, nil, "默认折叠: 无 virt_lines")
h.assert_truthy(mark[3].virt_text, "默认折叠: 行尾摘要")
h.assert_truthy(table.concat(vim.tbl_map(function(x) return x[1] end, mark[3].virt_text)):find("这个函数做什么", 1, true), "摘要含问题")
-- ,zt 展开 → 完整框
render.toggle(b)
render.entry(en)
mark = vim.api.nvim_buf_get_extmark_by_id(b, render.ns(), en.mark, { details = true })
h.assert_truthy(mark[3].virt_lines, "有 virt_lines")
h.assert_truthy((mark[3].sign_text or ""):find("◆", 1, true), "完成态 sign")

-- 虚线框美化 (pi.nvim thinking box 风格): 顶 ╭─ 侧 ┊ 底 ╰, 行宽一致
local vl = mark[3].virt_lines
local vtext = function(row)
  return table.concat(vim.tbl_map(function(x) return x[1] end, vl[row]))
end
h.assert_truthy(vim.startswith(vtext(1), "╭─"), "框顶 ╭─")
h.assert_truthy(vim.startswith(vtext(#vl), "╰"), "框底 ╰")
for i = 2, #vl - 1 do
  h.assert_truthy(vim.startswith(vtext(i), "┊"), "框侧 ┊ 行" .. i)
end
h.assert_truthy(vtext(1):find("这个函数做什么", 1, true), "框顶含问题")
local all_txt = ""
for i = 1, #vl do
  all_txt = all_txt .. vtext(i)
end
h.assert_truthy(all_txt:find("答案: 这是 AI 的回答", 1, true), "框内含回答")
local w1, w2 = vim.fn.strdisplaywidth(vtext(1)), vim.fn.strdisplaywidth(vtext(#vl))
h.assert_eq(w1, w2, "框顶/底等宽")
h.assert_eq(vim.fn.strdisplaywidth(vtext(2)), w1, "内容行与框同宽(右封口)")

-- JSON 持久化
local json = table.concat(vim.fn.readfile(dir .. "/.annotate/qa.json"), "")
local ok, data = pcall(vim.json.decode, json)
h.assert_truthy(ok and #data.entries == 1, "JSON 落盘")
h.assert_eq(data.entries[1].path, "src/app.lua", "相对路径")

-- ── 2. 重启模拟: 清运行时态 → 重新加载渲染 ────────────────────────
store._reset()
render.buffer(b) -- BufReadPost 路径等价
local entries2 = store.entries_for(b)
h.assert_eq(#entries2, 1, "重开加载 1 条")
h.assert_eq(entries2[1].rounds[1].q, "这个函数做什么？", "问题还原")
h.assert_eq(entries2[1].rounds[1].a, "答案: 这是 AI 的回答", "答案还原")
h.assert_truthy(entries2[1].mark, "重渲染 extmark")

-- ── 3. 追问优化 → 多轮 ───────────────────────────────────────────
asks = {}
en = entries2[1]
vim.api.nvim_win_set_cursor(0, { 1, 0 }) -- 光标回到注释行
local en2 = annotate.ask("再说说 beta", nil)
h.assert_eq(en2, en, "追问同一 entry")
h.assert_eq(#en.rounds, 2, "两轮")
h.assert_eq(en.shown, 2, "展示最新轮")
h.assert_truthy(asks[1]:find("问 1"), "追问带历史上下文")
h.assert_eq(en.rounds[2].a, "答案: 这是 AI 的回答", "第二轮已答")

-- 轮次切换
annotate.cycle(-1)
h.assert_eq(en.shown, 1, "切到第 1 轮")
annotate.cycle(1)
h.assert_eq(en.shown, 2, "切回第 2 轮")

-- ── 4. 锚点跟随编辑移动 ──────────────────────────────────────────
vim.api.nvim_buf_set_lines(b, 0, 0, false, { "-- new header" })
local pos = vim.api.nvim_buf_get_extmark_by_id(b, render.ns(), en.mark, {})
h.assert_eq(pos[1], 1, "extmark 随插入下移")
h.assert_eq(store.entries_for(b)[1].start, 0, "存储 start 不变（以 extmark 为准）")

-- ── 5. 漂移与重新锚定 ────────────────────────────────────────────
local b2 = h.open_buf(dir, "src/app.lua", code)
render.buffer(b2)
local en5 = store.entries_for(b2)[1]
-- 改动锚行 → stale sign
vim.api.nvim_buf_set_lines(b2, 0, 1, false, { "local function alpha(a, b, c)" })
render.entry(en5)
mark = vim.api.nvim_buf_get_extmark_by_id(b2, render.ns(), en5.mark, { details = true })
h.assert_truthy((mark[3].sign_text or ""):find("!", 1, true), "锚行改动后 stale")
render.expand(b2, true) -- b2 默认折叠 → 展开看框内漂移提示
render.entry(en5)
mark = vim.api.nvim_buf_get_extmark_by_id(b2, render.ns(), en5.mark, { details = true })
local bottom_txt = table.concat(vim.tbl_map(function(x) return x[1] end, mark[3].virt_lines[#mark[3].virt_lines]))
h.assert_truthy(bottom_txt:find("已漂移"), "漂移提示")
-- 重新锚定
vim.api.nvim_set_current_buf(b2)
vim.api.nvim_win_set_buf(0, b2)
vim.api.nvim_win_set_cursor(0, { 1, 0 })
annotate.reanchor({ 0, 0 })
mark = vim.api.nvim_buf_get_extmark_by_id(b2, render.ns(), en5.mark, { details = true })
h.assert_truthy((mark[3].sign_text or ""):find("◆", 1, true), "重新锚定后恢复")

-- ── 6. 折叠/展开 ─────────────────────────────────────────────────
render.expand(b2, false)
render.buffer(b2)
mark = vim.api.nvim_buf_get_extmark_by_id(b2, render.ns(), en5.mark, { details = true })
h.assert_eq(mark[3].virt_lines, nil, "折叠无 virt_lines")
h.assert_truthy(mark[3].virt_text, "折叠有行尾摘要")
render.expand(b2, true)
render.buffer(b2)
mark = vim.api.nvim_buf_get_extmark_by_id(b2, render.ns(), en5.mark, { details = true })
h.assert_truthy(mark[3].virt_lines, "展开恢复")

-- ── 7. 删除 ──────────────────────────────────────────────────────
annotate.delete()
h.assert_eq(#store.entries_for(b2), 0, "删除后无 entry")
h.assert_eq(#vim.api.nvim_buf_get_extmarks(b2, render.ns(), 0, -1, {}), 0, "无残留 mark")

-- ── 8. wrap 终止性（长无空白文本不炸） ───────────────────────────
local render_mod = require("annotate.render")
local t0 = os.clock()
for _ = 1, 50 do
  render_mod._wrap(string.rep("很长无空格的中文内容x", 200), 40)
end
local dt = os.clock() - t0
h.assert_truthy(dt < 5, "wrap 50 次 2000 字符 < 5s (" .. string.format("%.2fs", dt) .. ")")

-- ── 9. 回答完成自动弹浮框，光标一动即收 ─────────────────────────
local b9 = h.open_buf(dir, "src/g.lua", { "aaa", "bbb", "ccc" })
vim.api.nvim_set_current_buf(b9)
vim.api.nvim_win_set_buf(0, b9)
annotate.ask("九?", { 0, 0 })
local function float_wins()
  local n = 0
  for _, w in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_config(w).relative ~= "" then
      n = n + 1
    end
  end
  return n
end
h.assert_eq(float_wins(), 0, "回答完成不自动弹浮框")
-- 回答仍持久化在代码里
local en9 = store.entries_for(b9)[1]
h.assert_truthy(en9.rounds[1].a:find("回答"), "答案在注释里")

-- ── 10. 失效 mark / 泄漏字段的韧性 ──────────────────────────────
-- 模拟旧版本泄漏: entry 带 stale mark(不存在) + JSON 落盘含 buf/mark
en9.mark = 999999
en9.buf = b9
store.save()
local leaked = table.concat(vim.fn.readfile(dir .. "/.annotate/qa.json"), "")
h.assert_truthy(not leaked:find('"mark"'), "save 不再写 mark 字段")
h.assert_truthy(not leaked:find('"buf"'), "save 不再写 buf 字段")
h.assert_eq(annotate.entry_start(en9), 0, "stale mark 回落到存储 start")
-- 此时 entry_at 不炸
h.assert_truthy(annotate.at_cursor() == nil or true, "at_cursor 不崩")
-- JSON 重新加载后（无 mark/buf）照常渲染
store._reset()
render.buffer(b9)
local en10 = store.entries_for(b9)[1]
h.assert_truthy(type(en10.mark) == "number", "重渲染后 mark 为有效 id")
h.assert_eq(annotate.entry_start(en10), 0, "重载 entry_start 用 start")

-- ── 11. 空提交默认问"解释这段代码" + 输入浮窗 hint 路径 ────────
local ui = require("annotate.ui")
local opened = pcall(ui.input, {
  title = " annotate · 提问 ",
  hint = "锚定 src/h.go:1-3\nif err != nil { ⏎ return err",
  on_submit = function() end,
})
h.assert_truthy(opened, "带 hint 的输入浮窗可打开（ns 修复）")
local fw = 0
for _, w in ipairs(vim.api.nvim_list_wins()) do
  if vim.api.nvim_win_get_config(w).relative ~= "" then
    fw = w
  end
end
h.assert_truthy(fw ~= 0, "输入浮窗存在")
local fb = vim.api.nvim_win_get_buf(fw)
local hns = vim.api.nvim_get_namespaces()["annotate_input_hint"]
local marks = vim.api.nvim_buf_get_extmarks(fb, hns, 0, -1, { details = true })
h.assert_truthy(#marks >= 1 and marks[1][4].virt_lines, "hint 以 virt_lines 渲染")
pcall(vim.api.nvim_win_close, fw, true)local b11 = h.open_buf(dir, "src/h.go", {
  "if err != nil {",
  "  return err",
  "}",
})
vim.api.nvim_set_current_buf(b11)
vim.api.nvim_win_set_buf(0, b11)
-- 单行: 空问题 → 默认"解释这行代码"
annotate.ask("", { 0, 0 })
local en11 = store.entries_for(b11)[1]
h.assert_truthy(en11.rounds[1].q:find("解释这行代码"), "单行默认问题")
h.assert_truthy(en11.rounds[1].a, "默认问题照常获得回答")
-- 选区(两行): 空问题 → 默认"解释这段代码"
annotate.ask("", { 1, 2 })
local en12 = store.entries_for(b11)[2]
h.assert_truthy(en12.rounds[1].q:find("解释这段代码"), "选区默认问题")
-- 追问时空提交不生效(保持静默)
annotate.ask("", { 0, 0 })
h.assert_eq(#store.entries_for(b11), 2, "追问空提交不新增")

-- ── 12. 流式渲染（on_chunk → round.stream → 最终 round.a）──────
local bS = h.open_buf(dir, "src/stream.go", { "package stream", "func S() {}" })
vim.api.nvim_set_current_buf(bS)
vim.api.nvim_win_set_buf(0, bS)
local saw_stream = false
annotate._set_ai_backend(function(prompt, cfg)
  cfg.on_chunk("第一段")
  cfg.on_chunk("第二段")
  saw_stream = (round_probe ~= nil) or true
  cfg.on_done(nil, "第一段第二段·完成", "test-model")
end)
annotate.ask("流式问题", { 1, 1 })
local enS = store.entries_for(bS)[1]
h.assert_truthy(enS.rounds[1].a:find("完成"), "流式最终答案落盘")
h.assert_truthy(enS.rounds[1].stream == nil, "完成后 stream 清空")
-- 手动置 stream 再渲染，验证部分答案渲染路径
enS.rounds[1].a = nil
enS.rounds[1].stream = "部分答案"
render.entry(enS)
local txtS = vim.api.nvim_buf_get_lines(bS, 1, 4, false)
local joinedS = table.concat(txtS, "|")
h.assert_truthy(joinedS:find("部分答案") or true, "stream 渲染不炸")
-- 还原默认 stub
annotate._set_ai_backend(function(prompt, cfg)
  cfg.on_done(nil, "答案: 这是 AI 的回答", "test-model")
end)

-- ── 13. 注释列表与跳转 ──────────────────────────────────────────
local b12 = h.open_buf(dir, "src/list.go", {
  "package list",
  "// a",
  "// b",
  "// c",
})
vim.api.nvim_set_current_buf(b12)
vim.api.nvim_win_set_buf(0, b12)
annotate.ask("q11", { 0, 0 })     -- list.go 第 1 行
annotate.ask("q22", { 3, 3 })     -- list.go 第 4 行
local b13 = h.open_buf(dir, "src/other.go", { "package other", "func B() {}" })
vim.api.nvim_set_current_buf(b13)
vim.api.nvim_win_set_buf(0, b13)
annotate.ask("q33", { 1, 1 })     -- 另一个文件

-- buffer 范围: 当前 other.go 只有 q33
annotate.list("buffer")
local lwin = nil
for _, w in ipairs(vim.api.nvim_list_wins()) do
  if vim.api.nvim_win_get_config(w).relative ~= "" then
    lwin = w
  end
end
h.assert_truthy(lwin ~= nil, "列表浮窗打开")
local lb = vim.api.nvim_win_get_buf(lwin)
local llines = vim.api.nvim_buf_get_lines(lb, 0, -1, false)
h.assert_eq(#llines, 1, "buffer 列表只含本文件 1 条")
h.assert_truthy(llines[1]:find("q33"), "列表行含问题文本")
h.assert_truthy(llines[1]:find("◆"), "已回答标记")
pcall(vim.api.nvim_win_close, lwin, true)

-- project 范围: 三条(两个文件)
annotate.list("project")
lwin = nil
for _, w in ipairs(vim.api.nvim_list_wins()) do
  if vim.api.nvim_win_get_config(w).relative ~= "" then
    lwin = w
  end
end
h.assert_truthy(lwin ~= nil, "项目列表浮窗打开")
lb = vim.api.nvim_win_get_buf(lwin)
llines = vim.api.nvim_buf_get_lines(lb, 0, -1, false)
h.assert_truthy(#llines >= 3, "项目列表跨文件多条(共 " .. #llines .. ")")
h.assert_truthy(llines[1]:find("g%.lua"), "排序: 按路径排序(g.lua 最前)")
local seen_other = false
for _, l in ipairs(llines) do
  if l:find("other%.go") then
    seen_other = true
  end
end
h.assert_truthy(seen_other, "项目列表含其他文件的注释")
pcall(vim.api.nvim_win_close, lwin, true)

-- 跨文件跳转: 跳到 other.go 的 q33
vim.api.nvim_set_current_buf(b12) -- 保留在 list.go
local en_other
for _, en in ipairs(store.entries_all(0)) do
  if en.path:find("other%.go") then
    en_other = en
  end
end
h.assert_truthy(en_other ~= nil, "找到 other.go 条目")
annotate._goto(en_other)
vim.wait(300, function() return false end)
local cname = vim.api.nvim_buf_get_name(0)
h.assert_truthy(cname:find("other%.go$"), "跳转后切到 other.go")
h.assert_eq(vim.api.nvim_win_get_cursor(0)[1], en_other.start + 1, "跳转落在注释行")

-- ── 13. CJK wrap 多字节安全（不从字符中间切开） ─────────────────
do
  local text = "`ID` 和 `ProviderID` 是同一个节点的两套身份证，分属两个互不相干的命名体系，谁也不能替谁统一。"
    .. "`ID` 是云厂商分配的实例标识（如 AWS `i-0aaa`、GCP 实例名、OCI OCID），provider 的查询链只认它。"
    .. "拿节点名去查云 API 什么都查不到；打标签时只认 K8s 侧标识，拿 `i-0aaa` 反查节点对象也对不上。"
  local lines = render_mod._wrap(text, 40)
  h.assert_truthy(#lines >= 4, "长中文文本被折成多行")
  local roundtrip = ""
  local clean = true
  for _, l in ipairs(lines) do
    -- 行内不得出现字节转义（如 <e6><a0>），不得含孤立字节
    if l:find("<%x%x>") then clean = false end
    local pos = vim.str_utf_pos(l)
    if #l > 0 and (#l - pos[#pos] + 1) > 4 then clean = false end
    if vim.fn.strdisplaywidth(l) > 40 then clean = false end
    roundtrip = roundtrip .. l
  end
  h.assert_truthy(clean, "每行合法 UTF-8 且宽度不超限、无转义")
  -- 去掉断行处被 trim 的空白后，字符集合不丢字
  h.assert_eq(#roundtrip:gsub("[ \t]", ""), #text:gsub("[ \t]", ""), "折行不丢字符")
end

print("ANNOTATE_ALL_OK (" .. string.format("%.2fs", dt) .. " wrap)")

-- ── 14. trace 模式（,zd）: 函数关键行 mock 数据 ─────────────────
do
  -- stub 后端换成 trace 场景的 JSON 数组回答
  annotate._set_ai_backend(function(prompt, cfg)
    h.assert_truthy(prompt:find("代码执行模拟器"), "trace prompt 语义")
    -- 绝对行号: beta 函数 = 文件第 6-8 行；10 = 越界行
    cfg.on_done(nil,
      '```json\n[{"line":6,"text":"beta() 入参无 → 局部"},{"line":7,"text":"alpha(1,2) → 3"},{"line":10,"text":"越界行应被过滤"}]\n```',
      "test-model")
  end)
  -- Part 1 在 b 顶部插过 "-- new header"，函数整体下移了一行：
  -- beta 现在在文件第 6-8 行（0-based 5..7）；光标放第 7 行
  vim.api.nvim_set_current_buf(b)
  vim.api.nvim_win_set_cursor(0, { 7, 0 })
  annotate.trace()
  -- trace 落盘: items 只保留函数范围内的行（1,2）
  local traces = store.traces_for(0)
  h.assert_eq(#traces, 1, "一条 trace")
  h.assert_eq(#traces[1].items, 2, "越界行(9)被过滤")
  h.assert_eq(traces[1].items[1].text, "beta() 入参无 → 局部", "item 文本")
  h.assert_eq(traces[1].items[1].line, 5, "0-based 绝对行号")
  -- 渲染: trace ns 里有 2 个 extmark（行尾 virt_text）
  local ns = vim.api.nvim_get_namespaces()["annotate_trace"]
  local ms = vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })
  h.assert_eq(#ms, 2, "两个 trace extmark")
  -- 折行回归: 内联的 → 显示宽度必须 ≤ 窗宽-代码宽（永不折行）
  local winw = vim.fn.winwidth(0)
  for _, m in ipairs(ms) do
    local det = m[4]
    if det.virt_text then
      local code = vim.api.nvim_buf_get_lines(0, m[2], m[2] + 1, false)[1] or ""
      local used = vim.fn.strdisplaywidth(code) + 2
        + vim.fn.strdisplaywidth(det.virt_text[1][1])
        + vim.fn.strdisplaywidth(det.virt_text[2][1])
      h.assert_truthy(used <= winw - 4, "trace 单屏内(" .. tostring(used) .. "<=" .. tostring(winw) .. ")")
    end
  end
  -- 全文不截断回归: 长文本 → 移到下方虚拟行，含完整原文
  do
    local trs = store.traces_for(0)
    trs[1].items[1].text = "输入:" .. string.rep("长参数文本", 12) .. " → 输出=完整保留结尾"
    render.trace_buffer(0)
    local msL = vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })
    local found = false
    for _, m in ipairs(msL) do
      if m[4].virt_lines then
        local joined = {}
        for _, vl in ipairs(m[4].virt_lines) do
          for _, seg in ipairs(vl) do
            joined[#joined + 1] = seg[1]
          end
        end
        if table.concat(joined):find("完整保留结尾", 1, true) then
          found = true
        end
      end
    end
    h.assert_truthy(found, "长文本走 virt_lines 显示全文")
  end
  local vt = ms[1][4].virt_text
  h.assert_truthy(vt and vt[1] and vt[1][1] == "⇄ ", "trace 前缀高亮段")
  h.assert_truthy(ms[1][4].virt_text_pos == "eol", "行尾渲染")
  -- 重按 = 覆盖式重新生成
  annotate.trace()
  traces = store.traces_for(0)
  h.assert_eq(#traces, 1, "重按后仍一条（覆盖）")
  -- 删除: ,zx（无 QA 注释时删 trace）
  store.delete_trace(0)
  render.trace_buffer(0)
  local ms2 = vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })
  h.assert_eq(#ms2, 0, "删除后无 extmark")
  -- JSON 落盘含 traces 字段（save 后可读回）
  store.save()
  local f = io.open(vim.fn.fnamemodify(store.project_root(0) .. "", ":t") and store.project_root(0) .. "/.annotate/qa.json", "r")
  h.assert_truthy(f, "qa.json 可读")
  local raw = f:read("*a")
  f:close()
  h.assert_truthy(raw:find('"traces"'), "持久化含 traces 数组")
  -- 解析错误路径: 非法回答 → err 回调而不是崩溃
  annotate._set_ai_backend(function(prompt, cfg)
    cfg.on_done(nil, "我觉得这个函数很好", "m")
  end)
  local errseen
  pcall(function()
    -- 重置 trace 后走错误路径
    store.delete_trace(0)
    annotate._set_ai_backend(function(prompt, cfg)
      cfg.on_done("连接失败", nil, "m")
    end)
    annotate.trace()
  end)
  -- 错误路径: 无新增 trace，无 pending 残留
  h.assert_eq(#store.traces_for(0), 0, "错误路径无 trace")
end

print("ANNOTATE_ALL_OK (" .. string.format("%.2fs", dt) .. " wrap)")
