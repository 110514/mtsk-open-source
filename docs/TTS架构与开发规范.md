# TTS 架构与开发规范

> 状态基线：2026-12-31 23:24 北京时间 / 15:24 UTC。`main` 现为 `f1d97a4`（Merge PR #270）：已合入 PR-01~PR-30（含 #264 `d83b4c8`、#265 `902caca`、#266 `cd58246`、#267 `95c89f1`、#268 `07469ad`、#269 `055e996`、#270 `f1d97a4`，均由 `entyr233` 依序合入）。仅剩文档 PR-31（#271）开放待合入；其前置候选已全部进入 main，最新 head 的 `PR quality` 与 `iOS unit tests` 已原生 CI 绿（见 §5.1）且无未处理评审。

## 1. 分层与单向依赖

```
界面入口（设置页 / 阅读页 / 本地朗读 / 控制条 / CarPlay）
        │  只发意图、收集草稿、展示状态
        ▼
配置层 TTSProfileStore（配置列表/活动配置/迁移/凭据写入）
        │  bindSessionSync 回调（一次完整提交的最终快照）
        ▼
会话层 ReadAloudSessionStore（唯一播放/预取/进度/恢复状态机）
        │  注入 providerFactory / playbackController / profilesProvider
        ▼
协调与合成 ReadAloudCoordinator / TTSProviderFactory / 各 Provider / TTSHTTPTransport
        ▼
播放器 AudioPlaybackController（系统语音 / 单段文件 / 连续队列）
        └─ 媒体竞争与锁屏 PlaybackOwnership + NowPlayingRatePolicy
```

规则：

- 配置层不持有会话，也不回退 `.shared`；应用装配在 `DependencyContainer.configureReadAloudSession` 调用 `TTSProfileStore.shared.bindSessionSync { [weak session] ... }` 绑定一次并立即应用当前完整快照。
- 会话中的播放/配置状态机保持单一事实来源；配置变更只经 `ReadAloudSessionStore.applyProfileSnapshot` / `applySettingsCommit` 进入 `switchProfile` 唯一出口。
- `HTTPTTSProvider.swift` 中大声朗读源 `java.webSocket` / `loginCheckJs` 出声链路不可改动；改动该文件必须真机验证“大声朗读”。
- 语音服务 Pro 权益判定（`SpeechAccessPolicy` / `PremiumGate`）不得在重构中放宽或删除。

## 2. 已落地与叠放候选组件及职责

状态口径：

- **已合入 `main`（截至 `f1d97a4` / #270）**：配置存储基础（凭据先写失败不切换、未知条目/损坏原文保留、旧键迁移）、会话单一状态机与私有协作者（`OfficialQuotaBilling` / `SleepTimerPolicy` / `BackgroundGapSustainPolicy` / 恢复写入链 / 单一预取判断函数）、Provider 环境显式注入与 HTTP 传输统一、`ListeningSpeed` 7 档、预取/恢复/生命周期/配置观测基线测试；以及本次依序合入的 PR-24 倍速唯一设置入口 `setPlaybackRate`（#264）、PR-25 设置提交边界 `SessionSyncSnapshot`/`applySettingsCommit`（#265）、PR-26 `selectProfile(publishSessionSync:)` 静默写回与目标会话单次强制切换（#266）、PR-27 配置层去会话持有改 `bindSessionSync` 与可选迁移倍速交付（#267）、PR-28 真实播放器命令序列基线测试（#268，纯测试）、PR-29 队列速率/起播辅助去重（#269）、PR-30 旧持有者退出按所有权校验音频会话与接管/锁屏命令回归（#270）。
- **仅剩文档 PR-31（#271，本 PR）开放待合入**：前置 PR-24~PR-30 已全部合入 main；本 PR 只归档文档，合入后本表状态即完整。各 PR 最新 head/run/结果与 merge commit 见 §5.1。

