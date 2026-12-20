#if DEBUG && targetEnvironment(simulator)
import CoreFoundation
import SwiftUI

/// Test-only witness. No offsets, attachments, app defaults or engine state are written here.
/// Records a sampled, stationary prepend and two live layout changes, not frame pacing.
struct HistoryScrollProbe: UIViewRepresentable {
    static let run: String? = {
        guard UserDefaults.standard.string(forKey: "dshOpen") == "historyprobe",
              let value = ProcessInfo.processInfo.environment["FIREFLY_HISTORY_RUN"],
              UUID(uuidString: value) != nil else { return nil }
        return value
    }()

    let runID: String
    let model: SessionModel
    let box: TimelineScroll.Box
    let editing: Bool

    func makeUIView(context: Context) -> Meter {
        let meter = Meter()
        meter.isAccessibilityElement = true
        meter.accessibilityIdentifier = "Firefly.History." + runID
        meter.accessibilityLabel = "History probe"
        meter.isUserInteractionEnabled = false
        meter.observe(model: model, box: box)
        return meter
    }

    func updateUIView(_ meter: Meter, context: Context) { meter.editing = editing }

    static func dismantleUIView(_ meter: Meter, coordinator: ()) { meter.stop() }

    final class Meter: UIView {
        private weak var model: SessionModel?
        private weak var box: TimelineScroll.Box?
        private weak var watched: UIScrollView?
        private var samples: Task<Void, Never>?
        private var dragged = false
        private var panSerial = 0
        private var panEvent = -1
        private var panTime: TimeInterval?
        private var readyPoints = ""
        private var reportedPan = -1
        private var signalledPan = 0
        private var reportedTop = CGFloat.infinity
        private var phase = "boot"
        private var evidence = ""
        var editing = false

        private struct Origin {
            let key: NSString
            let rowY: CGFloat
            let offset: CGFloat
            let insets: UIEdgeInsets
            let size: CGSize
        }
        private var origin: Origin?
        private var growth: (bytes: Int, height: CGFloat)?

        func observe(model: SessionModel, box: TimelineScroll.Box) {
            self.model = model
            self.box = box
            box.historyMeter = self
            samples = Task { @MainActor [weak self] in
                while !Task.isCancelled, self != nil {
                    self?.sample()
                    do { try await Task.sleep(for: .milliseconds(80)) } catch { break }
                }
            }
        }

        func stop() {
            samples?.cancel()
            if box?.historyMeter === self { box?.historyMeter = nil }
            watched?.panGestureRecognizer.removeTarget(self, action: #selector(track(_:)))
        }

        @objc private func track(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .began { panSerial += 1 }
            panEvent = gesture.state.rawValue
            panTime = ProcessInfo.processInfo.systemUptime
            if gesture.state == .began || gesture.state == .ended ||
                gesture.state == .cancelled || gesture.state == .failed, let scroll = watched {
                print("Firefly history recognizer: uptime=\(ProcessInfo.processInfo.systemUptime), phase=\(phase), \(motion(scroll))")
            }
            if phase == "ready", gesture.state == .changed, gesture.translation(in: watched).y > 10 {
                dragged = true
            }
        }

        private func report(_ state: String, _ note: String = "") {
            phase = state
            accessibilityValue = "\(state)|\(note)|\(evidence)"
            // Wake the UI test only after publishing a stationary offer or page
            // transition. A pan ending while still decelerating is not an offer.
            if panSerial > signalledPan, let run = HistoryScrollProbe.run,
               state == "ready" || state == "top" || state == "inserting" || state == "reading" {
                let event = "Firefly.History.\(run).advance.\(panSerial)"
                signalledPan = panSerial
                let name = CFNotificationName(rawValue: event as CFString)
                CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), name, nil, nil, true)
            }
            if state == "failed" || state == "done" { stop() }
        }

        private func stationary(_ scroll: UIScrollView) -> Bool {
            !editing && !scroll.isTracking && !scroll.isDragging && !scroll.isDecelerating
        }

        // Offer another target only after the previous native gesture has settled.
        private func offerDrag(_ scroll: UIScrollView) {
            let remaining = scroll.contentOffset.y + scroll.adjustedContentInset.top
            guard stationary(scroll), remaining.isFinite,
                  reportedPan != panSerial || abs(remaining - reportedTop) > 0.5 else { return }
            reportedPan = panSerial
            reportedTop = remaining
            evidence = "\(remaining),\(panSerial)"
            report("ready", readyPoints)
            // The query observes only the DEBUG fixture's start point. It does not
            // inject input, change view state, or choose an easier gesture target.
            if let window {
                let p = readyPoints.split(separator: ",").compactMap { Double($0) }
                if p.count == 3 {
                    let hit = window.hitTest(CGPoint(x: p[0], y: p[1]), with: nil)
                    let kind = hit.map { String(describing: type(of: $0)) } ?? "none"
                    let inScroll = hit.map { $0 === scroll || $0.isDescendant(of: scroll) } ?? false
                    print("Firefly history offer: uptime=\(ProcessInfo.processInfo.systemUptime), \(motion(scroll)), startHit=\(kind), insideScroll=\(inScroll)")
                }
            }
        }

