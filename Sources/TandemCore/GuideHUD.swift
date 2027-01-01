import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import QuartzCore

// MARK: - Data Model & Predicates

/// Machine-verifiable completion predicate evaluated automatically while a guide step is active.
public struct GuideExpect: Sendable, Equatable {
    public let urlLeaves: String?
    public let urlContains: String?
    public let textContains: String?
    public let selectorAbsent: String?
    public let domChanged: Bool

    public init(
        urlLeaves: String? = nil,
        urlContains: String? = nil,
        textContains: String? = nil,
        selectorAbsent: String? = nil,
        domChanged: Bool = false
    ) {
        self.urlLeaves = urlLeaves
        self.urlContains = urlContains
        self.textContains = textContains
        self.selectorAbsent = selectorAbsent
        self.domChanged = domChanged
    }

    public var hasAnyCondition: Bool {
        urlLeaves != nil || urlContains != nil || textContains != nil || selectorAbsent != nil || domChanged
    }

    public var needsPageJS: Bool {
        textContains != nil || selectorAbsent != nil || domChanged
    }

    public static func parse(_ raw: Any?) -> GuideExpect? {
        guard let dict = raw as? [String: Any] else { return nil }
        let urlLeaves = nonEmpty(dict["url_leaves"] as? String)
        let urlContains = nonEmpty(dict["url_contains"] as? String)
        let textContains = nonEmpty(dict["text_contains"] as? String)
        let selectorAbsent = nonEmpty(dict["selector_absent"] as? String)
        let domChanged = (dict["dom_changed"] as? Bool) ?? false
        let exp = GuideExpect(
            urlLeaves: urlLeaves,
            urlContains: urlContains,
            textContains: textContains,
            selectorAbsent: selectorAbsent,
            domChanged: domChanged
        )
        return exp.hasAnyCondition ? exp : nil
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    /// Evaluate every configured condition (logical AND). Missing signals fail closed (false).
    public func evaluate(
        url: String?,
        pageText: String?,
        selectorPresent: Bool?,
        domHash: String?,
        baselineDomHash: String?
    ) -> Bool {
        guard hasAnyCondition else { return false }
        if let needle = urlLeaves {
            guard let u = url, !u.isEmpty, !(u.hasPrefix("<") && u.hasSuffix(">")) else { return false }
            if u.localizedCaseInsensitiveContains(needle) { return false }
        }
        if let needle = urlContains {
            guard let u = url, !u.isEmpty, !(u.hasPrefix("<") && u.hasSuffix(">")) else { return false }
            if !u.localizedCaseInsensitiveContains(needle) { return false }
        }
        if let needle = textContains {
            guard let t = pageText else { return false }
            if !t.localizedCaseInsensitiveContains(needle) { return false }
        }
        if selectorAbsent != nil {
            guard let present = selectorPresent else { return false }
            if present { return false }
        }
        if domChanged {
            guard let base = baselineDomHash, !base.isEmpty,
                  let cur = domHash, !cur.isEmpty else { return false }
            if cur == base { return false }
        }
        return true
    }

    public func toDict() -> [String: Any] {
        var out: [String: Any] = [:]
        if let urlLeaves { out["url_leaves"] = urlLeaves }
        if let urlContains { out["url_contains"] = urlContains }
        if let textContains { out["text_contains"] = textContains }
        if let selectorAbsent { out["selector_absent"] = selectorAbsent }
        if domChanged { out["dom_changed"] = true }
        return out
    }
}

public enum GuideStepStatus: String, Sendable {
    case pending
    case active
    case done
    case skipped
}

public enum GuideCompletionSource: String, Sendable {
    case autoExpect = "auto_expect"
    case userDone = "user_done"
    case userSkip = "user_skip"
    case agentAdvance = "agent_advance"
}

/// One guided human action in a `cu_guide` step queue.
public struct GuideStep: Sendable, Equatable {
    public static let maxSteps = 25

    public let id: String
    public let title: String
    public let instruction: String
    public let tabId: Int?
    public let urlContains: String?
    public let selector: String?
    public let targetText: String?
    public let targetLabel: String?
    public let app: String?
    public let bundleId: String?
    public let windowId: Int?
    public let axLabel: String?
    public let receipt: [String]
    public let warning: String?
    public let expect: GuideExpect?

    public init(
        id: String,
        title: String,
        instruction: String,
        tabId: Int? = nil,
        urlContains: String? = nil,
        selector: String? = nil,
        targetText: String? = nil,
        targetLabel: String? = nil,
        app: String? = nil,
        bundleId: String? = nil,
        windowId: Int? = nil,
        axLabel: String? = nil,
        receipt: [String] = [],
        warning: String? = nil,
        expect: GuideExpect? = nil
    ) {
        self.id = id
        self.title = title
        self.instruction = instruction
        self.tabId = tabId
        self.urlContains = urlContains
        self.selector = selector
        self.targetText = targetText
        self.targetLabel = targetLabel
        self.app = app
        self.bundleId = bundleId
        self.windowId = windowId
        self.axLabel = axLabel
        self.receipt = receipt
        self.warning = warning
        self.expect = expect
    }

