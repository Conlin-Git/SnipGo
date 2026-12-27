import Foundation
import XCTest
@testable import SnipGo

/// 用临时目录模拟安装。目录只含文本文件，open 被替换为空操作。
@MainActor
final class UpdateReviewTests: XCTestCase {
    func testReplacerLeavesOtherSiblingDirectoriesAlone() throws {
        let fm = FileManager.default
        let workspace = fm.temporaryDirectory.appending(path: "snipgo-update-review-" + UUID().uuidString)
        try fm.createDirectory(at: workspace, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: workspace) }
        let work = workspace.appending(path: "SnipGoUpdate-" + UUID().uuidString)
        let stage = work.appending(path: "SnipGo.app")
        let target = workspace.appending(path: "SnipGo.app")
        let unrelated = ["SnipGo.app.old", "SnipGo.app.updating"].map { workspace.appending(path: $0) }
        for folder in [stage, target] + unrelated {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("样本".utf8).write(to: folder.appending(path: "fixture.txt"))
        }
        let noop = workspace.appending(path: "open")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: noop)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: noop.path)
        let script = workspace.appending(path: "mock.sh")
        try Updater.replacer.write(to: script, atomically: true, encoding: .utf8)
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = [script.path, "999999", stage.path, target.path]
        task.environment = ["PATH": workspace.path + ":/usr/bin:/bin"]
        task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        XCTAssertEqual(task.terminationStatus, 0)
        XCTAssertTrue(fm.fileExists(atPath: target.appending(path: "fixture.txt").path))
        for folder in unrelated {
            XCTAssertTrue(fm.fileExists(atPath: folder.appending(path: "fixture.txt").path), "不能删除预先存在的 " + folder.lastPathComponent)
        }
    }
}
