extension Task where Failure == Never {
    /// The result, or nil if it isn't ready within `timeout`. The task itself carries on.
    func value(within timeout: Duration) async -> Success? {
        let (results, continuation) = AsyncStream.makeStream(of: Success?.self)
        let waiter = Task<Void, Never> {
            continuation.yield(await value)
            continuation.finish()
        }
        let timer = Task<Void, Never> {
            try? await Task<Never, Never>.sleep(for: timeout)
            continuation.yield(nil)
            continuation.finish()
        }
        defer {
            timer.cancel()
            waiter.cancel()
        }
        for await result in results { return result }
        return nil
    }
}
