import Foundation

// Saved sessions only: no AppKit views or shells are created by this benchmark.
for spaceCount in [1, 100, 1_000] {
    let spaces = (0..<spaceCount).map { try! WorkspaceSpace(name: "Space \($0)") }
    let projects = (0..<10_000).map { number in
        let project = WorkspaceProject(path: "/tmp/project-\(number)", spaceID: spaces[number % spaces.count].id)
        project.sessions = [SessionRecord(title: "Terminal")]
        return project
    }
    let records = (0..<10_000).map { number in
        let record = SessionRecord(title: "Standalone")
        record.spaceID = spaces[number % spaces.count].id
        return record
    }
    var samples: [Double] = []
    var checksum = 0
    for _ in 0..<9 {
        let start = DispatchTime.now().uptimeNanoseconds
        let index = WorkspaceSessionIndex(projects: projects, sessions: records, spaces: spaces)
        samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        checksum = projects.reduce(0) { $0 + index[$1.sessions[0].id]!.order }
            + records.reduce(0) { $0 + index[$1.id]!.order }
    }
    let median = String(format: "%.2f", samples.sorted()[4])
    print("\(spaceCount) spaces / 20000 saved sessions: \(median) ms; checksum \(checksum)")
}
