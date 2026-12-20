import Foundation

/// 「PC受信」の音を受ける側。
///
/// PC の統合受信アプリ（スマホ操作のサーバー）の /api/audio を
/// 長くつなぎっぱなしにして、届いた音をそのまま LivePlayback へ
/// 渡す。画面（WKWebView）とは別にアプリ側で受けるので、画面を
/// ロックしても、マナーモードでも鳴り続ける。
///
/// 届くデータは小分けの並び:
///   長さ（2バイト・リトルエンディアン）＋レート番号（1バイト：
///   1=8kHz、2=16kHz）＋本体（μ-law、長さ分）
/// 16kHz で届いたときは 8kHz へ間引いてから渡す（LivePlayback は
/// 8kHz 固定）。
///
/// 途切れたら少し待ってつなぎ直す。サーバーが 401 を返したら
/// （PC側でアプリを立ち上げ直してログインが切れたなど）止めて
/// 知らせる。
final class PCAudioStream: NSObject, URLSessionDataDelegate {
    enum Event {
        case info(String)
        case needLogin
    }

    private let playback: LivePlayback
    private let queue = DispatchQueue(label: "k10dongle.pcaudio")
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var url: URL?
    private var running = false
    private var buffer = Data()
    private var receivedBytes = 0
    private var lastReceive: Date?
    private var infoTimer: DispatchSourceTimer?
    private var connected = false

    /// 状態の知らせ（メインスレッドで呼ぶ）
    var onEvent: ((Event) -> Void)?

    init(playback: LivePlayback) {
        self.playback = playback
        super.init()
    }

    /// base は "http://100.x.x.x:8080" の形。token はページのログインで得たもの。
    func start(base: URL, token: String) {
        queue.async { [weak self] in
            guard let self else { return }
            var comps = URLComponents(url: base.appendingPathComponent("api/audio"),
                                      resolvingAgainstBaseURL: false)
            comps?.queryItems = [URLQueryItem(name: "t", value: token)]
            guard let url = comps?.url else {
                self.post(.info("音：PCのアドレスが正しくありません"))
                return
            }
            self.url = url
            self.running = true
            self.receivedBytes = 0
            self.lastReceive = nil
            self.playback.setAudible(true)
            self.playback.start()
            self.startInfoTimer()
            self.connect()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.running = false
            self.task?.cancel()
            self.task = nil
            self.session?.invalidateAndCancel()
            self.session = nil
            self.infoTimer?.cancel()
            self.infoTimer = nil
            self.buffer.removeAll()
            self.connected = false
            self.playback.stop()
        }
    }

    // MARK: - 内部（queue の中だけで触る）

    private func connect() {
        guard running, let url else { return }
        buffer.removeAll()
        connected = false
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        // 無音の間はデータが来ないので、待ち時間は長く取る
        config.timeoutIntervalForRequest = 3600
        config.timeoutIntervalForResource = 24 * 3600
        config.waitsForConnectivity = false
        let delegateQueue = OperationQueue()
        delegateQueue.underlyingQueue = queue
        delegateQueue.maxConcurrentOperationCount = 1
        session?.invalidateAndCancel()
        let s = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
        session = s
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let t = s.dataTask(with: request)
        task = t
        t.resume()
    }

    private func retryLater() {
        guard running else { return }
        queue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, self.running else { return }
            self.connect()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 {
            completionHandler(.cancel)
            running = false
            playback.stop()
            infoTimer?.cancel()
            infoTimer = nil
            post(.needLogin)
            return
        }
        if code != 200 {
            completionHandler(.cancel)
            post(.info("音：PCが受け付けません（\(code)）。つなぎ直します"))
            return
        }
        connected = true
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard running else { return }
        buffer.append(data)
        var offset = buffer.startIndex
        var samples: [Int16] = []
        while buffer.endIndex - offset >= 3 {
            let n = Int(buffer[offset]) | (Int(buffer[offset + 1]) << 8)
            let code = buffer[offset + 2]
            guard buffer.endIndex - offset - 3 >= n else { break }
            let body = buffer[(offset + 3)..<(offset + 3 + n)]
            if n > 0 {
                Self.decode(body, rateCode: code, into: &samples)
                receivedBytes += n
                lastReceive = Date()
            }
            offset += 3 + n
        }
        buffer = Data(buffer[offset...])
        if !samples.isEmpty {
            playback.append(samples)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard running, session === self.session else { return }
        connected = false
        if let error, (error as NSError).code != NSURLErrorCancelled {
            post(.info("音：PCにつながりません（\(error.localizedDescription)）。つなぎ直します"))
        }
        retryLater()
    }

    private func startInfoTimer() {
        infoTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: 1.0)
        t.setEventHandler { [weak self] in
            guard let self, self.running else { return }
            let ago: String
            if let last = self.lastReceive {
                ago = String(format: "%.1f秒前", Date().timeIntervalSince(last))
            } else {
                ago = "まだ"
            }
            let state = self.connected ? "アプリで再生中" : "つないでいます"
            self.post(.info("音：\(state)・受信 \(self.receivedBytes / 1024)KB（最後 \(ago)）"))
        }
        infoTimer = t
        t.resume()
    }

    private func post(_ event: Event) {
        DispatchQueue.main.async { [weak self] in self?.onEvent?(event) }
    }

    // MARK: - μ-law

    /// G.711 μ-law → 16bit。16kHz（レート番号2）は2つずつ平均して 8kHz にする。
    static func decode(_ body: Data, rateCode: UInt8, into out: inout [Int16]) {
        if rateCode == 2 {
            var iterator = body.makeIterator()
            while let a = iterator.next() {
                let b = iterator.next() ?? a
                let v = (Int(ulawTable[Int(a)]) + Int(ulawTable[Int(b)])) / 2
                out.append(Int16(v))
            }
        } else {
            for u in body {
                out.append(ulawTable[Int(u)])
            }
        }
    }

    static let ulawTable: [Int16] = (0..<256).map { (i: Int) -> Int16 in
        let u = ~UInt8(i)
        let sign = (u & 0x80) != 0
        let exponent = Int((u >> 4) & 0x07)
        let mantissa = Int(u & 0x0F)
        let magnitude = (((mantissa << 3) + 0x84) << exponent) - 0x84
        return Int16(sign ? -magnitude : magnitude)
    }
}
