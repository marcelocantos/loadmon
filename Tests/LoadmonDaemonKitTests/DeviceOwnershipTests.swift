// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit
@testable import LoadmonDaemonKit
import Testing

private let thread = "7506a10e-3d28-4a8b-9d57-e6599b2561d7"
private let otherThread = "7b38366a-2202-4e96-acb7-59cce6dae6ad"
private let udid = "484e666e-2924-4546-816c-fccdda6b6fc5"
private let emulatorKey = "emu:spyder_fold"
private let simulatorKey = "sim:" + udid
private let soon = "2099-01-01T00:00:00Z"

// MARK: argv

private func argumentBlock(exec: String, arguments: [String], environment: [String] = []) -> Data {
    var block = Data()
    var argc = Int32(arguments.count)
    block.append(Data(bytes: &argc, count: 4))
    func add(_ text: String) { block.append(Data(text.utf8)); block.append(0) }
    add(exec)
    block.append(contentsOf: [0, 0, 0])
    arguments.forEach(add)
    environment.forEach(add)
    block.append(0)
    return block
}

private func avd(of block: Data, kname: String) -> String? {
    block.withUnsafeBytes { KernelProbe.parseArguments($0, kname: kname)?.avd }
}

@Test func anEmulatorsAvdNameComesFromItsQemuArguments() {
    let qemu = argumentBlock(
        exec: "/Users/x/Library/Android/sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless",
        arguments: ["qemu-system-aarch64-headless", "-avd", "spyder_fold", "-no-window", "-no-audio"],
        environment: ["SECRET_TOKEN=CANARY_VALUE_4c2e"])
    #expect(avd(of: qemu, kname: "qemu-system-aar") == "spyder_fold")
    let parsed = qemu.withUnsafeBytes { KernelProbe.parseArguments($0, kname: "qemu-system-aar") }
    #expect(!String(describing: parsed as Any).contains("CANARY"))
    // The program name is what makes it qemu, whatever the kernel name says.
    #expect(avd(of: qemu, kname: "other") == "spyder_fold")
}

@Test func theAvdFlagMeansNothingToAnyOtherProgramAndAMissingValueIsEmpty() {
    let other = argumentBlock(exec: "/usr/bin/tool", arguments: ["tool", "-avd", "spyder_fold"])
    #expect(avd(of: other, kname: "tool") == "")
    let dangling = argumentBlock(exec: "/x/qemu-system-aarch64", arguments: ["qemu-system-aarch64", "-no-window", "-avd"])
    #expect(avd(of: dangling, kname: "qemu-system-aar") == "")
    let none = argumentBlock(exec: "/x/qemu-system-aarch64", arguments: ["qemu-system-aarch64", "-no-window"])
    #expect(avd(of: none, kname: "qemu-system-aar") == "")
    // Cut anywhere, the parser neither crashes nor invents a name.
    let full = argumentBlock(exec: "/x/qemu-system-aarch64", arguments: ["qemu-system-aarch64", "-avd", "a"])
    for cut in 0...full.count {
        let found = full.prefix(cut).withUnsafeBytes { KernelProbe.parseArguments($0, kname: "qemu-system-aar")?.avd }
        #expect(found == nil || found == "" || found == "a")
    }
}

// MARK: Attribution

private let attributionConfig = AttributionConfig()

private func qemu(avd: String, parent: AttributionInput.Relative? = nil, stamps: [String: String] = [:]) -> AttributionInput {
    AttributionInput(pid: 37603, startUs: 5, names: ["qemu-system-aar", "qemu-system-aarch64-headless"],
                     displayName: "qemu-system-aarch64-headless", exe: "/sdk/emulator/qemu-system-aarch64-headless",
                     stamps: stamps, parent: parent, responsible: nil, avd: avd)
}

private func spyder() -> AttributionInput.Relative {
    AttributionInput.Relative(pid: 8201, names: ["spyder"], workload: WorkloadRef(key: "svc:spyder", kind: "svc", rule: 8))
}

