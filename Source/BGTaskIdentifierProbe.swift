//
//  BGTaskIdentifierProbe.swift
//  QSProbe
//
//  v1.16.0 で追加。**検証専用**。転送の動作には既定では一切影響しない。
//
//  ## 何を確かめるためのものか
//
//  「SideStore が bundle ID にチーム ID を足すのに
//  `BGTaskSchedulerPermittedIdentifiers` の中身は書き換えないので、
//  素の識別子では BGTask のハンドラが黙って呼ばれなくなる」
//
//  という主張を、**同じビルド・同じ署名・同じ端末**で A/B して裏を取る。
//
//  BackgroundTransferTask.swift の冒頭に rev1〜rev3 の表があるが、あれは
//  別々のビルドをまたいだ比較なので、報告の根拠としてはやや弱い。ここでは
//  1 つのビルドの中でモードだけを切り替えて、同じ条件下で差が出ることを示す。
//
//  ## v1.17.0 での変更
//
//  SideStore に修正が入った (bdafadbf, issue #1475)。インストール時に
//  旧 bundle ID 配下の識別子が新 bundle ID 配下へ書き換えられるように
//  なったので、project.yml からチーム ID のハードコードを外した。
//
//  これに伴って各モードの意味が変わっている。とくに `plain` は、以前は
//  「バグの再現」だったが、いまは **修正が効いていることの確認**になる。
//  素の識別子は書き換えられて plist から消えるので、register() が false に
//  なるのが正しい。
//
//  ## 4 つのモード
//
//  インストール後の Info.plist は、書き換えが効いていればこうなる。
//
//      ["com.anony.qsprobe.48A5LFNW96.transfer",
//       "com.anony.qsprobe.48A5LFNW96.transfer.*"]
//
//  | モード | register する識別子 | 期待 |
//  |---|---|---|
//  | `auto` | `<実行時bundleId>.transfer` | 起動する (陽性対照) |
//  | `wildcard` | `<実行時bundleId>.transfer.<UUID>` | `.*` が効くなら起動する |
//  | `plain` | `com.anony.qsprobe.transfer` | 書き換え済みなら `register()` が **false** |
//  | `unlisted` | `com.anony.qsprobe-unlisted.transfer` | `register()` が **false** |
//
//  `auto` が陽性対照。`plain` が SideStore の修正の確認。`wildcard` が
//  「ワイルドカードは使えない」という以前の結論の再検証。
//
//  `plain` と `unlisted` はどちらも false が期待値だが、意味が違う。
//  `plain` は「書き換えられて消えたから無い」、`unlisted` は「最初から無い」。
//  `plain` が true を返したら、書き換えが走っていないということになる。
//
//  ## ワイルドカードについて
//
//  以前 `com.anony.qsprobe.*` を試して `register()` が false だったため
//  「ワイルドカードは使えない」と結論していたが、あの接頭辞
//  (`com.anony.qsprobe`) はそもそも実行時 bundle ID
//  (`com.anony.qsprobe.48A5LFNW96`) 配下ではなかった。つまり落ちた理由は
//  ワイルドカードではなく bundle ID の不一致だった可能性が高い。
//
//  Null-698/localsend が `$(PRODUCT_BUNDLE_IDENTIFIER).transfer.*` を書いて
//  動かしているので、`BGContinuedProcessingTask` は末尾 `.*` を受け付けると
//  見ている。`wildcard` モードはそれを自分の手で確かめるためのもの。
//
//  ## 今回は再インストールが要る
//
//  v1.16.0 と違い、`Info.plist` の許可リストそのものを変えている
//  (チーム ID 付きを削除、`.*` を追加)。`installd` はこのキーをキャッシュ
//  するので、**アンインストール → 端末再起動 → 再インストール**が必要。
//
//  入れ直したあとは、4 モードとも再インストール不要で切り替えられる。
//
//  ## モードの反映が「次回起動から」な理由
//
//  `BGTaskScheduler.register()` は起動完了までに呼ぶ必要があり、
//  QSProbe では `QSProbeApp.init()` から 1 度だけ呼んでいる。画面から
//  切り替えても、その場では登録し直せない。UserDefaults に置いて、
//  次の起動で読む。
//

import Foundation

/// 検証で使う識別子の選び方。
enum BGTaskIdentifierMode: String, CaseIterable, Identifiable {

    /// 通常動作。実行時 bundle ID 配下を優先し、駄目なら素の系列に落ちる。
    case auto

    /// 末尾ワイルドカードの枠を使う。`<実行時bundleId>.transfer.<UUID>` を
    /// register するので、plist の `...transfer.*` に前方一致でしか通らない。
    case wildcard

    /// 素の bundle ID 配下だけを使う。SideStore の書き換えが効いていれば
    /// plist から消えているので、register() が false になるのが正しい。
    case plain

    /// Info.plist に載せていない識別子を使う。`register()` が false を
    /// 返すことの確認用。
    case unlisted

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto:     return "通常 (実行時 bundle ID 配下)"
        case .wildcard: return "ワイルドカード枠"
        case .plain:    return "素の識別子に固定"
        case .unlisted: return "許可リスト外の識別子"
        }
    }

    var expectation: String {
        switch self {
        case .auto:
            return "陽性対照。register() が通り、申請後 1 秒未満でタスクが起動するはず。"
        case .wildcard:
            return "plist の ...transfer.* に前方一致で通るはず。"
                + "通れば BGContinuedProcessingTask は末尾ワイルドカードを"
                + "受け付ける、と言える。"
        case .plain:
            return "SideStore の書き換えが効いていれば、素の識別子は plist から"
                + "消えているので register() が false になるはず。"
                + "true になったら書き換えが走っていない。"
        case .unlisted:
            return "register() が false を返すはず。ここで false にならなければ、"
                + "許可リストの照合が効いていないことになる。"
        }
    }
}

