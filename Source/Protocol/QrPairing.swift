//
//  QrPairing.swift
//  QSProbe
//
//  送信側の QR ペアリング。Bada の `core-protocol/.../qr/` の Swift 移植から、
//  **送信に必要な部分だけ**を残したもの。
//
//  ## 役割の向き
//
//  **QR を出すのはファイルを送る側**、読み取るのは受け取る側です。
//
//  ```
//  QSProbe (送信)                        Android (受信)
//  --------------                        --------------
//  P-256 鍵ペアを生成
//  QR を表示 (公開鍵の X 座標 32 バイト)
//                                        カメラで読み取る
//                                        鍵を導出する
//                                        TLV type=1 を載せて mDNS 広告
//  広告を走査して TLV を照合
//  一致した相手に接続
//  qr_code_handshake_data で
//  鍵ペアの所有を証明
//  ```
//
//  BLE を使わないため、mDNS だけでは見つけてもらえない端末にも届きます。
//  実測では QR 経由だと Android 側の確認が出ず、約 90 ミリ秒で受理されます。
//
//  ## 導出
//
//  ```
//  keyData          = [00 00 versionByte] || X座標(32)        … 35 バイト
//  URL              = https://quickshare.google/qrcode#key=<urlsafe-base64(keyData)>
//  advertisingToken = HKDF-SHA256(ikm=keyData, salt="", info="advertisingContext", L=16)
//  nameEncryptionKey= HKDF-SHA256(ikm=keyData, salt="", info="encryptionKey",      L=16)
//  ```
//
//  salt は**常に空**です。RFC 5869 §2.2 で 32 バイトのゼロに置換されます。
//  選択の余地はなく、変えると全ての Quick Share ピアと相互運用できません。
//
//  ## 取り扱い注意
//
//  `QrKeyData` のバイト列と導出鍵は**ログに出さないこと**。nameEncryptionKey が
//  漏れると受動的な盗聴者にデバイス名を復元されます。
//

import Foundation
import CryptoKit

// MARK: - QR ペイロード

/// QR コード URL に埋まる 35 バイト。
///
/// ```
/// +----------------------+--------------------------+
/// |    bytes 0..2        |      bytes 3..34         |
/// | version prefix       | ECDSA P-256 の X 座標    |
/// | 00 00 02 / 00 00 03  |        (32 バイト)       |
/// +----------------------+--------------------------+
/// ```
struct QrKeyData: Equatable {

    static let versionPrefixLength = 3
    static let xCoordinateLength = 32
    static let totalLength = versionPrefixLength + xCoordinateLength
    static let defaultVersionByte: UInt8 = 0x02

    let versionByte: UInt8
    let xCoordinate: Data

    init?(versionByte: UInt8, xCoordinate: Data) {
        guard xCoordinate.count == Self.xCoordinateLength else { return nil }
        self.versionByte = versionByte
        self.xCoordinate = xCoordinate
    }

    func encode() -> Data {
        var out = Data([0x00, 0x00, versionByte])
        out.append(xCoordinate)
        return out
    }

    /// QR から取り出した 35 バイトを解釈する。
    ///
    /// 3 バイト目は「バージョン」ではなく **SEC1 圧縮点の Y パリティ**。
    /// GMS の `efnc.a()` は `ByteBuffer.putShort(0)` に続けて圧縮点 33 バイトを
    /// 書いているだけなので、`00 00` は単なる 2 バイトの 0 でしかない。
    init?(encoded: Data) {
        guard encoded.count == Self.totalLength else { return nil }
        let bytes = [UInt8](encoded)
        guard bytes[0] == 0, bytes[1] == 0 else { return nil }
        guard bytes[2] == 0x02 || bytes[2] == 0x03 else { return nil }
        self.init(
            versionByte: bytes[2],
            xCoordinate: Data(bytes[Self.versionPrefixLength...])
        )
    }

    /// SEC1 の圧縮点 (33 バイト)。CryptoKit へ渡す形。
    var compressedPoint: Data {
        Data([versionByte]) + xCoordinate
    }

    /// 相手 (QR を出した側) の公開鍵。
    var publicKey: P256.Signing.PublicKey? {
        try? P256.Signing.PublicKey(compressedRepresentation: compressedPoint)
    }
}

/// 送信側が生成する鍵ペアと、それに対応する QR ペイロード。
struct QrKeyPair {
    let privateKey: P256.Signing.PrivateKey
    let keyData: QrKeyData