@Test func anEmulatorIsItsOwnWorkloadNamedForItsAvd() {
    let result = Attributor.attribute(qemu(avd: "spyder_fold", parent: spyder()), config: attributionConfig)
    #expect(result.workload == WorkloadRef(key: emulatorKey, kind: "emulator", rule: 8))
    #expect(result.creates)
    #expect(result.title == "spyder_fold")
    #expect(Attributor.isValidKey(result.workload.key))
    // Not even a thread stamp inherited from the requester moves it.
    let stamped = Attributor.attribute(qemu(avd: "spyder_fold", parent: spyder(), stamps: ["T3CODE_THREAD_ID": thread]),
                                       config: attributionConfig)
    #expect(stamped.workload.key == emulatorKey)
}

@Test func anAvdNameThatIsNotKeySafeIsSanitisedAndTheTitleKeepsIt() {
    let result = Attributor.attribute(qemu(avd: "Pixel 8 API/34"), config: attributionConfig)
    #expect(result.workload.key == "emu:Pixel_8_API_34")
    #expect(Attributor.isValidKey(result.workload.key))
    #expect(result.title == "Pixel 8 API/34")
}

@Test func processesUnderAnEmulatorStayInItAndOtherQemuProcessesAreNotEmulators() {
    let emulator = Attributor.attribute(qemu(avd: "spyder_fold", parent: spyder()), config: attributionConfig)
    let parent = AttributionInput.Relative(pid: 37603, names: ["qemu"], workload: emulator.workload)
    let child = Attributor.attribute(
        AttributionInput(pid: 37700, startUs: 6, names: ["helper"], displayName: "helper", exe: "/x/helper",
                         stamps: [:], parent: parent, responsible: nil), config: attributionConfig)
    #expect(child.workload == emulator.workload)
    #expect(!child.creates)
    // A qemu without `-avd` (a plain VM) is whatever its parent makes it.
    let plain = Attributor.attribute(qemu(avd: "", parent: spyder()), config: attributionConfig)
    #expect(plain.workload.key == "svc:spyder")
    // The same AVD found again under itself is not a new anchor.
    let again = Attributor.attribute(qemu(avd: "spyder_fold", parent: parent), config: attributionConfig)
    #expect(again.workload == emulator.workload)
    #expect(!again.creates)
}

@Test func theLedgerPlacesAQemuProcessInItsEmulatorAndLeavesItsParentWhereItWas() throws {
    let harness = Harness()
    harness.spawn(8201, parent: 1, name: "spyder")
    harness.spawn(37603, parent: 8201, name: "qemu-system-aar")
    harness.kernel.facts[37603] = ProcFacts(
        exe: "/sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless",
        invoked: "qemu-system-aarch64-headless", avd: "spyder_fold")
    harness.tick()
    #expect(harness.ledger.workloadKey(pid: 37603) == emulatorKey)
    #expect(harness.ledger.workloadKey(pid: 8201) == "svc:spyder")
    #expect(harness.ledger.workloadView(emulatorKey)?.title == "spyder_fold")
    #expect(harness.ledger.workloadView(emulatorKey)?.ref.kind == "emulator")
}

// MARK: Lease parsing

private func leaseEnvelope(_ rows: [[String: Any]]) -> Data {
    let inner = try! JSONSerialization.data(withJSONObject: ["leases": rows])
    let outer: [String: Any] = ["content": [["type": "text", "text": String(decoding: inner, as: UTF8.self)]]]
    return try! JSONSerialization.data(withJSONObject: outer)
}

@Test func aLeaseWithoutTheNewFieldsParsesAsItAlwaysDid() throws {
    let leases = LocationMonitor.SimulatorLease.parse(leaseEnvelope([
        ["udid": udid.uppercased(), "owner": "me", "project": "racing", "expires_at": soon],
    ]))
    let lease = try #require(leases[simulatorKey])
    #expect(lease.owner == "me" && lease.project == "racing")
    #expect(lease.requester == nil && lease.pid == nil)
}

