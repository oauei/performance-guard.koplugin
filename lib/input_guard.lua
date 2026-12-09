-- lib/input_guard.lua
-- Anti-ANR Input Throttling and Stale Gesture Coalescing

local UIManager = require("ui/uimanager")
local logger = require("logger")
local time = require("ui/time")

local function to_seconds(fts)
    if fts == nil then return 0 end
    if time and time.to_s then
        local ok, s = pcall(time.to_s, fts)
        if ok and type(s) == "number" then return s end
    end
    local n = tonumber(fts)
    if not n then return 0 end
    if n > 100000 then return n / 1000000 end
    return n
end

local function to_fts(sec)
    local n = tonumber(sec)
    if not n then return 0 end
    if time and time.s then return time.s(n) end
    return n * 1000000
end

local InputGuard = {
    enabled = true,
    initialized = false,
    stall_threshold_s = 1.2,   -- 1.2s delay in event loop tick indicates a genuine UI stall
    catchup_window_s = 0.4,     -- 400ms window after stall to suppress queued input flurry
    post_focus_window_s = 0.5,  -- 500ms after focus regain to drop stale gestures (ANR loop breaker)
    flurry_interval_s = 0.15,   -- 150ms minimum interval between duplicate taps during stall recovery
    watchdog_interval_s = 0.25, -- 250ms event-loop watchdog heartbeat
    idle_timeout_s = 10,        -- Pause 4Hz watchdog after 10s without touch/gesture activity

    last_heartbeat = 0,
    last_activity_time = 0,
    stall_recovery_until = 0,
    ignore_gestures_until = 0,
    last_dispatched_tap_time = 0,
    watchdog_timer = nil,
    orig_sendEvent = nil,
}

local function isHighLevelGesture(event)
    if type(event) ~= "table" or not event.name then return false end
    local name = event.name
    return name == "Tap" or name == "Swipe" or name == "MultiSwipe"
end

function InputGuard.scheduleWatchdog()
    if not InputGuard.enabled then return end
    if InputGuard.watchdog_timer then
        UIManager:unschedule(InputGuard.watchdog_timer)
        InputGuard.watchdog_timer = nil
    end

    local start_now = time.now()
    InputGuard.last_heartbeat = start_now
    if InputGuard.last_activity_time == 0 then
        InputGuard.last_activity_time = start_now
    end

    local function heartbeatTick()
        InputGuard.watchdog_timer = nil
        if not InputGuard.enabled then return end

        local now = time.now()
        local elapsed = to_seconds(now - InputGuard.last_heartbeat)
        local idle_for = to_seconds(now - InputGuard.last_activity_time)

        -- Pause watchdog while user is idle reading (avoids 4Hz wakeups and Android timer-coalescing false stalls)
        if idle_for > InputGuard.idle_timeout_s then
            return
        end

        -- If elapsed time significantly exceeds the 250ms scheduled interval during active use,
        -- the main event loop was blocked by heavy processing / GC / I/O.
        if elapsed > InputGuard.stall_threshold_s then
            logger.warn(string.format("[PerformanceGuard] UI thread stall detected: %.2fs (threshold: %.2fs)",
                elapsed, InputGuard.stall_threshold_s))
            InputGuard.stall_recovery_until = now + to_fts(InputGuard.catchup_window_s)
        end

        InputGuard.last_heartbeat = now
        InputGuard.watchdog_timer = heartbeatTick
        UIManager:scheduleIn(InputGuard.watchdog_interval_s, heartbeatTick)
    end

    InputGuard.watchdog_timer = heartbeatTick
    UIManager:scheduleIn(InputGuard.watchdog_interval_s, heartbeatTick)
end

