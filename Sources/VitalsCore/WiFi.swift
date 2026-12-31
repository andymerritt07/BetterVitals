import CoreWLAN
import Foundation

public struct WiFiSnapshot: Sendable, Equatable {
    public var interface: String
    public var powerOn: Bool
    public var associated: Bool
    /// nil without Location permission; macOS does not say why.
    public var ssid: String?
    public var bssid: String?
    public var rssi: Int
    public var noise: Int
    public var txRate: Double
    public var channel: Int
    public var band: String
    public var width: String
    public var phy: String
    public var security: String
    public var country: String?
    public var snr: Int? { rssi != 0 && noise != 0 ? rssi - noise : nil }
}

public struct ScannedNetwork: Sendable, Identifiable, Equatable {
    public var id: Int
    public var ssid: String?
    public var bssid: String?
    public var rssi: Int
    public var channel: Int
    public var band: String
    public var width: String
    public var security: String
    public var phy = "—"
    public var beacon = BeaconInfo()
    public var streams: Int { beacon.streams ?? 0 }
    public var utilization: Double { beacon.utilization ?? -1 }
    public var clients: Int { beacon.clients ?? -1 }
}

public enum WiFi {
    // Separate queues: a scan blocks for seconds and must not delay RSSI sampling.
    private static let sampleQueue = DispatchQueue(label: "vitals.wifi.sample", qos: .utility)
    private static let scanQueue = DispatchQueue(label: "vitals.wifi.scan", qos: .userInitiated)

    /// nil when the Mac has no Wi-Fi interface.
    public static func sample() async -> WiFiSnapshot? {
        await withCheckedContinuation { c in
            sampleQueue.async {
                guard let i = CWWiFiClient.shared().interface(), let name = i.interfaceName else { return c.resume(returning: nil) }
                let ch = i.wlanChannel(), rssi = i.rssiValue(), power = i.powerOn()
                c.resume(returning: WiFiSnapshot(
                    interface: name, powerOn: power, associated: power && ch != nil && rssi != 0,
                    ssid: i.ssid(), bssid: i.bssid(), rssi: rssi, noise: i.noiseMeasurement(), txRate: i.transmitRate(),
                    channel: ch?.channelNumber ?? 0, band: band(ch), width: width(ch),
                    phy: phy(i.activePHYMode().rawValue), security: security(i.security()), country: i.countryCode()))
            }
        }
    }

    public static func scan() async -> Result<[ScannedNetwork], Store.Failure> {
        await withCheckedContinuation { c in
            scanQueue.async {
                guard let i = CWWiFiClient.shared().interface() else {
                    return c.resume(returning: .failure(.init(description: "No Wi-Fi interface")))
                }
                do {
                    let found = try i.scanForNetworks(withSSID: nil).sorted { $0.rssiValue > $1.rssiValue }
                    c.resume(returning: .success(found.enumerated().map { n, w in
                        ScannedNetwork(id: n, ssid: w.ssid, bssid: w.bssid, rssi: w.rssiValue,
                                       channel: w.wlanChannel?.channelNumber ?? 0, band: band(w.wlanChannel),
                                       width: width(w.wlanChannel), security: security(of: w), phy: generation(w),
                                       beacon: w.informationElementData.map { BeaconInfo(elements: [UInt8]($0)) } ?? BeaconInfo())
                    }))
                } catch { c.resume(returning: .failure(.init(description: error.localizedDescription))) }
            }
        }
    }

    /// MCS is not in CoreWLAN; System Information reports it. Slow, so only used while the Wi-Fi screen is open.
    public static func mcsIndex(interface: String) async -> Int? {
        let r = await Shell.run("/usr/sbin/system_profiler", ["SPAirPortDataType", "-json"], timeout: 30)
        guard let root = try? JSONSerialization.jsonObject(with: Data(r.output.utf8)) as? [String: Any],
              let first = (root["SPAirPortDataType"] as? [[String: Any]])?.first,
              let list = first["spairport_airport_interfaces"] as? [[String: Any]],
              let me = list.first(where: { $0["_name"] as? String == interface }),
              let cur = me["spairport_current_network_information"] as? [String: Any] else { return nil }
        return cur["spairport_network_mcs"] as? Int
    }

    static func band(_ c: CWChannel?) -> String {
        switch c?.channelBand {
        case .band2GHz: "2.4 GHz"; case .band5GHz: "5 GHz"; case .band6GHz: "6 GHz"; default: "—"
        }
    }

    static func width(_ c: CWChannel?) -> String {
        switch c?.channelWidth {
        case .width20MHz: "20 MHz"; case .width40MHz: "40 MHz"; case .width80MHz: "80 MHz"; case .width160MHz: "160 MHz"
        default: "—"
        }
    }

    static func generation(_ n: CWNetwork) -> String {
        for (raw, name) in [(7, "Wi-Fi 7"), (6, "Wi-Fi 6"), (5, "Wi-Fi 5"), (4, "Wi-Fi 4")] {
            if let m = CWPHYMode(rawValue: raw), n.supportsPHYMode(m) { return name }
        }
        return "Older"
    }

    static func phy(_ raw: Int) -> String {
        let names = [1: "802.11a", 2: "802.11b", 3: "802.11g", 4: "802.11n (Wi-Fi 4)", 5: "802.11ac (Wi-Fi 5)",
                     6: "802.11ax (Wi-Fi 6)", 7: "802.11be (Wi-Fi 7)"]
        return names[raw] ?? "—"
    }

    static func security(_ s: CWSecurity) -> String {
        switch s {
        case .none: "Open"; case .WEP: "WEP"; case .dynamicWEP: "Dynamic WEP"
        case .wpaPersonal: "WPA Personal"; case .wpaPersonalMixed: "WPA/WPA2 Personal"
        case .wpa2Personal, .personal: "WPA2 Personal"; case .wpaEnterprise: "WPA Enterprise"
        case .wpaEnterpriseMixed: "WPA/WPA2 Enterprise"; case .wpa2Enterprise, .enterprise: "WPA2 Enterprise"
        case .wpa3Personal: "WPA3 Personal"; case .wpa3Enterprise: "WPA3 Enterprise"
        case .wpa3Transition: "WPA2/WPA3 Personal"; case .OWE: "Enhanced Open"; case .oweTransition: "Enhanced Open (transition)"
        default: "Unknown"
        }
    }

    static func security(of n: CWNetwork) -> String {
        let order: [CWSecurity] = [.wpa3Transition, .wpa3Personal, .wpa3Enterprise, .wpa2Enterprise, .wpa2Personal,
                                   .wpaEnterpriseMixed, .wpaPersonalMixed, .wpaEnterprise, .wpaPersonal, .OWE, .oweTransition,
                                   .WEP, .none]
        return order.first { n.supportsSecurity($0) }.map(security) ?? "Unknown"
    }
}