@Test func aLeaseNamesItsRequesterAndAnAndroidLeaseItsAvdOrPid() throws {
    let leases = LocationMonitor.SimulatorLease.parse(leaseEnvelope([
        ["udid": udid, "owner": "agent", "expires_at": soon,
         "requester": ["pid": 4242, "t3_thread_id": thread, "name": "claude"]],
        ["udid": "emulator-5554", "owner": "agent", "expires_at": soon, "avd": "spyder_fold", "pid": 37603,
         "requester": ["pid": 4243]],
        ["udid": "emulator-5556", "owner": "agent", "expires_at": soon, "pid": 37999, "requester": ["t3_thread_id": otherThread]],
    ]))
    let simulator = try #require(leases[simulatorKey])
    #expect(simulator.requester == LocationMonitor.LeaseRequester(pid: 4242, threadID: thread, name: "claude"))
    let android = try #require(leases[emulatorKey])
    #expect(android.pid == 37603)
    #expect(android.requester == LocationMonitor.LeaseRequester(pid: 4243, threadID: nil, name: nil))
    // No avd: kept by the emulator's pid, to be matched to a workload later.
    #expect(leases["pid:37999"]?.requester?.threadID == otherThread)
}

@Test func leaseFieldsOfTheWrongShapeAreIgnoredNotTrusted() throws {
    let leases = LocationMonitor.SimulatorLease.parse(leaseEnvelope([
        ["udid": udid, "owner": "me", "expires_at": soon, "requester": "claude", "pid": true],
        ["avd": "a", "owner": "me", "expires_at": soon, "pid": -4, "requester": ["pid": 0, "t3_thread_id": 7, "name": ""]],
        ["avd": "b", "owner": "", "expires_at": soon],
        ["avd": "c", "owner": "me", "expires_at": soon, "pending": true],
        ["owner": "me", "expires_at": soon],
    ]))
    #expect(Set(leases.keys) == [simulatorKey, "emu:a"])
    #expect(leases[simulatorKey]?.requester == nil && leases[simulatorKey]?.pid == nil)
    #expect(leases["emu:a"]?.requester == nil && leases["emu:a"]?.pid == nil)
}

@Test func aLeaseWithOnlyARequesterIsKeptWithAnEmptyOwner() throws {
    let leases = LocationMonitor.SimulatorLease.parse(leaseEnvelope([
        ["avd": "spyder_fold", "expires_at": soon, "requester": ["t3_thread_id": thread]],
    ]))
    let lease = try #require(leases[emulatorKey])
    #expect(lease.owner.isEmpty)
    #expect(lease.requester?.threadID == thread)
}

@Test func spydersEmulatorBootRecordNeverExpires() throws {
    // The row spyder's `emu_boot` writes (spyder 🎯T307): no TTL, zero expiry, empty udid.
    let leases = LocationMonitor.SimulatorLease.parse(leaseEnvelope([
        ["id": "e5614bf3b39e877c", "name": "spyder_fold", "avd": "spyder_fold", "pid": 600, "owner": "agent",
         "action": "booted", "descriptive": true, "requester": ["name": "claude", "pid": 4242, "t3_thread_id": thread],
         "acquired_at": "2027-01-15T19:00:00+11:00", "renewed_at": "2027-01-15T19:00:00+11:00",
         "expires_at": "0001-01-01T00:00:00Z", "ttl_s": 0, "udid": "", "device_type": "", "runtime": ""],
    ]))
    let lease = try #require(leases[emulatorKey])
    #expect(lease.expires == .infinity)
    #expect(lease.pid == 600 && lease.requester?.threadID == thread)
}

// MARK: Owner resolution