    public static func parseList(_ raw: Any?) throws -> [GuideStep] {
        guard let arr = raw as? [[String: Any]], !arr.isEmpty else {
            throw CUError(.invalidParams, "cu_guide(action:'start') requires a non-empty 'steps' array.")
        }
        guard arr.count <= maxSteps else {
            throw CUError(.invalidParams, "cu_guide supports at most \(maxSteps) steps (got \(arr.count)).")
        }
        var parsed: [GuideStep] = []
        for (idx, item) in arr.enumerated() {
            let title = (item["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let instruction = (item["instruction"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else {
                throw CUError(.invalidParams, "cu_guide step \(idx + 1) requires a non-empty 'title'.")
            }
            guard !instruction.isEmpty else {
                throw CUError(.invalidParams, "cu_guide step \(idx + 1) requires a non-empty 'instruction'.")
            }
            let rawId = (item["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let id = rawId.isEmpty ? "step-\(idx + 1)" : rawId
            let tabId = (item["tab_id"] as? NSNumber)?.intValue
            let windowId = (item["window_id"] as? NSNumber)?.intValue
            let receiptArr: [String] = (item["receipt"] as? [Any] ?? [])
                .compactMap { $0 as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .prefix(6)
                .map { $0 }
            let warningRaw = (item["warning"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let warning = (warningRaw?.isEmpty == false) ? warningRaw : nil
            parsed.append(GuideStep(
                id: id,
                title: title,
                instruction: instruction,
                tabId: (tabId ?? 0) > 0 ? tabId : nil,
                urlContains: cleanOpt(item["url_contains"] as? String),
                selector: cleanOpt(item["selector"] as? String),
                targetText: cleanOpt(item["target_text"] as? String),
                targetLabel: cleanOpt(item["target_label"] as? String),
                app: cleanOpt(item["app"] as? String),
                bundleId: cleanOpt(item["bundle_id"] as? String),
                windowId: (windowId ?? 0) > 0 ? windowId : nil,
                axLabel: cleanOpt(item["ax_label"] as? String),
                receipt: receiptArr,
                warning: warning,
                expect: GuideExpect.parse(item["expect"])
            ))
        }
        return parsed
    }

    private static func cleanOpt(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    public func toDict() -> [String: Any] {
        var out: [String: Any] = [
            "id": id,
            "title": title,
            "instruction": instruction
        ]
        if let tabId { out["tab_id"] = tabId }
        if let urlContains { out["url_contains"] = urlContains }
        if let selector { out["selector"] = selector }
        if let targetText { out["target_text"] = targetText }
        if let targetLabel { out["target_label"] = targetLabel }
        if let app { out["app"] = app }
        if let bundleId { out["bundle_id"] = bundleId }
        if let windowId { out["window_id"] = windowId }
        if let axLabel { out["ax_label"] = axLabel }
        if !receipt.isEmpty { out["receipt"] = receipt }
        if let warning { out["warning"] = warning }
        if let expect { out["expect"] = expect.toDict() }
        return out
    }
}

/// Pure, deterministic state machine for a multi-step Tandem Steplight session.
public struct GuideStateMachine: Sendable {
    public let steps: [GuideStep]
    public private(set) var statuses: [GuideStepStatus]
    public private(set) var completedBy: [GuideCompletionSource?]
    public private(set) var activeIndex: Int
    public private(set) var stopped: Bool = false
    public private(set) var stopReason: String?

    public init(steps: [GuideStep]) {
        self.steps = steps
        self.statuses = Array(repeating: .pending, count: steps.count)
        self.completedBy = Array(repeating: nil, count: steps.count)
        self.activeIndex = 0
        if !steps.isEmpty {
            self.statuses[0] = .active
        }
    }

    public var isFinished: Bool {
        stopped || steps.isEmpty || activeIndex >= steps.count
    }

    public var currentStep: GuideStep? {
        guard !isFinished, activeIndex >= 0, activeIndex < steps.count else { return nil }
        return steps[activeIndex]
    }

    public var completedCount: Int {
        statuses.filter { $0 == .done }.count
    }

    public var skippedCount: Int {
        statuses.filter { $0 == .skipped }.count
    }

    public mutating func markDone(by source: GuideCompletionSource) {
        guard !isFinished else { return }
        statuses[activeIndex] = .done
        completedBy[activeIndex] = source
        advanceToNextPending()
    }

    public mutating func markSkipped(by source: GuideCompletionSource = .userSkip) {
        guard !isFinished else { return }
        statuses[activeIndex] = .skipped
        completedBy[activeIndex] = source
        advanceToNextPending()
    }

    public mutating func goPrev() {
        guard !stopped, !steps.isEmpty else { return }
        let target = max(0, min(activeIndex - 1, steps.count - 1))
        if activeIndex < steps.count && statuses[activeIndex] == .active {
            statuses[activeIndex] = .pending
        }
        activeIndex = target
        statuses[target] = .active
        completedBy[target] = nil
    }

    public mutating func goTo(index: Int) {
        guard !stopped, !steps.isEmpty else { return }
        let clamped = max(0, min(index, steps.count - 1))
        if activeIndex < steps.count && statuses[activeIndex] == .active {
            statuses[activeIndex] = .pending
        }
        activeIndex = clamped
        statuses[clamped] = .active
        completedBy[clamped] = nil
    }

    public mutating func stop(reason: String = "stopped") {
        stopped = true
        stopReason = reason
        if activeIndex < steps.count && statuses[activeIndex] == .active {
            statuses[activeIndex] = .pending
        }
    }

    private mutating func advanceToNextPending() {
        var idx = activeIndex + 1
        while idx < steps.count {
            if statuses[idx] == .pending {
                activeIndex = idx
                statuses[idx] = .active
                return
            }
            idx += 1
        }
        activeIndex = steps.count
        if stopReason == nil {
            stopReason = "completed"
        }
    }

    public func toStatusDict(active: Bool, restrictedMode: Bool = false) -> [String: Any] {
        var stepRows: [[String: Any]] = []
        for i in 0..<steps.count {
            var row: [String: Any] = [
                "index": i,
                "id": steps[i].id,
                "title": steps[i].title,
                "status": statuses[i].rawValue
            ]
            if let cb = completedBy[i] {
                row["completed_by"] = cb.rawValue
            }
            stepRows.append(row)
        }
        var out: [String: Any] = [
            "active": active && !isFinished,
            "finished": isFinished,
            "step_count": steps.count,
            "active_index": min(activeIndex, steps.count),
            "completed_count": completedCount,
            "skipped_count": skippedCount,
            "restricted_mode": restrictedMode,
            "steps": stepRows
        ]
        if let reason = stopReason {
            out["reason"] = reason
        }
        if let cur = currentStep {
            out["current_step"] = cur.toDict()
        }
        return out
    }
}

// MARK: - Coordinate Projection, Spatial Magnetism & Target JS

public enum GuideCoordinateProjector {
    /// Project a Chrome viewport DOMRect (CSS pixels) into macOS global top-left coordinates.
    public static func projectChromeRectToGlobal(
        viewportX: Double,
        viewportY: Double,
        viewportWidth: Double,
        viewportHeight: Double,
        screenX: Double,
        screenY: Double,
        outerHeight: Double,
        innerHeight: Double,
        windowRect: GlobalRect?
    ) -> GlobalRect? {
        guard viewportWidth > 1, viewportHeight > 1 else { return nil }
        let originX = windowRect?.x ?? screenX
        let originY = windowRect?.y ?? screenY
        let chromeTopOffset = max(0, outerHeight - innerHeight)
        let gx = originX + viewportX
        let gy = originY + chromeTopOffset + viewportY
        let raw = GlobalRect(x: gx, y: gy, width: viewportWidth, height: viewportHeight)
        guard let wr = windowRect, wr.width > 10, wr.height > 10 else {
            return raw
        }
        let minX = max(raw.x, wr.x)
        let minY = max(raw.y, wr.y)
        let maxX = min(raw.x + raw.width, wr.x + wr.width)
        let maxY = min(raw.y + raw.height, wr.y + wr.height)
        guard maxX > minX + 1, maxY > minY + 1 else { return nil }
        return GlobalRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// Returns true if two optional rects differ by more than `threshold` logical pixels.
    public static func rectDeltaExceeded(
        old: GlobalRect?,
        new: GlobalRect?,
        threshold: Double = 2.0
    ) -> Bool {
        switch (old, new) {
        case (nil, nil):
            return false
        case (nil, _), (_, nil):
            return true
        case let (a?, b?):
            return !a.approxEquals(b, tolerance: threshold)
        }
    }

    private static func intersectionArea(_ a: GlobalRect, _ b: GlobalRect) -> Double {
        let minX = max(a.x, b.x)
        let minY = max(a.y, b.y)
        let maxX = min(a.maxX, b.maxX)
        let maxY = min(a.maxY, b.maxY)
        guard maxX > minX, maxY > minY else { return 0 }
        return (maxX - minX) * (maxY - minY)
    }

    private static func clamp(_ rect: GlobalRect, inside bounds: GlobalRect, margin: Double) -> GlobalRect {
        let minX = bounds.x + margin
        let maxX = max(minX, bounds.maxX - rect.width - margin)
        let minY = bounds.y + margin
        let maxY = max(minY, bounds.maxY - rect.height - margin)
        return GlobalRect(
            x: max(minX, min(rect.x, maxX)),
            y: max(minY, min(rect.y, maxY)),
            width: rect.width,
            height: rect.height
        )
    }

    /// Convert the target window (or screen fallback) top-left corner into AppKit coordinates
    /// so `pillDidMove()` and `render()` share one consistent coordinate system.
    public static func appKitAnchorTopLeft(
        windowRect: GlobalRect?,
        screenVisibleFrame: GlobalRect,
        primaryScreenHeight: Double
    ) -> CGPoint {
        let anchorRect = windowRect ?? screenVisibleFrame
        let ns = DisplayGeometry.globalRectToAppKit(anchorRect, primaryScreenHeight: primaryScreenHeight)
        return CGPoint(x: ns.minX, y: ns.maxY)
    }

    /// Place a user-dragged Step Card relative to `anchorTopLeft` in AppKit coordinates,
    /// clamped inside `screenVisibleAppKit` with 12 pt padding.
    public static func anchoredPillFrame(
        anchorTopLeft: CGPoint,
        userOffset: CGPoint,
        pillSize: CGSize,
        screenVisibleAppKit: NSRect
    ) -> NSRect {
        let candidate = NSRect(
            x: anchorTopLeft.x + userOffset.x,
            y: (anchorTopLeft.y + userOffset.y) - pillSize.height,
            width: pillSize.width,
            height: pillSize.height
        )
        let clampedX = max(screenVisibleAppKit.minX + 12, min(candidate.origin.x, screenVisibleAppKit.maxX - pillSize.width - 12))
        let clampedY = max(screenVisibleAppKit.minY + 12, min(candidate.origin.y, screenVisibleAppKit.maxY - pillSize.height - 12))
        return NSRect(x: clampedX, y: clampedY, width: pillSize.width, height: pillSize.height)
    }

    /// Anchor the sculpted Steplight Step Card cleanly inside `windowRect` (default top-right),
    /// clamping inside `screenVisibleFrame` and auto-dodging `avoidRect` when present.
    public static func pillFrame(
        windowRect: GlobalRect?,
        screenVisibleFrame: GlobalRect,
        pillSize: CGSize
    ) -> GlobalRect {
        pillFrame(windowRect: windowRect, screenVisibleFrame: screenVisibleFrame, pillSize: pillSize, avoidRect: nil)
    }

    public static func pillFrame(
        windowRect: GlobalRect?,
        screenVisibleFrame: GlobalRect,
        pillSize: CGSize,
        avoidRect: GlobalRect?
    ) -> GlobalRect {
        let w = Double(pillSize.width)
        let h = Double(pillSize.height)
        let margin = 12.0

        let rawCandidates: [GlobalRect]
        if let wr = windowRect, wr.width > 80, wr.height > 80 {
            let sideInset = 18.0
            let topInset = 104.0
            let bottomInset = 20.0
            rawCandidates = [
                GlobalRect(x: wr.maxX - w - sideInset, y: wr.y + topInset, width: w, height: h),       // Top-right (default)
                GlobalRect(x: wr.maxX - w - sideInset, y: wr.maxY - h - bottomInset, width: w, height: h), // Bottom-right
                GlobalRect(x: wr.x + sideInset, y: wr.maxY - h - bottomInset, width: w, height: h),    // Bottom-left
                GlobalRect(x: wr.x + sideInset, y: wr.y + topInset, width: w, height: h),              // Top-left
            ]
        } else {
            let rightInset = 24.0
            let topInset = 48.0
            let bottomInset = 24.0
            rawCandidates = [
                GlobalRect(x: screenVisibleFrame.maxX - w - rightInset, y: screenVisibleFrame.y + topInset, width: w, height: h),
                GlobalRect(x: screenVisibleFrame.maxX - w - rightInset, y: screenVisibleFrame.maxY - h - bottomInset, width: w, height: h),
                GlobalRect(x: screenVisibleFrame.x + rightInset, y: screenVisibleFrame.maxY - h - bottomInset, width: w, height: h),
                GlobalRect(x: screenVisibleFrame.x + rightInset, y: screenVisibleFrame.y + topInset, width: w, height: h),
            ]
        }

        let clampedCandidates = rawCandidates.map { clamp($0, inside: screenVisibleFrame, margin: margin) }
        guard let avoid = avoidRect else {
            return clampedCandidates[0]
        }

        let pad = 24.0
        let avoidPadded = GlobalRect(
            x: avoid.x - pad,
            y: avoid.y - pad,
            width: avoid.width + pad * 2,
            height: avoid.height + pad * 2
        )

        var bestCandidate = clampedCandidates[0]
        var bestOverlap = Double.infinity
        for candidate in clampedCandidates {
            let overlap = intersectionArea(candidate, avoidPadded)
            if overlap <= 0 {
                return candidate
            }
            if overlap < bestOverlap {
                bestOverlap = overlap
                bestCandidate = candidate
            }
        }
        return bestCandidate
    }

    /// Build the pure synchronous IIFE injected ONLY on non-restricted Chrome tabs.
    /// Zero `prototype` token so it passes Tandem's ChromeBridge JS safety gate cleanly.
    public static func buildLocateTargetJS() -> String {
        """
        (() => {
          const cfg = (typeof args === 'object' && args) ? args : {};
          const sel = typeof cfg.selector === 'string' ? cfg.selector.trim() : '';
          const txtNeedle = typeof cfg.target_text === 'string' ? cfg.target_text.trim().toLowerCase() : '';
          const scrollTarget = cfg.scroll !== false;
          const isVisible = (el) => {
            if (!el || typeof el.getBoundingClientRect !== 'function') return false;
            const st = window.getComputedStyle(el);
            if (!st || st.display === 'none' || st.visibility === 'hidden' || parseFloat(st.opacity || '1') <= 0.02) return false;
            const r = el.getBoundingClientRect();
            return r.width > 2 && r.height > 2;
          };
          let target = null;
          if (sel) {
            try {
              const cand = document.querySelectorAll(sel);
              for (let i = 0; i < cand.length; i++) {
                if (isVisible(cand[i])) { target = cand[i]; break; }
              }
            } catch (e) {}
          }
          if (!target && txtNeedle) {
            const nodes = document.querySelectorAll('button, a, input[type="submit"], input[type="button"], [role="button"], fl-button');
            let exact = null;
            let partial = null;
            for (let i = 0; i < nodes.length; i++) {
              const el = nodes[i];
              if (!isVisible(el)) continue;
              const raw = (el.innerText || el.value || el.getAttribute('aria-label') || '').replace(/\\s+/g, ' ').trim().toLowerCase();
              if (!raw) continue;
              if (raw === txtNeedle) { exact = el; break; }
              if (!partial && raw.indexOf(txtNeedle) >= 0) { partial = el; }
            }
            target = exact || partial;
          }
          if (target && scrollTarget && typeof target.scrollIntoView === 'function') {
            target.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
          }
          const bodyText = ((document.body && document.body.innerText) || '').slice(0, 4000);
          let hash = 2166136261;
          for (let i = 0; i < bodyText.length; i++) {
            hash ^= bodyText.charCodeAt(i);
            hash = (hash * 16777619) >>> 0;
          }
          const domHash = hash.toString(16).padStart(8, '0');
          const base = {
            found: !!target,
            url: location.href,
            title: document.title || '',
            domHash,
            screenX: window.screenX || 0,
            screenY: window.screenY || 0,
            outerWidth: window.outerWidth || 0,
            outerHeight: window.outerHeight || 0,
            innerWidth: window.innerWidth || 0,
            innerHeight: window.innerHeight || 0
          };
          if (!target) return base;
          const r = target.getBoundingClientRect();
          base.x = r.left;
          base.y = r.top;
          base.w = r.width;
          base.h = r.height;
          base.tag = target.tagName || '';
          base.matchedText = (target.innerText || target.value || target.getAttribute('aria-label') || '').replace(/\\s+/g, ' ').trim().slice(0, 80);
          return base;
        })()
        """
    }

    /// Build the lightweight read-only JS predicate poll script (non-restricted tabs only).
    public static func buildPollExpectJS() -> String {
        """
        (() => {
          const cfg = (typeof args === 'object' && args) ? args : {};
          const sel = typeof cfg.selector_absent === 'string' ? cfg.selector_absent.trim() : '';
          let selPresent = null;
          if (sel) {
            try { selPresent = !!document.querySelector(sel); } catch (e) { selPresent = null; }
          }
          const bodyText = ((document.body && document.body.innerText) || '').slice(0, 8000);
          let hash = 2166136261;
          const sample = bodyText.slice(0, 4000);
          for (let i = 0; i < sample.length; i++) {
            hash ^= sample.charCodeAt(i);
            hash = (hash * 16777619) >>> 0;
          }
          return {
            url: location.href,
            textSample: bodyText,
            selectorPresent: selPresent,
            domHash: hash.toString(16).padStart(8, '0')
          };
        })()
        """
    }
}

// MARK: - Restricted-Page Policy Check Helper

public enum GuidePolicy {
    private static let sensitivePathTokens = [
        "/deposit", "/buy-connects", "/billing", "/payment", "/checkout",
        "/verify-identity", "/id-verification", "/wallet", "/cards", "/bank-account",
        "/login", "/signin", "/sign-in", "/oauth", "/2fa", "/two-factor",
        "/mfa", "/password", "/reset-password", "/otp", "/sso", "/auth/"
    ]

    private static let sensitiveTitleTokens = [
        "sign in", "log in", "two-factor", "2fa", "one-time",
        "password", "verify your identity", "authorize"
    ]

    /// Evaluate whether a tab is restricted (strict zero-JS guarantee on sensitive/billing/auth tabs).
    public static func shouldSkipJS(restrictedFlag: Bool, url: String?, title: String?) -> Bool {
        if restrictedFlag { return true }
        let u = (url ?? "").lowercased()
        let t = (title ?? "").lowercased()
        if sensitivePathTokens.contains(where: { u.contains($0) }) { return true }
        if sensitiveTitleTokens.contains(where: { t.contains($0) }) { return true }
        return ChromeBridge.isRestrictedOrSensitiveTab(title: title ?? "", url: url ?? "")
    }
}

// MARK: - Native AppKit + CoreAnimation Click-Through Steplight Helper (`tandem --steplight`)

private final class ClickThroughScrimPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
    }
}

private final class ClickThroughHaloPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
    }
}

private final class NonActivatingPillPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 430, height: 170),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        ignoresMouseEvents = false
        becomesKeyOnlyIfNeeded = true
        isMovableByWindowBackground = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
    }
}

/// Window-bounded subtle focus veil with an evenOdd rounded-rect cutout around the click target.
private final class ScrimOverlayView: NSView {
    private let veilLayer = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        veilLayer.fillRule = .evenOdd
        layer?.addSublayer(veilLayer)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func update(windowBounds: CGRect, targetLocalRect: CGRect, isDark: Bool) {
        let veilColor = isDark
            ? NSColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.28)
            : NSColor(srgbRed: 0.078, green: 0.078, blue: 0.075, alpha: 0.13)
        veilLayer.frame = windowBounds
        veilLayer.fillColor = veilColor.cgColor

