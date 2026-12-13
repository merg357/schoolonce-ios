import Foundation
import UIKit
import WebKit
import Capacitor
import UserNotifications
import StoreKit

/// SchoolOnceBridgePlugin — iOS counterpart of the Android shell's native
/// surface for SchoolOnce: `BillingBridge` (Play Billing) + `AndroidBridge`
/// (saveTextFile / saveBlob / setSubScreen) + `NotificationBridge` (v1.1
/// on-device class reminders) + `ReviewBridge` (v1.1 in-app review). A
/// document-start user script defines all four objects with the exact
/// JS-facing names/signatures the shipped web core calls; StoreKit 2
/// (product schoolonce_pro_unlock, $0.99 non-consumable) backs billing,
/// and state is pushed through `window.__onBilling` as a JSON string in
/// the Android shape:
///   {"owned": <bool>, "status": ..., "price": "...", "debug": "..."}
/// Blob-anchor downloads (the core's backup-export fallback path) are
/// intercepted exactly like the Android shell's BLOB_SHIM and routed to
/// the share sheet via saveBlob. Safe-area insets are pushed through
/// `window.__setInsets`, mirroring the Android shell's CSS-var transport.
/// Class reminders: the page owns the timetable and pushes the whole
/// active class set on every change and at startup
/// (NotificationBridge.setClassReminders, JSON {classes:[...]}); native
/// mirrors the page's nextReminderFor()/classNext() rules — a class with
/// remindMin > 0 and a start time fires at (meeting-day start −
/// remindMin) on the next meeting day inside its term bounds — and
/// schedules one-shot UNCalendarNotificationTrigger requests for the
/// next 14 days (the Android shell arms only the single next alarm and
/// re-arms after each post; iOS has no equivalent background re-arm, so
/// the window is pre-scheduled and refreshed on every page push and app
/// resume). Notification copy mirrors the Android receiver: title
/// "Class coming up", body "<course> at <start>[ · <room>]".
/// notifyNow(title, text) posts an immediate notification (the page's
/// schedule-change notices). notificationsGranted() is the synchronous
/// cached value, refreshed natively and pushed through
/// `window.__onNotificationPermission` — the Android contract.
/// The core's promo-code entry is cut from the iOS copy (Jim's 2026-12-02
/// ruling: promo-code entry never ships on iOS), so the promo grant path
/// has no writer on this platform.
@objc(SchoolOnceBridgePlugin)
public class SchoolOnceBridgePlugin: CAPPlugin, CAPBridgedPlugin, UNUserNotificationCenterDelegate {

    public let identifier = "SchoolOnceBridgePlugin"
    public let jsName = "SchoolOnceBridge"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "billingBuy", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "billingRestore", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "billingRefresh", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "saveTextFile", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "saveBlob", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "notifSet", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "notifClear", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "notifNow", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "notifRequestPermission", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "notifRefreshGranted", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "reviewRequest", returnType: CAPPluginReturnPromise)
    ]

    private static let shimJS = #"""