private func lease(requester: LocationMonitor.LeaseRequester?, pid: Int32? = nil) -> LocationMonitor.SimulatorLease {
    LocationMonitor.SimulatorLease(owner: "agent", project: nil, expires: .infinity, requester: requester, pid: pid)
}

@Test func aRequestersThreadOwnsTheDeviceAndBeatsItsPid() {
    let leases = [emulatorKey: lease(requester: .init(pid: 4242, threadID: thread.uppercased(), name: nil))]
    let owners = DeviceOwnership.owners(devices: [emulatorKey], leases: leases, resolve: { _ in "claude:other" })
    #expect(owners[emulatorKey] == DeviceOwner(workload: "t3:" + thread, source: .thread))
    #expect(owners[emulatorKey]?.source.rawValue == "lease_thread")
}

@Test func withoutAThreadALivePidIsPlacedByTheLedger() {
    var asked: [Int32] = []
    let leases = [simulatorKey: lease(requester: .init(pid: 4242, threadID: nil, name: nil))]
    let owners = DeviceOwnership.owners(devices: [simulatorKey], leases: leases, resolve: { pid in
        asked.append(pid)
        return pid == 4242 ? "claude:7aef60c7-4546-4fe1-af24-c6b5502c95b0" : nil
    })
    #expect(owners[simulatorKey] == DeviceOwner(workload: "claude:7aef60c7-4546-4fe1-af24-c6b5502c95b0", source: .pid))
    #expect(owners[simulatorKey]?.source.rawValue == "lease_pid")
    #expect(asked == [4242])
    // A thread id T3 would not recognise falls through to the pid.
    let junk = [simulatorKey: lease(requester: .init(pid: 4242, threadID: "not a thread!", name: nil))]
    #expect(DeviceOwnership.owners(devices: [simulatorKey], leases: junk, resolve: { _ in "owner:me" })[simulatorKey]?.source == .pid)
}

@Test func noLeaseNoRequesterOrAPidNobodyCanPlaceMeansNoOwner() {
    let resolve: (Int32) -> String? = { _ in nil }
    // An older spyder: leases without requester, or no leases at all.
    #expect(DeviceOwnership.owners(devices: [simulatorKey, emulatorKey],
                                   leases: [simulatorKey: lease(requester: nil)], resolve: resolve).isEmpty)
    #expect(DeviceOwnership.owners(devices: [emulatorKey], leases: [:], resolve: { _ in "owner:me" }).isEmpty)
    // A requester that names only a dead pid, or only a name.
    let dead = [emulatorKey: lease(requester: .init(pid: 99, threadID: nil, name: "claude"))]
    #expect(DeviceOwnership.owners(devices: [emulatorKey], leases: dead, resolve: resolve).isEmpty)
    let named = [emulatorKey: lease(requester: .init(pid: nil, threadID: nil, name: "claude"))]
    #expect(DeviceOwnership.owners(devices: [emulatorKey], leases: named, resolve: { _ in "owner:me" }).isEmpty)
}

@Test func aRequesterPlacedInADeviceOrInTheDeviceItselfIsNotAnOwner() {
    let leases = [emulatorKey: lease(requester: .init(pid: 1, threadID: nil, name: nil))]
    #expect(DeviceOwnership.owners(devices: [emulatorKey], leases: leases, resolve: { _ in emulatorKey }).isEmpty)
    #expect(DeviceOwnership.owners(devices: [emulatorKey], leases: leases, resolve: { _ in simulatorKey }).isEmpty)
    #expect(DeviceOwnership.owners(devices: [emulatorKey], leases: leases, resolve: { _ in "bad key" }).isEmpty)
}

@Test func aLeaseKnownOnlyByTheEmulatorsPidIsMatchedThroughTheLedger() {
    let leases = ["pid:37603": lease(requester: .init(pid: nil, threadID: thread, name: nil), pid: 37603)]
    let owners = DeviceOwnership.owners(devices: [emulatorKey, "emu:other"], leases: leases,
                                        resolve: { $0 == 37603 ? emulatorKey : nil })
    #expect(owners[emulatorKey]?.workload == "t3:" + thread)
    #expect(owners["emu:other"] == nil)
}

