@testable import IrisKit

/// #1897: `.person` carries why it asked, so a test that only asks "did the person approve it?" matches any ask:
/// `source ~= .person`.
enum ApprovedByPerson { case person }

func ~= (lhs: AppState.ApprovalSource?, _: ApprovedByPerson) -> Bool {
    if case .person = lhs { return true }
    return false
}
