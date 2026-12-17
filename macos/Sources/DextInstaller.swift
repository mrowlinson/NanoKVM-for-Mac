import Foundation
import SystemExtensions
import os.log

private let dextLog = OSLog(subsystem: "com.nanokvm.native", category: "DextInstaller")

extension Notification.Name {
    static let nanoKvmDextNeedsApproval = Notification.Name("NanoKVM.DextNeedsApproval")
    static let nanoKvmDextWillCompleteAfterReboot = Notification.Name("NanoKVM.DextWillCompleteAfterReboot")
    static let nanoKvmDextActivated = Notification.Name("NanoKVM.DextActivated")
}

final class DextInstaller: NSObject, OSSystemExtensionRequestDelegate {

    static let shared = DextInstaller()

    private static let dextIdentifier = "com.nanokvm.native.driver"

    private override init() {
        super.init()
        activate()
    }

    private func activate() {
        let bundle = Bundle.main
        os_log("DextInstaller: mainBundle = %{public}@", log: dextLog, bundle.bundlePath)
        let sysextPath = bundle.bundlePath + "/Contents/Library/SystemExtensions"
        var foundEmbedded = false
        var embeddedVersion: String?
        if let items = try? FileManager.default.contentsOfDirectory(atPath: sysextPath) {
            os_log("DextInstaller: SystemExtensions contents: %{public}@", log: dextLog, items.description)
            for item in items {
                let plistPath = sysextPath + "/" + item + "/Info.plist"
                if let data = FileManager.default.contents(atPath: plistPath),
                   let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                   let bundleId = plist["CFBundleIdentifier"] as? String {
                    os_log("DextInstaller: found extension '%{public}@' bundleID=%{public}@", log: dextLog, item, bundleId)
                    if bundleId == Self.dextIdentifier {
                        foundEmbedded = true
                        embeddedVersion = plist["CFBundleVersion"] as? String
                    }
                }
            }
        } else {
            os_log("DextInstaller: no SystemExtensions directory at %{public}@", log: dextLog, sysextPath)
        }

        // The swiftc build (build.command) embeds no dext and is ad-hoc signed
        // without the system-extension entitlement, so submitting an activation
        // request can only fail. Submit only when this bundle actually embeds
        // the dext (Xcode build); otherwise stay quiet and leave the helper
        // path that drives the live app completely untouched.
        guard foundEmbedded else {
            os_log("DextInstaller: no embedded %{public}@ in bundle — skipping activation request", log: dextLog, Self.dextIdentifier)
            return
        }

        // Skip the activation request only when an active instance is
        // already at the embedded version: submitting anyway makes
        // sysextd replace (restart) the dext process on ordinary
        // launches, which kills the app's in-flight startCapture and
        // churns the device claim. Ask sysextd itself (properties
        // request) instead of inspecting the staging directory.
        pendingEmbeddedVersion = embeddedVersion
        awaitingProperties = true
        let preq = OSSystemExtensionRequest.propertiesRequest(
            forExtensionWithIdentifier: Self.dextIdentifier,
            queue: .main
        )
        preq.delegate = self
        propertiesRequest = preq
        OSSystemExtensionManager.shared.submitRequest(preq)
        os_log("DextInstaller: submitted properties request for %{public}@", log: dextLog, Self.dextIdentifier)
    }

    private var awaitingProperties = false
    private var pendingEmbeddedVersion: String?
    // Identity refs so finish/fail callbacks log only for the request
    // they belong to (properties vs activation share this delegate).
    private weak var propertiesRequest: OSSystemExtensionRequest?
    private weak var activationRequest: OSSystemExtensionRequest?

    private func submitActivation() {
        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: Self.dextIdentifier,
            queue: .main
        )
        request.delegate = self
        activationRequest = request
        OSSystemExtensionManager.shared.submitRequest(request)
        os_log("DextInstaller: submitted activation request for %{public}@", log: dextLog, Self.dextIdentifier)
    }

    func request(_ request: OSSystemExtensionRequest, foundProperties properties: [OSSystemExtensionProperties]) {
        guard awaitingProperties else { return }
        awaitingProperties = false
        // Strict equality against an enabled, settled instance only.
        // Absent / outdated / disabled / uninstalling / awaiting
        // approval all fall through to submit (fail-open).
        let current = properties.contains {
            $0.bundleVersion == pendingEmbeddedVersion && $0.isEnabled &&
            !$0.isAwaitingUserApproval && !$0.isUninstalling
        }
        if current {
            os_log("DextInstaller: dext v%{public}@ already active — skipping activation request", log: dextLog, pendingEmbeddedVersion ?? "?")
            return
        }
        submitActivation()
    }

    // MARK: - OSSystemExtensionRequestDelegate

    func request(_ request: OSSystemExtensionRequest,
                 actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        // Same version already enabled: cancelling avoids a needless
        // dext restart + device-claim churn (the launch-churn problem
        // the properties gate exists to prevent).
        if existing.bundleVersion == ext.bundleVersion && existing.isEnabled {
            os_log("DextInstaller: existing dext already v%{public}@ — cancelling replacement", log: dextLog, existing.bundleShortVersion)
            return .cancel
        }
        os_log("DextInstaller: replacing existing dext (v%{public}@) with v%{public}@", log: dextLog, existing.bundleShortVersion, ext.bundleShortVersion)
        return .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        os_log("DextInstaller: waiting for user approval in System Settings > General > Login Items & Extensions", log: dextLog, type: .error)
        // Surface in-app instead of a silent black window (Opus-47
        // self-heal): AppDelegate shows a sheet with an Open Settings
        // button. Posted on the request's main queue.
        NotificationCenter.default.post(name: .nanoKvmDextNeedsApproval, object: nil)
    }

    func request(_ request: OSSystemExtensionRequest,
                 didFinishWithResult result: OSSystemExtensionRequest.Result) {
        guard request === activationRequest else {
            os_log("DextInstaller: finish callback for non-activation request — ignored", log: dextLog)
            return
        }
        switch result {
        case .completed:
            os_log("DextInstaller: dext activated successfully!", log: dextLog, type: .error)
            NotificationCenter.default.post(name: .nanoKvmDextActivated, object: nil)
        case .willCompleteAfterReboot:
            os_log("DextInstaller: dext will activate after reboot", log: dextLog, type: .error)
            NotificationCenter.default.post(name: .nanoKvmDextWillCompleteAfterReboot, object: nil)
        @unknown default:
            os_log("DextInstaller: unknown result: %{public}d", log: dextLog, type: .error, result.rawValue)
        }
    }

    func request(_ request: OSSystemExtensionRequest,
                 didFailWithError error: Error) {
        if request === propertiesRequest && awaitingProperties {
            // Properties query failed: fail open into activation.
            awaitingProperties = false
            os_log("DextInstaller: properties request failed (%{public}@) — submitting activation (fail-open)", log: dextLog, error.localizedDescription)
            submitActivation()
            return
        }
        let nsErr = error as NSError
        os_log("DextInstaller: activation FAILED: %{public}@", log: dextLog, type: .fault, error.localizedDescription)
        os_log("DextInstaller: error domain=%{public}@ code=%{public}d userInfo=%{public}@", log: dextLog, type: .fault, nsErr.domain, nsErr.code, nsErr.userInfo.description)
    }
}