        let path = CGMutablePath()
        let outerPath = CGPath(roundedRect: windowBounds, cornerWidth: 10, cornerHeight: 10, transform: nil)
        path.addPath(outerPath)

        let rawCutout = targetLocalRect.insetBy(dx: -6, dy: -6)
        let clippedCutout = rawCutout.intersection(windowBounds.insetBy(dx: 2, dy: 2))
        if !clippedCutout.isNull && clippedCutout.width > 4 && clippedCutout.height > 4 {
            let radius = min(14.0, max(8.0, min(clippedCutout.width, clippedCutout.height) * 0.22))
            path.addRoundedRect(in: clippedCutout, cornerWidth: radius, cornerHeight: radius)
        }
        veilLayer.path = path
    }
}

/// Layered spotlight ring (bloom + crisp white inner keyline + primary stroke + completion ripple) + SF Symbol callout pill.
private final class HaloOverlayView: NSView {
    private let bloomLayer = CAShapeLayer()
    private let ringLayer = CAShapeLayer()
    private let innerHighlightLayer = CAShapeLayer()
    private let rippleLayer = CAShapeLayer()
    private let badgeView = NSView()
    private let badgeIcon = NSImageView()
    private let badgeLabel = NSTextField(labelWithString: "")
    private var ringRect: CGRect = .zero
    private var isDarkMode: Bool = false
    private var badgeIsAbove: Bool = true
    private var isCelebrating: Bool = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        rippleLayer.fillColor = NSColor.clear.cgColor
        rippleLayer.lineWidth = 4.0
        rippleLayer.opacity = 0.0
        layer?.addSublayer(rippleLayer)

        bloomLayer.fillColor = NSColor.clear.cgColor
        bloomLayer.lineWidth = 10.0
        bloomLayer.opacity = 0.22
        layer?.addSublayer(bloomLayer)

        ringLayer.fillColor = NSColor.clear.cgColor
        ringLayer.lineWidth = 2.5
        layer?.addSublayer(ringLayer)

        innerHighlightLayer.fillColor = NSColor.clear.cgColor
        innerHighlightLayer.lineWidth = 1.0
        innerHighlightLayer.strokeColor = NSColor.white.withAlphaComponent(0.75).cgColor
        layer?.addSublayer(innerHighlightLayer)

        badgeView.wantsLayer = true
        badgeView.layer?.cornerRadius = 12
        badgeView.layer?.shadowColor = NSColor.black.cgColor
        badgeView.layer?.shadowRadius = 8
        badgeView.layer?.shadowOpacity = 0.22
        badgeView.layer?.shadowOffset = CGSize(width: 0, height: -2)
        badgeView.layer?.masksToBounds = false

        badgeIcon.imageScaling = .scaleProportionallyDown
        badgeLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        badgeLabel.alignment = .left
        badgeLabel.lineBreakMode = .byTruncatingTail

        badgeView.addSubview(badgeIcon)
        badgeView.addSubview(badgeLabel)
        addSubview(badgeView)

        applyPalette()
        startPulse()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    private static func stripLeadingArrows(_ raw: String) -> String {
        let arrowSet = CharacterSet(charactersIn: "↓↑→←⬇️⬆️➡️⬅️• ")
        var scalars = raw.unicodeScalars
        while let first = scalars.first, arrowSet.contains(first) {
            scalars.removeFirst()
        }
        let cleaned = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Click here" : cleaned
    }

    func update(ringRect: CGRect, label: String, isDark: Bool, celebrate: Bool = false) {
        self.ringRect = ringRect
        self.isDarkMode = isDark
        self.isCelebrating = celebrate
        badgeLabel.stringValue = celebrate ? "Done" : Self.stripLeadingArrows(label)
        layoutElements()
        applyPalette()
        if celebrate {
            triggerRipple()
        }
    }

    private func applyPalette() {
        let accent: NSColor
        let badgeBg: NSColor
        let badgeFg: NSColor
        if isCelebrating {
            accent = NSColor(srgbRed: 0.063, green: 0.725, blue: 0.506, alpha: 1.0) // #10B981
            badgeBg = accent
            badgeFg = .white
        } else if isDarkMode {
            accent = NSColor(srgbRed: 0.431, green: 0.906, blue: 0.718, alpha: 1.0) // #6EE7B7
            badgeBg = NSColor(srgbRed: 0.06, green: 0.14, blue: 0.11, alpha: 0.96)
            badgeFg = accent
        } else {
            accent = NSColor(srgbRed: 0.106, green: 0.302, blue: 0.243, alpha: 1.0) // #1B4D3E
            badgeBg = accent
            badgeFg = .white
        }

        ringLayer.strokeColor = accent.cgColor
        bloomLayer.strokeColor = accent.cgColor
        rippleLayer.strokeColor = NSColor(srgbRed: 0.063, green: 0.725, blue: 0.506, alpha: 1.0).cgColor
        innerHighlightLayer.strokeColor = NSColor.white.withAlphaComponent(isDarkMode ? 0.55 : 0.75).cgColor
        badgeView.layer?.backgroundColor = badgeBg.cgColor
        badgeView.layer?.borderColor = NSColor.white.withAlphaComponent(isDarkMode ? 0.18 : 0.28).cgColor
        badgeView.layer?.borderWidth = 0.5
        badgeLabel.textColor = badgeFg

        let symName: String = isCelebrating
            ? "checkmark.circle.fill"
            : (badgeIsAbove ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
        if let sym = NSImage(systemSymbolName: symName, accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            badgeIcon.image = sym.withSymbolConfiguration(cfg)
            badgeIcon.contentTintColor = badgeFg
        }
    }

    private func layoutElements() {
        let radius = min(14.0, max(6.0, min(ringRect.width, ringRect.height) * 0.22))
        let outerPath = CGPath(roundedRect: ringRect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ringLayer.path = outerPath
        bloomLayer.path = outerPath

        let innerRect = ringRect.insetBy(dx: 1.5, dy: 1.5)
        let innerRadius = max(4.0, radius - 1.5)
        innerHighlightLayer.path = CGPath(roundedRect: innerRect, cornerWidth: innerRadius, cornerHeight: innerRadius, transform: nil)

        // Anchor ripple around center of ringRect so scale expands outward symmetrically.
        let rFrame = ringRect.insetBy(dx: -8, dy: -8)
        rippleLayer.bounds = CGRect(origin: .zero, size: rFrame.size)
        rippleLayer.position = CGPoint(x: rFrame.midX, y: rFrame.midY)
        rippleLayer.path = CGPath(
            roundedRect: CGRect(origin: CGPoint(x: 8, y: 8), size: ringRect.size),
            cornerWidth: radius, cornerHeight: radius, transform: nil
        )

        let textW = ceil((badgeLabel.stringValue as NSString).size(withAttributes: [.font: badgeLabel.font ?? NSFont.systemFont(ofSize: 11.5, weight: .semibold)]).width) + 6
        let iconW: CGFloat = 15
        let gap: CGFloat = 5
        let padX: CGFloat = 10
        let bw = min(max(padX + iconW + gap + textW + padX, 82), 280)
        let bh: CGFloat = 24
        let bx = max(4, min(bounds.width - bw - 4, ringRect.midX - bw / 2.0))
        let spaceAbove = bounds.height - ringRect.maxY
        badgeIsAbove = spaceAbove >= bh + 10
        let by: CGFloat = badgeIsAbove ? (ringRect.maxY + 8) : max(4, ringRect.minY - bh - 8)
        badgeView.frame = NSRect(x: bx, y: by, width: bw, height: bh)
        badgeIcon.frame = NSRect(x: padX, y: (bh - 14) / 2.0, width: 14, height: 14)
        badgeLabel.frame = NSRect(x: padX + iconW + gap, y: 4, width: bw - padX * 2 - iconW - gap, height: 16)
    }

    private func startPulse() {
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 0.16
        pulse.toValue = 0.38
        pulse.duration = 1.1
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        bloomLayer.add(pulse, forKey: "guide_bloom_pulse")
    }

    private func triggerRipple() {
        rippleLayer.removeAllAnimations()
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 1.0
        scale.toValue = 1.32

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.60
        fade.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 0.36
        group.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        group.fillMode = .forwards
        group.isRemovedOnCompletion = true
        rippleLayer.add(group, forKey: "guide_ripple")
    }
}

// MARK: - Raycast-Grade Card Views

private final class DraggableEffectView: NSVisualEffectView {
    override var mouseDownCanMoveWindow: Bool { true }
}

private final class DraggableLabel: NSTextField {
    override var mouseDownCanMoveWindow: Bool { true }
}

private final class DraggableBoxView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
}

private func measureTextWidth(_ text: String, font: NSFont) -> CGFloat {
    ceil((text as NSString).size(withAttributes: [.font: font]).width) + 6
}

private func roundedMaskImage(cornerRadius: CGFloat) -> NSImage {
    let edge = cornerRadius * 2 + 2
    let img = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
        let path = NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius)
        NSColor.black.setFill()
        path.fill()
        return true
    }
    img.capInsets = NSEdgeInsets(top: cornerRadius, left: cornerRadius, bottom: cornerRadius, right: cornerRadius)
    img.resizingMode = .stretch
    return img
}

/// Custom flat vector button with smooth hover/press states, first-mouse click, and SF Symbols.
private final class HoverActionButton: NSControl {
    enum Style {
        case primary
        case ghost
        case iconOnly
    }

    private let style: Style
    private let iconView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private var symbolName: String?
    private var labelText: String
    private var isHovered = false
    private var isPressed = false
    private var isDark = false
    private var customTracking: NSTrackingArea?
    var onClick: (() -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isEnabled: Bool {
        didSet { updateAppearance() }
    }

    init(style: Style, symbol: String?, title: String = "", accessibilityTitle: String = "") {
        self.style = style
        self.symbolName = symbol
        self.labelText = title
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = (style == .iconOnly) ? 6 : 8

        iconView.imageScaling = .scaleProportionallyDown
        titleField.stringValue = title
        titleField.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        titleField.lineBreakMode = .byTruncatingTail
        setAccessibilityLabel(accessibilityTitle.isEmpty ? title : accessibilityTitle)

        addSubview(iconView)
        if !title.isEmpty {
            addSubview(titleField)
        }
        updateAppearance()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) not supported")
    }

    func setSymbol(_ name: String) {
        symbolName = name
        updateAppearance()
    }

