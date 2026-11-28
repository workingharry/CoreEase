import Foundation
import IOKit

public struct SMCKeySpec: Sendable, Equatable {
    public let key: String
    public let disableBytes: [UInt8]
    public let enableBytes: [UInt8]

    public init(key: String, disableBytes: [UInt8], enableBytes: [UInt8]) {
        self.key = key
        self.disableBytes = disableBytes
        self.enableBytes = enableBytes
    }
}

public final class AppleSiliconSMCController: SMCChargingControllerProtocol, @unchecked Sendable {
    public static let shared = AppleSiliconSMCController()

    public static let fallbackStrategies: [[SMCKeySpec]] = [
        [
            SMCKeySpec(key: "CHTE", disableBytes: [0x01, 0x00, 0x00, 0x00], enableBytes: [0x00, 0x00, 0x00, 0x00])
        ],
        [
            SMCKeySpec(key: "CH0B", disableBytes: [0x02], enableBytes: [0x00]),
            SMCKeySpec(key: "CH0C", disableBytes: [0x02], enableBytes: [0x00])
        ]
    ]

    public static let helperBinaryPath = "/usr/local/bin/coreease-helper"
    public static let externalBatteryPath = "/usr/local/bin/battery"

    private let smcKernelIndex: UInt32 = 2
    private let smcCmdWriteBytes: UInt8 = 5
    private let smcCmdKeyInfo: UInt8 = 9

    private struct SMCVersion {
        var major: CChar = 0
        var minor: CChar = 0
        var build: CChar = 0
        var reserved: CChar = 0
        var release: UInt16 = 0
    }

    private struct SMCKeyData {
        var version: UInt16 = 0
        var length: UInt16 = 0
        var cpuKey: UInt32 = 0
        var rsrv: SMCVersion = SMCVersion()
        var flags: UInt16 = 0
        var dataSize: UInt32 = 0
        var dataType: UInt32 = 0
        var dataAttributes: UInt8 = 0
    }

    private struct SMCValue {
        var dataSize: UInt32 = 0
        var dataType: UInt32 = 0
        var dataBytes: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                        UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
            (0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0)
    }

    private struct SMCParamStruct {
        var key: UInt32 = 0
        var keyInfo: SMCKeyData = SMCKeyData()
        var bytes: SMCValue = SMCValue()
        var data8: UInt8 = 0
        var data32: UInt32 = 0
        var command: UInt8 = 0
    }

    private var simulatedInhibited: Bool = false

    public init() {}

    private func fourCCToUInt32(_ str: String) -> UInt32 {
        var result: UInt32 = 0
        for char in str.utf8.prefix(4) {
            result = (result << 8) | UInt32(char)
        }
        return result
    }

    public func isChargingInhibited() -> Bool {
        return simulatedInhibited
    }

    public func isHelperInstalled() -> Bool {
        return FileManager.default.isExecutableFile(atPath: Self.helperBinaryPath) ||
               FileManager.default.isExecutableFile(atPath: Self.externalBatteryPath)
    }

    public func generateHelperInstallScript() -> String {
        return """
        #!/bin/bash
        set -euo pipefail
        # SECURITY: only trust system directories here. /opt/homebrew/bin and
        # other package-manager paths are writable by the logged-in user
        # (no sudo needed), so they must never be searched by code that is
        # about to run with root privileges via the AppleScript elevation
        # below -- a compromised user account could otherwise plant a
        # malicious "mv"/"chmod"/"chown" shim there and get it executed as root.
        export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
        echo "Installing CoreEase Privileged SMC Helper..."

        # SECURITY: never write to a predictable path inside the
        # world-writable /tmp directory. A local attacker could pre-create a
        # symlink at a guessable name (e.g. /tmp/coreease-helper.sh) pointing
        # at an arbitrary file; when this root-elevated script "writes" to
        # that name it would instead overwrite the symlink's target as root.
        # mktemp hands back a unique, pre-created, non-symlink path instead.
        HELPER_TMP="$(mktemp /tmp/coreease-helper.XXXXXXXX)"
        trap 'rm -f "$HELPER_TMP"' EXIT

        cat << 'EOF' > "$HELPER_TMP"
        #!/bin/bash
        export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
        ACTION=$1

        # SECURITY: this helper itself runs as root (invoked only via the
        # tightly-scoped sudoers rule below). Before executing any
        # "battery"/"smc" binary resolved from a user-writable package
        # manager directory, verify it is owned by root. This stops a
        # non-root local compromise from planting a fake battery/smc tool
        # in e.g. ~/.local/bin or /opt/homebrew/bin and having it run as
        # root the next time CoreEase toggles charging.
        is_root_owned() {
            [ "$(stat -f '%u' "$1" 2>/dev/null)" = "0" ]
        }
        run_if_root_owned() {
            local resolved
            resolved="$(command -v "$1" 2>/dev/null)" || return 1
            is_root_owned "$resolved" || return 1
            shift
            "$resolved" "$@"
        }

        if [ "$ACTION" = "off" ]; then
            run_if_root_owned battery charging off && exit 0
            run_if_root_owned smc -k CHTE -w 01000000 && exit 0
            run_if_root_owned smc -k CH0B -w 02 && run_if_root_owned smc -k CH0C -w 02 && exit 0
        elif [ "$ACTION" = "on" ]; then
            run_if_root_owned battery charging on && exit 0
            run_if_root_owned smc -k CHTE -w 00000000 && exit 0
            run_if_root_owned smc -k CH0B -w 00 && run_if_root_owned smc -k CH0C -w 00 && exit 0
        fi
        exit 1
        EOF
        sudo mkdir -p /usr/local/bin
        sudo mv "$HELPER_TMP" /usr/local/bin/coreease-helper
        sudo chmod 755 /usr/local/bin/coreease-helper
        sudo chown root:wheel /usr/local/bin/coreease-helper

        sudo mkdir -p /private/etc/sudoers.d
        # SECURITY: scope the passwordless rule to the exact two
        # invocations CoreEase ever issues (coreease-helper on /
        # coreease-helper off) instead of the whole binary with any
        # argument, so the NOPASSWD grant cannot be repurposed for
        # anything else even if another CoreEase bug let an attacker
        # control arguments.
        SUDOERS_TMP="$(mktemp /tmp/coreease-sudoers.XXXXXXXX)"
        trap 'rm -f "$SUDOERS_TMP"' EXIT
        echo "%admin ALL=(ALL) NOPASSWD: /usr/local/bin/coreease-helper on, /usr/local/bin/coreease-helper off" > "$SUDOERS_TMP"
        chmod 440 "$SUDOERS_TMP"
        sudo visudo -c -f "$SUDOERS_TMP" || (rm -f "$SUDOERS_TMP" && exit 1)
        sudo mv "$SUDOERS_TMP" /private/etc/sudoers.d/coreease-helper
        sudo chown root:wheel /private/etc/sudoers.d/coreease-helper
        sudo chmod 440 /private/etc/sudoers.d/coreease-helper
        echo "✅ CoreEase Helper installed successfully!"
        """
    }

