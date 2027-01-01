import ClaudeBarWindows
import Diagnostics
import Foundation

// Run every hour by Task Scheduler while the person is signed in. Task
// Scheduler is the clock, so this uploads each time: the days from the last
// upload's day, that day included, to today, an earlier day that now reads
// larger than the server took, and the days the server refused. Today's
// totals grow through the day, and a day sent again replaces itself.
let code = await HourlyUpload(client: { Client(logs: DeviceTokenLogs(wsl: WslDays(fresh: true))) }).run()
// The log writes on a queue of its own, which `exit` would end with the
// outcome line still on it.
AppLog.flush()
exit(code)
