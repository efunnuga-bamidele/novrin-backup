import BackupCore
import Foundation

// For the tests: probe <parent or backup> <cache> <owner> <do> <kill at step, or 0> <folder>…
// Works on invented files only, and kills itself with SIGKILL before the given change at the target.
let a = CommandLine.arguments
guard a.count >= 7, let at = Int(a[5]) else { exit(64) }
Setup.prepare()
var step = 0
let place = try Place(a[1]), log = ProcessInfo.processInfo.environment["PROBE_LOG"] != nil
let r = try Repository.open(place, password: "a password for tests", cache: URL(fileURLWithPath: a[2]))
try r.refresh()
if let n = ProcessInfo.processInfo.environment["PROBE_PACK"].flatMap(Int64.init) { r.packSize = n }
place.before = { s in
    step += 1
    if log { print(s) }
    if step == at { kill(getpid(), SIGKILL) }
}
do {
    let lock = try Lock(place, owner: a[3])
    if a[4] == "thin" {
        let t = try Thinning.run(r, Rule(hours: 0, days: 0, weeks: 0, months: 0), lock: lock)
        print("thin \(t.states) \(t.freed) \(t.trouble ?? "")")
    } else {
        let b = try Backup.run(r, folders: Array(a[6...]), lock: lock)
        print("state \(b.state.files) \(b.state.bytes)")
    }
    lock.release()
    try r.saveCache()
    print("steps \(step)")
} catch { print("error \(error.localizedDescription)"); exit(3) }
