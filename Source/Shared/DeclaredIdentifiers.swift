//
//  DeclaredIdentifiers.swift
//  QSProbe
//
//  `project.yml` に書いた「書き換え前」の識別子を実行時に読む。
//
//  SideStore / Impactor はインストール時に bundle ID と App Group ID へ
//  チーム ID を足す。
//
//      com.anony.qsprobe        → com.anony.qsprobe.<TeamID>
//      group.com.anony.qsprobe  → group.com.anony.qsprobe.<TeamID>
//
//  書き換え前の値は候補の組み立てや検証モードで必要になるが、コードへ
//  直書きすると `project.yml` と二重管理になる。そこで `project.yml` から
//  Info.plist の独自キーへ埋め込み、ここで読む。独自キーは署名ツールが
//  書き換えない (名指しのキーしか扱わない)。
//
//      QSDeclaredBundleIdentifier  … ホストのみ。$(PRODUCT_BUNDLE_IDENTIFIER) が展開される
//      QSDeclaredAppGroup          … ホストと拡張の両方
//
//  ホストと Share Extension の両方にコンパイルされる (Source/Shared)。
//  拡張には qlog() が無いので、ここではログを出さない。読めなかったときの
//  記録は呼び出し側で行う。
//

import Foundation

enum DeclaredIdentifiers {

    static let bundleIdentifierKey = "QSDeclaredBundleIdentifier"
    static let appGroupKey = "QSDeclaredAppGroup"

    /// `project.yml` の PRODUCT_BUNDLE_IDENTIFIER (ホスト)。読めなければ nil。
    static let bundleIdentifier: String? = read(bundleIdentifierKey)

    /// `project.yml` の appGroupId。読めなければ nil。
    static let appGroup: String? = read(appGroupKey)

    private static func read(_ key: String) -> String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String else {
            return nil
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // 展開されずに残った $(...) は値として扱わない。
        guard !trimmed.isEmpty, !trimmed.hasPrefix("$(") else { return nil }
        return trimmed
    }
}
