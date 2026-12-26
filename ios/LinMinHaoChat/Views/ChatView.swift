import SwiftUI
import UIKit
import CryptoKit
import AVFoundation
import PhotosUI
import UniformTypeIdentifiers

// MARK: - 录音控制器（actor，避免AVAudioRecorder delegate与View交互）
actor VoiceRecorder {
    private var recorder: AVAudioRecorder?
    private var timer: Timer?
    private let engine = AVAudioEngine()
    
    func startRecording(url: URL) throws {
        try engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: engine.inputNode.outputFormat(forBus: 0)) { _, _ in }
        try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try AVAudioSession.sharedInstance().setActive(true)
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 24000,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: Int(AVAudioQuality.high.rawValue)
        ]
        recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder?.isMeteringEnabled = true
        recorder?.record()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { await self?.tick() }
        }
    }
    
    func stopRecording() async -> URL? {
        guard let r = recorder else { return nil }
        // 停录前捕获最终时长: tick 每 0.25s 才刷一次, 直接 r.stop() 后 currentTime 归零/不可读,
        // 最后一段不足 0.25s 且原实现根本没回写 _lastDuration → 语音时长恒 0。
        _lastDuration = r.currentTime
        timer?.invalidate(); timer = nil
        r.stop()
        do { try engine.inputNode.removeTap(onBus: 0) } catch {}
        engine.reset()
        do { try AVAudioSession.sharedInstance().setActive(false) } catch {}
        let u = r.url
        recorder = nil
        return u
    }
    
    var isRecording: Bool { recorder?.isRecording ?? false }
    var currentDuration: Double { _lastDuration }
    private var _lastDuration: Double = 0
    
    private func tick() {
        guard let r = recorder, r.isRecording else { return }
        r.updateMeters()
        _lastDuration = r.currentTime
    }
}

enum VoiceError: LocalizedError {
    case permissionDenied, engineAlreadyRunning, recordFailed(String)
    var errorDescription: String? {
        switch self {
        case .permissionDenied: return "需要麦克风权限"
        case .engineAlreadyRunning: return "音频引擎正在使用"
        case .recordFailed(let m): return "录音失败: \(m)"
        }
    }
}

struct ChatView: View {
    let session: ChatRoomSession
    
    @StateObject private var viewModel: ChatRoomViewModel
    @State private var inputText = ""
    @State private var errorMessage: String?
    @FocusState private var inputFocused: Bool
    @State private var copiedMsgId: String?
    @State private var selectedImage: UIImage?
    @State private var isSending = false
    @State private var showPicker = false
    @State private var showForwardSheet = false
    @State private var forwardMsg: DecryptedMsg?
    @State private var rooms: [(id: String, name: String)] = []
    @State private var isForwarding = false
    @State private var starredMsgIds = Set<String>()
    @State private var showStarredSheet = false
    @State private var showMemberManage = false
    @State private var roomType: String?
    @State private var roomLabel = ""
    // 录音状态
    @State private var isRecording = false
    @State private var recordDuration: Double = 0
    @State private var recordingURL: URL?
    // 附件选择(视频/文件)
    @State private var selectedVideoItem: PhotosPickerItem?
    @State private var selectedFileURL: URL?
    @State private var showVideoPicker = false
    @State private var showFilePicker = false
    @State private var fileSending = false
    /// 引用回复目标消息（nil = 无引用）
    @State private var quoteMsg: DecryptedMsg?
    /// 本地消息搜索
    @State private var showSearch = false
    @State private var searchQuery = ""
    /// 林币:发红包面板
    @State private var showRedpackSheet = false
    @State private var rpAmount = ""
    @State private var rpCount = ""
    @State private var rpRandom = true
    @State private var rpNote = ""
    /// 林币:转账面板
    @State private var showTransferSheet = false
    @State private var tfAmount = ""
    @State private var tfNote = ""
    /// 私聊对方 uid(转账收款人)
    @State private var peerUserId: Int?
    /// 林币操作结果提示
    @State private var coinNotice: String?
    /// 红包/转账 sheet 内的行内错误(旧实现只写 coinNotice → toast 被 sheet 遮住, 用户点发送毫无反馈)
    @State private var sheetError: String?
    /// 草稿(按房间持久化到 UserDefaults, 切走再回来不丢)
    @State private var draftLoaded = false
    /// 消息级阅后即焚 TTL(秒; 0 = 不过期)
    @State private var ttlSec = 0
    /// 群成员(用于 @提及选择)
    @State private var groupMembers: [ChatAPI.MemberInfo] = []
    /// 本条消息 @ 的成员 userId
    @State private var mentionIds: [Int] = []
    /// 群公告编辑弹窗
    @State private var showAnnounceEditor = false
    @State private var announceDraft = ""
    /// 是否已拉黑对方(私聊)
    @State private var isBlockedPeer = false
    /// 举报理由输入
    @State private var showReportSheet = false
    @State private var reportReason = ""
    
    private let recorder = VoiceRecorder()
    private let audioPlayer = AVAudioPlayerCache()

