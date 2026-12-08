import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 文字起こしのウィンドウの中身。
@MainActor
final class TranscriptViewModel: ObservableObject {

    typealias Turn = Transcript.Turn

    let videoURL: URL
    @Published private(set) var transcript: Transcript?

    init(videoURL: URL) {
        self.videoURL = videoURL
        reload()
    }

    func reload() {
        transcript = HistoryStore.shared.loadTranscript(for: videoURL)
    }

    var turns: [Turn] {
        transcript?.groupedTurns() ?? []
    }

    func color(for key: String) -> Color {
        guard let transcript, let index = transcript.speakers.firstIndex(where: { $0.key == key }) else { return .secondary }
        if transcript.speakers[index].isMe { return .red }
        let palette: [Color] = [.blue, .orange, .green, .purple, .pink, .teal, .brown, .indigo]
        let others = transcript.speakers.filter { !$0.isMe }
        let position = others.firstIndex { $0.key == key } ?? index
        return palette[position % palette.count]
    }

    // MARK: 編集

    /// 話者に名前をつける。声紋があり、登録を選んだときは保存して、次の会議から自動でその名前にする。
    func rename(_ key: String, to newName: String, registersVoiceprint: Bool) {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, var transcript, let index = transcript.speakers.firstIndex(where: { $0.key == key }) else { return }

        var speaker = transcript.speakers[index]
        speaker.name = name
        if speaker.isMe {
            Preferences.ownSpeakerName = name
        } else if registersVoiceprint, let embedding = speaker.embedding {
            let id = VoiceprintStore.shared.register(name: name, embedding: embedding, existingID: speaker.voiceprintID)
            speaker.voiceprintID = id
            let videoURL = videoURL
            let snapshot = transcript
            Task { await VoiceprintStore.shared.attachSample(to: id, from: videoURL, transcript: snapshot, speakerKey: key) }
        }
        transcript.speakers[index] = speaker
        save(transcript)
    }

    /// 発言の話者を付け替える（話者分離の聞き間違いを直す）。
    func reassign(_ turn: Turn, to key: String) {
        guard var transcript else { return }
        let ids = Set(turn.segmentIDs)
        for index in transcript.segments.indices where ids.contains(transcript.segments[index].id) {
            transcript.segments[index].speakerKey = key
        }
        save(transcript)
    }

    private func save(_ transcript: Transcript) {
        self.transcript = transcript
        HistoryStore.shared.saveTranscript(transcript, for: videoURL)
    }

    // MARK: 書き出し

    var title: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy/MM/dd HH:mm"
        let date = (try? videoURL.resourceValues(forKeys: [.creationDateKey]))?.creationDate
        return "会議の記録" + (date.map { "（\(formatter.string(from: $0))）" } ?? "")
    }

    func copyAll() {
        guard let transcript else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(transcript.exported(as: .text, title: title), forType: .string)
        HUDPresenter.show("文字起こしをコピーしました", symbolName: "doc.on.doc.fill")
    }

    func export(_ format: Transcript.ExportFormat) {
        guard let transcript else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = videoURL.deletingPathExtension().lastPathComponent + "." + format.fileExtension
        panel.allowedContentTypes = [UTType(filenameExtension: format.fileExtension) ?? .plainText]
        panel.directoryURL = Preferences.lastSaveDirectory
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try transcript.exported(as: format, title: title).write(to: url, atomically: true, encoding: .utf8)
            Preferences.lastSaveDirectory = url.deletingLastPathComponent()
            HUDPresenter.show("書き出しました", symbolName: "checkmark.circle.fill")
        } catch {
            AlertPresenter.showError(error, title: "書き出せませんでした")
        }
    }
}

struct TranscriptView: View {

    @ObservedObject var model: TranscriptViewModel
    @ObservedObject var coordinator = TranscriptionCoordinator.shared

