import Foundation
import os
import UIKit
import ZIPFoundation
import Zsign

// MARK: - Escolhe onde assinar

/// Assina no próprio iPhone quando dá (o .p12 está no aparelho e a opção
/// "Assinar no iPhone" está ligada). Certificados sem .p12 no aparelho
/// (vinculados ao servidor) continuam sendo assinados no servidor.
struct HybridSigningService: SigningService {
    let remote = RemoteSigningService()
    let local = LocalSigningService()

    func sign(app: AppItem, certificate: Certificate, options: SignOptions) -> AsyncStream<SignProgress> {
        if Settings.load().signOnDevice && !certificate.isServerLinked {
            return local.sign(app: app, certificate: certificate, options: options)
        }
        return remote.sign(app: app, certificate: certificate, options: options)
    }
}

// MARK: - Assinatura no próprio iPhone (zsign embutido)

/// Abre a IPA, aplica as opções, assina com o zsign aqui mesmo e reempacota.
/// Nada é enviado ao servidor: a instalação sai de um servidor local do app
/// (`LocalInstallServer`).
struct LocalSigningService: SigningService {

    private struct Failure: Error {
        let step: SignStepKind
        let message: String
    }

    /// O zsign usa estado global em C++: uma assinatura por vez.
    private static let zsignLock = NSLock()

    func sign(app: AppItem, certificate: Certificate, options: SignOptions) -> AsyncStream<SignProgress> {
        // Cada item é o estado inteiro: se a tela atrasar, só os mais novos importam.
        AsyncStream(bufferingPolicy: .bufferingNewest(8)) { continuation in
            let job = Task.detached(priority: .userInitiated) {
                await Self.run(app: app, certificate: certificate, options: options, continuation: continuation)
            }
            continuation.onTermination = { _ in job.cancel() }
        }
    }

    // MARK: Fluxo

