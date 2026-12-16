import Foundation
import IOKit.hid

/// Lights the Caps Lock key while the microphone is on, without turning Caps Lock itself on. Some
/// keyboards don't allow it, and then nothing happens.
final class CapsLockLight: @unchecked Sendable {
  private let queue = DispatchQueue(label: "OpenDive caps lock light")
  private var manager: IOHIDManager?

  func set(_ on: Bool) {
    queue.async { [self] in
      if manager == nil {
        guard on else { return }
        let new = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let keyboards = [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: kHIDUsage_GD_Keyboard]
        IOHIDManagerSetDeviceMatching(new, keyboards as CFDictionary)
        let result = IOHIDManagerOpen(new, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else {
          Log.shared.add(.info, "The Caps Lock light can't be used here (\(String(UInt32(bitPattern: result), radix: 16)))")
          return
        }
        manager = new
      }
      guard let manager, let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { return }
      let light = [kIOHIDElementUsagePageKey: kHIDPage_LEDs, kIOHIDElementUsageKey: kHIDUsage_LED_CapsLock] as CFDictionary
      for device in devices {
        for element in IOHIDDeviceCopyMatchingElements(device, light, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement] ?? [] {
          IOHIDDeviceSetValue(device, element, IOHIDValueCreateWithIntegerValue(kCFAllocatorDefault, element, mach_absolute_time(), on ? 1 : 0))
        }
      }
      if !on {
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = nil
      }
    }
  }
}