// MARK: Roll-up

private func load(_ key: String, cores: Double, mem: Double, title: String = "", written: Double = 0) -> WorkloadLoad {
    WorkloadLoad(key: key, kind: String(key.prefix { $0 != ":" }), title: title.isEmpty ? key : title,
                 cores: cores, memBytes: mem, writtenBytes: written, readBytes: written / 2)
}

@Test func anOwnedDevicesLoadMovesToItsOwnersRowAndItsOwnRowGoes() throws {
    let loads = [
        load("t3:" + thread, cores: 0.5, mem: 10, title: "thread"),
        load(emulatorKey, cores: 1.5, mem: 2000, title: "spyder_fold", written: 40),
        load("svc:spyder", cores: 0.1, mem: 5),
        load("sim:" + otherThread, cores: 0.2, mem: 300, title: "iPhone"),
    ]
    let split = DeviceOwnership.apply(loads, owners: [emulatorKey: DeviceOwner(workload: "t3:" + thread, source: .thread)])
    #expect(split.map(\.key).sorted() == ["sim:" + otherThread, "svc:spyder", "t3:" + thread])
    let owner = try #require(split.first { $0.key == "t3:" + thread })
    #expect(abs(owner.cores - 2.0) < 1e-9 && owner.memBytes == 2010)
    #expect(owner.writtenBytes == 40 && owner.readBytes == 20)
    #expect(owner.devices == [DeviceShare(key: emulatorKey, name: "spyder_fold", cores: 1.5, memBytes: 2000, source: "lease_thread")])
    // The service and the unowned device are untouched, and the total is conserved.
    #expect(split.first { $0.key == "svc:spyder" } == loads[2])
    #expect(split.first { $0.key == "sim:" + otherThread } == loads[3])
    #expect(abs(split.reduce(0) { $0 + $1.cores } - loads.reduce(0) { $0 + $1.cores }) < 1e-9)
    #expect(split.reduce(0) { $0 + $1.memBytes } == loads.reduce(0) { $0 + $1.memBytes })
}

@Test func anOwnerWithNoMeasuredProcessGetsARowNamedFromItsKey() throws {
    let loads = [load(simulatorKey, cores: 0.4, mem: 100, title: "iPad")]
    let split = DeviceOwnership.apply(loads, owners: [simulatorKey: DeviceOwner(workload: "t3:" + thread, source: .pid)])
    #expect(split.count == 1)
    let made = try #require(split.first)
    #expect(made.key == "t3:" + thread && made.kind == "t3" && made.title == thread)
    #expect(made.devices?.first?.source == "lease_pid" && made.devices?.first?.name == "iPad")
}

@Test func severalDevicesOfOneOwnerAddUpHeaviestFirstAndNothingMovesMoreThanTheDeviceHolds() throws {
    let owner = DeviceOwner(workload: "claude:7aef60c7-4546-4fe1-af24-c6b5502c95b0", source: .pid)
    let loads = [
        load(simulatorKey, cores: 0.25, mem: 100, title: "iPad"),
        load(emulatorKey, cores: 1.0, mem: 50, title: "spyder_fold"),
        load("emu:idle", cores: 0, mem: 0, title: "idle"),
    ]
    let split = DeviceOwnership.apply(loads, owners: [simulatorKey: owner, emulatorKey: owner, "emu:idle": owner,
                                                     "emu:absent": owner])
    let credited = try #require(split.first { $0.key == owner.workload })
    #expect(abs(credited.cores - 1.25) < 1e-9 && credited.memBytes == 150)
    #expect(credited.devices?.map(\.key) == [emulatorKey, simulatorKey])
    // A device that used nothing has nothing to move, so it stays a row; one not measured is not invented.
    #expect(split.map(\.key).sorted() == [owner.workload, "emu:idle"].sorted())
    #expect(split.first { $0.key == "emu:idle" } == loads[2])
}

