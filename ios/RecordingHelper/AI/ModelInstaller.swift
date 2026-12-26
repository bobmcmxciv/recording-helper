import Foundation
import Combine

/// URLSession persists resumable transfers. Redirects may never downgrade HTTPS.
private final class ModelTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var cancelled = false
    private var continuation: CheckedContinuation<Void, Error>?
    private var session: URLSession?
    private let asset: ModelPackage.Asset
    private let destination: URL
    private let resumeURL: URL
    private let progress: @Sendable (Int64) -> Void
    private let resumed: @Sendable (Int64) -> Void
    private var resultError: Error?

    init(asset: ModelPackage.Asset, destination: URL, progress: @escaping @Sendable (Int64) -> Void, resumed: @escaping @Sendable (Int64) -> Void) {
        self.asset = asset; self.destination = destination
        self.resumeURL = destination.appendingPathExtension("resume")
        self.progress = progress
        self.resumed = resumed
    }

    func run() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock(); defer { lock.unlock() }
                if cancelled { continuation.resume(throwing: CancellationError()); return }
                self.continuation = continuation
                let configuration = URLSessionConfiguration.ephemeral
                configuration.timeoutIntervalForRequest = 60
                let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                self.session = session
                let task: URLSessionDownloadTask
                if let data = try? Data(contentsOf: resumeURL) { task = session.downloadTask(withResumeData: data) }
                else if let url = asset.url { task = session.downloadTask(with: url) }
                else { continuation.resume(throwing: AnalysisError.message("清单未提供下载地址，请从文件夹导入")); self.continuation = nil; session.invalidateAndCancel(); return }
                self.task = task; task.resume()
            }
        } onCancel: {
            self.lock.lock(); self.cancelled = true; let task = self.task; self.lock.unlock()
            task?.cancel(byProducingResumeData: { data in
                if let data { try? data.write(to: self.resumeURL, options: .atomic) }
            })
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url?.scheme == "https" && request.url?.user == nil && request.url?.password == nil ? request : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > asset.bytes || totalBytesExpectedToWrite > asset.bytes {
            resultError = AnalysisError.message("下载文件大小与模型清单不一致")
            downloadTask.cancel()
        } else { progress(totalBytesWritten) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64, expectedTotalBytes: Int64) {
        resumed(fileOffset)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            guard let response = downloadTask.response as? HTTPURLResponse, (200...299).contains(response.statusCode), response.url?.scheme == "https" else {
                throw AnalysisError.message("模型下载失败：服务器未返回 HTTPS 文件")
            }
            try ModelPackages.verify(asset, at: location)
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            try FileManager.default.moveItem(at: location, to: destination)
            try? FileManager.default.removeItem(at: resumeURL)
        } catch { resultError = error }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let data = (error as NSError?)?.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            try? data.write(to: resumeURL, options: .atomic)
        }
        lock.lock(); let continuation = self.continuation; self.continuation = nil
        let stopped = cancelled; self.task = nil; self.session = nil; lock.unlock()
        session.finishTasksAndInvalidate()
        if stopped { continuation?.resume(throwing: CancellationError()) }
        else if let error = resultError ?? error { continuation?.resume(throwing: error) }
        else { continuation?.resume() }
    }
}

@MainActor
final class ModelInstaller: ObservableObject {
    @Published private(set) var busy = false
    @Published private(set) var progress = 0.0
    @Published private(set) var resumedBytes: Int64 = 0
    @Published private(set) var notice = "只安装模型资源；不上传音频、文字或声纹。"
    @Published private(set) var manifest: ModelPackage?
    private var manifestSource: URL?
    private var localFolder = false
    private var work: Task<Void, Never>?

