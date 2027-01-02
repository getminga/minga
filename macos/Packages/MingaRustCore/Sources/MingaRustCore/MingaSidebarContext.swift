import CMingaMacosCore

extension MingaChromeSnapshot {
    public var sidebarContext: (token: UInt64, epoch: UInt64)? {
        let token = minga_chrome_sidebar_context(handle, false)
        let epoch = minga_chrome_sidebar_context(handle, true)
        guard token != 0, epoch != 0 else { return nil }
        return (token, epoch)
    }
}
