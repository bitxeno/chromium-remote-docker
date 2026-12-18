-- Minimal Hyprland configuration for chromium-remote-docker.
-- Values come from environment variables validated by entrypoint.sh.

local width   = math.floor(tonumber(os.getenv("TAILREMOTE_WIDTH")) or 1920)
local height  = math.floor(tonumber(os.getenv("TAILREMOTE_HEIGHT")) or 1080)
local refresh = math.floor(tonumber(os.getenv("TAILREMOTE_REFRESH")) or 60)
local scale   = tonumber(os.getenv("TAILREMOTE_SCALE")) or 1

-- Disable every output that is not explicitly configured (physical
-- connectors, Hyprland's FALLBACK output, unnamed headless outputs).
-- Monitor rules are matched in reverse order, so the TAILREMOTE rule below
-- wins for the output named TAILREMOTE.
hl.monitor({ output = "", disabled = true })

hl.monitor({
    output   = "TAILREMOTE",
    mode     = string.format("%dx%d@%d", width, height, refresh),
    position = "0x0",
    scale    = scale,
})

hl.config({
    general = {
        gaps_in     = 0,
        gaps_out    = 0,
        border_size = 0,
    },
    decoration = {
        rounding = 0,
        shadow   = { enabled = false },
        blur     = { enabled = false },
    },
    animations = {
        enabled = false,
    },
    misc = {
        disable_hyprland_logo     = true,
        force_default_wallpaper   = 0,
        disable_splash_rendering  = true,
    },
    cursor = {
        -- 1 = render cursors in software; required for a remote/headless stream.
        no_hardware_cursors = 1,
    },
})

hl.env("XCURSOR_THEME", "Adwaita")
hl.env("XCURSOR_SIZE", "24")
hl.env("HYPRCURSOR_SIZE", "24")
