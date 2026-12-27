-- Independent Hammerspoon keyboard-to-pointer module. No Keyline process,
-- marker, hardware, scheme, audio, IME or network dependencies.
local M = {}
local version = '1.1.2'
local base = debug.getinfo(1, 'S').source:sub(2):match('^(.*)/[^/]+$')
local E, T, P = hs.eventtap.event, hs.eventtap.event.types, hs.eventtap.event.properties
local function readJSON(name)
    local file = io.open(base .. '/' .. name, 'r')
    if not file then return nil end
    local text = file:read('*a'); file:close()
    local ok, value = pcall(hs.json.decode, text)
    return ok and value or nil
end
local groups = assert(readJSON('inputs.json'), 'Missing module input description')
local keys = {}
for _, group in ipairs(groups) do
    local codes = {}; for _, input in ipairs(group.inputs) do codes[input.action] = input.keyCode end
    keys[group.id] = codes
end
local config, held, mouse, clicks = nil, {}, {}, {}
local owner, stopped, lastState = nil, false, 0
local tap, tick, watch, sleepWatch, poll
local instance, blockedRevision = hs.host.uuid(), nil
local counters = {keys=0, repeats=0, resets=0}
local function count(values) local n=0; for _ in pairs(values) do n=n+1 end; return n end
local function writeJSON(name, value)
    local path = base .. '/' .. name
    local ok, text = pcall(hs.json.encode, value)
    if not ok then return false end
    local file = io.open(path .. '.tmp', 'w')
    if not file then return false end
    file:write(text); file:close()
    return os.rename(path .. '.tmp', path) ~= nil
end
local function readConfig()
    local file = io.open(base .. '/config.json', 'r')
    if not file then return nil end
    local text = file:read('*a'); file:close()
    local ok, value = pcall(hs.json.decode, text)
    if not ok or type(value) ~= 'table' or type(value.enabled) ~= 'boolean'
        or type(value.revision) ~= 'string' or not keys[value.signals] or type(value.excludedApplications) ~= 'table'
        or type(value.speed) ~= 'number' or value.speed ~= value.speed
        or value.speed < 100 or value.speed > 1500 then return nil end
    return value
end
local function currentPID()
    local app = hs.application.frontmostApplication()
    return app and app:pid() or nil
end
local function postMouse(button, down, dragged, clickCount)
    local kind = button == 'left'
        and (dragged and T.leftMouseDragged or (down and T.leftMouseDown or T.leftMouseUp))
        or (dragged and T.rightMouseDragged or (down and T.rightMouseDown or T.rightMouseUp))
    E.newMouseEvent(kind, hs.mouse.absolutePosition()):setProperty(P.mouseEventClickState, clickCount or 1):post()
end
local function reset()
    for button, value in pairs(mouse) do postMouse(button, false, false, value.count) end
    if next(held) or next(mouse) then counters.resets = counters.resets + 1 end
    held, mouse, owner, clicks = {}, {}, nil, {}
end
local function excluded()
    if not config or #config.excludedApplications == 0 then return false end
    local app = hs.application.frontmostApplication()
    local bundle = app and app:bundleID()
    for _, identifier in ipairs(config.excludedApplications) do if identifier == bundle then return true end end
    return false
end
local function permitted()
    return not stopped and config and config.enabled and (not config.hostInstance or config.hostInstance == instance)
        and blockedRevision ~= config.revision and hs.accessibilityState(false)
        and not hs.eventtap.isSecureInputEnabled() and not excluded()
end
local function writeState()
    if stopped then lastState = 0 end
    local state = {timestamp=hs.timer.secondsSinceEpoch(), pid=hs.processInfo.processID,
        revision=config and config.revision or '', version=version, instance=instance, controlProtocol=2, enabled=permitted() == true, stopped=stopped,
        tap=tap and tap:isEnabled() or false, held=count(held), mouse=count(mouse),
        revoked=config and blockedRevision == config.revision or false,
        accessibility=hs.accessibilityState(false), secureInput=hs.eventtap.isSecureInputEnabled(), excluded=excluded(),
        keys=counters.keys, repeats=counters.repeats, resets=counters.resets}
    writeJSON('state.json', state); lastState=state.timestamp
    return state
end
function M.status() return writeState() end
function M.release() reset(); writeState() end
local previousShutdown = hs.shutdownCallback
local shutdown
local function stopConversion()
    reset()
    for _, value in ipairs({tap, tick, watch, sleepWatch}) do if value then value:stop() end end
end
-- Stop only conversion. Keep the owned management poll able to receive a new request.
function M.stop()
    blockedRevision = config and config.revision
    stopConversion(); writeState()
end
function M.shutdown()
    if stopped then return end
    stopConversion(); stopped = true
    if poll then poll:stop() end
    if hs.shutdownCallback == shutdown then hs.shutdownCallback = previousShutdown end
    writeState()
end
shutdown = function() M.shutdown(); if previousShutdown then previousShutdown() end end
hs.shutdownCallback = shutdown
-- One target identity table per selected, explicit signal set. No hidden aliases.
local function actionFor(code)
    if not config then return nil end
    for action, key in pairs(keys[config.signals]) do if key == code then return action end end
    return nil
