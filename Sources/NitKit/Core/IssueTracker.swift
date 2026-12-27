/// Where issues can be filed.
public enum IssueTracker: CaseIterable, Sendable {
    case linear, github

    var name: String { self == .linear ? "Linear" : "GitHub" }
}

extension QASession {
    /// This session with its links to `tracker` where the rules for shipping look for those to Linear, so what may be
    /// filed, updated or told is decided in one place for both. A GitHub issue goes by its number, like `#42`, and its
    /// repository stands in for Linear's ID. Only for reading: saving it would lose the links to Linear.
    func linked(to tracker: IssueTracker) -> QASession {
        guard tracker == .github else { return self }
        var session = self
        session.walkthroughIssueIdentifier = githubIssueNumber.map { "#\($0)" }
        session.walkthroughIssueURL = githubIssueURL
        session.walkthroughLinearIssueID = githubIssueRepo
        session.walkthroughLinearSubmissionKey = githubSubmissionKey
        session.uploadedVideoURL = nil
        session.pins = pins.map { pin in
            var linked = pin
            linked.linearIssueIdentifier = pin.githubIssueNumber.map { "#\($0)" }
            linked.linearIssueURL = pin.githubIssueURL
            linked.linearIssueID = pin.githubIssueRepo
            linked.linearIncludesWalkthrough = pin.githubIncludesWalkthrough
            linked.linearSubmissionKey = pin.githubSubmissionKey
            linked.uploadedAssetURLs = pin.githubAssetURLs ?? [:]
            return linked
        }
        return session
    }

    /// What to call issues shown together. Numbers from several repositories come with theirs, like `acme/web#42`.
    static func names(of issues: [(identifier: String, id: String?)]) -> [String] {
        let isAmbiguous = Set(issues.filter { $0.identifier.hasPrefix("#") }.map { $0.id?.lowercased() }).count > 1
        return issues.map { isAmbiguous && $0.identifier.hasPrefix("#") ? ($0.id ?? "") + $0.identifier : $0.identifier }
    }

    /// Saves one step of shipping to `tracker` as soon as it happens.
    mutating func record(_ event: LinearShipEvent, in tracker: IssueTracker) {
        guard tracker == .github else { return record(event) }
        if case .commented(let pinIDs, let commentID) = event {
            if pinIDs.isEmpty { githubCommentID = commentID }
            for index in pins.indices where pinIDs.contains(pins[index].id) { pins[index].githubCommentID = commentID }
            return
        }
        var linked = linked(to: .github)
        linked.record(event)
        func number(_ identifier: String?) -> Int? { identifier.flatMap { Int($0.dropFirst()) } }
        githubIssueNumber = number(linked.walkthroughIssueIdentifier)
        githubIssueURL = linked.walkthroughIssueURL
        githubIssueRepo = linked.walkthroughLinearIssueID
        githubSubmissionKey = linked.walkthroughLinearSubmissionKey
        githubIncludesWalkthrough = githubIssueNumber == nil ? nil : true
        for (index, pin) in linked.pins.enumerated() {
            pins[index].githubIssueNumber = number(pin.linearIssueIdentifier)
            pins[index].githubIssueURL = pin.linearIssueURL
            pins[index].githubIssueRepo = pin.linearIssueID
            pins[index].githubIncludesWalkthrough = pin.linearIncludesWalkthrough
            pins[index].githubSubmissionKey = pin.linearSubmissionKey
            pins[index].githubAssetURLs = pin.uploadedAssetURLs.isEmpty ? nil : pin.uploadedAssetURLs
        }
    }
}