    init(session: ChatRoomSession) {
        self.session = session
        _viewModel = StateObject(wrappedValue: ChatRoomViewModel(roomId: session.roomId, token: session.token, identity: session.identity))
    }
    
    
    var body: some View {
        VStack(spacing: 0) {
            // 状态栏
            HStack(spacing: 6) {
                Circle().fill(viewModel.isReady ? Color.green : Color.orange).frame(width: 8, height: 8)
                Text(viewModel.statusText).font(.caption)
                Spacer()
                if viewModel.peerTyping {
                    HStack(spacing: 3) {
                        Text("对方正在输入").font(.caption).foregroundStyle(Color.accentColor)
                        ProgressView().controlSize(.mini)
                    }
                } else if let n = viewModel.onlineCount, n > 0 {
                    Text("\(n) 人在线").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8).background(.bar)
            Divider()
            
            // 录音指示器
            if isRecording {
                HStack {
                    Circle().fill(Color.red).frame(width: 10, height: 10)
                    Text("录音中 \(Int(recordDuration))s")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color(.systemGray6))
            }
            
            // 消息列表
            if viewModel.messages.isEmpty {
                // 房间初始化失败(密钥解包/拉历史异常): 旧实现无论成败都显示「端到端加密会话已建立」空态,
                // statusText 停在「加载房间…」也没有重试入口 → 用户只能退出重进。
                if viewModel.loadFailed {
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 40)).foregroundStyle(.orange)
                        Text("房间加载失败").font(.headline)
                        Text(viewModel.statusText).font(.caption).foregroundStyle(.secondary)
                        Button("重试") { Task { await viewModel.start() } }
                            .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity).padding(.bottom, 40)
                } else {
                    VStack(spacing: 14) {
                        Image(systemName: "lock.shield.fill").font(.system(size: 44)).foregroundStyle(Color.accentColor)
                        Text("端到端加密会话已建立").font(.headline)
                        Text("只有成员能读取消息内容").font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal, 20)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity).padding(.bottom, 40)
                }
            } else {
                // 群公告横幅(仅群聊且已发布)
                if let ann = viewModel.decryptedAnnouncement(), !ann.isEmpty {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "megaphone.fill").font(.caption2).foregroundStyle(.orange)
                        Text(ann).font(.caption).lineLimit(3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Color.orange.opacity(0.12))
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        messageListView
                        .padding(.horizontal, 12).padding(.vertical, 10)
                    }
                    .onChange(of: viewModel.messages.count) { _, _ in
                        if let last = viewModel.messages.last {
                            withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(last.id, anchor: .bottom) }
                        }
                    }
                    .onChange(of: searchQuery) { _, q in
                        // 输入时保持滚动位置，不自动滚到底部
                    }
                }
            }

            Divider()

            // 引用卡片（显示在输入框上方）
            quoteCard

            // 搜索条
            if showSearch {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索消息…", text: $searchQuery)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !searchQuery.isEmpty {
                        Button { searchQuery = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                    }
                    Button("清除") { searchQuery = ""; showSearch = false }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(8)
                .background(Color(.systemGray6), in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal)
            }

            // 附件预览(视频/文件待发)
            if let url = selectedFileURL {
                filePreviewRow(url: url)
            } else if selectedVideoItem != nil {
                HStack {
                    ProgressView()
                    Text("正在准备视频…").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16).padding(.vertical, 8)
                .onChange(of: selectedVideoItem) { _, item in
                    Task { await pickVideo(item) }
                }
            }
            
            // 图片预览
            if let img = selectedImage {
                Image(uiImage: img).resizable().aspectRatio(contentMode: .fill).frame(height: 180).clipped()
                    .overlay(alignment: .topTrailing) {
                        Button { selectedImage = nil } label: {
                            Image(systemName: "xmark.circle.fill").font(.title2).foregroundStyle(.white)
                                .background(Color.black.opacity(0.5), in: Circle())
                        }.padding()
                    }.padding(.horizontal)
            }
            
            // 输入栏(v46: .bottom→.center 让附件/林币菜单与气泡垂直居中;统一 38×38 帧对齐发送键)
            HStack(alignment: .center, spacing: 10) {
            // 「+」菜单: 拍照 / 视频 / 文件
            Menu("附件") {
                Button { showPicker = true } label: { Label("拍照 / 相册", systemImage: "camera") }
                Button {
                    showFilePicker = true
                } label: { Label("视频", systemImage: "video") }
                Button {
                    showFilePicker = true
                } label: { Label("文件", systemImage: "doc") }
            }
            .frame(width: 40, height: 38)

            // 「林币」菜单: 发红包(群) / 转账(私聊)
            Menu {
                if roomType == "group" {
                    Button { sheetError = nil; showRedpackSheet = true } label: { Label("发红包", systemImage: "gift.fill") }
                }
                if peerUserId != nil {
                    Button { sheetError = nil; showTransferSheet = true } label: { Label("转账", systemImage: "arrow.left.arrow.right") }
                }
                if roomType != "group" && peerUserId == nil {
                    Text("暂无可用的林币操作")
                }
            } label: {
                Image(systemName: "yensign.circle")
                    .font(.system(size: 20))
                    .foregroundStyle(Color.orange)
            }
            .frame(width: 38, height: 38)
                
                // 文本输入(输入时发 typing 帧,对方显示"正在输入")
                TextField("加密消息", text: $inputText, axis: .vertical).lineLimit(1...5).focused($inputFocused).lmhChatInputBubble()
                    .onChange(of: inputText) { _ in viewModel.notifyTyping() }

                // @提及(群聊)
                if roomType == "group", !groupMembers.isEmpty {
                    Menu {
                        ForEach(groupMembers, id: \.userId) { m in
                            Button("@\(m.displayName)") {
                                if !mentionIds.contains(m.userId) { mentionIds.append(m.userId) }
                                if !inputText.contains("@\(m.displayName)") {
                                    inputText += (inputText.isEmpty || inputText.hasSuffix(" ") ? "" : " ") + "@\(m.displayName) "
                                }
                            }
                        }
                        if !mentionIds.isEmpty {
                            Button(role: .destructive) { mentionIds = [] } label: { Label("清除 @", systemImage: "xmark") }
                        }
                    } label: {
                        Image(systemName: "at").font(.system(size: 18))
                            .foregroundStyle(mentionIds.isEmpty ? Color.secondary : Color.accentColor)
                    }
                    .frame(width: 28, height: 38)
                }

                // 阅后即焚: 单条消息 TTL
                Menu {
                    Button("不过期") { ttlSec = 0 }
                    Button("10 秒后销毁") { ttlSec = 10 }
                    Button("1 分钟后销毁") { ttlSec = 60 }
                    Button("1 小时后销毁") { ttlSec = 3600 }
                    Button("1 天后销毁") { ttlSec = 86400 }
                } label: {
                    Image(systemName: "timer").font(.system(size: 18))
                        .foregroundStyle(ttlSec > 0 ? Color.accentColor : Color.secondary)
                }
                .frame(width: 28, height: 38)
                
                // 发送/录音按钮
                if isRecording {
                    Button { cancelRecording() } label: {
                        Image(systemName: "stop.circle.fill").font(.system(size: 24)).frame(width: 38, height: 38)
                            .foregroundStyle(.red)
                    }
                } else {
                    Button {
                        if let img = selectedImage {
                            selectedImage = nil
                            Task { await sendAttachment(img) }
                            return
                        }
                        // 文件/视频附件待发: 优先发送选好的文件(旧逻辑漏了这条分支,
                        // 选完文件点发送键会掉进 startRecording 开始录音,附件永远发不出去)
                        if let url = selectedFileURL {
                            Task { await sendFileAt(url: url) }
                            return
                        }
                        if !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            let text = inputText; inputText = ""
                            let qid = quoteMsg?.id
                            if let qm = quoteMsg { viewModel.markQuoteRef(qm, qm.text) }
                            let mentionsToSend = mentionIds
                            let ttlToSend = ttlSec
                            Task {
                                // 发送失败(inputText 未被新内容占用时)把原文回填, 避免长文本丢失
                                let ok = await viewModel.send(text, quoteMsgId: qid, mentions: mentionsToSend, ttlSec: ttlToSend)
                                if !ok && inputText.isEmpty { inputText = text }
                            }
                            quoteMsg = nil
                            mentionIds = []
                        } else {
                            startRecording()
                        }
                    } label: {
                        if !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selectedFileURL != nil {
                            Image(systemName: "paperplane.fill").font(.system(size: 18))
                                .frame(width: 38, height: 38)
                                .background(Color.accentColor, in: Circle()).foregroundStyle(.white)
                        } else {
                            Image(systemName: "mic.fill").font(.system(size: 18))
                                .frame(width: 38, height: 38)
                                .background(Color.accentColor, in: Circle()).foregroundStyle(.white)
                        }
                    }
                    .disabled((isSending || fileSending) && (selectedImage != nil || selectedFileURL != nil || !inputText.isEmpty))
                }
            }.padding(.horizontal, 12).padding(.vertical, 8)
        }
        .navigationTitle("加密聊天").navigationBarTitleDisplayMode(.inline)
        .lmhKeyboardCloseBar()
        .toolbar { 
            if roomType == "group" {
                ToolbarItem(placement: .principal) { Text(roomLabel).font(.headline).lineLimit(1) }
                ToolbarItem(placement: .primaryAction) { Button { showMemberManage = true } label: { Image(systemName: "person.2") } }
                ToolbarItem(placement: .primaryAction) { Button { showSearch.toggle() } label: { Image(systemName: "magnifyingglass").foregroundColor(showSearch ? Color.accentColor : Color.secondary) } }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button {
                            announceDraft = viewModel.decryptedAnnouncement() ?? ""
                            showAnnounceEditor = true
                        } label: { Label("群公告", systemImage: "megaphone") }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            } else {
                // 私聊/非群聊: 顶部标题显示对方昵称(而不是固定的「加密聊天」)
                ToolbarItem(placement: .principal) {
                    Text(roomLabel.isEmpty ? "私聊" : roomLabel)
                        .font(.headline).lineLimit(1)
                }
                ToolbarItem(placement: .primaryAction) { Button { showSearch.toggle()} label: { Image(systemName: "magnifyingglass").foregroundColor(showSearch ? Color.accentColor : Color.secondary) } }
                if let pid = peerUserId {
                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Button {
                                Task { await toggleBlockPeer(pid) }
                            } label: { Label(isBlockedPeer ? "取消拉黑" : "拉黑", systemImage: isBlockedPeer ? "person.crop.circle.badge.checkmark" : "hand.raised") }
                            Button { reportReason = ""; showReportSheet = true } label: { Label("举报", systemImage: "exclamationmark.bubble") }
                        } label: { Image(systemName: "ellipsis.circle") }
                    }
                }
            }
        }
        .sheet(isPresented: $showMemberManage) {
            MemberManageView(roomId: session.roomId, sessionToken: session.token, sessionKeyProvider: { viewModel.currentSessionKey })
                .environmentObject(AppState.shared)
        }
        .task {
            await viewModel.start()
            // 拉房间信息获取类型与本地标签
            do {
                let info = try await ChatAPI.room(session.roomId, token: session.token)
                roomType = info.room.type
                // 私聊:记录对方 uid(转账收款人)
                if info.room.type == "dm" {
                    peerUserId = info.room.memberIds.first { $0 != AppState.shared.userId }
                }
                // 刷新本地标签缓存
                if let localLabel = UserDefaults.standard.string(forKey: "lmh.room.label.\(session.roomId)") {
                    roomLabel = localLabel
                } else if roomType == "dm" {
                    roomLabel = "私聊"
                } else {
                    roomLabel = "群聊"
                }
                // 私聊标题: 本地没缓存/还是占位「私聊」时, 从房间成员列表取对方昵称并写回本地缓存
                if roomType == "dm", roomLabel.isEmpty || roomLabel == "私聊", let pid = peerUserId,
                   let mr = try? await ChatAPI.getMembers(session.roomId, token: session.token),
                   let peer = mr.members.first(where: { $0.userId == pid }) {
                    let name = peer.displayName
                    if !name.isEmpty {
                        roomLabel = name
                        UserDefaults.standard.set(name, forKey: "lmh.room.label.\(session.roomId)")
                    }
                }
                // 清除本房间通知角标
                NotificationManager.shared.clearBadge()
                // 草稿恢复(切走再回来不丢)
                if !draftLoaded {
                    if let d = UserDefaults.standard.string(forKey: "lmh.draft.\(session.roomId)"), !d.isEmpty {
                        inputText = d
                    }
                    draftLoaded = true
                }
                // 群成员(用于 @提及选择)
                if roomType == "group", let mr = try? await ChatAPI.getMembers(session.roomId, token: session.token) {
                    groupMembers = mr.members.filter { $0.userId != AppState.shared.userId }
                }
                // 私聊: 是否已拉黑对方
                if let pid = peerUserId, let bl = try? await FriendsAPI.blocks(token: session.token) {
                    isBlockedPeer = bl.blocks.contains { $0.id == pid }
                }
            } catch { /* 静默 */ }
        }
        .onChange(of: inputText) { _, newValue in
            let key = "lmh.draft.\(session.roomId)"
            if newValue.isEmpty { UserDefaults.standard.removeObject(forKey: key) }
            else { UserDefaults.standard.set(newValue, forKey: key) }
        }
        .task {
            // 阅后即焚: 每秒清理本地已过期消息
            while !Task.isCancelled {
                viewModel.purgeExpired()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        .alert("错误", isPresented: .constant(errorMessage != nil)) {
            Button("确定") { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
        .onChange(of: viewModel.errorMessage) { _, msg in
            if let msg = msg, !msg.isEmpty { errorMessage = msg; viewModel.errorMessage = nil }
        }
        .toast(message: "已复制", show: copiedMsgId != nil)
        .onChange(of: copiedMsgId) { _, id in
            if id != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copiedMsgId = nil } }
        }
        .sheet(isPresented: $showPicker) { ImagePicker(image: $selectedImage) }
        .sheet(isPresented: $showForwardSheet) { forwardSheet }
        .sheet(isPresented: $showStarredSheet) { starredSheet }
        .sheet(isPresented: $showRedpackSheet) { redpackSheet }
        .sheet(isPresented: $showTransferSheet) { transferSheet }
        .sheet(isPresented: $showAnnounceEditor) {
            NavigationStack {
                VStack(alignment: .leading, spacing: 10) {
                    Text("群公告(仅群主可发布, 端到端加密)").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $announceDraft)
                        .frame(minHeight: 120)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.3)))
                    Spacer()
                }
                .padding()
                .navigationTitle("编辑群公告")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { showAnnounceEditor = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("发布") {
                            Task {
                                if await viewModel.setAnnouncement(text: announceDraft) { showAnnounceEditor = false }
                            }
                        }
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .sheet(isPresented: $showReportSheet) {
            NavigationStack {
                VStack(alignment: .leading, spacing: 10) {
                    Text("举报该用户(管理员会收到)").font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $reportReason)
                        .frame(minHeight: 100)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.3)))
                    Spacer()
                }
                .padding()
                .navigationTitle("举报")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { showReportSheet = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("提交") {
                            Task {
                                await submitReport()
                                showReportSheet = false
                            }
                        }
                    }
                }
            }
            .presentationDetents([.medium])
        }
        .toast(message: coinNotice ?? "", show: coinNotice != nil)
        .onChange(of: coinNotice) { _, notice in
            guard notice != nil else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { coinNotice = nil }
        }
        .fileImporter(
            isPresented: $showFilePicker,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let u = urls.first { selectedFileURL = u }
            case .failure: break
            }
        }
        .onAppear { loadStarred() }
        .task { await setupAudioSession() }
        // 离开聊天页断开 WS(旧实现从未 leave() → 每次进入新聊天都新建一条 WS 且旧连接不断开,
        // 切换多次后连接/回调累积; TempChatView/InviteChatView 都有 onDisappear, 唯独账号聊天漏了)
        .onDisappear { viewModel.leave() }
    }
    
    // MARK: - 录音控制
    /// 仅配置音频 session(可进页静默调用)。**不再**检查麦克风权限——
    /// 旧实现进页即读 recordPermission,未授权用户打开任意聊天页都会被全屏
    /// alert「需要麦克风权限」打断;权限请求挪到用户真正点录音键时(见 startRecording)。
    private func setupAudioSession() async {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        } catch {
            // 音频 session 配置失败不阻断聊天(文字/附件仍可用),静默降级
            errorMessage = "音频设置失败: \(error.localizedDescription)"
        }
    }

    private func startRecording() {
        // 真正点录音键时才请求麦克风权限;拒绝才提示(旧实现从未调 requestRecordPermission)
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted: break
        case .denied:
            errorMessage = "麦克风被禁用,请到 设置→隐私→麦克风 允许后重试"
            return
        @unknown default: break
        }
        Task {
            do {
                // AVAudioSession 没有 async 版本的 requestRecordPermission, 用 continuation 桥接
                let granted = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                    AVAudioSession.sharedInstance().requestRecordPermission { ok in
                        cont.resume(returning: ok)
                    }
                }
                guard granted else {
                    errorMessage = "麦克风被禁用,请到 设置→隐私→麦克风 允许后重试"
                    return
                }
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("voice_\(UUID().uuidString).m4a")
                recordingURL = url
                try await recorder.startRecording(url: url)
                isRecording = true
                // 实时刷新录音秒数(旧实现 recordDuration 从未被赋值, 指示器永远「0s」)
                recordDuration = 0
                Task { @MainActor in
                    while isRecording {
                        recordDuration = await recorder.currentDuration
                        try? await Task.sleep(nanoseconds: 200_000_000)
                    }
                }
            } catch {
                isRecording = false
                errorMessage = (error as? VoiceError)?.errorDescription ?? "录音失败"
            }
        }
    }

    private func stopRecording() async {
        isRecording = false
        // 停录前取真实时长(旧实现先 recordDuration=0 再 Int(recordDuration) → 时长恒 0,
        // 气泡「语音 (0s)」+ 播放 0ms 即停)。VoiceRecorder 在停止时回写已录时长。
        let url = await recorder.stopRecording()
        let dur = max(1, Int(await recorder.currentDuration))
        if let url { await sendVoice(url: url, duration: dur) }
    }
    
    private func cancelRecording() {
        Task { await stopRecording() }
    }

    // MARK: - 视频(从相册选择)

    private func pickVideo(_ item: PhotosPickerItem?) async {
        guard let item else { selectedVideoItem = nil; return }
        do {
            if let url = try await item.loadTransferable(type: URL.self) {
                selectedFileURL = url
                selectedVideoItem = nil
            }
        } catch {
            errorMessage = "无法读取所选视频"
        }
    }

    // MARK: - 文件上传(发送任意附件)

    /// 加密并上传文件,序列化为 attMeta(与语音+图片同构),发送消息帧
    /// 加密并上传文件,序列化为 attMeta(与语音+图片同构),发送消息帧
    private func sendFileAt(url: URL) async {
        guard let token = AppState.shared.authToken,
              let sessionKey = viewModel.currentSessionKey else {
            errorMessage = "未登录或密钥缺失"; return
        }
        isSending = true
        defer { isSending = false; selectedFileURL = nil; fileSending = false }
        do {
            let data = try Data(contentsOf: url)
            let name = (url.lastPathComponent as NSString).deletingPathExtension
            let ext = url.pathExtension.lowercased()
            let filename = name + (ext.isEmpty ? "" : ".\(ext)")
            let mime = mimeTypeFromExt(ext)
            let ts = TimeUtil.nowMs
            let encData = try MessageCrypto.encryptAttachment(sessionKey: sessionKey, data: data, roomId: session.roomId, ts: ts)
            let upload = try await AttachmentAPI.upload(roomId: session.roomId, mimeType: mime, data: encData, token: token)
            // ⚠️ 用 JSONSerialization 生成, 不要字符串拼接: 文件名可能含引号/反斜杠/换行
            // (iOS 文件系统允许), 拼出非法 JSON → 对方 decodeMessageBody 失败显示「无法解析的消息」。
            let metaObj: [String: Any] = ["attId": upload.attId, "mime": mime, "size": data.count]
            let plainMeta = (try? JSONSerialization.data(withJSONObject: metaObj)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            let attObj: [String: Any] = ["f": ["attId": upload.attId, "name": filename, "size": data.count, "mime": mime]]
            let attMeta = (try? JSONSerialization.data(withJSONObject: attObj)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            // 409 seq 冲突: 对齐服务端期望序号后重新加密再发, 最多 3 次(与 web 一致)
            var r: ChatAPI.SendResult?
            for _ in 0..<3 {
                let targetSeq = viewModel.nextSeq
                let encMsg = try MessageCrypto.encryptMessage(sessionKey: sessionKey, plaintext: attMeta, roomId: session.roomId, seq: targetSeq, ts: ts)
                do {
                    r = try await ChatAPI.send(session.roomId, iv: encMsg.iv, cipher: encMsg.ct, seq: targetSeq, ts: ts, kind: "attachment", meta: plainMeta, token: token)
                    break
                } catch let e as ApiError where e.status == 409 {
                    if let expected = e.data?["seq"] as? Int {
                        viewModel.nextSeq = expected
                        continue
                    }
                    throw e
                }
            }
            guard let r else { throw ApiError(status: 409, message: "seq_conflict", data: nil) }
            let attInfo = DecryptedMsg.AttachmentInfo(attId: upload.attId, name: filename, size: data.count, mime: mime)
            viewModel.messages.append(DecryptedMsg(id: r.id, seq: r.seq, label: "我", mine: true, text: filename, ts: r.ts, kind: "attachment", att: attInfo, isRead: true))
            viewModel.nextSeq = r.seq + 1
            viewModel.updatePreview()
        } catch {
            errorMessage = "文件发送失败: \(error.localizedDescription)"
        }
    }


    private func mimeTypeFromExt(_ ext: String) -> String {
        switch ext {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "mp4": return "video/mp4"
        case "m4a", "m4v": return "audio/mp4"
        case "pdf": return "application/pdf"
        case "zip": return "application/zip"
        case "7z": return "application/x-7z-compressed"
        case "json": return "application/json"
        case "txt", "text": return "text/plain"
        case "md": return "text/markdown"
        default: return "application/octet-stream"
        }
    }

    /// 当前已选文件的预览行(显示文件名+大小,支持取消/重新选)
    private func filePreviewRow(url: URL) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.fill").font(.title3).foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text((url.lastPathComponent as NSString).deletingPathExtension)
                    .font(.caption).lineLimit(1)
                Text(mimeTypeFromExt(url.pathExtension.lowercased()))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button { selectedFileURL = nil } label: {
                Image(systemName: "xmark.circle.fill").font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 6)
        .background(Color(.systemGray6), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal)
    }
    
    private func sendVoice(url: URL, duration: Int) async {
        guard let token = AppState.shared.authToken,
              let sessionKey = viewModel.currentSessionKey else {
            errorMessage = "未登录或密钥缺失"; return
        }
        isSending = true
        defer { isSending = false }
        do {
            let data = try Data(contentsOf: url)
            let ts = TimeUtil.nowMs
            let encData = try MessageCrypto.encryptAttachment(sessionKey: sessionKey, data: data, roomId: session.roomId, ts: ts)
            let upload = try await AttachmentAPI.upload(roomId: session.roomId, mimeType: "audio/aac", data: encData, token: token)
            let attMeta = "{\"f\":{\"attId\":\"\(upload.attId)\",\"name\":\"voice.m4a\",\"size\":\(data.count),\"mime\":\"audio/aac\",\"duration\":\(duration)}}"
            let plainMeta = "{\"attId\":\"\(upload.attId)\",\"mime\":\"audio/aac\",\"size\":\(data.count),\"duration\":\(duration)}"
            // 409 seq 冲突: 对齐服务端期望序号后重新加密再发, 最多 3 次(与 web 一致)
            var r: ChatAPI.SendResult?
            for _ in 0..<3 {
                let targetSeq = viewModel.nextSeq
                let encMsg = try MessageCrypto.encryptMessage(sessionKey: sessionKey, plaintext: attMeta, roomId: session.roomId, seq: targetSeq, ts: ts)
                do {
                    r = try await ChatAPI.send(session.roomId, iv: encMsg.iv, cipher: encMsg.ct, seq: targetSeq, ts: ts, kind: "attachment", meta: plainMeta, token: token)
                    break
                } catch let e as ApiError where e.status == 409 {
                    if let expected = e.data?["seq"] as? Int {
                        viewModel.nextSeq = expected
                        continue
                    }
                    throw e
                }
            }
            guard let r else { throw ApiError(status: 409, message: "seq_conflict", data: nil) }
            let attInfo = DecryptedMsg.AttachmentInfo(attId: upload.attId, name: "voice.m4a", size: data.count, mime: "audio/aac", duration: duration)
            viewModel.messages.append(DecryptedMsg(id: r.id, seq: r.seq, label: "我", mine: true, text: "🎙️ 语音 (\(duration)s)", ts: r.ts, kind: "attachment", att: attInfo, isRead: true))
            viewModel.nextSeq = r.seq + 1
            viewModel.updatePreview()
        } catch {
            errorMessage = "语音发送失败: \(error.localizedDescription)"
        }
    }
    
    private func makeVoicePlayAction(_ msg: DecryptedMsg) -> () -> Void {
        return { [weak viewModel] in
            Task {
                guard let vm = viewModel,
                      let token = AppState.shared.authToken else { return }
                let attId = msg.att?.attId ?? ""
                guard !attId.isEmpty else { return }
                do {
                    let data = try await AttachmentAPI.download(attId: attId, token: token)
                    let sessionKey = vm.currentSessionKey
                    guard let sessionKey else { return }
                    let decrypted = try MessageCrypto.decryptAttachment(sessionKey: sessionKey, data: data, roomId: vm.roomId, ts: msg.ts)
                    let tempUrl = FileManager.default.temporaryDirectory.appendingPathComponent("voice_\(msg.id).m4a")
                    try decrypted.write(to: tempUrl)
                    await vm.audioPlayer.play(tempUrl, duration: msg.att?.duration ?? 0)
                } catch {
                    print("[VoicePlay] Error: \(error)")
                }
            }
        }
    }
    
    // MARK: - 消息列表视图(拆成独立计算属性避免 SwiftUI 类型推断超时)
    @ViewBuilder
    private var messageListView: some View {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered: [DecryptedMsg] = query.isEmpty
            ? viewModel.messages
            : viewModel.messages.filter { $0.text.localizedCaseInsensitiveContains(query) }
        ForEach(filtered) { msg in
            MessageBubbleView(
                msg: msg,
                onCopy: { copyToClipboard(msg.text) },
                onDelete: viewModel.messages.contains(where: { $0.id == msg.id }) ? { viewModel.deleteMessage(msg.id) } : nil,
                onForward: { forwardMsg = msg; showForwardSheet = true },
                isStarred: starredMsgIds.contains(msg.id),
                onStar: { Task { await toggleStar(msg) } },
                onPlayVoice: makeVoicePlayAction(msg),
                attachmentContext: makeAttachmentContext(msg),
                onSaveImage: makeSaveImageAction(msg),
                onShareFile: { url in Task { await shareDecrypted(url: url) } },
                onQuote: { quoteMsg = $0 },
                coinState: msg.coin.map { viewModel.coinState(for: $0) },
                onClaimCoin: msg.coin.map { card in
                    { Task { await claimCoin(card) } }
                },
                onRefreshCoin: msg.coin.map { card in
                    { Task { await viewModel.refreshCoinState(card) } }
                },
                onRecall: { Task { _ = await viewModel.recall(msg) } },
                onReact: { emoji in Task { await viewModel.react(msg, emoji: emoji) } }
            )
            .id(msg.id)
            .task(id: msg.id) {
                if let card = msg.coin { await viewModel.ensureCoinState(card) }
            }
        }
        if !query.isEmpty && filtered.isEmpty {
            Text("未找到匹配「\(query)」的消息")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding()
        }
    }

    // MARK: - 林币(转账 / 群红包 / 卡片领取)

    /// 卡片领取(转账收款 / 抢红包)
    private func claimCoin(_ card: CoinCardInfo) async {
        let r = await viewModel.claimCoinCard(card)
        coinNotice = r.message
        if !r.error { NotificationManager.shared.clearBadge() }
    }

    /// 发红包面板(群聊)
    private var redpackSheet: some View {
        NavigationView {
            Form {
                if let err = sheetError {
                    Section {
                        Text(err).font(.callout).foregroundStyle(.red)
                    }
                }
                Section("红包金额") {
                    TextField("总金额(林币)", text: $rpAmount).keyboardType(.numberPad).lmhFieldBox()
                    TextField("份数(每份至少 1 币)", text: $rpCount).keyboardType(.numberPad).lmhFieldBox()
                    Toggle("随机金额(拼手气)", isOn: $rpRandom)
                    TextField("留言(可选)", text: $rpNote).lmhFieldBox()
                }
                Section {
                    Text("发出后群里出现红包卡片;72 小时未抢完自动退回。每人限抢一份,发主不参与。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("发林币红包")
            .navigationBarTitleDisplayMode(.inline)
            .lmhKeyboardCloseBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showRedpackSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSending {
                        ProgressView()
                    } else {
                        Button("发送") { Task { await sendRedpack() } }
                            .disabled(rpAmount.isEmpty || rpCount.isEmpty)
                    }
                }
            }
        }
    }

    /// 转账面板(私聊)
    private var transferSheet: some View {
        NavigationView {
            Form {
                if let err = sheetError {
                    Section {
                        Text(err).font(.callout).foregroundStyle(.red)
                    }
                }
                Section("转账") {
                    TextField("金额(林币)", text: $tfAmount).keyboardType(.numberPad).lmhFieldBox()
                    TextField("备注(可选)", text: $tfNote).lmhFieldBox()
                }
                Section {
                    Text("转账为挂起式:对方在聊天卡片或林币页点「领取」后才到账,24 小时未领自动退回。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("转账给 \(roomLabel)")
            .navigationBarTitleDisplayMode(.inline)
            .lmhKeyboardCloseBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showTransferSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSending {
                        ProgressView()
                    } else {
                        Button("转账") { Task { await sendTransfer() } }
                            .disabled(tfAmount.isEmpty || peerUserId == nil)
                    }
                }
            }
        }
    }

    /// 拉黑 / 取消拉黑(私聊对方)
    private func toggleBlockPeer(_ uid: Int) async {
        do {
            if isBlockedPeer {
                try await FriendsAPI.unblock(uid, token: session.token)
                isBlockedPeer = false
                coinNotice = "已取消拉黑"
            } else {
                try await FriendsAPI.block(uid, token: session.token)
                isBlockedPeer = true
                coinNotice = "已拉黑,对方无法再给你发消息"
            }
        } catch {
            errorMessage = "操作失败:\(error.localizedDescription)"
        }
    }

    /// 提交举报
    private func submitReport() async {
        guard let pid = peerUserId else { return }
        let reason = reportReason.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            try await FriendsAPI.report(pid, reason: reason, token: session.token)
            coinNotice = "举报已提交"
        } catch {
            errorMessage = "举报失败:\(error.localizedDescription)"
        }
    }

    /// POST /coins/redpack/send → 发卡片消息(kind=coin)
    private func sendRedpack() async {
        sheetError = nil
        guard let token = AppState.shared.authToken else {
            sheetError = "未登录"; return
        }
        guard let amount = Int(rpAmount), amount >= 1 else {
            sheetError = "总金额需为 ≥1 的整数"; return
        }
        guard let count = Int(rpCount), count >= 1 else {
            sheetError = "份数需为 ≥1 的整数"; return
        }
        guard count <= amount else {
            sheetError = "总金额不能少于份数(每份至少 1 币)"; return
        }
        isSending = true
        defer { isSending = false }
        do {
            let note = rpNote.trimmingCharacters(in: .whitespacesAndNewlines)
            let rp = try await CoinsAPI.sendRedpack(roomId: session.roomId, totalAmount: amount,
                                                    totalCount: count, isRandom: rpRandom,
                                                    note: note.isEmpty ? nil : note, token: token)
            let card = CoinCardInfo(card: .redpack, id: rp.id, amount: rp.amount, count: rp.count,
                                    note: rp.note, fromId: rp.senderId)
            try await viewModel.sendCoinCard(card)
            showRedpackSheet = false
            rpAmount = ""; rpCount = ""; rpNote = ""
            coinNotice = "红包已发出,等待群成员领取"
        } catch let e as ApiError {
            let text = switch e.message {
            case "insufficient": "林币余额不足"
            case "amount_less_than_count": "总金额不能少于份数"
            case "too_many_claims": "份数不能超过群成员数减一"
            case "not_member": "你不在该群"
            case "rate_limited": "操作过于频繁,请稍后"
            default: "发红包失败,请重试"
            }
            sheetError = text
        } catch {
            sheetError = "发红包失败:\(error.localizedDescription)"
        }
    }

    /// POST /coins/transfer(挂起)→ 发转账卡片(kind=coin)
    private func sendTransfer() async {
        sheetError = nil
        guard let token = AppState.shared.authToken, let to = peerUserId else {
            sheetError = "无法确定收款人"; return
        }
        guard let amount = Int(tfAmount), amount >= 1 else {
            sheetError = "金额需为 ≥1 的整数"; return
        }
        isSending = true
        defer { isSending = false }
        do {
            let note = tfNote.trimmingCharacters(in: .whitespacesAndNewlines)
            let r = try await CoinsAPI.transfer(toUserId: to, amount: amount,
                                                note: note.isEmpty ? nil : note, token: token)
            if let transferId = r.transferId {
                let card = CoinCardInfo(card: .transfer, id: transferId, amount: amount, count: nil,
                                        note: note.isEmpty ? nil : note, fromId: AppState.shared.userId)
                try await viewModel.sendCoinCard(card)
            }
            showTransferSheet = false
            tfAmount = ""; tfNote = ""
            coinNotice = "转账已挂起,等待对方领取"
        } catch let e as ApiError {
            let text = switch e.message {
            case "insufficient": "林币余额不足"
            case "rate_limited": "操作过于频繁,请稍后"
            case "bad_user", "user_not_found": "收款账号无效"
            case "user_banned": "对方账号不可收款"
            default: "转账失败,请重试"
            }
            sheetError = text
        } catch {
            sheetError = "转账失败:\(error.localizedDescription)"
        }
    }

    // MARK: - 附件媒体(图片缩略图/视频播放/文件分享)
    private func makeAttachmentContext(_ msg: DecryptedMsg) -> AttachmentContext? {
        guard msg.kind == "attachment",
              let key = viewModel.currentSessionKey,
              let token = AppState.shared.authToken else { return nil }
        return AttachmentContext(roomId: session.roomId, sessionKey: key, token: token)
    }

    /// 引用卡片（显示在输入框上方，点击可取消）
    private var quoteCard: some View {
        Group {
            if let qm = quoteMsg {
                HStack(spacing: 8) {
                    Rectangle().fill(Color.accentColor).frame(width: 3).cornerRadius(2)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(qm.label).font(.caption2).foregroundStyle(.secondary)
                        Text(qm.text.count > 30 ? String(qm.text.prefix(30)) + "…" : qm.text)
                            .font(.caption)
                            .lineLimit(1)
                            .foregroundStyle(.primary)
                    }
                    Spacer(minLength: 8)
                    Button { quoteMsg = nil } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(8)
                .background(Color(.systemGray6), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    /// 图片附件「保存到相册」: 解密到本地临时文件 → 写系统相册(需相册写入授权)
    private func makeSaveImageAction(_ msg: DecryptedMsg) -> (() -> Void)? {
        guard msg.kind == "attachment",
              msg.att?.mime.hasPrefix("image/") == true else { return nil }
        return { [weak viewModel] in
            Task {
                guard let vm = viewModel,
                      let token = AppState.shared.authToken,
                      let key = vm.currentSessionKey else { return }
                do {
                    let url = try await attachmentDownloadAndDecrypt(
                        attId: msg.att!.attId, token: token, sessionKey: key,
                        roomId: self.session.roomId, ts: msg.ts)
                    guard let data = try? Data(contentsOf: url), let img = UIImage(data: data) else { return }
                    let ok = await AttachmentSaver.ensurePhotoAddPermission()
                    if ok { AttachmentSaver.saveImage(img) }
                } catch {
                    print("[SaveImage] \(error)")
                }
            }
        }
    }

    /// 解密后的文件 → 系统分享面板
    @MainActor
    private func shareDecrypted(url: URL) {
        let ac = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let rc = scene.keyWindow?.rootViewController else { return }
        rc.present(ac, animated: true)
    }

    // MARK: - 收藏
    private func toggleStar(_ msg: DecryptedMsg) async {
        guard let token = AppState.shared.authToken else { return }
        if starredMsgIds.contains(msg.id) {
            do {
                try await StarredAPI.unstar(msg.id, token: token)
                starredMsgIds.remove(msg.id)
            } catch {
                errorMessage = "取消收藏失败"
            }
        } else {
            do {
                try await StarredAPI.star(msg.id, token: token)
                starredMsgIds.insert(msg.id)
            } catch {
                errorMessage = "收藏失败"
            }
        }
    }
    
    private func loadStarred() {
        guard let token = AppState.shared.authToken else { return }
        Task {
            do {
                let starred = try await StarredAPI.list(token: token)
                starredMsgIds = Set(starred.map { $0.id })
            } catch {}
        }
    }
    
    private var starredSheet: some View {
        NavigationView {
            List {
                // 旧实现只有 starredMsgIds.isEmpty 分支 → 有收藏时 List 里什么都不渲染, 点开一片空白。
                // 直接用本地已解密消息按 starredMsgIds 过滤渲染(StarredListView 只有密文, 拿不到明文)。
                let starredMsgs = viewModel.messages.filter { starredMsgIds.contains($0.id) }
                if starredMsgs.isEmpty {
                    Text("暂无收藏消息")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                } else {
                    ForEach(starredMsgs) { msg in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(msg.label).font(.caption2).foregroundStyle(.secondary)
                            Text(msg.text).font(.body).lineLimit(3)
                            Text(TimeUtil.formatTime(msg.ts)).font(.caption2).foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .navigationTitle("收藏消息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showStarredSheet = false }
                }
            }
        }
    }
    
    // MARK: - 转发
    private var forwardSheet: some View {
        NavigationView {
            List(rooms, id: \.id) { room in
                Button {
                    Task { await forwardToRoom(room.id) }
                } label: {
                    HStack {
                        Text(room.name).font(.body)
                        Spacer()
                    }
                }
            }
            .navigationTitle("转发到")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showForwardSheet = false }
                }
                ToolbarItem(placement: .primaryAction) {
                    if isForwarding { ProgressView() }
                }
            }
            .task { await loadRooms() }
        }
    }
    
    private func loadRooms() async {
        guard let token = AppState.shared.authToken else { return }
        do {
            let result = try await ChatAPI.rooms(token: token)
            // nameEnc 是客户端加密的 iv:ct(服务端永不存明文), 直接显示是 base64 乱码。
            // 与 ChatsTab 一致: 优先读本地 label 缓存, 缺省按类型兜底。
            rooms = result.rooms.map { room in
                let name = UserDefaults.standard.string(forKey: "lmh.room.label.\(room.id)")
                    ?? (room.type == "dm" ? "私聊" : "群聊")
                return (room.id, name)
            }
        } catch {
            errorMessage = "加载房间列表失败"
        }
    }
    
    private func forwardToRoom(_ targetRoomId: String) async {
        guard let msg = forwardMsg,
              let token = AppState.shared.authToken else {
            errorMessage = "转发失败"
            return
        }
        isForwarding = true
        defer { isForwarding = false }

        do {
            // 转发必须用【目标房间】的会话密钥加密:AES 消息密钥由 (roomKey, roomId, seq, ts) 派生,
            // 各房间 roomKey 独立。旧实现拿当前房间密钥加密却写 targetRoomId 的 AAD,
            // 目标房间成员解密必然失败 → 消息被静默丢弃。
            let targetKey: SymmetricKey
            if targetRoomId == session.roomId {
                guard let cur = viewModel.currentSessionKey else { errorMessage = "当前会话密钥未就绪"; return }
                targetKey = cur
            } else {
                targetKey = try await fetchTargetRoomKey(targetRoomId: targetRoomId, token: token)
            }

            let ts = TimeUtil.nowMs
            let forwardedText = "↪ 转发: \(msg.text)"
            // seq 起点用目标房间的 lastSeq(当前房间的本地水位对目标房无效,直接用会 409);
            // 取不到(如网络抖动)则退回本地 1,靠下面的 409 对齐循环兜底
            var targetSeq = 1
            if let room = try? await ChatAPI.room(targetRoomId, token: token) {
                targetSeq = room.room.lastSeq + 1
            }
            // 409 seq 冲突: 以服务端期望 seq 对齐后重新加密再发, 最多 3 次(与 web 一致)
            var r: ChatAPI.SendResult?
            for _ in 0..<3 {
                let enc = try MessageCrypto.encryptMessage(sessionKey: targetKey,
                                                           plaintext: MessageCrypto.encodeMessageBody(text: forwardedText),
                                                           roomId: targetRoomId, seq: targetSeq, ts: ts)
                do {
                    r = try await ChatAPI.send(targetRoomId, iv: enc.iv, cipher: enc.ct,
                                               seq: targetSeq, ts: ts, kind: "msg", token: token)
                    break
                } catch let e as ApiError where e.status == 409 {
                    if let expected = e.data?["seq"] as? Int {
                        targetSeq = expected
                        continue
                    }
                    throw e
                }
            }
            guard let r else { throw ApiError(status: 409, message: "seq_conflict", data: nil) }

            // 本地回显仅当目标是当前房间(转发到其他房间时不该污染当前消息流/序号水位)
            if targetRoomId == session.roomId {
                viewModel.messages.append(DecryptedMsg(id: r.id, seq: r.seq, label: "我", mine: true,
                                                       text: forwardedText, ts: r.ts, kind: "msg"))
            }

            showForwardSheet = false
            forwardMsg = nil
        } catch {
            errorMessage = "转发失败: \(error.localizedDescription)"
        }
    }

    /// 拉取目标房间的会话密钥(仅当目标房 != 当前房):取目标房"我的设备"wrapped key,
    /// 用本机身份 ECDH 解包。同 ChatRoomViewModel.openRoom 的解包逻辑。
    private func fetchTargetRoomKey(targetRoomId: String, token: String) async throws -> SymmetricKey {
        guard let myKeys = IdentityStore.load() else { throw CryptoError.missingIdentity }
        let keysResult = try await KeysAPI.roomKeys(targetRoomId, deviceId: session.identity.deviceId, token: token)
        for wrapped in keysResult.keys {
            if let key = try? IdentityCrypto.unwrapSessionKey(wrapped: wrapped, myKeys: myKeys) {
                return key
            }
        }
        throw CryptoError.missingIdentity
    }
    
    private func copyToClipboard(_ text: String) {
        UIPasteboard.general.string = text; copiedMsgId = "copied"
    }
    
    // MARK: - 图片发送
    private func sendAttachment(_ image: UIImage) async {
        guard let data = image.jpegData(compressionQuality: 0.8),
              let token = AppState.shared.authToken,
              let sessionKey = viewModel.currentSessionKey else {
            errorMessage = "图片处理失败"; return
        }
        isSending = true; defer { isSending = false }
        do {
            let ts = TimeUtil.nowMs
            let encData = try MessageCrypto.encryptAttachment(sessionKey: sessionKey, data: data, roomId: session.roomId, ts: ts)
            let upload = try await AttachmentAPI.upload(roomId: session.roomId, mimeType: "image/jpeg", data: encData, token: token)
            let attMeta = "{\"f\":{\"attId\":\"\(upload.attId)\",\"name\":\"image.jpg\",\"size\":\(data.count),\"mime\":\"image/jpeg\"}}"
            let plainMeta = "{\"attId\":\"\(upload.attId)\",\"mime\":\"image/jpeg\",\"size\":\(data.count)}"
            // 409 seq 冲突: 对齐服务端期望序号后重新加密再发, 最多 3 次(与 web 一致)
            var r: ChatAPI.SendResult?
            for _ in 0..<3 {
                let targetSeq = viewModel.nextSeq
                let encMsg = try MessageCrypto.encryptMessage(sessionKey: sessionKey, plaintext: attMeta, roomId: session.roomId, seq: targetSeq, ts: ts)
                do {
                    r = try await ChatAPI.send(session.roomId, iv: encMsg.iv, cipher: encMsg.ct, seq: targetSeq, ts: ts, kind: "attachment", meta: plainMeta, token: token)
                    break
                } catch let e as ApiError where e.status == 409 {
                    if let expected = e.data?["seq"] as? Int {
                        viewModel.nextSeq = expected
                        continue
                    }
                    throw e
                }
            }
            guard let r else { throw ApiError(status: 409, message: "seq_conflict", data: nil) }
            let attInfo = DecryptedMsg.AttachmentInfo(attId: upload.attId, name: "image.jpg", size: data.count, mime: "image/jpeg")
            viewModel.messages.append(DecryptedMsg(id: r.id, seq: r.seq, label: "我", mine: true, text: "📷 图片", ts: r.ts, kind: "attachment", att: attInfo, isRead: true))
            viewModel.nextSeq = r.seq + 1; viewModel.updatePreview()
        } catch { errorMessage = "附件发送失败: \(error.localizedDescription)" }
    }
}

// MARK: - 辅助
struct ImagePicker: UIViewControllerRepresentable {
    @Binding var image: UIImage?
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let parent: ImagePicker
        init(_ p: ImagePicker) { parent = p }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey : Any]) {
            if let img = info[.originalImage] as? UIImage { parent.image = img }
            picker.dismiss(animated: true)
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            picker.dismiss(animated: true)
        }
    }
}

struct ToastModifier: ViewModifier {
    let message: String; let show: Bool
    func body(content: Content) -> some View {
        content.overlay {
            if show {
                Text(message).font(.caption).padding(.horizontal, 16).padding(.vertical, 8)
                    .background(Color(.systemBackground).opacity(0.95)).cornerRadius(8).shadow(radius: 4)
                    .transition(.opacity).animation(.easeInOut, value: show)
                    .position(x: UIScreen.main.bounds.width/2, y: UIScreen.main.bounds.height/2)
            }
        }
    }
}
extension View { func toast(message: String, show: Bool) -> some View { modifier(ToastModifier(message: message, show: show)) } }

// MARK: - 语音播放器缓存（单例，避免同时播放多个）
actor AVAudioPlayerCache {
    private var player: AVAudioPlayer?
    private var activeURL: URL?
    
    func play(_ url: URL, duration: Int) async {
        if activeURL == url, let player = player, player.isPlaying {
            player.pause()
            activeURL = nil
            self.player = nil
            return
        }
        do {
            let p = try AVAudioPlayer(contentsOf: url)
            p.prepareToPlay()
            p.play()
            activeURL = url
            self.player = p
            // 旧实现 `UInt64(duration) * 1_000_000` 按【毫秒】睡, 而 duration 是【秒】→
            // 1s 的语音 1ms 就被 stop(且 duration=0 时立刻停)。改为轮询 isPlaying 等自然播完。
            let cap = Double(max(1, duration)) + 30
            var elapsed = 0.0
            while p.isPlaying && elapsed < cap {
                try? await Task.sleep(nanoseconds: 200_000_000)
                elapsed += 0.2
            }
            if activeURL == url && self.player === p {
                p.stop()
                activeURL = nil
                self.player = nil
            }
        } catch {}
    }
}

struct MessageBubbleView: View {
    let msg: DecryptedMsg
    let onCopy: () -> Void
    let onDelete: (() -> Void)?
    let onForward: (() -> Void)?
    let isStarred: Bool
    let onStar: () -> Void
    let onPlayVoice: (() -> Void)?
    /// 账号聊天传入(图片/视频/文件附件的解密渲染上下文); 临时/邀请聊天附件不支持, 留 nil 走纯文本
    var attachmentContext: AttachmentContext? = nil
    /// 图片保存到相册
    var onSaveImage: (() -> Void)? = nil
    /// 文件附件分享(点击文件卡片触发)
    var onShareFile: ((URL) -> Void)? = nil
    /// 引用此消息（仅非附件）
    var onQuote: ((DecryptedMsg) -> Void)? = nil
    /// 林币卡片终态(转账/红包;nil 时用乐观初值)
    var coinState: CoinCardState? = nil
    /// 卡片内「领取」(转账收款 / 抢红包)
    var onClaimCoin: (() -> Void)? = nil
    /// 点卡片刷新终态(GET 单条接口)
    var onRefreshCoin: (() -> Void)? = nil
    /// 撤回(仅自己 2 分钟内的消息)
    var onRecall: (() -> Void)? = nil
    /// 表情回应(同 emoji 再点 = 取消)
    var onReact: ((String) -> Void)? = nil

    /// 该消息是否渲染附件媒体(图片/视频/文件)
    private var showsMedia: Bool {
        guard msg.kind == "attachment", let att = msg.att, attachmentContext != nil else { return false }
        return att.mime.hasPrefix("audio/") == false   // 语音保持文本气泡+点按播放
    }

    /// 气泡内的引用头(引用回复)
    private func quoteHeader(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(msg.mine ? Color.white.opacity(0.7) : Color.secondary.opacity(0.5))
                .frame(width: 2.5)
            Text(text.count > 60 ? String(text.prefix(60)) + "…" : text)
                .font(.caption2)
                .lineLimit(2)
                .foregroundStyle(msg.mine ? Color.white.opacity(0.85) : Color.secondary)
        }
        .padding(.vertical, 2).padding(.horizontal, 5)
        .background((msg.mine ? Color.white : Color.secondary).opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
    }

    var body: some View {
        HStack {
            if msg.mine { Spacer(minLength: 60) }
            VStack(alignment: msg.mine ? .trailing : .leading, spacing: 3) {
                if !msg.mine { Text(msg.label).font(.caption2).foregroundStyle(.secondary) }
                if msg.isRecalled {
                    Text("消息已撤回")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                } else if let card = msg.coin {
                    CoinCardView(card: card, state: coinState, mine: msg.mine,
                                 onClaim: { onClaimCoin?() },
                                 onRefresh: { onRefreshCoin?() })
                } else if showsMedia {
                    if let ctx = attachmentContext, let att = msg.att {
                        AttachmentMediaView(msg: msg, roomId: ctx.roomId, sessionKey: ctx.sessionKey,
                                            token: ctx.token, onShareFile: onShareFile)
                    } else {
                        Text(msg.text)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(Color(.systemGray6), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                } else {
                    VStack(alignment: .leading, spacing: 5) {
                        if let q = msg.quoteText, !q.isEmpty {
                            quoteHeader(q)
                        }
                        Text(msg.text)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(msg.mine ? Color.accentColor.opacity(0.9) : Color(.systemGray6), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .foregroundStyle(msg.mine ? .white : .primary)
                        .textSelection(.enabled)
                }
                HStack(spacing: 4) {
                    Text(TimeUtil.formatTime(msg.ts)).font(.caption2).foregroundStyle(Color(.tertiaryLabel))
                    if msg.mine {
                        Image(systemName: msg.isRead ? "checkmark.circle.fill" : "circle").font(.caption2)
                            .foregroundStyle(msg.isRead ? Color.accentColor : Color.secondary)
                    }
                }
                if !msg.reactions.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(msg.reactions, id: \.emoji) { r in
                            Button {
                                onReact?(r.emoji)
                            } label: {
                                Text("\(r.emoji) \(r.count)")
                                    .font(.caption2)
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Color.secondary.opacity(0.15), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .contextMenu {
                if msg.isRecalled {
                    // 已撤回: 不给复制/引用/转发
                } else {
                    if msg.text.count > 0 { Button { onCopy() } label: { Label("复制", systemImage: "doc.on.doc") } }
                    if msg.att?.mime.hasPrefix("image/") == true, let save = onSaveImage {
                        Button { save() } label: { Label("保存到相册", systemImage: "square.and.arrow.down.on.square") }
                    }
                    // 引用此消息 (仅非附件消息)
                    if msg.kind == "msg" {
                        Button { onQuote?(msg) } label: { Label("引用", systemImage: "quote.bubble") }
                    }
                    // 表情回应
                    if let onReact {
                        Menu {
                            ForEach(["👍", "❤️", "😂", "😮", "😢", "🎉"], id: \.self) { e in
                                Button(e) { onReact(e) }
                            }
                        } label: { Label("表情回应", systemImage: "face.smiling") }
                    }
                    Button { onStar() } label: { Label(isStarred ? "取消收藏" : "收藏", systemImage: isStarred ? "star.fill" : "star") }
                    if let onForward = onForward { Button { onForward() } label: { Label("转发", systemImage: "arrowshape.turn.up.right") } }
                    if msg.mine, !msg.isRecalled, let onRecall,
                       Int64(Date().timeIntervalSince1970 * 1000) - msg.ts <= 120_000 {
                        Button { onRecall() } label: { Label("撤回", systemImage: "arrow.uturn.backward") }
                    }
                }
                if msg.mine {
                    if let onDelete = onDelete { Button(role: .destructive) { onDelete() } label: { Label("删除", systemImage: "trash") } }
                }
            }
            if !msg.mine { Spacer(minLength: 60) }
        }
        .onTapGesture {
            if let mime = msg.att?.mime, mime.hasPrefix("audio/"), let fn = onPlayVoice { fn() }
        }
    }
}
// MARK: - 林币聊天卡片(转账=橙色 / 红包=红色)

/// kind=coin 的 E2EE 消息解密后的卡片:展示金额/留言/剩余份数,内置「领取」按钮。
/// 已领取 / 已过期 / 已抢完自动置灰;点卡片可拉单条接口刷新终态。
struct CoinCardView: View {
    let card: CoinCardInfo
    let state: CoinCardState?
    let mine: Bool
    let onClaim: () -> Void
    let onRefresh: () -> Void

    private var isTransfer: Bool { card.isTransfer }

    private var st: CoinCardState {
        if let state { return state }
        return CoinCardState(status: isTransfer ? "pending" : "active",
                             remainCount: card.count, myShare: nil, fromNick: nil,
                             amount: card.amount, count: card.count, note: card.note,
                             loaded: false)
    }

    private var title: String {
        let who = st.fromNick ?? card.fromId.map { "账号\($0)" } ?? "对方"
        if mine {
            return isTransfer ? "你发起的转账" : "你发出的红包(\(card.count ?? 0) 份)"
        }
        return isTransfer ? "\(who) 转账给你" : "\(who) 发出的红包(\(card.count ?? 0) 份)"
    }

    private var statusText: String {
        if isTransfer {
            switch st.status {
            case "claimed": return "已领取"
            case "expired", "refunded": return "已过期退回"
            default: return mine ? "待对方领取" : "待领取"
            }
        }
        if st.status == "refunded" { return "已过期退回" }
        if st.status == "finished" { return "已抢完" }
        if let r = st.remainCount, r <= 0 { return "已抢完" }
        return "剩 \(st.remainCount ?? card.count ?? 0) 份"
    }

    private var canClaim: Bool {
        guard !mine else { return false }
        if isTransfer {
            return st.status == "pending" || st.status == "unknown"
        }
        if st.myShare != nil { return false }
        if st.status == "finished" || st.status == "refunded" { return false }
        if let r = st.remainCount, r <= 0 { return false }
        return true
    }

    private var buttonTitle: String {
        if mine { return isTransfer ? "等待对方领取" : "等待群成员领取" }
        if isTransfer { return st.transferButtonTitle }
        return st.redpackButtonTitle
    }

    private var gradient: LinearGradient {
        isTransfer
            ? LinearGradient(colors: [Color(red: 1.00, green: 0.62, blue: 0.20),
                                      Color(red: 0.94, green: 0.43, blue: 0.09)],
                             startPoint: .topLeading, endPoint: .bottomTrailing)
            : LinearGradient(colors: [Color(red: 0.88, green: 0.29, blue: 0.26),
                                      Color(red: 0.67, green: 0.12, blue: 0.15)],
                             startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: isTransfer ? "arrow.left.arrow.right.circle.fill" : "gift.circle.fill")
                    .font(.system(size: 18, weight: .semibold))
                Text(isTransfer ? "林币转账" : "林币红包")
                    .font(.footnote.weight(.semibold))
                Spacer(minLength: 4)
                Text(statusText)
                    .font(.caption2)
                    .opacity(0.9)
            }
            Text(title)
                .font(.caption)
                .opacity(0.95)
                .lineLimit(2)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text("\(card.amount)")
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text("林币").font(.caption2)
            }
            if let note = card.note, !note.isEmpty {
                Text(note).font(.caption2).opacity(0.9).lineLimit(2)
            }
            if !isTransfer, let share = st.myShare {
                Text("你抢到 \(share) 林币")
                    .font(.caption2.weight(.semibold))
                    .opacity(0.95)
            }
            Button(action: onClaim) {
                Text(buttonTitle)
                    .font(.footnote.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(Color.white.opacity(canClaim ? 0.95 : 0.32), in: Capsule())
                    .foregroundStyle(canClaim ? (isTransfer ? Color.orange : Color.red)
                                              : Color.white.opacity(0.9))
            }
            .buttonStyle(.plain)
            .disabled(!canClaim)
        }
        .padding(12)
        .frame(width: 248, alignment: .leading)
        .background(gradient, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .foregroundStyle(.white)
        .contentShape(Rectangle())
        .onTapGesture { onRefresh() }
        .accessibilityElement(children: .combine)
    }
}
