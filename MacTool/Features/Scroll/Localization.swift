//  Localization.swift
//  MacTool
//  滚动功能的本地化字符串表 (MacToolScroll.xcstrings)。
//  ~100 处调用用 MTLocalized(...) 解析到该表;它不遮蔽 Foundation 的
//  NSLocalizedString,故其它功能的本地化语义不受影响。

import Foundation

func MTLocalized(
    _ key: String,
    tableName: String = "MacToolScroll",
    bundle: Bundle = .main,
    value: String = "",
    comment: String
) -> String {
    Foundation.NSLocalizedString(
        key,
        tableName: tableName,
        bundle: bundle,
        value: value,
        comment: comment
    )
}
