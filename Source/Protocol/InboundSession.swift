//
//  InboundSession.swift
//  QSProbe (M3)
//
//  受信側の状態機械。M2 で暗号化チャネルまで到達したので、
//  M3 では **ユーザー同意 → 実ファイル受信** までを通す。
//
//  ```
//  initial
//    ← OfflineFrame { CONNECTION_REQUEST }              平文
//  receivedConnectionRequest
//    ← Ukey2Message { CLIENT_INIT }  → SERVER_INIT      平文
//  sentServerInit
//    ← Ukey2Message { CLIENT_FINISH }                   平文  (PIN 確定)
//  receivedClientFinish
//    ← OfflineFrame { CONNECTION_RESPONSE }             平文
//    → OfflineFrame { CONNECTION_RESPONSE (accept) }    平文
//    → Sharing_Nearby_Frame { PAIRED_KEY_ENCRYPTION }   暗号化
//  encrypted
//    ← PAIRED_KEY_ENCRYPTION → 署名を検証できれば success、駄目なら unable
//    ← INTRODUCTION                                     ★ ここでユーザーに同意を求める
//  awaitingConsent
//    → Sharing_Nearby_Frame { response = ACCEPT }       ★ M3 で実装
//  receiving
//    ← PayloadTransferFrame (FILE)                      ★ ディスクへストリーミング書き込み
//  completed
//    → OfflineFrame { DISCONNECTION }
//  ```
//

import Foundation
import Network
import SwiftProtobuf
#if canImport(UIKit)
import UIKit
#endif

/// 受信した 1 フレームの要約。UI に出す用。
struct InboundFrameSummary: Identifiable {
    let id = UUID()
    let index: Int
    let byteCount: Int
    let kind: String
    let detail: String
    let isEncrypted: Bool
}

@MainActor
final class InboundSession: ObservableObject {

    enum Stage: String {
        case idle = "待機中"
        case initial = "接続受理"
        case receivedConnectionRequest = "CONNECTION_REQUEST 受信"
        case sentServerInit = "SERVER_INIT 送信済み"
        case receivedClientFinish = "CLIENT_FINISH 受信 (鍵確定)"
        case encrypted = "暗号化チャネル確立"
        case awaitingConsent = "同意待ち"
        case receiving = "受信中"
        case completed = "受信完了"
        case rejected = "拒否しました"
        case failed = "エラー"
        case closed = "切断"
    }

    @Published private(set) var stage: Stage = .idle
    @Published private(set) var summaries: [InboundFrameSummary] = []
    @Published private(set) var peerDeviceName: String?
    /// 4 桁の確認 PIN。Android 側の表示と一致すべき値。
    @Published private(set) var pinCode: String?
    @Published private(set) var lastError: String?

    /// INTRODUCTION で提示されたファイル群。
    @Published private(set) var files: [ReceivingFile] = []
    /// 受信し終えたテキスト。
    @Published private(set) var texts: [ReceivedText] = []
    /// 進捗表示を更新するためのカウンタ (ReceivingFile はクラスなので通知が飛ばない)。
    @Published private(set) var progressTick: Int = 0

