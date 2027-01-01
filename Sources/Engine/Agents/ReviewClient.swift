protocol ReviewClient: Sendable {
    func usage(_ registration: Registration) throws -> Usage
    func connect(_ review: Review, id: String, session: String, resume: Bool) throws -> Channel
}
