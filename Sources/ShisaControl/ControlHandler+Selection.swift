import Foundation
import ShisaCore

extension ControlHandler {
    struct Target {
        let file: VaultFile
        let link: VaultLink?
        let path: String

        var reference: FileRef { FileRef(id: file.id, path: path, groups: file.groups) }
    }

    func target(_ file: VaultFile, link: VaultLink?) -> Target {
        let path = link.map { LinkLocator(paths: paths).currentPath($0, name: file.name) } ?? file.name
        return Target(file: file, link: link, path: path)
    }

    func linkAt(_ path: String, in catalog: VaultCatalog) -> VaultLink? {
        let tilde = paths.tildePath(paths.expand(path))
        if let stored = catalog.link(path: tilde) { return stored }
        let locator = LinkLocator(paths: paths)
        return catalog.links.first { link in
            catalog.file(id: link.fileID).map { locator.currentPath(link, name: $0.name) == tilde } ?? false
        }
    }

    func folderPath(_ path: String) -> String {
        paths.tildePath(paths.expand(path))
    }

    func resolve(_ selection: FileSelection) throws -> [Target] {
        let chosen = try select(selection, requireFolderFiles: true)
        guard !chosen.isEmpty else { throw ControlFailure(.notFound, "no protected files match") }
        return chosen
    }

    func select(_ selection: FileSelection, requireFolderFiles: Bool) throws -> [Target] {
        let catalog = volume.catalog
        let active = catalog.files.filter { $0.state == .active }
        var chosen: [Target] = []
        func take(_ file: VaultFile, _ link: VaultLink?) {
            if !chosen.contains(where: { $0.file.id == file.id }) { chosen.append(target(file, link: link)) }
        }
        if selection.all {
            for file in active { take(file, catalog.links(of: file.id).first) }
        }
        for path in selection.paths {
            let tilde = paths.tildePath(paths.expand(path))
            guard let link = linkAt(path, in: catalog), let file = active.first(where: { $0.id == link.fileID }) else {
                throw ControlFailure(.notFound, "\(tilde) is not protected")
            }
            take(file, link)
        }
        for group in selection.groups {
            try GroupName.validate(group)
            let members = active.filter { $0.groups.contains(group) }
            guard !members.isEmpty else { throw ControlFailure(.notFound, "no protected file is in group \(GroupName.display(group))") }
            for file in members { take(file, catalog.links(of: file.id).first) }
        }
        let locator = LinkLocator(paths: paths)
        for folder in selection.folders {
            let tilde = folderPath(folder)
            let members = active.flatMap { file in
                catalog.links(of: file.id).filter { FolderRules.parent(of: locator.currentPath($0, name: file.name)) == tilde }
                    .map { (file, $0) }
            }
            if members.isEmpty && requireFolderFiles {
                throw ControlFailure(.notFound, "no protected file is directly in \(tilde)")
            }
            for (file, link) in members { take(file, link) }
        }
        return chosen
    }
}
