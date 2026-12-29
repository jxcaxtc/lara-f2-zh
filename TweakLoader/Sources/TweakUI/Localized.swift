//
//  Localized.swift
//  TweakUI
//
//  TweakUI 是独立模块，拿不到主 App 里的 L()。这里直接用 Bundle.main 查主 App 的
//  Localizable.strings（TweakUI 静态链进 App 后，Bundle.main 就是 lara.app）。
//

import Foundation

/// 查主 App 的 Localizable.strings；没有对应词条时原样返回英文。
func TLocalized(_ key: String) -> String {
    guard !key.isEmpty else { return key }
    return NSLocalizedString(key, tableName: nil, bundle: .main, value: key, comment: "")
}

/// 带格式化的版本，例如 TLocalizedFormat("Reading %d icons", 3)。
func TLocalizedFormat(_ key: String, _ args: CVarArg...) -> String {
    String(format: TLocalized(key), arguments: args)
}
