import AppKit
import Carbon

/// Read Excel's workbook model. A local window URL alone cannot show outstanding edits.
/// Use the running PID and noninteractive events so a probe cannot launch Excel.
func excelInventory(_ target: NSAppleEventDescriptor) throws -> String {
    guard AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, false) == noErr else {
        throw Failure("Excel Automation access is required to inspect workbooks")
    }

    func specifier(_ kind: OSType, _ form: OSType, _ key: NSAppleEventDescriptor,
                   in container: NSAppleEventDescriptor) throws -> NSAppleEventDescriptor {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(NSAppleEventDescriptor(typeCode: kind), forKeyword: UInt32(keyAEDesiredClass))
        record.setDescriptor(NSAppleEventDescriptor(enumCode: form), forKeyword: UInt32(keyAEKeyForm))
        record.setDescriptor(key, forKeyword: UInt32(keyAEKeyData))
        record.setDescriptor(container, forKeyword: UInt32(keyAEContainer))
        guard let object = record.coerce(toDescriptorType: typeObjectSpecifier) else {
            throw Failure("Cannot build the Excel workbook query")
        }
        return object
    }

    // Excel.sdef identifies workbook as 'X141', path as '1289', and saved as '1842'.
    let books = try specifier(0x58313431, UInt32(formAbsolutePosition), NSAppleEventDescriptor(enumCode: UInt32(kAEAll)),
                              in: NSAppleEventDescriptor.null())
    let count = NSAppleEventDescriptor(eventClass: kAECoreSuite, eventID: kAECountElements,
                                       targetDescriptor: target, returnID: -1, transactionID: 0)
    count.setParam(NSAppleEventDescriptor.null(), forKeyword: keyDirectObject)
    count.setParam(NSAppleEventDescriptor(typeCode: 0x58313431), forKeyword: keyAEObjectClass)
    let counted = try count.sendEvent(options: [.waitForReply, .neverInteract], timeout: 2)
    guard (counted.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value ?? 0) == 0,
          let total = counted.paramDescriptor(forKeyword: keyDirectObject),
          total.descriptorType == typeSInt32 || total.descriptorType == typeSInt16 else {
        throw Failure("Excel could not count open workbooks")
    }
    if total.int32Value == 0 { return "0 open" }
    func values(_ property: OSType) throws -> [NSAppleEventDescriptor] {
        let object = try specifier(cProperty, UInt32(formPropertyID), NSAppleEventDescriptor(typeCode: property), in: books)
        let event = NSAppleEventDescriptor(eventClass: kAECoreSuite, eventID: kAEGetData,
                                           targetDescriptor: target, returnID: -1, transactionID: 0)
        event.setParam(object, forKeyword: keyDirectObject)
        let reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 2)
        let code = reply.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value ?? 0
        guard code == 0, let list = reply.paramDescriptor(forKeyword: keyDirectObject),
              list.descriptorType == typeAEList else { throw Failure("Excel workbook query failed (\(code))") }
        return try (0..<list.numberOfItems).map {
            guard let item = list.atIndex($0 + 1) else { throw Failure("Incomplete Excel workbook list") }
            return item
        }
    }
    func names() throws -> [String] {
        try values(pName).map {
            guard let name = $0.stringValue, !name.isEmpty else { throw Failure("Unreadable workbook name") }
            return name
        }
    }
    let before = try names()
    let paths = try values(0x31323839)
    let saved = try values(0x31383432)
    guard before.count == Int(total.int32Value), try names() == before, Set(before).count == before.count,
          before.count == paths.count, before.count == saved.count else {
        throw Failure("Excel workbook inventory changed during the probe")
    }
    var clean = 0, edited = 0, untitled = 0, unresolved = 0
    for (path, flag) in zip(paths, saved) {
        guard [typeUnicodeText, typeUTF8Text, typeChar, typeUTF16ExternalRepresentation].contains(path.descriptorType),
              let text = path.stringValue else { unresolved += 1; continue }
        if text.isEmpty { untitled += 1; continue }
        guard [typeBoolean, typeTrue, typeFalse].contains(flag.descriptorType) else { unresolved += 1; continue }
        if flag.booleanValue { clean += 1 } else { edited += 1 }
    }
    return "\(clean) saved, \(edited) with unsaved changes, \(untitled) never saved, \(unresolved) unresolved"
}
