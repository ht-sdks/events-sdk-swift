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

    func execute<T: RawEvent>(event: T?) -> T? {
        guard var workingEvent = event else { return event }
        if var context = workingEvent.context?.dictionaryValue, let deviceId = HightouchPush.deviceId {
            context[keyPath: "htevents.device_id"] = deviceId
            do {
                workingEvent.context = try JSON(context)
            } catch {
                analytics?.reportInternalError(error)
            }
        }
        return workingEvent
    }
}
