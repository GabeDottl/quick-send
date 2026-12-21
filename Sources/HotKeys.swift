// Global hotkeys through Carbon RegisterEventHotKey, which needs no Accessibility permission.
import Carbon.HIToolbox
import Foundation

var hotKeyActions: [UInt32: () -> Void] = [:]

@discardableResult
func registerHotKey(_ id: UInt32, key: Int, modifiers: Int, action: @escaping () -> Void)
  -> EventHotKeyRef?
{
  var ref: EventHotKeyRef?
  let status = RegisterEventHotKey(
    UInt32(key), UInt32(modifiers), EventHotKeyID(signature: 0x5433_5153, id: id),
    GetApplicationEventTarget(), 0, &ref)
  guard status == noErr else {
    log("hotkey \(id) is taken by another app (OSStatus \(status))")
    return nil
  }
  hotKeyActions[id] = action
  return ref
}

func unregisterHotKey(_ id: UInt32, _ ref: inout EventHotKeyRef?) {
  if let ref { UnregisterEventHotKey(ref) }
  ref = nil
  hotKeyActions[id] = nil
}

func installHotKeyHandler() {
  var eventType = EventTypeSpec(
    eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
  InstallEventHandler(
    GetApplicationEventTarget(),
    { _, event, _ in
      var id = EventHotKeyID()
      GetEventParameter(
        event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
        MemoryLayout<EventHotKeyID>.size, nil, &id)
      if let action = hotKeyActions[id.id] { DispatchQueue.main.async(execute: action) }
      return noErr
    }, 1, &eventType, nil, nil)
}
