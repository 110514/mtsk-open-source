//
//  BookSourceImportComparator.swift
//  mtsk
//
//  书源导入等价判断：Android BookSource.equal() 语义的 iOS 表达。
//  只回答“书源有效配置是否发生变化”，不等同于 Model 全结构相等。
//
//  Android 依据（legad@af80d0e2 BookSource.kt equal()）：比较 25 项
//  bookSourceName / bookSourceUrl / bookSourceGroup / bookSourceType /
//  bookUrlPattern / bookSourceComment / customOrder / enabled /
//  enabledExplore / enabledCookieJar / variableComment / concurrentRate /
//  jsLib / header / loginUrl / loginUi / loginCheckJs / coverDecodeJs /
//  exploreUrl / searchUrl / ruleSearch / ruleExplore / ruleBookInfo /
//  ruleToc / ruleContent；可空字符串按 null ≈ ""；rule 用 getter
//  （null rule ≈ 空 rule）；其余字段（lastUpdateTime / respondTime /
//  weight / exploreScreen / ruleReview）不参与比较。
//
//  注意：Android 批量导入本身是无条件 REPLACE（equal 只用于手动编辑页），
//  这里借用 equal 的字段集合定义“有效配置未变 → 跳过 upsert”，是 iOS 侧
//  降噪优化（避免 updated_at  churn 与无意义重验），不是逐行复刻导入流程。
//  不做 trim、不做连续空格归一化："a  b" 与 "a b" 在 Android 即为不同。
//

enum BookSourceImportComparator {
    /// 两份书源的有效配置是否等价（等价 → 导入时可跳过写库）。
    static func isEquivalent(_ lhs: BookSource, _ rhs: BookSource) -> Bool {
        switch (lhs.legadoSource, rhs.legadoSource) {
        case let (left?, right?):
            return isLegadoEquivalent(left, right)
        case (nil, nil):
            // 非 Legado 原生源没有 Android equal 对应语义，保持全结构比较。
            return lhs == rhs
        default:
            return false
        }
    }

    static func isLegadoEquivalent(_ lhs: LegadoBookSource, _ rhs: LegadoBookSource) -> Bool {
        // E3 Android 实测（oracle/android-output/booksource_import_equality.json）：
        // GSON 缺失字段即得声明默认值，且 missing ≡ 显式默认值。
        // 唯一例外：enabledCookieJar 显式 null 在 Android 为 null（与缺失不等），
        // 但 iOS decode 无法区分 missing/null（均为 nil），46 个真实源中也无
        // 显式 null 记录，故统一按缺失处理，该限制在此注明。
        guard lhs.bookSourceName == rhs.bookSourceName,
              lhs.bookSourceUrl == rhs.bookSourceUrl,
              (lhs.bookSourceGroup ?? "") == (rhs.bookSourceGroup ?? ""),
              (lhs.bookSourceType?.intValue ?? 0) == (rhs.bookSourceType?.intValue ?? 0),
              (lhs.bookUrlPattern ?? "") == (rhs.bookUrlPattern ?? ""),
              (lhs.customOrder?.intValue ?? 0) == (rhs.customOrder?.intValue ?? 0),
              (lhs.enabled?.boolValue ?? true) == (rhs.enabled?.boolValue ?? true),
              (lhs.enabledExplore?.boolValue ?? true) == (rhs.enabledExplore?.boolValue ?? true),
              (lhs.enabledCookieJar?.boolValue ?? true) == (rhs.enabledCookieJar?.boolValue ?? true),
              (lhs.variableComment ?? "") == (rhs.variableComment ?? ""),
              (lhs.concurrentRate ?? "") == (rhs.concurrentRate ?? ""),
              (lhs.jsLib ?? "") == (rhs.jsLib ?? ""),
              // legado@592a0a2d BookSource.equal() 比较 mainJs；不比的话重新导入改过的
              // 脚本会被当成“未变化”而跳过写库。eventListener / customButton 不在 equal()
              // 里，但 JsSourceUpsert.equalIgnoringManagedUpdateTime 把它们算作有效配置。
              (lhs.mainJs ?? "") == (rhs.mainJs ?? ""),
              (lhs.eventListener?.boolValue ?? false) == (rhs.eventListener?.boolValue ?? false),
              (lhs.customButton?.boolValue ?? false) == (rhs.customButton?.boolValue ?? false),
              (lhs.header ?? "") == (rhs.header ?? ""),
              (lhs.loginUrl ?? "") == (rhs.loginUrl ?? ""),
              (lhs.loginUi ?? "") == (rhs.loginUi ?? ""),
              (lhs.loginCheckJs ?? "") == (rhs.loginCheckJs ?? ""),
              (lhs.coverDecodeJs ?? "") == (rhs.coverDecodeJs ?? ""),
              (lhs.bookSourceComment ?? "") == (rhs.bookSourceComment ?? ""),
              (lhs.exploreUrl ?? "") == (rhs.exploreUrl ?? ""),
              (lhs.searchUrl ?? "") == (rhs.searchUrl ?? ""),
              (lhs.discoverData ?? []) == (rhs.discoverData ?? [])
        else {
            return false
        }
        // Android 用 getXxxRule() 比较：null rule ≈ 空 rule。
        guard (lhs.ruleSearch ?? LegadoSearchRule()) == (rhs.ruleSearch ?? LegadoSearchRule()),
              (lhs.ruleExplore ?? LegadoExploreRule()) == (rhs.ruleExplore ?? LegadoExploreRule()),
              (lhs.ruleBookInfo ?? LegadoBookInfoRule()) == (rhs.ruleBookInfo ?? LegadoBookInfoRule()),
              (lhs.ruleToc ?? LegadoTocRule()) == (rhs.ruleToc ?? LegadoTocRule()),
              (lhs.ruleContent ?? LegadoContentRule()) == (rhs.ruleContent ?? LegadoContentRule())
        else {
            return false
        }
        // lastUpdateTime / respondTime / weight / exploreScreen / ruleReview
        // 不在 Android equal() 内：故意忽略。
        return true
    }
}