@Test func withNoOwnersTheLoadsAreUnchangedAndAnOwnerIsNeverTheDeviceItself() {
    let loads = [load(emulatorKey, cores: 1, mem: 10)]
    #expect(DeviceOwnership.apply(loads, owners: [:]) == loads)
    #expect(DeviceOwnership.apply(loads, owners: [emulatorKey: DeviceOwner(workload: emulatorKey, source: .pid)]) == loads)
    #expect(DeviceOwnership.apply(loads, owners: [emulatorKey: DeviceOwner(workload: simulatorKey, source: .pid)]) == loads)
}

@Test func containersAndDevicesCanShareOneOwnersRow() throws {
    var holder = load("t3:" + thread, cores: 1, mem: 10)
    holder.containers = [ContainerShare(id: "c", name: "db", cores: 0.5, memBytes: 5, source: "label")]
    let split = DeviceOwnership.apply([holder, load(emulatorKey, cores: 2, mem: 20, title: "spyder_fold")],
                                      owners: [emulatorKey: DeviceOwner(workload: holder.key, source: .thread)])
    let row = try #require(split.first)
    #expect(split.count == 1 && row.cores == 3 && row.memBytes == 30)
    #expect(row.containers?.count == 1 && row.devices?.count == 1)
}

@Test func devicesSurviveTheReportsJSONRoundTrip() throws {
    var row = load("t3:" + thread, cores: 2, mem: 2000)
    row.devices = [DeviceShare(key: emulatorKey, name: "spyder_fold", cores: 1.5, memBytes: 2000, source: "lease_thread")]
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let text = String(decoding: try encoder.encode(row), as: UTF8.self)
    #expect(text.contains("\"devices\":[{") && text.contains("\"mem_bytes\":2000") && text.contains("\"source\":\"lease_thread\""))
    let plain = String(decoding: try encoder.encode(load("svc:x", cores: 1, mem: 1)), as: UTF8.self)
    #expect(!plain.contains("devices"))
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    #expect(try decoder.decode(WorkloadLoad.self, from: encoder.encode(row)) == row)
    #expect(row.kindLabel == "T3" && WorkloadLoad(key: emulatorKey, kind: "emulator", title: "x").kindLabel == "Emulator")
}

// MARK: /v1/culprits

private struct DeviceFixture {
    let fixture: SamplerFixture
    let qemu: Int32 = 50
    let requester: Int32 = 60

    init() throws {
        fixture = try SamplerFixture()
        fixture.kernel.spawn(qemu, parent: 1, name: "qemu-system-aar")
        fixture.kernel.facts[qemu] = ProcFacts(exe: "/sdk/qemu-system-aarch64-headless", invoked: "qemu-system-aarch64-headless",
                                               avd: "spyder_fold")
        fixture.kernel.procs[qemu]!.mem = 3 << 30
        fixture.kernel.spawn(requester, parent: 1, name: "claude")
        fixture.kernel.facts[requester] = ProcFacts(exe: "/bin/claude", stamps: ["T3CODE_THREAD_ID": thread])
        fixture.tick(0)
        fixture.kernel.burn(qemu, 30_000_000_000)
        fixture.tick(5)
        fixture.kernel.burn(qemu, 30_000_000_000)
        fixture.tick(60)
    }

    func report(leases: [String: LocationMonitor.SimulatorLease]) throws -> CulpritReport {
        let now = fixture.start + 60
        fixture.daemon.locations.storeSimulatorLeases(leases, at: now)
        let api = DaemonAPI(daemon: fixture.daemon, disk: { nil })
        let reply = api.reply(method: "GET", target: "/v1/culprits?window=60&limit=50", now: now)
        #expect(reply.status == 200)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(CulpritReport.self, from: reply.body)
    }
}