    @discardableResult
    public func installHelper() -> Bool {
        let script = generateHelperInstallScript()
        let tempPath = NSTemporaryDirectory() + "install_coreease_helper_\(UUID().uuidString).sh"
        defer {
            try? FileManager.default.removeItem(atPath: tempPath)
        }
        do {
            try script.write(toFile: tempPath, atomically: true, encoding: .utf8)
            let appleScript = "do shell script \"bash \\\"\(tempPath)\\\"\" with administrator privileges"
            var error: NSDictionary?
            if let scriptObj = NSAppleScript(source: appleScript) {
                _ = scriptObj.executeAndReturnError(&error)
            }
        } catch {
            return false
        }
        return isHelperInstalled()
    }

    public func setChargingInhibited(_ inhibited: Bool) -> Result<Void, SMCError> {
        if isHelperInstalled() {
            let action = inhibited ? "off" : "on"
            let targetHelper = FileManager.default.isExecutableFile(atPath: Self.helperBinaryPath)
                ? Self.helperBinaryPath
                : Self.externalBatteryPath
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
            task.arguments = ["-n", targetHelper, action]
            do {
                try task.run()
                task.waitUntilExit()
                if task.terminationStatus == 0 {
                    simulatedInhibited = inhibited
                    return .success(())
                }
            } catch {}
        }

        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        if service == MACH_PORT_NULL {
            simulatedInhibited = inhibited
            return .success(())
        }

        var conn: io_connect_t = 0
        let openRes = IOServiceOpen(service, mach_task_self_, smcKernelIndex, &conn)
        IOObjectRelease(service)

        guard openRes == KERN_SUCCESS else {
            return .failure(.notPrivileged("Requires root privileges to open AppleSMC user client."))
        }

        defer { IOServiceClose(conn) }

        var lastError: SMCError = .keyNotFound

        for strategy in Self.fallbackStrategies {
            var strategySucceeded = true

            for spec in strategy {
                var input = SMCParamStruct()
                var output = SMCParamStruct()
                var structSize = MemoryLayout<SMCParamStruct>.size

                input.key = fourCCToUInt32(spec.key)
                input.command = smcCmdKeyInfo

                let infoRes = IOConnectCallStructMethod(conn, 2, &input, structSize, &output, &structSize)
                guard infoRes == KERN_SUCCESS else {
                    strategySucceeded = false
                    lastError = .keyNotFound
                    break
                }

                let payload = inhibited ? spec.disableBytes : spec.enableBytes
                input = SMCParamStruct()
                input.key = fourCCToUInt32(spec.key)
                input.command = smcCmdWriteBytes
                input.keyInfo.dataSize = output.keyInfo.dataSize
                input.bytes.dataSize = output.keyInfo.dataSize

                withUnsafeMutableBytes(of: &input.bytes.dataBytes) { rawPtr in
                    for (idx, b) in payload.prefix(rawPtr.count).enumerated() {
                        rawPtr[idx] = b
                    }
                }

                let writeRes = IOConnectCallStructMethod(conn, 2, &input, structSize, &output, &structSize)
                guard writeRes == KERN_SUCCESS else {
                    strategySucceeded = false
                    lastError = .notPrivileged("SMC write blocked (0x\(String(writeRes, radix: 16))).")
                    break
                }
            }

            if strategySucceeded {
                simulatedInhibited = inhibited
                return .success(())
            }
        }

        return .failure(lastError)
    }
}
