import Foundation

struct Feed: Identifiable, Hashable {
    let name: String
    /// LiveATC mount name, e.g. "rjtt_twr"
    let mount: String

    var id: String { mount }
    var url: URL {
        // nocache like the LiveATC web player, so a stale redirect is not reused.
        let stamp = Int(Date().timeIntervalSince1970)
        return URL(string: "https://d.liveatc.net/\(mount)?nocache=\(stamp)")!
    }

    static let presets: [Feed] = [
        // Combined stereo feed (Del/Twr/TCA/Gnd). Recognition receives the
        // downmixed buffer, so simultaneous L/R calls can garble each other.
        Feed(name: "羽田 Del / Twr / TCA / Gnd（全部乗せ）", mount: "rjtt_twr_tca"),
        Feed(name: "羽田 Tower", mount: "rjtt_twr"),
        Feed(name: "羽田 Ground / Delivery", mount: "rjtt_gnd"),
        Feed(name: "羽田 Approach / Departure", mount: "rjtt_app"),
        // Narita mounts verified against LiveATC listings 2026-12-18:
        // rjaa_gnd / rjaa_app do not exist.
        Feed(name: "成田 Tower（両滑走路）", mount: "rjaa_twr"),
        Feed(name: "成田 Tower A滑走路", mount: "rjaa_twr1"),
        Feed(name: "成田 Tower B滑走路", mount: "rjaa_twr2"),
        Feed(name: "成田 Ground 121.85", mount: "rjaa_gnd1"),
        Feed(name: "成田 Ground 121.95", mount: "rjaa_gnd2"),
        Feed(name: "成田 Approach", mount: "rjaa_app_s"),
    ]
}
