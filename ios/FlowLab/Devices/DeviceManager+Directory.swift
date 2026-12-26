import CameraHub
import DeviceContracts
import Foundation

// The Device Manager as the hub sees it (CameraHub's `DeviceDirectory`): every remote request
// ends in one of these, never in a driver.
extension DeviceManager: DeviceDirectory {
    /// A page's "remote" press: the camera's button action, if the camera screen is showing.
    func cameraButton(_ name: String, by caller: (any DeviceCaller)?) -> Bool {
        guard let a = CameraInputAction(binding: name), cameraInput(a) else { return false }
        onBinding?("\(a.shown) · \(caller?.label ?? "remote")")
        return true
    }

    func motionOwnerJSON(_ deviceId: String) -> [String: Any]? { motionOwner(deviceId)?.json }

    var triggersJSON: [[String: Any]] {
        availableTriggers.map { t in
            ["kind": t.trigger.kind.rawValue, "device": t.trigger.device, "name": t.trigger.name, "label": t.label]
        }
    }
}