    static func generate(versionByte: UInt8 = QrKeyData.defaultVersionByte) -> QrKeyPair? {
        let privateKey = P256.Signing.PrivateKey()
        // x963 は 0x04 || X(32) || Y(32)
        let x963 = privateKey.publicKey.x963Representation
        guard x963.count == 65 else { return nil }
        let x = Data(x963[1..<33])
        guard let keyData = QrKeyData(versionByte: versionByte, xCoordinate: x) else { return nil }
        return QrKeyPair(privateKey: privateKey, keyData: keyData)
    }
}

// MARK: - URL

enum QrUrl {

    static let urlPrefix = "https://quickshare.google/qrcode"
    static let fragmentPrefix = "#key="

    static func build(_ keyData: QrKeyData) -> String {
        urlPrefix + fragmentPrefix + Base64Url.encode(keyData.encode())
    }

    /// 読み取った文字列から鍵を取り出す。
    ///
    /// ```
    /// https://quickshare.google/qrcode?r=vaza#key=AAAD....
    /// ```
    ///
    /// **鍵はフラグメントに入る。** サーバへは送られないので、Google 側は
    /// 鍵を知らない。`r=` は 3 バイトの乱数を base64url したもので、
    /// キャッシュ避け以上の意味は無い (GMS の `eazl.b()`)。
    /// endpoint_id ではないので、照合に使ってはいけない。
    ///
    /// 古い実装との互換のため、クエリに `key=` があるときも拾う。
    static func parse(_ text: String) -> QrKeyData? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed) else { return nil }
        guard components.path.hasSuffix("/qrcode") else { return nil }

        var encoded: String?
        if let fragment = components.fragment {
            encoded = value(named: "key", in: fragment)
        }
        if encoded == nil, let query = components.query {
            encoded = value(named: "key", in: query)
        }
        guard let encoded, let raw = Base64Url.decode(encoded) else { return nil }
        return QrKeyData(encoded: raw)
    }

    /// `a=1&b=2` 形式から 1 つ取り出す。`URLComponents` はフラグメントを
    /// クエリとして解釈してくれないので、自前で分ける。
    private static func value(named name: String, in source: String) -> String? {
        for pair in source.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0] == name else { continue }
            return String(parts[1]).removingPercentEncoding ?? String(parts[1])
        }
        return nil
    }
}

// MARK: - 鍵導出

struct DerivedQrKeys {
    /// 16 バイト。visible モードの TLV 値であり、hidden モードの AAD。
    let advertisingToken: Data
    /// 16 バイト。hidden モードでデバイス名を AES-128-GCM した鍵。
    let nameEncryptionKey: SymmetricKey
}

enum QrKeyDerivation {

    static let derivedKeyLength = 16

    static func deriveKeys(_ keyData: QrKeyData) -> DerivedQrKeys {
        let ikm = SymmetricKey(data: keyData.encode())
        let token = CryptoKit.HKDF<CryptoKit.SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: Data(),
            info: Data("advertisingContext".utf8),
            outputByteCount: derivedKeyLength
        )
        let nameKey = CryptoKit.HKDF<CryptoKit.SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: Data(),
            info: Data("encryptionKey".utf8),
            outputByteCount: derivedKeyLength
        )
        return DerivedQrKeys(
            advertisingToken: token.withUnsafeBytes { Data($0) },
            nameEncryptionKey: nameKey
        )
    }
}

// MARK: - hidden モードのデバイス名復号

enum QrHiddenNameCipher {

    static let ivLength = 12
    static let tagLength = 16
    /// IV(12) + 空の暗号文 + tag(16)。これ以下なら hidden 名 TLV ではない。
    static let minimumLength = ivLength + tagLength

    /// 復号できたらデバイス名を返す。できなければ nil (= この TLV は自分宛てではない)。
    static func open(_ value: Data, keys: DerivedQrKeys) -> String? {
        guard value.count > minimumLength else { return nil }
        do {
            let box = try AES.GCM.SealedBox(combined: value)
            let plain = try AES.GCM.open(
                box,
                using: keys.nameEncryptionKey,
                authenticating: keys.advertisingToken
            )
            return String(data: plain, encoding: .utf8)
        } catch {
            return nil
        }
    }
}

// MARK: - TLV 照合

enum QrMatchResult: Equatable {
    case noMatch
    /// visible モードで advertisingToken が一致した。名前は EndpointInfo に平文で入っている。
    case visible
    /// hidden モードで復号できた。復号結果のデバイス名つき。
    case hidden(deviceName: String)
}