    func inspect(_ source: URL) {
        guard !busy else { return }
        manifest = nil; manifestSource = nil; busy = true
        work = Task {
            do {
                let fetch = Task.detached {
                    let data: Data
                    var folder = false
                    if source.isFileURL {
                        let access = source.startAccessingSecurityScopedResource(); defer { if access { source.stopAccessingSecurityScopedResource() } }
                        folder = try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                        let manifestURL = folder ? source.appendingPathComponent("manifest.json") : source
                        let handle = try FileHandle(forReadingFrom: manifestURL); defer { try? handle.close() }
                        data = try handle.read(upToCount: 1024 * 1024 + 1) ?? Data()
                    } else {
                        guard source.scheme == "https", source.host != nil, source.user == nil, source.password == nil else { throw AnalysisError.message("清单地址必须为 HTTPS") }
                        let session = URLSession(configuration: .ephemeral, delegate: HTTPSPolicy(), delegateQueue: nil)
                        defer { session.invalidateAndCancel() }
                        let (stream, response) = try await session.bytes(from: source)
                        guard let response = response as? HTTPURLResponse, response.statusCode == 200, response.url?.scheme == "https" else { throw AnalysisError.message("模型清单下载失败") }
                        var body = Data()
                        for try await byte in stream {
                            guard body.count < 1024 * 1024 else { throw AnalysisError.message("模型清单过大") }
                            body.append(byte)
                        }
                        data = body
                    }
                    guard data.count <= 1024 * 1024 else { throw AnalysisError.message("模型清单过大") }
                    let manifest = try JSONDecoder().decode(ModelPackage.self, from: data)
                    try manifest.validate(); return (manifest, folder)
                }
                let value = try await withTaskCancellationHandler { try await fetch.value } onCancel: { fetch.cancel() }
                try Task.checkCancellation()
                manifest = value.0; localFolder = value.1; manifestSource = source
                notice = "请核对来源、许可和大小，再确认安装。校验值用于检测损坏，不能替代对清单来源的信任。"
            } catch { notice = error.localizedDescription }
            busy = false; work = nil
        }
    }

    func install() {
        guard !busy, let manifest, let source = manifestSource else { return }
        guard DeviceWork.canInstall else { notice = "请先结束录音、转写或声纹分析，再安装模型"; return }
        DeviceWork.installing = true
        DeviceWork.cancelInstallation = { [weak self] in self?.cancel() }
        busy = true; progress = 0; resumedBytes = 0; notice = "正在安装 \(manifest.name)…"
        let copyLocalFiles = localFolder
        work = Task {
            let worker = Task.detached(priority: .utility) { [weak self] in
                let access = source.isFileURL && source.startAccessingSecurityScopedResource()
                defer { if access { source.stopAccessingSecurityScopedResource() } }
                let root = ModelPackages.root
                let staging = root.appendingPathComponent("staging-" + manifest.fingerprint, isDirectory: true)
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                var protectedRoot = root
                var attributes = URLResourceValues(); attributes.isExcludedFromBackup = true
                try protectedRoot.setResourceValues(attributes)
                var done: Int64 = 0
                for asset in manifest.files {
                    try Task.checkCancellation()
                    let target = staging.appendingPathComponent(asset.path)
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if (try? ModelPackages.verify(asset, at: target)) == nil {
                        if copyLocalFiles {
                            let original = source.appendingPathComponent(asset.path)
                            guard original.resolvingSymlinksInPath().path.hasPrefix(source.resolvingSymlinksInPath().path + "/") else { throw AnalysisError.message("模型资源越出所选文件夹") }
                            try ModelPackages.verify(asset, at: original)
                            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
                            try FileManager.default.copyItem(at: original, to: target)
                        } else {
                            let previous = done
                            let transfer = ModelTransfer(asset: asset, destination: target, progress: { bytes in
                                Task { @MainActor [weak self] in self?.progress = Double(previous + bytes) / Double(manifest.totalBytes) }
                            }, resumed: { bytes in
                                Task { @MainActor [weak self] in self?.resumedBytes = bytes }
                            })
                            try await transfer.run()
                        }
                    }
                    done += asset.bytes
                    let completed = done
                    await MainActor.run { [weak self] in self?.progress = Double(completed) / Double(manifest.totalBytes) }
                }
                try Task.checkCancellation()
                await MainActor.run { [weak self] in self?.notice = "正在验证运行时资源，完成前不替换原有模型…" }
                try await ModelPackages.activate(manifest, staged: staging)
            }
            do {
                try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                notice = "已安装 \(manifest.name) · \(manifest.version)。请在设置中选择此引擎。"
            } catch is CancellationError { notice = "已停止安装；原模型保留，下次可继续下载。" }
            catch { notice = "安装失败：\(error.localizedDescription)；原模型未更换。" }
            DeviceWork.installing = false
            DeviceWork.cancelInstallation = nil
            busy = false; work = nil
        }
    }

    func cancel() { work?.cancel() }
}