    /// 自動承認。有効にすると INTRODUCTION を受け取った時点で確認なしに受け入れる。
    ///
    /// **既定はオフ。** 現時点では送信元を選別する手段が無いため、有効にすると
    /// 同一 LAN 上の誰からでも無確認で受け取ることになる。
    /// 送信元の照合に使える安定した識別子が無い (デバイス名は詐称可能、
    /// UKEY2 の鍵は接続ごとの使い捨て、EndpointInfo の metadata は毎回ローテーション)
    /// ため、「信頼した相手だけ」を実現できていない点に注意。
    ///
    /// 唯一の実質的な歯止めは、iOS がバックグラウンドで受信できないこと。
    /// アプリを開いて広告を出している間しか発動しない。
    @Published var autoAcceptEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoAcceptEnabled, forKey: Self.autoAcceptDefaultsKey)
            qlog(.warn, "Session: 自動承認を \(autoAcceptEnabled ? "有効" : "無効") にしました")
        }
    }

    /// 直近の転送が自動承認によるものだったか。UI に明示するために持つ。
    @Published private(set) var lastTransferWasAutoAccepted = false

    /// 相手の `PAIRED_KEY_ENCRYPTION` に載っていた `secret_id_hash` (16 進)。
    /// 接続をまたいで安定しているかを目視で比べるために保持する。
    @Published private(set) var peerSecretIdHash: String?




    /// UKEY2 の authString。QR 署名の検証対象。
    private var ukey2AuthKey: Data?

    /// 広告から割り出した相手の証明書。`signed_data` の検証に使う。
    private var identifiedCertificate: NearbyPublicCertificate?

    /// 相手の署名を検証できたか。`PAIRED_KEY_RESULT` の返し方が変わる。
    @Published private(set) var peerVerified = false

    /// QR 受信モードで、相手が「その QR を出した本人」だと検証できたか。
    ///
    /// `peerVerified` と分けてあるのは、根拠が違うため。あちらは
    /// アカウントの証明書、こちらは**いまカメラで読み取った公開鍵**。
    /// QR は利用者が物理的にかざして読み取った以上、確認 PIN より強い
    /// 同意の証拠になるので、これが真なら確認画面を出さない。
    @Published private(set) var qrSenderVerified = false

    /// 受信した写真・動画を「写真」App に入れるか。
    ///
    /// オフのときは `Documents/Received/` に残る。既定はオン。
    @Published var saveMediaToPhotos: Bool {
        didSet {
            UserDefaults.standard.set(saveMediaToPhotos, forKey: Self.saveMediaDefaultsKey)
            qlog(.info, "Session: 写真・動画の保存先を "
                + (saveMediaToPhotos ? "「写真」App" : "ファイル") + " にしました")
        }
    }

    private static let autoAcceptDefaultsKey = "QSProbe.autoAcceptEnabled"
    private static let saveMediaDefaultsKey = "QSProbe.saveMediaToPhotos"

    var hasPendingConsent: Bool { stage == .awaitingConsent }

    private var framed: FramedConnection?
    private var ukey2 = Ukey2Server()
    private var channel: SecureChannel?
    private var frameIndex = 0

    /// BYTES ペイロードの組み立てバッファ (payload_id ごと)。
    private var bytesBuffers: [Int64: Data] = [:]
    /// payload_id → 受信中ファイル。
    private var filesByPayloadId: [Int64: ReceivingFile] = [:]
    /// payload_id → テキストのタイトル。
    private var expectedTexts: [Int64: (title: String, kind: ReceivedTextKind)] = [:]

    /// 進捗通知の間引き用。大きなファイルではチャンクが毎秒数百回来るため、
    /// 毎回 @Published を更新するとメインスレッドが描画で詰まる。
    private var lastProgressPublish = Date.distantPast
    private let progressPublishInterval: TimeInterval = 0.1

    /// 定期的に keepAlive を送るタイマー。応答するだけでなく、
    /// ユーザーが同意ボタンを押すまでの沈黙を埋めるために能動的にも送る。
    private var keepAliveTimer: Timer?
    private static let keepAliveInterval: TimeInterval = 5

    init() {
        // 既定はオフ。キーが無ければ false になる。
        autoAcceptEnabled = UserDefaults.standard.bool(forKey: Self.autoAcceptDefaultsKey)

        // こちらは既定オン。未設定と「明示的にオフ」を区別する必要がある。
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.saveMediaDefaultsKey) == nil {
            saveMediaToPhotos = true
        } else {
            saveMediaToPhotos = defaults.bool(forKey: Self.saveMediaDefaultsKey)
        }
    }

    // MARK: - 開始 / 終了

    func handle(connection: NWConnection) {
        framed?.cancel()
        resetState()

        stage = .initial
        let framed = FramedConnection(connection: connection)
        self.framed = framed

        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                self?.handleConnectionState(state)
            }
        }
        connection.start(queue: .main)
        readNext()
    }

    func cancel() {
        stopKeepAlive()
        TransferNotification.clearConsentRequired()
        for file in files where !file.isComplete {
            file.abort()
        }
        framed?.cancel()
        framed = nil
        setIdleTimer(disabled: false)
        stage = .closed
    }

    func reset() {
        cancel()
        resetState()
        summaries.removeAll()
        stage = .idle
    }

    private func resetState() {
        lastProgressPublish = .distantPast
        ukey2 = Ukey2Server()
        channel = nil
        frameIndex = 0
        bytesBuffers.removeAll()
        filesByPayloadId.removeAll()
        expectedTexts.removeAll()
        files = []
        texts = []
        peerDeviceName = nil
        peerVerified = false
        qrSenderVerified = false
        identifiedCertificate = nil
        pinCode = nil
        lastError = nil
        progressTick = 0
        lastTransferWasAutoAccepted = false
        peerSecretIdHash = nil
        ukey2AuthKey = nil
    }

    /// もう転送を抱えていない状態か。
    /// ここに入ったあとに届く接続エラーは、後始末の副産物でしかない。
    private var isTerminal: Bool {
        switch stage {
        case .completed, .rejected, .failed, .closed, .idle:
            return true
        default:
            return false
        }
    }

    private func handleConnectionState(_ state: NWConnection.State) {
        switch state {
        case .ready:
            qlog(.ok, "Session: 接続が ready になりました")
        case .waiting(let error):
            qlog(.warn, "Session: waiting — \(error)")
        case .failed(let error):
            // 受信が終わったあとに届く failed は後始末の副産物。障害ではない。
            if isTerminal {
                qlog(.info, "Session: 後始末中に接続が切れました — \(error)")
                return
            }
            qlog(.error, "Session: failed — \(error)")
            setIdleTimer(disabled: false)
            stage = .failed
        case .cancelled:
            qlog(.info, "Session: 接続を閉じました")
        default:
            break
        }
    }

    /// 転送中は画面を消さない。iOS はサスペンドされるとソケットが止まるため。
    ///
    /// 併せてバックグラウンド継続タスクの開始 / 終了もここで行う。
    /// このメソッドが呼ばれる箇所は「転送を抱えている区間」とちょうど
    /// 一致しているので、別に呼び出し点を作らず相乗りさせている。
    private func setIdleTimer(disabled: Bool) {
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = disabled
        #endif

        if disabled {
            BackgroundTransferTask.shared.begin(
                role: .receiving,
                detail: peerDeviceName ?? "受信を開始しています"
            ) { [weak self] in
                self?.cancel()
            }
            publishBackgroundProgress()
        } else {
            BackgroundTransferTask.shared.end(role: .receiving)
        }
    }

    /// システムの進捗 UI (ロック画面のバナー) に今の状態を渡す。
    ///
    /// 表示は転送全体の合計で出す。ファイルごとに出し分けると、
    /// 複数件のときにバナーの数字が行ったり来たりして読めない。
    private func publishBackgroundProgress() {
        let total = files.reduce(Int64(0)) { $0 + max($1.totalSize, 0) }
        let done = files.reduce(Int64(0)) { $0 + $1.receivedBytes }

        guard total > 0 else {
            BackgroundTransferTask.shared.update(
                role: .receiving,
                detail: peerDeviceName ?? "受信を開始しています",
                percent: -1
            )
            return
        }

        let percent = Int((Double(done) / Double(total) * 100).rounded())
        BackgroundTransferTask.shared.update(
            role: .receiving,
            detail: "\(percent)% · \(ByteFormat.short(done)) / \(ByteFormat.short(total))",
            percent: percent
        )
    }

    // MARK: - ユーザー同意

    /// 背面で同意待ちに入ったことを知らせる。
    ///
    /// 通知にはボタンを付けない。承諾/拒否は前面の同意シートで、PIN を
    /// 見ながら判断する。通知の役目は気付かせて前面へ戻すことだけ。
    ///
    /// なお、この通知が意味を持つのは無音再生の常駐がオンのときだけ。
    /// 常駐オフなら iOS がプロセスを眠らせるので、そもそも背面で
    /// INTRODUCTION を受け取れない。
    private func requestConsentNotification() {
        let itemCount = files.count + expectedTexts.count
        TransferNotification.notifyConsentRequired(
            peerName: peerDeviceName,
            itemCount: itemCount
        )
    }

    func accept() {
        guard stage == .awaitingConsent else { return }
        TransferNotification.clearConsentRequired()
        do {
            for file in files {
                try file.open()
            }
            var response = Sharing_Nearby_Frame()
            response.version = .v1
            response.v1 = Sharing_Nearby_V1Frame()
            response.v1.type = .response
            response.v1.connectionResponse = Sharing_Nearby_ConnectionResponseFrame()
            response.v1.connectionResponse.status = .accept
            try sendTransferSetupFrame(response, label: "RESPONSE (accept)")

            stage = .receiving
            setIdleTimer(disabled: true)
            let how = lastTransferWasAutoAccepted ? "自動承認" : "手動承認"
            qlog(.ok, "Session: ★ \(how)。ファイル \(files.count) 件の受信を開始します")
        } catch {
            fail(describe(error))
        }
    }

    func reject() {
        guard stage == .awaitingConsent else { return }
        TransferNotification.clearConsentRequired()
        var response = Sharing_Nearby_Frame()
        response.version = .v1
        response.v1 = Sharing_Nearby_V1Frame()
        response.v1.type = .response
        response.v1.connectionResponse = Sharing_Nearby_ConnectionResponseFrame()
        response.v1.connectionResponse.status = .reject
        try? sendTransferSetupFrame(response, label: "RESPONSE (reject)")
        stage = .rejected
        qlog(.info, "Session: 拒否しました")
        sendDisconnection()
    }

    // MARK: - 受信ループ

    private func readNext() {
        guard let framed else { return }
        framed.receiveFrame { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success(let payload):
                    self.frameIndex += 1
                    self.process(payload, index: self.frameIndex)
                    self.readNext()
                case .failure(let error):
                    if case .closedByPeer = error {
                        qlog(.info, "Session: 相手が接続を閉じました (受信 \(self.frameIndex) フレーム)")
                    } else {
                        qlog(.warn, "Session: 受信終了 — \(error.description)")
                    }
                    self.setIdleTimer(disabled: false)
                    self.stopKeepAlive()
                    if self.stage != .failed, self.stage != .completed, self.stage != .rejected {
                        self.stage = .closed
                    }
                    self.framed = nil
                }
            }
        }
    }

    private func fail(_ message: String) {
        stopKeepAlive()
        TransferNotification.clearConsentRequired()
        qlog(.error, "Session: ✗ \(message)")
        lastError = message
        stage = .failed
        setIdleTimer(disabled: false)
        for file in files where !file.isComplete {
            file.abort()
        }
        framed?.cancel()
        framed = nil
    }

    private func describe(_ error: Error) -> String {
        // `as? CustomStringConvertible` は常に成功してしまうため、
        // 自前のエラー型を個別に見る。
        switch error {
        case let e as Ukey2Error: return e.description
        case let e as SecureChannelError: return e.description
        case let e as ReceiveError: return e.description
        case let e as FramedConnectionError: return e.description
        default: return "\(error)"
        }
    }

    // MARK: - 状態別の処理

    private func process(_ payload: Data, index: Int) {
        // 受信中はフレーム数が膨大になるのでログを絞る
        if stage != .receiving {
            qlog(.info, "Session: フレーム #\(index) を受信 (\(payload.count) バイト, 状態=\(stage.rawValue))")
        }

        do {
            switch stage {
            case .initial:
                try handleConnectionRequest(payload, index: index)
            case .receivedConnectionRequest:
                try handleClientInit(payload, index: index)
            case .sentServerInit:
                try handleClientFinish(payload, index: index)
            case .receivedClientFinish:
                try handlePlaintextConnectionResponse(payload, index: index)
            case .encrypted, .awaitingConsent, .receiving, .completed:
                try handleEncrypted(payload, index: index)
            default:
                qlog(.warn, "Session: 状態 \(stage.rawValue) では扱えないフレームです")
            }
        } catch {
            fail(describe(error))
        }
    }

    // 1) CONNECTION_REQUEST
    private func handleConnectionRequest(_ payload: Data, index: Int) throws {
        let frame = try Location_Nearby_Connections_OfflineFrame(serializedBytes: payload)
        guard frame.hasV1, frame.v1.hasConnectionRequest else {
            throw Ukey2Error.missingField("OfflineFrame.v1.connection_request")
        }

        let request = frame.v1.connectionRequest
        let endpointId = String(decoding: request.endpointID, as: UTF8.self)
        qlog(.ok, "Session:   ★ CONNECTION_REQUEST endpoint_id=\(endpointId)")

        var detail = "endpoint_id=\(endpointId)"
        if let info = EndpointInfo.parse(request.endpointInfo) {
            let name = info.hidden ? "(hidden)" : (info.deviceName ?? "(名前なし)")
            qlog(.ok, "Session:   ★ 相手のデバイス名 = \(name) [type=\(info.deviceType)]")
            peerDeviceName = info.hidden ? nil : info.deviceName
            detail = "\(name) / \(detail)"
            identifyPeerCertificate(metadata: info.metadata)
        }

        append(index: index, bytes: payload.count, kind: "CONNECTION_REQUEST",
               detail: detail, encrypted: false)
        stage = .receivedConnectionRequest
    }

    // 2) CLIENT_INIT → SERVER_INIT
    private func handleClientInit(_ payload: Data, index: Int) throws {
        let serverInit = try ukey2.handleClientInit(raw: payload)
        qlog(.ok, "Session:   ★ CLIENT_INIT を検証しました (cipher=p256Sha512)")

        append(index: index, bytes: payload.count, kind: "UKEY2 CLIENT_INIT",
               detail: "next_protocol = \(Ukey2Server.expectedNextProtocol)", encrypted: false)

        framed?.sendFrame(serverInit) { error in
            if let error {
                qlog(.error, "Session:   SERVER_INIT の送信に失敗 — \(error)")
            } else {
                qlog(.ok, "Session:   ★ SERVER_INIT を送信しました (\(serverInit.count) バイト)")
            }
        }
        stage = .sentServerInit
    }

    // 3) CLIENT_FINISH → 鍵導出
    private func handleClientFinish(_ payload: Data, index: Int) throws {
        let keys = try ukey2.handleClientFinish(raw: payload)
        channel = SecureChannel(keys: keys)
        ukey2AuthKey = keys.authKey.rawData

        let pin = keys.pinCode
        pinCode = pin
        qlog(.ok, "Session:   ★★ UKEY2 完了。確認 PIN = \(pin)")

        append(index: index, bytes: payload.count, kind: "UKEY2 CLIENT_FINISH",
               detail: "鍵導出完了 / PIN = \(pin)", encrypted: false)
        stage = .receivedClientFinish
    }

    // 4) CONNECTION_RESPONSE (平文) → 応答を返して暗号化チャネルへ
    private func handlePlaintextConnectionResponse(_ payload: Data, index: Int) throws {
        let frame = try Location_Nearby_Connections_OfflineFrame(serializedBytes: payload)
        guard frame.hasV1, frame.v1.type == .connectionResponse else {
            qlog(.warn, "Session:   CONNECTION_RESPONSE を期待しましたが \(frame.v1.type) でした")
            return
        }
        qlog(.ok, "Session:   ★ 相手の CONNECTION_RESPONSE を受信しました")
        append(index: index, bytes: payload.count, kind: "CONNECTION_RESPONSE",
               detail: "相手からの応答", encrypted: false)

        var response = Location_Nearby_Connections_OfflineFrame()
        response.version = .v1
        response.v1 = Location_Nearby_Connections_V1Frame()
        response.v1.type = .connectionResponse
        response.v1.connectionResponse = Location_Nearby_Connections_ConnectionResponseFrame()
        response.v1.connectionResponse.response = .accept
        response.v1.connectionResponse.status = 0
        response.v1.connectionResponse.osInfo = Location_Nearby_Connections_OsInfo()
        response.v1.connectionResponse.osInfo.type = .apple

        framed?.sendFrame(try response.serializedData())
        qlog(.ok, "Session:   ★ CONNECTION_RESPONSE (accept) を送信しました")

        stage = .encrypted
        qlog(.ok, "Session:   ★★ 暗号化チャネルに移行しました")
        startKeepAlive()

        var paired = Sharing_Nearby_Frame()
        paired.version = .v1
        paired.v1 = Sharing_Nearby_V1Frame()
        paired.v1.type = .pairedKeyEncryption
        paired.v1.pairedKeyEncryption = Sharing_Nearby_PairedKeyEncryptionFrame()
        paired.v1.pairedKeyEncryption.secretIDHash = Ukey2Server.randomData(6)
        paired.v1.pairedKeyEncryption.signedData = Ukey2Server.randomData(72)

        // 自分の証明書があれば、乱数ではなく本物を載せる。
        //
        // アカウントに端末を登録すると、相手は**こちらを検証できて当然**と
        // みなす。登録済みなのに乱数を返すと「おかしい」と判断されて
        // 接続を切られる。登録したなら名乗る、が対になっている。
        //
        // 印は役割で変わる (送信側 0x01 / 受信側 0x02)。
        if AccountStore.shared.isEnabled,
           let certificate = LocalCertificateStore.shared.active,
           let token = ukey2AuthKey,
           let signature = certificate.sign(authToken: token, isSender: false) {
            paired.v1.pairedKeyEncryption.signedData = signature
            // `secret_id_hash` は**相手の証明書**の secret_key で作る。
            // 「あなたを認識しています」という意味の値なので、
            // 自分の鍵で作っても相手には無意味。
            // 相手が分からないときは、上流と同じく乱数のままにする。
            if let peer = identifiedCertificate {
                paired.v1.pairedKeyEncryption.secretIDHash =
                    CertificateStore.authenticationTokenHash(
                        token: token, secretKey: peer.secretKey
                    )
            }
            qlog(.ok, "Session:   ★ 自分の証明書で署名しました (受信側の印)")
        }

        // QR 受信モードなら、こちらも `qr_code_handshake_data` で名乗る。
        //
        // 式は v1.17.2 の計測で確定したもの。
        //   K  = HKDF-SHA256(ikm=QR の 35 バイト, salt="", info="authKey", 16)
        //   値 = HMAC-SHA256(K, authToken) の先頭 16 バイト
        //
        // 相手はこれを検証できないと接続を切る。**名乗らないと通らない。**
        if let token = ukey2AuthKey,
           let handshake = QrReceiveStore.shared.handshakeData(authToken: token) {
            paired.v1.pairedKeyEncryption.qrCodeHandshakeData = handshake
            qlog(.ok, "Session:   ★ qr_code_handshake_data \(handshake.count) バイトを載せます")
        }

        try sendTransferSetupFrame(paired, label: "PAIRED_KEY_ENCRYPTION")
    }

    // 5) 暗号化フレーム
    private func handleEncrypted(_ payload: Data, index: Int) throws {
        guard let channel else {
            throw SecureChannelError.missingField("SecureChannel が未初期化です")
        }
        guard let frame = try channel.decrypt(secureMessageData: payload) else { return }

        switch frame.v1.type {
        case .keepAlive:
            // ACK を返さないと相手が数十秒で切断する
            let needsAck = !frame.v1.hasKeepAlive || !frame.v1.keepAlive.ack
            qlog(.info, "Session:   keepAlive を受信\(needsAck ? " (ACK を返します)" : " (ACK)")")
            if needsAck {
                sendKeepAlive(ack: true)
            }
            return

        case .disconnection:
            qlog(.info, "Session:   相手から DISCONNECTION を受信しました")
            append(index: index, bytes: payload.count, kind: "暗号化 DISCONNECTION",
                   detail: "相手が切断を通知", encrypted: true)
            return

        case .bandwidthUpgradeRetry, .bandwidthUpgradeNegotiation:
            // Wi-Fi LAN 経路のみ対応。アップグレード要求は黙って無視する。
            return

        case .payloadTransfer:
            break

        default:
            qlog(.info, "Session:   復号 — V1.type = \(frame.v1.type)")
            append(index: index, bytes: payload.count, kind: "暗号化 \(frame.v1.type)",
                   detail: "未処理", encrypted: true)
            return
        }

        let transfer = frame.v1.payloadTransfer
        let header = transfer.payloadHeader
        let chunk = transfer.payloadChunk

        guard transfer.hasPayloadChunk else {
            // 制御メッセージ (ACK / キャンセル通知など)
            if transfer.hasControlMessage, transfer.controlMessage.event == .payloadCanceled {
                qlog(.warn, "Session:   相手がペイロードをキャンセルしました")
            }
            return
        }

        switch header.type {
        case .file:
            try handleFileChunk(payloadId: header.id, chunk: chunk, index: index, wire: payload.count)
        case .bytes:
            try handleBytesChunk(header: header, chunk: chunk, index: index, wire: payload.count)
        default:
            qlog(.info, "Session:   未対応の payload type=\(header.type)")
        }
    }

    // MARK: - FILE ペイロード

    private func handleFileChunk(
        payloadId: Int64,
        chunk: Location_Nearby_Connections_PayloadTransferFrame.PayloadChunk,
        index: Int,
        wire: Int
    ) throws {
        guard let file = filesByPayloadId[payloadId] else {
            // 同意前に来た、あるいは知らない payload。無視する。
            return
        }

        try file.write(chunk: chunk.body, at: chunk.offset)

        let now = Date()
        if now.timeIntervalSince(lastProgressPublish) >= progressPublishInterval {
            lastProgressPublish = now
            progressTick &+= 1
            publishBackgroundProgress()
        }

        if (chunk.flags & 1) != 0 {
            progressTick &+= 1
            publishBackgroundProgress()
            file.finish()
            qlog(.ok, "Session:   ★★★ 受信完了 — \(file.displayPath) (\(file.receivedBytes) バイト)")
            append(index: index, bytes: wire, kind: "ファイル受信完了",
                   detail: "\(file.displayPath) (\(file.receivedBytes) バイト)", encrypted: true)
            storeReceivedFile(file)
            checkAllComplete()
        }
    }

    /// 受信し終えたファイルの置き場所を決める。
    ///
    /// 写真・動画で、かつトグルがオンなら「写真」App へ移す。
    /// それ以外や失敗時は `Documents/Received/` に残す。
    private func storeReceivedFile(_ file: ReceivingFile) {
        guard saveMediaToPhotos, PhotoLibrarySaver.isMedia(file.destinationURL) else {
            qlog(.info, "Session:     保存先 = Received/\(file.destinationURL.lastPathComponent)")
            return
        }

        PhotoLibrarySaver.save(file.destinationURL) { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .savedToPhotos:
                file.markSavedToPhotos()
                self.progressTick &+= 1
                qlog(.ok, "Session:     保存先 = 「写真」App — \(file.name)")
            case .notMedia:
                qlog(.info, "Session:     保存先 = Received/\(file.destinationURL.lastPathComponent)")
            case .keptInFiles(let reason):
                qlog(.warn, "Session:     「写真」に入れられませんでした — \(reason)")
                qlog(.info, "Session:     保存先 = Received/\(file.destinationURL.lastPathComponent)")
            }
        }
    }

    private func checkAllComplete() {
        guard stage == .receiving else { return }
        let filesDone = files.allSatisfy { $0.isComplete }
        let textsDone = expectedTexts.isEmpty
        guard filesDone, textsDone else { return }

        stage = .completed

        // バックグラウンドで終わったときは画面に何も残らないので通知を出す。
        // 前面にいるあいだは iOS 側が握り潰すため、邪魔にはならない。
        TransferNotification.notifyCompleted(
            title: "受信が完了しました",
            body: TransferNotification.summary(
                names: files.map { $0.displayPath },
                totalBytes: files.reduce(Int64(0)) { $0 + max($1.totalSize, 0) }
            )
        )

        setIdleTimer(disabled: false)
        stopKeepAlive()
        qlog(.ok, "Session: ★★★ すべての受信が完了しました")
        sendDisconnection()
    }

    // MARK: - BYTES ペイロード

    private func handleBytesChunk(
        header: Location_Nearby_Connections_PayloadTransferFrame.PayloadHeader,
        chunk: Location_Nearby_Connections_PayloadTransferFrame.PayloadChunk,
        index: Int,
        wire: Int
    ) throws {
        var buffer = bytesBuffers[header.id] ?? Data()
        guard chunk.offset == Int64(buffer.count) else {
            throw ReceiveError.offsetMismatch(
                expected: Int64(buffer.count), got: chunk.offset, name: "BYTES#\(header.id)"
            )
        }
        buffer.append(chunk.body)
        bytesBuffers[header.id] = buffer

        guard (chunk.flags & 1) != 0 else { return }
        bytesBuffers.removeValue(forKey: header.id)

        // INTRODUCTION で予告されたテキストか、転送セットアップフレームか
        if let expected = expectedTexts.removeValue(forKey: header.id) {
            let body = String(decoding: buffer, as: UTF8.self)
            let received = ReceivedText(
                payloadId: header.id,
                title: expected.title,
                body: body,
                kind: expected.kind
            )
            texts.append(received)
            let title = expected.title
            qlog(.ok, "Session:   ★★★ テキスト受信完了 — \(title) (\(buffer.count) バイト)")
            if received.openableURL != nil {
                qlog(.info, "Session:     URL として開けます")
            }
            append(index: index, bytes: wire, kind: "テキスト受信完了",
                   detail: "\(title) (\(buffer.count) バイト)", encrypted: true)
            checkAllComplete()
            return
        }

        describeTransferSetupFrame(buffer, index: index, byteCount: wire)
    }

    /// BYTES ペイロードの中身は `Sharing_Nearby_Frame`。
    private func describeTransferSetupFrame(_ data: Data, index: Int, byteCount: Int) {
        guard let frame = try? Sharing_Nearby_Frame(serializedBytes: data), frame.hasV1 else {
            qlog(.warn, "Session:   BYTES ペイロードを解釈できません (\(data.count) バイト)")
            return
        }

        let type = "\(frame.v1.type)"
        qlog(.ok, "Session:   ★★ Sharing_Nearby_Frame / V1.type = \(type)")
        var detail = type

        switch frame.v1.type {
        case .pairedKeyEncryption:
            let isLegacy = frame.v1.certificateInfo.publicCertificate.isEmpty
            detail = "PAIRED_KEY_ENCRYPTION (\(isLegacy ? "legacy" : "証明書つき"))"
            logPairedKeyIdentity(frame.v1.pairedKeyEncryption)
            sendPairedKeyResult()

        case .pairedKeyResult:
            let status = frame.v1.pairedKeyResult.status
            detail = "PAIRED_KEY_RESULT / status = \(status)"
            // 相手がこちらをどう判定したか。転送が始まらないときの切り分けに使う。
            switch status {
            case .success:
                qlog(.ok, "Session:   ★ 相手がこちらを検証しました (success)")
            case .fail:
                qlog(.warn, "Session:   ⚠ 相手の検証に失敗しました (fail)")
                qlog(.info, "Session:     こちらの署名か、広告に載せた 16 バイトが"
                    + "噛み合っていません")
            default:
                break
            }

        case .introduction:
            handleIntroduction(frame.v1.introduction)
            let names = files.map { $0.displayPath }
                + texts.map { $0.title }
                + expectedTexts.values.map { $0.title }
            detail = names.isEmpty ? "INTRODUCTION (内容なし)" : "INTRODUCTION: \(names.joined(separator: ", "))"

        case .cancel:
            qlog(.warn, "Session:   相手が転送をキャンセルしました")
            detail = "CANCEL"
            for file in files where !file.isComplete {
                file.abort()
            }
            if stage != .completed {
                stage = .closed
            }
            setIdleTimer(disabled: false)

        default:
            break
        }

        append(index: index, bytes: byteCount, kind: "Sharing_Nearby_Frame",
               detail: detail, encrypted: true)
    }

    private func handleIntroduction(_ introduction: Sharing_Nearby_IntroductionFrame) {
        var newFiles: [ReceivingFile] = []
        for meta in introduction.fileMetadata {
            let parentFolder = meta.hasParentFolder ? meta.parentFolder : ""
            let url = ReceiveDestination.uniqueURL(for: meta.name, parentFolder: parentFolder)
            let file = ReceivingFile(
                payloadId: meta.payloadID,
                name: meta.name,
                parentFolder: parentFolder,
                mimeType: meta.mimeType,
                totalSize: meta.size,
                destinationURL: url
            )
            newFiles.append(file)
            filesByPayloadId[meta.payloadID] = file
            qlog(.ok, "Session:     - \(file.displayPath) (\(meta.size) バイト, \(meta.mimeType))")
        }
        for meta in introduction.textMetadata {
            let kind = ReceivedTextKind(meta.type)
            expectedTexts[meta.payloadID] = (title: meta.textTitle, kind: kind)
            qlog(.ok, "Session:     - テキスト: \(meta.textTitle) "
                + "(\(meta.size) バイト, type=\(meta.type))")
        }
        files = newFiles

        guard !newFiles.isEmpty || !expectedTexts.isEmpty else {
            qlog(.warn, "Session:   INTRODUCTION の中身が空です")
            return
        }

        stage = .awaitingConsent

        // QR を読み取って始めた受信は、確認を出さない。
        //
        // 利用者は相手の画面に出た QR を自分でカメラにかざしており、
        // 相手はその QR の秘密鍵を持っていることを署名で示している。
        // 確認 PIN が示せるのは「番号を読める距離に居る」ことだけなので、
        // ここでさらに確認を求めても意味が増えない。stock も同じ挙動で、
        // QR 経由だと Android 側に確認が出ない。
        if qrSenderVerified {
            lastTransferWasAutoAccepted = true
            qlog(.ok, "Session: ★ QR で本人確認できたので、確認なしで受け入れます")
            qlog(.warn, "Session:   送信元 = \(peerDeviceName ?? "(名前なし)") / PIN = \(pinCode ?? "-")")
            qlog(.warn, "Session:   受け取る項目 = \(newFiles.count + expectedTexts.count) 件")
            accept()
            return
        }

        guard autoAcceptEnabled else {
            qlog(.ok, "Session: ★★★ 同意待ちです。PIN を確認して「受け入れる」を押してください")
            requestConsentNotification()
            return
        }

        // 本人確認できた相手だけに絞る設定。
        //
        // 確認コードは「番号を読める距離に居る」ことを示すだけで、
        // 誰が送ってきたかは示さない。署名の検証は接続ごとに新しい
        // authString を対象にするので、広告を丸ごとコピーして名乗る手
        // (リプレイ) では通らない。**自動承認の相手を絞る根拠として
        // 使えるのは、この検証だけ。**
        let account = AccountStore.shared
        if account.isEnabled, account.autoAcceptVerifiedOnly, !peerVerified {
            qlog(.warn, "Session: 自動承認の対象外です (本人確認できていません)")
            qlog(.ok, "Session: ★★★ 同意待ちです。PIN を確認して「受け入れる」を押してください")
            requestConsentNotification()
            return
        }

        // 無音で受け取らない。何を誰から受け取ったかを必ず残す。
        lastTransferWasAutoAccepted = true
        if peerVerified {
            qlog(.ok, "Session: ★ 本人確認できた相手なので、確認なしで受け入れます")
        } else {
            qlog(.warn, "Session: ⚠ 自動承認が有効なため、確認なしで受け入れます")
        }
        qlog(.warn, "Session:   送信元 = \(peerDeviceName ?? "(名前なし)") / PIN = \(pinCode ?? "-")")
        let itemCount = newFiles.count + expectedTexts.count
        qlog(.warn, "Session:   受け取る項目 = \(itemCount) 件")
        accept()
    }

    // MARK: - 送信ヘルパー

    /// `PAIRED_KEY_ENCRYPTION` に載っている識別子を計測用に出力する。
    ///
    /// 目的は「自動承認を特定の相手だけに限定できるか」の判断材料を集めること。
    /// 現状 QSProbe が持つ照合キーはデバイス名しかなく、それは詐称できる。
    /// UKEY2 の鍵は接続ごとの使い捨て、`EndpointInfo.metadata` は広告ごとに
    /// ローテーションするため使えない。
    ///
    /// `secret_id_hash` は stock 実装が自分の証明書に紐づけて送ってくる値なので、
    /// **証明書の有効期間中は安定している可能性**がある。安定していれば
    /// 名前より遥かに強い照合キーになる。
    ///
    /// ここで確かめたいこと:
    ///   1. 同じ端末から複数回接続したとき同じ値か
    ///   2. 日をまたいでも同じか
    ///   3. 「全ユーザーに表示」と「連絡先のみ」で変わるか
    ///   4. 送信側 (`OutboundSession`) から見た値と一致するか
    ///
    /// なお安定していても**署名を検証できない以上、値を知る第三者は名乗れる**。
    /// 「推測されにくい鍵」止まりであることは変わらない。
    private func logPairedKeyIdentity(_ frame: Sharing_Nearby_PairedKeyEncryptionFrame) {
        qlog(.info, "Session:   --- 識別子の計測 ---")

        if frame.hasSecretIDHash {
            let hash = frame.secretIDHash
            let hex = Self.hex(hash)
            peerSecretIdHash = hex
            qlog(.ok, "Session:   secret_id_hash = \(hex) (\(hash.count) バイト)")
            lookUpCertificate(for: hash)
        } else {
            qlog(.warn, "Session:   secret_id_hash なし")
        }

        if frame.hasSignedData {
            let data = frame.signedData
            qlog(.info, "Session:   signed_data = \(data.count) バイト / 先頭 16 = \(Self.hex(data, limit: 16))")
            verifySignedData(data)
        }
        if frame.hasOptionalSignedData {
            let data = frame.optionalSignedData
            qlog(.info, "Session:   optional_signed_data = \(data.count) バイト / 先頭 16 = \(Self.hex(data, limit: 16))")
        }
        if frame.hasQrCodeHandshakeData {
            let data = frame.qrCodeHandshakeData
            qlog(.info, "Session:   qr_code_handshake_data = \(data.count) バイト / "
                + Self.hex(data, limit: 16))
            verifyQrSenderSignature(data)
        }

        qlog(.info, "Session:   --------------------")
    }

    /// QR 受信モードのとき、相手の `qr_code_handshake_data` を
    /// **QR に載っていた公開鍵**で検証する。
    ///
    /// ## フィールドを間違えないこと
    ///
    /// QR の署名は `signed_data` ではなく `qr_code_handshake_data` に入る。
    /// `signed_data` はアカウント連携の証明書による署名で、別系統。
    /// 実際、Android は同じフレームに両方を載せてくる。
    ///
    /// ```
    /// signed_data             70 バイト / DER    ← 証明書の署名
    /// qr_code_handshake_data  64 バイト / P1363  ← QR の署名 (こちら)
    /// ```
    ///
    /// 同じフィールドを役割で使い分けるのが Quick Share の作法で、
    /// **受信側は 16 バイトの HMAC** を同じフィールドで返す。
    ///
    /// 通れば「この相手は、いま読み取った QR を出した本人」だと確定する。
    /// 証明書と違って事前の登録も Google への問い合わせも要らない。
    private func verifyQrSenderSignature(_ signature: Data) {
        let store = QrReceiveStore.shared
        guard store.isActive else { return }
        guard let token = ukey2AuthKey else {
            qlog(.warn, "Session:   authString が無いので、QR の署名を検証できません")
            return
        }

        if let recipe = store.verifySenderSignature(signature, authToken: token) {
            peerVerified = true
            qrSenderVerified = true
            qlog(.ok, "Session:   ★★★★ QR の公開鍵で署名を検証できました (\(recipe))")
            qlog(.ok, "Session:     相手はこの QR を出した本人です")
        } else {
            qlog(.warn, "Session:   QR の公開鍵では署名を検証できませんでした")
            qlog(.info, "Session:     署名 = \(signature.count) バイト / "
                + "authString = \(token.count) バイト")
            qlog(.info, "Session:     → 別の QR を読み取っている可能性があります")
        }
    }

    /// `signed_data` を、特定した証明書の公開鍵で検証する。
    ///
    /// `secret_id_hash` の一致は「同じ鍵を持っている」ことの弱い証拠でしかない。
    /// **署名が通れば、相手が本人であることが直接証明できる。** 第 4 段の本丸。
    ///
    /// いまは記録するだけで、`PAIRED_KEY_RESULT` の返し方は変えない。
    /// 何に署名しているかが確定してから切り替える。
    private func verifySignedData(_ signature: Data) {
        guard AccountStore.shared.isEnabled else { return }
        guard let certificate = identifiedCertificate else {
            qlog(.info, "Session:   証明書を特定できていないので、署名は検証できません")
            return
        }
        guard let token = ukey2AuthKey else {
            qlog(.warn, "Session:   authString が無いので、署名を検証できません")
            return
        }

        if let recipe = PairedKeyVerifier.verify(
            signature: signature,
            publicKeySPKI: certificate.publicKey,
            authToken: token
        ) {
            peerVerified = true
            qlog(.ok, "Session:   ★★★★ 署名を検証できました (\(recipe))")
            qlog(.ok, "Session:     相手は証明書の持ち主本人です")
        } else {
            qlog(.warn, "Session:   署名を検証できませんでした")
            qlog(.info, "Session:     公開鍵 = \(certificate.publicKey.count) バイト / "
                + "署名 = \(signature.count) バイト / authString = \(token.count) バイト")
            qlog(.info, "Session:     authString 先頭 = \(Self.hex(token, limit: 8))")
            qlog(.info, "Session:     → 署名対象が違います。相手の画面に出る確認番号が "
                + "\(pinCode ?? "-") と一致するかを見てください")
            qlog(.info, "Session:       食い違うなら authString 自体が別物です")
        }
    }

    /// 広告に載っている 16 バイトから、相手の証明書を割り出す。
    ///
    /// `secret_id_hash` の照合と違い、こちらは**正誤がはっきりする**。
    /// 復号した metadata 鍵を `HMAC-SHA256(空, 鍵)` にかけた値が、証明書の
    /// `metadata_encryption_key_tag` と一致するかで判定できるため。
    /// tag の作り方は 34/34 件で確認済み。
    ///
    /// 当たれば「相手の証明書を手元に持っている」ことの証明になる。
    /// 外れれば、持っている証明書が相手のものではないと分かる。
    private func identifyPeerCertificate(metadata: Data) {
        let store = CertificateStore.shared
        guard AccountStore.shared.isEnabled, !store.certificates.isEmpty else { return }
        guard metadata.count >= 16 else {
            qlog(.info, "Session:   広告の metadata が \(metadata.count) バイトで、"
                + "証明書の照合には足りません")
            return
        }

        let pool = store.certificates.map { $0.certificate }
        if let match = AdvertisementIdentity.identify(metadata: metadata, certificates: pool) {
            identifiedCertificate = match.certificate
            qlog(.ok, "Session:   ★★★ 相手の証明書を特定しました")
            if let metadata = CertificateMetadata.decrypt(match.certificate) {
                qlog(.ok, "Session:   持ち主 = \(metadata.summary)")
            }
            qlog(.ok, "Session:     secret_id = "
                + "\(CertificateStore.hex(match.certificate.secretId, limit: 8))")
            qlog(.info, "Session:     metadata 鍵 = "
                + "\(CertificateStore.hex(match.metadataKey))")
            qlog(.info, "Session:     → この鍵で encrypted_metadata を開けば端末名が出ます")
        } else {
            qlog(.warn, "Session:   広告から証明書を特定できませんでした "
                + "(\(store.certificates.count) 件と照合)")
            qlog(.info, "Session:     salt = \(Self.hex(metadata.prefix(2)))"
                + " / 暗号化鍵 = \(Self.hex(metadata.dropFirst(2).prefix(14)))")
        }
    }

    /// アカウント連携で取ってきた証明書と突き合わせる。**記録するだけ。**
    ///
    /// 一致しても `PAIRED_KEY_RESULT` の返し方は変えない。まず
    /// 「`secret_id_hash` がどう作られているか」を確定させるのが先で、
    /// 署名の検証はそのあと。実験機能がオフなら何もしない。
    /// `secret_id_hash` から相手の証明書を割り出す。
    ///
    /// 広告からの特定 (`identifyPeerCertificate`) と役割は同じだが、
    /// **材料が違う**。広告は接続の入口でしか見られず、相手が新しい証明書に
    /// 切り替えた直後などは手元の広告と噛み合わないことがある。
    ///
    /// こちらは接続ごとの認証トークンから計算するので、証明書さえ持っていれば
    /// 必ず当たる。広告で外したときの受け皿になる。
    /// `secret_id_hash` が**こちらの**証明書と合うかを見る。
    ///
    /// ## この値は「相手が誰か」ではない
    ///
    /// 上流の `SendPairedKeyEncryptionFrame` はこう作っている。
    ///
    /// ```
    /// certificate_id_hash = certificate_->HashAuthenticationToken(raw_token_)
    /// ```
    ///
    /// `certificate_` は**相手の証明書**。つまり送り手は、
    /// **受け手の証明書の secret_key** で認証トークンを潰して送ってくる。
    /// 相手の証明書を持っていなければ乱数になる。
    ///
    /// したがって一致は「**相手がこちらを認識している**」ことを示す。
    /// 相手が誰かを知る手掛かりではないので、署名の検証には使えない。
    /// 以前ここで一致した証明書を検証に回していたのは誤りだった。
    private func lookUpCertificate(for hash: Data) {
        let store = CertificateStore.shared
        guard AccountStore.shared.isEnabled, !store.certificates.isEmpty else { return }
        guard let token = ukey2AuthKey else { return }

        if let stored = store.match(secretIdHash: hash, authToken: token) {
            qlog(.ok, "Session:   ★ 相手はこちらを認識しています")
            qlog(.info, "Session:     相手が使ったこちらの証明書 = \(stored.summary)")
        } else {
            qlog(.info, "Session:   相手はこちらを認識していません (乱数を送っています)")
            qlog(.info, "Session:     相手がまだこちらの証明書を取得していない可能性")
        }
    }


    static func hex(_ data: Data, limit: Int? = nil) -> String {
        let slice = limit.map { data.prefix($0) } ?? data.prefix(data.count)
        let body = slice.map { String(format: "%02x", $0) }.joined()
        if let limit, data.count > limit {
            return body + "…"
        }
        return body
    }

    /// `PAIRED_KEY_RESULT` を返す。
    ///
    /// 相手の署名を証明書の公開鍵で検証できていれば `success`、
    /// そうでなければ従来どおり `unable`。
    ///
    /// `success` は「相手が名乗ったとおりの人物だと確認できた」という意味で、
    /// 検証を通していないのに返してはいけない。逆に、検証できたのに
    /// `unable` を返し続けるのは、この段の成果を捨てているのと同じ。
    private func sendPairedKeyResult() {
        var result = Sharing_Nearby_Frame()
        result.version = .v1
        result.v1 = Sharing_Nearby_V1Frame()
        result.v1.type = .pairedKeyResult
        result.v1.pairedKeyResult = Sharing_Nearby_PairedKeyResultFrame()
        result.v1.pairedKeyResult.status = peerVerified ? .success : .unable
        let label = peerVerified ? "PAIRED_KEY_RESULT (success)" : "PAIRED_KEY_RESULT (unable)"
        try? sendTransferSetupFrame(result, label: label)
    }

    /// 5 秒ごとに keepAlive を送り始める。
    private func startKeepAlive() {
        stopKeepAlive()
        let timer = Timer.scheduledTimer(
            withTimeInterval: Self.keepAliveInterval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.channel != nil, self.framed != nil else { return }
                self.sendKeepAlive(ack: false)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        keepAliveTimer = timer
        qlog(.info, "Session: keepAlive を \(Int(Self.keepAliveInterval)) 秒間隔で送ります")
    }

    private func stopKeepAlive() {
        keepAliveTimer?.invalidate()
        keepAliveTimer = nil
    }

    private func sendKeepAlive(ack: Bool) {
        guard let channel, let framed else { return }
        var frame = Location_Nearby_Connections_OfflineFrame()
        frame.version = .v1
        frame.v1 = Location_Nearby_Connections_V1Frame()
        frame.v1.type = .keepAlive
        frame.v1.keepAlive = Location_Nearby_Connections_KeepAliveFrame()
        frame.v1.keepAlive.ack = ack
        if let encrypted = try? channel.encrypt(offlineFrame: frame) {
            framed.sendFrame(encrypted)
        }
    }

    private func sendDisconnection() {
        guard let channel, let framed else { return }
        var frame = Location_Nearby_Connections_OfflineFrame()
        frame.version = .v1
        frame.v1 = Location_Nearby_Connections_V1Frame()
        frame.v1.type = .disconnection
        frame.v1.disconnection = Location_Nearby_Connections_DisconnectionFrame()
        if let encrypted = try? channel.encrypt(offlineFrame: frame) {
            framed.sendFrame(encrypted)
            qlog(.info, "Session: DISCONNECTION を送信しました")
        }
    }

    /// `Sharing_Nearby_Frame` を BYTES ペイロードとして暗号化送信する。
    ///
    /// データチャンクと、`offset = totalSize` の空の LAST_CHUNK を
    /// **必ず 2 フレームに分けて**送る。Bada が Samsung One UI 7+ で
    /// 「融合させると無言で破棄される」と記録している箇所。
    private func sendTransferSetupFrame(_ frame: Sharing_Nearby_Frame, label: String) throws {
        guard let channel, let framed else { return }

        let data = try frame.serializedData()
        let payloadId = Int64.random(in: Int64.min...Int64.max)

        var transfer = Location_Nearby_Connections_PayloadTransferFrame()
        transfer.packetType = .data
        transfer.payloadHeader.id = payloadId
        transfer.payloadHeader.type = .bytes
        transfer.payloadHeader.totalSize = Int64(data.count)
        transfer.payloadHeader.isSensitive = false
        transfer.payloadChunk.offset = 0
        transfer.payloadChunk.flags = 0
        transfer.payloadChunk.body = data

        var wrapper = Location_Nearby_Connections_OfflineFrame()
        wrapper.version = .v1
        wrapper.v1 = Location_Nearby_Connections_V1Frame()
        wrapper.v1.type = .payloadTransfer
        wrapper.v1.payloadTransfer = transfer
        framed.sendFrame(try channel.encrypt(offlineFrame: wrapper))

        transfer.payloadChunk.flags = 1
        transfer.payloadChunk.offset = Int64(data.count)
        transfer.payloadChunk.clearBody()
        wrapper.v1.payloadTransfer = transfer
        framed.sendFrame(try channel.encrypt(offlineFrame: wrapper))

        qlog(.ok, "Session:   ★ \(label) を送信しました (\(data.count) バイト)")
    }

    // MARK: - UI

    private func append(index: Int, bytes: Int, kind: String, detail: String, encrypted: Bool) {
        summaries.append(InboundFrameSummary(
            index: index,
            byteCount: bytes,
            kind: kind,
            detail: detail,
            isEncrypted: encrypted
        ))
        if summaries.count > 80 {
            summaries.removeFirst(summaries.count - 80)
        }
    }
}
