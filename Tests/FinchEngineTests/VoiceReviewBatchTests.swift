import Foundation
import Testing
@testable import FinchEngine

struct VoiceReviewBatchTests {
    typealias Engine = SpeakerRecognition
    typealias Pair = MeetingVoiceIndex.Pair

    private func row(_ i: Int, _ angle: Double, quality: Int = 85, check: Double? = nil) -> Engine.Reading {
        func pair(_ radians: Double) -> Pair {
            let v = [Float(cos(radians)), Float(sin(radians))]
            return .init(first: v, second: v)
        }
        let start = Double(i * 6)
        let line = Utterance(speaker: "", start: start, end: start + 4, text: "", track: .system)
        return .init(clip: .init(line: line, range: start..<line.end), vector: pair(angle),
                     quality: quality, strong: false, verification: pair(check ?? angle), requiresVerification: true)
    }

    private func data(_ rows: [Engine.Reading], distinct: Bool = false) -> ([Engine.Prompt], [UUID: Engine.Bank.Ranking]) {
        var prompts: [Engine.Prompt] = []
        var ranks: [UUID: Engine.Bank.Ranking] = [:]
        for (i,r) in rows.enumerated() {
            let id = Engine.Identity(distinct ? String(i) : "A", contact: nil)
            let match = Engine.Candidate(person: id, primary: 0.60, verifier: 0.57)
            prompts.append(.init(clips: [r.clip], quality: r.quality, candidates: [match]))
            ranks[r.clip.id] = .init(winner: nil, scores: [match], verifiedScores: [match])
        }
        return (prompts,ranks)
    }

    @Test func sameShortlistStillRequiresDualAcousticAgreementWithoutBridges() throws {
        let rows = [row(0,0), row(1,1.02), row(2,2.04)]
        #expect(try Engine.groups(rows).count == 3)
        let (prompts,ranks) = data(rows)
        let out = try Engine.reviewBatches(prompts, readings: rows, rankings: ranks)
        #expect(out.map(\.count) == [2,1])
        #expect(out[0].componentCount == 2 && out[0].recommendsBatch)
        #expect(out[0].candidates.first?.evidenceCount == 2)
        #expect(Set(out.flatMap { $0.clips.map(\.id) }) == Set(rows.map { $0.clip.id }))
        let (different,other) = data(rows,distinct: true)
        #expect(try Engine.reviewBatches(different, readings: rows, rankings: other).count == 3)
        let divergent = [row(0,0),row(1,0.1,check:2)]
        let (items,scores) = data(divergent)
        #expect(try Engine.reviewBatches(items, readings: divergent, rankings: scores).count == 2)
    }

    @Test func splitAndLowQualityCannotTriggerDefaultOrBecomeAnchors() throws {
        let rows = [row(0,0),row(1,0.1,quality:10),row(2,0.2)]
        var (groups,ranks) = data(rows)
        ranks[rows[0].clip.id]?.splitLeaders = true
        let out = try Engine.reviewBatches(groups, readings: rows, rankings: ranks)
        #expect(out.count == 2 && out.allSatisfy { !$0.recommendsBatch })
        #expect(try Engine.anchors(groups, readings: rows, rankings: ranks, excluding: []).isEmpty)
        groups.removeFirst()
        #expect(try Engine.anchors(groups, readings: rows, rankings: ranks, excluding: []).isEmpty)
    }

    @Test func anchorsUseMarginalCoverageNotAQuota() throws {
        let rows = (0..<13).map { row($0, $0 < 6 ? 0 : ($0 < 11 ? 1.7 : 3.2)) }
        let (groups,ranks) = data(rows)
        let anchors = try Engine.anchors(groups, readings: rows, rankings: ranks, excluding: [rows[0].clip.id])
        #expect(anchors.map(\.id) == [rows[1].clip.id,rows[6].clip.id])
        #expect(anchors.allSatisfy { $0.count == 1 })
        #expect(try Engine.anchors(Array(groups.prefix(2)), readings: rows, rankings: ranks, excluding: []).isEmpty)
    }

    @Test func similarityAloneDoesNotJustifyAskingForALabel() throws {
        let rows = [row(0,0), row(1,0.9), row(2,-0.9)]
        let (groups, ranks) = data(rows)
        #expect(try Engine.anchors(groups, readings: rows, rankings: ranks, excluding: []).isEmpty)
        let close = [row(0,0),row(1,0.02),row(2,-0.02)]
        let (items, original) = data(close)
        var rivals = original
        for row in close {
            let alternative = Engine.Candidate(person: .init("B",contact:nil),primary:0.9,verifier:0.9)
            rivals[row.clip.id]?.verifiedScores.append(alternative)
        }
        #expect(try Engine.anchors(items, readings: close, rankings: rivals, excluding: []).isEmpty)
    }

