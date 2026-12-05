## [2026-11-29 11:15] | Task: 新增物理内屏窗口放置

### 🤖 Execution Context
* **Agent ID**: `development-specialist`
* **Base Model**: `Codex`
* **Runtime**: `Codex desktop; macOS 27.2 SDK; macOS 14 deployment target`

### 📥 User Query
> 新增 `window_placement=builtin_display`，把专员开发测试窗口放到 MacBook 唯一物理内屏；必须精确 PID/window_id、非激活、fail closed，并完成逐窗恢复/释放、负例和安装版真实 MCP 验收。

### 🛠 Changes Overview
**Scope:** macOS native app agent, OpenComputerUseKit, JS REPL adapter, fixture and documentation.

**Key Actions:**
- **Display contract**: 从实时在线显示器列表选择唯一 `CGDisplayIsBuiltin=1` 屏幕，校验在线、活动、醒着且不在硬件/软件镜像集合；几何和可见性无法确认时停止，不回退 `right_display`。
- **Exact window transaction**: 要求精确运行 PID、positive `window_id` 和当前 on-screen AXWindow；sheet 只解析到唯一确认的父窗口。原完整 frame 在任何 AX 写入前持久化。
- **Recovery lifecycle**: 记录 task/connection owner、PID、process start、requested/parent/window IDs、phase、三类 frame、display ID 和 protocol。使用 `0600` JSON 与跨进程窗口锁；未确认写入按同一窗口回滚，并保留 `restore_uncertain` / `identity_unknown`。
- **Scoped restore/release**: `restore` 和 `release` 必须带准确 `window_id`；live 窗口拒绝 release，不提供 App 级批量恢复。占用 owner 才能操作记录。
- **Fixture path**: 测试 fixture 可被环境变量直接定向到内屏且不激活应用；拒绝在外接屏首绘后迁移的测试路径。
- **Review follow-up**: 恢复路径允许在任一 Space 精确认回已存活窗口但不激活或切换 Space；release 只有 AX 与 WindowServer 都明确 gone 才清记录；恢复记录文件及父目录使用 `F_FULLFSYNC`；AX 与 WindowServer 原始 frame 必须一致；sheet 关闭在写前停止；安装 smoke 要求两名 owner 都实际发生 frame 变化并恢复。

### 🧠 Design Intent (Why)
物理内屏是专员开发测试的专用落点，不是通用虚拟屏的恢复。窗口跨显示器移动会改变用户可见现场，因此能力必须先证明显示器、窗口、父窗和进程身份，再在任何 AX 写入前保存恢复事实；写入结果不确定时保留现场，不用右外接屏或其他批量动作掩盖失败。

### 📁 Files Modified
- `packages/OpenComputerUseKit/Sources/OpenComputerUseKit/BuiltinDisplayPlacement.swift`
- `packages/OpenComputerUseKit/Sources/OpenComputerUseKit/AgentDisplay.swift`
- `packages/OpenComputerUseKit/Sources/OpenComputerUseKit/ComputerUseService.swift`
- `packages/OpenComputerUseKit/Sources/OpenComputerUseKit/ExactAXWindowBinding.swift`
- `packages/OpenComputerUseKit/Sources/OpenComputerUseKit/AppDiscovery.swift`
- `packages/OpenComputerUseKit/Sources/OpenComputerUseKit/ToolDefinitions.swift`
- `apps/OpenComputerUse/Sources/OpenComputerUse/MacOSAppAgentProxy.swift`
- `apps/OpenComputerUseFixture/Sources/OpenComputerUseFixture/main.swift`
- `scripts/node-repl/open-computer-use-repl.mjs`
- `packages/OpenComputerUseKit/Tests/OpenComputerUseKitTests/BuiltinDisplayPlacementTests.swift`
- `scripts/tests/macos-builtin-display-smoke.py`
- `docs/builtin-display.md`
