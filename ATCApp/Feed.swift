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
        Feed(name: "羽田 Tower", mount: "rjtt_twr"),
        Feed(name: "羽田 Ground / Delivery", mount: "rjtt_gnd"),
        Feed(name: "羽田 Approach / Departure", mount: "rjtt_app"),
        Feed(name: "成田 Tower", mount: "rjaa_twr"),
        Feed(name: "成田 Ground", mount: "rjaa_gnd"),
        Feed(name: "成田 Approach", mount: "rjaa_app"),
    ]
}
