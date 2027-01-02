#!/usr/bin/env python3
"""Exercise shipped TandemCore GuideCoordinateProjector & Coordinates public inits
across primary, secondary (left/right/above negative-CG-Y/below), drag-then-resize,
collapse/expand, all 4 clamp edges, and multi-display clamping.

Usage: python3 3-projector-edge-cases.py <tandem-repo-root>
"""
import pathlib
import shutil
import subprocess
import sys

SWIFT_DRIVER = r'''
import AppKit
import CoreGraphics
import Foundation
import TandemCore

var failures: [String] = []
func expect(_ cond: Bool, _ msg: String) {
    if cond {
        print("PASS: \(msg)")
    } else {
        print("FAIL: \(msg)")
        failures.append(msg)
    }
}

// 1. Primary display (1440x900, menu bar 25)
let pH = 900.0
let primaryVis = GlobalRect(x: 0, y: 25, width: 1440, height: 875)
let primaryVisNs = DisplayGeometry.globalRectToAppKit(primaryVis, primaryScreenHeight: pH)

// 2. Secondary display ABOVE primary (negative CG Y: y = -1080..0, visible y = -1055..0)
let aboveVis = GlobalRect(x: 0, y: -1055, width: 1920, height: 1055)
let aboveVisNs = DisplayGeometry.globalRectToAppKit(aboveVis, primaryScreenHeight: pH)
let winAboveA = GlobalRect(x: 100, y: -900, width: 1000, height: 600)
let winAboveB = GlobalRect(x: 100, y: -780, width: 1000, height: 600) // +120 down in CG
let aAboveA = GuideCoordinateProjector.appKitAnchorTopLeft(windowRect: winAboveA, screenVisibleFrame: aboveVis, primaryScreenHeight: pH)
let aAboveB = GuideCoordinateProjector.appKitAnchorTopLeft(windowRect: winAboveB, screenVisibleFrame: aboveVis, primaryScreenHeight: pH)
expect(abs(aAboveA.y - 1800.0) < 0.01 && abs(aAboveB.y - 1680.0) < 0.01,
       "negative CG Y above-primary anchor tracks +120 CG down as -120 AppKit (a=\(aAboveA), b=\(aAboveB))")
let card = CGSize(width: 430, height: 180)
let off = CGPoint(x: 50, y: -30)
let pAboveA = GuideCoordinateProjector.anchoredPillFrame(anchorTopLeft: aAboveA, userOffset: off, pillSize: card, screenVisibleAppKit: aboveVisNs)
let pAboveB = GuideCoordinateProjector.anchoredPillFrame(anchorTopLeft: aAboveB, userOffset: off, pillSize: card, screenVisibleAppKit: aboveVisNs)
expect(abs(pAboveA.origin.x - 150.0) < 0.01 && abs(pAboveA.maxY - 1770.0) < 0.01 && abs((pAboveB.origin.y - pAboveA.origin.y) - (-120.0)) < 0.01,
       "negative CG Y above-primary anchoredPillFrame exact offset + -120 move")

// 3. Secondary display LEFT of primary (negative CG X: x = -1920..0)
let leftVis = GlobalRect(x: -1920, y: 25, width: 1920, height: 1055)
let leftVisNs = DisplayGeometry.globalRectToAppKit(leftVis, primaryScreenHeight: pH)
let clampedLeft = GuideCoordinateProjector.anchoredPillFrame(anchorTopLeft: CGPoint(x: -5000, y: 5000), userOffset: .zero, pillSize: card, screenVisibleAppKit: leftVisNs)
expect(abs(clampedLeft.minX - (-1908.0)) < 0.01 && abs(clampedLeft.maxY - (leftVisNs.maxY - 12.0)) < 0.01,
       "negative CG X left-display clamps left edge to -1908 and top edge to maxY-12 (got \(clampedLeft))")

// 4. Secondary display BELOW primary (CG y = 900..1980, AppKit y = -1080..0)
let belowVis = GlobalRect(x: 0, y: 925, width: 1920, height: 1055)
let belowVisNs = DisplayGeometry.globalRectToAppKit(belowVis, primaryScreenHeight: pH)
let winBelowA = GlobalRect(x: 100, y: 1000, width: 1000, height: 600)
let winBelowB = GlobalRect(x: 100, y: 1120, width: 1000, height: 600)
let aBelowA = GuideCoordinateProjector.appKitAnchorTopLeft(windowRect: winBelowA, screenVisibleFrame: belowVis, primaryScreenHeight: pH)
let aBelowB = GuideCoordinateProjector.appKitAnchorTopLeft(windowRect: winBelowB, screenVisibleFrame: belowVis, primaryScreenHeight: pH)
let pBelowA = GuideCoordinateProjector.anchoredPillFrame(anchorTopLeft: aBelowA, userOffset: off, pillSize: card, screenVisibleAppKit: belowVisNs)
let pBelowB = GuideCoordinateProjector.anchoredPillFrame(anchorTopLeft: aBelowB, userOffset: off, pillSize: card, screenVisibleAppKit: belowVisNs)
expect(abs(aBelowA.y - (-100.0)) < 0.01 && abs((pBelowB.origin.y - pBelowA.origin.y) - (-120.0)) < 0.01,
       "below-primary display tracks +120 CG down as -120 AppKit (got dy=\(pBelowB.origin.y - pBelowA.origin.y))")

// 5. Drag-then-resize (bottom-right resize keeps top-left anchor stable) + collapse/expand keeps top edge stable
let winOrig = GlobalRect(x: 100, y: 100, width: 1000, height: 600)
let winTall = GlobalRect(x: 100, y: 100, width: 1200, height: 780)
let aOrig = GuideCoordinateProjector.appKitAnchorTopLeft(windowRect: winOrig, screenVisibleFrame: primaryVis, primaryScreenHeight: pH)
let aTall = GuideCoordinateProjector.appKitAnchorTopLeft(windowRect: winTall, screenVisibleFrame: primaryVis, primaryScreenHeight: pH)
let pExpanded = GuideCoordinateProjector.anchoredPillFrame(anchorTopLeft: aOrig, userOffset: off, pillSize: CGSize(width: 430, height: 200), screenVisibleAppKit: primaryVisNs)
let pResized = GuideCoordinateProjector.anchoredPillFrame(anchorTopLeft: aTall, userOffset: off, pillSize: CGSize(width: 430, height: 200), screenVisibleAppKit: primaryVisNs)
let pCollapsed = GuideCoordinateProjector.anchoredPillFrame(anchorTopLeft: aTall, userOffset: off, pillSize: CGSize(width: 430, height: 40), screenVisibleAppKit: primaryVisNs)
expect(aOrig == aTall && pExpanded == pResized && abs(pCollapsed.maxY - pExpanded.maxY) < 0.01,
       "drag-then-resize preserves frame & collapse pins top edge maxY=\(pCollapsed.maxY)")

// 6. windowRect == nil fallback uses screenVisibleFrame
let aNil = GuideCoordinateProjector.appKitAnchorTopLeft(windowRect: nil, screenVisibleFrame: primaryVis, primaryScreenHeight: pH)
expect(abs(aNil.x - 0.0) < 0.01 && abs(aNil.y - 875.0) < 0.01,
       "nil windowRect falls back to screenVisibleFrame top-left (got \(aNil))")

// 7. Coordinates.swift public init invariants
let gNeg = GlobalRect(x: -50, y: -100, width: -20, height: -30)
let wNeg = WindowRect(x: 10, y: 20, width: -5, height: -1)
let iNeg = ImageRect(x: 0, y: 0, width: -100, height: -200)
expect(gNeg.width == 0 && gNeg.height == 0 && gNeg == CoordinateSpace.globalRect(x: -50, y: -100, width: -20, height: -30),
       "GlobalRect public init clamps negative w/h to 0 and matches CoordinateSpace.globalRect")
expect(wNeg.width == 0 && wNeg.height == 0 && wNeg == CoordinateSpace.windowRect(x: 10, y: 20, width: -5, height: -1),
       "WindowRect public init clamps negative w/h to 0 and matches CoordinateSpace.windowRect")
expect(iNeg.width == 0 && iNeg.height == 0 && iNeg == CoordinateSpace.imageRect(x: 0, y: 0, width: -100, height: -200),
       "ImageRect public init clamps negative w/h to 0 and matches CoordinateSpace.imageRect")

// 8. Multi-display behavior check matching GuideHUD.swift:1735-1768
let disp1Frame = GlobalRect(x: 0, y: 0, width: 1440, height: 900)
let disp2Frame = GlobalRect(x: 1440, y: 0, width: 1920, height: 1080)
let disp2Vis = GlobalRect(x: 1440, y: 25, width: 1920, height: 1055)
// 8a. Window 99.9% on Display 2 straddling Display 1 by 1 px
let straddleWin = GlobalRect(x: 1439, y: 100, width: 1000, height: 700)
let displays: [(String, GlobalRect, GlobalRect)] = [("Display1", disp1Frame, primaryVis), ("Display2", disp2Frame, disp2Vis)]
let picked = displays.first(where: { $0.1.intersects(straddleWin) })!
print("INFO_STRADDLE: picked=\(picked.0) for window x=1439..2439 (99.9% on Display2)")
// 8b. User drags Step Card onto Display 2 (x=1600) while Chrome stays on Display 1 (x=100)
let chromeOn1 = GlobalRect(x: 100, y: 100, width: 1000, height: 700)
let anchor1 = GuideCoordinateProjector.appKitAnchorTopLeft(windowRect: chromeOn1, screenVisibleFrame: primaryVis, primaryScreenHeight: pH)
let dragToDisp2Offset = CGPoint(x: 1600 - anchor1.x, y: -20)
let snappedBack = GuideCoordinateProjector.anchoredPillFrame(anchorTopLeft: anchor1, userOffset: dragToDisp2Offset, pillSize: card, screenVisibleAppKit: primaryVisNs)
print("INFO_DRAG_DISP2: dragged_x=1600 -> clamped_to_disp1_x=\(snappedBack.origin.x) (maxX=\(snappedBack.maxX))")

if !failures.isEmpty {
    print("FAILURES=\(failures.count)")
    exit(1)
}
print("ALL_PROJECTOR_EDGE_CASES_PASS")
'''