    func setDark(_ dark: Bool) {
        isDark = dark
        updateAppearance()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = customTracking { removeTrackingArea(t) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        customTracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        isHovered = true
        updateAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        updateAppearance()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
        updateAppearance()
    }

    override func mouseUp(with event: NSEvent) {
        guard isEnabled else { return }
        let local = convert(event.locationInWindow, from: nil)
        let inside = bounds.contains(local)
        isPressed = false
        updateAppearance()
        if inside {
            onClick?()
        }
    }

    func preferredSize(height: CGFloat = 30) -> CGSize {
        if style == .iconOnly {
            return CGSize(width: 24, height: 24)
        }
        let hasTitle = !labelText.isEmpty
        if !hasTitle {
            return CGSize(width: 30, height: height)
        }
        let font = titleField.font ?? NSFont.systemFont(ofSize: 12, weight: .semibold)
        let textW = measureTextWidth(labelText, font: font)
        let iconW: CGFloat = symbolName != nil ? 13 : 0
        let gap: CGFloat = symbolName != nil ? 5 : 0
        let padX: CGFloat = (style == .primary) ? 13 : 11
        return CGSize(width: padX + iconW + gap + textW + padX, height: height)
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let w = bounds.width
        let hasTitle = !labelText.isEmpty
        if !hasTitle {
            let iconSize: CGFloat = (style == .iconOnly) ? 12 : 13
            iconView.frame = NSRect(x: (w - iconSize) / 2.0, y: (h - iconSize) / 2.0, width: iconSize, height: iconSize)
            return
        }
        let font = titleField.font ?? NSFont.systemFont(ofSize: 12, weight: .semibold)
        let iconSize: CGFloat = 12
        let gap: CGFloat = symbolName != nil ? 5 : 0
        let textW = measureTextWidth(labelText, font: font)
        let textH = ceil(font.ascender - font.descender) + 1
        let contentW = (symbolName != nil ? iconSize : 0) + gap + textW
        var x = max(6, (w - contentW) / 2.0)
        if symbolName != nil {
            iconView.frame = NSRect(x: x, y: (h - iconSize) / 2.0, width: iconSize, height: iconSize)
            x += iconSize + gap
        }
        titleField.frame = NSRect(x: x, y: (h - textH) / 2.0, width: min(textW, w - x - 4), height: textH)
    }

    private func updateAppearance() {
        alphaValue = isEnabled ? 1.0 : 0.42
        let bg: NSColor
        let fg: NSColor
        let borderColor: NSColor
        let borderWidth: CGFloat

        switch style {
        case .primary:
            let base = isDark
                ? NSColor(srgbRed: 0.063, green: 0.725, blue: 0.506, alpha: 1.0) // #10B981
                : NSColor(srgbRed: 0.106, green: 0.302, blue: 0.243, alpha: 1.0) // #1B4D3E
            if isPressed {
                bg = base.blended(withFraction: 0.18, of: .black) ?? base
            } else if isHovered {
                bg = base.blended(withFraction: 0.12, of: .white) ?? base
            } else {
                bg = base
            }
            fg = .white
            borderColor = NSColor.white.withAlphaComponent(0.18)
            borderWidth = 0.5
        case .ghost:
            if isDark {
                bg = isPressed ? NSColor.white.withAlphaComponent(0.18)
                               : (isHovered ? NSColor.white.withAlphaComponent(0.13) : NSColor.white.withAlphaComponent(0.07))
                fg = NSColor(srgbRed: 0.94, green: 0.935, blue: 0.91, alpha: 1.0)
                borderColor = NSColor.white.withAlphaComponent(0.12)
            } else {
                bg = isPressed ? NSColor(srgbRed: 0.078, green: 0.078, blue: 0.075, alpha: 0.14)
                               : (isHovered ? NSColor(srgbRed: 0.078, green: 0.078, blue: 0.075, alpha: 0.10) : NSColor(srgbRed: 0.078, green: 0.078, blue: 0.075, alpha: 0.055))
                fg = NSColor(srgbRed: 0.078, green: 0.078, blue: 0.075, alpha: 1.0)
                borderColor = NSColor(srgbRed: 0.078, green: 0.078, blue: 0.075, alpha: 0.10)
            }
            borderWidth = 0.5
        case .iconOnly:
            if isDark {
                bg = isPressed ? NSColor.white.withAlphaComponent(0.16)
                               : (isHovered ? NSColor.white.withAlphaComponent(0.10) : .clear)
                fg = isHovered ? .white : NSColor(srgbRed: 0.72, green: 0.70, blue: 0.66, alpha: 1.0)
            } else {
                bg = isPressed ? NSColor(srgbRed: 0.078, green: 0.078, blue: 0.075, alpha: 0.14)
                               : (isHovered ? NSColor(srgbRed: 0.078, green: 0.078, blue: 0.075, alpha: 0.08) : .clear)
                fg = isHovered ? NSColor(srgbRed: 0.078, green: 0.078, blue: 0.075, alpha: 1.0)
                               : NSColor(srgbRed: 0.36, green: 0.35, blue: 0.33, alpha: 1.0)
            }
            borderColor = .clear
            borderWidth = 0
        }

        layer?.backgroundColor = bg.cgColor
        layer?.borderColor = borderColor.cgColor
        layer?.borderWidth = borderWidth
        titleField.textColor = fg

        if let symName = symbolName, let sym = NSImage(systemSymbolName: symName, accessibilityDescription: nil) {
            let ptSize: CGFloat = (style == .iconOnly) ? 11 : 11.5
            let cfg = NSImage.SymbolConfiguration(pointSize: ptSize, weight: .semibold)
            iconView.image = sym.withSymbolConfiguration(cfg)
            iconView.contentTintColor = fg
        }
    }
}

/// Flow-wrapping chip container for receipt badges so long pills never clip or overflow.
private final class WrapChipContainerView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    private let chipHeight: CGFloat = 22
    private let hGap: CGFloat = 6
    private let vGap: CGFloat = 6
    private var chipViews: [NSView] = []

    func configure(items: [String], width: CGFloat, isDark: Bool) -> CGFloat {
        chipViews.forEach { $0.removeFromSuperview() }
        chipViews.removeAll()
        guard !items.isEmpty else { return 0 }

        let ink = isDark ? NSColor(srgbRed: 0.93, green: 0.925, blue: 0.90, alpha: 1.0)
                         : NSColor(srgbRed: 0.14, green: 0.14, blue: 0.13, alpha: 1.0)
        let chipBg = isDark ? NSColor.white.withAlphaComponent(0.08)
                            : NSColor(srgbRed: 0.078, green: 0.078, blue: 0.075, alpha: 0.05)
        let chipBorder = isDark ? NSColor.white.withAlphaComponent(0.12)
                                : NSColor(srgbRed: 0.078, green: 0.078, blue: 0.075, alpha: 0.10)
        let dotColor = NSColor(srgbRed: 0.063, green: 0.725, blue: 0.506, alpha: 1.0)

        var frames: [(NSView, CGRect)] = []
        var cursorX: CGFloat = 0
        var rowFromTop: CGFloat = 0

        for text in items.prefix(6) {
            let chip = DraggableBoxView()
            chip.wantsLayer = true
            chip.layer?.cornerRadius = 6
            chip.layer?.backgroundColor = chipBg.cgColor
            chip.layer?.borderColor = chipBorder.cgColor
            chip.layer?.borderWidth = 0.5

            let dot = DraggableBoxView()
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 2.5
            dot.layer?.backgroundColor = dotColor.cgColor

            let chipFont = NSFont.systemFont(ofSize: 11, weight: .medium)
            let lbl = DraggableLabel(labelWithString: text)
            lbl.font = chipFont
            lbl.textColor = ink
            lbl.lineBreakMode = .byTruncatingTail

            let textW = min(measureTextWidth(text, font: chipFont), width - 30)
            let chipW = min(width, 8 + 5 + 6 + textW + 8)
            if cursorX > 0 && (cursorX + chipW) > width {
                cursorX = 0
                rowFromTop += chipHeight + vGap
            }

            dot.frame = NSRect(x: 8, y: (chipHeight - 5) / 2.0, width: 5, height: 5)
            lbl.frame = NSRect(x: 19, y: 4, width: textW, height: 14)
            chip.addSubview(dot)
            chip.addSubview(lbl)
            addSubview(chip)
            chipViews.append(chip)
            frames.append((chip, CGRect(x: cursorX, y: rowFromTop, width: chipW, height: chipHeight)))
            cursorX += chipW + hGap
        }

        let totalH = rowFromTop + chipHeight
        for (view, topRect) in frames {
            view.frame = NSRect(x: topRect.origin.x, y: totalH - topRect.origin.y - topRect.height, width: topRect.width, height: topRect.height)
        }
        return totalH
    }
}

private final class GuideHUDController: NSObject {
    private let scrimPanel = ClickThroughScrimPanel()
    private let scrimView = ScrimOverlayView(frame: .zero)
    private let haloPanel = ClickThroughHaloPanel()
    private let haloView = HaloOverlayView(frame: .zero)
    private let pillPanel = NonActivatingPillPanel()
    private let effectView = DraggableEffectView()
    private let surfaceWashLayer = CALayer()
    private let topBevelLayer = CALayer()

    // Header
    private let statusDot = DraggableBoxView()
    private let stepBadge = DraggableLabel(labelWithString: "1 / 1")
    private let statusPill = DraggableBoxView()
    private let statusPillLabel = DraggableLabel(labelWithString: "Watching")
    private let collapsedTitleLabel = DraggableLabel(labelWithString: "")
    private let collapseBtn = HoverActionButton(style: .iconOnly, symbol: "chevron.up", accessibilityTitle: "Collapse")
    private let closeBtn = HoverActionButton(style: .iconOnly, symbol: "xmark", accessibilityTitle: "Close Steplight")

    // Segmented progress bar
    private let progressBarView = DraggableBoxView()
    private var segmentLayers: [CALayer] = []

    // Body
    private let titleLabel = DraggableLabel(wrappingLabelWithString: "")
    private let instructionLabel = DraggableLabel(wrappingLabelWithString: "")
    private let receiptContainer = WrapChipContainerView()
    private let warningBox = DraggableBoxView()
    private let warningIcon = NSImageView()
    private let warningLabel = DraggableLabel(wrappingLabelWithString: "")

    // Footer buttons
    private let prevBtn = HoverActionButton(style: .ghost, symbol: "chevron.left", title: "", accessibilityTitle: "Previous step")
    private let focusBtn = HoverActionButton(style: .ghost, symbol: "scope", title: "Focus", accessibilityTitle: "Focus target window")
    private let skipBtn = HoverActionButton(style: .ghost, symbol: "forward.end", title: "Skip", accessibilityTitle: "Skip step")
    private let doneBtn = HoverActionButton(style: .primary, symbol: "checkmark", title: "Done", accessibilityTitle: "Mark step done")

    private let emitLock = NSLock()
    private var isCollapsed = false
    private var isProgrammaticMove = false
    private var userOffsetFromAnchor: CGPoint?
    private var lastAnchorOrigin: CGPoint?
    private var lastCommand: [String: Any]?
    private var pulseMode: String = ""

