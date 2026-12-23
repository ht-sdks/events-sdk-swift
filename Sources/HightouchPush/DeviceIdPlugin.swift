import Foundation
import Hightouch

/// Stamps this install's `device_id` onto every analytics event at `context.htevents.device_id`
/// (flattened to `context_htevents_device_id` in warehouse tables), preserving `context.device.id`.
///
/// Registered on the underlying `Analytics` instance by `HightouchPush.initialize(...)`.
/// An unavailable ID (for example, before first unlock) is omitted. Mobile token
/// redaction still applies even when there's no ID.
final class DeviceIdPlugin: Plugin {
    // DeviceToken is a `.before` plugin and may be installed *after* this plugin
    // on a legacy-to-Mobile upgrade. Run after every `.before`, before destinations.
    let type = PluginType.enrichment
    weak var analytics: Analytics?
    private let lock = NSLock()
    private var context: () -> (deviceId: String?, redactToken: Bool) = { (HightouchPush.deviceId, false) }

    func bind(_ binding: MobileBinding, legacyStore: DeviceIdStore) {
        let selected = binding.key != nil || binding.reason != nil
        // A legacy configuration can still be waiting for decommission. Only
        // that configuration's epoch may delay its switch to the legacy store.
        let pending = !selected && binding.mobile ? binding.engine?.view.epoch : nil
        lock.lock()
        context = { [weak engine = binding.engine, key = binding.key] in
            if Bundle.main.bundlePath.hasSuffix(".appex") { return (nil, selected) }
            if selected {
                guard let key, let view = engine?.view, view.record?.environment.key == key else { return (nil, true) }
                return (view.deviceId, true)
            }
            if let pending, let view = engine?.view, view.epoch == pending, !view.legacy { return (nil, true) }
            return (legacyStore.getOrCreate(), false)
        }
        lock.unlock()
    }

    func execute<T: RawEvent>(event: T?) -> T? {
        guard var workingEvent = event, case .object(var context)? = workingEvent.context else { return event }
        lock.lock()
        let read = self.context
        lock.unlock()
        let binding = read()
        if let deviceId = binding.deviceId {
            var htevents = [String: JSON]()
            if case .object(let existing)? = context["htevents"] { htevents = existing }
            htevents["device_id"] = .string(deviceId)
            context["htevents"] = .object(htevents)
        }
        // Keep APNs delegation and the device-token plugin armed, but do
        // not forward a Mobile installation's address into the warehouse.
        if binding.redactToken, case .object(var device)? = context["device"], device["token"] != nil {
            device.removeValue(forKey: "token")
            context["device"] = .object(device)
        }
        workingEvent.context = .object(context)
        return workingEvent
    }
}
