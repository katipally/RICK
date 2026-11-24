import ApplicationServices
import Foundation
import Testing
@testable import RComputer

final class FakeAXNode: UIElementRef, @unchecked Sendable {
    var info: UINode
    var kids: [FakeAXNode]
    init(_ role: String, _ title: String = "", frame: CGRect? = nil, value: String = "", subrole: String = "", placeholder: String = "", _ kids: [FakeAXNode] = []) {
        info = UINode(role: role, subrole: subrole, title: title, value: value, placeholder: placeholder, frame: frame)
        self.kids = kids
    }
    func node() -> UINode { info }
    func children() -> [any UIElementRef] { kids }
    func related(_ attribute: String) -> (any UIElementRef)? { nil }
}

func fakeButton(_ title: String, _ frame: CGRect) -> FakeAXNode { FakeAXNode(kAXButtonRole, title, frame: frame) }

@Suite struct ControlsMapTests {
    private let region = CGRect(x: 100, y: 50, width: 800, height: 600)

    private func map(_ root: FakeAXNode, region: CGRect? = nil, pixels: CGSize = CGSize(width: 1600, height: 1200), budget: WalkBudget = WalkBudget(seconds: 5, maxNodes: 1_500)) -> ControlsMap {
        ControlsMap.build(root: root, region: region ?? self.region, pixelSize: pixels, budget: budget)
    }

