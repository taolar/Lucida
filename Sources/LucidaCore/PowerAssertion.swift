import Foundation
import IOKit.pwr_mgt

/// 任务执行与 iCloud 监看期间的原生防休眠锁（替代外部 caffeinate 进程）
public final class PowerAssertion {
    private var assertionID: IOPMAssertionID = 0
    private var active = false

    public init() {}

    public func acquire(reason: String = "Lucida 正在处理摄影成片与云端同步") {
        guard !active else { return }
        let res = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &assertionID
        )
        active = (res == kIOReturnSuccess)
    }

    public func release() {
        guard active else { return }
        IOPMAssertionRelease(assertionID)
        assertionID = 0
        active = false
    }

    deinit {
        release()
    }
}
