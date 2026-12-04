local controller = require("lib.controller")
local simulator = require("lib.simulator")
local util = require("lib.util")

local config = {
  timing = {stagingTimeoutSeconds = 1, completionStableChecks = 2},
  cycle = {
    minParallel = 1,
    maxParallel = 1,
    speedDivisor = 1,
    naniteCount = 2048,
    journalPath = "unused-simulator-journal",
  },
}

local function fixture(options)
  options = options or {}
  local hardware = simulator.build({
    steps = {1},
    lockCount = options.lockCount,
    state = options.state,
  })
  local result = {hardware = hardware, releases = 0, waits = 0}
  local pendingReads = 0
  local count = hardware.lock.count
  local release = hardware.lock.release
  local getState = hardware.io.getState
  local resumePulse = hardware.pause.resumePulse
  local setExact = hardware.gate.setExact
  local save = hardware.journal.save

  function result.assertSafeAdmission()
    local snapshot = hardware.snapshot()
    assert(snapshot.paused, "pause released while waiting for lock")
    assert(snapshot.naniteStack == nil, "nanites loaded before lock acquisition")
    assert(hardware.gate:isBlocked(), "gate opened before lock acquisition")
  end
  function hardware.lock:count()
    if pendingReads > 0 then
      result.assertSafeAdmission()
      pendingReads = pendingReads - 1
      return 0
    end
    return count(self)
  end
  function hardware.lock:waitForAcquire(timeout)
    result.waits = result.waits + 1
    result.assertSafeAdmission()
    return util.waitUntil(hardware.environment, function()
      local available = self:count()
      return available >= 1, available
    end, timeout, "one or more lock items")
  end
  function hardware.lock:release()
    release(self)
    result.releases = result.releases + 1
    if result.releases < (options.batches or 1) then
      hardware.stageBatch()
      pendingReads = options.delayReads or 3
    end
  end
  function hardware.io.getState()
    if result.releases > 0 and options.nextState then
      return options.nextState
    end
    return getState()
  end
  function hardware.io.isWorkAllowed()
    return not (result.releases > 0 and options.disableNext)
  end
  function hardware.pause:resumePulse()
    assert(pendingReads == 0 and hardware.lock:count() >= 1,
      "machine resumed without the next lock")
    return resumePulse(self)
  end
  function hardware.gate:setExact(required)
    assert(pendingReads == 0 and hardware.lock:count() >= 1,
      "routing changed without the next lock")
    return setExact(self, required)
  end
  function hardware.journal:save(data)
    if data.state == "LOCKED" then
      assert(data.observedActive == false, "previous batch leaked into new journal")
    end
    return save(self, data)
  end
  result.instance = controller.new(hardware, config, {
    journal = hardware.journal,
    lockTimeoutSeconds = 0.1,
    log = function() end,
  })
  return result
end

local function assertFault(result, action, expected)
  local ok, failure = pcall(action)
  assert(not ok and tostring(failure):find(expected, 1, true), tostring(failure))
  assert(result.instance.state == "FAULT")
  result.assertSafeAdmission()
end

local function daemonHandoff(delayReads)
  local result = fixture({batches = 3, delayReads = delayReads})
  local hardware = result.hardware
  local saved = {}
  local mocks = {
    ["lib.hardware"] = {build = function() return hardware end},
    ["lib.journal"] = {new = function() return hardware.journal end},
    ["computer"] = {uptime = hardware.environment.now},
  }
  for name, mock in pairs(mocks) do
    saved[name] = package.loaded[name]
    package.loaded[name] = mock
  end
  local previousCli = package.loaded["lib.cli"]
  package.loaded["lib.cli"] = nil
  local originalPrint = print
  local stop = {}
  print = function(message)
    if message:find("[DAEMON] batch #3 complete; safe idle", 1, true) then
      error(stop)
    end
  end
  local ok, failure = pcall(function()
    require("lib.cli").run(config, {"cycle", "--daemon"})
  end)
  print = originalPrint
  package.loaded["lib.cli"] = previousCli
  for name in pairs(mocks) do
    package.loaded[name] = saved[name]
  end
  assert(not ok and failure == stop, tostring(failure))
  assert(result.releases == 3 and result.waits == 2)
  result.assertSafeAdmission()
  assert(hardware.lock:count() == 0 and hardware.journal.data == nil)
end

daemonHandoff(3)
print("ok - daemon waits safely for delayed locks after staged next recipes")
daemonHandoff(0)
print("ok - daemon accepts immediately available next-batch locks")

local orphan = fixture({lockCount = 0})
assertFault(orphan, function() orphan.instance:run() end,
  "Active recipe has no lock item")
assert(orphan.waits == 0, "startup recovery accepted an unowned active recipe")
print("ok - cold startup still faults on active recipe without a lock")

for _, fault in ipairs({"unpowered", "assembler-offline", "internal-error"}) do
  local result = fixture({batches = 2, nextState = fault})
  result.instance:run()
  assertFault(result, function() result.instance:run() end,
    "IO Node entered fail-closed state: " .. fault)
  assert(result.releases == 1)
end
print("ok - fatal machine states still fault at next-batch admission")

local disabled = fixture({batches = 2, disableNext = true})
disabled.instance:run()
assertFault(disabled, function() disabled.instance:run() end,
  "IO Node is disabled while a lock is present")
assert(disabled.releases == 1)
print("ok - disabled next batch never routes or resumes")

local missing = fixture({batches = 2, delayReads = math.huge})
missing.instance:run()
assertFault(missing, function() missing.instance:run() end,
  "Timed out waiting for one or more lock items")
assert(missing.releases == 1 and missing.waits == 1)
print("ok - missing lock never bypasses admission")

local recovered = fixture({state = "idle", batches = 2})
recovered.hardware.journal:save({observedActive = true, state = "CLEANING"})
recovered.instance:run()
assert(recovered.releases == 1 and recovered.instance.state == "IDLE")
recovered.instance:run()
assert(recovered.releases == 2 and recovered.waits == 1)
assert(recovered.instance.state == "IDLE")
print("ok - recovered cleanup transitions into a fresh daemon batch")
