# 书签内容坐标（Bookmark Content Anchor）

书签记录的是「页首字在章节正文里的 UTF-16 偏移」，不是第几页。页码只对当时的排版成立，
字号、行距、边距、横竖屏一变就失效；字符偏移是章节正文的绝对坐标，分页只是对同一份正文
的切分，因此对重新分页免疫。

## 坐标约定

- 正文串：`readerDisplayText`（= `candidate.nativeDisplayText ?? candidate.displayContent`），
  与分页、渲染、`ReaderPageRange` 用同一份字符串。
- 繁简转换（`ChineseConverter`）逐 UTF-16 单元映射，长度不变，所以显示坐标与源坐标是同一个数值，
  锚点不存转换模式，也不需要映射表。
- 偏移一律对齐到字素簇起点（`BookmarkAnchorResolver.graphemeAlignedOffset`），避免落在代理对中间。

## 锚点结构

| 字段 | 含义 |
| --- | --- |
| `utf16Offset` | 页首字偏移；`-1` 表示迁移后的旧书签，尚未锚定 |
| `quote` | 从页首起最多 40 个 UTF-16 单元 |
| `prefix` / `suffix` | 前后各最多 30 个 UTF-16 单元，用于同句重复时消歧 |

## 解析顺序

1. 精确偏移处文本等于 `quote` → 命中（排版变化不影响）；
2. 否则全章查找 `quote`，用 `prefix`/`suffix` 打分（同一套逻辑见 `BookAnnotationAnchorResolver`）；
3. 仍失败 → 退回记录时的 `pageIndex`。

## 唯一性与删除

- `id` = `bookID::章节URL#<utf16Offset>`；未锚定的旧记录仍是 `bookID::章节URL`（每章一条）。
- 取消书签只删「当前页区间内锚点」那一条；同章其他页不受影响。

## 旧书签迁移

数据库迁移 `017_bookmark_content_anchor` 只加列、建索引，旧记录 `utf16_offset` 保持 `-1`。
用户**打开该条书签时**，用目标章当前的分页把 `page_index` 换算成页首偏移并回填
（`ReaderView.materializeBookmarkAnchorIfNeeded`）。回填前按页码跳，行为与升级前一致；
回填后即对排版免疫。

## 测试

`mtskTests/ReaderPageBookmarkTests.swift` 覆盖以下场景

- 首页添加书签后，第二页仍可添加，第三页保持未收藏；

- 同章多页并存、按偏移精确删除；
- 同一锚点在 3 页 / 7 页 / 单页三种分页下都落在内容相同的位置；
- 正文前缀变化后靠引文 + 上下文重定位；
- 字素簇边界对齐（emoji）；
- 未锚定旧记录退回页码判定。
