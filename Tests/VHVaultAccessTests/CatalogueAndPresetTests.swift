import Foundation
import Testing
import VHCore
@testable import VHVaultAccess

/// The rule of what an AI app may hold on this Mac, against the real vl-rbac library linked into the app.
@Suite struct CatalogueAndPresetTests {
    /// Worth: catches a library whose C ABI changed under this module's marshalling.
    @Test func theLinkedLibraryIsTheOneThisModuleWasWrittenFor() {
        #expect(Rbac.abi == Rbac.expectedABI)
        #expect(!Rbac.version.isEmpty)
    }

    /// Worth: a permission the library's catalogue adds is neither offered nor granted until someone places it; this
    /// fails until it is placed in AccessPermissions (offered, or a not-here family with its reason).
    @Test func everyCataloguePermissionIsPlaced() throws {
        let catalogue = try Rbac.catalogue()
        #expect(catalogue.count > 30)
        for permission in catalogue where !AccessPermissions.isOffered(permission.qualified) {
            #expect(AccessPermissions.notHere.keys.contains { permission.qualified.hasPrefix($0) },
                    "\(permission.qualified) isn't placed: add it to AccessPermissions.offered or a notHere family")
        }
        // Every offered permission is one the library has, and one a path override can scope (files and folders).
        let byName = Dictionary(uniqueKeysWithValues: catalogue.map { ($0.qualified, $0) })
        for qualified in AccessPermissions.offered {
            let entry = try #require(byName[qualified], "\(qualified) isn't in the library's catalogue")
            #expect(entry.overridable, "\(qualified)")
            #expect(entry.module == "vault.fs.files" || entry.module == "vault.fs.directories", "\(qualified)")
        }
        #expect(try AccessPermissions.catalogue().map(\.qualified).sorted() == AccessPermissions.offered.sorted())
    }

    /// Worth: role management, sync and sharing are never offered, so no stored or preset role can carry them here.
    @Test func roleSyncAndSharingAreNotOffered() throws {
        for permission in try Rbac.catalogue() {
            let q = permission.qualified
            if q.hasPrefix("vault.roles.") || q.hasPrefix("vault.sync.") || q.contains(".share.") {
                #expect(!AccessPermissions.isOffered(q), "\(q)")
                #expect(AccessPermissions.whyNot(q) != nil)
            }
        }
        #expect(AccessPermissions.whyNot("vault.fs.files.someday") == "Not placed on this Mac yet, so never granted.")
    }

    /// Worth: pins which basic roles the page offers: the presets that still differ once stripped, first in the
    /// library's order, none that grants nothing.
    @Test func theOfferedPresetsAreThoseThatStillDiffer() throws {
        let offered = try BasicRoles.offered()
        #expect(offered.map(\.name) == ["guest", "reader", "contributor", "editor", "manager"])
        #expect(offered.first { $0.name == "reader" }?.sameAs == ["role_manager", "sync_operator"])
        #expect(offered.first { $0.name == "manager" }?.sameAs == ["power_user", "full"])
        // Each grants strictly more than the one before.
        for (a, b) in zip(offered, offered.dropFirst()) { #expect(a.granted.isStrictSubset(of: b.granted), "\(a.name) < \(b.name)") }
        #expect(offered.allSatisfy { $0.granted.isSubset(of: AccessPermissions.offered) })
    }

    /// Worth: stripping takes every permission that isn't offered out of a role, presets included, and keeps the rest.
    @Test func strippingKeepsOnlyOfferedPermissions() throws {
        let catalogue = try Rbac.catalogue()
        for name in BasicRoles.presetNames {
            let preset = try RbacRole.preset(name)
            let stripped = try AccessPermissions.stripped(preset)
            for permission in catalogue {
                let had = try preset.granted(permission.qualified)
                let has = try stripped.granted(permission.qualified)
                if AccessPermissions.isOffered(permission.qualified) {
                    #expect(has == had, "\(name) \(permission.qualified)")
                } else {
                    #expect(!has, "\(name) keeps \(permission.qualified)")
                }
            }
        }
        // "full" grants role management, sync and public sharing in the library; none of it survives here.
        let full = try RbacRole.preset("full")
        #expect(try full.granted("vault.roles.assign"))
        #expect(try full.granted("vault.fs.files.share.public"))
        #expect(try !AccessPermissions.stripped(full).granted("vault.roles.assign"))
    }

    /// Worth: the editor validates folder patterns with the library's tokenizer, not a Swift copy.
    @Test func globsAreTheLibrarys() throws {
        #expect(Rbac.globProblem("/docs/**") == nil)
        #expect(Rbac.globProblem("docs") != nil)
        #expect(Rbac.globProblem("/a/***") != nil)
        #expect(try Rbac.glob("/docs/**", matches: "/docs/a/b.txt"))
        #expect(try !Rbac.glob("/docs/*", matches: "/docs/a/b.txt"))
    }

    /// Worth: the plain-words summary follows the permissions, not a role's name.
    @Test func theSummarySaysWhatTheRoleDoes() throws {
        let reader = try #require(try BasicRoles.offered().first { $0.name == "reader" })
        let summary = AccessWords.summary(reader.granted)
        #expect(summary.can == "Can list folders, preview files, read and download files, and copy.")
        #expect(summary.cannot?.hasPrefix("Can't add files") == true)
        #expect(AccessWords.summary([]).can == "Can't do anything in this vault.")
    }
}
