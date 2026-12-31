# TTS 架构与开发规范

> 状态基线：2026-12-31（M4 配置与倍速、M5 播放器、M6 交接收尾批次完成后归档）。本文只登记**已落地**的组件与测试，不把计划项或未验证场景写成已实现。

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

## 2. 已落地组件与职责

| 组件 | 位置 | 已落地职责与约束 |
| --- | --- | --- |
| 配置存储 | [TTSProfileStore](../mtsk/Core/Speech/TTSProfileStore.swift) | 持久化配置/活动配置/未知条目与损坏备份；凭据先写成功再发布；`SettingsDraft` 提交返回 `SessionSyncSnapshot`（最终有效配置 + 可用配置列表 + 强制刷新标记 + 可选迁移倍速）；`bindSessionSync` 为唯一提交发布出口，不持有会话、无 `(session ?? .shared)` 回退 |
| 会话状态机 | [ReadAloudSessionStore](../mtsk/Core/Speech/ReadAloudSessionStore.swift) | 章节/分段/播放/预取/恢复写入/配额/睡眠定时/后台保活；私有协作者 `OfficialQuotaBilling`、`SleepTimerPolicy`、`BackgroundGapSustainPolicy`、`ResumeWriteChain` 等只在同文件收敛；`setPlaybackRate` 为倍速唯一入口（同值短路），`applySettingsCommit` 协调倍速与最终快照避免中间重建 |
| 倍速档位 | [ListeningSpeed](../mtsk/Core/Speech/ListeningSpeed.swift) | 7 档统一档位（0.5–2.0）；设置页、阅读页、本地朗读、控制条、CarPlay 共用 |
| 会话协调/合成 | [ReadAloudCoordinator](../mtsk/Core/Speech/ReadAloudCoordinator.swift)、[TTSProviderFactory](../mtsk/Core/Speech/TTSProviderFactory.swift) | 产线构造经工厂显式注入 `AppEnvironment`；HTTP 请求统一走 [TTSHTTPTransport](../mtsk/Core/Speech/Providers/TTSHTTPTransport.swift) 并共用响应校验 |
| 播放器 | [AudioPlaybackController](../mtsk/Core/Speech/AudioPlaybackController.swift) | 系统语音 / 单段文件 / 连续队列；`configureQueueRate` 统一 iOS 16+ `defaultRate`，`startQueuePlayback` 统一配置速率后立即起播；队列恢复确认与意外暂停恢复策略保持独立纯策略类型 |
| 播放所有权 | [PlaybackOwnership](../mtsk/Core/Speech/PlaybackOwnership.swift) | 唯一占用与远程命令裁决点；当前持有者优先，无人占用时保留朗读接收播放命令；旧持有者释放不撤销新持有者；朗读退出仅在仍为持有者/无人占用时关闭共享音频会话 |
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

> 口径：只记录截至 2026-12-31 已实际运行或已归档的证据；未重跑/未覆盖的场景明确标注，不把 CI 单测等同于真机验收。

| 验收项 | 已归档证据 | 结论 / 未覆盖说明 |
| --- | --- | --- |
| M01 朗读、听书与视频 | `ReadAloudPositionChoiceTests`、`OfficialTTSFallbackTests`、`ReadAloudSessionBaselineTests`、`ReadAloudSessionRecoveryTests`、`ReadAloudSessionPrefetchQueueTests`、`ReadAloudSessionLifecycleTests`、`ReadAloudSessionResumeWriteTests`、PR-28 `AudioPlaybackControllerCommandSequenceTests`、PR-30 `ReadAloudSessionInjectionTests` 新增接管/锁屏命令用例；PR-19 真机续播证据（#255）、PR-21 真机睡眠定时/锁屏证据（#257） | 会话单测与本地/在线读听选择、后台跨章、中断恢复、所有权接管/释放基线已有覆盖；真机证据仅覆盖续播与睡眠定时批次，音视频接管真机复测未在本轮重跑 |
| A01 应用、导航、生命周期 | 既有 `AutoResumeLastReadingPolicyTests`、`AppLaunchDiscoverSmokeTests` 等基线；本次 TTS 重构保持 `mtskApp` 启动装配顺序（`configureReadAloudSession` 末尾绑定配置回调） | 未新增 UI 测试；冷启动/挂起恢复的 TTS 专项端到端仅由既有 CI 单测与手工历史证据支撑，本轮未重跑真机启动场景 |
| S01 设置与备份 | `LegacySpeechBackupRestoreTests`、`TTSProfileStoreUnknownKindTests`、`TTSProfileStoreBindingTests`、`TTSConfigCommitObservationTests`、`ReadAloudSessionBaselineTests`（倍速同值/改值）、`ReadAloudSessionRecoveryTests`（配置降级写回） | 缺键/旧键/未知条目/损坏备份/迁移倍速/凭据失败不发布/提交一次发布均已有单测或静态检查；恢复备份后真机冷启动未在本轮重跑 |
| E02 权益和系统扩展 | `OfficialTTSFallbackTests`、`PremiumGate` / `SpeechAccessPolicy` 既有测试与 `TTSConfigCommitObservationTests` 显式注入 Pro gate 的用例 | 权益判定未被本次重构触碰；StoreKit 未决/允许/拒绝/降级/恢复与小组件扩展内容一致性沿用既有基线，本轮未重跑真机 StoreKit 流程 |

## 6. 遗留项与待决

- 播放器仍有 `AudioPlaybackController.handleQueueItemPlaybackStalled` 内联 `playImmediately`（该路径原本不重设 `defaultRate`，PR-29 保守未改），如需统一可在确认行为后单独评估。
- 实时活动组件已被 #249 删除；本文不登记相关组件，若产品恢复该功能需单独立项并重新验收 T10 的实时活动场景。
- M01/A01/S01/E02 中标注“本轮未重跑”的真机场景（音视频接管、冷启动恢复、备份恢复后重启、StoreKit 全流程）应由后续真机回归批次补录证据。
- `ListeningActivityController.swift` 等文档旧链接在本仓库已无对应文件，后续引用以源码实际路径为准。
