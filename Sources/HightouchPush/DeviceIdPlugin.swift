import Foundation
import Hightouch

/// Stamps this install's `device_id` onto every analytics event at `context.htevents.device_id`
/// (flattened to `context_htevents_device_id` in warehouse tables), preserving `context.device.id`.
///
/// Registered on the underlying `Analytics` instance by `HightouchPush.initialize(...)`.
/// When `DeviceIdStore` returns `nil` (for example, before first unlock), the event is returned
/// unchanged so no empty `htevents` object is emitted.
final class DeviceIdPlugin: Plugin {
    let type = PluginType.before
    weak var analytics: Analytics?
    private let lock = NSLock()
    private var readID: () -> String? = { HightouchPush.deviceId }
    private var redactToken: () -> Bool = { false }

    func bind(redactToken: @escaping () -> Bool, _ readID: @escaping () -> String?) {
        lock.lock()
        self.readID = readID
        self.redactToken = redactToken
        lock.unlock()
    }

    func execute<T: RawEvent>(event: T?) -> T? {
        guard var workingEvent = event else { return event }
        lock.lock()
        let read = readID
        let redact = redactToken
        lock.unlock()
        if var context = workingEvent.context?.dictionaryValue {
            if let deviceId = read() { context[keyPath: "htevents.device_id"] = deviceId }
            // Keep APNs delegation and the device-token plugin armed, but do
            // not forward a Mobile installation's address into the warehouse.
            if redact(), var device = context["device"] as? [String: Any] {
                device.removeValue(forKey: "token")
                context["device"] = device
            }
            do {
                workingEvent.context = try JSON(context)
            } catch {
                analytics?.reportInternalError(error)
            }
        }
        return workingEvent
    }
}