    @Test func localSamplesNeverConfirmThemselvesOverlapsOrCompetingGuests() {
        let a = row(0,0), b = row(1,0.05), c = row(2,0.1)
        var bank = Engine.Bank(local: ["A":[(a.clip.id,a.vector)]], approvedHere:[a.clip.id])
        #expect(bank.rank(a).winner == nil)
        #expect(bank.rank(b).winner == "A")
        bank.overlaps[a.clip.id] = [b.clip.id]
        #expect(bank.rank(b).winner == nil)
        bank.overlaps = [:]
        bank.local["B"] = [(c.clip.id,c.vector)]
        bank.approvedHere.insert(c.clip.id)
        #expect(bank.rank(b).winner == nil)
        bank.local["B"] = nil
        #expect(bank.rank(row(3,0.01,quality:30)).winner == nil)
        #expect(bank.rank(row(4,0.01,check:2)).winner == nil)
        bank.directory["B"] = [c.vector]
        let contested = bank.rank(b)
        #expect(contested.winner == nil && contested.conflict)
        #expect(bank.roomWinner(b.vector,b.vector,here:["A":[a.vector]],all:bank.directory) == nil)
    }

    @Test func provisionalMatchesReturnWhenAnotherLabelCreatesCompetition() async throws {
        var note = Meeting(title: "Review", origin: .room)
        let rows = [row(0,0), row(1,0.04), row(2,0.08), row(3,2.6)]
        let (prompts,_) = data(rows)
        note.utterances = rows.map { r in
            Utterance(id: r.clip.id, speaker: "", start: r.clip.range.lowerBound,
                      end: r.clip.range.upperBound, text: "Sample", track: r.clip.track)
        }
        var report = Engine(people: [], prompts: prompts, checked: 4, assignedIDs: [], excluded: 0,
                            missingProfiles: 0, total: 4)
        report.live = .init(bank: .init(), rows: Dictionary(uniqueKeysWithValues: rows.map { ($0.clip.id, $0) }))
        var labels = [prompts[0].id: Engine.Identity("First", contact: nil)]
        let later = [prompts[1],prompts[3]]
        let first = try await report.refreshReview(in: note, samples: labels, answered: [], upcoming: later)
        #expect(first.remaining.map(\.id) == [prompts[3].id])
        #expect(first.matched == 2)
        let focused = try await report.refreshReview(in: note, samples: labels, answered: [], upcoming: later,
                                                     active: later[0].id, focusOnly: true)
        #expect(focused.matched == 1 && focused.remaining.first?.provisionalName == "First")
        let mixed = Engine.Prompt(clips: later.map(\.clip), quality: 85, candidates: [])
        let active = try await report.refreshReview(in: note, samples: labels, answered: [],
                                                    upcoming: [mixed], active: mixed.id)
        #expect(active.remaining.first?.provisionalName == "First")
        #expect(active.remaining.map(\.id) == later.map(\.id))
        let partial = try await report.refreshReview(in: note, samples: labels, answered: [], upcoming: [mixed])
        #expect(partial.remaining.first?.id == prompts[3].id && partial.remaining.first?.count == 1)
        labels[prompts[2].id] = .init("Second", contact: nil)
        let revised = try await report.refreshReview(in: note, samples: labels, answered: [], upcoming: later)
        #expect(revised.remaining.map(\.id) == later.map(\.id))
        #expect(revised.matched == 0)
        #expect(report.assigned == 0 && report.decisions.isEmpty && report.prompts.count == 4)
        let old = Engine.Identity("Old", contact: nil)
        let existing = Engine.Bank(local: [old.id: [(rows[0].clip.id, rows[0].vector)]],
                                   identities: [old.id: old], approvedHere: [rows[0].clip.id])
        report.live = .init(bank: existing, rows: Dictionary(uniqueKeysWithValues: rows.map { ($0.clip.id, $0) }))
        let corrected = try await report.refreshReview(in: note, samples: [rows[0].clip.id: .init("New",contact:nil)],
                                                      answered: [], upcoming: later, active: later[0].id)
        #expect(corrected.remaining.first?.provisionalName == "New")
        let muted = try await report.refreshReview(in: note, samples: [:], answered: [rows[0].clip.id],
                                                  upcoming: later, noise: [rows[0].clip.id])
        #expect(muted.matched == 0 && muted.remaining.count == 2)
        let rival = Engine.Bank(directory: [old.id: [rows[2].vector]], identities: [old.id:old])
        report.live = .init(bank: rival, rows: Dictionary(uniqueKeysWithValues: rows.map { ($0.clip.id, $0) }))
        let reverse = Engine.Prompt(clips: later.reversed().map(\.clip), quality: 85, candidates: [])
        let split = try await report.refreshReview(in: note, samples: [rows[0].clip.id: .init("New",contact:nil)],
                                                   answered: [], upcoming: [reverse])
        #expect(split.remaining.map(\.conflictingAudio) == [false,true])
        #expect(reverse.excluding(prompts[3])?.id == prompts[1].id)
    }
}