    override init() {
        super.init()
        setupViews()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(pillDidMove),
            name: NSWindow.didMoveNotification,
            object: pillPanel
        )
    }

    @objc private func pillDidMove() {
        guard !isProgrammaticMove, pillPanel.isVisible, let anchor = lastAnchorOrigin else { return }
        // Store top-left delta relative to the target window (or screen fallback) so drags persist cleanly across steps.
        userOffsetFromAnchor = CGPoint(
            x: pillPanel.frame.origin.x - anchor.x,
            y: pillPanel.frame.maxY - anchor.y
        )
    }

    private func isSystemDark() -> Bool {
        let match = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
        return match == .darkAqua
    }

    private func emit(_ event: String) {
        let line = JSONCodec.stringify(["event": event]) + "\n"
        guard let data = line.data(using: .utf8) else { return }
        emitLock.lock()
        FileHandle.standardOutput.write(data)
        fflush(stdout)
        emitLock.unlock()
    }

    private static func parseRect(_ raw: Any?) -> GlobalRect? {
        guard let nums = raw as? [NSNumber], nums.count == 4 else { return nil }
        return GlobalRect(
            x: nums[0].doubleValue,
            y: nums[1].doubleValue,
            width: nums[2].doubleValue,
            height: nums[3].doubleValue
        )
    }

    private func setupViews() {
        scrimPanel.contentView = scrimView
        haloPanel.contentView = haloView

        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.maskImage = roundedMaskImage(cornerRadius: 16)
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 16
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 0.5
        pillPanel.contentView = effectView

        effectView.layer?.addSublayer(surfaceWashLayer)
        effectView.layer?.addSublayer(topBevelLayer)

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3.5

        stepBadge.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold)

        statusPill.wantsLayer = true
        statusPill.layer?.cornerRadius = 9
        statusPillLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        statusPillLabel.alignment = .center
        statusPill.addSubview(statusPillLabel)

        collapsedTitleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        collapsedTitleLabel.lineBreakMode = .byTruncatingTail
        collapsedTitleLabel.isHidden = true

        progressBarView.wantsLayer = true

        titleLabel.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        titleLabel.maximumNumberOfLines = 2
        instructionLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        instructionLabel.maximumNumberOfLines = 4

        warningBox.wantsLayer = true
        warningBox.layer?.cornerRadius = 8
        warningBox.layer?.borderWidth = 0.5
        warningIcon.imageScaling = .scaleProportionallyDown
        if let sym = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil) {
            warningIcon.image = sym.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11.5, weight: .semibold))
        }
        warningLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        warningLabel.maximumNumberOfLines = 3
        warningBox.addSubview(warningIcon)
        warningBox.addSubview(warningLabel)
        warningBox.isHidden = true

        prevBtn.onClick = { [weak self] in self?.emit("prev") }
        focusBtn.onClick = { [weak self] in self?.emit("refocus") }
        skipBtn.onClick = { [weak self] in self?.emit("skip") }
        doneBtn.onClick = { [weak self] in self?.emit("done") }
        closeBtn.onClick = { [weak self] in self?.emit("stop") }
        collapseBtn.onClick = { [weak self] in
            guard let self else { return }
            self.isCollapsed.toggle()
            self.collapseBtn.setSymbol(self.isCollapsed ? "chevron.down" : "chevron.up")
            self.collapseBtn.setAccessibilityLabel(self.isCollapsed ? "Expand" : "Collapse")
            if let last = self.lastCommand {
                self.render(last, animated: true)
            }
        }

        let allSubviews: [NSView] = [
            statusDot, stepBadge, statusPill, collapsedTitleLabel, collapseBtn, closeBtn,
            progressBarView, titleLabel, instructionLabel, receiptContainer, warningBox,
            prevBtn, focusBtn, skipBtn, doneBtn
        ]
        allSubviews.forEach { effectView.addSubview($0) }
    }

    func applyCommand(_ cmd: [String: Any]) {
        let type = (cmd["cmd"] as? String ?? "render").lowercased()
        switch type {
        case "quit":
            scrimPanel.orderOut(nil)
            haloPanel.orderOut(nil)
            pillPanel.orderOut(nil)
            NSApp.terminate(nil)
        case "hide_halo":
            scrimPanel.orderOut(nil)
            haloPanel.orderOut(nil)
        case "celebrate":
            if let last = lastCommand {
                var updated = last
                updated["celebrate"] = true
                render(updated, animated: false)
            }
        default:
            lastCommand = cmd
            render(cmd, animated: pillPanel.isVisible)
        }
    }

    private func setStatusDotPulse(mode: String, color: NSColor) {
        statusDot.layer?.backgroundColor = color.cgColor
        if pulseMode == mode { return }
        pulseMode = mode
        statusDot.layer?.removeAnimation(forKey: "dot_pulse")
        if mode == "watching" {
            let anim = CABasicAnimation(keyPath: "opacity")
            anim.fromValue = 1.0
            anim.toValue = 0.35
            anim.duration = 0.95
            anim.autoreverses = true
            anim.repeatCount = .infinity
            anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            statusDot.layer?.add(anim, forKey: "dot_pulse")
        } else {
            statusDot.layer?.opacity = 1.0
        }
    }

    private func attributedInstruction(_ text: String, color: NSColor) -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.lineHeightMultiple = 1.28
        return NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .regular),
            .foregroundColor: color,
            .paragraphStyle: para
        ])
    }

    private func updateSegments(total: Int, activeIdx: Int, statuses: [String], width: CGFloat, dark: Bool, accent: NSColor) {
        segmentLayers.forEach { $0.removeFromSuperlayer() }
        segmentLayers.removeAll()
        let gap: CGFloat = 4
        let barH: CGFloat = 3.5
        let segCount = max(1, total)
        let segW = max(6, (width - gap * CGFloat(segCount - 1)) / CGFloat(segCount))
        let doneColor = NSColor(srgbRed: 0.063, green: 0.725, blue: 0.506, alpha: 1.0)
        let skipColor = NSColor(srgbRed: 0.85, green: 0.53, blue: 0.08, alpha: 1.0)
        let pendingColor = dark ? NSColor.white.withAlphaComponent(0.14)
                                : NSColor(srgbRed: 0.078, green: 0.078, blue: 0.075, alpha: 0.12)

        for i in 0..<segCount {
            let layer = CALayer()
            layer.cornerRadius = barH / 2.0
            layer.frame = CGRect(x: CGFloat(i) * (segW + gap), y: 0, width: segW, height: barH)
            let st = i < statuses.count ? statuses[i] : "pending"
            if st == "done" {
                layer.backgroundColor = doneColor.cgColor
            } else if st == "skipped" {
                layer.backgroundColor = skipColor.cgColor
            } else if i == activeIdx {
                layer.backgroundColor = accent.cgColor
            } else {
                layer.backgroundColor = pendingColor.cgColor
            }
            progressBarView.layer?.addSublayer(layer)
            segmentLayers.append(layer)
        }
    }

    private func render(_ cmd: [String: Any], animated: Bool) {
        let dark = isSystemDark()
        let pivot = DisplayGeometry.primaryScreenHeight()
        let wash = dark ? NSColor(srgbRed: 0.102, green: 0.102, blue: 0.098, alpha: 0.86)
                        : NSColor(srgbRed: 0.961, green: 0.957, blue: 0.941, alpha: 0.88)
        let border = dark ? NSColor.white.withAlphaComponent(0.14)
                          : NSColor(srgbRed: 0.078, green: 0.078, blue: 0.075, alpha: 0.14)
        let bevel = dark ? NSColor.white.withAlphaComponent(0.09)
                         : NSColor.white.withAlphaComponent(0.55)
        let ink = dark ? NSColor(srgbRed: 0.961, green: 0.957, blue: 0.941, alpha: 1.0)
                       : NSColor(srgbRed: 0.078, green: 0.078, blue: 0.075, alpha: 1.0)
        let secondaryInk = dark ? NSColor(srgbRed: 0.788, green: 0.776, blue: 0.745, alpha: 1.0)
                                : NSColor(srgbRed: 0.290, green: 0.286, blue: 0.271, alpha: 1.0)
        let accent = dark ? NSColor(srgbRed: 0.431, green: 0.906, blue: 0.718, alpha: 1.0)
                          : NSColor(srgbRed: 0.106, green: 0.302, blue: 0.243, alpha: 1.0)

        surfaceWashLayer.backgroundColor = wash.cgColor
        effectView.layer?.borderColor = border.cgColor
        topBevelLayer.backgroundColor = bevel.cgColor

        let stepIdx = (cmd["active_index"] as? Int) ?? 0
        let total = max(1, (cmd["step_count"] as? Int) ?? 1)
        let celebrate = (cmd["celebrate"] as? Bool) ?? false
        let restricted = (cmd["restricted"] as? Bool) ?? false
        let statuses = (cmd["statuses"] as? [String]) ?? []
        let statusMode = (cmd["status_mode"] as? String) ?? (restricted ? "restricted" : "watching")
        let titleText = (cmd["title"] as? String) ?? "Guided Step"
        let instText = (cmd["instruction"] as? String) ?? ""

        // Status indicator & pill
        let dotColor: NSColor
        let statusText: String
        let statusBg: NSColor
        let statusFg: NSColor
        switch statusMode {
        case "restricted":
            dotColor = NSColor(srgbRed: 0.85, green: 0.53, blue: 0.08, alpha: 1.0)
            statusText = "Private · no JS"
            statusBg = dark ? NSColor(srgbRed: 0.30, green: 0.21, blue: 0.06, alpha: 0.85)
                            : NSColor(srgbRed: 0.99, green: 0.93, blue: 0.78, alpha: 1.0)
            statusFg = dark ? NSColor(srgbRed: 0.99, green: 0.88, blue: 0.52, alpha: 1.0)
                            : NSColor(srgbRed: 0.52, green: 0.26, blue: 0.04, alpha: 1.0)
        case "dialog_open":
            dotColor = NSColor(srgbRed: 0.85, green: 0.53, blue: 0.08, alpha: 1.0)
            statusText = "Dialog paused"
            statusBg = dark ? NSColor(srgbRed: 0.30, green: 0.21, blue: 0.06, alpha: 0.85)
                            : NSColor(srgbRed: 0.99, green: 0.93, blue: 0.78, alpha: 1.0)
            statusFg = dark ? NSColor(srgbRed: 0.99, green: 0.88, blue: 0.52, alpha: 1.0)
                            : NSColor(srgbRed: 0.52, green: 0.26, blue: 0.04, alpha: 1.0)
        case "manual":
            dotColor = secondaryInk.withAlphaComponent(0.6)
            statusText = "Manual"
            statusBg = dark ? NSColor.white.withAlphaComponent(0.08)
                            : NSColor(srgbRed: 0.078, green: 0.078, blue: 0.075, alpha: 0.06)
            statusFg = secondaryInk
        default:
            dotColor = NSColor(srgbRed: 0.063, green: 0.725, blue: 0.506, alpha: 1.0)
            statusText = celebrate ? "Completed" : "Watching"
            statusBg = dark ? NSColor(srgbRed: 0.06, green: 0.22, blue: 0.16, alpha: 0.85)
                            : NSColor(srgbRed: 0.106, green: 0.302, blue: 0.243, alpha: 0.10)
            statusFg = accent
        }
        setStatusDotPulse(mode: celebrate ? "done" : statusMode, color: dotColor)
        stepBadge.stringValue = "\(min(stepIdx + 1, total)) / \(total)"
        stepBadge.textColor = secondaryInk
        statusPillLabel.stringValue = statusText
        statusPillLabel.textColor = statusFg
        statusPill.layer?.backgroundColor = statusBg.cgColor

        [prevBtn, focusBtn, skipBtn, doneBtn, collapseBtn, closeBtn].forEach { $0.setDark(dark) }
        prevBtn.isEnabled = stepIdx > 0

        let cardWidth: CGFloat = 430
        let padX: CGFloat = 16
        let contentW = cardWidth - padX * 2
        let windowRect = Self.parseRect(cmd["window_rect"])
        let targetRect = Self.parseRect(cmd["target_rect"])
        let hideSpotlight = restricted || statusMode == "dialog_open" || targetRect == nil

        let totalH: CGFloat
        if isCollapsed {
            totalH = 40
            progressBarView.isHidden = true
            statusPill.isHidden = true
            titleLabel.isHidden = true
            instructionLabel.isHidden = true
            receiptContainer.isHidden = true
            warningBox.isHidden = true
            prevBtn.isHidden = true
            skipBtn.isHidden = true
            closeBtn.isHidden = true
            collapsedTitleLabel.isHidden = false
            collapsedTitleLabel.stringValue = titleText
            collapsedTitleLabel.textColor = ink

            let barMidY = totalH / 2.0
            statusDot.frame = NSRect(x: padX, y: barMidY - 3.5, width: 7, height: 7)
            let badgeW = measureTextWidth(stepBadge.stringValue, font: stepBadge.font ?? NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold))
            stepBadge.frame = NSRect(x: padX + 13, y: barMidY - 7, width: badgeW, height: 14)

            let expandSz = collapseBtn.preferredSize()
            collapseBtn.frame = NSRect(x: cardWidth - padX - expandSz.width, y: barMidY - expandSz.height / 2.0, width: expandSz.width, height: expandSz.height)
            let doneSz = doneBtn.preferredSize(height: 26)
            doneBtn.frame = NSRect(x: collapseBtn.frame.minX - 6 - doneSz.width, y: barMidY - 13, width: doneSz.width, height: 26)
            let focusSz = focusBtn.preferredSize(height: 26)
            focusBtn.frame = NSRect(x: doneBtn.frame.minX - 6 - focusSz.width, y: barMidY - 13, width: focusSz.width, height: 26)

            let tX = stepBadge.frame.maxX + 8
            let tW = max(60, focusBtn.frame.minX - 10 - tX)
            collapsedTitleLabel.frame = NSRect(x: tX, y: barMidY - 8.5, width: tW, height: 17)
        } else {
            collapsedTitleLabel.isHidden = true
            progressBarView.isHidden = false
            statusPill.isHidden = false
            titleLabel.isHidden = false
            instructionLabel.isHidden = false
            prevBtn.isHidden = false
            skipBtn.isHidden = false
            closeBtn.isHidden = false

            titleLabel.stringValue = titleText
            titleLabel.textColor = ink
            instructionLabel.attributedStringValue = attributedInstruction(instText, color: secondaryInk)

            let receipts = (cmd["receipt"] as? [String]) ?? []
            let receiptH = receiptContainer.configure(items: receipts, width: contentW, isDark: dark)
            receiptContainer.isHidden = receipts.isEmpty

            var warningBoxH: CGFloat = 0
            if let warn = cmd["warning"] as? String, !warn.isEmpty {
                warningLabel.stringValue = warn
                warningLabel.textColor = dark ? NSColor(srgbRed: 0.99, green: 0.85, blue: 0.55, alpha: 1.0)
                                              : NSColor(srgbRed: 0.48, green: 0.22, blue: 0.03, alpha: 1.0)
                warningIcon.contentTintColor = dark ? NSColor(srgbRed: 0.98, green: 0.75, blue: 0.28, alpha: 1.0)
                                                    : NSColor(srgbRed: 0.78, green: 0.40, blue: 0.04, alpha: 1.0)
                warningBox.layer?.backgroundColor = (dark ? NSColor(srgbRed: 0.28, green: 0.19, blue: 0.06, alpha: 0.65)
                                                          : NSColor(srgbRed: 0.99, green: 0.95, blue: 0.84, alpha: 0.92)).cgColor
                warningBox.layer?.borderColor = (dark ? NSColor(srgbRed: 0.92, green: 0.65, blue: 0.20, alpha: 0.35)
                                                      : NSColor(srgbRed: 0.82, green: 0.55, blue: 0.12, alpha: 0.35)).cgColor
                let textW = contentW - 34
                let wTextH = ceil(warningLabel.sizeThatFits(NSSize(width: textW, height: 80)).height)
                warningBoxH = max(30, wTextH + 14)
                warningIcon.frame = NSRect(x: 10, y: warningBoxH - 21, width: 13, height: 13)
                warningLabel.frame = NSRect(x: 28, y: 7, width: textW, height: wTextH)
                warningBox.isHidden = false
            } else {
                warningBox.isHidden = true
            }

            let titleH = ceil(titleLabel.sizeThatFits(NSSize(width: contentW, height: 80)).height)
            let instH = ceil(instructionLabel.sizeThatFits(NSSize(width: contentW, height: 110)).height)

            totalH = 14 + 24 + 8 + 4 + 12 + titleH + 5 + instH
                + (receiptH > 0 ? 10 + receiptH : 0)
                + (warningBoxH > 0 ? 10 + warningBoxH : 0)
                + 14 + 30 + 14

            var y = totalH - 14
            let headerMidY = y - 12
            statusDot.frame = NSRect(x: padX, y: headerMidY - 3.5, width: 7, height: 7)
            let badgeW = measureTextWidth(stepBadge.stringValue, font: stepBadge.font ?? NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold))
            stepBadge.frame = NSRect(x: padX + 13, y: headerMidY - 7, width: badgeW, height: 14)
            let pillFont = statusPillLabel.font ?? NSFont.systemFont(ofSize: 10.5, weight: .semibold)
            let pillTextW = measureTextWidth(statusPillLabel.stringValue, font: pillFont)
            let pillW = pillTextW + 16
            statusPill.frame = NSRect(x: stepBadge.frame.maxX + 8, y: headerMidY - 9, width: pillW, height: 18)
            statusPillLabel.frame = NSRect(x: 8, y: 2, width: pillTextW, height: 14)

            let closeSz = closeBtn.preferredSize()
            closeBtn.frame = NSRect(x: cardWidth - padX - closeSz.width, y: headerMidY - closeSz.height / 2.0, width: closeSz.width, height: closeSz.height)
            let colSz = collapseBtn.preferredSize()
            collapseBtn.frame = NSRect(x: closeBtn.frame.minX - 4 - colSz.width, y: headerMidY - colSz.height / 2.0, width: colSz.width, height: colSz.height)
            y -= 24

            y -= 8
            progressBarView.frame = NSRect(x: padX, y: y - 4, width: contentW, height: 4)
            updateSegments(total: total, activeIdx: stepIdx, statuses: statuses, width: contentW, dark: dark, accent: accent)
            y -= 4

            y -= 12
            titleLabel.frame = NSRect(x: padX, y: y - titleH, width: contentW, height: titleH)
            y -= titleH

            y -= 5
            instructionLabel.frame = NSRect(x: padX, y: y - instH, width: contentW, height: instH)
            y -= instH

            if receiptH > 0 {
                y -= 10
                receiptContainer.frame = NSRect(x: padX, y: y - receiptH, width: contentW, height: receiptH)
                y -= receiptH
            }
            if warningBoxH > 0 {
                y -= 10
                warningBox.frame = NSRect(x: padX, y: y - warningBoxH, width: contentW, height: warningBoxH)
                y -= warningBoxH
            }

            let btnY: CGFloat = 14
            let prevSz = prevBtn.preferredSize(height: 30)
            prevBtn.frame = NSRect(x: padX, y: btnY, width: prevSz.width, height: 30)
            let focusSz = focusBtn.preferredSize(height: 30)
            focusBtn.frame = NSRect(x: prevBtn.frame.maxX + 6, y: btnY, width: focusSz.width, height: 30)

            let doneSz = doneBtn.preferredSize(height: 30)
            doneBtn.frame = NSRect(x: cardWidth - padX - doneSz.width, y: btnY, width: doneSz.width, height: 30)
            let skipSz = skipBtn.preferredSize(height: 30)
            skipBtn.frame = NSRect(x: doneBtn.frame.minX - 6 - skipSz.width, y: btnY, width: skipSz.width, height: 30)
        }

        // Compute anchored window-locked frame with auto target-dodge.
        let displays = DisplayGeometry.currentDisplays()
        let screenVisible: GlobalRect = {
            if let wr = windowRect,
               let match = displays.first(where: { $0.frame.intersects(wr) }) {
                return match.visibleFrame
            }
            return displays.first(where: { $0.isMain })?.visibleFrame ?? displays[0].visibleFrame
        }()
        let avoidRect = hideSpotlight ? nil : targetRect
        let desiredPill = GuideCoordinateProjector.pillFrame(
            windowRect: windowRect,
            screenVisibleFrame: screenVisible,
            pillSize: CGSize(width: cardWidth, height: totalH),
            avoidRect: avoidRect
        )
        let defaultNsPill = DisplayGeometry.globalRectToAppKit(desiredPill, primaryScreenHeight: pivot)
        let anchorOrigin = GuideCoordinateProjector.appKitAnchorTopLeft(
            windowRect: windowRect,
            screenVisibleFrame: screenVisible,
            primaryScreenHeight: pivot
        )
        lastAnchorOrigin = anchorOrigin

        let targetNsPill: NSRect
        if let userOff = userOffsetFromAnchor {
            let visNs = DisplayGeometry.globalRectToAppKit(screenVisible, primaryScreenHeight: pivot)
            targetNsPill = GuideCoordinateProjector.anchoredPillFrame(
                anchorTopLeft: anchorOrigin,
                userOffset: userOff,
                pillSize: CGSize(width: cardWidth, height: totalH),
                screenVisibleAppKit: visNs
            )
        } else {
            targetNsPill = defaultNsPill
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surfaceWashLayer.frame = CGRect(origin: .zero, size: targetNsPill.size)
        topBevelLayer.frame = CGRect(x: 0, y: targetNsPill.height - 1.0, width: targetNsPill.width, height: 1.0)
        CATransaction.commit()

        isProgrammaticMove = true
        if animated && pillPanel.isVisible {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                pillPanel.animator().setFrame(targetNsPill, display: true)
            }, completionHandler: { [weak self] in
                self?.isProgrammaticMove = false
                self?.pillPanel.invalidateShadow()
            })
        } else {
            pillPanel.setFrame(targetNsPill, display: true)
            pillPanel.invalidateShadow()
            isProgrammaticMove = false
        }

        // Window-bounded scrim + layered halo (strictly suppressed on restricted pages & open modal dialogs).
        if !hideSpotlight, let tr = targetRect {
            if let wr = windowRect, wr.width > 80, wr.height > 80 {
                let nsWin = DisplayGeometry.globalRectToAppKit(wr, primaryScreenHeight: pivot)
                let localX = tr.x - wr.x
                let localY = wr.height - (tr.y - wr.y) - tr.height
                let targetLocal = CGRect(x: localX, y: localY, width: tr.width, height: tr.height)
                scrimPanel.setFrame(nsWin, display: true)
                scrimView.frame = NSRect(origin: .zero, size: nsWin.size)
                scrimView.update(windowBounds: scrimView.bounds, targetLocalRect: targetLocal, isDark: dark)
                if !scrimPanel.isVisible {
                    scrimPanel.alphaValue = 0
                    scrimPanel.orderFrontRegardless()
                    NSAnimationContext.runAnimationGroup { ctx in
                        ctx.duration = 0.20
                        scrimPanel.animator().alphaValue = 1
                    }
                } else {
                    scrimPanel.orderFrontRegardless()
                }
            } else {
                scrimPanel.orderOut(nil)
            }

            let pad = 6.0
            let outerMargin = 48.0
            let containerGlobal = GlobalRect(
                x: tr.x - pad - outerMargin,
                y: tr.y - pad - outerMargin,
                width: tr.width + (pad + outerMargin) * 2,
                height: tr.height + (pad + outerMargin) * 2
            )
            let nsContainer = DisplayGeometry.globalRectToAppKit(containerGlobal, primaryScreenHeight: pivot)
            let localRing = CGRect(
                x: outerMargin,
                y: outerMargin,
                width: tr.width + pad * 2,
                height: tr.height + pad * 2
            )
            if animated && haloPanel.isVisible {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.22
                    ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    haloPanel.animator().setFrame(nsContainer, display: true)
                }
            } else {
                haloPanel.setFrame(nsContainer, display: true)
            }
            haloView.frame = NSRect(origin: .zero, size: nsContainer.size)
            let label = (cmd["target_label"] as? String) ?? "Click here"
            haloView.update(ringRect: localRing, label: label, isDark: dark, celebrate: celebrate)
            haloPanel.orderFrontRegardless()
        } else {
            scrimPanel.orderOut(nil)
            haloPanel.orderOut(nil)
        }

        // Enforce strict z-order: scrim -> halo -> pill.
        pillPanel.orderFrontRegardless()
    }
}

