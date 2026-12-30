import Foundation
import Testing
@testable import TaoS

/// Serves canned responses to `TaoFileDownload` without a network: each request goes to the
/// scripted step for its attempt, which may stop partway with an error (docs/client.md "File transfer").
private nonisolated final class TaoScriptedFileProtocol: URLProtocol, @unchecked Sendable {
    struct Step: Sendable {
        var status: Int
        var headers: [String: String]
        var body: Data
        var failure: URLError.Code?
    }
    nonisolated(unsafe) static var steps: [Step] = []
    nonisolated(unsafe) static var ranges: [String?] = []
    private static let lock = NSLock()

    static func script(_ steps: [Step]) {
        lock.withLock { self.steps = steps; ranges = [] }
    }
    static var seenRanges: [String?] { lock.withLock { ranges } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let step: Step? = Self.lock.withLock {
            Self.ranges.append(request.value(forHTTPHeaderField: "Range"))
            return Self.steps.isEmpty ? nil : Self.steps.removeFirst()
        }
        guard let step, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: step.status, httpVersion: "HTTP/1.1", headerFields: step.headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !step.body.isEmpty { client?.urlProtocol(self, didLoad: step.body) }
        guard let failure = step.failure else {
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        // A link drops after its bytes have arrived; an error in the same instant would overtake them.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { [self] in
            client?.urlProtocol(self, didFailWithError: URLError(failure))
        }
    }
    override func stopLoading() {}
}

@Suite(.serialized)
struct TaoFileTransferTests {
    private let file = Data((0..<100).map { UInt8($0) })
    private let octets = ["Content-Type": "application/octet-stream"]

    private func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TaoScriptedFileProtocol.self]
        return URLSession(configuration: config)
    }
    private func request(_ download: TaoFileDownload) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://broker.invalid/v1/files/" + String(repeating: "a", count: 32))!)
        if let range = download.rangeHeader { request.setValue(range, forHTTPHeaderField: "Range") }
        return request
    }

    @Test func aBrokenDownloadResumesWhereItStoppedAndKeepsTheBytes() async throws {
        TaoScriptedFileProtocol.script([
            .init(status: 200, headers: octets.merging(["Content-Length": "100"]) { $1 }, body: file.prefix(40), failure: .networkConnectionLost),
            .init(status: 206, headers: octets.merging(["Content-Range": "bytes 40-99/100", "Content-Length": "60"]) { $1 },
                  body: file.suffix(60), failure: nil),
        ])
        let session = session()
        let download = TaoFileDownload(expected: 100, progress: nil)
        #expect(download.rangeHeader == nil)
        await #expect(throws: URLError.self) { try await download.attempt(request(download), session: session) }
        #expect(download.received == 40)
        #expect(download.rangeHeader == "bytes=40-")
        try await download.attempt(request(download), session: session)
        #expect(download.data == file)
        #expect(TaoScriptedFileProtocol.seenRanges == [nil, "bytes=40-"])
    }

    @Test func aWholeFileAfterAPartialOneStartsOverAndAWrongRangeFails() async throws {
        let session = session()
        TaoScriptedFileProtocol.script([
            .init(status: 200, headers: octets, body: file.prefix(30), failure: .timedOut),
            .init(status: 200, headers: octets, body: file, failure: nil),
        ])
        let restarted = TaoFileDownload(expected: 100, progress: nil)
        await #expect(throws: URLError.self) { try await restarted.attempt(request(restarted), session: session) }
        try await restarted.attempt(request(restarted), session: session)
        #expect(restarted.data == file)

        TaoScriptedFileProtocol.script([
            .init(status: 200, headers: octets, body: file.prefix(30), failure: .networkConnectionLost),
            .init(status: 206, headers: octets.merging(["Content-Range": "bytes 20-99/100"]) { $1 }, body: file.suffix(80), failure: nil),
        ])
        let misaligned = TaoFileDownload(expected: 100, progress: nil)
        await #expect(throws: URLError.self) { try await misaligned.attempt(request(misaligned), session: session) }
        await #expect(throws: TaoFileDownload.Failure.invalid) { try await misaligned.attempt(request(misaligned), session: session) }
    }

    @Test func refusalsWrongTypesAndOverlongBodiesFailWithoutRetrying() async throws {
        let session = session()
        TaoScriptedFileProtocol.script([
            .init(status: 404, headers: ["Content-Type": "application/json"], body: Data("{}".utf8), failure: nil),
            .init(status: 200, headers: ["Content-Type": "text/html"], body: file, failure: nil),
            .init(status: 200, headers: octets, body: file + Data([1]), failure: nil),
        ])
        let refused = TaoFileDownload(expected: 100, progress: nil)
        await #expect(throws: TaoFileDownload.Failure.status(404)) { try await refused.attempt(request(refused), session: session) }
        let html = TaoFileDownload(expected: 100, progress: nil)
        await #expect(throws: TaoFileDownload.Failure.invalid) { try await html.attempt(request(html), session: session) }
        let overlong = TaoFileDownload(expected: 100, progress: nil)
        await #expect(throws: TaoFileDownload.Failure.invalid) { try await overlong.attempt(request(overlong), session: session) }
    }

    @Test func onlyALostOrStalledLinkIsWorthResuming() {
        #expect(TaoFileDownload.isTransient(URLError(.networkConnectionLost)))
        #expect(TaoFileDownload.isTransient(URLError(.timedOut)))
        #expect(!TaoFileDownload.isTransient(URLError(.cancelled)))
        #expect(!TaoFileDownload.isTransient(TaoFileDownload.Failure.invalid))
        #expect(TaoFileDownload.rangeStart("bytes 40-99/100", expected: 100) == 40)
        #expect(TaoFileDownload.rangeStart("bytes 40-99/101", expected: 100) == nil)
        #expect(TaoFileDownload.rangeStart("bytes */100", expected: 100) == nil)
        #expect(TaoFileDownload.rangeStart(nil, expected: 100) == nil)
    }

    @Test func cacheReadsRecordTheirAccessHourlyNotOnEveryRead() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = TaoRemoteFileCache(root: root)
        let scope = TaoRemoteFileCache.scope(server: "https://one", account: "alice")
        let id = String(repeating: "c", count: 32)
        let start = Date()
        try cache.store(Data([1, 2, 3]), scope: scope, id: id, now: start)
        let index = root.appendingPathComponent(scope).appendingPathComponent("index.json")
        let written = try Data(contentsOf: index)
        #expect(cache.load(scope: scope, id: id, now: start.addingTimeInterval(600)) == Data([1, 2, 3]))
        #expect(try Data(contentsOf: index) == written)
        #expect(cache.load(scope: scope, id: id, now: start.addingTimeInterval(2 * TaoRemoteFileCache.accessResolution)) == Data([1, 2, 3]))
        #expect(try Data(contentsOf: index) != written)
    }
}
