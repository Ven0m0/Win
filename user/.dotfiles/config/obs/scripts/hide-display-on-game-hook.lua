-- Hides "Display Capture" in scene "Scene" while "Game Capture" has a game hooked.
-- shortcut: hook state is not queried on reload, so Display Capture stays visible until the next hook.
obs = obslua

local gc = nil -- held reference to the Game Capture source

local function set_display(visible)
  local scene_src = obs.obs_get_source_by_name("Scene")
  if scene_src == nil then return end
  local item = obs.obs_scene_find_source(obs.obs_scene_from_source(scene_src), "Display Capture")
  if item ~= nil then obs.obs_sceneitem_set_visible(item, visible) end
  obs.obs_source_release(scene_src)
end

local function on_hooked() set_display(false) end
local function on_unhooked() set_display(true) end

local function disconnect()
  if gc == nil then return end
  local sh = obs.obs_source_get_signal_handler(gc)
  obs.signal_handler_disconnect(sh, "hooked", on_hooked)
  obs.signal_handler_disconnect(sh, "unhooked", on_unhooked)
  obs.obs_source_release(gc)
  gc = nil
end

local function connect()
  if gc ~= nil then return end
  gc = obs.obs_get_source_by_name("Game Capture")
  if gc == nil then return end
  local sh = obs.obs_source_get_signal_handler(gc)
  obs.signal_handler_connect(sh, "hooked", on_hooked)
  obs.signal_handler_connect(sh, "unhooked", on_unhooked)
end

local function on_event(event)
  if event == obs.OBS_FRONTEND_EVENT_FINISHED_LOADING then connect() end
end

function script_description()
  return "Turns Display Capture off while Game Capture has a game hooked."
end

function script_load(settings)
  obs.obs_frontend_add_event_callback(on_event)
  connect()
end

function script_unload()
  obs.obs_frontend_remove_event_callback(on_event)
  disconnect()
end
