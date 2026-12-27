//
//  LanguageMenu.swift
//  zlpRTL
//
//  菜单栏里的"语言"菜单：跟随系统，或者固定用中文、英文、日文。
//
//  做法是改这个 App 自己的 AppleLanguages 设置，系统在下次启动时按它选语言，所以选完要重新打开才生效。
//  这样菜单、对话框等系统自带的文字也会一起换，比在运行中硬换更彻底。
//

import AppKit
import SwiftUI

struct LanguageCommands: Commands {
    var body: some Commands {
        CommandMenu("语言") {
            LanguagePicker()
        }
    }
}

private struct LanguagePicker: View {
    /// 用户选的语言代码；空字符串表示跟随系统
    @AppStorage("appLanguage") private var language = ""

    var body: some View {
        Picker("语言", selection: Binding(
            get: { language },
            set: { choose($0) }
        )) {
            Text("跟随系统").tag("")
            Divider()
            // 语言名用各自的文字写，不翻译，这样看不懂当前界面语言时也能找回来
            Text(verbatim: "简体中文").tag("zh-Hans")
            Text(verbatim: "English").tag("en")
            Text(verbatim: "日本語").tag("ja")
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }

    private func choose(_ code: String) {
        guard code != language else { return }
        language = code
        if code.isEmpty {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.set([code], forKey: "AppleLanguages")
        }

        let alert = NSAlert()
        alert.messageText = localized("语言设置将在重新打开 App 后生效")
        alert.addButton(withTitle: localized("现在退出"))
        alert.addButton(withTitle: localized("稍后"))
        if alert.runModal() == .alertFirstButtonReturn {
            NSApp.terminate(nil)
        }
    }
}