public enum GuideHUDRunner {
    /// Entrypoint for `tandem --steplight` child helper (alias: `--guide-hud`). Zero Dock icon, zero focus steal, pipe-EOF exit.
    public static func runMainLoop() {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        signal(SIGHUP, SIG_IGN)

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = GuideHUDController()

        DispatchQueue.global(qos: .userInteractive).async {
            var pending = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = buf.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.read(STDIN_FILENO, base, raw.count)
                }
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    DispatchQueue.main.async {
                        NSApp.terminate(nil)
                    }
                    break
                }
                pending.append(contentsOf: buf[0..<n])
                while let nl = pending.firstIndex(of: 0x0A) {
                    let lineData = pending.subdata(in: 0..<nl)
                    pending.removeSubrange(0...nl)
                    if let cmd = JSONCodec.parseObject(lineData) {
                        DispatchQueue.main.async {
                            controller.applyCommand(cmd)
                        }
                    }
                }
            }
        }

        app.run()
    }
}

// MARK: - Orchestrator (`GuideSessionManager`)

public final class GuideSessionManager: @unchecked Sendable {
    private let chromeBridge: ChromeBridge
    private let disableHUDProcess: Bool
    private let lock = NSLock()
    private var state: GuideStateMachine?
    private var hudWriteFd: Int32 = -1
    private var hudReadFd: Int32 = -1
    private var hudProcess: Process?
    private var pollTimer: DispatchSourceTimer?
    private var baselineDomHash: String?
    private var lastRestrictedMode: Bool = false
    private var waitSemaphore: DispatchSemaphore?
    private var currentTabId: Int?
    private var currentWindowRect: GlobalRect?
    private var lastRenderedTargetRect: GlobalRect?
    private var lastRenderedWindowRect: GlobalRect?
    private var lastRenderedModalOpen: Bool = false
    private var lastRenderedRestricted: Bool = false
    private var lastRenderedStepIndex: Int = -1
    private var isCelebrating: Bool = false

    public init(chromeBridge: ChromeBridge, disableHUDProcess: Bool = false) {
        self.chromeBridge = chromeBridge
        self.disableHUDProcess = disableHUDProcess
    }

    private static func defaultHelperSpec() -> (program: URL, arguments: [String])? {
        let exePath = CommandLine.arguments.first.flatMap { arg -> String? in
            if arg.hasPrefix("/") { return arg }
            return Bundle.main.executablePath
        } ?? Bundle.main.executablePath
        guard let path = exePath, !path.isEmpty else { return nil }
        let base = URL(fileURLWithPath: path).lastPathComponent
        if base == "tandem-tests" || base == "agy-cu-tests" || base.contains("xctest") {
            return nil
        }
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return (URL(fileURLWithPath: path), ["--steplight"])
    }

    public func start(steps: [GuideStep], wait: Bool = false, timeoutMs: Int = 600_000) -> [String: Any] {
        stop()
        let sem = wait ? DispatchSemaphore(value: 0) : nil
        lock.withLock {
            self.state = GuideStateMachine(steps: steps)
            self.baselineDomHash = nil
            self.lastRestrictedMode = false
            self.waitSemaphore = sem
            self.currentTabId = nil
            self.currentWindowRect = nil
            self.lastRenderedTargetRect = nil
            self.lastRenderedWindowRect = nil
            self.lastRenderedModalOpen = false
            self.lastRenderedRestricted = false
            self.lastRenderedStepIndex = -1
            self.isCelebrating = false
        }
        if !disableHUDProcess {
            spawnHUDIfNeeded()
        }
        activateCurrentStep()
        startPollingLoop()

        if let sem {
            let deadline = DispatchTime.now() + .milliseconds(max(1_000, min(timeoutMs, 1_800_000)))
            _ = sem.wait(timeout: deadline)
            let snap = status()
            stop()
            return snap
        }
        return status()
    }

    public func status() -> [String: Any] {
        lock.withLock {
            guard let st = state else {
                return ["ok": true, "active": false, "finished": true, "step_count": 0]
            }
            var out = st.toStatusDict(active: pollTimer != nil, restrictedMode: lastRestrictedMode)
            out["ok"] = true
            return out
        }
    }