    private static func run(
        app: AppItem,
        certificate: Certificate,
        options: SignOptions,
        continuation: AsyncStream<SignProgress>.Continuation
    ) async {
        let customName = (options.name ?? app.name).trimmingCharacters(in: .whitespacesAndNewlines)
        let customBundle = (options.bundleID ?? app.bundleID).trimmingCharacters(in: .whitespacesAndNewlines)
        let customVersion = (options.version ?? app.version).trimmingCharacters(in: .whitespacesAndNewlines)
        let injections = options.injections

        var kinds: [SignStepKind] = [.prepare, .extract, .modify]
        if !injections.isEmpty { kinds.append(.inject) }
        kinds += [.signLocal, .pack]

        let emitter = SignEmitter(
            initial: SignProgress(
                steps: kinds.map { SignStep(kind: $0) },
                fraction: 0.02,
                outputPath: app.filePath,
                finalName: customName,
                finalBundleID: customBundle,
                finalVersion: customVersion,
                fileSize: app.size
            ),
            continuation: continuation
        )

        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("xsign-local-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: workDir) }

        // Abrir e assinar um app grande leva alguns segundos: se a pessoa sair
        // do XSign no meio, o iOS dá um tempo extra para terminar.
        let backgroundGuard = BackgroundTaskGuard(name: "xsign-local-sign")
        defer { backgroundGuard.end() }
        DownloadNotifier.requestAuthorizationIfNeeded()

        do {
            try fm.createDirectory(at: workDir, withIntermediateDirectories: true)

            // 1. Certificado, perfil e senha
            let t0 = Date()
            emitter.step(.prepare, .running(detail: certificate.nickname))
            emitter.log(L.tr("signlog.start", customName))
            emitter.log(L.tr("signlog.local.start"), .success)
            emitter.log(L.tr("signlog.cert", certificate.nickname, certificate.teamID), .detail)

            let p12URL = Paths.resolve(certificate.p12Path)
            guard let p12Data = try? Data(contentsOf: p12URL), !p12Data.isEmpty else {
                throw Failure(step: .prepare, message: L.tr("signlog.error.p12Missing"))
            }
            emitter.log(L.tr("signlog.p12Loaded"), .detail)
            let provURL = Paths.resolve(certificate.profilePath)
            guard let provData = try? Data(contentsOf: provURL), !provData.isEmpty else {
                throw Failure(step: .prepare, message: L.tr("signlog.error.profileMissing"))
            }
            emitter.log(L.tr("signlog.profileLoaded"), .detail)

            let stored = KeychainHelper.read(key: certificate.keychainKey) ?? certificate.password
            let passwords = orderedPasswords(stored: stored, p12: p12Data)

            let localIPAURL: URL? = (app.filePath.isEmpty || app.filePath.hasPrefix("http")) ? nil : Paths.resolve(app.filePath)
            let hasLocalIPA = localIPAURL.map { fm.fileExists(atPath: $0.path) } ?? false
            guard hasLocalIPA || app.downloadURL != nil else {
                throw Failure(step: .prepare, message: L.tr("signlog.error.noIPA"))
            }
            emitter.step(.prepare, .done(seconds: Date().timeIntervalSince(t0)))
            emitter.fraction(0.05)

            // 2. Abrir a IPA
            let t1 = Date()
            emitter.step(.extract, .running(detail: nil))
            let sourceIPA: URL
            if hasLocalIPA, let localIPAURL {
                sourceIPA = localIPAURL
            } else if let remote = app.downloadURL {
                emitter.log(L.tr("signlog.downloading", remote.host ?? remote.absoluteString))
                sourceIPA = try await download(remote, into: workDir, emitter: emitter)
                emitter.log(L.tr("signlog.downloaded", sizeString(of: sourceIPA)), .detail)
            } else {
                throw Failure(step: .extract, message: L.tr("signlog.error.noIPA"))
            }
            try Task.checkCancellation()

            emitter.log(L.tr("signlog.extracting"))
            let unzipDir = workDir.appendingPathComponent("unpacked", isDirectory: true)
            try fm.createDirectory(at: unzipDir, withIntermediateDirectories: true)
            emitter.log(L.tr("signlog.local.resources", sizeString(of: sourceIPA), freeDiskString(), memoryString()), .detail)
            try extract(sourceIPA, to: unzipDir, emitter: emitter, from: 0.20, to: 0.45)
            if sourceIPA.path.hasPrefix(workDir.path) { try? fm.removeItem(at: sourceIPA) }
            guard let appDir = findAppBundle(in: unzipDir) else {
                throw Failure(step: .extract, message: L.tr("signlog.error.noApp"))
            }
            emitter.log(L.tr("signlog.extracted", appDir.lastPathComponent), .detail)
            emitter.step(.extract, .done(seconds: Date().timeIntervalSince(t1)))
            emitter.fraction(0.45)
            try Task.checkCancellation()

            // 3. Opções (extensões, ícone, versão mínima…)
            let t2 = Date()
            emitter.step(.modify, .running(detail: nil))
            let originalInfo = readInfo(appDir)
            let originalBundle = originalInfo["CFBundleIdentifier"] as? String ?? app.bundleID
            let originalVersion = originalInfo["CFBundleShortVersionString"] as? String ?? app.version
            let originalName = (originalInfo["CFBundleDisplayName"] as? String) ?? (originalInfo["CFBundleName"] as? String) ?? app.name
            try applyOptions(options, customName: customName, originalName: originalName, to: appDir, emitter: emitter)
            emitter.step(.modify, .done(seconds: Date().timeIntervalSince(t2)))
            emitter.fraction(0.50)

            // 4. Tweaks
            if !injections.isEmpty {
                let t3 = Date()
                emitter.step(.inject, .running(detail: "\(injections.count)"))
                emitter.log(L.tr("signlog.injecting", injections.count))
                let injector = TweakInjector(appDirectory: appDir) { text, level in
                    emitter.log(text, level)
                }
                let summary = try injector.inject(injections.map { Paths.resolve($0.path) })
                emitter.log(L.tr("signlog.injectDone", summary.injected.count), .success)
                emitter.step(.inject, .done(seconds: Date().timeIntervalSince(t3)))
                emitter.fraction(0.55)
                try Task.checkCancellation()
            }

            // 5. Assinar com o zsign
            // Perfis com App ID explícito (como os da loja) só instalam com o
            // Bundle ID deles; igual ao servidor.
            var bundleArg = ""
            if let explicit = explicitBundleID(provData) {
                bundleArg = explicit
                if explicit != customBundle { emitter.log(L.tr("signlog.local.profileBundle", explicit), .detail) }
            } else if !customBundle.isEmpty, customBundle != originalBundle {
                bundleArg = customBundle
            }
            let nameArg = (!customName.isEmpty && customName != originalName) ? customName : ""
            let versionArg = (!customVersion.isEmpty && customVersion != originalVersion
                              && customVersion.range(of: #"^[A-Za-z0-9.+-]{1,80}$"#, options: .regularExpression) != nil)
                ? customVersion : ""

            let t4 = Date()
            emitter.step(.signLocal, .running(detail: nil))
            emitter.log(L.tr("signlog.local.signing", appDir.lastPathComponent))
            let ticker = Task.detached {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    let elapsed = Int(Date().timeIntervalSince(t4))
                    emitter.step(.signLocal, .running(detail: L.tr("sign.detail.seconds", elapsed)))
                    emitter.fraction(0.55 + min(Double(elapsed) / 60, 1) * 0.25)
                }
            }
            let signed = zsign(appDir: appDir, provURL: provURL, p12URL: p12URL, passwords: passwords,
                               bundleID: bundleArg, name: nameArg, version: versionArg)
            ticker.cancel()
            guard signed else {
                throw Failure(step: .signLocal, message: L.tr("signlog.local.error.sign"))
            }
            let signSeconds = Date().timeIntervalSince(t4)
            emitter.log(L.tr("signlog.local.signed", String(format: "%.1f", signSeconds)), .success)
            emitter.log(L.tr("signlog.local.memory", memoryString()), .detail)
            emitter.step(.signLocal, .done(seconds: signSeconds))
            emitter.fraction(0.82)
            try Task.checkCancellation()

            // 6. Reempacotar (sem compressão: é o mais rápido, e a IPA só
            // passa pelo próprio iPhone)
            let t5 = Date()
            emitter.step(.pack, .running(detail: nil))
            emitter.log(L.tr("signlog.packing"))
            let finalInfo = readInfo(appDir)
            let finalBundle = finalInfo["CFBundleIdentifier"] as? String ?? (bundleArg.isEmpty ? originalBundle : bundleArg)
            let finalVersion = finalInfo["CFBundleShortVersionString"] as? String ?? originalVersion
            let finalName = (finalInfo["CFBundleDisplayName"] as? String) ?? (finalInfo["CFBundleName"] as? String) ?? customName

            try fm.createDirectory(at: Paths.signed, withIntermediateDirectories: true)
            let safeName = finalName.replacingOccurrences(of: "/", with: "-")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let output = Paths.signed.appendingPathComponent(
                "\(safeName.isEmpty ? "app" : safeName)-\(UUID().uuidString.prefix(8)).ipa")
            try pack(unzipDir, to: output, emitter: emitter, from: 0.82, to: 0.98)
            try? fm.removeItem(at: unzipDir)
            let outputSize = fileSize(of: output)
            emitter.log(L.tr("signlog.packed", sizeString(of: output)), .detail)
            emitter.step(.pack, .done(seconds: Date().timeIntervalSince(t5)))

            emitter.log(L.tr("signlog.final", finalName, finalBundle, finalVersion), .detail)
            emitter.log(L.tr("signlog.local.ready"), .success)

            let installURL = LocalInstall.makeURL(file: Paths.relative(output), bundleID: finalBundle,
                                                  version: finalVersion, title: finalName)
            emitter.update { p in
                p.fraction = 1.0
                p.finished = true
                p.outputPath = Paths.relative(output)
                p.installURL = installURL
                p.downloadURL = nil
                p.shareURL = nil
                p.expiresAt = nil
                p.finalName = finalName
                p.finalBundleID = finalBundle
                p.finalVersion = finalVersion
                p.fileSize = outputSize
            }
            emitter.finish()

            let active = await MainActor.run { UIApplication.shared.applicationState == .active }
            if !active {
                SignNotifier.notifySigned(name: finalName, installURL: installURL, bundleID: finalBundle)
            }
        } catch is CancellationError {
            emitter.finish()
        } catch let error as URLError where error.code == .cancelled {
            emitter.finish()
        } catch let failure as Failure {
            emitter.fail(failure.step, failure.message)
            await notifyFailureIfInBackground(failure.message, name: customName)
        } catch {
            let step = emitter.snapshot().steps.first(where: { if case .running = $0.state { return true }; return false })?.kind ?? .extract
            let message = describe(error)
            emitter.fail(step, message)
            await notifyFailureIfInBackground(message, name: customName)
        }
    }

    // MARK: zsign

    private static func zsign(appDir: URL, provURL: URL, p12URL: URL, passwords: [String],
                              bundleID: String, name: String, version: String) -> Bool {
        zsignLock.lock()
        defer { zsignLock.unlock() }
        // Senha errada falha antes de mexer na pasta do app: dá para tentar as outras.
        for password in passwords {
            let ok = Zsign.sign(
                appPath: appDir.path,
                provisionPath: provURL.path,
                p12Path: p12URL.path,
                p12Password: password,
                customIdentifier: bundleID,
                customName: name,
                customVersion: version,
                removeProvision: true, // = grava o embedded.mobileprovision
                // O zsign.mm chama este bloco sempre, sem checar se ele existe:
                // sem um bloco, o app fechava no fim de toda assinatura.
                completion: { _ in }
            )
            if ok { return true }
        }
        return false
    }

    /// A senha salva primeiro; depois as comuns. A que o iOS aceita sobe para o topo.
    private static func orderedPasswords(stored: String, p12: Data) -> [String] {
        var list: [String] = []
        for candidate in [stored] + CertificateScanner.commonPasswords where !list.contains(candidate) {
            list.append(candidate)
        }
        if let working = list.first(where: { pkcs12Opens(p12, password: $0) }) {
            list.removeAll { $0 == working }
            list.insert(working, at: 0)
            return Array(list.prefix(1)) + Array(list.dropFirst().prefix(2))
        }
        return Array(list.prefix(4))
    }

    private static func pkcs12Opens(_ data: Data, password: String) -> Bool {
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, [kSecImportExportPassphrase as String: password] as CFDictionary, &items)
        return status == errSecSuccess
    }

    // MARK: Opções do app

    private static func applyOptions(_ options: SignOptions, customName: String, originalName: String,
                                     to appDir: URL, emitter: SignEmitter) throws {
        let fm = FileManager.default
        var info = readInfo(appDir)
        var changed = false

        if options.removeExtensions {
            for folder in ["PlugIns", "Extensions", "Watch", "WatchKit", "com.apple.WatchPlaceholder"] {
                let url = appDir.appendingPathComponent(folder, isDirectory: true)
                if fm.fileExists(atPath: url.path) {
                    try fm.removeItem(at: url)
                    emitter.log(L.tr("signlog.local.removed", folder), .detail)
                }
            }
        }
        if options.removeDeviceRestriction, info["UISupportedDevices"] != nil {
            info.removeValue(forKey: "UISupportedDevices")
            changed = true
        }
        if options.fileSharing {
            info["UIFileSharingEnabled"] = true
            info["UISupportsDocumentBrowser"] = true
            changed = true
        }
        if let minOS = options.minOS?.trimmingCharacters(in: .whitespacesAndNewlines),
           minOS.range(of: #"^\d{1,2}(\.\d{1,2}){0,2}$"#, options: .regularExpression) != nil {
            info["MinimumOSVersion"] = minOS
            changed = true
        }
        if let iconData = options.iconData, let image = UIImage(data: iconData) {
            for (side, file) in [(120, "XSignIcon60x60@2x.png"), (180, "XSignIcon60x60@3x.png"), (152, "XSignIcon76x76@2x~ipad.png")] {
                try resized(image, side: CGFloat(side)).write(to: appDir.appendingPathComponent(file))
            }
            let phone: [String: Any] = ["CFBundleIconFiles": ["XSignIcon60x60"], "CFBundleIconName": "XSignIcon"]
            let pad: [String: Any] = ["CFBundleIconFiles": ["XSignIcon60x60", "XSignIcon76x76"], "CFBundleIconName": "XSignIcon"]
            info["CFBundleIcons"] = ["CFBundlePrimaryIcon": phone] as [String: Any]
            info["CFBundleIcons~ipad"] = ["CFBundlePrimaryIcon": pad] as [String: Any]
            changed = true
            emitter.log(L.tr("signlog.local.icon"), .detail)
        }
        if changed {
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            try data.write(to: appDir.appendingPathComponent("Info.plist"), options: .atomic)
        }
        // O nome traduzido (InfoPlist.strings) ganharia do nome novo.
        if !customName.isEmpty, customName != originalName {
            let lprojs = (try? fm.contentsOfDirectory(at: appDir, includingPropertiesForKeys: nil)) ?? []
            for lproj in lprojs where lproj.pathExtension == "lproj" {
                let strings = lproj.appendingPathComponent("InfoPlist.strings")
                guard let dict = NSMutableDictionary(contentsOf: strings) else { continue }
                if dict["CFBundleDisplayName"] != nil || dict["CFBundleName"] != nil {
                    dict["CFBundleDisplayName"] = customName
                    if dict["CFBundleName"] != nil { dict["CFBundleName"] = customName }
                    dict.write(to: strings, atomically: true)
                }
            }
        }
    }

    private static func resized(_ image: UIImage, side: CGFloat) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format)
        let output = renderer.image { _ in
            UIColor.white.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: side, height: side))
            image.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        guard let png = output.pngData() else { throw CocoaError(.fileWriteUnknown) }
        return png
    }

    private static func readInfo(_ appDir: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: appDir.appendingPathComponent("Info.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return [:] }
        return plist
    }

    /// Bundle ID que um perfil com App ID explícito exige; nil para curinga.
    private static func explicitBundleID(_ provData: Data) -> String? {
        let text = String(decoding: provData, as: UTF8.self)
        guard let start = text.range(of: "<?xml"), let end = text.range(of: "</plist>", range: start.lowerBound..<text.endIndex)
        else { return nil }
        let xml = Data(text[start.lowerBound..<end.upperBound].utf8)
        guard let plist = try? PropertyListSerialization.propertyList(from: xml, format: nil) as? [String: Any],
              let ent = plist["Entitlements"] as? [String: Any],
              let appID = ent["application-identifier"] as? String,
              let dot = appID.firstIndex(of: ".") else { return nil }
        let bundle = String(appID[appID.index(after: dot)...])
        return bundle.isEmpty || bundle.contains("*") ? nil : bundle
    }

    // MARK: Auxiliares

    /// Mostra o andamento de uma operação do ZIPFoundation na barra.
    private static func withProgress(emitter: SignEmitter, from start: Double, to end: Double,
                                     _ work: (Progress) throws -> Void) throws {
        // O ZIPFoundation avisa a cada pedacinho (dezenas de milhares de vezes
        // numa IPA grande). Repassar todos travava a tela e o iOS fechava o app:
        // só passa adiante quando muda 1 ponto percentual.
        let progress = Progress()
        let last = PercentGate()
        let observation = progress.observe(\.fractionCompleted, options: [.new]) { p, _ in
            guard last.advance(to: Int(p.fractionCompleted * 100)) else { return }
            emitter.fraction(start + (end - start) * p.fractionCompleted)
        }
        defer { observation.invalidate() }
        try work(progress)
    }

    /// Abre a IPA arquivo por arquivo, cada um no seu autoreleasepool: numa
    /// tarefa em segundo plano a memória temporária só é liberada no fim do
    /// pool, e uma IPA grande inteira acumulava memória até o iOS fechar o app.
    private static func extract(_ ipa: URL, to dest: URL, emitter: SignEmitter,
                                from start: Double, to end: Double) throws {
        let archive = try Archive(url: ipa, accessMode: .read)
        let entries = Array(archive)
        let total = max(entries.reduce(Int64(0)) { $0 + Int64($1.uncompressedSize) }, 1)
        var done: Int64 = 0
        var lastPercent = -1
        var extracted = 0
        for entry in entries {
            try Task.checkCancellation()
            // Nada de "../" ou caminho absoluto saindo da pasta de trabalho.
            // (Não comparar caminhos "padronizados": no iOS a mesma pasta aparece
            // como /private/var/… e /var/…, e aí todo arquivo era pulado.)
            let parts = entry.path.split(separator: "/")
            guard !entry.path.hasPrefix("/"), !parts.contains(".."), !parts.isEmpty else { continue }
            let target = dest.appendingPathComponent(entry.path)
            extracted += 1
            try autoreleasepool {
                _ = try archive.extract(entry, to: target, skipCRC32: true)
            }
            done += Int64(entry.uncompressedSize)
            let percent = Int(Double(done) * 100 / Double(total))
            if percent > lastPercent {
                lastPercent = percent
                emitter.fraction(start + (end - start) * Double(done) / Double(total))
                if percent % 25 == 0 {
                    emitter.log(L.tr("signlog.local.extractProgress", percent, memoryString()), .detail)
                }
            }
        }
        emitter.log(L.tr("signlog.local.extracted", extracted, entries.count), .detail)
    }

    /// Monta a IPA (Payload/…) sem compressão, um arquivo por vez.
    private static func pack(_ root: URL, to output: URL, emitter: SignEmitter,
                             from start: Double, to end: Double) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: output)
        let archive = try Archive(url: output, accessMode: .create)
        let payload = root.appendingPathComponent("Payload", isDirectory: true)
        // Caminhos relativos direto do enumerador (sem cortar prefixo de caminho
        // absoluto, que no iOS pode vir com ou sem /private).
        var items: [(path: String, size: Int64)] = [("Payload", 0)]
        if let walker = fm.enumerator(atPath: payload.path) {
            while let relative = walker.nextObject() as? String {
                let size = (walker.fileAttributes?[.size] as? NSNumber)?.int64Value ?? 0
                items.append(("Payload/" + relative, size))
            }
        }
        let total = max(items.reduce(Int64(0)) { $0 + $1.size }, 1)
        var done: Int64 = 0
        var lastPercent = -1
        for item in items {
            try Task.checkCancellation()
            try autoreleasepool {
                try archive.addEntry(with: item.path, relativeTo: root, compressionMethod: .none)
            }
            done += item.size
            let percent = Int(Double(done) * 100 / Double(total))
            if percent > lastPercent {
                lastPercent = percent
                emitter.fraction(start + (end - start) * Double(done) / Double(total))
            }
        }
    }

    private static func memoryString() -> String {
        ByteCountFormatter.string(fromByteCount: Int64(os_proc_available_memory()), countStyle: .memory)
    }

    private static func freeDiskString() -> String {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let free = (try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage ?? 0
        return ByteCountFormatter.string(fromByteCount: free, countStyle: .file)
    }

    /// Deixa passar só quando o percentual sobe.
    private final class PercentGate: @unchecked Sendable {
        private let lock = NSLock()
        private var value = -1
        func advance(to percent: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard percent > value else { return false }
            value = percent
            return true
        }
    }

    private static func download(_ url: URL, into directory: URL, emitter: SignEmitter) async throws -> URL {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 600)
        req.setValue("XSign/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        let (temp, response) = try await URLSession.shared.download(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: temp)
            throw Failure(step: .extract, message: L.tr("signlog.error.http", http.statusCode))
        }
        let dest = directory.appendingPathComponent("source.ipa")
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: temp, to: dest)
        emitter.fraction(0.20)
        return dest
    }

    private static func findAppBundle(in unzipDir: URL) -> URL? {
        let payload = unzipDir.appendingPathComponent("Payload", isDirectory: true)
        let items = (try? FileManager.default.contentsOfDirectory(at: payload, includingPropertiesForKeys: nil)) ?? []
        return items.first(where: { $0.pathExtension.lowercased() == "app" })
    }

    private static func fileSize(of url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
    }

    private static func sizeString(of url: URL) -> String {
        ByteCountFormatter.string(fromByteCount: fileSize(of: url), countStyle: .file)
    }

    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteOutOfSpaceError {
            return L.tr("signlog.local.error.space")
        }
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(ENOSPC) {
            return L.tr("signlog.local.error.space")
        }
        return error.localizedDescription
    }

    private static func notifyFailureIfInBackground(_ message: String, name: String) async {
        let active = await MainActor.run { UIApplication.shared.applicationState == .active }
        if !active { SignNotifier.notifyFailed(name: name, message: message) }
    }
}