    @State private var editingKey: String?
    @State private var draftName = ""
    @State private var registersVoiceprint = true
    @State private var confirmsRedo = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .frame(minWidth: 520, minHeight: 420)
    }

    private var job: TranscriptionCoordinator.Job? {
        coordinator.job(for: model.videoURL)
    }

    @ViewBuilder
    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.title).font(.system(size: 14, weight: .semibold))
                    if let transcript = model.transcript {
                        Text("\(transcript.engine)・\(TranscriptionLanguage(rawValue: transcript.language)?.title ?? transcript.language)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if model.transcript != nil, job == nil {
                    Button {
                        model.copyAll()
                    } label: {
                        Label("コピー", systemImage: "doc.on.doc")
                    }
                    Menu {
                        ForEach(Transcript.ExportFormat.allCases) { format in
                            Button(format.title) { model.export(format) }
                        }
                    } label: {
                        Label("書き出す", systemImage: "square.and.arrow.up")
                    }
                    .fixedSize()
                    Button {
                        confirmsRedo = true
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("文字起こしをやり直す（名前をつけた話者や直した内容は消えます）")
                }
            }

            if let transcript = model.transcript, !transcript.speakers.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(transcript.speakers) { speaker in
                            speakerChip(speaker)
                        }
                    }
                }
                Text("名前をクリックすると変えられます。相手に名前をつけると声紋を覚え、次の会議から自動でその名前になります。")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            if let notes = model.transcript?.notes, !notes.isEmpty {
                ForEach(notes, id: \.self) { note in
                    Label(note, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                }
            }
        }
        .padding(12)
        .confirmationDialog("文字起こしをやり直しますか？", isPresented: $confirmsRedo, titleVisibility: .visible) {
            Button("やり直す", role: .destructive) { TranscriptionCoordinator.shared.transcribe(model.videoURL) }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("つけた名前（登録した声紋は残ります）や、付け替えた話者は元に戻ります。")
        }
    }

    private func speakerChip(_ speaker: Transcript.Speaker) -> some View {
        Button {
            draftName = speaker.name
            registersVoiceprint = speaker.embedding != nil
            editingKey = speaker.key
        } label: {
            HStack(spacing: 5) {
                Circle().fill(model.color(for: speaker.key)).frame(width: 8, height: 8)
                Text(speaker.name).font(.system(size: 12, weight: .medium))
                if speaker.voiceprintID != nil {
                    Image(systemName: "waveform.badge.checkmark")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .help("声紋を登録済み")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(Color.primary.opacity(0.06)))
        }
        .buttonStyle(.plain)
        .popover(isPresented: Binding(
            get: { editingKey == speaker.key },
            set: { if !$0 { editingKey = nil } }
        )) {
            VStack(alignment: .leading, spacing: 10) {
                Text(speaker.isMe ? "自分の名前" : "この話者の名前").font(.system(size: 12, weight: .semibold))
                TextField("名前", text: $draftName)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
                    .onSubmit { commitRename(speaker) }
                if speaker.isMe {
                    Text("マイクの声です。次からもこの名前を使います。")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                } else if speaker.embedding != nil {
                    Toggle("声紋を覚えて、次の会議から自動でこの名前にする", isOn: $registersVoiceprint)
                        .font(.system(size: 11))
                }
                HStack {
                    Spacer()
                    Button("キャンセル") { editingKey = nil }
                    Button("OK") { commitRename(speaker) }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(14)
        }
    }

    private func commitRename(_ speaker: Transcript.Speaker) {
        model.rename(speaker.key, to: draftName, registersVoiceprint: registersVoiceprint)
        editingKey = nil
    }

    @ViewBuilder
    private var content: some View {
        if let job {
            VStack(spacing: 12) {
                Spacer()
                Text(job.phase + "…").font(.system(size: 13, weight: .medium))
                if let progress = job.progress {
                    ProgressView(value: progress).frame(width: 280)
                    Text("\(Int(progress * 100))%").font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
                Text("Mac の中だけで処理しています。このウィンドウを閉じても続きます。")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                Button("中止") { TranscriptionCoordinator.shared.cancel(model.videoURL) }
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else if let transcript = model.transcript {
            if transcript.segments.isEmpty {
                emptyMessage("発言が見つかりませんでした。", detail: "音が小さすぎるか、設定の言語（\(TranscriptionLanguage(rawValue: transcript.language)?.title ?? transcript.language)）と違う言葉の可能性があります。")
            } else {
                turnList(transcript)
            }
        } else {
            VStack(spacing: 12) {
                Spacer()
                Image(systemName: "text.bubble").font(.system(size: 32)).foregroundStyle(.secondary)
                Text("この動画はまだ文字起こししていません").font(.system(size: 13, weight: .medium))
                Text("\(SpeechEngine.name) で書き起こし、相手の声は \(SpeakerDiarizer.engineName) で話者ごとに分けます。\nどちらも Mac の中だけで処理し、音声を外へ送りません。")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("文字起こしを始める") { TranscriptionCoordinator.shared.transcribe(model.videoURL) }
                    .buttonStyle(.borderedProminent)
                Spacer()
            }
            .frame(maxWidth: .infinity)
            .padding()
        }
    }

    private func emptyMessage(_ title: String, detail: String) -> some View {
        VStack(spacing: 8) {
            Spacer()
            Text(title).font(.system(size: 13, weight: .medium))
            Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding()
    }

    private func turnList(_ transcript: Transcript) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(model.turns) { turn in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Button(Transcript.clock(turn.start)) {
                            VideoEditorWindowController.present(url: model.videoURL, at: turn.start)
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 11, design: .monospaced))
                        .frame(width: 58, alignment: .trailing)
                        .help("動画エディタでこの位置を開く")

                        VStack(alignment: .leading, spacing: 2) {
                            Text(transcript.speakerName(for: turn.speakerKey))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(model.color(for: turn.speakerKey))
                            Text(turn.text)
                                .font(.system(size: 13))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .contextMenu {
                        Menu("話者を変更") {
                            ForEach(transcript.speakers) { speaker in
                                Button(speaker.name) { model.reassign(turn, to: speaker.key) }
                                    .disabled(speaker.key == turn.speakerKey)
                            }
                        }
                    }
                }
            }
            .padding(14)
        }
    }
}

/// 文字起こしのウィンドウ。動画ごとに 1 つ。
@MainActor
final class TranscriptWindowController: NSWindowController, NSWindowDelegate {

    private static var controllers: [URL: TranscriptWindowController] = [:]

    private let model: TranscriptViewModel

    static func isOpen(for url: URL) -> Bool {
        controllers[url.standardizedFileURL] != nil
    }

    /// 開く。まだ文字起こししておらず処理中でもなければ、文字起こしを始める。
    static func show(for url: URL, startsIfNeeded: Bool = false) {
        let key = url.standardizedFileURL
        if startsIfNeeded,
           HistoryStore.shared.loadTranscript(for: key) == nil,
           TranscriptionCoordinator.shared.job(for: key) == nil {
            TranscriptionCoordinator.shared.transcribe(key)
        }

        let controller = controllers[key] ?? {
            let controller = TranscriptWindowController(url: key)
            controllers[key] = controller
            return controller
        }()
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    static func reload(for url: URL) {
        controllers[url.standardizedFileURL]?.model.reload()
    }

    private init(url: URL) {
        model = TranscriptViewModel(videoURL: url)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 620, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "文字起こし"
        window.subtitle = url.lastPathComponent
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: TranscriptView(model: model))
        window.setContentSize(CGSize(width: 620, height: 640))
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func windowWillClose(_ notification: Notification) {
        Self.controllers[model.videoURL] = nil
    }
}

/// 動画エディタのツールバーに置く「文字起こし」ボタン。処理中は進み具合を出す。
struct TranscriptToolbarButton: View {

    let videoURL: URL
    @ObservedObject private var coordinator = TranscriptionCoordinator.shared

    var body: some View {
        Button {
            TranscriptWindowController.show(for: videoURL, startsIfNeeded: true)
        } label: {
            if let job = coordinator.job(for: videoURL) {
                Label(job.progress.map { "文字起こし中 \(Int($0 * 100))%" } ?? "文字起こし中…", systemImage: "waveform")
            } else {
                Label("文字起こし", systemImage: "text.bubble")
            }
        }
        .fixedSize()
        .instantTooltip(
            title: "文字起こし",
            detail: "話した内容を書き起こし、相手の声は話者ごとに分けます。Mac の中だけで処理します。"
        )
    }
}
