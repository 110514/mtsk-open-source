# 仓库维护

## AI 助手协作

遵守[仓库协作规则](../AGENTS.md)。只有用户明确要求本次构建时才能构建。开始工作前先告知计划，过程中主动同步进展。

## 本机官方模型配置

官方构建的维护者可在 `Config/OfficialSpeech.local.xcconfig` 设置 `MTSK_OFFICIAL_SPEECH_CONFIG_URL`。使用 Xcode 的可选 include，文件已加入 Git 忽略规则。XCConfig 会把连续的两个斜杠解析为注释，配置示例如下。

```xcconfig
MTSK_URL_SLASH = /
MTSK_OFFICIAL_SPEECH_CONFIG_URL = https:$(MTSK_URL_SLASH)$(MTSK_URL_SLASH)speech.example/config
```

请将真实配置保存在本机并限制文件访问。公开源码构建可以省略这个文件。构建会将配置值写入应用包的 Info.plist，需要公开分发的构建应按要公开的服务地址配置。

## main 合并

所有改动都须通过 Pull Request 合并到 `main`。`cloudmantou` 和 `entyr233` 都可以合并。合并前须解决所有 PR 讨论。合并无需本地审计或 `local-audit/owner` 通过状态。代码审查和测试可按改动范围安排。

两位维护者的合并权限仅适用于 PR。`main` 继续禁止强制推送和删除。

GitHub 上的[合并权限规则](https://github.com/cloudmantou/mtsk-open-source/rules/29342151)和[分支保护规则](https://github.com/cloudmantou/mtsk-open-source/rules/29342146)共同生效。仓库中保留[合并权限配置](../.github/rulesets/main-owner.json)和[分支保护配置](../.github/rulesets/main-audit.json)供查阅。

## 关于我们与贡献数据

[贡献快照工作流](../.github/workflows/contributors.yml)在主仓库合入 `main` 后和每天定时运行，也可在 Actions 中从 `main` 手动执行。它需要读取 PR 和写入仓库内容，仅向独立的 `contributor-data` 分支推送 `Contributors.json`。该分支只保存数据，不参与功能分支清理或合并。快照相同就不提交。发布失败时先检查工作流日志、分支写入权限与 GitHub API 状态，修复后重跑，无需修改 `main` 保护规则。

- 统计按 GitHub 用户 ID 归并。提交限主分支可达的非合并提交，排除机器人和未关联账号。PR 按已合入主分支的发起人计数，分页按编号去重，按实际合并时间倒序展示。Swift 增删包括应用、小组件、共享模块及测试，排除初次整库导入和第三方目录。参与方向按改动文件推算。14 天图按北京时间和代码快照日期计算。
- 快照包括公开账号、头像、记录标题、日期和 GitHub 标识，不读取作者邮箱或个人简介。每人每类最多保留 300 条近期记录，超出 4 MiB 时缩减明细，累计值保留。完整历史链接指向 GitHub。
- 两处入口共用 `ContributorStore`。打开关于页先读取内置数据与磁盘缓存，再按 6 小时间隔检查远端。网络或解析失败时保留旧数据，5 分钟后再次进入可重试。客户端不需要 GitHub 令牌。
- 刷新随包首屏数据时，在完整检出的、已推送的主分支版本运行 `python3 -B tools/generate_contributors.py mtsk/Resources/Contributors.json`，需已登录 GitHub CLI。通过普通 PR 提交更新。不要从尚未推送的开发提交生成。
