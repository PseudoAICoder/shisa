import Foundation
import FSKit
import os
import ShisaFSProtocol
import ShisaXPC

let log = Logger(subsystem: ControlIdentity.fileSystem, category: "fs")

final class ShisaFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations {
    func probeResource(resource: FSResource, replyHandler: @escaping (FSProbeResult?, (any Error)?) -> Void) {
        guard let path = resource as? FSPathURLResource else {
            replyHandler(.notRecognized, nil)
            return
        }
        let identity = VolumeIdentity.uuid(forResource: path.url)
        replyHandler(.usable(name: ShisaVolume.volumeName, containerID: FSContainerIdentifier(uuid: identity)), nil)
    }

    func loadResource(resource: FSResource, options: FSTaskOptions, replyHandler: @escaping (FSVolume?, (any Error)?) -> Void) {
        guard let path = resource as? FSPathURLResource else {
            replyHandler(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        log.notice("load \(path.url.path, privacy: .public)")
        containerStatus = .ready
        let volume = ShisaVolume(resource: path.url) { onEvent, onDisconnect in
            if ProbeVolume.isProbe(path.url) { return ProbeSource() }
            return ModuleConnection(onEvent: onEvent, onReconnect: {}, onDisconnect: onDisconnect)
        }
        replyHandler(volume, nil)
    }

    func unloadResource(resource: FSResource, options: FSTaskOptions, replyHandler: @escaping ((any Error)?) -> Void) {
        replyHandler(nil)
    }
}