    public func advance(stepIndex: Int? = nil) -> [String: Any] {
        let shouldFinish: Bool = lock.withLock {
            guard var st = state else { return true }
            if let idx = stepIndex {
                st.goTo(index: idx)
            } else {
                st.markDone(by: .agentAdvance)
            }
            self.state = st
            self.baselineDomHash = nil
            self.lastRenderedStepIndex = -1
            return st.isFinished
        }
        if shouldFinish {
            let snap = status()
            finishAndTeardown(reason: "completed")
            return snap
        }
        activateCurrentStep()
        return status()
    }

    public func stop(reason: String = "stopped") {
        let (timer, proc, wfd, rfd, sem): (DispatchSourceTimer?, Process?, Int32, Int32, DispatchSemaphore?) = lock.withLock {
            if var st = state, !st.stopped {
                st.stop(reason: reason)
                state = st
            }
            let t = pollTimer; pollTimer = nil
            let p = hudProcess; hudProcess = nil
            let w = hudWriteFd; hudWriteFd = -1
            let r = hudReadFd; hudReadFd = -1
            let s = waitSemaphore; waitSemaphore = nil
            return (t, p, w, r, s)
        }
        timer?.cancel()
        if wfd >= 0 {
            let quitLine = Data("{\"cmd\":\"quit\"}\n".utf8)
            _ = quitLine.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    return Darwin.write(wfd, base, raw.count)
                }
                return 0
            }
            Darwin.close(wfd)
        }
        if rfd >= 0 { Darwin.close(rfd) }
        if let proc, proc.isRunning {
            proc.terminate()
        }
        sem?.signal()
    }

    private func finishAndTeardown(reason: String) {
        stop(reason: reason)
    }

    private func spawnHUDIfNeeded() {
        guard let spec = Self.defaultHelperSpec() else { return }
        let proc = Process()
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        proc.executableURL = spec.program
        proc.arguments = spec.arguments
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            try? stdinPipe.fileHandleForReading.close()
            try? stdinPipe.fileHandleForWriting.close()
            try? stdoutPipe.fileHandleForReading.close()
            try? stdoutPipe.fileHandleForWriting.close()
            return
        }
        try? stdinPipe.fileHandleForReading.close()
        try? stdoutPipe.fileHandleForWriting.close()

        let rawW = stdinPipe.fileHandleForWriting.fileDescriptor
        let dupW = fcntl(rawW, F_DUPFD_CLOEXEC, 3)
        try? stdinPipe.fileHandleForWriting.close()
        if dupW >= 0 { _ = fcntl(dupW, F_SETNOSIGPIPE, 1) }

        let rawR = stdoutPipe.fileHandleForReading.fileDescriptor
        let dupR = fcntl(rawR, F_DUPFD_CLOEXEC, 3)
        try? stdoutPipe.fileHandleForReading.close()

        lock.withLock {
            self.hudProcess = proc
            self.hudWriteFd = dupW
            self.hudReadFd = dupR
        }

        if dupR >= 0 {
            DispatchQueue.global(qos: .userInteractive).async { [weak self] in
                var pending = Data()
                var buf = [UInt8](repeating: 0, count: 1024)
                while true {
                    let n = buf.withUnsafeMutableBytes { raw -> Int in
                        guard let base = raw.baseAddress else { return -1 }
                        return Darwin.read(dupR, base, raw.count)
                    }
                    if n <= 0 {
                        if n < 0 && errno == EINTR { continue }
                        break
                    }
                    pending.append(contentsOf: buf[0..<n])
                    while let nl = pending.firstIndex(of: 0x0A) {
                        let lineData = pending.subdata(in: 0..<nl)
                        pending.removeSubrange(0...nl)
                        if let obj = JSONCodec.parseObject(lineData),
                           let ev = obj["event"] as? String {
                            self?.handleHUDEvent(ev)
                        }
                    }
                }
            }
        }
    }

    private func sendHUDCommand(_ payload: [String: Any]) {
        let fd = lock.withLock { hudWriteFd }
        guard fd >= 0 else { return }
        let line = JSONCodec.stringify(payload) + "\n"
        guard let data = line.data(using: .utf8) else { return }
        lock.withLock {
            guard hudWriteFd == fd else { return }
            _ = data.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    return Darwin.write(fd, base, raw.count)
                }
                return 0
            }
        }
    }

    private func handleHUDEvent(_ event: String) {
        switch event {
        case "done", "auto_done":
            let source: GuideCompletionSource = (event == "auto_done") ? .autoExpect : .userDone
            let alreadyCelebrating = lock.withLock { () -> Bool in
                if isCelebrating { return true }
                isCelebrating = true
                return false
            }
            if alreadyCelebrating { return }
            sendHUDCommand(["cmd": "celebrate"])
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .milliseconds(380)) { [weak self] in
                guard let self else { return }
                let finished = self.lock.withLock { () -> Bool in
                    self.isCelebrating = false
                    guard var st = self.state else { return true }
                    st.markDone(by: source)
                    self.state = st
                    self.baselineDomHash = nil
                    self.lastRenderedStepIndex = -1
                    return st.isFinished
                }
                if finished { self.finishAndTeardown(reason: "completed") }
                else { self.activateCurrentStep() }
            }
        case "skip":
            let finished = lock.withLock { () -> Bool in
                self.isCelebrating = false
                guard var st = state else { return true }
                st.markSkipped(by: .userSkip)
                state = st
                baselineDomHash = nil
                lastRenderedStepIndex = -1
                return st.isFinished
            }
            if finished { finishAndTeardown(reason: "completed") }
            else { activateCurrentStep() }
        case "prev":
            lock.withLock {
                self.isCelebrating = false
                guard var st = state else { return }
                st.goPrev()
                state = st
                baselineDomHash = nil
                lastRenderedStepIndex = -1
            }
            activateCurrentStep()
        case "refocus":
            lock.withLock { self.lastRenderedStepIndex = -1 }
            activateCurrentStep()
        case "stop":
            finishAndTeardown(reason: "user_stopped")
        default:
            break
        }
    }

    private func startPollingLoop() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + .milliseconds(550), repeating: .milliseconds(550))
        timer.setEventHandler { [weak self] in
            self?.pollTick()
        }
        lock.withLock {
            self.pollTimer = timer
        }
        timer.resume()
    }

    private func chromePid() -> pid_t? {
        NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == "com.google.Chrome" || $0.localizedName == "Google Chrome"
        })?.processIdentifier
    }

    private func chromeHasOpenModalSheet() -> Bool {
        if let pid = chromePid(), ChromeBridge.detectOpenModalSheet(chromePid: pid) != nil {
            return true
        }
        if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for win in list {
                let owner = win[kCGWindowOwnerName as String] as? String ?? ""
                guard owner == "Google Chrome" else { continue }
                let layer = win[kCGWindowLayer as String] as? Int ?? 0
                guard layer > 0 else { continue }
                if let b = win[kCGWindowBounds as String] as? [String: Any],
                   let rect = CGRect(dictionaryRepresentation: b as CFDictionary),
                   rect.width >= 180, rect.height >= 120 {
                    return true
                }
            }
        }
        return false
    }

    private func chromeCGWindows() -> [(number: Int, name: String, rect: GlobalRect)] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var results: [(number: Int, name: String, rect: GlobalRect)] = []
        for win in list {
            let owner = win[kCGWindowOwnerName as String] as? String ?? ""
            guard owner == "Google Chrome" else { continue }
            let layer = win[kCGWindowLayer as String] as? Int ?? 1
            guard layer == 0 else { continue }
            guard let b = win[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: b as CFDictionary),
                  rect.width >= 200, rect.height >= 150 else { continue }
            let num = win[kCGWindowNumber as String] as? Int ?? -1
            let name = win[kCGWindowName as String] as? String ?? ""
            results.append((
                number: num,
                name: name,
                rect: GlobalRect(x: Double(rect.origin.x), y: Double(rect.origin.y), width: Double(rect.size.width), height: Double(rect.size.height))
            ))
        }
        return results
    }

    /// Resolve Chrome window bounds reliably via `CGWindowListCopyWindowInfo` (+ JS fallback).
    private func resolveChromeWindowRect(
        chromeWindowId: Int?,
        tabInfo: [String: Any]?,
        jsRect: GlobalRect? = nil
    ) -> GlobalRect? {
        let allWins = chromeCGWindows()
        // Prefer full browser windows over small download/extension popups.
        let mainWins = allWins.filter { $0.rect.width >= 400 && $0.rect.height >= 300 }
        let pool = mainWins.isEmpty ? allWins : mainWins

        // 1. Exact CGWindowNumber match if available
        if let wid = chromeWindowId, let exact = pool.first(where: { $0.number == wid }) {
            return exact.rect
        }

        // 2. Match against tab title prefix (Chrome titles in CGWindowList match active tab titles)
        if let rawTitle = (tabInfo?["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTitle.isEmpty, rawTitle != "<REDACTED>" {
            let prefix = String(rawTitle.prefix(16)).lowercased()
            if let titleHit = pool.first(where: { !$0.name.isEmpty && $0.name.lowercased().contains(prefix) }) {
                return titleHit.rect
            }
        }

        // 3. Closest origin/size match to JS window.screenX/screenY/outerWidth/outerHeight
        if let jr = jsRect, jr.width >= 200, jr.height >= 150 {
            let closest = pool.min { a, b in
                let da = abs(a.rect.x - jr.x) + abs(a.rect.y - jr.y) + abs(a.rect.width - jr.width) + abs(a.rect.height - jr.height)
                let db = abs(b.rect.x - jr.x) + abs(b.rect.y - jr.y) + abs(b.rect.width - jr.width) + abs(b.rect.height - jr.height)
                return da < db
            }
            if let best = closest {
                let dist = abs(best.rect.x - jr.x) + abs(best.rect.y - jr.y) + abs(best.rect.width - jr.width) + abs(best.rect.height - jr.height)
                if dist <= 160 { return best.rect }
            }
        }

        // 4. 1-indexed window_index in front-to-back CGWindowList z-order
        if let wIdx = tabInfo?["window_index"] as? Int, wIdx >= 1, wIdx <= pool.count {
            return pool[wIdx - 1].rect
        }

        // 5. Fallback to frontmost Chrome main window or JS rect
        if let first = pool.first {
            return first.rect
        }
        if let jr = jsRect, jr.width >= 200, jr.height >= 150 {
            return jr
        }
        return nil
    }

    private func activateCurrentStep() {
        let snapshot = lock.withLock { () -> (GuideStep, Int, Int, [String])? in
            guard let st = state, let cur = st.currentStep else { return nil }
            return (cur, st.activeIndex, st.steps.count, st.statuses.map(\.rawValue))
        }
        guard let (step, activeIdx, totalCount, statuses) = snapshot else { return }

        var windowRect: GlobalRect?
        var targetRect: GlobalRect?
        var restricted = false
        var modalOpen = false
        var resolvedTid: Int?
        var foundBaselineHash: String?
        let isChromeStep = step.tabId != nil || step.urlContains != nil

        if isChromeStep {
            modalOpen = chromeHasOpenModalSheet()
            if !modalOpen, let tabsRes = try? chromeBridge.tabs(),
               let tabList = tabsRes["tabs"] as? [[String: Any]] {
                let matched: [String: Any]? = {
                    if let tid = step.tabId {
                        return tabList.first { ($0["tab_id"] as? Int) == tid }
                    }
                    if let needle = step.urlContains?.lowercased(), !needle.isEmpty {
                        return tabList.first { item in
                            if (item["restricted"] as? Bool) == true { return false }
                            let u = (item["url"] as? String ?? "").lowercased()
                            let t = (item["title"] as? String ?? "").lowercased()
                            return u.contains(needle) || t.contains(needle)
                        }
                    }
                    return nil
                }()
                if let m = matched {
                    resolvedTid = m["tab_id"] as? Int
                    let isRest = (m["restricted"] as? Bool) ?? false
                    let mURL = m["url"] as? String
                    let mTitle = m["title"] as? String
                    restricted = GuidePolicy.shouldSkipJS(restrictedFlag: isRest, url: mURL, title: mTitle)
                    let cwId = m["chrome_window_id"] as? Int
                    if let tid = resolvedTid {
                        _ = try? chromeBridge.focusTab(windowIndex: nil, tabIndex: nil, tabId: tid, urlContains: nil, background: false)
                        Thread.sleep(forTimeInterval: 0.12)
                    }
                    windowRect = resolveChromeWindowRect(chromeWindowId: cwId, tabInfo: m)

                    // STRICT ZERO-JS GUARANTEE: never inject JS into restricted tabs or during modal sheets.
                    if !restricted, let tid = resolvedTid, (step.selector != nil || step.targetText != nil || (step.expect?.needsPageJS == true)) {
                        var evalArgs: [String: Any] = ["scroll": true]
                        if let s = step.selector { evalArgs["selector"] = s }
                        if let t = step.targetText { evalArgs["target_text"] = t }
                        do {
                            let ev = try chromeBridge.evalJS(GuideCoordinateProjector.buildLocateTargetJS(), tabId: tid, evalArgs: evalArgs)
                            if let r = ev["result"] as? [String: Any] {
                                foundBaselineHash = r["domHash"] as? String
                                let sx = (r["screenX"] as? NSNumber)?.doubleValue ?? 0
                                let sy = (r["screenY"] as? NSNumber)?.doubleValue ?? 0
                                let ow = (r["outerWidth"] as? NSNumber)?.doubleValue ?? 0
                                let oh = (r["outerHeight"] as? NSNumber)?.doubleValue ?? 0
                                let ih = (r["innerHeight"] as? NSNumber)?.doubleValue ?? 0
                                let jsWinRect = (ow >= 200 && oh >= 150) ? GlobalRect(x: sx, y: sy, width: ow, height: oh) : nil
                                windowRect = resolveChromeWindowRect(chromeWindowId: cwId, tabInfo: m, jsRect: jsWinRect) ?? windowRect
                                if (r["found"] as? Bool) == true,
                                   let x = (r["x"] as? NSNumber)?.doubleValue,
                                   let y = (r["y"] as? NSNumber)?.doubleValue,
                                   let w = (r["w"] as? NSNumber)?.doubleValue,
                                   let h = (r["h"] as? NSNumber)?.doubleValue {
                                    targetRect = GuideCoordinateProjector.projectChromeRectToGlobal(
                                        viewportX: x, viewportY: y, viewportWidth: w, viewportHeight: h,
                                        screenX: sx, screenY: sy, outerHeight: oh, innerHeight: ih,
                                        windowRect: windowRect
                                    )
                                }
                            }
                        } catch {
                            let msg = String(describing: error)
                            if msg.contains("MODAL_SHEET_OPEN") {
                                modalOpen = true
                                targetRect = nil
                            }
                        }
                    }
                }
            } else {
                // Keep pill docked to Chrome's live CGWindow even while NSOpenPanel blocks Apple Events.
                resolvedTid = step.tabId
                windowRect = resolveChromeWindowRect(chromeWindowId: nil, tabInfo: nil)
            }
        } else if let appName = step.app ?? step.bundleId {
            let ws = NSWorkspace.shared
            if let running = ws.runningApplications.first(where: {
                ($0.bundleIdentifier?.lowercased() == appName.lowercased()) ||
                ($0.localizedName?.lowercased() == appName.lowercased())
            }) {
                running.activate()
                let pid = running.processIdentifier
                if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
                   let win = list.first(where: { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && (($0[kCGWindowLayer as String] as? Int) ?? 1) == 0 }),
                   let b = win[kCGWindowBounds as String] as? [String: Any],
                   let rect = CGRect(dictionaryRepresentation: b as CFDictionary) {
                    windowRect = GlobalRect(x: Double(rect.origin.x), y: Double(rect.origin.y), width: Double(rect.size.width), height: Double(rect.size.height))
                }
            }
        }

        let statusMode: String
        if modalOpen {
            statusMode = "dialog_open"
            targetRect = nil
        } else if restricted {
            statusMode = "restricted"
            targetRect = nil
        } else if isChromeStep {
            statusMode = "watching"
        } else {
            statusMode = "manual"
        }

        lock.withLock {
            self.lastRestrictedMode = restricted
            self.currentTabId = resolvedTid ?? self.currentTabId
            self.currentWindowRect = windowRect
            self.lastRenderedTargetRect = targetRect
            self.lastRenderedWindowRect = windowRect
            self.lastRenderedModalOpen = modalOpen
            self.lastRenderedRestricted = restricted
            self.lastRenderedStepIndex = activeIdx
            if let h = foundBaselineHash, self.baselineDomHash == nil {
                self.baselineDomHash = h
            }
        }

        var cmd: [String: Any] = [
            "cmd": "render",
            "active_index": activeIdx,
            "step_count": totalCount,
            "statuses": statuses,
            "title": step.title,
            "instruction": step.instruction,
            "receipt": step.receipt,
            "restricted": restricted,
            "status_mode": statusMode
        ]
        if let warning = step.warning { cmd["warning"] = warning }
        if let targetLabel = step.targetLabel { cmd["target_label"] = targetLabel }
        if let wr = windowRect { cmd["window_rect"] = wr.toArray() }
        if let tr = targetRect { cmd["target_rect"] = tr.toArray() }
        sendHUDCommand(cmd)
    }

    private func pollTick() {
        let info = lock.withLock { () -> (GuideStep, Int, Int, [String], Int?, Bool, String?, GlobalRect?, GlobalRect?, GlobalRect?, Bool, Bool, Int, Bool)? in
            guard let st = state, let cur = st.currentStep, !st.isFinished else { return nil }
            return (
                cur, st.activeIndex, st.steps.count, st.statuses.map(\.rawValue),
                currentTabId, lastRestrictedMode, baselineDomHash, currentWindowRect,
                lastRenderedTargetRect, lastRenderedWindowRect, lastRenderedModalOpen,
                lastRenderedRestricted, lastRenderedStepIndex, isCelebrating
            )
        }
        guard let (step, activeIdx, totalCount, statuses, tidOpt, restricted, baseHash, oldWinRect, lastTarget, lastWin, lastModal, lastRest, lastStepIdx, celebrating) = info else {
            return
        }
        if celebrating { return }
        guard step.tabId != nil || step.urlContains != nil else { return }

        // Detect open NSOpenPanel / modal sheet cleanly before invoking Apple Events.
        let sheetOpen = chromeHasOpenModalSheet()
        if sheetOpen {
            let wr = resolveChromeWindowRect(chromeWindowId: nil, tabInfo: nil) ?? oldWinRect
            let needsUpdate = (lastStepIdx != activeIdx) || !lastModal ||
                GuideCoordinateProjector.rectDeltaExceeded(old: lastWin, new: wr, threshold: 2.0)
            guard needsUpdate else { return }
            lock.withLock {
                self.currentWindowRect = wr
                self.lastRenderedTargetRect = nil
                self.lastRenderedWindowRect = wr
                self.lastRenderedModalOpen = true
                self.lastRenderedStepIndex = activeIdx
            }
            var cmd: [String: Any] = [
                "cmd": "render",
                "active_index": activeIdx,
                "step_count": totalCount,
                "statuses": statuses,
                "title": step.title,
                "instruction": step.instruction,
                "receipt": step.receipt,
                "restricted": restricted,
                "status_mode": "dialog_open"
            ]
            if let warning = step.warning { cmd["warning"] = warning }
            if let targetLabel = step.targetLabel { cmd["target_label"] = targetLabel }
            if let wr { cmd["window_rect"] = wr.toArray() }
            sendHUDCommand(cmd)
            return
        }

        // Sheet just closed: re-run full activation to immediately restore target spotlight!
        if lastModal {
            activateCurrentStep()
            return
        }

        guard let tid = tidOpt else {
            activateCurrentStep()
            return
        }

        if let tabsRes = try? chromeBridge.tabs(),
           let tabList = tabsRes["tabs"] as? [[String: Any]],
           let tab = tabList.first(where: { ($0["tab_id"] as? Int) == tid }) {
            let tabURL = tab["url"] as? String
            let nowRestricted = GuidePolicy.shouldSkipJS(
                restrictedFlag: (tab["restricted"] as? Bool) ?? restricted,
                url: tabURL,
                title: tab["title"] as? String
            )

            // Evaluate auto-advance predicate.
            if let exp = step.expect {
                var matched = false
                if nowRestricted || !exp.needsPageJS {
                    matched = exp.evaluate(url: tabURL, pageText: nil, selectorPresent: nil, domHash: nil, baselineDomHash: baseHash)
                } else {
                    var eArgs: [String: Any] = [:]
                    if let sel = exp.selectorAbsent { eArgs["selector_absent"] = sel }
                    if let ev = try? chromeBridge.evalJS(GuideCoordinateProjector.buildPollExpectJS(), tabId: tid, evalArgs: eArgs),
                       let r = ev["result"] as? [String: Any] {
                        matched = exp.evaluate(
                            url: (r["url"] as? String) ?? tabURL,
                            pageText: r["textSample"] as? String,
                            selectorPresent: r["selectorPresent"] as? Bool,
                            domHash: r["domHash"] as? String,
                            baselineDomHash: baseHash
                        )
                    }
                }
                if matched {
                    handleHUDEvent("auto_done")
                    return
                }
            }

            let cwId = tab["chrome_window_id"] as? Int
            var wr = resolveChromeWindowRect(chromeWindowId: cwId, tabInfo: tab) ?? oldWinRect
            var newTargetRect: GlobalRect?
            var detectedModal = false

            if !nowRestricted && (step.selector != nil || step.targetText != nil) {
                var evalArgs: [String: Any] = ["scroll": false]
                if let s = step.selector { evalArgs["selector"] = s }
                if let t = step.targetText { evalArgs["target_text"] = t }
                do {
                    let ev = try chromeBridge.evalJS(GuideCoordinateProjector.buildLocateTargetJS(), tabId: tid, evalArgs: evalArgs)
                    if let r = ev["result"] as? [String: Any] {
                        let sx = (r["screenX"] as? NSNumber)?.doubleValue ?? 0
                        let sy = (r["screenY"] as? NSNumber)?.doubleValue ?? 0
                        let ow = (r["outerWidth"] as? NSNumber)?.doubleValue ?? 0
                        let oh = (r["outerHeight"] as? NSNumber)?.doubleValue ?? 0
                        let ih = (r["innerHeight"] as? NSNumber)?.doubleValue ?? 0
                        let jsWinRect = (ow >= 200 && oh >= 150) ? GlobalRect(x: sx, y: sy, width: ow, height: oh) : nil
                        wr = resolveChromeWindowRect(chromeWindowId: cwId, tabInfo: tab, jsRect: jsWinRect) ?? wr
                        if (r["found"] as? Bool) == true,
                           let x = (r["x"] as? NSNumber)?.doubleValue,
                           let y = (r["y"] as? NSNumber)?.doubleValue,
                           let w = (r["w"] as? NSNumber)?.doubleValue,
                           let h = (r["h"] as? NSNumber)?.doubleValue {
                            newTargetRect = GuideCoordinateProjector.projectChromeRectToGlobal(
                                viewportX: x, viewportY: y, viewportWidth: w, viewportHeight: h,
                                screenX: sx, screenY: sy, outerHeight: oh, innerHeight: ih,
                                windowRect: wr
                            )
                        }
                    }
                } catch {
                    if String(describing: error).contains("MODAL_SHEET_OPEN") {
                        detectedModal = true
                    }
                }
            }

            // Anti-jitter deadband: skip redundant IPC if nothing moved > 2px.
            let changed = (lastStepIdx != activeIdx)
                || (lastRest != nowRestricted)
                || (lastModal != detectedModal)
                || GuideCoordinateProjector.rectDeltaExceeded(old: lastWin, new: wr, threshold: 2.0)
                || GuideCoordinateProjector.rectDeltaExceeded(old: lastTarget, new: newTargetRect, threshold: 2.0)
            guard changed else { return }

            lock.withLock {
                self.currentWindowRect = wr
                self.lastRestrictedMode = nowRestricted
                self.lastRenderedWindowRect = wr
                self.lastRenderedTargetRect = newTargetRect
                self.lastRenderedModalOpen = detectedModal
                self.lastRenderedRestricted = nowRestricted
                self.lastRenderedStepIndex = activeIdx
            }

            let statusMode = detectedModal ? "dialog_open" : (nowRestricted ? "restricted" : "watching")
            var cmd: [String: Any] = [
                "cmd": "render",
                "active_index": activeIdx,
                "step_count": totalCount,
                "statuses": statuses,
                "title": step.title,
                "instruction": step.instruction,
                "receipt": step.receipt,
                "restricted": nowRestricted,
                "status_mode": statusMode
            ]
            if let warning = step.warning { cmd["warning"] = warning }
            if let targetLabel = step.targetLabel { cmd["target_label"] = targetLabel }
            if let wr { cmd["window_rect"] = wr.toArray() }
            if !detectedModal, !nowRestricted, let tr = newTargetRect { cmd["target_rect"] = tr.toArray() }
            sendHUDCommand(cmd)
        }
    }

    deinit {
        stop()
    }
}