end
tap = hs.eventtap.new({T.keyDown, T.keyUp}, function(event)
    local action = actionFor(event:getKeyCode())
    if not action then return false end
    local down, flags = event:getType() == T.keyDown, event:getFlags()
    local owned = held[action] ~= nil or (action == 'primary' and mouse.left) or (action == 'secondary' and mouse.right)
    local matching = config.signals == 'hyper' and flags.ctrl and flags.alt and flags.cmd and not flags.shift and not flags.fn
        or config.signals == 'functionKeys' and not flags.ctrl and not flags.alt and not flags.cmd and not flags.shift
    -- Fn metadata is ignored only for the F13-F20 module input set; it does
    -- not change the keyboard identity saved/emitted by any sending application.
    -- A release belongs to us even if modifiers changed during the hold.
    if not matching and (down or not owned) then return false end
    if not permitted() then reset(); return false end
    local pid = currentPID()
    if not pid then reset(); return false end
    if owner and owner ~= pid then reset() end
    local repeated = event:getProperty(P.keyboardEventAutorepeat) == 1
    counters.keys = counters.keys + 1
    if repeated then counters.repeats = counters.repeats + 1 end
    if down then owner = pid end
    local now = hs.timer.secondsSinceEpoch()
    if action == 'primary' or action == 'secondary' then
        local button = action == 'primary' and 'left' or 'right'
        if down and mouse[button] then mouse[button].at = now
        elseif down and not repeated then
            local p, last = hs.mouse.absolutePosition(), clicks[button]
            local clickCount = last and now-last.at < hs.eventtap.doubleClickInterval()
                and math.abs(p.x-last.x) < 4 and math.abs(p.y-last.y) < 4 and last.count == 1 and 2 or 1
            clicks[button] = {at=now, x=p.x, y=p.y, count=clickCount}
            mouse[button] = {count=clickCount, at=now}; postMouse(button,true,false,clickCount)
        elseif not down and mouse[button] then
            postMouse(button,false,false,mouse[button].count); mouse[button]=nil
        end
    else held[action] = down and now or nil end
    return true
end)
local directions = {up={0,-1}, down={0,1}, left={-1,0}, right={1,0}}
local previous, scrollAt = hs.timer.secondsSinceEpoch(), 0
tick = hs.timer.new(1/60, function()
    local now = hs.timer.secondsSinceEpoch()
    local dt = math.min(0.04, math.max(0, now-previous)); previous=now
    if not permitted() or (owner and owner ~= currentPID()) then reset(); return end
    -- A lost KeyUp must not leave a pointer/button running indefinitely.
    -- Regular key-repeat renews the lease; this module never manufactures keyboard repeats.
    for _, at in pairs(held) do if now-at > 3 then reset(); return end end
    for _, value in pairs(mouse) do if now-value.at > 3 then reset(); return end end
    local dx, dy = 0, 0
    for action in pairs(held) do
        local direction = directions[action]
        if direction then dx=dx+direction[1]; dy=dy+direction[2] end
    end
    if dx ~= 0 or dy ~= 0 then
        local p, length = hs.mouse.absolutePosition(), math.sqrt(dx*dx+dy*dy)
        hs.mouse.absolutePosition({x=p.x+dx/length*config.speed*dt,y=p.y+dy/length*config.speed*dt})
        for button, value in pairs(mouse) do postMouse(button,true,true,value.count) end
    end
    local sy = (held.scrollUp and 1 or 0) - (held.scrollDown and 1 or 0)
    if sy ~= 0 and now-scrollAt >= 0.05 then
        E.newScrollEvent({0,sy*12},{},'pixel'):post(); scrollAt=now
    end
end)
watch = hs.application.watcher.new(function(_, event)
    if event == hs.application.watcher.activated or event == hs.application.watcher.terminated
        or event == hs.application.watcher.hidden then reset() end
end)
sleepWatch = hs.caffeinate.watcher.new(function(event)
    if event == hs.caffeinate.watcher.systemWillSleep or event == hs.caffeinate.watcher.screensDidLock then reset() end
end)
local active = false
local function reconcile()
    if stopped then return end
    local value = readConfig()
    if not value then config=nil; reset()
    elseif not config or value.revision ~= config.revision then reset(); config=value end
    if config and config.uninstall then M.shutdown(); return end
    if config and config.enabled and config.hostInstance == instance and type(config.hostBundlePath) == 'string'
        and blockedRevision ~= config.revision and hs.fs.attributes(config.hostBundlePath .. '/Contents/Info.plist', 'mode') ~= 'file' then
        blockedRevision = config.revision
    end
    local allowed = permitted() == true
    if allowed ~= active then
        reset(); active=allowed
        if active then previous=hs.timer.secondsSinceEpoch(); tick:start(); watch:start(); sleepWatch:start(); tap:start()
        else tap:stop(); tick:stop(); watch:stop(); sleepWatch:stop() end
    elseif allowed and not tap:isEnabled() then
        reset(); previous=hs.timer.secondsSinceEpoch(); tap:start(); tick:start(); watch:start(); sleepWatch:start()
    end
    writeState()
end
poll = hs.timer.doEvery(0.25, reconcile)
reconcile()
return M