| 组件 | 位置 | 已落地职责与约束 |
| --- | --- | --- |
| 配置存储 | [TTSProfileStore](../mtsk/Core/Speech/TTSProfileStore.swift) | 持久化配置/活动配置/未知条目与损坏备份；凭据先写成功再发布。已合入（#265）：`SettingsDraft` 提交返回 `SessionSyncSnapshot`（最终有效配置 + 可用配置列表 + 强制刷新标记），`applySessionSyncSnapshot` 为发布出口；已合入（#267）：`bindSessionSync` 装配绑定、不持有会话、无 `(session ?? .shared)` 回退、可选迁移倍速随快照交付（merge `95c89f1`） |
| 会话状态机 | [ReadAloudSessionStore](../mtsk/Core/Speech/ReadAloudSessionStore.swift) | 章节/分段/播放/预取/恢复写入/配额/睡眠定时/后台保活；私有协作者 `OfficialQuotaBilling`、`SleepTimerPolicy`、`BackgroundGapSustainPolicy`、`ResumeWriteChain` 等只在同文件收敛。已合入：`setPlaybackRate` 倍速唯一入口（同值短路，#264）、`applyProfileSnapshot`/`applySettingsCommit` 协调倍速与最终快照（#265）、旧持有者退出按所有权校验音频会话（#270，merge `f1d97a4`） |
| 倍速档位 | [ListeningSpeed](../mtsk/Core/Speech/ListeningSpeed.swift) | 7 档统一档位（0.5–2.0）；设置页、阅读页、本地朗读、控制条、CarPlay 共用 |
| 会话协调/合成 | [ReadAloudCoordinator](../mtsk/Core/Speech/ReadAloudCoordinator.swift)、[TTSProviderFactory](../mtsk/Core/Speech/TTSProviderFactory.swift) | 产线构造经工厂显式注入 `AppEnvironment`；HTTP 请求统一走 [TTSHTTPTransport](../mtsk/Core/Speech/Providers/TTSHTTPTransport.swift) 并共用响应校验 |
| 播放器 | [AudioPlaybackController](../mtsk/Core/Speech/AudioPlaybackController.swift) | 系统语音 / 单段文件 / 连续队列；队列恢复确认与意外暂停恢复策略保持独立纯策略类型。已合入（#269）：`configureQueueRate` / `startQueuePlayback` 收敛重复速率/起播片段；真实命令序列基线见已合入测试 #268（merge `07469ad`） |
| 播放所有权 | [PlaybackOwnership](../mtsk/Core/Speech/PlaybackOwnership.swift) | 唯一占用与远程命令裁决点；当前持有者优先，无人占用时保留朗读接收播放命令；旧持有者释放不撤销新持有者。已合入（#270）：朗读停止/结束路径仅在仍为持有者/无人占用时关闭共享音频会话（merge `f1d97a4`） |
| 锁屏展示 | [AudioPlaybackController](../mtsk/Core/Speech/AudioPlaybackController.swift) 的 `updateNowPlaying`、`NowPlayingRatePolicy` | `NowPlayingRatePolicy.rate` 在播放意图或实际出声任一为真时保持当前速率；会话 `updateNowPlaying` / `clearNowPlaying` 均带当前播放方校验，旧回调不覆盖新展示 |
| 预取与队列 | `ReadAloudSessionStore` 内 `readyAudioRejection(...)` 单一判断函数 | 代际 + 段标识 + 预期缓存键三重核对收口；下一章正文/音频预取迟到结果不播出 |
| 恢复与续播 | `ReadAloudSessionStore` 内恢复快照/串行写入链 | 停止不覆盖更新的阅读位置；全量重置不新增保存；debounce 等待保存与同步两段完成 |
| 语音包导入 | [VoicePack](../mtsk/Core/Speech/VoicePack) 与 `VoicePackImportCoordinator` | 保留 Unknown/损坏条目与凭据隔离；导入/替换后只经配置提交发布 |
| 实时活动 | 无（基线 `bd08224` 已删除 `ListeningActivityController` / ActivityKit 路径） | 当前没有实时活动生产组件；不登记、不假设存在。锁屏/控制中心展示由系统 `MPNowPlayingInfoCenter` 与 `PlaybackOwnership` 承担 |

## 3. 公共复用清单

| 需求 | 复用入口 | 使用边界 |
| --- | --- | --- |
| 配置提交与同步边界 | `TTSProfileStore.SessionSyncSnapshot`、`bindSessionSync`、`applyProfileSnapshot`、`applySettingsCommit` | 一次完整提交只发布一次最终快照；凭据写入失败不发布；不要订阅列表/活动标识/中间字段驱动重播 |
| 倍速 | `ReadAloudSessionStore.setPlaybackRate(_:)`、`ListeningSpeed` | 同值短路；文件播放直接 `setRate`，系统语音按当前句与暂停意图重建；视图不直接写 `playbackRate` |
| 播放命令与状态 | `AudioPlaybackControlling`、`RecordingPlaybackController`（测试替身） | 会话只依赖协议；测试用注入控制器，不启动真实系统语音/音频会话时使用替身 |
| 队列策略 | `QueueUnexpectedPauseRecoveryPolicy`、`QueueRecoveryConfirmationPolicy`、`NowPlayingRatePolicy` | 纯策略独立单测覆盖；控制器只负责接线，不在策略外复制判定 |
| 播放所有权 | `PlaybackOwnership.Claim` / `claim` / `release` / `registerRemoteCommands` / `acceptsRemoteCommands` / `releaseAndDeactivateSession` | 各播放方持有自己的 claim；退出/清理必须按当前持有者校验；测试注入独立 `NotificationCenter` |
| 系统语音目录与朗读 | `SystemSpeechVoiceCatalog`、`AVSpeechSynthesizer` 代际门 | 非主线程回调经代际快照过滤；迟到回调不得推进/改动状态 |
| 测试夹具 | `TTSRefactorFixtures`、`ControlledTTSProvider`、`ControlledChapterSource`、`RecordingPlaybackController` | 期望值来自固定虚构样例（`BookA`、静音 WAV），不依赖真实网络/凭据/设备语音目录 |