    @Test func controlsAreListedInReadingOrderWithPixelCenters() {
        let root = FakeAXNode(kAXApplicationRole, frame: nil, [FakeAXNode(kAXWindowRole, frame: region, [
            fakeButton("Export", CGRect(x: 200, y: 100, width: 80, height: 30)),
            fakeButton("Back", CGRect(x: 120, y: 100, width: 40, height: 30)),
            FakeAXNode(kAXCheckBoxRole, "Wrap", frame: CGRect(x: 120, y: 60, width: 20, height: 20))])])
        let controls = map(root)
        #expect(controls.controls.map(\.label) == ["Wrap", "Back", "Export"])
        #expect(controls.controls.map(\.id) == [1, 2, 3])
        #expect(controls.prompt == """
        1 | "Wrap" | checkbox | 60,40
        2 | "Back" | button | 80,130
        3 | "Export" | button | 280,130
        """)
        #expect(controls.control(3)?.frame == CGRect(x: 200, y: 100, width: 80, height: 30))
        #expect(controls.control(9) == nil)
    }

    @Test func pixelCentersFollowThePictureScaleAtAnyDensity() {
        let root = FakeAXNode(kAXWindowRole, frame: region, [fakeButton("Export", CGRect(x: 200, y: 100, width: 80, height: 30))])
        #expect(map(root, pixels: CGSize(width: 800, height: 600)).controls.first?.pixel == CGPoint(x: 140, y: 65))
        #expect(map(root, pixels: CGSize(width: 2400, height: 1800)).controls.first?.pixel == CGPoint(x: 420, y: 195))
        #expect(map(root, pixels: CGSize(width: 400, height: 900)).controls.first?.pixel == CGPoint(x: 70, y: 97.5))
    }

    @Test func secureAndPasswordLikeFieldsAreLeftOutWithEverythingInsideThem() {
        let secure = FakeAXNode(kAXTextFieldRole, "Code", frame: CGRect(x: 120, y: 80, width: 100, height: 20), subrole: kAXSecureTextFieldSubrole,
                          [fakeButton("Inside", CGRect(x: 125, y: 82, width: 20, height: 16))])
        let named = FakeAXNode(kAXTextFieldRole, "Password", frame: CGRect(x: 120, y: 120, width: 100, height: 20))
        let plain = FakeAXNode(kAXTextFieldRole, "Search", frame: CGRect(x: 120, y: 160, width: 100, height: 20), value: "hunter2")
        let controls = map(FakeAXNode(kAXWindowRole, frame: region, [secure, named, plain]))
        #expect(controls.controls.map(\.label) == ["Search"])
        #expect(!controls.prompt.contains("hunter2"))
    }

    @Test func aFieldGivesItsRoleAndLabelNeverItsValue() {
        let field = FakeAXNode(kAXTextFieldRole, frame: CGRect(x: 120, y: 80, width: 100, height: 20), value: "private note", placeholder: "Add a note")
        let controls = map(FakeAXNode(kAXWindowRole, frame: region, [field]))
        #expect(controls.prompt == #"1 | "Add a note" | text field | 140,80"#)
    }

    @Test func aScrollAreaClipsWhatItHolds() {
        let area = CGRect(x: 100, y: 50, width: 400, height: 100)
        let scroll = FakeAXNode(kAXScrollAreaRole, frame: area, [
            fakeButton("Visible", CGRect(x: 110, y: 60, width: 80, height: 30)),
            fakeButton("Half", CGRect(x: 110, y: 120, width: 80, height: 60)),
            fakeButton("Sliver", CGRect(x: 110, y: 146, width: 80, height: 30)),
            fakeButton("Below", CGRect(x: 110, y: 300, width: 80, height: 30))])
        let controls = map(FakeAXNode(kAXWindowRole, frame: region, [scroll, fakeButton("Outside", CGRect(x: 110, y: 400, width: 80, height: 30))]))
        #expect(controls.controls.map(\.label) == ["Visible", "Half", "Outside"])
        #expect(controls.control(2)?.frame == CGRect(x: 110, y: 120, width: 80, height: 30))
    }

    @Test func controlsOutsideTheRegionOrTooSmallAreSkipped() {
        let root = FakeAXNode(kAXWindowRole, frame: nil, [
            fakeButton("Left", CGRect(x: -400, y: 100, width: 80, height: 30)),
            fakeButton("Edge", CGRect(x: 60, y: 100, width: 50, height: 30)),
            fakeButton("Tiny", CGRect(x: 200, y: 100, width: 6, height: 6)),
            fakeButton("Fine", CGRect(x: 200, y: 200, width: 8, height: 8))])
        let controls = map(root)
        #expect(controls.controls.map(\.label) == ["Edge", "Fine"])
        #expect(controls.control(1)?.frame == CGRect(x: 100, y: 100, width: 10, height: 30))
    }

    @Test func nothingToReadGivesAnEmptyMap() {
        #expect(map(FakeAXNode(kAXApplicationRole)).controls.isEmpty)
        #expect(map(FakeAXNode(kAXApplicationRole)).prompt == "")
        let root = FakeAXNode(kAXWindowRole, frame: region, [fakeButton("Export", CGRect(x: 200, y: 100, width: 80, height: 30))])
        #expect(map(root, region: CGRect(x: 100, y: 50, width: 0, height: 600)).controls.isEmpty)
        #expect(map(root, pixels: CGSize(width: 0, height: 0)).controls.isEmpty)
        #expect(map(root, region: CGRect(x: Double.nan, y: 0, width: 10, height: 10)).controls.isEmpty)
    }

    @Test func atMostSixtyControlsAndLabeledOnesKeepTheirPlace() {
        let unlabeled = (0..<30).map { fakeButton("", CGRect(x: 110, y: 60 + Double($0) * 10, width: 20, height: 9)) }
        let labeled = (0..<50).map { fakeButton("B\($0)", CGRect(x: 300, y: 60 + Double($0) * 10, width: 20, height: 9)) }
        let controls = map(FakeAXNode(kAXWindowRole, frame: region, unlabeled + labeled))
        #expect(controls.controls.count == 60)
        #expect(controls.controls.filter { !$0.label.isEmpty }.count == 50)
        #expect(controls.controls.map(\.frame.minY) == controls.controls.map(\.frame.minY).sorted())
    }

    @Test func theWalkStopsAtItsNodeBudgetAndSurvivesADeepTree() {
        let wide = FakeAXNode(kAXWindowRole, frame: region, (0..<500).map { fakeButton("B\($0)", CGRect(x: 110, y: 60, width: 20, height: 20)) })
        #expect(map(wide, budget: WalkBudget(seconds: 5, maxNodes: 50)).controls.count == 49)
        var deep = fakeButton("Bottom", CGRect(x: 110, y: 60, width: 20, height: 20))
        for _ in 0..<400 { deep = FakeAXNode(kAXGroupRole, frame: region, [deep]) }
        #expect(map(deep).controls.map(\.label) == ["Bottom"])
        #expect(map(deep, budget: WalkBudget(seconds: 5, maxNodes: 100)).controls.isEmpty)
    }

    @Test func labelsAreFlattenedAndCutAtFortyCharacters() {
        let long = FakeAXNode(kAXButtonRole, "Save\n  the whole\tthing " + String(repeating: "x", count: 100), frame: CGRect(x: 110, y: 60, width: 20, height: 20))
        let label = map(FakeAXNode(kAXWindowRole, frame: region, [long])).controls[0].label
        #expect(label.count == 41 && label.hasPrefix("Save the whole thing xxx") && label.hasSuffix("…"))
        #expect(!map(FakeAXNode(kAXWindowRole, frame: region, [long])).prompt.contains("\n"))
    }

    @Test func aControlIsFoundByTheSpotNearItInEitherSpace() {
        let root = FakeAXNode(kAXWindowRole, frame: region, [
            fakeButton("Export", CGRect(x: 200, y: 100, width: 80, height: 30)),
            fakeButton("Far", CGRect(x: 700, y: 500, width: 80, height: 30))])
        let controls = map(root)
        #expect(controls.nearest(toPoint: CGPoint(x: 210, y: 110), radius: 0)?.label == "Export")
        #expect(controls.nearest(toPoint: CGPoint(x: 290, y: 110), radius: 12)?.label == "Export")
        #expect(controls.nearest(toPoint: CGPoint(x: 290, y: 110), radius: 5) == nil)
        #expect(controls.nearest(toPixel: CGPoint(x: 280, y: 130), radius: 0)?.label == "Export")
        #expect(controls.nearest(toPixel: CGPoint(x: 380, y: 130), radius: 30)?.label == "Export")
        #expect(controls.nearest(toPixel: CGPoint(x: 380, y: 130), radius: 10) == nil)
        #expect(ControlsMap(region: region, pixelSize: .zero).nearest(toPixel: .zero, radius: 10) == nil)
    }

    @Test func theSmallestControlWinsWhereTheyNest() {
        let root = FakeAXNode(kAXWindowRole, frame: region, [
            FakeAXNode(kAXPopUpButtonRole, "Menu", frame: CGRect(x: 200, y: 100, width: 200, height: 40)),
            fakeButton("Inner", CGRect(x: 210, y: 105, width: 30, height: 30))])
        #expect(map(root).nearest(toPoint: CGPoint(x: 220, y: 120), radius: 0)?.label == "Inner")
    }

    @Test func aControlReportsWhereItIsNowAndNilWhenGone() async {
        let element = fakeButton("Export", CGRect(x: 200, y: 100, width: 80, height: 30))
        let controls = map(FakeAXNode(kAXWindowRole, frame: region, [element]))
        element.info.frame = CGRect(x: 300, y: 200, width: 80, height: 30)
        #expect(await controls.controls[0].liveFrame() == CGRect(x: 300, y: 200, width: 80, height: 30))
        element.info.frame = nil
        #expect(await controls.controls[0].liveFrame() == nil)
    }
}

@Suite struct GlanceFrameTests {
    @Test func aPixelMapsToAScreenPointAtAnyScale() {
        let frame = GlanceFrame(jpeg: Data(), region: CGRect(x: -1_920, y: 100, width: 1_920, height: 1_080), pixelSize: CGSize(width: 960, height: 540), pid: 1)
        #expect(frame.point(atPixel: 480, 270) == CGPoint(x: -960, y: 640))
        #expect(frame.point(atPixel: 0, 0) == CGPoint(x: -1_920, y: 100))
        let empty = GlanceFrame(jpeg: Data(), region: .zero, pixelSize: .zero, pid: 1)
        #expect(empty.point(atPixel: 5, 5) == .zero)
    }
}