(function(){
  if (window.BillingBridge) return;
  function plugin(){ return window.Capacitor && window.Capacitor.Plugins && window.Capacitor.Plugins.SchoolOnceBridge; }
  function callNative(name, opts){ var p = plugin(); if (p && p[name]) { try { var r = p[name](opts || {}); if (r && r.catch) r.catch(function(){}); } catch(e){} } }
  window.__soBillingState = '';
  window.BillingBridge = {
    getState: function(){ callNative('billingRefresh', {}); return window.__soBillingState || ''; },
    refresh: function(){ callNative('billingRefresh', {}); },
    buy: function(){ callNative('billingBuy', {}); },
    restore: function(){ callNative('billingRestore', {}); }
  };
  window.AndroidBridge = {
    saveTextFile: function(name, content){ callNative('saveTextFile', {name: name || 'schoolonce-export.txt', content: content || ''}); },
    saveBlob: function(b64, name){ callNative('saveBlob', {base64: b64 || '', name: name || 'schoolonce-export.txt'}); },
    setSubScreen: function(sub){ window.__soSubScreen = sub; }
  };
  window.__soNotifGranted = false;
  window.NotificationBridge = {
    setClassReminders: function(json){ callNative('notifSet', {json: json || '{}'}); },
    clearClassReminders: function(){ callNative('notifClear', {}); },
    notifyNow: function(title, text){ callNative('notifNow', {title: title || 'SchoolOnce', text: text || ''}); },
    notificationsGranted: function(){ callNative('notifRefreshGranted', {}); return !!window.__soNotifGranted; },
    requestNotificationPermission: function(){ callNative('notifRequestPermission', {}); }
  };
  window.ReviewBridge = {
    requestReview: function(){ callNative('reviewRequest', {}); }
  };
  // Blob-download shim — mirrors the Android shell's BLOB_SHIM exactly:
  // intercept <a download> clicks on blob: URLs and hand the bytes to native.
  function blobToB64(blob, cb){ var r = new FileReader(); r.onload = function(){ cb((r.result || '').split(',')[1] || ''); }; r.readAsDataURL(blob); }
  document.addEventListener('click', function(e){
    var a = e.target && e.target.closest ? e.target.closest('a[download]') : null;
    if (!a) return;
    var href = a.getAttribute('href') || '';
    if (href.indexOf('blob:') === 0) {
      e.preventDefault();
      fetch(href).then(function(r){ return r.blob(); }).then(function(b){
        blobToB64(b, function(b64){ try { window.AndroidBridge.saveBlob(b64, a.getAttribute('download') || 'schoolonce-export.txt'); } catch(x){} });
      }).catch(function(){});
    }
  }, true);
  // Safe-area insets -> the page's __setInsets transport (Android parity).
  function probeInsets(){ try {
    var d = document.createElement('div');
    d.style.cssText = 'position:fixed;top:0;left:0;width:0;visibility:hidden;padding-top:env(safe-area-inset-top,0px);padding-bottom:env(safe-area-inset-bottom,0px)';
    (document.documentElement || document.body).appendChild(d);
    var cs = getComputedStyle(d);
    var t = parseFloat(cs.paddingTop) || 0, b = parseFloat(cs.paddingBottom) || 0;
    d.remove();
    if (window.__setInsets) window.__setInsets(Math.round(t), Math.round(b));
  } catch(e){} }
  document.addEventListener('DOMContentLoaded', function(){ probeInsets(); setTimeout(probeInsets, 600); });
  window.addEventListener('resize', probeInsets);
})();
"""#

    private let store = StoreKitManager()
    private let reminderPrefix = "so.class."
    private let nowPrefix = "so.now."

    override public func load() {
        if let webView = bridge?.webView {
            webView.configuration.userContentController.addUserScript(
                WKUserScript(source: SchoolOnceBridgePlugin.shimJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        store.onState = { [weak self] json in self?.pushBilling(json) }
        store.onToast = { [weak self] msg in self?.toast(msg) }
        store.refresh()
        UNUserNotificationCenter.current().delegate = self
        refreshNotifGranted(push: false)
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
        for delay in [2.0, 5.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.pushBilling(self.store.stateJSON())
            }
        }
    }

    @objc private func appDidBecomeActive() {
        store.refresh()
        refreshNotifGranted(push: true)
        eval("window.__onNativeResume&&window.__onNativeResume()")
    }

    private func eval(_ js: String) {
        DispatchQueue.main.async { [weak self] in
            self?.bridge?.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    private func jsStringLiteral(_ s: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [s]),
              let arr = String(data: data, encoding: .utf8),
              arr.count >= 2 else { return "\"\"" }
        return String(arr.dropFirst().dropLast())
    }

    private func pushBilling(_ json: String) {
        eval("window.__soBillingState=\(jsStringLiteral(json));window.__onBilling&&window.__onBilling(\(jsStringLiteral(json)))")
    }

    private func toast(_ msg: String) {
        eval("window.toast&&window.toast(\(jsStringLiteral(msg)))")
    }

    @objc func billingBuy(_ call: CAPPluginCall) { store.buy(); call.resolve() }
    @objc func billingRestore(_ call: CAPPluginCall) { store.restore(); call.resolve() }
    @objc func billingRefresh(_ call: CAPPluginCall) { store.refresh(); call.resolve() }

    private func presentShare(items: [Any], _ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let vc = self?.bridge?.viewController else { call.resolve(); return }
            let activity = UIActivityViewController(activityItems: items, applicationActivities: nil)
            if let pop = activity.popoverPresentationController {
                pop.sourceView = vc.view
                pop.sourceRect = CGRect(x: vc.view.bounds.midX, y: vc.view.bounds.midY, width: 0, height: 0)
            }
            vc.present(activity, animated: true, completion: nil)
            call.resolve()
        }
    }

    @objc func saveTextFile(_ call: CAPPluginCall) {
        let name = call.getString("name") ?? "schoolonce-export.txt"
        let content = call.getString("content") ?? ""
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            presentShare(items: [url], call)
        } catch {
            presentShare(items: [content], call)
        }
    }

    @objc func saveBlob(_ call: CAPPluginCall) {
        let name = call.getString("name") ?? "schoolonce-export.txt"
        let base64 = call.getString("base64") ?? ""
        guard let data = Data(base64Encoded: base64) else {
            presentShare(items: [base64], call)
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            presentShare(items: [url], call)
        } catch {
            call.resolve()
        }
    }

    // MARK: - NotificationBridge (on-device class reminders)

    private func refreshNotifGranted(push: Bool) {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let granted = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            DispatchQueue.main.async {
                self?.eval("window.__soNotifGranted=\(granted ? "true" : "false")")
                if push {
                    self?.eval("window.__onNotificationPermission&&window.__onNotificationPermission(\(granted ? "true" : "false"))")
                }
            }
        }
    }

    @objc func notifRefreshGranted(_ call: CAPPluginCall) {
        refreshNotifGranted(push: false)
        call.resolve()
    }

    @objc func notifRequestPermission(_ call: CAPPluginCall) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] _, _ in
            self?.refreshNotifGranted(push: true)
        }
        call.resolve()
    }

    private func clearClassReminders() {
        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { [reminderPrefix] requests in
            let ids = requests.map { $0.identifier }.filter { $0.hasPrefix(reminderPrefix) }
            center.removePendingNotificationRequests(withIdentifiers: ids)
        }
    }

    @objc func notifClear(_ call: CAPPluginCall) {
        clearClassReminders()
        call.resolve()
    }

    @objc func notifNow(_ call: CAPPluginCall) {
        let title = call.getString("title") ?? "SchoolOnce"
        let text = call.getString("text") ?? ""
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = text
        content.sound = .default
        let id = nowPrefix + String(Int(Date().timeIntervalSince1970 * 1000))
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: id, content: content, trigger: nil),
            withCompletionHandler: nil)
        call.resolve()
    }

    @objc func notifSet(_ call: CAPPluginCall) {
        let json = call.getString("json") ?? "{}"
        clearClassReminders()
        guard let data = json.data(using: .utf8),
              let wrap = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let classes = wrap["classes"] as? [[String: Any]], !classes.isEmpty else {
            call.resolve()
            return
        }
        // Mirror the page's classNext()/nextReminderFor() rules over the
        // next 14 days: class active, remindMin > 0, a start time, the
        // meeting day (weekdays are JS getDay 0=Sun..6=Sat) inside the
        // term bounds, fire time = start - remindMin, strictly after now.
        let cal = Calendar.current
        let now = Date()
        let dayFmt = DateFormatter()
        dayFmt.calendar = cal
        dayFmt.locale = Locale(identifier: "en_US_POSIX")
        dayFmt.dateFormat = "yyyy-MM-dd"
        var fires: [(Date, String, String)] = [] // (fire, course, body)
        for c in classes {
            if let active = c["active"] as? Bool, !active { continue }
            let remind = (c["remindMin"] as? NSNumber)?.intValue ?? 0
            guard remind > 0,
                  let start = c["start"] as? String, start.count >= 5,
                  let weekdays = c["weekdays"] as? [NSNumber], !weekdays.isEmpty else { continue }
            let parts = start.split(separator: ":")
            guard parts.count == 2, let hh = Int(parts[0]), let mm = Int(parts[1]),
                  (0...23).contains(hh), (0...59).contains(mm) else { continue }
            let course = (c["course"] as? String) ?? "Class"
            let room = (c["room"] as? String) ?? ""
            let termStart = (c["termStart"] as? String).flatMap { $0.isEmpty ? nil : dayFmt.date(from: $0) }
            let termEnd = (c["termEnd"] as? String).flatMap { $0.isEmpty ? nil : dayFmt.date(from: $0) }
            for dayOffset in 0..<14 {
                guard let day = cal.date(byAdding: .day, value: dayOffset, to: now) else { continue }
                let dayStart = cal.startOfDay(for: day)
                if let ts = termStart, dayStart < cal.startOfDay(for: ts) { continue }
                if let te = termEnd, dayStart > cal.startOfDay(for: te) { continue }
                let jsDay = cal.component(.weekday, from: day) - 1 // 0=Sun..6=Sat
                guard weekdays.contains(NSNumber(value: jsDay)) else { continue }
                var comps = cal.dateComponents([.year, .month, .day], from: day)
                comps.hour = hh
                comps.minute = mm
                comps.second = 0
                guard let startDate = cal.date(from: comps),
                      let fire = cal.date(byAdding: .minute, value: -remind, to: startDate),
                      fire > now else { continue }
                let body = course + " at " + start + (room.isEmpty ? "" : " · " + room)
                fires.append((fire, course, body))
            }
        }
        fires.sort { $0.0 < $1.0 }
        let center = UNUserNotificationCenter.current()
        for (fire, _, body) in fires.prefix(64) {
            let content = UNMutableNotificationContent()
            content.title = "Class coming up"
            content.body = body
            content.sound = .default
            let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: fire)
            let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
            let id = reminderPrefix + String(Int(fire.timeIntervalSince1970))
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger), withCompletionHandler: nil)
        }
        call.resolve()
    }

    public func userNotificationCenter(_ center: UNUserNotificationCenter,
                                       willPresent notification: UNNotification,
                                       withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    // MARK: - ReviewBridge (gated in-app review prompt)

    @objc func reviewRequest(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            if let scene = self?.bridge?.viewController?.view.window?.windowScene {
                SKStoreReviewController.requestReview(in: scene)
            }
            self?.eval("window.__onReviewResult&&window.__onReviewResult(true)")
        }
        call.resolve()
    }
}