enum QrTlvMatcher {

    /// EndpointInfo の TLV に載る QR データの型番。
    static let tlvTypeQrCode = 1

    /// 発見した相手の EndpointInfo が、自分が出している QR に対応するものかを判定する。
    static func match(endpointInfo: EndpointInfo, keys: DerivedQrKeys) -> QrMatchResult {
        for record in endpointInfo.tlvRecords where record.type == tlvTypeQrCode {
            if record.value.count == keys.advertisingToken.count,
               constantTimeEquals(record.value, keys.advertisingToken) {
                return .visible
            }
            if let name = QrHiddenNameCipher.open(record.value, keys: keys) {
                return .hidden(deviceName: name)
            }
        }
        return .noMatch
    }

    /// 定数時間比較。`==` は最初に違うバイトで打ち切るため、
    /// advertisingToken の先頭何バイトを当てられたかが漏れる。
    private static func constantTimeEquals(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for index in 0..<lhs.count {
            diff |= lhs[lhs.startIndex + index] ^ rhs[rhs.startIndex + index]
        }
        return diff == 0
    }
}

// MARK: - ハンドシェイク署名

enum QrHandshakeSigner {

    /// `qr_code_handshake_data` に載せる 64 バイトの署名を作る。
    ///
    /// QR に公開鍵を載せた側 (= 送信側) が、その鍵ペアを持っていることを証明する。
    /// 署名対象は **UKEY2 の authString**。PIN の元になっているのと同じ値なので、
    /// セッションごとに変わり、再生攻撃が効かない。
    ///
    /// 形式は **IEEE P1363**、つまり固定長の `R || S` (P-256 なら 64 バイト)。
    /// ASN.1 DER ではない。CryptoKit の `rawRepresentation` がまさに P1363 なので、
    /// Bada が Java でやっている DER → P1363 の変換は不要。
    static func sign(ukey2AuthKey: Data, privateKey: P256.Signing.PrivateKey) -> Data? {
        guard let signature = try? privateKey.signature(for: ukey2AuthKey) else { return nil }
        return signature.rawRepresentation
    }
}

// MARK: - 受信側のハンドシェイク値 (計測)

/// **QR を読み取った側**が `qr_code_handshake_data` に載せる値。
///
/// ## なぜここに要るのか
///
/// QSProbe が QR を出す (= 送信側) とき、相手の Android は受信側に回り、
/// この値を `PAIRED_KEY_ENCRYPTION` に載せて返してきます。役割が同じなので、
/// **その値は、逆向き (Android が QR を出し QSProbe が読む) のときに
/// QSProbe が返さなければいけない値と同じ作り方**になります。
///
/// GMS 26.32.34 の `efnb` (AsymmetricReceiverQrCodeAuthenticator) を読むと、
/// 受信側は秘密鍵に一切触れず、QR に載っている 35 バイトの公開鍵ブロブだけから
/// MAC 鍵を導いています。だからこちらでも計算できます。
///
/// ```
/// K   = HKDF-SHA256(ikm=QR の 35 バイト, salt="", info="authKey", L=16)
/// 値  = HMAC-SHA256(K, rawAuthToken) の先頭 16 バイト
/// ```
///
/// `rawAuthToken` は UKEY2 の authString。署名の対象と同じ値です。
///
/// ## 総当たりではない
///
/// 本命は上の 1 通りです。外れたときのために候補を並べますが、これは
/// **観測値が手元にある状態でのオフライン照合**なので、以前の
/// 「送ってみて切られたら次」とは性質が違います。
enum QrHandshakeVerifier {

    static let macKeyLength = 16
    static let defaultTagLength = 16

