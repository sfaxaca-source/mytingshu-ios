import SwiftUI
import UIKit
import CoreImage

// MARK: - 115 网盘设置页（TV 扫码登录 + 手动粘贴 Cookie + 根目录 cid 选择 + 开关）

struct Pan115ConfigSheet: View {
    @ObservedObject private var cfg = Pan115Config.shared
    @ObservedObject private var settings = SourceSettings.shared
    @ObservedObject private var diagLog = Pan115DiagLog.shared
    @Environment(\.dismiss) private var dismiss

    @State private var cookieInput = ""
    @State private var rootCidInput = "0"
    @State private var loginApp = "tv"
    @State private var testResult = ""
    @State private var testing = false

    @State private var qrSession: Pan115QRSession?
    @State private var qrImage: UIImage?
    @State private var qrStatusText = ""
    @State private var qrBusy = false
    @State private var pollTask: Task<Void, Never>?
    @State private var actionNotice = ""
    @State private var showFolderPicker = false

    private var sourceEnabled: Binding<Bool> {
        Binding(
            get: { settings.enabled.contains(Pan115Source.sourceId) },
            set: { on in
                if on { settings.enabled.insert(Pan115Source.sourceId) }
                else { settings.enabled.remove(Pan115Source.sourceId) }
            }
        )
    }