        private func motion(_ scroll: UIScrollView) -> String {
            let age = panTime.map { ProcessInfo.processInfo.systemUptime - $0 } ?? -1
            let top = scroll.contentOffset.y + scroll.adjustedContentInset.top
            return "pan=\(panSerial),state=\(scroll.panGestureRecognizer.state.rawValue),lastEvent=\(panEvent),age=\(age),tracking=\(scroll.isTracking),dragging=\(scroll.isDragging),decelerating=\(scroll.isDecelerating),editing=\(editing),top=\(top),lastOfferedTop=\(reportedTop)"
        }

        // Called inline after the real page reply, immediately before the old rows move.
        func willPrepend(in scroll: UIScrollView, key: NSString?, y: CGFloat) {
            guard (phase == "ready" || phase == "top"), let model, model.loadingOlder,
                  scroll === watched, dragged, stationary(scroll), let key, y.isFinite,
                  model.items.count == 30, model.items.first?.id == "u211",
                  model.items.contains(where: { $0.id == (key as String) }) else {
                return report("failed", "no stationary first-page anchor: phase=\(phase), dragged=\(dragged), stationary=\(stationary(scroll)), hasAnchor=\(key != nil), mountedScroll=\(scroll === watched), rows=\(self.model?.items.count ?? -1), loading=\(self.model?.loadingOlder ?? false), \(motion(scroll))")
            }
            origin = Origin(key: key, rowY: y, offset: scroll.contentOffset.y,
                            insets: scroll.adjustedContentInset, size: scroll.bounds.size)
            evidence = "anchor=\(key),before=\(y - scroll.contentOffset.y - scroll.adjustedContentInset.top),\(motion(scroll))"
            report("inserting")
        }

        func didTapBottom() {
            guard phase == "reading" else { return report("failed", "premature button action") }
            growth = nil
            report("returning")
        }

        private func sample() {
            guard let box, let model, let scroll = box.scrollView,
                  let window, scroll.window === window, window.windowScene?.activationState == .foregroundActive,
                  scroll.bounds.height > 0 else { return }
            if phase == "boot" {
                guard model.running, !model.live.isEmpty, model.items.count == 30,
                      model.items.first?.id == "u211", model.items.last?.id == "u240",
                      !model.hasMoreHistory, !model.loadingOlder, stationary(scroll),
                      atBottom(scroll), scroll.contentSize.height > scroll.bounds.height else { return }
                // The fixture's older page is delivered only after the initially empty
                // conversation has mounted and we can prove it starts at the bottom.
                // From this point the real visibility trigger and prepend are unmodified.
                guard model.debugExposeOlderHistory() else { return }
                watched = scroll
                scroll.panGestureRecognizer.addTarget(self, action: #selector(track(_:)))
                let rect = scroll.convert(scroll.bounds.inset(by: scroll.adjustedContentInset), to: window)
                let x = rect.minX + rect.width * 0.12
                readyPoints = "\(x),\(rect.minY + rect.height * 0.17),\(rect.minY + rect.height * 0.84)"
                offerDrag(scroll)
                return
            }
            guard scroll === watched else { return report("failed", "scroll view changed during \(phase)") }
            guard !editing else { return report("failed", "composer focused during \(phase)") }
            guard model.running else { return report("failed", "stream stopped during \(phase)") }
            guard case .text(_, let text)? = model.live.first, text.hasPrefix("Synthetic live output ") else {
                return report("failed", "missing synthetic text during \(phase)")
            }
            if phase == "ready" || phase == "top" {
                if model.loadingOlder || (dragged && stationary(scroll) && scroll.contentOffset.y + scroll.adjustedContentInset.top <= 36) {
                    report("top")
                } else if phase == "ready" {
                    offerDrag(scroll)
                }
                return
            }
            guard let origin, scroll.bounds.size == origin.size,
                  scroll.adjustedContentInset == origin.insets, model.items.count == 60,
                  model.items.first?.id == "u181", model.items.last?.id == "u240" else {
                return report("failed", "page or viewport changed")
            }
            let current = (bytes: text.utf8.count, height: scroll.contentSize.height)
            if phase == "returning" {
                guard stationary(scroll), atBottom(scroll) else { growth = nil; return }
                if let growth, current.bytes > growth.bytes, current.height > growth.height + 1 {
                    report("done", "follow=\(growth.bytes)->\(current.bytes),height=\(growth.height)->\(current.height)")
                } else if growth == nil { growth = current }
                return
            }

            guard stationary(scroll) else { return report("failed", "new gesture while settling: \(motion(scroll))") }
            // Compare the very same old ID, not the first visible ID after prepending.
            guard let y = box.adjustedRowY(origin.key, in: scroll), y - origin.rowY > 1 else {
                if growth != nil { report("failed", "lost original row") }
                return
            }
            let target = origin.offset + y - origin.rowY
            let minimum = -origin.insets.top
            let maximum = max(minimum, current.height - origin.size.height + origin.insets.bottom)
            let drift = abs(target - scroll.contentOffset.y)
            guard target >= minimum, target <= maximum, drift <= 1 else {
                return report("failed", "clamp or drift=\(drift)")
            }
            if let growth {
                if phase == "inserting", current.bytes > growth.bytes, current.height > growth.height + 1 {
                    evidence += ",liveDrift=\(drift),live=\(growth.bytes)->\(current.bytes),height=\(growth.height)->\(current.height)"
                    report("reading")
                }
            } else {
                evidence += ",settledDrift=\(drift)"
                growth = current
            }
        }

        private func atBottom(_ scroll: UIScrollView) -> Bool {
            abs(scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.maxY) <= 25
        }
    }
}
#endif