def main() -> int:
    repo = pathlib.Path(sys.argv[1]).resolve()
    work = pathlib.Path("/tmp/review-tandem-v361-20270101/repros/_proj_driver")
    if work.exists():
        shutil.rmtree(work)
    work.mkdir(parents=True)
    try:
        driver_swift = work / "driver.swift"
        driver_swift.write_text(SWIFT_DRIVER, encoding="utf-8")
        # Ensure release build exists (or use existing .build/release)
        build_dir = repo / ".build/release"
        if not (build_dir / "Modules/TandemCore.swiftmodule").exists() and not (build_dir / "TandemCore.swiftmodule").exists():
            subprocess.run(["swift", "build", "-c", "release", "--target", "TandemCore"], cwd=repo, check=True)
        # Find TandmCore.swiftmodule and object files
        mod_dirs = list((repo / ".build/release").glob("**/TandemCore.swiftmodule"))
        mod_dir = mod_dirs[0].parent if mod_dirs else (repo / ".build/release")
        # Compile via swift package with local package dependency (cleanest, handles all frameworks + CTandemFast)
        pkg_dir = work / "pkg"
        (pkg_dir / "Sources/Driver").mkdir(parents=True)
        (pkg_dir / "Sources/Driver/main.swift").write_text(SWIFT_DRIVER, encoding="utf-8")
        (pkg_dir / "Package.swift").write_text(f'''// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "Driver",
    platforms: [.macOS(.v14)],
    dependencies: [.package(path: "{repo}")],
    targets: [
        .executableTarget(
            name: "Driver",
            dependencies: [.product(name: "TandemCore", package: "tandem")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
''', encoding="utf-8")
        p = subprocess.run(["swift", "run", "--package-path", str(pkg_dir)], capture_output=True, text=True)
        print(p.stdout)
        if p.stderr:
            # filter just errors if any
            errs = [l for l in p.stderr.splitlines() if "error:" in l]
            if errs:
                print("\n".join(errs), file=sys.stderr)
        return p.returncode
    finally:
        if work.exists():
            shutil.rmtree(work)

if __name__ == "__main__":
    raise SystemExit(main())
