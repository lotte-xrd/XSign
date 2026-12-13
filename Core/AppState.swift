import SwiftUI
import UIKit
import Combine
import ZIPFoundation

/// Informações de nova versão retornadas pelo servidor ou GitHub.
struct AppUpdateInfo: Identifiable, Codable, Equatable {
    var id: String { "\(version)-\(build ?? "1")" }
    let version: String
    let build: String?
    let ipaUrl: String?
    let installUrl: String?
    let notes: String?
}

/// Aviso simples (título + mensagem) do resultado de uma importação.
struct ImportNotice: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let message: String
}

/// Arquivos de certificado que abrem a tela de importação já carregados.
struct CertificateImportRequest: Identifiable, Equatable {
    let id = UUID()
    let urls: [URL]
}

/// Estado central do app: dados reais persistidos, serviços e preferências.
@MainActor
final class AppState: ObservableObject {
    @Published var selectedTab: AppTab = .apps

    /// Origem do XSign que já vem pronto na lista de Apps.
    static let officialOrigin = "XSign Official"

    /// Versão (CFBundleShortVersionString) do XSign instalado.
    static var bundleShortVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }

    static var builtInXSignApp: SourceApp { builtInXSignApp(version: bundleShortVersion) }

    /// XSign oficial da Loja; `version` é a do link "latest" quando já conhecida.
    static func builtInXSignApp(version: String) -> SourceApp {
        SourceApp(
            name: "XSign",
            bundleID: "com.xsign.app",
            developer: "Lotte",
            subtitle: L.tr("store.xsign.subtitle"),
            category: "Utilities",
            iconURL: nil,
            sourceID: nil,
            sourceName: "XSign Official",
            versions: [
                AppVersion(
                    version: version,
                    downloadURL: URL(string: "https://github.com/lotte-xrd/XSign/releases/download/latest/XSign-unsigned.ipa")!,
                    size: nil,
                    date: Date(),
                    notes: L.tr("store.xsign.notes")
                )
            ]
        )
    }

    @Published var sources: [Source] = []
    @Published var sourceApps: [SourceApp] = [AppState.builtInXSignApp]
    @Published var apps: [AppItem] = []
    @Published var certificates: [Certificate] = []
    @Published var settings = Settings.load()

    @Published var downloads = DownloadManager()
    @Published var lastImportMessage: String?
    /// Aviso do resultado de um arquivo aberto de fora (Arquivos, Safari, "Abrir com").
    @Published var importNotice: ImportNotice?
    /// Arquivos de certificado que precisam da tela de importação (senha ou arquivo faltando).
    @Published var certificateImportRequest: CertificateImportRequest?
    /// Perfil com que este XSign foi instalado (`embedded.mobileprovision`).
    @Published var installedProfileUUID: String?

    // Estado da Splash de abertura (1), HUD de carregamento (2) e Auto-Update OTA
    @Published var isBootstrapping: Bool = true
    @Published var bootProgress: Double = 0.22
    @Published var bootStatusText: String = L.tr("loading.boot.certs")
    @Published var activeHUDTitle: String? = nil
    @Published var availableUpdate: AppUpdateInfo? = nil
    @Published var selfUpdateTarget: AppItem? = nil
    /// Aviso de certificado revogado pela Apple (mostrado uma vez por revogação).
    @Published var revocationAlert: String? = nil

    /// Versão publicada no link "latest" (vem da checagem de atualização).
    private var latestRemoteVersion: String?

    /// Versão que o XSign oficial baixa hoje: a do "latest" ou, sem rede, a instalada.
    var latestXSignVersion: String { latestRemoteVersion ?? currentAppVersion }

    let sourceService = SourceService()
    let certificateService = CertificateService()
    let installService: InstallService = OTAInstallService()
    /// No iPhone quando dá; no servidor para certificados sem .p12 no aparelho.
    let signingService: SigningService = HybridSigningService()
    /// Compra de certificado dentro do app (Features/CertShop).
    let certShop: CertShopController

    private var downloadsCancellable: AnyCancellable?
    private var languageCancellable: AnyCancellable?
    private var heartbeatTask: Task<Void, Never>?

    var currentCertificate: Certificate? {
        certificates.first(where: { $0.inUse }) ?? certificates.first
    }

    init() {
        certShop = CertShopController()
        downloadsCancellable = downloads.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        languageCancellable = LocalizationManager.shared.$code.sink { [weak self] _ in
            Task { @MainActor in
                self?.ensureBuiltInXSign()
            }
        }
        downloads.notificationsEnabled = { [weak self] in
            self?.settings.notifyDownloads ?? true
        }
        downloads.onDownloadFinished = { [weak self] task, fileURL in
            guard let self else { return }
            Task { @MainActor in
                if self.settings.autoImportDownloads {
                    _ = try? self.importIPA(
                        from: fileURL,
                        origin: task.sourceName ?? task.url.host,
                        downloadURL: task.url,
                        fallbackIconURL: task.iconURL,
                        deleteSourceFile: self.settings.deleteAfterImport
                    )
                }
            }
        }
        certShop.attach(self)
    }

    // MARK: - Ciclo de vida

    func bootstrap() async {
        guard isBootstrapping else { return }
        Paths.ensure()
        _ = KeychainHelper.deviceID // garante o UUID fixo do aparelho no Keychain

        bootProgress = 0.28
        bootStatusText = L.tr("loading.boot.certs")

        apps = await Store.shared.load([AppItem].self, from: "apps")
        certificates = await Store.shared.load([Certificate].self, from: "certificates")
        sources = await Store.shared.load([Source].self, from: "sources")
        sourceApps = await Store.shared.load([SourceApp].self, from: "sourceAppsCache")
        ensureBuiltInXSign()

        // Reconhece o certificado com que este XSign foi instalado (também quando
        // já havia outros certificados de uma instalação anterior).
        syncInstalledCertificate()

        // Atualiza status de validade dos certificados carregados
        for i in certificates.indices {
            certificates[i].status = certificateService.status(expiresAt: certificates[i].expiresAt)
        }

        // Na primeira abertura, já deixa o próprio XSign importado em Apps vinculado ao certificado instalado
        if !UserDefaults.standard.bool(forKey: "xsign.seededOwnApp") {
            UserDefaults.standard.set(true, forKey: "xsign.seededOwnApp")
            let releaseURL = URL(string: "https://github.com/lotte-xrd/XSign/releases/download/latest/XSign-unsigned.ipa")
            let activeCert = currentCertificate
            let ownUnsigned = AppItem(
                name: "XSign",
                bundleID: Bundle.main.bundleIdentifier ?? "com.xsign.app",
                version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0",
                iconPath: nil,
                iconURL: nil,
                filePath: "",
                downloadURL: releaseURL,
                size: 0,
                state: .unsigned,
                certificateID: activeCert?.id,
                certificateName: activeCert?.nickname,
                origin: Self.officialOrigin
            )
            if !apps.contains(where: { $0.name == "XSign" && $0.state == .unsigned }) {
                apps.insert(ownUnsigned, at: 0)
            }
            if let cert = activeCert, !apps.contains(where: { $0.name == "XSign" && $0.state == .signed }) {
                let ownSigned = AppItem(
                    name: "XSign",
                    bundleID: Bundle.main.bundleIdentifier ?? "com.xsign.app",
                    version: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0",
                    iconPath: nil,
                    iconURL: nil,
                    filePath: "",
                    downloadURL: releaseURL,
                    size: 0,
                    state: .signed,
                    certificateID: cert.id,
                    certificateName: cert.nickname,
                    signedAt: Date(),
                    origin: Self.officialOrigin
                )
                apps.append(ownSigned)
            }
            persist()
        }
        // O rótulo de versão foi gravado na primeira abertura; acerta para a versão atual.
        refreshOfficialXSignEntries()

        try? await Task.sleep(nanoseconds: 350_000_000)
        bootProgress = 0.72
        bootStatusText = L.tr("loading.boot.sources")

        try? await Task.sleep(nanoseconds: 350_000_000)
        bootProgress = 1.0
        bootStatusText = L.tr("loading.boot.ready")

        try? await Task.sleep(nanoseconds: 220_000_000)
        withAnimation(.easeInOut(duration: 0.35)) {
            isBootstrapping = false
        }

        startHeartbeatLoop()
        importFinishedBackgroundSigns()
        resumePendingInstallIfNeeded()
        certShop.resume()
        Task { _ = await checkForAppUpdate(manual: false) }
        Task { await refreshAppleRevocation(force: false) }

        // Atualiza todas as fontes cadastradas em segundo plano
        if !sources.isEmpty {
            await refreshAllSources()
        }
    }

    // MARK: - Auto-Update OTA (Sem App Store)

    var currentAppVersion: String {
        Self.bundleShortVersion
    }

    var currentAppBuild: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
    }

    @discardableResult
    func checkForAppUpdate(manual: Bool = false) async -> Bool {
        if manual {
            withAnimation(.easeInOut(duration: 0.2)) {
                activeHUDTitle = L.tr("loading.hud.checkingUpdate")
            }
        }
        defer {
            if manual {
                withAnimation(.easeInOut(duration: 0.2)) {
                    activeHUDTitle = nil
                }
            }
        }

        let base = settings.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        let ts = Int(Date().timeIntervalSince1970)
        var candidates: [URL] = []
        if let serverVersionURL = URL(string: "\(base)/api/xsign/version?t=\(ts)") {
            candidates.append(serverVersionURL)
        }
        if let ghVersionURL = URL(string: "https://raw.githubusercontent.com/lotte-xrd/XSign/main/version.json?t=\(ts)") {
            candidates.append(ghVersionURL)
        }

        for url in candidates {
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 10)
            req.setValue("XSign/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
            req.setValue(KeychainHelper.deviceID, forHTTPHeaderField: "X-XSign-Device")
            if let cert = currentCertificate {
                req.setValue(cert.teamID, forHTTPHeaderField: "X-XSign-TeamID")
                if let appID = cert.appID {
                    req.setValue(appID, forHTTPHeaderField: "X-XSign-AppID")
                }
            }
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let info = try? JSONDecoder().decode(AppUpdateInfo.self, from: data) else {
                continue
            }

            let remoteVersion = info.version.trimmingCharacters(in: .whitespacesAndNewlines)
            if !remoteVersion.isEmpty, remoteVersion != latestRemoteVersion {
                latestRemoteVersion = remoteVersion
                ensureBuiltInXSign()
                refreshOfficialXSignEntries()
            }

            if Self.isNewerVersion(
                remoteVersion: info.version,
                remoteBuild: info.build,
                localVersion: currentAppVersion,
                localBuild: currentAppBuild
            ) {
                availableUpdate = info
                return true
            }
            return false
        }
        return false
    }

    func triggerSelfUpdate(_ info: AppUpdateInfo) {
        availableUpdate = nil
        // 1) Se o servidor já devolveu um link OTA itms-services:// pré-assinado com o mesmo certificado
        if let directOTA = info.installUrl, !directOTA.isEmpty {
            Task {
                try? await openInstall(directOTA, bundleID: Bundle.main.bundleIdentifier)
            }
            return
        }

        // 2) Assina o novo .ipa automaticamente no servidor usando o certificado ativo do usuário e instala via OTA por cima!
        let ipaURLString = info.ipaUrl ?? "https://github.com/lotte-xrd/XSign/releases/download/latest/XSign-unsigned.ipa"
        guard let remoteURL = URL(string: ipaURLString) else { return }

        let target = AppItem(
            name: "XSign",
            bundleID: Bundle.main.bundleIdentifier ?? "com.xsign.app",
            version: info.version,
            iconPath: nil,
            iconURL: nil,
            filePath: "",
            downloadURL: remoteURL,
            size: 0,
            state: .unsigned,
            certificateID: currentCertificate?.id,
            certificateName: currentCertificate?.nickname,
            origin: "XSign Auto-Update"
        )
        selfUpdateTarget = target
    }

    // MARK: - Fechar o app para a atualização entrar

    /// O iOS só troca o XSign por uma versão nova com o app fechado. Quando o
    /// link aberto instala o próprio XSign, o app fecha sozinho assim que a
    /// pessoa responde ao pedido de instalação do iOS.
    private var exitArmedForUpdate = false

    /// Instalação que ficou para quando o app voltar para a tela (o iOS não
    /// abre o pedido de instalação com o app em segundo plano).
    private var pendingInstall: (url: String, bundleID: String?)?

    /// Abre um link itms-services://; se for o próprio XSign, prepara o fechamento.
    func openInstall(_ installURL: String, bundleID: String?) async throws {
        guard UIApplication.shared.applicationState == .active else {
            pendingInstall = (installURL, bundleID)
            return
        }
        let isSelf = bundleID != nil && bundleID == Bundle.main.bundleIdentifier
        if isSelf { exitArmedForUpdate = true }
        do {
            try await installService.openInstallURL(installURL)
        } catch {
            if isSelf { exitArmedForUpdate = false }
            throw error
        }
    }

    /// Ao voltar para a tela: instala o que ficou pendente ou o que veio de uma
    /// notificação tocada.
    func resumePendingInstallIfNeeded() {
        if let tapped = PendingNotificationAction.takeInstall() {
            pendingInstall = tapped
        }
        guard let next = pendingInstall, UIApplication.shared.applicationState == .active else { return }
        pendingInstall = nil
        Task { try? await openInstall(next.url, bundleID: next.bundleID) }
    }

    /// Chamado quando a cena volta a ficar ativa (o pedido de instalação sumiu)
    /// ou vai para o segundo plano.
    func closeForUpdateIfArmed(immediately: Bool) {
        guard exitArmedForUpdate else { return }
        exitArmedForUpdate = false
        if immediately {
            exit(0)
        }
        withAnimation(.easeInOut(duration: 0.2)) {
            activeHUDTitle = L.tr("update.closing")
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            // Vai para a tela inicial, como o botão de início, e encerra o processo.
            UIApplication.shared.perform(#selector(NSXPCConnection.suspend))
            try? await Task.sleep(nanoseconds: 500_000_000)
            exit(0)
        }
    }

    // MARK: - Instalar um app assinado (renova o link vencido sozinho)

    /// Instala um app da aba Assinados. Se o link do servidor venceu (24 h) ou
    /// sumiu, assina de novo com as mesmas opções e instala, sem pedir nada.
    func installSigned(_ item: AppItem) async throws {
        if let url = item.installURL, !url.isEmpty, await installLinkIsAlive(item) {
            try await openInstall(url, bundleID: item.bundleID)
            return
        }
        try await renewAndInstall(item)
    }

    private func installLinkIsAlive(_ item: AppItem) async -> Bool {
        // Assinado no iPhone: vale enquanto o arquivo estiver no aparelho.
        if let url = item.installURL, LocalInstall.isLocal(url) { return LocalInstall.fileExists(url) }
        if let expiresAt = item.expiresAt, expiresAt.timeIntervalSinceNow < 120 { return false }
        guard let manifest = Self.manifestURL(fromInstallURL: item.installURL) else { return true }
        var request = URLRequest(url: manifest, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("XSign/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else {
            return true // sem rede: tenta o link mesmo assim
        }
        return (200...299).contains(http.statusCode)
    }

    private static func manifestURL(fromInstallURL installURL: String?) -> URL? {
        guard let installURL,
              let components = URLComponents(string: installURL),
              let raw = components.queryItems?.first(where: { $0.name == "url" })?.value else { return nil }
        return URL(string: raw)
    }

    /// De onde reassinar um item: o .ipa original no aparelho ou o link de origem.
    func signingInput(for item: AppItem) -> AppItem {
        guard item.state == .signed else { return item }
        var input = item
        if let source = item.sourcePath, !source.isEmpty,
           FileManager.default.fileExists(atPath: Paths.resolve(source).path) {
            input.filePath = source
        } else {
            input.filePath = ""
        }
        input.downloadURL = item.sourceURL ?? item.downloadURL
        return input
    }

    private func renewAndInstall(_ item: AppItem) async throws {
        let input = signingInput(for: item)
        guard !input.filePath.isEmpty || input.downloadURL != nil else {
            throw Self.appError(L.tr("renew.noSource"))
        }
        guard let certificate = certificates.first(where: { $0.id == item.certificateID }) ?? currentCertificate else {
            throw Self.appError(L.tr("sign.noCert"))
        }
        let options = item.signOptions ?? SignOptions(name: item.name, bundleID: item.bundleID, version: item.version)

        withAnimation(.easeInOut(duration: 0.2)) { activeHUDTitle = L.tr("renew.hud") }
        var last: SignProgress?
        for await update in signingService.sign(app: input, certificate: certificate, options: options) {
            last = update
        }
        withAnimation(.easeInOut(duration: 0.2)) { activeHUDTitle = nil }

        guard let done = last, done.finished, let installURL = done.installURL else {
            throw Self.appError(last?.error ?? L.tr("renew.failed"))
        }
        if let i = apps.firstIndex(where: { $0.id == item.id }) {
            apps[i].installURL = done.installURL
            apps[i].signedDownloadURL = done.downloadURL
            apps[i].shareURL = done.shareURL
            apps[i].expiresAt = done.expiresAt
            apps[i].filePath = done.outputPath ?? apps[i].filePath
            apps[i].signedAt = Date()
            persist()
        }
        try await openInstall(installURL, bundleID: done.finalBundleID ?? item.bundleID)
    }

    private static func appError(_ message: String) -> NSError {
        NSError(domain: "XSign", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    // MARK: - Assinaturas que terminaram com o app fechado

    /// O iOS pode encerrar o XSign enquanto o servidor assina. A resposta fica
    /// salva em disco e o app entra na aba Assinados na próxima abertura.
    func importFinishedBackgroundSigns() {
        for job in PendingSignStore.takeFinished() {
            guard let data = job.resultData,
                  let decoded = try? JSONDecoder().decode(RemoteSigningService.RemoteSignResponse.self, from: data)
            else { continue }
            registerBackgroundResult(decoded, job: job)
        }
        Task { await resumeServerSignJobs() }
    }

    /// Envios em partes que o iOS interrompeu fechando o app: as partes já na
    /// fila continuam subindo e o servidor assina sozinho. Aqui o resultado é
    /// buscado no servidor e o app entra na aba Assinados.
    private func resumeServerSignJobs() async {
        for job in PendingSignStore.serverJobsToResume() {
            guard let jobID = job.serverJobID, let base = job.serverBase else { continue }
            let state = await RemoteSigningService.fetchJobState(base: base, jobID: jobID)
            switch state {
            case .done(let decoded):
                // Pode já ter sido registrado por outra ativação do app.
                guard PendingSignStore.load(job.jobID) != nil else { continue }
                PendingSignStore.remove(job.jobID)
                registerBackgroundResult(decoded, job: job)
            case .gone:
                PendingSignStore.remove(job.jobID)
            case .pending:
                continue
            }
        }
    }

    private func registerBackgroundResult(_ decoded: RemoteSigningService.RemoteSignResponse, job: PendingSignJob) {
        guard let certificate = certificates.first(where: { $0.id == job.certificateID }) ?? currentCertificate else { return }
        var progress = SignProgress(steps: [], fraction: 1)
        progress.finished = true
        progress.outputPath = decoded.downloadUrl
        progress.installURL = decoded.installUrl
        progress.downloadURL = decoded.downloadUrl
        progress.shareURL = decoded.shareUrl
        progress.finalName = decoded.appName
        progress.finalBundleID = decoded.bundleIdentifier
        progress.finalVersion = decoded.bundleVersion
        progress.fileSize = decoded.fileSize
        progress.expiresAt = decoded.expiresAt.flatMap(RemoteSigningService.parseServerDate)
        registerSigned(original: job.app, certificate: certificate, options: job.options, progress: progress)
    }

    // MARK: - Revogação pela Apple (OCSP)

    /// Consulta a Apple (pelo servidor) e avisa uma vez quando um certificado
    /// aparece revogado. Só informa: a assinatura continua liberada.
    func refreshAppleRevocation(force: Bool) async {
        let base = settings.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        var newlyRevoked: [String] = []
        for cert in certificates {
            if !force, let last = cert.appleCheckedAt, Date().timeIntervalSince(last) < 6 * 60 * 60 { continue }
            guard let result = await certificateService.appleRevocationStatus(for: cert, serverBase: base),
                  let i = certificates.firstIndex(where: { $0.id == cert.id }) else { continue }
            let wasRevoked = certificates[i].isRevokedByApple
            certificates[i].appleStatus = result.status
            certificates[i].appleRevokedAt = result.revokedAt
            certificates[i].appleCheckedAt = Date()
            if result.status == "revoked" && !wasRevoked {
                let since = result.revokedAt?.formatted(date: .abbreviated, time: .omitted)
                newlyRevoked.append(since.map { "\(cert.nickname) (\($0))" } ?? cert.nickname)
            }
        }
        persist()
        if !newlyRevoked.isEmpty {
            revocationAlert = L.tr("revoked.alert.body", newlyRevoked.joined(separator: ", "))
        }
    }

    private static func isNewerVersion(remoteVersion: String, remoteBuild: String?, localVersion: String, localBuild: String) -> Bool {
        let rParts = remoteVersion.split(separator: ".").compactMap { Int($0) }
        let lParts = localVersion.split(separator: ".").compactMap { Int($0) }
        let count = max(rParts.count, lParts.count)
        for i in 0..<count {
            let r = i < rParts.count ? rParts[i] : 0
            let l = i < lParts.count ? lParts[i] : 0
            if r > l { return true }
            if r < l { return false }
        }
        if let rb = remoteBuild.flatMap({ Int($0) }), let lb = Int(localBuild), rb > lb {
            return true
        }
        return false
    }

    // MARK: - Heartbeat de instalações ativas (/count no servidor)

    func startHeartbeatLoop() {
        heartbeatTask?.cancel()
        heartbeatTask = Task {
            while !Task.isCancelled {
                await sendHeartbeat(state: "active")
                try? await Task.sleep(nanoseconds: 60_000_000_000) // a cada 60s
            }
        }
    }

    func sendHeartbeat(state: String) async {
        let base = settings.serverURL.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        guard let url = URL(string: "\(base)/api/xsign/heartbeat") else { return }

        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("XSign/1.0 (iOS)", forHTTPHeaderField: "User-Agent")
        req.setValue(KeychainHelper.deviceID, forHTTPHeaderField: "X-XSign-Device")

        let payload: [String: String] = [
            "deviceId": KeychainHelper.deviceID,
            "model": UIDevice.current.model,
            "iosVersion": UIDevice.current.systemVersion,
            "appVersion": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0",
            "locale": Locale.current.identifier,
            "state": state
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        _ = try? await URLSession.shared.data(for: req)
    }

    func persist() {
        let currentApps = apps
        let currentCerts = certificates
        let currentSources = sources
        let currentSourceApps = sourceApps
        Task {
            await Store.shared.save(currentApps, to: "apps")
            await Store.shared.save(currentCerts, to: "certificates")
            await Store.shared.save(currentSources, to: "sources")
            await Store.shared.save(currentSourceApps, to: "sourceAppsCache")
        }
    }

    // MARK: - Deep links (xsign:// e abertura direta de arquivos .ipa / .p12 / .mobileprovision / .zip)

    func handle(url: URL) {
        if url.isFileURL {
            Task {
                do {
                    if let message = try await importResourcesWithHUD(urls: [url]), certificateImportRequest == nil {
                        importNotice = ImportNotice(title: L.tr("import.done.title"), message: message)
                    }
                } catch {
                    importNotice = ImportNotice(title: L.tr("import.failed.title"), message: error.localizedDescription)
                }
            }
            return
        }
        // Volta da página que descobre o UDID: xsign://udid?session=…&value=…
        if url.scheme == "xsign", url.host == "udid" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            certShop.receiveUDIDLink(
                session: items.first(where: { $0.name == "session" })?.value,
                value: items.first(where: { $0.name == "value" })?.value
            )
            return
        }
        guard url.scheme == "xsign",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let target = comps.queryItems?.first(where: { $0.name == "url" })?.value,
              let inner = URL(string: target) else { return }
        switch url.host {
        case "add", "source":
            selectedTab = .store
            pendingSourceURL = inner
        case "download":
            selectedTab = .downloads
            downloads.start(name: inner.lastPathComponent, url: inner)
        default:
            break
        }
    }

    /// URL de fonte vinda de um link, para a tela "Adicionar fontes" pré-preencher.
    @Published var pendingSourceURL: URL?

    // MARK: - Fontes (Repositórios)

    func addSource(url: URL) async throws {
        let existing = sources.first(where: { $0.url.absoluteString.lowercased() == url.absoluteString.lowercased() })
        let result = try await sourceService.fetch(url: url, existingID: existing?.id)
        var source = result.source
        if let idx = sources.firstIndex(where: { $0.id == source.id }) {
            source.order = sources[idx].order
            sources[idx] = source
        } else {
            source.order = sources.count
            sources.append(source)
        }
        sourceApps.removeAll { $0.sourceID == source.id }
        sourceApps.append(contentsOf: result.apps)
        ensureBuiltInXSign()
        persist()
    }

    func refreshAllSources() async {
        for source in sources {
            try? await addSource(url: source.url)
        }
        ensureBuiltInXSign()
    }

    func removeSource(_ source: Source) {
        sources.removeAll { $0.id == source.id }
        sourceApps.removeAll { $0.sourceID == source.id }
        ensureBuiltInXSign()
        persist()
    }

    private func ensureBuiltInXSign() {
        let builtIn = AppState.builtInXSignApp(version: latestXSignVersion)
        sourceApps.removeAll { $0.bundleID == builtIn.bundleID && $0.sourceID == nil }
        sourceApps.insert(builtIn, at: 0)
    }

    /// Item do XSign que vem pronto na lista de Apps e ainda não tem arquivo
    /// próprio: só aponta para o link "latest" do GitHub.
    func isOfficialPlaceholder(_ item: AppItem) -> Bool {
        item.origin == Self.officialOrigin
            && item.filePath.isEmpty
            && (item.installURL ?? "").isEmpty
    }

    /// Mantém o rótulo de versão desses itens igual à realidade: o não assinado
    /// mostra a versão que o link "latest" baixa; o assinado, a instalada.
    private func refreshOfficialXSignEntries() {
        var changed = false
        for i in apps.indices where isOfficialPlaceholder(apps[i]) {
            let version = apps[i].state == .signed ? currentAppVersion : latestXSignVersion
            if apps[i].version != version {
                apps[i].version = version
                changed = true
            }
        }
        if changed { persist() }
    }

    // MARK: - Importador Universal de Recursos (.ipa, .zip, .p12, .mobileprovision, .deb, .dylib, .json)

    @discardableResult
    func importResourcesWithHUD(urls: [URL]) async throws -> String? {
        guard !urls.isEmpty else { return nil }
        var firstExt = urls.first?.pathExtension.lowercased() ?? ""
        if firstExt != "ipa", let first = urls.first, Self.looksLikeIPA(first) { firstExt = "ipa" }
        let hudLabel: String
        switch firstExt {
        case "ipa":
            hudLabel = L.tr("loading.hud.importingIPA")
        case "zip", "p12", "pfx", "mobileprovision", "provisionprofile":
            hudLabel = L.tr("loading.hud.importingCert")
        default:
            hudLabel = L.tr("loading.hud.importingResource")
        }

        withAnimation(.easeInOut(duration: 0.2)) {
            activeHUDTitle = hudLabel
        }
        defer {
            withAnimation(.easeInOut(duration: 0.2)) {
                activeHUDTitle = nil
            }
        }

        try? await Task.sleep(nanoseconds: 450_000_000)
        // Arquivos de certificado escolhidos juntos (.p12 + .mobileprovision + .txt)
        // são lidos juntos, para achar o par e a senha.
        // Um .zip com Payload/*.app dentro é uma IPA renomeada, não certificado.
        let certificateURLs = urls.filter {
            Self.certificateExtensions.contains($0.pathExtension.lowercased()) && !Self.looksLikeIPA($0)
        }
        var lastMsg: String?
        for u in urls where !certificateURLs.contains(u) {
            lastMsg = try importResource(url: u)
        }
        if !certificateURLs.isEmpty {
            lastMsg = try importCertificateResources(urls: certificateURLs)
        }
        return lastMsg
    }

    static let certificateExtensions: Set<String> = ["zip", "p12", "pfx", "mobileprovision", "provisionprofile"]

    /// Arquivo que é uma IPA pelo conteúdo (zip com Payload/Algo.app), seja qual
    /// for o nome: .zip, ou "app.ipa 3", que é como o Safari salva um download
    /// repetido. Só lê 4 bytes e o índice do zip, então é rápido.
    static func looksLikeIPA(_ url: URL) -> Bool {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        let magic = handle.readData(ofLength: 4)
        try? handle.close()
        guard magic == Data([0x50, 0x4B, 0x03, 0x04]),
              let archive = try? Archive(url: url, accessMode: .read) else { return false }
        for entry in archive {
            let parts = entry.path.split(separator: "/")
            if parts.count >= 2, parts[0] == "Payload", parts[1].lowercased().hasSuffix(".app") { return true }
        }
        return false
    }

    @discardableResult
    func importResource(url: URL) throws -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        var ext = url.pathExtension.lowercased()
        if ext != "ipa", Self.looksLikeIPA(url) { ext = "ipa" }
        switch ext {
        case "ipa":
            let item = try importIPA(from: url, origin: "Arquivos", downloadURL: nil, fallbackIconURL: nil, deleteSourceFile: false)
            selectedTab = .apps
            return "App importado: \(item.name)"

        case "zip", "p12", "pfx", "mobileprovision", "provisionprofile":
            return try importCertificateResources(urls: [url])

        case "deb", "dylib":
            Paths.ensure()
            let dest = Paths.tweaks.appendingPathComponent(url.lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: url, to: dest)
            return "Tweak importado: \(url.lastPathComponent)"

        case "json", "txt":
            let content = try String(contentsOf: url, encoding: .utf8)
            let candidateURLs = content
                .components(separatedBy: .newlines)
                .compactMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                .filter { $0.scheme == "http" || $0.scheme == "https" }
            if !candidateURLs.isEmpty {
                Task {
                    for u in candidateURLs { try? await addSource(url: u) }
                }
                return "\(candidateURLs.count) fonte(s) adicionada(s)"
            }
            if let result = try? Data(contentsOf: url) {
                let tempURL = Paths.sourceCache.appendingPathComponent(url.lastPathComponent)
                try? result.write(to: tempURL)
            }
            return "Arquivo de fontes processado"

        default:
            let dest = Paths.downloads.appendingPathComponent(url.lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: url, to: dest)
            return "Arquivo salvo em Downloads"
        }
    }

    @discardableResult
    func importIPA(
        from sourceURL: URL,
        origin: String?,
        downloadURL: URL?,
        fallbackIconURL: URL? = nil,
        deleteSourceFile: Bool = false
    ) throws -> AppItem {
        Paths.ensure()
        let appID = UUID()
        // "app.ipa", "app.zip", "app.ipa 3" (download repetido do Safari) → "app.ipa"
        let baseName = sourceURL.lastPathComponent.replacingOccurrences(
            of: #"\.(ipa|zip)( \d+)?$"#, with: "", options: [.regularExpression, .caseInsensitive])
        let fileName = "\(baseName).ipa"
        let destURL = Paths.unsigned.appendingPathComponent("\(appID.uuidString)-\(fileName)")

        if sourceURL.standardizedFileURL != destURL.standardizedFileURL {
            try? FileManager.default.removeItem(at: destURL)
            try FileManager.default.copyItem(at: sourceURL, to: destURL)
            if deleteSourceFile {
                try? FileManager.default.removeItem(at: sourceURL)
            }
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: destURL.path)[.size] as? Int64) ?? 0
        let metadata = try? IPAPackageReader.read(ipaURL: destURL)

        var savedIconPath: String? = nil
        if let iconData = metadata?.iconData {
            let iconURL = Paths.icons.appendingPathComponent("\(appID.uuidString).png")
            if (try? iconData.write(to: iconURL, options: .atomic)) != nil {
                savedIconPath = Paths.relative(iconURL)
            }
        }

        let item = AppItem(
            id: appID,
            name: metadata?.name ?? sourceURL.deletingPathExtension().lastPathComponent,
            bundleID: metadata?.bundleID ?? "com.imported.app",
            version: metadata?.version ?? "1.0",
            iconPath: savedIconPath,
            iconURL: fallbackIconURL,
            filePath: Paths.relative(destURL),
            downloadURL: downloadURL,
            size: fileSize,
            state: .unsigned,
            origin: origin
        )

        apps.insert(item, at: 0)
        persist()
        return item
    }

    // MARK: - Certificados

    /// Reconhece o certificado com que este XSign foi instalado. Antes isso só
    /// acontecia com a lista vazia, então quem reinstalava o XSign com o próprio
    /// certificado continuava vendo só os certificados antigos.
    func syncInstalledCertificate() {
        // Preenche o UUID do perfil nos certificados salvos antes da 1.4.3.
        var migrated = false
        for index in certificates.indices where certificates[index].profileUUID == nil {
            if let uuid = certificateService.profileUUID(of: certificates[index]) {
                certificates[index].profileUUID = uuid
                migrated = true
            }
        }
        defer { if migrated { persist() } }

        guard var installed = certificateService.installedCertificate() else { return }
        installedProfileUUID = installed.profile.uuid
        let handledKey = "xsign.installedCertificate.handled"
        let defaults = UserDefaults.standard

        if let index = certificates.firstIndex(where: { cert in
            if let uuid = installed.profile.uuid { return cert.profileUUID == uuid }
            return (try? Data(contentsOf: Paths.resolve(cert.profilePath))) == installed.profileData
        }) {
            // Já está na lista. Se estava só "vinculado ao servidor" e o .p12 veio
            // embutido nesta instalação, completa com o .p12.
            if certificates[index].isServerLinked {
                certificateService.loadBundledP12(into: &installed)
                if installed.p12Data != nil,
                   let upgraded = try? certificateService.saveInstalledCertificate(installed, makeActive: certificates[index].inUse) {
                    replaceCertificate(at: index, with: upgraded)
                    migrated = true
                }
            }
            defaults.set(installed.key, forKey: handledKey)
            return
        }

        // Se o usuário apagou de propósito este mesmo certificado, não traz de volta
        // (a não ser que a lista tenha ficado vazia).
        if defaults.string(forKey: handledKey) == installed.key, !certificates.isEmpty { return }
        certificateService.loadBundledP12(into: &installed)
        guard let cert = try? certificateService.saveInstalledCertificate(installed, makeActive: true) else { return }
        for index in certificates.indices { certificates[index].inUse = false }
        certificates.insert(cert, at: 0)
        defaults.set(installed.key, forKey: handledKey)
        migrated = true
    }

    /// Este é o certificado com que o XSign foi instalado?
    func isInstalledCertificate(_ cert: Certificate) -> Bool {
        guard let uuid = installedProfileUUID else { return false }
        return cert.profileUUID == uuid
    }

    /// Importa o que foi encontrado nos arquivos e adiciona à lista (sem duplicar).
    @discardableResult
    func importCertificate(candidate: CertificateService.CertificateCandidate, password: String? = nil,
                           nickname: String? = nil) throws -> Certificate {
        let makeActive = !certificates.contains(where: { $0.inUse })
        let cert = try certificateService.importCandidate(candidate, password: password, nickname: nickname, makeActive: makeActive)
        return addCertificate(cert)
    }

    /// Adiciona um certificado. O mesmo perfil importado de novo substitui o antigo
    /// (mantendo o uso e os apps vinculados) em vez de aparecer duas vezes.
    @discardableResult
    func addCertificate(_ cert: Certificate) -> Certificate {
        let stored: Certificate
        if let uuid = cert.profileUUID, let index = certificates.firstIndex(where: { $0.profileUUID == uuid }) {
            stored = replaceCertificate(at: index, with: cert)
        } else {
            if cert.inUse {
                for index in certificates.indices { certificates[index].inUse = false }
            }
            certificates.append(cert)
            stored = cert
        }
        persist()
        return stored
    }

    @discardableResult
    private func replaceCertificate(at index: Int, with cert: Certificate) -> Certificate {
        let old = certificates[index]
        var updated = cert
        updated.id = old.id
        updated.inUse = old.inUse || cert.inUse
        if cert.inUse {
            for other in certificates.indices where other != index { certificates[other].inUse = false }
        }
        if old.p12Path != cert.p12Path { certificateService.removeFiles(of: old) }
        certificates[index] = updated
        return updated
    }

    /// .zip, .p12 e .mobileprovision abertos de fora ou pela aba Arquivos. Quando
    /// falta a senha ou o outro arquivo, abre a tela de importação com o que chegou.
    private func importCertificateResources(urls incoming: [URL]) throws -> String {
        Paths.ensure()
        let fm = FileManager.default
        // .p12 e .mobileprovision soltos podem chegar um de cada vez ("Abrir com…"):
        // ficam guardados aqui até o par ficar completo.
        let staging = Paths.certs.appendingPathComponent("Staged", isDirectory: true)
        try? fm.createDirectory(at: staging, withIntermediateDirectories: true)
        let zipFolder = fm.temporaryDirectory.appendingPathComponent("cert-import-\(UUID().uuidString)", isDirectory: true)

        var zips: [URL] = []
        var stagedLoose = false
        var addedNow = Set<String>()
        for url in incoming {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let ext = url.pathExtension.lowercased()
            if ext == "zip" {
                try fm.createDirectory(at: zipFolder, withIntermediateDirectories: true)
                let copy = zipFolder.appendingPathComponent(url.lastPathComponent)
                try? fm.removeItem(at: copy)
                try fm.copyItem(at: url, to: copy)
                zips.append(copy)
            } else {
                // Um .p12 novo troca o .p12 guardado antes; um perfil novo troca o perfil.
                let isP12 = ext == "p12" || ext == "pfx"
                let existing = (try? fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)) ?? []
                for file in existing where !addedNow.contains(file.lastPathComponent)
                    && ["p12", "pfx"].contains(file.pathExtension.lowercased()) == isP12 {
                    try? fm.removeItem(at: file)
                }
                let dest = staging.appendingPathComponent(url.lastPathComponent)
                try? fm.removeItem(at: dest)
                try fm.copyItem(at: url, to: dest)
                addedNow.insert(dest.lastPathComponent)
                stagedLoose = true
            }
        }

        var urls = zips
        if stagedLoose {
            urls += (try? fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)) ?? []
        }
        let candidate = certificateService.collectCertificateFiles(urls)
        do {
            let cert = try importCertificate(candidate: candidate)
            if stagedLoose { try? fm.removeItem(at: staging) }
            try? fm.removeItem(at: zipFolder)
            return L.tr("cert.imported", cert.nickname)
        } catch let error as CertificateService.CertError where error.needsUserInput {
            // A folha abre depois que a tela de onde veio o arquivo fechar.
            let request = CertificateImportRequest(urls: urls)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 700_000_000)
                self?.certificateImportRequest = request
            }
            return L.tr("cert.import.needsInput")
        }
    }

    /// Chamado quando a folha de importação termina: limpa o que ficou guardado.
    func finishCertificateImportRequest(imported: Bool) {
        if imported {
            let staging = Paths.certs.appendingPathComponent("Staged", isDirectory: true)
            try? FileManager.default.removeItem(at: staging)
        }
        certificateImportRequest = nil
    }

    // MARK: - Apps

    /// Registra o resultado de uma assinatura na aba Assinados (usado pela
    /// assinatura individual e pela assinatura em lote).
    @discardableResult
    func registerSigned(original app: AppItem, certificate: Certificate, options: SignOptions, progress: SignProgress) -> AppItem {
        var signed = app
        signed.id = UUID()
        signed.state = .signed
        signed.certificateID = certificate.id
        signed.certificateName = certificate.nickname
        signed.signedAt = Date()
        signed.filePath = progress.outputPath ?? app.filePath
        signed.installURL = progress.installURL
        signed.signedDownloadURL = progress.downloadURL
        signed.shareURL = progress.shareURL
        signed.name = progress.finalName ?? options.name ?? app.name
        signed.bundleID = progress.finalBundleID ?? options.bundleID ?? app.bundleID
        signed.version = progress.finalVersion ?? options.version ?? app.version
        signed.expiresAt = progress.expiresAt
        signed.signOptions = options
        if app.state == .unsigned {
            let isLocal = !app.filePath.isEmpty && !app.filePath.hasPrefix("http")
            signed.sourcePath = isLocal ? app.filePath : nil
            signed.sourceURL = app.downloadURL
        } else {
            signed.sourcePath = app.sourcePath ?? ((!app.filePath.isEmpty && !app.filePath.hasPrefix("http")) ? app.filePath : nil)
            signed.sourceURL = app.sourceURL ?? app.downloadURL
        }
        if let fSize = progress.fileSize, fSize > 0 {
            signed.size = fSize
        }

        apps.insert(signed, at: 0)
        if app.state == .signed, isOfficialPlaceholder(app) {
            // O assinado de verdade substitui o item sem arquivo que veio pronto.
            apps.removeAll { $0.id == app.id }
            persist()
        } else if settings.deleteOriginalAfterSign, app.state == .unsigned {
            delete(app)
        } else {
            persist()
        }
        return signed
    }

    func delete(_ app: AppItem) {
        apps.removeAll { $0.id == app.id }
        if !app.filePath.isEmpty && !app.filePath.hasPrefix("http") {
            try? FileManager.default.removeItem(at: Paths.resolve(app.filePath))
        }
        if let iconPath = app.iconPath {
            try? FileManager.default.removeItem(at: Paths.resolve(iconPath))
        }
        persist()
    }
}