@Test func culpritsListsAnUnleasedEmulatorAsItsOwnRowAndKeepsTheLeasedToLabel() throws {
    let device = try DeviceFixture()
    defer { device.fixture.close() }
    let bare = try device.report(leases: [:])
    let row = try #require(bare.workloads.first { $0.load.key == emulatorKey })
    #expect(row.load.kind == "emulator" && row.load.kindLabel == "Emulator" && row.load.title == "spyder_fold")
    #expect(row.load.cores > 0.9 && row.load.memBytes >= Double(3 << 30))
    #expect(row.load.simulatorOwner == nil && row.load.devices == nil)
    #expect(bare.workloads.first { $0.load.key == "svc:spyder" } == nil)

    // A lease with an owner string and no requester is what an older spyder sends: nothing is guessed.
    let old = try device.report(leases: [emulatorKey: lease(requester: nil)])
    let still = try #require(old.workloads.first { $0.load.key == emulatorKey })
    #expect(still.load.simulatorOwner == "agent" && still.load.devices == nil)
    #expect(old.workloads.allSatisfy { $0.load.devices == nil })
}

@Test func culpritsFoldsALeasedEmulatorIntoTheThreadThatAskedForIt() throws {
    let device = try DeviceFixture()
    defer { device.fixture.close() }
    let bare = try device.report(leases: [:])
    let before = try #require(bare.workloads.first { $0.load.key == emulatorKey }).load
    let folded = try device.report(leases: [emulatorKey: lease(requester: .init(pid: nil, threadID: thread, name: nil))])
    #expect(folded.workloads.first { $0.load.key == emulatorKey } == nil)
    let owner = try #require(folded.workloads.first { $0.load.key == "t3:" + thread }).load
    let share = try #require(owner.devices?.first)
    #expect(share.key == emulatorKey && share.name == "spyder_fold" && share.source == "lease_thread")
    #expect(abs(share.cores - before.cores) < 1e-9 && share.memBytes == before.memBytes)
    #expect(owner.cores >= before.cores && owner.memBytes >= before.memBytes)
    // The machine's total is the same either way: nothing is counted twice or lost.
    #expect(abs(folded.workloads.reduce(0) { $0 + $1.load.cores } - bare.workloads.reduce(0) { $0 + $1.load.cores }) < 1e-9)
}

@Test func culpritsFindsTheRequesterByPidWhenTheLeaseNamesNoThread() throws {
    let device = try DeviceFixture()
    defer { device.fixture.close() }
    // The lease names the emulator by pid only; the requester is a live process the ledger has placed.
    let leases = ["pid:\(device.qemu)": lease(requester: .init(pid: device.requester, threadID: nil, name: "claude"), pid: device.qemu)]
    let folded = try device.report(leases: leases)
    #expect(folded.workloads.first { $0.load.key == emulatorKey } == nil)
    let owner = try #require(folded.workloads.first { $0.load.key == "t3:" + thread }).load
    #expect(owner.devices?.first?.source == "lease_pid")
}

@Test func aPastSampleIsNotFoldedByTodaysLeases() throws {
    let device = try DeviceFixture()
    defer { device.fixture.close() }
    let now = device.fixture.start + 60
    device.fixture.daemon.locations.storeSimulatorLeases(
        [emulatorKey: lease(requester: .init(pid: nil, threadID: thread, name: nil))], at: now)
    let api = DaemonAPI(daemon: device.fixture.daemon, disk: { nil })
    let reply = api.reply(method: "GET", target: "/v1/culprits?at=\(Int(device.fixture.start + 60))&limit=50", now: now)
    #expect(reply.status == 200)
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let report = try decoder.decode(CulpritReport.self, from: reply.body)
    #expect(report.workloads.first { $0.load.key == emulatorKey } != nil)
    #expect(report.workloads.allSatisfy { $0.load.devices == nil })
}
