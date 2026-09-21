//
//  QrReceiveStore.swift
//  QSProbe
//
//  **Android が出した QR を読み取って受け取る**ときの状態。
//
//  ## 役割の向き
//
//  ```
//  Android (送信)                          QSProbe (受信)
//  --------------                          --------------
//  P-256 鍵ペアを生成
//  QR を表示 (圧縮点 35 バイト)
//                                          カメラで読み取る          ← ここから
//                                          鍵を導出する
//                                          TLV type=1 を載せて mDNS 広告
//  広告を走査して TLV を照合
//  接続してくる
//  authString に ECDSA 署名
//                                          署名を検証する
//                                          HMAC を返して名乗る
//  ```
//
//  送信側 (`QrKeyPair` を持つ側) と違い、**こちらは秘密鍵を持ちません**。
//  QR に載っているのは公開鍵だけで、受信側に必要な値はすべてそこから
//  導けます (GMS の `efnb` も公開鍵ブロブしか使っていません)。
//
//  ## なぜシングルトンなのか
//
//  この状態を見る必要があるのが `QuickShareAdvertiser` (広告に TLV を載せる)
//  と `InboundSession` (署名の検証と名乗り) の 2 か所に分かれており、
//  どちらも `ContentView` から遠いためです。証明書まわりの
//  `LocalCertificateStore.shared` と同じ扱いにしてあります。
//

import Foundation
import Combine

@MainActor
final class QrReceiveStore: ObservableObject {

    static let shared = QrReceiveStore()

    /// 読み取った QR の鍵。nil なら QR 受信モードではない。
    @Published private(set) var keyData: QrKeyData?

    /// そこから導いた広告トークンと名前の暗号化鍵。
    @Published private(set) var keys: DerivedQrKeys?

    /// 広告でデバイス名を隠すか。
    ///
    /// 隠すと TLV は「AES-GCM で暗号化した名前」になり、鍵を持つ相手
    /// (= QR を出した本人) だけが名前を読めます。既定はオフ。相手は
    /// `EndpointInfo` の平文の名前を読めばよく、隠す実益が薄いためです。
    @Published var hideName = false

    /// 直近の結果 (画面表示用)。
    @Published private(set) var lastStatus: String?

    var isActive: Bool { keyData != nil }

    private init() {}

    /// 読み取った文字列を取り込む。成功したら true。
    @discardableResult
    func begin(scannedText: String) -> Bool {
        guard let parsed = QrUrl.parse(scannedText) else {
            qlog(.error, "QR受信: 読み取った文字列を解釈できません")
            qlog(.info, "QR受信:   \(scannedText.prefix(120))")
            lastStatus = "この QR は Quick Share のものではありません"
            return false
        }

        keyData = parsed
        keys = QrKeyDerivation.deriveKeys(parsed)
        lastStatus = "読み取りました。相手からの接続を待っています"

        qlog(.ok, "QR受信: ★ QR を読み取りました")
        qlog(.info, "QR受信:   鍵 = \(parsed.encode().count) バイト / "
            + InboundSession.hex(parsed.encode()))
        qlog(.info, "QR受信:   広告トークン = "
            + InboundSession.hex(keys?.advertisingToken ?? Data()))
        // 上の 2 つは公開値。鍵は QR に載っている公開鍵そのもので、
        // 広告トークンは mDNS で平文のまま流れている。突き合わせに要るので出す。
        //
        // **nameEncryptionKey は出さない。** 漏れると受動的な盗聴者に
        // デバイス名を復元される。
        return true
    }

    func end() {
        guard keyData != nil else { return }
        keyData = nil
        keys = nil
        lastStatus = nil
        qlog(.info, "QR受信: 待ち受けを終了しました")
    }

    /// 広告に載せる TLV。QR 受信モードでなければ空。
    func advertisementRecords(deviceName: String) -> [TlvRecord] {
        guard let keys else { return [] }
        let value = QrAdvertisementBuilder.tlvValue(
            keys: keys,
            encryptedName: hideName ? deviceName : nil
        )
        return [TlvRecord(type: QrTlvMatcher.tlvTypeQrCode, value: value)]
    }

    /// 相手の `signed_data` を QR の公開鍵で検証する。
    func verifySenderSignature(_ signature: Data, authToken: Data) -> String? {
        guard let keyData else { return nil }
        return QrSenderSignature.verify(
            signature: signature, keyData: keyData, authToken: authToken
        )
    }

    /// こちらが `qr_code_handshake_data` に載せる値。
    ///
    /// v1.17.2 の計測で確定した式。
    /// `HMAC-SHA256(HKDF(鍵35, "authKey", 16), authToken)` の先頭 16 バイト。
    func handshakeData(authToken: Data) -> Data? {
        guard let keyData else { return nil }
        return QrHandshakeVerifier.expected(keyData: keyData, authToken: authToken)
    }
}
