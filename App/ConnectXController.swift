import Foundation
import Observation
import PowerCore
import PowerShared

enum ConnectXPower: Equatable {
    case on, off, unknown
}

struct ConnectXState: Equatable {
    var power: ConnectXPower = .unknown
    var linkUp: Bool?
    var speedMbps: Int?
    var error: String?
}

/// Manages the complete ConnectX-7 adapter, not just its Ethernet interfaces.
@MainActor
@Observable
final class ConnectXController {
    private(set) var states: [SparkID: ConnectXState] = [:]
    private(set) var isChanging = false
    private let simulate: Bool
    @ObservationIgnored var configuration: () -> AppConfig
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    init(simulate: Bool, configuration: @escaping () -> AppConfig) {
        self.simulate = simulate
        self.configuration = configuration
        if simulate {
            states = Dictionary(uniqueKeysWithValues: SparkID.allCases.map {
                ($0, ConnectXState(power: .on, linkUp: true, speedMbps: 200_000))
            })
        }
    }

    func start() {
        guard loop == nil, !simulate else { return }
        loop = Task { [weak self] in
            while let self, !Task.isCancelled {
                await self.refresh()
                try? await Task.sleep(for: .seconds(20))
            }
        }
    }

    func refresh() async {
        guard !simulate, !isChanging else { return }
        let version = generation
        let config = configuration()
        async let a = Self.read(config.spark(.a))
        async let b = Self.read(config.spark(.b))
        let result = await (a, b)
        guard !isChanging, version == generation else { return }
        states[.a] = result.0
        states[.b] = result.1
    }

    func setEnabled(_ enabled: Bool) async {
        guard !isChanging else { return }
        isChanging = true
        generation += 1
        if simulate {
            for id in SparkID.allCases {
                states[id] = ConnectXState(power: enabled ? .on : .off,
                                           linkUp: enabled, speedMbps: enabled ? 200_000 : nil)
            }
            isChanging = false
            return
        }
        let config = configuration()
        var failures: [SparkID: String] = [:]
        // Do not leave the second node unattempted if the first fails. The operation is
        // idempotent, so either button can also recover a partially changed pair.
        for id in SparkID.allCases {
            let result = await Self.command(config.spark(id), enabled: enabled)
            if let error = result { failures[id] = error }
        }
        // The hot-plug handler can return before the link finishes training.
        try? await Task.sleep(for: .seconds(3))
        async let a = Self.read(config.spark(.a))
        async let b = Self.read(config.spark(.b))
        let result = await (a, b)
        states[.a] = result.0
        states[.b] = result.1
        for id in SparkID.allCases {
            if let error = failures[id] {
                states[id, default: ConnectXState()].error = error
            } else if let state = states[id], state.power != (enabled ? .on : .off), state.error == nil {
                states[id]?.error = "The adapter did not reach the requested state."
            }
        }
        isChanging = false
    }

    private static let statusScript = """
    state=/sys/devices/platform/MTKP0001:00/pcie_hotplug/debug_state
    [ -r "$state" ] || { echo 'ConnectX hot-plug state is unavailable.' >&2; exit 1; }
    value=$(cat "$state") || exit 1
    devices=$(lspci -Dn -d 15b3:1021) || exit 1
    count=$(printf '%s\\n' "$devices" | grep -c . || true)
    echo "state=$value"
    echo "count=$count"
    for dir in /sys/class/net/*; do
      [ -r "$dir/device/vendor" ] || continue
      [ "$(cat "$dir/device/vendor")" = 0x15b3 ] || continue
      [ "$(cat "$dir/device/device" 2>/dev/null)" = 0x1021 ] || continue
      carrier=$(cat "$dir/carrier" 2>/dev/null || echo 0)
      speed=$(cat "$dir/speed" 2>/dev/null || echo 0)
      echo "port=$carrier,$speed"
    done
    """

