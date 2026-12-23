import Foundation
import Testing
#if os(macOS)
@testable import LuckyClashMac
#else
@testable import LuckyClash
#endif

struct CustomProfileDraftTests {
    @Test func refreshesDiamondDependenciesOnceInSourceOrder() throws {
        let source = dependencyProfile("Source")
        let left = dependencyProfile("Left", sources: [source.id])
        let right = dependencyProfile("Right", sources: [source.id])
        let leaf = dependencyProfile("Leaf", sources: [left.id, right.id])
        let unrelated = dependencyProfile("Unrelated")
        let order = try CustomProfileRecipe.refreshOrder(
            after: source.id, in: [leaf, right, unrelated, left, source]
        )
        #expect(order.count == 3)
        #expect(Set(order.prefix(2)) == [left.id, right.id])
        #expect(order.last == leaf.id)
    }

    @Test func rejectsSourceDependencyCyclesBeforeRebuilding() {
        var first = dependencyProfile("First")
        let second = dependencyProfile("Second", sources: [first.id])
        first.customRecipe = CustomProfileRecipe(sourceProfileIDs: [second.id], manualLinks: "", groups: [], rules: [])
        #expect(throws: (any Error).self) {
            try CustomProfileRecipe.refreshOrder(after: first.id, in: [first, second])
        }
        #expect(throws: (any Error).self) {
            try CustomProfileRecipe.refreshOrder(after: first.id, in: [second, first])
        }
    }

    @Test func rawYamlWithoutRecipeDoesNotJoinDependencyUpdates() throws {
        let source = dependencyProfile("Source")
        var edited = dependencyProfile("Edited", sources: [source.id])
        edited.customRecipe = nil
        let downstream = dependencyProfile("Downstream", sources: [edited.id])
        #expect(try CustomProfileRecipe.refreshOrder(after: source.id, in: [source, edited, downstream]).isEmpty)
    }

    private func dependencyProfile(_ name: String, sources: [UUID]? = nil) -> Profile {
        var profile = Profile(id: UUID(), name: name, nodes: [], selectedNodeID: UUID(),
                              engine: .clash, clashRevision: UUID())
        if let sources {
            profile.customRecipe = CustomProfileRecipe(sourceProfileIDs: sources, manualLinks: "", groups: [], rules: [])
        }
        return profile
    }

    @Test @MainActor func resolvesCurrentSourceAndDetectsStaleOrMissingRevisions() throws {
        let id = UUID(), oldRevision = UUID(), newRevision = UUID()
        let source = Profile(id: id, name: "Source", nodes: [], selectedNodeID: UUID(),
                             engine: .clash, clashRevision: newRevision)
        let group = CustomProfileDraft.Group(name: "Proxy", type: "select", members: ["New"],
                                             providers: [], testURL: "")
        var recipe = CustomProfileRecipe(sourceProfileIDs: [id], manualLinks: "", groups: [group], rules: [],
                                         sourceRevisions: [id: oldRevision])
        #expect(recipe.sourcesChanged(in: [source]))
        let references = try CustomProfileDraft.references(recipe: recipe, profiles: [source])
        let resolved = try CustomProfileDraft.resolve(references, manualLinks: "") { _ in
            "proxies:\n  - {name: New, type: socks5, server: example.com, port: 1080}\n"
        }
        #expect(resolved.inventory.proxyNames == ["New"])
        recipe.sourceRevisions = resolved.revisions
        #expect(!recipe.sourcesChanged(in: [source]))
        #expect(recipe.sourcesChanged(in: []))
        #expect(throws: (any Error).self) {
            try CustomProfileDraft.references(recipe: recipe, profiles: [])
        }
        #expect(throws: (any Error).self) {
            try CustomProfileDraft.references(recipe: recipe, profiles: [source], excluding: id)
        }
        let restoredRevision = UUID()
        recipe.remapSourceRevisions(original: [id: newRevision], restored: [id: restoredRevision])
        #expect(recipe.sourceRevisions?[id] == restoredRevision)
        recipe.sourceRevisions = [id: oldRevision]
        recipe.remapSourceRevisions(original: [id: newRevision], restored: [id: restoredRevision])
        #expect(recipe.sourceRevisions?[id] == oldRevision)
    }

    @Test func recipeSurvivesProfileEncodingAndOldProfilesStillDecode() throws {
        let group = CustomProfileDraft.Group(name: "Proxy", type: "select", members: ["Node"],
                                             providers: [], testURL: "")
        let source = UUID()
        var profile = Profile(id: UUID(), name: "Custom", nodes: [], selectedNodeID: UUID())
        profile.customRecipe = CustomProfileRecipe(sourceProfileIDs: [source], manualLinks: "ss://example",
                                                  groups: [group], rules: ["MATCH,Proxy"])
        let encoded = try JSONEncoder().encode(profile)
        let restored = try JSONDecoder().decode(Profile.self, from: encoded)
        #expect(restored.customRecipe?.sourceProfileIDs == [source])
        #expect(restored.customRecipe?.manualLinks == "ss://example")
        #expect(restored.customRecipe?.groups.first?.id == group.id)
        #expect(restored.customRecipe?.groups.first?.members == ["Node"])
        #expect(restored.customRecipe?.rules == ["MATCH,Proxy"])

        var old = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        old.removeValue(forKey: "customRecipe")
        let legacy = try JSONSerialization.data(withJSONObject: old)
        #expect(try JSONDecoder().decode(Profile.self, from: legacy).customRecipe == nil)
    }

    @Test func buildsGroupsAndAddsFallbackRule() throws {
        let source = CustomProfileDraft.Source(name: "source", yaml: """
        proxies:
          - {name: Node, type: socks5, server: example.com, port: 1080}
        """)
        let inventory = try CustomProfileDraft.inventory([source])
        let group = CustomProfileDraft.Group(name: "Proxy", type: "select", members: ["Node"],
                                             providers: [], testURL: "")
        let yaml = try CustomProfileDraft.build(inventory: inventory, groups: [group],
                                               rules: ["DOMAIN-SUFFIX,example.com,DIRECT"])
        #expect(yaml.contains("MATCH,Proxy"))
        let imported = try ClashImport.parse(Data(yaml.utf8))
        #expect(imported.nodes.map(\.name) == ["Node"])
        #expect(imported.groups.first?.name == "Proxy")
    }

    @Test func rejectsDuplicateNodesAndMissingRuleTarget() throws {
        let source = CustomProfileDraft.Source(name: "source", yaml: """
        proxies:
          - {name: Node, type: socks5, server: example.com, port: 1080}
        """)
        #expect(throws: (any Error).self) { try CustomProfileDraft.inventory([source, source]) }
        let inventory = try CustomProfileDraft.inventory([source])
        let group = CustomProfileDraft.Group(name: "Proxy", type: "select", members: ["Node"],
                                             providers: [], testURL: "")
        #expect(throws: (any Error).self) {
            try CustomProfileDraft.build(inventory: inventory, groups: [group], rules: ["MATCH,Deleted"])
        }
    }

    @Test func rejectsCyclesAndRulesAfterMatch() throws {
        let source = CustomProfileDraft.Source(name: "source", yaml: """
        proxies:
          - {name: Node, type: socks5, server: example.com, port: 1080}
        """)
        let inventory = try CustomProfileDraft.inventory([source])
        let first = CustomProfileDraft.Group(name: "First", type: "select", members: ["Second"],
                                             providers: [], testURL: "")
        let second = CustomProfileDraft.Group(name: "Second", type: "select", members: ["First", "Node"],
                                              providers: [], testURL: "")
        #expect(throws: (any Error).self) {
            try CustomProfileDraft.build(inventory: inventory, groups: [first, second], rules: [])
        }
        let valid = CustomProfileDraft.Group(name: "Proxy", type: "select", members: ["Node"],
                                             providers: [], testURL: "")
        #expect(throws: (any Error).self) {
            try CustomProfileDraft.build(inventory: inventory, groups: [valid],
                                         rules: ["MATCH,Proxy", "DOMAIN,example.com,DIRECT"])
        }
        #expect(throws: (any Error).self) {
            try CustomProfileDraft.build(inventory: inventory, groups: [valid],
                                         rules: ["MATCH,Proxy", "MATCH,DIRECT"])
        }
    }
}
