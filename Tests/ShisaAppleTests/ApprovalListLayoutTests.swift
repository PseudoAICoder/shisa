import Testing
@testable import ShisaApple

struct ApprovalListLayoutTests {
    @Test func shortListsUseOnlyTheRowsTheyNeed() {
        #expect(ApprovalListLayout.visibleRows(for: []) == [])
        #expect(ApprovalListLayout.visibleRows(for: [1]) == [1])
        #expect(ApprovalListLayout.visibleRows(for: [1, 2, 1]) == [1, 2, 1])
        #expect(ApprovalListLayout.visibleRows(for: [8]) == [8])
    }

    @Test func longListsLeaveRoomForTheOtherSections() {
        #expect(ApprovalListLayout.visibleRows(for: [1000]) == [8])
        #expect(ApprovalListLayout.visibleRows(for: [30, 1]) == [6, 1])
        #expect(ApprovalListLayout.visibleRows(for: [1, 60, 1]) == [1, 4, 1])
        #expect(ApprovalListLayout.visibleRows(for: [1, 200, 80, 1]) == [1, 2, 2, 1])
        #expect(ApprovalListLayout.visibleRows(for: [40, 90, 12]) == [2, 2, 2])
    }
}
