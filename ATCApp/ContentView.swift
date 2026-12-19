import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var transcriber = Transcriber()
    @State private var selectedMount = Feed.presets[0].mount
    @State private var customMount = ""
    @State private var tab = 0  // 0: 文字起こし, 1: ログ
    @State private var copiedTab: Int?

    private var selectedFeed: Feed {
        if !customMount.trimmingCharacters(in: .whitespaces).isEmpty {
            let mount = customMount.trimmingCharacters(in: .whitespaces)
            return Feed(name: mount, mount: mount)
        }
        return Feed.presets.first { $0.mount == selectedMount } ?? Feed.presets[0]
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                Picker("フィード", selection: $selectedMount) {
                    ForEach(Feed.presets) { feed in
                        Text(feed.name).tag(feed.mount)
                    }
                }
                .pickerStyle(.menu)

                TextField("カスタム mount（例: rjtt_twr）", text: $customMount)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)

                HStack {
                    Button(transcriber.isRunning ? "停止" : "受信開始") {
                        if transcriber.isRunning {
                            transcriber.stop()
                        } else {
                            transcriber.start(feed: selectedFeed)
                        }
                    }
                    .buttonStyle(.borderedProminent)

                    Toggle("モニター", isOn: $transcriber.monitorOn)
                        .fixedSize()

                    Spacer()

                    Button("消去") { transcriber.clearLog() }
                        .buttonStyle(.bordered)
                }

                // Level meter: -60 dB .. 0 dB (AGC-normalized level)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.secondary.opacity(0.25))
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.green)
                            .frame(width: geo.size.width * meterFraction)
                    }
                }
                .frame(height: 10)

                Text("\(transcriber.status)  \(Int(transcriber.levelDB)) dB")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack {
                    Picker("表示", selection: $tab) {
                        Text("文字起こし").tag(0)
                        Text("ログ").tag(1)
                    }
                    .pickerStyle(.segmented)

                    Button {
                        copyCurrentTab()
                    } label: {
                        Label(copiedTab == tab ? "コピー済み" : "コピー",
                              systemImage: copiedTab == tab
                                  ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.bordered)
                    .fixedSize()
                }

                if tab == 0 {
                    lineList(transcriber.transcriptLines,
                             showPartial: true, scrollID: "transcriptBottom")
                } else {
                    lineList(transcriber.diagLines,
                             showPartial: false, scrollID: "diagBottom")
                }
            }
            .padding()
            .navigationTitle("ATC文字起こし")
        }
    }

    @ViewBuilder
    private func lineList(_ lines: [String], showPartial: Bool,
                          scrollID: String) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if showPartial, !transcriber.partial.isEmpty {
                        Text(transcriber.partial)
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Color.clear.frame(height: 1).id(scrollID)
                }
                .padding(.vertical, 4)
            }
            .onChange(of: lines.count) {
                proxy.scrollTo(scrollID, anchor: .bottom)
            }
            .onChange(of: transcriber.partial) {
                if showPartial { proxy.scrollTo(scrollID, anchor: .bottom) }
            }
            .onAppear {
                proxy.scrollTo(scrollID, anchor: .bottom)
            }
        }
    }

    private func copyCurrentTab() {
        let lines = tab == 0 ? transcriber.transcriptLines : transcriber.diagLines
        UIPasteboard.general.string = lines.joined(separator: "\n")
        copiedTab = tab
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if copiedTab == tab { copiedTab = nil }
        }
    }

    private var meterFraction: Double {
        min(1, max(0, (transcriber.levelDB + 60) / 60))
    }
}
