#if DEBUG && targetEnvironment(simulator)
import UIKit
import XCTest

/// Offline, disposable iPhone simulator only. No login, provider request,
/// question submission, or interaction with existing conversations.
final class VisualScreenTests: XCTestCase {
    @MainActor func testStudyLight() throws { try capture(question: false, dark: false) }
    @MainActor func testStudyDark() throws { try capture(question: false, dark: true) }
    @MainActor func testQuestionLight() throws { try capture(question: true, dark: false) }

    /// Exercise UIKit's overflow presentation, not just the action closures.
    @MainActor
    func testExpandedSelectionMenuOpensTurnUsage() throws {
        let app = XCUIApplication()
        let nonce = UUID().uuidString
        app.launchArguments = ["-dshOpen", "studylayout", "-dsh.lastPlace", "sessions",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["FIREFLY_VISUAL_RUN"] = nonce
        app.launch()
        var passed = false
        defer {
            if !passed {
                keep(XCTAttachment(screenshot: XCUIScreen.main.screenshot()), "selection-diagnostic")
                keep(XCTAttachment(string: app.debugDescription), "selection-hierarchy")
            }
            app.terminate()
        }
        let elements = app.descendants(matching: .any)
        let reply = app.textViews["Firefly.Fraction." + nonce]
        guard reply.waitForExistence(timeout: 60), reply.isHittable else {
            throw Rejected("Missing or covered offline study reply")
        }
        // The parent text view also contains a list and a fraction attachment.
        // Press the actual prose line instead of the middle of the whole view.
        let line = app.textViews.matching(NSPredicate(format: "label == %@", "如果判别式小于零，方程没有实数根。")).firstMatch
        guard line.waitForExistence(timeout: 8) else { throw Rejected("Missing selectable prose line") }
        let frame = line.frame
        let target = CGPoint(x: frame.minX + frame.width * 0.74, y: frame.midY)
        guard !frame.isEmpty, reply.frame.contains(target), app.frame.contains(target) else {
            throw Rejected("Selection point outside the study reply")
        }
        let selectionPoint = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: target.x, dy: target.y))
        selectionPoint.press(forDuration: 1.5)
        let copy = elements.matching(NSPredicate(format: "label == %@", "复制")).firstMatch
        guard copy.waitForExistence(timeout: 8), copy.isHittable else { throw Rejected("No selection menu") }
        // Tap the compact action through UIKit, with the production pasteboard writer.
        // Reopening on the same text also catches a stuck responder after menu dismissal.
        copy.tap()
        guard copy.waitForNonExistence(timeout: 6), app.state == .runningForeground,
              reply.exists, reply.isHittable else { throw Rejected("Compact copy did not return to the reply") }
        selectionPoint.press(forDuration: 1.5)
        guard copy.waitForExistence(timeout: 8), copy.isHittable else { throw Rejected("Cannot reselect after copying") }
        let usage = elements.matching(NSPredicate(format: "label BEGINSWITH %@", "用量 ")).firstMatch
        guard !usage.exists || !usage.isHittable else { throw Rejected("Usage already visible before expansion") }
        let row = copy.frame
        keep(XCTAttachment(screenshot: XCUIScreen.main.screenshot()), "selection-compact")
        // Match the overflow control in the same row, never the navigation bar's More button.
        let more = elements.matching(NSPredicate(format: "label CONTAINS %@ OR label CONTAINS[c] %@",
                                                 "更多", "more")).allElementsBoundByIndex.first {
            $0.frame.midX > row.midX && abs($0.frame.midY - row.midY) < 12 && $0.isHittable
        }
        if let more {
            more.tap()
        } else {
            // Some runtimes expose the chevron as an unlabelled end cap.
            let labels = ["复制", "全选", "引用", "重新生成", "分享为图片", "从这里分叉"]
            let buttons = elements.matching(NSPredicate(format: "label IN %@", labels as NSArray)).allElementsBoundByIndex
            let right = buttons.map(\.frame).filter { abs($0.midY - row.midY) < 12 }.map(\.maxX).max() ?? 0
            guard right > row.maxX, right + 17 < app.frame.maxX else { throw Rejected("Missing menu end cap") }
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: right + 17, dy: row.midY)).tap()
        }
        guard usage.waitForExistence(timeout: 6), usage.isHittable else { throw Rejected("Missing overflow usage action") }
        keep(XCTAttachment(screenshot: XCUIScreen.main.screenshot()), "selection-expanded")
        usage.tap()
        guard app.staticTexts["本轮用量"].waitForExistence(timeout: 8) else {
            throw Rejected("Expanded menu tap did not open the usage sheet")
        }
        keep(XCTAttachment(screenshot: XCUIScreen.main.screenshot()), "selection-usage")
        passed = true
    }

    @MainActor
    private func capture(question: Bool, dark: Bool) throws {
        let app = XCUIApplication()
        let nonce = UUID().uuidString
        let theme = dark ? "dark" : "light"
        let name = (question ? "question-" : "studylayout-") + theme
        app.launchArguments = ["-dshOpen", question ? "visualquestion" : "studylayout",
                               "-dsh.lastPlace", "sessions", "-dsh.theme.preference", theme,
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["FIREFLY_VISUAL_RUN"] = nonce
        app.launch()
        var passed = false
        defer {
            if !passed {
                keep(XCTAttachment(screenshot: XCUIScreen.main.screenshot()), name + "-diagnostic")
            }
            app.terminate()
        }

        let ready = question
            ? app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "改看精选页")).firstMatch
            : app.descendants(matching: .any)["Firefly.Fraction." + nonce]
        guard ready.waitForExistence(timeout: 60) else {
            throw Rejected("Missing question choice or rendered Chinese fraction attachment")
        }

        var previous: [CGRect]?
        var proof = ["\(name) nonce=\(nonce)"]
        for pass in 1...2 {
            guard app.state == .runningForeground, app.alerts.count == 0,
                  app.keyboards.count == 0, question || app.sheets.count == 0,
                  !app.staticTexts["Get Started"].exists, !app.buttons["Get Started"].exists,
                  !app.staticTexts["开始使用"].exists, !app.buttons["开始使用"].exists else {
                throw Rejected("Obscured, onboarding, keyboard or inactive")
            }

            let elements: [XCUIElement]
            if question {
                let prompt = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "你想怎么办")).firstMatch
                let submit = app.buttons["提交"]
                guard submit.exists, submit.isEnabled else { throw Rejected("Missing or disabled submit button") }
                elements = [app.staticTexts["抖音需要登录"], prompt, ready, submit]
            } else {
                let block = app.images.matching(NSPredicate(format: "label == %@", #"x = \frac{-b \pm \sqrt{\Delta}}{2a}"#)).firstMatch
                let text = ready.label + (ready.value as? String ?? "")
                guard text.contains("中文分式"), !text.contains(#"\frac"#) else {
                    throw Rejected("Missing accessible fraction context or raw TeX")
                }
                elements = [reading("求根公式怎么写", in: app), reading("先算判别式", in: app), block, ready]
                guard reading("没有实数根", in: app).isHittable,
                      reading("$HOME", in: app).isHittable else {
                    throw Rejected("Missing explanation or literal inline code")
                }
            }
            let viewport = app.frame
            var frames: [CGRect] = []
            for (index, element) in elements.enumerated() {
                guard element.exists, element.isHittable else { throw Rejected("Missing or covered region \(index)") }
                frames.append(element.frame)
            }
            guard Self.visible(frames, in: viewport, previous: previous) else {
                throw Rejected("Offscreen, clipped, overlapping or unstable layout: \(frames)")
            }
            previous = frames

            let shot = XCUIScreen.main.screenshot()
            let image = try XCTUnwrap(shot.image.cgImage)
            let mean = try Self.checkPixels(image, viewport: viewport, frames: frames, dark: dark)
            keep(XCTAttachment(screenshot: shot), pass == 1 ? name + "-first" : name)
            proof.append("sample=\(pass) meanGray=\(mean) viewport=\(viewport) frames=\(frames)")
        }
        keep(XCTAttachment(string: proof.joined(separator: "\n")), name + "-proof")
        passed = true
    }

    @MainActor
    private func reading(_ text: String, in app: XCUIApplication) -> XCUIElement {
        let predicate = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        let selectable = app.textViews.matching(predicate).firstMatch
        return selectable.exists ? selectable : app.staticTexts.matching(predicate).firstMatch
    }

    private func keep(_ attachment: XCTAttachment, _ name: String) {
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private struct Rejected: Error, CustomStringConvertible {
        let description: String
        init(_ reason: String) { description = reason }
    }

    private static func visible(_ frames: [CGRect], in viewport: CGRect, previous: [CGRect]?) -> Bool {
        guard frames.count == 4, viewport.width > 0, viewport.height > 0,
              previous == nil || previous?.count == frames.count else { return false }
        var bottom = viewport.minY
        for (i, frame) in frames.enumerated() {
            guard frame.width >= 8, frame.height >= 8, viewport.contains(frame),
                  frame.minY >= bottom - 1 else { return false }
            if let old = previous?[i] {
                guard abs(frame.minY - old.minY) <= 1, abs(frame.maxY - old.maxY) <= 1,
                      abs(frame.minX - old.minX) <= 1, abs(frame.maxX - old.maxX) <= 1 else { return false }
            }
            bottom = frame.maxY
        }
        return true
    }

    // Sample the actual full screen (not an accessibility snapshot). Blank or
    // wrong-theme frames must fail even if a view exists behind a splash screen.
    // Contrast is not proof of typography or glyph correctness: inspect the PNGs.
    private static func checkPixels(_ image: CGImage, viewport: CGRect, frames: [CGRect], dark: Bool) throws -> Int {
        let w = image.width, h = image.height
        let scale = CGFloat(w) / viewport.width
        guard viewport.origin == .zero, w > 0, h > 0, abs(CGFloat(h) - viewport.height * scale) < 2 else {
            throw Rejected("Expected full screen simulator")
        }
        var gray = [UInt8](repeating: 0, count: w * h)
        try gray.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else {
                throw Rejected("Missing grayscale context")
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)))
        }
        return try checkGray(gray, width: w, height: h, scale: scale, frames: frames, dark: dark)
    }

    private static func checkGray(_ gray: [UInt8], width w: Int, height h: Int, scale: CGFloat,
                                  frames: [CGRect], dark: Bool) throws -> Int {
        let mean = gray.reduce(0) { $0 + Int($1) } / gray.count
        guard (dark ? mean < 105 : mean > 150) else { throw Rejected("Wrong theme: \(mean)") }
        for (i, frame) in frames.enumerated() {
            let x = Int(frame.minX * scale)..<min(w, Int(frame.maxX * scale))
            let y = Int(frame.minY * scale)..<min(h, Int(frame.maxY * scale))
            var light = 0, shadow = 0
            for row in y {
                for column in x {
                    let value = gray[row * w + column]
                    if value > (dark ? 100 : 175) { light += 1 }
                    if value < (dark ? 70 : 145) { shadow += 1 }
                }
            }
            guard light >= 10, shadow >= 10 else { throw Rejected("Blank/low contrast region \(i)") }
        }
        return mean
    }
}
#endif
