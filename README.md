# MPV-Debrid

MPV Lua script to stream from debrid services. Supports direct links, magnet links, and torrents (.torrent files or URLs). Torrent URLs are downloaded to `/tmp` before upload.

## Supported Services
- AllDebrid [(Docs)](https://docs.alldebrid.com/)
- Real-Debrid [(Docs)](https://api.real-debrid.com/)

## Install
1) Copy `mpv-debrid.lua` into your mpv scripts directory:
   - `~/.config/mpv/scripts/mpv-debrid.lua`
2) Create a config file at `~/.config/mpv/script-opts/mpv-debrid.conf`

## Configuration
Example `~/.config/mpv/script-opts/mpv-debrid.conf`:
```conf
debrid_provider=auto
debrid_provider_order=alldebrid,realdebrid
alldebrid_token=YOUR_ALLDEBRID_TOKEN
realdebrid_token=YOUR_REALDEBRID_TOKEN
prefer_streaming=yes
poll_interval=5
torrent_timeout=3600
media_extensions=mkv,mp4,avi,webm,mov,m4v,ts,m2ts,mpg,mpeg,wmv
```

### Options
- `debrid_provider`: `auto`, `alldebrid`, or `realdebrid`
- `debrid_provider_order`: comma-separated provider order for auto
- `alldebrid_token`: AllDebrid API key
- `realdebrid_token`: Real-Debrid API token
- `prefer_streaming`: prefer provider streaming links when available (`yes`/`no`)
- `poll_interval`: seconds between torrent status checks
- `torrent_timeout`: max seconds to wait for a torrent to finish
- `media_extensions`: comma-separated list of file extensions treated as media

## Auto Provider Behavior
When `debrid_provider=auto`, providers are tried in the order specified by `debrid_provider_order` for magnets, torrents, and direct links. If a provider fails to unlock or resolve, the next provider is tried. If all providers fail, the script shows an OSD error and does nothing.

## Notes
- The torrent hash check uses `sha1sum` (preferred) or `openssl sha1`. Ensure at least one is available in PATH.
- This script uses `curl` for HTTP requests. Ensure `curl` is available in your PATH.
