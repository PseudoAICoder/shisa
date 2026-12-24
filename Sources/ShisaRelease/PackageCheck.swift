import Foundation

/// The check of `postinstall` step 5 (install spec 10.3): the pending manifest against the pkg that `installer`
/// ran and the app that it installed. `shisa-verify-release` exits with `exitCode`.
public enum PackageCheckFailure: Error, Equatable, Sendable, CustomStringConvertible {
    case unreadable(String)
    case keys(String)
    case malformed(ManifestError)
    case signature(ManifestError)
    case pkgDigest(manifest: String, pkg: String)
    case pkgSize(manifest: Int, pkg: UInt64)
    case build(manifest: Int, installed: Int)
    case epoch(manifest: Int, installed: Int)

    public var exitCode: Int32 {
        switch self {
        case .unreadable: 66
        case .keys: 78
        case .malformed: 65
        case .signature: 10
        case .pkgDigest, .pkgSize: 11
        case .build: 12
        case .epoch: 13
        }
    }

    public var description: String {
        switch self {
        case .unreadable(let what): "cannot read \(what)"
        case .keys(let reason): "built-in manifest keys: \(reason)"
        case .malformed(let error): error.description
        case .signature(let error): error.description
        case .pkgDigest(let manifest, let pkg): "pkg sha256 \(pkg) differs from manifest pkg_sha256 \(manifest)"
        case .pkgSize(let manifest, let pkg): "pkg size \(pkg) differs from manifest pkg_size \(manifest)"
        case .build(let manifest, let installed): "manifest build \(manifest) differs from installed CFBundleVersion \(installed)"
        case .epoch(let manifest, let installed): "manifest epoch \(manifest) differs from installed ShisaSecurityEpoch \(installed)"
        }
    }
}

public enum PackageCheck {
    public static let usage = """
        usage: shisa-verify-release --manifest <path> --pkg <path> --app <installed app>

        Checks a release manifest (install spec 10.3 step 5, 12.2): both signatures with the manifest key built
        into <app>, sha256 and size of <pkg> equal pkg_sha256 and pkg_size, and build and epoch equal
        CFBundleVersion and ShisaSecurityEpoch of <app>. Run it only after codesign has checked <app>.

        Exit status:
          0   the manifest is valid for this pkg and app
          10  a manifest signature is missing or invalid, or next_keys does not announce the app's key
          11  sha256 or size of the pkg differs from the manifest
          12  build differs from CFBundleVersion of the app
          13  epoch differs from ShisaSecurityEpoch of the app
          64  usage error
          65  the manifest is not a valid manifest
          66  a file cannot be read
          78  the app has no usable manifest keys (missing, malformed or placeholder)
        """

    public static func keysURL(app: URL) -> URL {
        app.appending(path: "Contents/Resources/\(BuiltInKeys.resourceName).json")
    }

    public static func verify(manifest manifestURL: URL, pkg: URL, app: URL) throws(PackageCheckFailure) -> ReleaseManifest {
        guard let data = try? Data(contentsOf: manifestURL) else { throw .unreadable(manifestURL.path) }
        let installed: InstalledBuild
        do {
            installed = try InstalledBuild(infoPlist: app.appending(path: "Contents/Info.plist"))
        } catch {
            throw .unreadable("Info.plist of \(app.path)")
        }
        let keys: BuiltInKeys
        do {
            keys = try BuiltInKeys.load(keysURL(app: app))
        } catch {
            throw .keys(error.description)
        }
        guard !keys.isPlaceholder else { throw .keys("placeholder keys") }
        let manifest: ReleaseManifest
        do {
            manifest = try ReleaseManifest(data: data)
        } catch {
            throw .malformed(error)
        }
        do {
            try manifest.verifyAnchored(own: keys.manifest)
        } catch {
            throw .signature(error)
        }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: pkg.path),
              let size = (attributes[.size] as? NSNumber)?.uint64Value,
              let digest = try? sha256Hex(fileAt: pkg)
        else { throw .unreadable(pkg.path) }
        guard UInt64(manifest.pkgSize) == size else { throw .pkgSize(manifest: manifest.pkgSize, pkg: size) }
        guard digest == manifest.pkgSHA256 else { throw .pkgDigest(manifest: manifest.pkgSHA256, pkg: digest) }
        guard manifest.build == installed.build else { throw .build(manifest: manifest.build, installed: installed.build) }
        guard manifest.epoch == installed.epoch else { throw .epoch(manifest: manifest.epoch, installed: installed.epoch) }
        return manifest
    }
}