// MARK: - Preferências

struct Settings: Codable {
    enum Appearance: String, Codable, CaseIterable, Identifiable {
        case system, light, dark
        var id: String { rawValue }
        var colorScheme: ColorScheme? {
            switch self { case .system: return nil; case .light: return .light; case .dark: return .dark }
        }
        var label: String {
            switch self {
            case .system: return L.tr("appearance.system")
            case .light:  return L.tr("appearance.light")
            case .dark:   return L.tr("appearance.dark")
            }
        }
    }

    var appearance: Appearance = .system
    var installAfterSign = true
    var deleteOriginalAfterSign = false
    var autoImportDownloads = true
    var deleteAfterImport = false
    var installMethod = "remoteServer"
    var serverURL = "https://exploiting-ios.online"
    var appIcon = "graphite"
    /// Opcional para não quebrar a leitura de ajustes salvos por versões antigas.
    var notifyDownloadsPref: Bool?
    /// Assinar no próprio iPhone (padrão) em vez de enviar a IPA ao servidor.
    var signOnDevicePref: Bool?

    var notifyDownloads: Bool {
        get { notifyDownloadsPref ?? true }
        set { notifyDownloadsPref = newValue }
    }

    var signOnDevice: Bool {
        get { signOnDevicePref ?? true }
        set { signOnDevicePref = newValue }
    }

    static func load() -> Settings {
        guard let data = UserDefaults.standard.data(forKey: "settings"),
              let s = try? JSONDecoder().decode(Settings.self, from: data) else { return Settings() }
        UserDefaults.standard.set(s.serverURL, forKey: "xsign.serverURL")
        return s
    }

    func save() {
        UserDefaults.standard.set(serverURL, forKey: "xsign.serverURL")
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: "settings")
        }
    }
}