    var body: some View {
        NavigationView {
            Form {
                statusSection
                qrSection
                manualCookieSection
                rootCidSection
                if !diagLog.entries.isEmpty {
                    diagnosticsSection
                }
                aboutSection
            }
            .navigationTitle("115网盘设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        saveInputs()
                        dismiss()
                    }
                }
            }
            .onAppear {
                cookieInput = cfg.currentCookie()
                rootCidInput = cfg.currentRootCid()
                loginApp = cfg.currentLoginApp()
            }
            .onDisappear {
                stopPolling()
            }
            .sheet(isPresented: $showFolderPicker) {
                Pan115FolderPickerSheet(initialCid: Pan115Config.normalizeCid(rootCidInput)) { selectedCid in
                    rootCidInput = selectedCid
                    cfg.updateRootCid(selectedCid)
                    testResult = "已选定根目录 cid = \(selectedCid)"
                }
            }
        }
    }

    // MARK: - 状态与总开关

    private var statusSection: some View {
        Section("状态与启用") {
            Toggle("启用 115网盘 书源", isOn: sourceEnabled)

            HStack {
                Text("登录状态")
                Spacer()
                Text(cfg.hasValidCookie ? "已登录 · \(cfg.accountSummary)" : "未登录")
                    .font(.caption)
                    .foregroundColor(cfg.hasValidCookie ? .green : .secondary)
                    .lineLimit(1)
            }

            if cfg.hasValidCookie {
                Button("退出登录 / 清除凭证", role: .destructive) {
                    stopPolling()
                    cfg.clearCredentials()
                    cookieInput = ""
                    qrSession = nil
                    qrImage = nil
                    qrStatusText = ""
                    testResult = "已清除本地 115 凭证"
                }
            }
        }
    }

    // MARK: - 方式 A：TV 端扫码登录

    private var qrSection: some View {
        Section {
            Picker("扫码终端类型", selection: $loginApp) {
                Text("TV 端（推荐·不挤掉手机）").tag("tv")
                Text("微信小程序").tag("wechatmini")
                Text("网页端").tag("web")
            }
            .onChange(of: loginApp) { newValue in
                cfg.loginApp = newValue
            }

            Button {
                Task { await startQRLogin() }
            } label: {
                if qrBusy {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在获取二维码…")
                    }
                } else {
                    Text(qrImage == nil ? "获取扫码登录二维码" : "刷新二维码")
                }
            }
            .disabled(qrBusy)

            if let qrImage {
                VStack(spacing: 12) {
                    Image(uiImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 210, height: 210)
                        .padding(10)
                        .background(Color.white)
                        .cornerRadius(12)
                        .frame(maxWidth: .infinity)

                    if !qrStatusText.isEmpty {
                        Text(qrStatusText)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                    }

                    HStack(spacing: 12) {
                        Button("保存二维码到相册") {
                            saveQRToPhotos(qrImage)
                        }
                        .buttonStyle(.bordered)

                        if let content = qrSession?.qrcodeContent {
                            Button("复制二维码链接") {
                                UIPasteboard.general.string = content
                                actionNotice = "已复制二维码链接，可发送到另一台设备打开或用 115 扫码"
                            }
                            .buttonStyle(.bordered)
                        }
                    }

                    if !actionNotice.isEmpty {
                        Text(actionNotice)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(.vertical, 6)
            } else if !qrStatusText.isEmpty {
                Text(qrStatusText)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        } header: {
            Text("方式 A：扫码登录（推荐）")
        } footer: {
            Text("使用 TV 端协议登录，不会顶掉手机官方 115 App；单机用户可点「保存二维码到相册」，再在 115 App 扫一扫相册选图。")
        }
    }

    // MARK: - 方式 B：手动粘贴 Cookie

    private var manualCookieSection: some View {
        Section {
            ZStack(alignment: .topLeading) {
                if cookieInput.isEmpty {
                    Text("粘贴完整 Cookie，例如：\nUID=xxx; CID=xxx; SEID=xxx; KID=xxx")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                        .padding(.top, 8)
                        .padding(.leading, 4)
                        .allowsHitTesting(false)
                }
                TextEditor(text: $cookieInput)
                    .frame(minHeight: 96)
                    .font(.system(.caption, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
            }

            Button {
                Task { await saveAndTest() }
            } label: {
                if testing {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("正在测试连接…")
                    }
                } else {
                    Text("保存并测试连接")
                }
            }
            .disabled(testing)

            if !testResult.isEmpty {
                Text(testResult)
                    .font(.caption)
                    .foregroundColor(testResult.hasPrefix("✅") ? .green : .primary)
            }
        } header: {
            Text("方式 B：手动粘贴 Cookie（兜底）")
        } footer: {
            Text("凭证仅保存在本机 iOS Keychain 中，不会上传到任何第三方服务器。")
        }
    }

    // MARK: - 有声书根目录 cid

    private var rootCidSection: some View {
        Section {
            HStack {
                Text("根目录 cid")
                Spacer()
                TextField("0", text: $rootCidInput)
                    .multilineTextAlignment(.trailing)
                    .keyboardType(.asciiCapable)
                    .textInputAutocapitalization(.never)
                    .disableAutocorrection(true)
            }

            Button("浏览选择根目录") {
                saveInputs()
                showFolderPicker = true
            }
            .disabled(!cfg.hasValidCookie)
        } header: {
            Text("有声书根目录")
        } footer: {
            Text("默认 0 表示整个网盘根目录。也可粘贴 115 网页版地址栏里的 cid 数字，或登录后点「浏览选择根目录」。")
        }
    }

    // MARK: - 诊断日志

    private var diagnosticsSection: some View {
        Section {
            ForEach(diagLog.entries, id: \.self) { line in
                Text(line)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
            }
            Button("清空日志") {
                diagLog.clear()
            }
            .font(.caption)
        } header: {
            Text("直链诊断日志（最近记录）")
        }
    }

    private var aboutSection: some View {
        Section {
            Text("提示：章节列表采用 pan115:// 懒加载，仅在点击单集播放时才实时换取音频直链并注入同源 UA/Cookie 请求头。")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    // MARK: - 逻辑

    private func saveInputs() {
        let normalizedCid = Pan115Config.normalizeCid(rootCidInput)
        rootCidInput = normalizedCid
        cfg.updateRootCid(normalizedCid)
        cfg.loginApp = loginApp

        let trimmedCookie = cookieInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedCookie.isEmpty {
            if !cfg.currentCookie().isEmpty {
                // 不在点“保存”时误清现有已扫码 Cookie，清空只走“退出登录”按钮
                cookieInput = cfg.currentCookie()
            }
        } else {
            let formatted = Pan115Config.formatNormalizedCookie(trimmedCookie)
            if !formatted.isEmpty {
                cfg.updateCookie(formatted)
                cookieInput = formatted
            }
        }
    }

    @MainActor
    private func saveAndTest() async {
        saveInputs()
        guard cfg.hasValidCookie else {
            testResult = "❌ Cookie 缺少必要字段（至少需要 UID、CID、SEID）"
            return
        }
        testing = true
        defer { testing = false }
        do {
            let msg = try await offMain {
                try await Pan115Source().testConnection()
            }
            testResult = "✅ \(msg)"
        } catch {
            testResult = "❌ \((error as? LocalizedError)?.errorDescription ?? "\(error)")"
        }
    }

    @MainActor
    private func startQRLogin() async {
        stopPolling()
        qrBusy = true
        actionNotice = ""
        qrStatusText = "正在向 115 申请登录二维码…"
        do {
            let session = try await offMain {
                try await Pan115API.shared.startQRCode()
            }
            qrSession = session
            qrImage = Self.makeQRCodeImage(from: session.qrcodeContent)
            qrStatusText = "请使用手机 115 App 扫码确认（等待扫码…）"
            qrBusy = false
            startPolling(session: session)
        } catch {
            qrBusy = false
            qrStatusText = "❌ \((error as? LocalizedError)?.errorDescription ?? "\(error)")"
        }
    }

    @MainActor
    private func startPolling(session: Pan115QRSession) {
        let app = loginApp
        pollTask = Task {
            var errorStreak = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if Task.isCancelled { return }
                do {
                    let state = try await offMain {
                        try await Pan115API.shared.checkQRCodeStatus(session: session)
                    }
                    errorStreak = 0
                    switch state {
                    case .waiting:
                        qrStatusText = "等待扫码…"
                    case .scanned:
                        qrStatusText = "已扫码，请在手机 115 App 点击「确认登录」…"
                    case .allowed:
                        qrStatusText = "已确认，正在换取 Cookie…"
                        let result = try await offMain {
                            try await Pan115API.shared.exchangeQRCode(session: session, app: app)
                        }
                        cfg.updateCookie(result.cookie, userName: result.userName)
                        cookieInput = result.cookie
                        if !settings.enabled.contains(Pan115Source.sourceId) {
                            settings.enabled.insert(Pan115Source.sourceId)
                        }
                        qrStatusText = "✅ 登录成功（\(cfg.accountSummary)）"
                        testResult = "✅ 扫码登录成功，可浏览或点击「保存并测试连接」验证目录"
                        return
                    case .expired:
                        qrStatusText = "二维码已过期，请点击「刷新二维码」"
                        return
                    case .canceled:
                        qrStatusText = "已取消扫码登录"
                        return
                    }
                } catch {
                    if Task.isCancelled { return }
                    errorStreak += 1
                    let msg = (error as? LocalizedError)?.errorDescription ?? "\(error)"
                    if errorStreak >= 5 {
                        qrStatusText = "❌ 轮询连续失败：\(msg)，请检查网络后点击「刷新二维码」"
                        return
                    }
                    qrStatusText = "轮询状态异常（重试中）：\(msg)"
                }
            }
        }
    }

    @MainActor
    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func saveQRToPhotos(_ image: UIImage) {
        Pan115PhotoSaver.save(image) { error in
            if let error {
                actionNotice = "保存失败：\(error.localizedDescription)"
            } else {
                actionNotice = "✅ 二维码已保存到系统相册"
            }
        }
    }

    private static func makeQRCodeImage(from content: String) -> UIImage? {
        guard let data = content.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let ciImage = filter.outputImage else { return nil }

        let context = CIContext()
        guard let cgImage = context.createCGImage(ciImage, from: ciImage.extent) else { return nil }

        let size: CGFloat = 512
        let margin: CGFloat = 32
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
        return renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
            ctx.cgContext.interpolationQuality = .none
            let drawRect = CGRect(x: margin, y: margin, width: size - margin * 2, height: size - margin * 2)
            // CoreGraphics 坐标系 Y 轴翻转，draw(UIImage) 自动处理方向
            UIImage(cgImage: cgImage).draw(in: drawRect)
        }
    }
}

// MARK: - 根目录选择器（交互浏览 115 文件夹树）

private struct Pan115FolderCrumb: Identifiable, Hashable {
    var id: String { cid }
    let cid: String
    let name: String
}

struct Pan115FolderPickerSheet: View {
    let initialCid: String
    let onSelect: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var stack: [Pan115FolderCrumb] = [Pan115FolderCrumb(cid: "0", name: "根目录 (0)")]
    @State private var folders: [Pan115Item] = []
    @State private var audioCount = 0
    @State private var loading = false
    @State private var errorText: String?

    private var current: Pan115FolderCrumb {
        stack.last ?? Pan115FolderCrumb(cid: "0", name: "根目录 (0)")
    }

    var body: some View {
        NavigationView {
            List {
                if stack.count > 1 {
                    Section {
                        Button {
                            stack.removeLast()
                            Task { await loadCurrent() }
                        } label: {
                            Label("返回上一级", systemImage: "arrow.uturn.backward")
                        }
                    }
                }

                Section {
                    if loading {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("加载目录中…").font(.caption).foregroundColor(.secondary)
                        }
                    } else if let errorText {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(errorText).font(.caption).foregroundColor(.red)
                            Button("重试") { Task { await loadCurrent() } }.font(.caption)
                        }
                    } else if folders.isEmpty {
                        Text(audioCount > 0 ? "当前目录无子文件夹（含 \(audioCount) 个音频文件）" : "当前目录为空")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(folders, id: \.cid) { folder in
                            Button {
                                stack.append(Pan115FolderCrumb(cid: folder.cid, name: folder.name))
                                Task { await loadCurrent() }
                            } label: {
                                HStack {
                                    Image(systemName: "folder.fill")
                                        .foregroundColor(.blue)
                                    Text(folder.name)
                                        .foregroundColor(.primary)
                                    Spacer()
                                    Text(folder.cid)
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                    Image(systemName: "chevron.right")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                } header: {
                    Text("当前：\(current.name)（cid=\(current.cid)）")
                }

                Section {
                    Button {
                        onSelect(current.cid)
                        dismiss()
                    } label: {
                        Text("选定「\(current.name)」作为有声书根目录")
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                }
            }
            .navigationTitle("选择 115 根目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .task {
                if initialCid != "0", !initialCid.isEmpty {
                    stack = [
                        Pan115FolderCrumb(cid: "0", name: "根目录 (0)"),
                        Pan115FolderCrumb(cid: initialCid, name: "当前目录 (\(initialCid))")
                    ]
                }
                await loadCurrent()
            }
        }
    }

    @MainActor
    private func loadCurrent() async {
        let cid = current.cid
        loading = true
        errorText = nil
        do {
            let items = try await offMain {
                try await Pan115API.shared.listAll(cid: cid)
            }
            folders = items
                .filter { $0.isDirectory && !$0.cid.isEmpty }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            audioCount = items.filter(\.isAudio).count
        } catch {
            folders = []
            audioCount = 0
            errorText = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
        loading = false
    }
}

// MARK: - 相册保存辅助

private final class Pan115PhotoSaver: NSObject {
    private static var activeSavers: Set<Pan115PhotoSaver> = []
    private let completion: (Error?) -> Void

    private init(completion: @escaping (Error?) -> Void) {
        self.completion = completion
    }

    static func save(_ image: UIImage, completion: @escaping (Error?) -> Void) {
        let saver = Pan115PhotoSaver(completion: completion)
        DispatchQueue.main.async {
            activeSavers.insert(saver)
            UIImageWriteToSavedPhotosAlbum(
                image,
                saver,
                #selector(Pan115PhotoSaver.image(_:didFinishSavingWithError:contextInfo:)),
                nil
            )
        }
    }

    @objc private func image(_ image: UIImage, didFinishSavingWithError error: Error?, contextInfo: UnsafeRawPointer) {
        DispatchQueue.main.async {
            self.completion(error)
            Pan115PhotoSaver.activeSavers.remove(self)
        }
    }
}
