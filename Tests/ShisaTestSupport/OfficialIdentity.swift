import ShisaCore

extension BuildIdentity {
    package static func officialFixture(_ flavor: BuildFlavor) -> Self {
        BuildIdentity(flavor: flavor, team: "DUH2FZN555", baseBundle: "tech.samma.apps.shisa")
    }
}