    private static func read(_ config: SparkConfig) async -> ConnectXState {
        guard let args = arguments(config) else { return ConnectXState(error: "Set a valid SSH host and user for this Spark.") }
        let result = await run(args + ["bash -s"], input: Data(statusScript.utf8), timeout: .seconds(25))
        guard result.succeeded else { return ConnectXState(error: detail(result)) }
        var power: ConnectXPower = .unknown
        var state: String?
        var count: Int?
        var carrier = false
        var speed: Int?
        var sawPort = false
        for line in result.stdout.split(separator: "\n") {
            if line.hasPrefix("state=") { state = String(line.dropFirst(6)) }
            if line.hasPrefix("count=") { count = Int(line.dropFirst(6)) }
            if line.hasPrefix("port=") {
                let parts = line.dropFirst(5).split(separator: ",")
                if parts.count == 2 {
                    sawPort = true
                    if parts[0] == "1" {
                        carrier = true
                        if let value = Int(parts[1]), value > 0 { speed = max(speed ?? 0, value) }
                    }
                }
            }
        }
        if state == "0", count == 0 { power = .off }
        if state == "1", let count, count > 0 { power = .on }
        if power == .unknown { return ConnectXState(error: "ConnectX state is changing or could not be determined.") }
        return ConnectXState(power: power, linkUp: power == .on && sawPort ? carrier : nil, speedMbps: speed)
    }

    private static func command(_ config: SparkConfig, enabled: Bool) async -> String? {
        guard let args = arguments(config) else { return "Set a valid SSH host and user for this Spark." }
        let action = enabled ? "plug-in" : "removal"
        // NVIDIA's handler removes PCI devices downstream of these two root ports.
        // Refuse to run if a future hardware configuration includes anything else.
        let script = """
        set -eu
        [ -r /sys/devices/platform/MTKP0001:00/pcie_hotplug/debug_state ] || { echo 'ConnectX hot-plug controller not found.' >&2; exit 1; }
        [ -x /opt/nvidia/dgx-spark-mlnx-hotplug/mtk-hotplug-handler.sh ] || { echo 'ConnectX hot-plug handler not found.' >&2; exit 1; }
        for domain in 0000 0002; do
          devices=$(lspci -Dn -s "$domain::") || exit 1
          unexpected=$(printf '%s\\n' "$devices" | awk 'NF >= 3 && !($1 ~ /^(0000|0002):00:00\\.0$/ && $2 == "0604:" && $3 == "10de:22ce") && !($1 ~ /^(0000|0002):01:00\\.[01]$/ && $2 == "0200:" && $3 == "15b3:1021") {print}')
          [ -z "$unexpected" ] || { echo 'Unexpected PCI device in ConnectX domains; refusing to change the adapter.' >&2; exit 1; }
        done
        sudo -n /opt/nvidia/dgx-spark-mlnx-hotplug/mtk-hotplug-handler.sh \(action)
        """
        let result = await run(args + ["bash -s"], input: Data(script.utf8), timeout: .seconds(120))
        return result.succeeded ? nil : detail(result)
    }

    private static func arguments(_ config: SparkConfig) -> [String]? {
        // Match the connections used by the existing health and speed probes.
        let syncConfig = ("~/Library/Application Support/NVIDIA/Sync/config/ssh_config" as NSString).expandingTildeInPath
        if FileManager.default.fileExists(atPath: syncConfig) {
            let host = config.id == .a ? "joe-spark-1" : "joe-spark-2"
            return ["-F", syncConfig, "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", host]
        }
        let host = config.sshHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let user = config.sshUser.trimmingCharacters(in: .whitespacesAndNewlines)
        let validHost = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-:")
        let validUser = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard !host.isEmpty, !host.hasPrefix("-"), host.unicodeScalars.allSatisfy(validHost.contains),
              !user.isEmpty, !user.hasPrefix("-"), user.unicodeScalars.allSatisfy(validUser.contains),
              (1...65535).contains(config.sshPort) else { return nil }
        return ["-o", "BatchMode=yes", "-o", "ConnectTimeout=8", "-p", String(config.sshPort), "\(user)@\(host)"]
    }

    private static func run(_ args: [String], input: Data? = nil, timeout: Duration) async -> ProcessResult {
        (try? await ProcessRunner.run("/usr/bin/ssh", args, input: input, timeout: timeout))
            ?? ProcessResult(status: 1, stdout: "", stderr: "Couldn't run SSH.", timedOut: false)
    }

    private static func detail(_ result: ProcessResult) -> String {
        if result.timedOut { return "SSH timed out; the adapter state may have changed. Refresh to check." }
        let text = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "SSH command failed (\(result.status))." : String(text.prefix(350))
    }
}
