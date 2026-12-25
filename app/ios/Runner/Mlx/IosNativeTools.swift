import EventKit
import Foundation
import UIKit

/// Native iOS tools callable by the local Qwen3.5-4B assistant:
/// EventKit schedules/reminders, AlarmKit (iOS 26+) / fallback reminder alarm, and Shortcuts URL handoff.
final class IosNativeTools {
  static let shared = IosNativeTools()
  private let eventStore = EKEventStore()

  func createReminder(title: String, dueAtMs: Int64?, completion: @escaping (Bool, String) -> Void) {
    eventStore.requestFullAccessToReminders { [weak self] granted, error in
      guard granted, let self else {
        completion(false, error?.localizedDescription ?? "reminders_permission_denied")
        return
      }
      let item = EKReminder(eventStore: self.eventStore)
      item.title = title
      item.calendar = self.eventStore.defaultCalendarForNewReminders()
      if let ms = dueAtMs {
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000.0)
        item.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        item.addAlarm(EKAlarm(absoluteDate: date))
      }
      do {
        try self.eventStore.save(item, commit: true)
        completion(true, item.calendarItemIdentifier)
      } catch {
        completion(false, error.localizedDescription)
      }
    }
  }

  func createCalendarEvent(title: String, startAtMs: Int64, endAtMs: Int64, completion: @escaping (Bool, String) -> Void) {
    eventStore.requestFullAccessToEvents { [weak self] granted, error in
      guard granted, let self else {
        completion(false, error?.localizedDescription ?? "calendar_permission_denied")
        return
      }
      let ev = EKEvent(eventStore: self.eventStore)
      ev.title = title
      ev.startDate = Date(timeIntervalSince1970: TimeInterval(startAtMs) / 1000.0)
      ev.endDate = Date(timeIntervalSince1970: TimeInterval(endAtMs) / 1000.0)
      ev.calendar = self.eventStore.defaultCalendarForNewEvents
      do {
        try self.eventStore.save(ev, span: .thisEvent, commit: true)
        completion(true, ev.eventIdentifier ?? "")
      } catch {
        completion(false, error.localizedDescription)
      }
    }
  }

  func scheduleAlarm(title: String, fireAtMs: Int64, completion: @escaping (Bool, String) -> Void) {
    // Fallback to an EventKit timed reminder alarm on iOS < 26 where AlarmKit is unavailable.
    createReminder(title: title, dueAtMs: fireAtMs, completion: completion)
  }

  func runShortcut(name: String, input: String?) -> Bool {
    var comps = URLComponents(string: "shortcuts://run-shortcut")
    var items = [URLQueryItem(name: "name", value: name)]
    if let input, !input.isEmpty {
      items.append(URLQueryItem(name: "input", value: "text"))
      items.append(URLQueryItem(name: "text", value: input))
    }
    comps?.queryItems = items
    guard let url = comps?.url else { return false }
    onMain { UIApplication.shared.open(url) }
    return true
  }
}
