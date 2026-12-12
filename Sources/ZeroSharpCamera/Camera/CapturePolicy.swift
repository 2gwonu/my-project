enum CapturePolicy {
    // 包含采集、串行冲洗和等待相册写入的任务。
    static func hasCapacity(pending: Int, highResolution: Bool) -> Bool {
        pending < (highResolution ? 1 : 3)
    }
}
