local controller = require("lib.controller")
local simulator = require("lib.simulator")

local function fixture(states, options)
  options = options or {}
  options.steps = options.steps or {1}
  local hardware = simulator.build(options)
  local config = {
    timing = {
      stagingTimeoutSeconds = 120,
      completionStableChecks = options.stableChecks,
    },
    cycle = {
      minParallel = 1,
      maxParallel = 1,
      speedDivisor = 1,
      naniteCount = 2048,
    },
  }
  local instance = controller.new(hardware, config, {
    journal = hardware.journal,
    log = function() end,
  })
  local result = {reads = 0, resumes = 0, cleanup = {}, loadedTiers = {}}
  local running = false
  local cleaning = false
  local getState = hardware.io.getState
  local resumePulse = hardware.pause.resumePulse
  local load = hardware.nanites.load
  local unload = hardware.nanites.unload
  local clear = hardware.gate.clear
  local release = hardware.lock.release
  local cleanup = instance.cleanup

  function result.assertPreserved()
    local snapshot = hardware.snapshot()
    assert(snapshot.lockCount == 1, "lock released before completion")
    assert(snapshot.naniteStack ~= nil, "nanites removed before completion")
    assert(snapshot.paused, "pause must remain armed")
    assert(not hardware.gate:isBlocked(), "gate cleared before completion")
    assert(hardware.journal.data ~= nil, "journal cleared before completion")
    assert(#result.cleanup == 0, "cleanup started before completion")
  end

  function hardware.io.getState()
    if not running then
      return getState()
    end
    result.assertPreserved()
    result.reads = result.reads + 1
    assert(states[result.reads], "completion read beyond scripted states")
    return states[result.reads]
  end
  function hardware.io.isWorkAllowed()
    return options.disableAtRead == nil or result.reads < options.disableAtRead
  end
  function hardware.pause:resumePulse()
    result.resumes = result.resumes + 1
    resumePulse(self)
    running = true
  end
  function hardware.nanites:load(tier, ...)
    result.loadedTiers[#result.loadedTiers + 1] = tier
    return load(self, tier, ...)
  end
  function instance:cleanup()
    assert(result.reads == #states, "cleanup before stable completion")
    cleaning = true
    return cleanup(self)
  end
  function hardware.nanites:unload(...)
    if cleaning then
      result.cleanup[#result.cleanup + 1] = "nanites"
    end
    return unload(self, ...)
  end
  function hardware.gate:clear()
    assert(cleaning, "gate cleared outside completion cleanup")
    result.cleanup[#result.cleanup + 1] = "gate"
    return clear(self)
  end
  function hardware.lock:release()
    assert(cleaning, "lock released outside completion cleanup")
    result.cleanup[#result.cleanup + 1] = "lock"
    return release(self)
  end

  result.instance = instance
  result.hardware = hardware
  return result
end

local passed = 0
local function completes(name, states, options)
  local result = fixture(states, options)
  result.instance:run()
  assert(result.reads == #states, "did not consume expected state sequence")
  assert(result.instance.state == "IDLE", "cycle did not finish")
  assert(table.concat(result.cleanup, ",") == "nanites,gate,lock",
    "cleanup order changed")
  local snapshot = result.hardware.snapshot()
  assert(snapshot.lockCount == 0 and snapshot.naniteStack == nil)
  assert(snapshot.paused and result.hardware.gate:isBlocked())
  assert(result.hardware.journal.data == nil)
  passed = passed + 1
  print("ok - " .. name)
  return result
end

local function faults(name, states, expected, options)
  local result = fixture(states, options)
  local ok, failure = pcall(function() result.instance:run() end)
  assert(not ok, "expected fail-closed error")
  assert(tostring(failure):find(expected, 1, true), tostring(failure))
  assert(result.instance.state == "FAULT")
  result.assertPreserved()
  assert(result.hardware.journal.data.state == "FAULT")
  passed = passed + 1
  print("ok - " .. name)
end

completes("stable idle uses default confirmation count", {"idle", "idle"})
completes("single-check configuration", {"idle"}, {stableChecks = 1})
completes("idle to crafting restarts confirmation",
  {"idle", "crafting", "idle", "idle"})
completes("repeated transients reset a longer confirmation",
  {"idle", "idle", "crafting", "idle", "crafting", "idle", "idle", "idle"},
  {stableChecks = 3})

for _, state in ipairs({"paused-step", "paused-immediate", "nanite-tier-too-low"}) do
  local result = completes("idle to " .. state .. " handles new tier and route",
    {"idle", state, "idle", "idle"}, {
      steps = {1, 2},
      requiredCondensateForStep = function(step)
        return step == 1 and {neutronium = 144} or {infinity = 144}
      end,
    })
  assert(result.resumes == 2, "paused boundary was not resumed")
  assert(table.concat(result.loadedTiers, ",") == "1,2", "tier was not swapped")
  assert(result.hardware.snapshot().routeChanges == 2, "route was not updated")
end

for _, state in ipairs({"unpowered", "assembler-offline", "internal-error"}) do
  faults("fatal " .. state .. " during confirmation",
    {"idle", state}, "IO Node entered fail-closed state: " .. state)
end
faults("unexpected state during confirmation",
  {"idle", "unknown"}, "Unexpected IO Node state while running: unknown")
faults("disabled on first idle", {"idle"},
  "IO Node disabled itself before successful recipe completion",
  {disableAtRead = 1})
faults("disabled on final confirmation", {"idle", "idle"},
  "IO Node disabled itself before successful recipe completion",
  {disableAtRead = 2})

print(tostring(passed) .. " completion checks passed")