## 4. 开发与验证规范

- 一个 PR 只做一件事（对应手册一个编号）；测试与生产重构分开；单文件有效改动 < 200 行，测试 PR < 300 行；不夹带无关重构。
- 推送后自主循环检查该 PR 的评审与 CI：读评论原文修正、同类全扫、修复同步到叠放的后继分支；CI 红读 job 日志定位修复；循环到无新评审且 CI 全绿再继续下一批（用户 2026-12-31 20:41 约定）。
- 本地静态检查（Windows）至少执行：`git diff --check`、`tools/check_collaboration.py --base <base>`、`tools/check_module_boundaries.py --base <base>`、`tools/check_merge_regressions.py --base <base>`、`tools/check_theme_boundaries.py --base <base>`、`swiftc -parse` 改动文件、`tools/check_pr_body.py --file <body>`。
- 单测以 GitHub Actions `iOS unit tests` 为准（Windows 不能运行 iOS 模拟器）；PR `PR quality` 为静态门禁。
- 真机要求：改动 `HTTPTTSProvider.swift` / 大声朗读 / 恢复续播 / 睡眠定时等出声链路时，按对应批次约定真机验证并回填证据；只加测试或等价内部整理按约定免真机。
- 实时活动：当前无该组件；若未来重新引入，更新/结束必须经应用装配传入并保留系统版本判断、当前持有者校验与测试实例不发布真实活动。

## 5. 验收记录（M01 / A01 / S01 / E02）

> 口径：只记录截至 2026-12-31 已实际运行或已归档的证据；**单测文件存在不等于测试通过**；候选未合入前保持“候选”标注，但已由原生 CI 执行通过的逐项列明确切 head、run 与结果（§5.1）；未重跑/未覆盖的场景明确标注，不把 CI 单测等同于真机验收或真机复测。

