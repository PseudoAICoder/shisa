import ShisaFSProtocol
import ShisaXPC

/// Answers the requests of a volume while it is open.
protocol VolumeSource: Sendable {
    func open()
    func close()
    func send(_ request: ModuleRequest, completion: @escaping (ModuleAnswer) -> Void)
}

extension ModuleConnection: VolumeSource {}

struct ProbeSource: VolumeSource {
    func open() {}

    func close() {}

    func send(_ request: ModuleRequest, completion: @escaping (ModuleAnswer) -> Void) {
        completion(ModuleAnswer(reply: ProbeVolume.answer(to: request)))
    }
}