    /// Tink の `PrfBasedKeyDerivation` と同じ導出。
    /// PRF への入力文字列がそのまま HKDF の info になります。
    static func macKey(ikm: Data, info: String = "authKey") -> SymmetricKey {
        CryptoKit.HKDF<CryptoKit.SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: Data(),
            info: Data(info.utf8),
            outputByteCount: macKeyLength
        )
    }

    static func mac(ikm: Data, message: Data, tagLength: Int) -> Data {
        let full = CryptoKit.HMAC<CryptoKit.SHA256>.authenticationCode(
            for: message,
            using: macKey(ikm: ikm)
        )
        return Data(full).prefix(tagLength)
    }

    /// 本命の 1 通り。実装に使うのはこれ。
    static func expected(keyData: QrKeyData, authToken: Data) -> Data {
        mac(ikm: keyData.encode(), message: authToken, tagLength: defaultTagLength)
    }

    /// 外れたときに並べる候補。名前は「ikm / メッセージ / タグ長」。
    ///
    /// - ikm: 35 バイト全体 (本命) / 圧縮点 33 バイト / X 座標 32 バイトのみ
    /// - メッセージ: 素の authToken (本命) / `‖ "receiver"` / `‖ "sender"`
    /// - タグ長: 16 (本命) / 32
    static func candidates(keyData: QrKeyData, authToken: Data) -> [(String, Data)] {
        let full = keyData.encode()
        let ikms: [(String, Data)] = [
            ("ikm=35", full),
            ("ikm=33", Data(full.dropFirst(2))),
            ("ikm=32", keyData.xCoordinate),
        ]
        let messages: [(String, Data)] = [
            ("token", authToken),
            ("token+receiver", authToken + Data("receiver".utf8)),
            ("token+sender", authToken + Data("sender".utf8)),
        ]

        var out: [(String, Data)] = []
        for (ikmLabel, ikm) in ikms {
            for (messageLabel, message) in messages {
                for tagLength in [16, 32] {
                    out.append((
                        "\(ikmLabel)/\(messageLabel)/tag\(tagLength)",
                        mac(ikm: ikm, message: message, tagLength: tagLength)
                    ))
                }
            }
        }
        return out
    }

    /// 観測値がどの候補と一致したかを返す。一致しなければ nil。
    static func identify(observed: Data, keyData: QrKeyData, authToken: Data) -> String? {
        candidates(keyData: keyData, authToken: authToken)
            .first { $0.1 == observed }?
            .0
    }
}

// MARK: - 読み取り側が出す広告の TLV

enum QrAdvertisementBuilder {

    /// 広告の TLV type=1 に載せる値を作る。GMS の `ehqr.a()` と同じ。
    ///
    /// ```
    /// 名前を隠さない → 広告トークン 16 バイトをそのまま
    /// 名前を隠す     → AES-GCM(平文=デバイス名, AAD=広告トークン)
    /// ```
    ///
    /// 前者は GMS 側で `deviceName == null` の経路にあたり、相手のログには
    /// `Decoded a matching QR code token without device name` が出る。
    /// 名前は `EndpointInfo` に平文で載るので、隠す必要が無ければこちらでよい。
    static func tlvValue(keys: DerivedQrKeys, encryptedName: String?) -> Data {
        guard let encryptedName else { return keys.advertisingToken }
        do {
            let sealed = try AES.GCM.seal(
                Data(encryptedName.utf8),
                using: keys.nameEncryptionKey,
                authenticating: keys.advertisingToken
            )
            // combined は IV(12) + 暗号文 + tag(16)。読み取り側の
            // `QrHiddenNameCipher.open` がこの形を期待している。
            return sealed.combined ?? keys.advertisingToken
        } catch {
            return keys.advertisingToken
        }
    }
}

// MARK: - 相手 (QR を出した送信側) の署名を検証する

enum QrSenderSignature {

    /// 送信側は **UKEY2 の authString そのもの**に ECDSA-P256 で署名する。
    ///
    /// GMS の `efnb.b()` (受信側の検証) は、QR に載っていた圧縮点から
    /// 公開鍵を復元し、`verify(signature, rawAuthToken)` を呼ぶだけ。
    /// 役割を示す前置きバイトは**付かない** (アカウント連携の
    /// `PAIRED_KEY_ENCRYPTION` とはそこが違う)。
    ///
    /// 署名の形式は、QSProbe が送る側で P1363 (r||s 64 バイト) を使って
    /// 通っているので、そちらが本命。DER で来る可能性も残して両方試す。
    static func verify(signature: Data, keyData: QrKeyData, authToken: Data) -> String? {
        guard !signature.isEmpty, !authToken.isEmpty else { return nil }
        guard let key = keyData.publicKey else { return nil }

        var candidates: [(String, P256.Signing.ECDSASignature)] = []
        if signature.count == 64,
           let raw = try? P256.Signing.ECDSASignature(rawRepresentation: signature) {
            candidates.append(("p1363", raw))
        }
        if let der = try? P256.Signing.ECDSASignature(derRepresentation: signature) {
            candidates.append(("der", der))
        }

        for (label, candidate) in candidates
        where key.isValidSignature(candidate, for: authToken) {
            return label
        }
        return nil
    }
}