| 验收项 | 已归档证据 | 结论 / 未覆盖说明 |
| --- | --- | --- |
| M01 朗读、听书与视频 | 已合入基线：`ReadAloudPositionChoiceTests`、`OfficialTTSFallbackTests`、`ReadAloudSessionBaselineTests`、`ReadAloudSessionRecoveryTests`、`ReadAloudSessionPrefetchQueueTests`、`ReadAloudSessionLifecycleTests`、`ReadAloudSessionResumeWriteTests`（主干单测）。真机续播证据：[PR #255 comment 8245729321](https://github.com/cloudmantou/mtsk-open-source/pull/255#issuecomment-8245729321)；真机睡眠定时/锁屏证据：[PR #257 comment 8251413082](https://github.com/cloudmantou/mtsk-open-source/pull/257#issuecomment-8251413082)。已合入并原生 CI 验证：PR-28 `AudioPlaybackControllerCommandSequenceTests`（#268，merge `07469ad`）、PR-30 `ReadAloudSessionInjectionTests` 新增接管/锁屏命令用例（#270，merge `f1d97a4`），确切 head/run 见 §5.1 | 真机证据均为 **SelfSigned** 构建范围：#255 未实测删书/全量重置、长时后台杀进程；#257 未实测官方额度、固定 15/30/60 分钟及后台间隙保活；音视频接管真机复测未在本轮重跑。新增测试仅原生 CI 单测验证，不等同真机复测 |
| A01 应用、导航、生命周期 | 既有 `AutoResumeLastReadingPolicyTests`、`AppLaunchDiscoverSmokeTests` 等基线；已合入 #267（merge `95c89f1`）在 `DependencyContainer.configureReadAloudSession` 末尾绑定配置提交回调并立即应用当前快照（head `3db9908` 原生 CI 绿） | 未新增 UI 测试；冷启动/挂起恢复的 TTS 专项端到端仅由既有 CI 单测与历史手工证据支撑，本轮未重跑真机启动场景 |
| S01 设置与备份 | 已合入基线：`LegacySpeechBackupRestoreTests`、`TTSProfileStoreUnknownKindTests`、`TTSConfigCommitObservationTests`（#263 观测基线）、`ReadAloudSessionRecoveryTests`（配置降级写回）；已合入 #264~#266 的倍速/提交边界相关用例（CI 绿，见 §5.1）；已合入 #267（merge `95c89f1`，head `3db9908`）的 `TTSProfileStoreBindingTests`（绑定/迁移/恢复 4 用例，原生 CI 绿） | 缺键/旧键/未知条目/损坏备份/迁移倍速已有基线单测与合并后代码；恢复备份后真机冷启动未在本轮重跑 |
| E02 权益和系统扩展 | 已合入基线：`OfficialTTSFallbackTests`、`PremiumGate` / `SpeechAccessPolicy` 既有测试、`TTSConfigCommitObservationTests` 显式注入 Pro gate 的用例（#263） | 权益判定未被本次重构触碰；StoreKit 未决/允许/拒绝/降级/恢复与小组件扩展内容一致性沿用既有基线，本轮未重跑真机 StoreKit 流程 |

### 5.1 各 PR 最新 head / CI run / 结果（2026-12-31 22:55 北京时间实查）

| PR | 状态 | 最新 head | PR quality run | iOS unit tests run | 结果 |
| --- | --- | --- | --- | --- | --- |
| PR-24 / #264 倍速统一入口 | 已合入 main（merge `d83b4c8`，`entyr233` 14:49:07 UTC） | `48d67cf` | `52964634402` success | `52964634476` success | 无评审/评论；CI 全绿 |
| PR-25 / #265 设置提交边界 | 已合入 main（merge `902caca`，`entyr233` 14:49:28 UTC） | `01fee13` | `52966524851` success | `52966524864` success | P2/P1 已处理并回复；CI 全绿 |
| PR-26 / #266 静默写回与单次切换 | 已合入 main（merge `cd58246`，`entyr233` 14:50:32 UTC，现 main HEAD） | `fe0e8a0` | `52966549371` success | `52966549338` success | P2 已处理并回复；CI 全绿 |
| PR-27 / #267 去配置层会话持有 | 已合入 main（merge `95c89f1`，`entyr233` 约 15:10 UTC） | `3db9908` | `52983515932` success | `52983515935` success | P2 已处理并回复；CI 全绿 |
| PR-28 / #268 播放器命令序列测试 | 已合入 main（merge `07469ad`，`entyr233` 约 15:11 UTC） | `df99f7c` | `52975041651` success | `52975041664` success | P2 已处理并回复；CI 全绿；仅测试、生产 0 改动 |
| PR-29 / #269 队列速率/起播去重 | 已合入 main（merge `055e996`，`entyr233` 约 15:23 UTC） | `000e4f7` | `52975057748` success | `52975057771` success | 无评审；CI 全绿 |
| PR-30 / #270 旧持有者退出校验与接管回归 | 已合入 main（merge `f1d97a4`，`entyr233` 约 15:23 UTC，现 main HEAD） | `da56d05` | `52981087824` success | `52981087677` success | 无评审；CI 全绿（此前一次失败为无关既有 `ComicReaderNavigationTests` 5s 等待超时，重跑通过） |
| PR-31 / #271 文档归档 | 开放待合入（本 PR，唯一剩余） | 见最新 PR head（证据回填提交 `4fb2b94` 及随后状态回填提交） | `52981099736` success（`e56aed1`）；`4fb2b94` 的 PR quality 成功 | `52981099690` success（`e56aed1`）；最终 head 以 PR checks 为准 | P2 已处理并回复；本 PR 仅归档文档 |

> 说明：以上 run 均为对应 head 的原生 GitHub Actions 结果；候选 #267~#271 尚未合入 main，仍按候选记录，合入后由维护者/后续窗口把状态改为已合入并回填 merge commit。

## 6. 遗留项与待决

- 合入状态：#264~#270 已全部合入 main（merge `d83b4c8` / `902caca` / `cd58246` / `95c89f1` / `07469ad` / `055e996` / `f1d97a4`，现 main HEAD `f1d97a4`）；仅剩文档 PR-31（#271）待合入。本 PR 合入后无需再改代码，后续真机回归按 §5 标注的未重跑范围补录即可。
- 播放器仍有 `AudioPlaybackController.handleQueueItemPlaybackStalled` 内联 `playImmediately`（该路径原本不重设 `defaultRate`，PR-29 保守未改），如需统一可在确认行为后单独评估。
- 实时活动组件已被 #249 删除；本文不登记相关组件，若产品恢复该功能需单独立项并重新验收 T10 的实时活动场景。
- M01/A01/S01/E02 中标注“本轮未重跑”的真机场景（音视频接管、冷启动恢复、备份恢复后重启、StoreKit 全流程）应由后续真机回归批次补录证据。
- `ListeningActivityController.swift` 等文档旧链接在本仓库已无对应文件，后续引用以源码实际路径为准。
