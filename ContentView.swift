import SwiftUI

struct ContentView: View {
    @StateObject private var transcriber = Transcriber()
    @State private var selectedMount = Feed.presets[0].mount
    @State private var customMount = ""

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

                    Button("ログ消去") { transcriber.clearLog() }
                        .buttonStyle(.bordered)
                }

                // Level meter: -60 dB .. 0 dB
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

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(transcriber.lines.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(.body, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            if !transcriber.partial.isEmpty {
                                Text(transcriber.partial)
                                    .font(.system(.body, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id("partial")
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .onChange(of: transcriber.lines.count) {
                        proxy.scrollTo("partial", anchor: .bottom)
                    }
                    .onChange(of: transcriber.partial) {
                        proxy.scrollTo("partial", anchor: .bottom)
                    }
                }
            }
            .padding()
            .navigationTitle("ATC文字起こし")
        }
    }

    private var meterFraction: Double {
        min(1, max(0, (transcriber.levelDB + 60) / 60))
    }
}