function InputGuard.init(plugin_instance)
    if InputGuard.initialized then return end

    InputGuard.plugin = plugin_instance
    InputGuard.last_heartbeat = time.now()

    if not UIManager._perf_guard_patched then
        UIManager._perf_guard_patched = true
        InputGuard.orig_sendEvent = UIManager.sendEvent

        UIManager.sendEvent = function(self_ui, event)
            if not InputGuard.enabled or type(event) ~= "table" then
                return InputGuard.orig_sendEvent(self_ui, event)
            end

            local is_high = isHighLevelGesture(event)
            local is_any = is_high or (event.name == "Touch")

            -- Fast-path non-gesture events when stall/focus recovery windows are inactive
            if not is_any and InputGuard.ignore_gestures_until == 0 and InputGuard.stall_recovery_until == 0 then
                return InputGuard.orig_sendEvent(self_ui, event)
            end

            local now = time.now()

            if is_any then
                InputGuard.last_activity_time = now
                if not InputGuard.watchdog_timer then
                    InputGuard.scheduleWatchdog()
                end
            end

            -- 1. Check post-focus window (e.g. after clicking 'Wait' on Android ANR dialog)
            if InputGuard.ignore_gestures_until ~= 0 then
                if now < InputGuard.ignore_gestures_until then
                    if is_any then
                        logger.info("[PerformanceGuard] Discarded stale gesture during post-focus ANR recovery window: " .. tostring(event.name))
                        return true -- Consumed
                    end
                else
                    InputGuard.ignore_gestures_until = 0
                end
            end

            -- 2. Check stall recovery window: suppress rapid duplicate flurry gestures
            if InputGuard.stall_recovery_until ~= 0 and now >= InputGuard.stall_recovery_until then
                InputGuard.stall_recovery_until = 0
            end
            if is_high then
                if InputGuard.stall_recovery_until ~= 0 and now < InputGuard.stall_recovery_until then
                    local time_since_last_tap = to_seconds(now - InputGuard.last_dispatched_tap_time)
                    if time_since_last_tap < InputGuard.flurry_interval_s then
                        logger.info(string.format("[PerformanceGuard] Suppressed rapid duplicate flurry '%s' (%.3fs since last tap) during stall recovery",
                            tostring(event.name), time_since_last_tap))
                        return true -- Suppress duplicate flurry gesture
                    end
                end
                InputGuard.last_dispatched_tap_time = now
            end

            -- Dispatch immediately with 0ms delay to preserve widget state and menu responsiveness
            return InputGuard.orig_sendEvent(self_ui, event)
        end
    end

    InputGuard.scheduleWatchdog()
    InputGuard.initialized = true
    logger.info("[PerformanceGuard] InputGuard initialized successfully with event-loop watchdog")
end

function InputGuard.onFocusChanged(has_focus)
    if not InputGuard.enabled then return end
    if has_focus then
        local now = time.now()
        InputGuard.ignore_gestures_until = now + to_fts(InputGuard.post_focus_window_s)
        InputGuard.last_heartbeat = now -- Reset heartbeat so window focus regain doesn't trigger false stall
        InputGuard.last_activity_time = now
        if not InputGuard.watchdog_timer then
            InputGuard.scheduleWatchdog()
        end
        logger.info("[PerformanceGuard] Window focus regained: ignoring stale buffered inputs for 500ms to break ANR loop")
    end
end

function InputGuard.onResume()
    if not InputGuard.enabled then return end
    local now = time.now()
    InputGuard.ignore_gestures_until = now + to_fts(InputGuard.post_focus_window_s)
    InputGuard.last_heartbeat = now -- Reset heartbeat so resume from standby doesn't trigger false stall
    InputGuard.last_activity_time = now
    InputGuard.scheduleWatchdog()
    logger.info("[PerformanceGuard] Application resumed: refreshed input guard watchdog")
end

function InputGuard.onSuspend()
    if InputGuard.watchdog_timer then
        UIManager:unschedule(InputGuard.watchdog_timer)
        InputGuard.watchdog_timer = nil
    end
    InputGuard.stall_recovery_until = 0
    InputGuard.ignore_gestures_until = 0
    logger.info("[PerformanceGuard] Suspended input guard watchdog for device standby")
end

function InputGuard.onPause()
    if InputGuard.watchdog_timer then
        UIManager:unschedule(InputGuard.watchdog_timer)
        InputGuard.watchdog_timer = nil
    end
    InputGuard.stall_recovery_until = 0
    InputGuard.ignore_gestures_until = 0
    logger.info("[PerformanceGuard] Paused input guard watchdog")
end

function InputGuard.enable()
    InputGuard.enabled = true
    InputGuard.last_heartbeat = time.now()
    InputGuard.scheduleWatchdog()
end

function InputGuard.disable()
    InputGuard.enabled = false
    InputGuard.stall_recovery_until = 0
    InputGuard.ignore_gestures_until = 0
    if InputGuard.watchdog_timer then
        UIManager:unschedule(InputGuard.watchdog_timer)
        InputGuard.watchdog_timer = nil
    end
end

function InputGuard.isEnabled()
    return InputGuard.enabled
end

return InputGuard
