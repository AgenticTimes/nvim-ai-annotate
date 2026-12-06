# annotate.nvim

代码内 AI 问答注释 — 受 [punchlist.nvim](https://github.com/daler/punchlist.nvim) 启发，
把「注释」升级为「AI 问答」：在代码行/选区上提问，pi 的一次性回答直接渲染为
virtual text 注释；注释锚在 extmark 上跟随编辑移动，持久化到项目目录，
后续看代码时继续可见。

## 工作流

1. 光标停在代码行（或 visual 选中一段），按 `,za` 提问
2. 浮窗输入问题，回车提交（`Ctrl-J` 换行）；浮窗下方会显示**锚定的代码预览**（文件:行 + 内容），明确将要问的对象
3. **直接回车（空提交）= "解释这段/这行代码"** — 选中 → `,za` → 回车，最少按键完成"这段是干嘛的"
4. 行下方出现 `❓ 问题` + **流式答案**（pi --mode rpc 的增量文本实时渲染，100ms 节流 + ▌ 光标），回答完成后：
   - **浮框自动弹出**（钉在注释行旁，光标一动/换窗即自动收起）
   - 注释同时钉进行内（virtual text），持久可见
5. 对答案不满意：再按 `,za` 追问优化（自动带上之前的问答上下文），
   `,zo` / `,zO` 在多轮回答间切换
6. 后续重开文件：注释从磁盘加载重新渲染，照常可见

## 键位（`<localleader>` = `,`；空格 `SPC z *` 等价已注册）

| 键位     | 模式    | 作用                                  |
|----------|---------|---------------------------------------|
| `,za`    | n / v   | 提问；行上已有注释则追问优化；空回车=“解释这段代码” |
| `,zd`    | n       | **trace 模式**：给光标所在函数的关键行生成 mock 数据注释（`⇄ 输入→输出`）；重按 = 重新生成 |
| `,zl`    | n       | 本文件注释列表（回车跳转）            |
| `,zl` → `L`（`,zL`） | n | 项目全部注释列表（跨文件跳转） |
| `,zp`    | n       | 浮窗查看全部问答轮次                  |
| `,zy`    | n       | **复制**当前注释的全部问答到系统剪贴板 |
| `,zx`    | n       | 删除本行注释（本文件有 trace 时删 trace） |
| `,zr`    | n / v   | 重新锚定（锚行被改动、标记 ⚠ 后用）   |
| `,zt`    | n       | 展开或折叠本文件所有注释              |
| `,z]` / `,z[` | n  | 跳到下一个 / 上一个注释               |
| `,zo` / `,zO` | n  | 切换下一轮 / 上一轮回答               |

对应命令：`:AnnotateAsk`、`:AnnotateTrace`、`:AnnotatePeek`、`:AnnotateCopy`、`:AnnotateDelete`、`:AnnotateReanchor`、
`:AnnotateToggle`、`:AnnotateNext` / `:AnnotatePrev`、`:AnnotateRound`、`:AnnotateRefresh`。
`:5,12AnnotateAsk 这个函数是干嘛的` 可直接对范围提问。

### trace 模式（`,zd`）

光标放进函数里按 `,zd`（或 `SPC z d`），AI 会为函数内关键行（赋值/分支/
调用/return）各生成一条 mock 数据注释，渲染在该行行尾：

```
  cfg, err := config.NewFromFile(c)  ⇄ c="config/app-config.yaml" → cfg=…
  if err != nil {                    ⇄ err=nil → 条件不成立,跳过错误分支
```

- **不截断**：放得下 → 行尾内联；放不下（代码行长）→ 整条移到该行下方
  独立虚拟行显示全文（CJK 安全折行，绝不词中折行）
- 生成中显示 `⇄ ⏳ trace 生成中…`；180s 超时兜底，失败自动清理
- **不改代码文件一个字节**：纯 virtual text 装饰 + `.annotate/qa.json` 持久化，
  重开文件自动恢复；`,zd` 重按 = 重新生成，`,zx` 删除
- 函数范围检测优先 treesitter，无解析器时按空行段落回退（Go 等够用）

## 存储

- 按 git root 定位（无 git 则用 cwd），写入 `.annotate/qa.json`
- 锚行内容有 SHA256 指纹；行被改动后注释标记 `⚠ 已漂移`，内容仍保留，
  `,zr` 重新锚定即可
- 建议把 `.annotate/` 加入 `.gitignore`（本插件不代改）

## 配置

```lua
require("annotate").setup({
  data_dir = ".annotate",
  model = nil,        -- 传给 pi 的 --model；nil 用 pi 全局默认
  keymaps = true,
  wrap_width_max = 88,
  tools = nil,        -- 只读工具白名单；nil=默认只读集，false=--no-tools
})
```

AI 后端走 `pi --mode rpc --no-session`（一次性、不落会话）。默认只放行
**只读**工具：`read/grep/find/glob/ls` + `codegraph_*` —— AI 可按需用
codegraph 定位代码位置、读取相关代码来理解上下文，但**不含** `edit/write/bash`，
不会改动任何文件。`trace` 模式（`,zd`）同样默认用这套只读工具，可读取被调
用函数/类型定义来让逐行 mock 数据更准确（它本来就已拿到光标所在函数的完整代码）。
回答完成后落盘。`tools` 可覆盖白名单（字符串），设为 `false` 回到完全无工具。

## 测试

```
nvim --headless -u NONE -l tests/qa_test.lua
```
