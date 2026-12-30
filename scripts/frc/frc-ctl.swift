import Foundation
import IOKit

func setEnableDither(_ enable: Bool) -> Int32 {
    var iterator = io_iterator_t()
    let ret = IOServiceGetMatchingServices(
        kIOMainPortDefault,
        IOServiceMatching("IOMobileFramebufferAP"),
        &iterator
    )
    guard ret == KERN_SUCCESS, iterator != IO_OBJECT_NULL else {
        fputs("frc-ctl: failed to find IOMobileFramebufferAP services\n", stderr)
        return 1
    }
    defer { IOObjectRelease(iterator) }

    let key = "enableDither" as CFString
    let targetVal: CFBoolean = enable ? kCFBooleanTrue : kCFBooleanFalse
    var count = 0

    while true {
        let service = IOIteratorNext(iterator)
        if service == IO_OBJECT_NULL { break }
        defer { IOObjectRelease(service) }

        let current = IORegistryEntrySearchCFProperty(
            service, kIOServicePlane, key, kCFAllocatorDefault, IOOptionBits(0)
        )
        if let cur = current, CFEqual(cur, targetVal) {
            count += 1
            continue
        }

        let kr = IORegistryEntrySetCFProperty(service, key, targetVal)
        if kr != KERN_SUCCESS {
            fputs("frc-ctl: IORegistryEntrySetCFProperty failed: \(String(cString: mach_error_string(kr)))\n", stderr)
            return 2
        }
        count += 1
    }

    if count == 0 {
        fputs("frc-ctl: no IOMobileFramebufferAP display services found\n", stderr)
        return 1
    }
    return 0
}

func getEnableDither() -> Bool? {
    var iterator = io_iterator_t()
    let ret = IOServiceGetMatchingServices(
        kIOMainPortDefault,
        IOServiceMatching("IOMobileFramebufferAP"),
        &iterator
    )
    guard ret == KERN_SUCCESS, iterator != IO_OBJECT_NULL else { return nil }
    defer { IOObjectRelease(iterator) }

    let key = "enableDither" as CFString
    while true {
        let service = IOIteratorNext(iterator)
        if service == IO_OBJECT_NULL { break }
        defer { IOObjectRelease(service) }

        if let val = IORegistryEntrySearchCFProperty(
            service, kIOServicePlane, key, kCFAllocatorDefault, IOOptionBits(0)
        ) as? Bool {
            return val
        }
    }
    return nil
}

let arg = CommandLine.arguments.dropFirst().first?.lowercased() ?? "status"

switch arg {
case "on", "enable", "true", "1":
    let rc = setEnableDither(true)
    if rc == 0 { print("enabled") }
    exit(rc)
case "off", "disable", "false", "0":
    let rc = setEnableDither(false)
    if rc == 0 { print("disabled") }
    exit(rc)
case "toggle":
    let current = getEnableDither() ?? true
    let next = !current
    let rc = setEnableDither(next)
    if rc == 0 { print(next ? "enabled" : "disabled") }
    exit(rc)
case "status":
    if let current = getEnableDither() {
        print(current ? "enabled" : "disabled")
        exit(0)
    } else {
        fputs("frc-ctl: unable to read enableDither\n", stderr)
        exit(1)
    }
default:
    fputs("Usage: frc-ctl [on|off|toggle|status]\n", stderr)
    exit(64)
}
