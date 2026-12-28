sm-plugin-ZR_PersonalSkins
> [!IMPORTANT]
> Upgrading to 3.x: You need to update your file structure in `addons/sourcemod/data/zr_personal_skins.txt`

> [!TIP]
> You can use multiples flags like "os" (Custom 1 && Custom 5)

Exemple to use in `addons/sourcemod/configs/zr/playerclasses.txt`
```
"personalskin_zombie"
{
    // General
    "enabled"               "yes"
    "team"                  "0"
    "team_default"          "no"
    "flags"                 "0"
    "group"                 ""
    "sm_flags"              ""
    "personal"              "yes"
    
    "name"                  "Personal Skin"
    "description"           "Your private skin"
    
    // Model
    "model_path"            "models/player/pil/classic.mdl"
    "alpha_initial"         "255"
    "alpha_damaged"         "255"
    "alpha_damage"          "20000"
    
    // Hud
    "overlay_path"          ""
    "nvgs"                  "no"
    "fov"                   "90"
    
    // Effects
    "has_napalm"            "no"
    "napalm_time"           "5.0"
    
    // Player behavior
    "immunity_mode"         "none"
    "immunity_amount"       "0"
    "immunity_cooldown"     "60"
    "no_fall_damage"        "yes"
    
    "health"                "8000"
    "health_regen_interval" "1"
    "health_regen_amount"   "100"
    "health_infect_gain"    "500"
    "kill_bonus"            "2"
    
    "speed"                 "370"
    "knockback"             "3.2"
    "jump_height"           "1.15"
    "jump_distance"         "1.05"
}
```

## Skins from a database

Besides the skinslist file, the plugin can read skins from a database, so that a website can deliver
them on its own. Set `zr_personalskins_database` in `cfg/zombiereloaded/zr_personal_skins.cfg` to a
section of `databases.cfg` (MySQL or SQLite). Empty (default) = off, only the file is used.

The plugin creates the table `zr_personal_skins` when it is missing:

| Column | Content |
| --- | --- |
| `id` | Unique id of the skin, chosen by the website |
| `account_id` | Steam account id of the player (`Z * 2 + Y` of `STEAM_X:Y:Z`), as a signed 32-bit integer |
| `team` | `2` = zombie, anything else = human |
| `name` | Name shown to the player |
| `model` | Model path, e.g. `models/nide/playermodels/human/x/x.mdl` |
| `files` | Every file the players download, one per line (`models/` and `materials/` only), the model included |
| `expires` | Unix timestamp, `0` = never |
| `delivered_at` | Written by the plugin the first time the player gets the skin, `0` before |

- The table is read on every map start, every `zr_personalskins_refresh_interval` seconds, and right away
  with `zr_pskins_refresh` (root, or RCON from the website).
- The files must be on the server and on its FastDL. The plugin adds them to the downloads itself, the
  downloads list file is not needed. A skin with a missing file is skipped and logged.
- The downloads table of the engine holds 8192 files, shared with every other plugin. The skins of the database
  add at most `zr_personalskins_max_downloads` (4096) files, oldest skin first: the others are skipped and logged.
- Players only download files when they join or when the map changes. A model that is new to the server is
  therefore active on the next map, and its owner is told so. A model already in the downloads of the
  current map is active right away.
- The player gets the classes of `zr_personal_classes` that match the skin's team, and the class is selected
  for them the first time (`zr_personalskins_autoselect`). After that their own choice is kept.
- A database skin replaces the skin of the file for the same player and team.
- The last list read is kept in `data/zr_personal_skins_db.cache`, used after a restart and while the
  database can't be reached.