/// 検証の状態置き場。
///
/// `ObservableObject` にしていないのは、`DiagnosticsView` が
/// `DiagnosticLog` を監視していて、ここに記録する出来事はすべて同時に
/// `qlog()` へも流れるため。ログが 1 行増えれば画面全体が引き直され、
/// この値も読み直される。Combine を足す必要が無い。
enum BGTaskIdentifierProbe {

    /// UserDefaults のキー。画面が書き、起動時に読む。
    static let defaultsKey = "QSProbeBGTaskIdentifierMode"

    /// Info.plist に**載せていない**識別子。`unlisted` モードで使う。
    ///
    /// `com.anony.qsprobe` の配下にしていないのは、plist のワイルドカード枠
    /// (`...transfer.*`) に巻き込まれて意図せず通ってしまうのを避けるため。
    /// v1.17.0 で実際に `.*` を足したので、この配慮が現実の意味を持つように
    /// なった。
    ///
    /// 宣言した bundle ID (`DeclaredIdentifiers`) の後ろに `-unlisted.transfer`
    /// を付けて作る。`com.anony.qsprobe` なら `com.anony.qsprobe-unlisted.transfer`
    /// になり、直書きしていた頃と同じ値になる。読めなければ nil。
    static var unlistedIdentifier: String? {
        DeclaredIdentifiers.bundleIdentifier.map { $0 + "-unlisted.transfer" }
    }

    /// `wildcard` モードで register する識別子の末尾。
    ///
    /// 起動ごとに 1 つだけ作って使い回す。register() と submit() で同じ
    /// 文字列でなければならないため、都度生成してはいけない。
    /// UUID から `-` を除いた 32 桁で、識別子に使える文字だけになる。
    static let wildcardSuffix: String = UUID().uuidString
        .replacingOccurrences(of: "-", with: "")
        .lowercased()

    // MARK: - 次回起動に適用される設定

    /// 画面で選ばれているモード。次の起動から効く。
    static var pendingMode: BGTaskIdentifierMode {
        get {
            let raw = UserDefaults.standard.string(forKey: defaultsKey) ?? ""
            return BGTaskIdentifierMode(rawValue: raw) ?? .auto
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
        }
    }

    // MARK: - この起動で実際に使われた値 (読み取り専用)

    /// この起動で凍結されたモード。`register()` の先頭で 1 度だけ入る。
    private(set) static var activeMode: BGTaskIdentifierMode = .auto

    /// `register()` を試した識別子と、その戻り値。試した順。
    ///
    /// タプルの配列にしないのは、Swift がタプルの要素への KeyPath を
    /// 作れず `ForEach(_:id:)` に渡せないため。
    struct RegisterOutcome: Identifiable {
        let identifier: String
        let accepted: Bool
        var id: String { identifier }
    }

    private(set) static var registerOutcomes: [RegisterOutcome] = []

    /// 採用された識別子。nil なら 2 段目は使えない。
    private(set) static var adopted: String?

    /// 直近の `submit()` の結果。
    private(set) static var lastSubmit: String?

    /// 直近の申請でハンドラが来たか。nil はまだ申請していない。
    private(set) static var lastLaunchFired: Bool?

    /// 申請からハンドラ到達までの実測 (ミリ秒)。
    private(set) static var lastLaunchLatencyMs: Int?

    /// 申請した時刻。所要時間の計算に使う。
    private static var submittedAt: Date?

    // MARK: - 記録

    static func freeze(mode: BGTaskIdentifierMode) {
        activeMode = mode
        registerOutcomes = []
        adopted = nil
        lastSubmit = nil
        lastLaunchFired = nil
        lastLaunchLatencyMs = nil
        submittedAt = nil
    }

    static func recordRegister(_ identifier: String, accepted: Bool) {
        registerOutcomes.append(RegisterOutcome(identifier: identifier, accepted: accepted))
        if accepted { adopted = identifier }
    }

    static func recordSubmit(_ identifier: String, error: String?) {
        submittedAt = Date()
        lastLaunchFired = nil
        lastLaunchLatencyMs = nil
        lastSubmit = error.map { "失敗 — \($0)" } ?? "成功 — \(identifier)"
    }

    static func recordLaunch() {
        lastLaunchFired = true
        if let submittedAt {
            lastLaunchLatencyMs = Int(Date().timeIntervalSince(submittedAt) * 1000)
        }
    }

    static func recordLaunchTimeout() {
        // 見張りが鳴った時点では「まだ来ていない」。後から来る可能性は
        // 残るが、来たときに recordLaunch() が上書きするので問題ない。
        lastLaunchFired = false
    }

    /// この起動の設定をログへ吐く。`register()` から呼ぶ。
    static func dumpToLog() {
        guard activeMode != .auto else { return }
        qlog(.warn, "BGTask検証: モード = \(activeMode.label) "
            + "(通常動作ではありません。診断画面で戻せます)")
        qlog(.info, "BGTask検証: 期待される結果 — \(activeMode.expectation)")
    }
}
