//
//  Localization.swift
//  zlpRTL
//
//  界面支持中文、英文、日文。源码里写的是中文，英文和日文的译文在 Localizable.xcstrings 里，键就是中文原文。
//
//  SwiftUI 里直接写字面量的地方（Text("连接")、Button("断开") 等）会自动按键去查，不用特别处理。
//  先拼成 String 再显示的地方（带格式符的、枚举返回的名字、错误信息等）要用下面的 localized() 包一下。
//  新加界面文字时，记得在 Localizable.xcstrings 里补上英文和日文，否则另外两种语言下会显示中文。
//

import Foundation

/// 取当前语言下的文字。键就是中文原文；查不到时原样返回中文。
/// 带格式符（%@、%ld 等）的键查出来仍然是格式串，要再交给 String(format:)。
nonisolated func localized(_ key: String) -> String {
    Bundle.main.localizedString(forKey: key, value: nil, table: nil)
}
