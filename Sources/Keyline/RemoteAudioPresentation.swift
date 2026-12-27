/// Describes the whole bridge, not just capture from the remote. Client demand
/// and sample amplitude do not establish whether the output is transferring.
struct RemoteAudioPresentation {
    let title: String
    let isTransferring: Bool
    /// Only actual output problems, not inactivity, disabled input or unknown demand.
    let issue: String?

    init(capture: RemoteMicrophoneController, output: AudioPipe) {
        if let failure = output.outputFailure {
            title = failure
            issue = output.isRemoteInputEnabled ? failure : nil
            isTransferring = false
        } else if capture.isReceiving && !capture.teardownUnconfirmed {
            isTransferring = output.isSessionOutputActive && output.isOutputIORunning
            title = isTransferring ? capture.status : "收到音频，但输出未运行"
            issue = output.isRemoteInputEnabled && !isTransferring ? title : nil
        } else {
            title = capture.status
            issue = nil
            isTransferring = false
        }
    }
}
