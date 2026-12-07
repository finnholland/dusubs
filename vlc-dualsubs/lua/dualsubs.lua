--[[
Dual subtitles: a VLC extension that shows two subtitle tracks stacked in one.

It merges two tracks (external .srt/.ass files beside the video, or embedded
text tracks extracted with ffmpeg) into one generated ASS file and loads it
with vlc.input.add_subtitle. The merge logic is a port of merge.go.

Install: copy this file to %APPDATA%\vlc\lua\extensions\ and restart VLC, then
use View > Dual subtitles. The extension stays active when the window is closed
(View > Dual subtitles > Deactivate turns it off) and, with Auto-apply ticked,
applies the remembered pair to every video. On a VLC build with vlc.autostart the
settings window also has an "Enabled on start" checkbox; on other builds open
the extension once per VLC launch.
]]

local core = {} -- pure functions, no VLC calls (tested by test_dualsubs.lua)

----------------------------------------------------------------------------
-- Settings
----------------------------------------------------------------------------

core.palette = {
  { "White",  "&H00FFFFFF" },
  { "Yellow", "&H007AE9FF" },
  { "Pink",   "&H00FFB8F6" },
  { "Blue",   "&H00FFD8A8" },
  { "Green",  "&H00B8FFB8" },
}

function core.defaults()
  return {
    top_prefs = { "zh", "ja", "es" },
    bottom_prefs = { "en" },
    top_off = false, -- line switched off: only the other track is shown
    bottom_off = false,
    top_title = "", -- title of the last picked track, tells apart tracks of one language
    bottom_title = "",
    top_nth = 0, -- position among the tracks of the same language, for tracks without a title
    bottom_nth = 0,
    top_colour = "&H00FFFFFF",
    bottom_colour = "&H007AE9FF",
    font = "Arial",
    font_size = 48,
    fonts = { zh = "Microsoft YaHei", ja = "Yu Gothic", es = "Arial", en = "Arial" },
    bold_langs = { zh = true, ja = true },
    font_scale = 100, -- percent
    top_scale = 100, -- percent of the size above, per line
    bottom_scale = 100,
    ffmpeg_dir = "",
    sub_position = 8, -- percent of the video height above the bottom edge
    stroke = true,
    window = false,
    shadow = false,
    auto = false, -- apply the remembered pair to every video that starts
  }
end

local lang_alias = {
  zho = "zh", chi = "zh", cmn = "zh", yue = "zh",
  jpn = "ja", eng = "en", spa = "es", fra = "fr", fre = "fr",
  deu = "de", ger = "de", kor = "ko", rus = "ru", por = "pt",
  ita = "it", ara = "ar", hin = "hi", vie = "vi", tha = "th",
}

-- Language names that show up in sidecar file names (Movie.English.srt).
local lang_names = {
  chinese = "zh", japanese = "ja", english = "en", spanish = "es", french = "fr",
  german = "de", korean = "ko", russian = "ru", portuguese = "pt", italian = "it",
}

function core.norm_lang(s)
  s = (s or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
  local i = s:find("[-_]")
  if i and i > 1 then s = s:sub(1, i - 1) end
  return lang_alias[s] or lang_names[s] or s
end

function core.font_for(cfg, lang)
  local f = cfg.fonts[lang]
  if f and f ~= "" then return f end
  return cfg.font
end

----------------------------------------------------------------------------
-- Time and parsing
----------------------------------------------------------------------------

local function split_n(s, sep, n)
  local out, pos = {}, 1
  while #out < n - 1 do
    local i = s:find(sep, pos, true)
    if not i then break end
    out[#out + 1] = s:sub(pos, i - 1)
    pos = i + #sep
  end
  out[#out + 1] = s:sub(pos)
  return out
end

local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end

-- h:mm:ss.cc to centiseconds
function core.parse_time_cs(s)
  local h, m, sec, frac = s:match("^(%d+):(%d+):(%d+)%.?(%d*)$")
  if not h then return 0 end
  frac = (frac .. "00"):sub(1, 2)
  return ((tonumber(h) * 60 + tonumber(m)) * 60 + tonumber(sec)) * 100 + tonumber(frac)
end

function core.format_time_cs(cs)
  return string.format("%d:%02d:%02d.%02d",
    math.floor(cs / 360000), math.floor(cs / 6000) % 60, math.floor(cs / 100) % 60, cs % 100)
end

-- Tags that fight the single bottom-centre block we draw.
local function strip_position_tags(text)
  text = text:gsub("\\an%d", ""):gsub("\\pos%b()", ""):gsub("\\move%b()", ""):gsub("\\org%b()", "")
  return (text:gsub("{}", ""))
end

-- Dialogue lines of an ASS document.
function core.parse_ass(ass)
  local events = {}
  local in_events = false
  local i_start, i_end, i_text, n_fields = 2, 3, 10, 10
  for line in (ass:gsub("\r", "") .. "\n"):gmatch("(.-)\n") do
    local t = trim(line)
    if t:sub(1, 1) == "[" then
      in_events = t:lower() == "[events]"
    elseif in_events then
      if t:sub(1, 7) == "Format:" then
        local cols = split_n(trim(t:sub(8)), ",", 1000)
        n_fields = #cols
        for i, c in ipairs(cols) do
          c = trim(c):lower()
          if c == "start" then i_start = i elseif c == "end" then i_end = i elseif c == "text" then i_text = i end
        end
      elseif t:sub(1, 9) == "Dialogue:" then
        local f = split_n(trim(t:sub(10)), ",", n_fields)
        if #f >= n_fields then
          events[#events + 1] = {
            start = core.parse_time_cs(trim(f[i_start])),
            stop = core.parse_time_cs(trim(f[i_end])),
            text = strip_position_tags(f[i_text]),
          }
        end
      end
    end
  end
  return events
end

-- SRT cues, with the common HTML-ish tags turned into ASS overrides.
function core.parse_srt(srt)
  local events = {}
  srt = srt:gsub("^\239\187\191", ""):gsub("\r", "")
  for block in (srt .. "\n\n"):gmatch("(.-)\n\n+") do
    local lines = {}
    for l in (block .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = l end
    local ti
    for i = 1, math.min(#lines, 2) do
      if lines[i]:find("-->", 1, true) then ti = i break end
    end
    if ti then
      local h1, m1, s1, f1, h2, m2, s2, f2 =
        lines[ti]:match("(%d+):(%d+):(%d+)[,.](%d+)%s*%-%->%s*(%d+):(%d+):(%d+)[,.](%d+)")
      if h1 then
        local function cs(h, m, s, f)
          return ((tonumber(h) * 60 + tonumber(m)) * 60 + tonumber(s)) * 100 + tonumber((f .. "00"):sub(1, 2))
        end
        local text = table.concat(lines, "\\N", ti + 1)
        text = text:gsub("<([/]?)([ibu])>", function(close, tag)
          return "{\\" .. tag .. (close == "/" and "0" or "1") .. "}"
        end):gsub("<[^>]*>", "")
        text = strip_position_tags(text)
        if trim(text) ~= "" then
          events[#events + 1] = { start = cs(h1, m1, s1, f1), stop = cs(h2, m2, s2, f2), text = text }
        end
      end
    end
  end
  return events
end

----------------------------------------------------------------------------
-- Merge (port of merge.go)
----------------------------------------------------------------------------

-- &HAABBGGRR style colour to an inline override tag.
local function colour_tag(c)
  c = c:upper():gsub("^&H", ""):gsub("&$", "")
  if #c > 6 then c = c:sub(-6) end
  return "{\\c&H" .. c .. "&}"
end

local function style_tag(colour, lang, cfg, line_scale)
  local tag = colour_tag(colour):sub(1, -2) .. "\\fn" .. core.font_for(cfg, lang)
  if line_scale and line_scale ~= 100 then
    local base = math.floor(cfg.font_size * cfg.font_scale / 100)
    tag = tag .. "\\fs" .. math.floor(base * line_scale / 100)
  end
  tag = tag .. (cfg.bold_langs[lang] and "\\b1" or "\\b0")
  return tag .. "}"
end

local PLAY_RES_Y = 1080

function core.style_line(cfg)
  local size = math.floor(cfg.font_size * cfg.font_scale / 100)
  local margin_v = math.floor(PLAY_RES_Y * cfg.sub_position / 100)
  local border_style, outline, outline_colour, shadow = 1, 0, "&H00000000", 0
  if cfg.stroke then outline = 2 end
  if cfg.window then
    -- BorderStyle 3 draws a box in the outline colour behind the text.
    border_style, outline, outline_colour = 3, 6, "&H99000000"
  end
  if cfg.shadow then shadow = 1 end
  return string.format("Style: Default,%s,%d,&H00FFFFFF,&H000000FF,%s,&H80000000,0,0,0,0,100,100,0,0,%d,%d,%d,2,40,40,%d,1",
    cfg.font, size, outline_colour, border_style, outline, shadow, margin_v)
end

local function sorted_by_start(events)
  local out = {}
  for i, e in ipairs(events) do out[i] = { e = e, i = i } end
  table.sort(out, function(a, b)
    if a.e.start ~= b.e.start then return a.e.start < b.e.start end
    return a.i < b.i -- table.sort is not stable
  end)
  for i, x in ipairs(out) do out[i] = x.e end
  return out
end

-- Returns a function giving the text on screen at time t, in start order.
-- Must be called with non-decreasing t: it sweeps once over the sorted events
-- and keeps only the cues still showing, instead of rescanning from the start.
local function active_sweep(events)
  local nxt, live = 1, {}
  return function(t)
    while events[nxt] and events[nxt].start <= t do
      live[#live + 1] = events[nxt]
      nxt = nxt + 1
    end
    local kept, texts = {}, {}
    for _, e in ipairs(live) do
      if t < e.stop then
        kept[#kept + 1] = e
        texts[#texts + 1] = e.text
      end
    end
    live = kept
    return table.concat(texts, "\\N")
  end
end

-- Cue times of the two tracks that differ by a few centiseconds would show one
-- line alone for that gap. Times within SNAP_CS of each other count as one.
core.SNAP_CS = 20

-- Copy of `events` with each start/stop moved to the earliest time within
-- SNAP_CS of it among the times of both tracks. A cue that would shrink to
-- nothing keeps its own times.
local function snap_events(events, other)
  local times, seen = {}, {}
  for _, list in ipairs({ events, other }) do
    for _, e in ipairs(list) do
      for _, p in ipairs({ e.start, e.stop }) do
        if not seen[p] then seen[p] = true times[#times + 1] = p end
      end
    end
  end
  table.sort(times)
  local snap, base = {}, nil
  for _, p in ipairs(times) do
    if not base or p - base > core.SNAP_CS then base = p end
    snap[p] = base
  end
  local out = {}
  for i, e in ipairs(events) do
    local s, t = snap[e.start], snap[e.stop]
    if t <= s then s, t = e.start, e.stop end
    out[i] = { start = s, stop = t, text = e.text }
  end
  return out
end

-- Translations are cut differently, so the same line can start and end at
-- noticeably different times in each track. A cue that overlaps exactly one
-- cue of the other track, which overlaps only it back, is the same line. Both
-- then show from the earlier start to the later stop. The shorter cue must be
-- at least 80% covered by the longer one, and neither time may move more than
-- PAIR_MAX_CS, so a stray cue is not stretched over an unrelated one.
core.PAIR_MAX_CS = 200

-- For each cue of `a`, the indices of the cues of `b` that overlap it enough.
local function overlaps(a, b)
  local out, lo = {}, 1
  for i, e in ipairs(a) do
    out[i] = {}
    while b[lo] and b[lo].stop <= e.start do lo = lo + 1 end
    for j = lo, #b do
      local o = b[j]
      if o.start >= e.stop then break end
      local shared = math.min(e.stop, o.stop) - math.max(e.start, o.start)
      local shorter = math.min(e.stop - e.start, o.stop - o.start)
      if shared > 0 and shared * 5 >= shorter * 4 then out[i][#out[i] + 1] = j end
    end
  end
  return out
end

-- Both lists must be sorted by start. Returns adjusted copies.
local function pair_cues(top, bottom)
  local tb, bt = overlaps(top, bottom), overlaps(bottom, top)
  local ot, ob = {}, {}
  for i, e in ipairs(top) do ot[i] = { start = e.start, stop = e.stop, text = e.text } end
  for j, e in ipairs(bottom) do ob[j] = { start = e.start, stop = e.stop, text = e.text } end
  for i, js in ipairs(tb) do
    local j = js[1]
    if #js == 1 and #bt[j] == 1 and bt[j][1] == i then
      local a, b = top[i], bottom[j]
      local s, t = math.min(a.start, b.start), math.max(a.stop, b.stop)
      if math.max(a.start - s, b.start - s, t - a.stop, t - b.stop) <= core.PAIR_MAX_CS then
        ot[i].start, ot[i].stop, ob[j].start, ob[j].stop = s, t, s, t
      end
    end
  end
  return ot, ob
end

-- One ASS file with both tracks in a single bottom-centre block: the top
-- track's line sits above the bottom track's, and the block changes whenever
-- either track changes. Takes parsed events.
function core.merge(top, bottom, top_lang, bottom_lang, cfg)
  top, bottom = sorted_by_start(top), sorted_by_start(bottom)
  top, bottom = snap_events(top, bottom), snap_events(bottom, top)
  top, bottom = sorted_by_start(top), sorted_by_start(bottom)
  top, bottom = pair_cues(top, bottom)
  top, bottom = sorted_by_start(top), sorted_by_start(bottom)
  local set, points = {}, {}
  for _, list in ipairs({ top, bottom }) do
    for _, e in ipairs(list) do
      for _, p in ipairs({ e.start, e.stop }) do
        if not set[p] then set[p] = true points[#points + 1] = p end
      end
    end
  end
  table.sort(points)

  local out = {
    "[Script Info]\nScriptType: v4.00+\nPlayResX: 1920\nPlayResY: 1080\nWrapStyle: 0\nScaledBorderAndShadow: yes\n\n",
    "[V4+ Styles]\n",
    "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\n",
    core.style_line(cfg) .. "\n\n",
    "[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n",
  }
  local top_tag = style_tag(cfg.top_colour, top_lang, cfg, cfg.top_scale)
  local bot_tag = style_tag(cfg.bottom_colour, bottom_lang, cfg, cfg.bottom_scale)
  local top_at, bottom_at = active_sweep(top), active_sweep(bottom)
  for i = 1, #points - 1 do
    local from, to = points[i], points[i + 1]
    local t, b = top_at(from), bottom_at(from)
    if t ~= "" or b ~= "" then
      local text
      if t ~= "" and b ~= "" then
        text = top_tag .. t .. "\\N" .. bot_tag .. b
      elseif t ~= "" then
        text = top_tag .. t
      else
        text = bot_tag .. b
      end
      out[#out + 1] = string.format("Dialogue: 0,%s,%s,Default,,0,0,0,,%s\n",
        core.format_time_cs(from), core.format_time_cs(to), text)
    end
  end
  return table.concat(out)
end

----------------------------------------------------------------------------
-- Tracks
----------------------------------------------------------------------------

local bitmap_codecs = {
  hdmv_pgs_subtitle = true, dvd_subtitle = true, dvb_subtitle = true, xsub = true, dvb_teletext = true,
}
local text_exts = { srt = true, ass = true, ssa = true }

-- Language from a sidecar file name: Movie.es.srt, Movie.spa.forced.ass, Movie.English.srt.
function core.sidecar_lang(video_base, file)
  local name = file:gsub("%.[^.]+$", "")
  local rest = name:sub(1, #video_base):lower() == video_base:lower() and name:sub(#video_base + 1) or name
  for tok in rest:gmatch("[^.%s_-]+") do
    local l = core.norm_lang(tok)
    if lang_alias[tok:lower()] or lang_names[tok:lower()] or #tok == 2 then return l end
  end
  return ""
end

-- ffprobe "compact" lines: index=2|codec_name=subrip|tag:language=eng|tag:title=Full
-- Also returns how many tracks were skipped for being images, not text.
function core.parse_probe(output)
  local tracks, n, images = {}, 0, 0
  for line in (output:gsub("\r", "") .. "\n"):gmatch("(.-)\n") do
    if line:find("codec_name=", 1, true) then
      local t = { order = n, lang = "", title = "" }
      for k, v in line:gmatch("([%w:_]+)=([^|]*)") do
        if k == "codec_name" then t.codec = v
        elseif k == "tag:language" then t.lang = v
        elseif k == "tag:title" then t.title = v end
      end
      n = n + 1
      if bitmap_codecs[t.codec or ""] then
        images = images + 1
      else
        t.kind = "embedded"
        tracks[#tracks + 1] = t
      end
    end
  end
  return tracks, images
end

-- Labels: language code, with the stream number added when a language repeats.
function core.labels(tracks)
  local count = {}
  for _, t in ipairs(tracks) do
    local c = core.norm_lang(t.lang):upper()
    count[c] = (count[c] or 0) + 1
  end
  local out = {}
  for i, t in ipairs(tracks) do
    local c = core.norm_lang(t.lang):upper()
    local num = (t.order or 0) + 1
    local label
    if (c == "" or c == "UND") and t.kind == "file" then
      label = (t.codec or "file"):upper()
    elseif c == "" or c == "UND" then
      label = "#" .. num
    elseif count[c] > 1 then
      label = c .. " " .. num
    else
      label = c
    end
    if t.title and t.title ~= "" then label = label .. " - " .. t.title end
    if t.kind == "file" then label = label .. " (file)" end
    out[i] = label
  end
  return out
end

-- Position of track `t` among the tracks of its language (1-based).
function core.lang_ordinal(tracks, t)
  local want, n = core.norm_lang(t.lang), 0
  for _, x in ipairs(tracks) do
    if core.norm_lang(x.lang) == want then n = n + 1 end
    if x == t then return n end
  end
  return 0
end

-- First track matching the preferred languages in order, never `exclude`.
-- Among tracks of one language, a remembered title (worth 2) and a remembered
-- position within the language (worth 1) pick the best one; ties go to the first.
function core.pick(tracks, prefs, exclude, title, nth)
  local remembered = (title and title ~= "") or (nth and nth > 0)
  for _, p in ipairs(prefs) do
    local want = core.norm_lang(p)
    local best, best_score, k = nil, -1, 0
    for i, t in ipairs(tracks) do
      if core.norm_lang(t.lang) == want then
        k = k + 1
        if i ~= exclude then
          local score = 0
          if remembered then
            if (t.title or "") == (title or "") then score = score + 2 end
            if k == nth then score = score + 1 end
          end
          -- with nothing better known, avoid forced-only tracks
          if score < 2 and (t.title or ""):lower():find("forced", 1, true) then score = score - 0.5 end
          if score > best_score then best, best_score = i, score end
        end
      end
    end
    if best then return best end
  end
end

-- Settings file: key=value lines.
local number_keys = {
  font_scale = { 50, 200 }, sub_position = { 0, 40 }, top_nth = { 0, 1000 }, bottom_nth = { 0, 1000 }, top_scale = { 50, 200 }, bottom_scale = { 50, 200 },
}
local bool_keys = { "stroke", "window", "shadow", "auto", "top_off", "bottom_off" }
local colour_keys = { "top_colour", "bottom_colour" }
local list_keys = { "top_prefs", "bottom_prefs" }

function core.serialize_settings(cfg)
  local out = {}
  for k in pairs(number_keys) do out[#out + 1] = k .. "=" .. tostring(cfg[k]) end
  for _, k in ipairs(bool_keys) do out[#out + 1] = k .. "=" .. (cfg[k] and "1" or "0") end
  for _, k in ipairs(colour_keys) do out[#out + 1] = k .. "=" .. cfg[k] end
  for _, k in ipairs(list_keys) do out[#out + 1] = k .. "=" .. table.concat(cfg[k], ",") end
  out[#out + 1] = "ffmpeg_dir=" .. cfg.ffmpeg_dir
  out[#out + 1] = "top_title=" .. (cfg.top_title or ""):gsub("[\r\n]", " ")
  out[#out + 1] = "bottom_title=" .. (cfg.bottom_title or ""):gsub("[\r\n]", " ")
  table.sort(out)
  return table.concat(out, "\n") .. "\n"
end

-- Reads settings text into cfg, ignoring unknown keys and out-of-range values.
function core.parse_settings(text, cfg)
  for line in ((text or ""):gsub("\r", "") .. "\n"):gmatch("(.-)\n") do
    local k, v = line:match("^([%w_]+)=(.*)$")
    if k then
      if number_keys[k] then
        local n = tonumber(v)
        if n and n >= number_keys[k][1] and n <= number_keys[k][2] then cfg[k] = math.floor(n) end
      elseif k == "stroke" or k == "window" or k == "shadow" or k == "auto" or k == "top_off" or k == "bottom_off" then
        cfg[k] = v == "1"
      elseif k == "top_colour" or k == "bottom_colour" then
        if v:match("^&H%x%x%x%x%x%x%x%x$") then cfg[k] = v end
      elseif k == "top_prefs" or k == "bottom_prefs" then
        local list = {}
        for item in v:gmatch("[^,]+") do list[#list + 1] = item end
        if #list > 0 then cfg[k] = list end
      elseif k == "ffmpeg_dir" then
        cfg.ffmpeg_dir = v
      elseif k == "top_title" or k == "bottom_title" then
        cfg[k] = v
      end
    end
  end
  return cfg
end

-- Moves a language to the front of a preference list (no duplicates).
local function with_first(list, lang)
  local out = { lang }
  for _, l in ipairs(list) do
    if core.norm_lang(l) ~= lang then out[#out + 1] = l end
  end
  return out
end

-- Makes the languages of a picked pair the preferred ones next time. A nil
-- language means that line is off: it is flagged and its other settings stay.
function core.remember_pick(cfg, top_lang, bottom_lang, top_title, bottom_title, top_nth, bottom_nth)
  cfg.top_off, cfg.bottom_off = top_lang == nil, bottom_lang == nil
  if top_lang then
    cfg.top_nth, cfg.top_title = top_nth or 0, top_title or ""
    local t = core.norm_lang(top_lang)
    if t ~= "" and t ~= "und" then cfg.top_prefs = with_first(cfg.top_prefs, t) end
  end
  if bottom_lang then
    cfg.bottom_nth, cfg.bottom_title = bottom_nth or 0, bottom_title or ""
    local b = core.norm_lang(bottom_lang)
    if b ~= "" and b ~= "und" then cfg.bottom_prefs = with_first(cfg.bottom_prefs, b) end
  end
  return cfg
end

-- Small non-cryptographic hash for cache file names.
function core.hash(s)
  local h = 5381
  for i = 1, #s do h = (h * 33 + s:byte(i)) % 4294967296 end
  return string.format("%08x", h)
end

----------------------------------------------------------------------------
-- Everything below talks to VLC and the operating system.
----------------------------------------------------------------------------

if _TEST then _TEST.core = core return end

local dlg, widgets, tracks, cfg, media = nil, {}, {}, core.defaults(), nil
local diag = {} -- what each step did; shown when nothing is found

function descriptor()
  return {
    title = "Dual subtitles",
    version = "0.4",
    author = "dusubs",
    url = "https://www.dusubs.com",
    shortdesc = "Dual subtitles",
    description = "Show two subtitle tracks stacked in one.",
    capabilities = { "menu", "input-listener" },
  }
end

-- Computed on demand: during the descriptor() scan VLC loads this file without
-- the standard libraries, so nothing at top level may call into them.
local function windows() return package.config:sub(1, 1) == "\\" end
local function sep() return windows() and "\\" or "/" end
local function dirname(p) return p:match("^(.*)[/\\][^/\\]*$") or "." end
local function basename(p) return p:match("([^/\\]*)$") end
local function strip_trailing(d) return (d:gsub("[/\\]+$", "")) end

----------------------------------------------------------------------------
-- Files: vlc.io takes UTF-8 paths and starts no process.
----------------------------------------------------------------------------

local function read_file(path)
  local f = vlc.io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s or ""
end

local function write_file(path, data)
  local f = vlc.io.open(path, "wb")
  if not f then return false end
  local ok = data == "" or f:write(data)
  f:close()
  return ok and true or false
end

-- File size, or nil (seek fails for files over 2 GB on Windows).
local function file_size(path)
  local f = vlc.io.open(path, "rb")
  if not f then return nil end
  local ok, n = pcall(f.seek, f, "end", 0)
  f:close()
  return ok and n or nil
end

local function remove_file(path) pcall(vlc.io.unlink, path) end

local function temp_dir()
  return strip_trailing(os.getenv("TEMP") or os.getenv("TMPDIR") or "/tmp")
end

-- Merged files written for the current video. Settings live in dualsubs.cfg,
-- so these are disposable: the previous one goes on each Apply, the rest when
-- the video changes or the extension closes, and leftovers from crashed
-- sessions are swept on activate.
local merged_files = {}

local function is_merged_name(f)
  return f:match("^dualsubs%-%w+%.ass$") ~= nil
end

local function clear_merged(keep)
  local left = {}
  for _, p in ipairs(merged_files) do
    if p == keep then left[#left + 1] = p else remove_file(p) end
  end
  merged_files = left
end

local function sweep_stale_merged()
  local dir = temp_dir()
  local ok, names = pcall(vlc.io.readdir, dir)
  if not (ok and type(names) == "table") then return end
  for _, f in ipairs(names) do
    if is_merged_name(f) then remove_file(dir .. sep() .. f) end
  end
end

local cache_path
local function cache_dir()
  if not cache_path then
    local ok, base = pcall(vlc.config.cachedir)
    cache_path = strip_trailing((ok and base and base ~= "") and base or temp_dir()) .. sep() .. "dualsubs"
    pcall(vlc.io.mkdir, cache_path, "0755")
  end
  return cache_path
end

local function settings_path()
  local ok, dir = pcall(vlc.config.userdatadir)
  return strip_trailing((ok and dir and dir ~= "") and dir or cache_dir()) .. sep() .. "dualsubs.cfg"
end

local function load_settings()
  local text = read_file(settings_path())
  if text then core.parse_settings(text, cfg) end
end

local function save_settings()
  if not write_file(settings_path(), core.serialize_settings(cfg)) then
    diag[#diag + 1] = "could not write " .. settings_path()
  end
end

----------------------------------------------------------------------------
-- External programs. Every launch flashes a console in a GUI process, so the
-- rest of the file avoids them: results are cached and both tracks are
-- extracted by one ffmpeg call. On Windows the remaining launches go through a
-- generated VBScript run by wscript with a hidden window; elsewhere (no console
-- flash) and when that fails, io.popen is used.
----------------------------------------------------------------------------

local function shell_quote(s)
  if windows() then return '"' .. s:gsub('"', "") .. '"' end
  return "'" .. s:gsub("'", "'\\''") .. "'"
end

local function tool(name)
  if cfg.ffmpeg_dir ~= "" then return shell_quote(cfg.ffmpeg_dir .. sep() .. name) end
  return name
end

-- Folder of the first PATH entry that holds the program, or nil. Reads the
-- file system only, so no process starts and no console flashes.
local function find_in_path(name)
  local path = os.getenv("PATH")
  if not path or path == "" then return nil end
  local file = windows() and (name .. ".exe") or name
  for entry in path:gmatch("[^" .. (windows() and ";" or ":") .. "]+") do
    local dir = strip_trailing((entry:gsub('^"(.*)"$', "%1")))
    if dir ~= "" then
      local f = io.open(dir .. sep() .. file, "rb")
      if f then f:close() return dir end
    end
  end
  return nil
end

local function read_and_remove(path)
  local out = read_file(path)
  remove_file(path)
  return out
end

local function run(cmd)
  local out_file = cache_dir() .. sep() .. "out.txt"
  remove_file(out_file)

  if windows() then
    local vbs = cache_dir() .. sep() .. "run.vbs"
    local inner = '"' .. cmd .. ' > "' .. out_file .. '" 2>&1"'
    local code = 'CreateObject("WScript.Shell").Run "cmd /c ' .. inner:gsub('"', '""') .. '", 0, True\r\n'
    if write_file(vbs, code) then
      os.execute('wscript //B //Nologo "' .. vbs .. '"')
      local out = read_and_remove(out_file)
      -- ffmpeg prints nothing on success; the redirect still creates the file,
      -- so a missing file (not an empty one) means the launch itself failed.
      if out then return out end
      diag[#diag + 1] = "hidden launch produced no output file, trying popen"
    end
  end

  -- cmd.exe /c strips the outer quotes of a line that starts with a quote.
  local ok, p = pcall(io.popen, windows() and ('"' .. cmd .. '"') or cmd)
  if ok and p then
    local out = p:read("*a")
    p:close()
    if out and out ~= "" then return out end
  else
    diag[#diag + 1] = "popen failed: " .. tostring(p)
  end
  diag[#diag + 1] = "no output for: " .. cmd:sub(1, 60)
  return nil
end

----------------------------------------------------------------------------
-- Tracks
----------------------------------------------------------------------------

-- The status box is an HTML widget because its text can be selected and copied.
local function as_html(text)
  local entity = { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;" }
  return (text:gsub("[&<>]", entity):gsub("
", "<br>"))
end

local function set_status(text)
  if widgets.status then widgets.status:set_text(as_html(text)) end
  if dlg then dlg:update() end
end

-- VLC 4 replaced vlc.input with vlc.player.
local function current_item()
  if vlc.input and vlc.input.item then return vlc.input.item() end
  return vlc.player.item()
end

local function spu_ids()
  local ids = {}
  local ok, list = pcall(vlc.player.get_spu_tracks)
  if ok and type(list) == "table" then
    for _, t in pairs(list) do
      if type(t) == "table" and t.id then ids[t.id] = t end
    end
  end
  return ids
end

-- vlc.misc is missing from extensions in VLC 4, so wait by spinning on the
-- clock (extensions run on their own thread, the player is not blocked).
local function pause(seconds)
  if vlc.misc and vlc.misc.mwait then
    vlc.misc.mwait(vlc.misc.mdate() + seconds * 1000000)
    return
  end
  local t = os.clock()
  while os.clock() - t < seconds do end
end

-- VLC 4 adds the track asynchronously and does not always select it, so wait
-- for the new track to appear and toggle it on.
local function select_new_track(before)
  for _ = 1, 60 do
    for id, t in pairs(spu_ids()) do
      if not before[id] then
        if not t.selected then pcall(vlc.player.toggle_spu_track, id) end
        return
      end
    end
    pause(0.05)
  end
end

local function add_subtitle(path)
  if vlc.input and vlc.input.add_subtitle then return vlc.input.add_subtitle(path, true) end
  local before = spu_ids()
  local r = vlc.player.add_subtitle(path, true)
  pcall(select_new_track, before)
  return r
end

local function media_path()
  local item = current_item()
  if not item then return nil end
  local uri = item:uri()
  if not uri:match("^file:///") then return nil end
  local p = vlc.strings.decode_uri((uri:gsub("^file:///", "")))
  if windows() then return (p:gsub("/", "\\")) end
  return "/" .. p
end

-- Identifies the video for cache file names.
local function media_key()
  return core.hash(media .. (file_size(media) or 0))
end

-- ffprobe output for the video, from the cache when possible.
-- Every ffprobe launch flashes a console, so the outcome is always remembered:
-- on disk when ffprobe ran fine (an empty result means "no embedded subtitles"),
-- in memory for the session when it failed (e.g. ffprobe not found).
local probe_failed = {}

local function probe()
  local key = media_key()
  local cached = cache_dir() .. sep() .. "probe-" .. key .. ".txt"
  local out = read_file(cached)
  if out then return out end
  if probe_failed[key] then return nil end
  set_status("Reading tracks with ffprobe...")
  out = run(tool("ffprobe") .. " -v error -select_streams s -show_entries stream=codec_name:stream_tags=language,title -of compact=p=0 " .. shell_quote(media))
  if out and (out:find("codec_name=", 1, true) or out:match("^%s*$")) then
    write_file(cached, out)
  else
    probe_failed[key] = true
  end
  return out
end

local function scan()
  tracks = {}
  diag = {}
  media = media_path()
  if not media then return end
  diag[#diag + 1] = "video: " .. media
  local dir, base = dirname(media), basename(media):gsub("%.[^.]+$", "")
  local ok, names = pcall(vlc.io.readdir, dir)
  if not (ok and type(names) == "table") then diag[#diag + 1] = "cannot list " .. dir names = {} end
  table.sort(names)
  for _, f in ipairs(names) do
    local ext = (f:match("%.([^.]+)$") or ""):lower()
    if text_exts[ext] and f:sub(1, #base):lower() == base:lower() then
      tracks[#tracks + 1] = {
        kind = "file", path = dir .. sep() .. f, codec = ext, title = f,
        lang = core.sidecar_lang(base, f), order = #tracks,
      }
    end
  end
  diag[#diag + 1] = #tracks .. " sidecar file(s)"
  local out = probe()
  if out then
    diag[#diag + 1] = "ffprobe: " .. out:sub(1, 500):gsub("%s+", " ")
    local embedded, images = core.parse_probe(out)
    if images > 0 then
      table.insert(diag, 1, images .. " embedded track(s) are images (DVD/Blu-ray style), which cannot be merged. "
        .. "Put text subtitles (.srt/.ass) named like the video beside it.")
    end
    for _, t in ipairs(embedded) do
      t.sub_index = t.order -- ffmpeg's -map 0:s:N counts embedded tracks only
      t.order = #tracks
      tracks[#tracks + 1] = t
    end
  end
end

-- Extracts the given embedded tracks to cached ASS files, one ffmpeg call for
-- all that are missing. Returns true or nil, message.
local function extract(list)
  local key = media_key()
  local args, n = {}, 0
  for _, t in ipairs(list) do
    t.cache = cache_dir() .. sep() .. "ex-" .. key .. "-" .. t.sub_index .. ".ass"
    local have = read_file(t.cache)
    if not have or have == "" then
      n = n + 1
      args[#args + 1] = " -map 0:s:" .. t.sub_index .. " -c:s ass -f ass " .. shell_quote(t.cache)
    end
  end
  if n == 0 then return true end
  set_status("Extracting " .. n .. " track" .. (n > 1 and "s" or "") .. " with ffmpeg...")
  local out = run(tool("ffmpeg") .. " -y -v error -i " .. shell_quote(media) .. table.concat(args))
  for _, t in ipairs(list) do
    local have = read_file(t.cache)
    if not have or have == "" then
      return nil, "ffmpeg could not extract track " .. (t.sub_index + 1) .. ": " .. tostring(out or ""):sub(1, 120)
    end
  end
  return true
end

local function events_for(t)
  local text = read_file(t.kind == "file" and t.path or t.cache)
  if not text then return nil, "cannot read " .. (t.path or t.cache) end
  if t.kind == "file" and t.codec == "srt" then return core.parse_srt(text) end
  return core.parse_ass(text)
end

----------------------------------------------------------------------------
-- Dialog
----------------------------------------------------------------------------

-- Only a VLC build with vlc.autostart can start extensions on launch. Its state
-- is the "lua-extension-autostart" option, a ';' list of extension names.
local function autostart_on()
  local ok, list = pcall(vlc.config.get, "lua-extension-autostart")
  if not (ok and type(list) == "string") then return false end
  for name in list:gmatch("[^;]+") do
    if name == "Dual subtitles" then return true end
  end
  return false
end

-- The folder found on PATH, shown as a suggestion in the ffmpeg field.
local path_ffmpeg

local function read_settings()
  cfg.top_colour = core.palette[widgets.top_colour:get_value()][2]
  cfg.bottom_colour = core.palette[widgets.bottom_colour:get_value()][2]
  cfg.sub_position = widgets.position:get_value()
  cfg.top_scale = widgets.top_size:get_value()
  cfg.bottom_scale = widgets.bottom_size:get_value()
  cfg.stroke = widgets.stroke:get_checked()
  cfg.window = widgets.window:get_checked()
  cfg.shadow = widgets.shadow:get_checked()
  cfg.auto = widgets.auto:get_checked()
  if widgets.autostart and widgets.autostart:get_checked() ~= autostart_on() then
    pcall(vlc.autostart, widgets.autostart:get_checked())
  end
  local dir = ((widgets.ffmpeg:get_text() or ""):gsub("^%s+", ""):gsub("%s+$", ""))
  if dir == path_ffmpeg then dir = "" end -- keep following PATH
  cfg.ffmpeg_dir = dir
end

-- Dropdown value of the "Off" entry. Not 0: VLC reads id 0 back unreliably.
local OFF = 9999

function apply()
  read_settings()
  local ti, bi = widgets.top:get_value(), widgets.bottom:get_value()
  -- the OFF entry: that line stays empty
  local top, bottom = tracks[ti], tracks[bi]
  if (ti ~= OFF and not top) or (bi ~= OFF and not bottom) then set_status("Pick two tracks first.") return end
  if ti == OFF and bi == OFF then set_status("Pick at least one track.") return end
  if ti == bi then set_status("Pick two different tracks.") return end
  diag = {}

  local embedded = {}
  for _, t in ipairs({ top or false, bottom or false }) do -- false, not nil: ipairs stops at nil
    if t and t.kind == "embedded" then embedded[#embedded + 1] = t end
  end
  if #embedded > 0 then
    local ok, err = extract(embedded)
    if not ok then set_status(err) return end
  end

  set_status("Merging...")
  local te, err = {}, nil
  if top then te, err = events_for(top) end
  if not te then set_status(err) return end
  local be, err2 = {}, nil
  if bottom then be, err2 = events_for(bottom) end
  if not be then set_status(err2) return end
  local ass = core.merge(te, be, core.norm_lang(top and top.lang or ""), core.norm_lang(bottom and bottom.lang or ""), cfg)
  local path = temp_dir() .. sep() .. "dualsubs-" .. core.hash(ass) .. ".ass"
  if not write_file(path, ass) then set_status("Cannot write " .. path) return end
  local ok, e = pcall(add_subtitle, path)
  if not ok then set_status("VLC refused the subtitle: " .. tostring(e)) return end
  merged_files[#merged_files + 1] = path
  clear_merged(path)

  core.remember_pick(cfg, top and top.lang, bottom and bottom.lang, top and top.title, bottom and bottom.title,
    top and core.lang_ordinal(tracks, top), bottom and core.lang_ordinal(tracks, bottom))
  save_settings()
  set_status("Applied.")
end

-- VLC dropdowns select the first value added and offer no way to change it,
-- so the value to preselect goes first.
local function add_default_first(w, values, default, suffix)
  w:add_value(default .. suffix, default)
  for _, v in ipairs(values) do
    if v ~= default then w:add_value(v .. suffix, v) end
  end
end

local function fill_tracks()
  local labels = core.labels(tracks)
  local ti = not cfg.top_off and core.pick(tracks, cfg.top_prefs, nil, cfg.top_title, cfg.top_nth) or nil
  local bi = not cfg.bottom_off and core.pick(tracks, cfg.bottom_prefs, ti, cfg.bottom_title, cfg.bottom_nth) or nil
  -- ids stay the real track numbers; the preferred track (or Off) is listed first
  local function fill(w, first, off)
    w:clear()
    if off then w:add_value("Off", OFF) end
    if first then w:add_value(labels[first], first) end
    for i, label in ipairs(labels) do
      if i ~= first then w:add_value(label, i) end
    end
    if not off then w:add_value("Off", OFF) end
  end
  fill(widgets.top, ti, cfg.top_off)
  fill(widgets.bottom, bi, cfg.bottom_off)
  if #tracks == 0 then
    set_status(media and ("Nothing found.
" .. table.concat(diag, "
"))
      or "Play a local video first (a local file), then press Rescan.")
  else
    set_status(#tracks .. " subtitle tracks found.")
  end
end

function rescan()
  scan()
  fill_tracks()
end

local function activate_body()
  load_settings()
  sweep_stale_merged()
  dlg = vlc.dialog("Dual subtitles")
  dlg:add_label("Top line", 1, 1, 1, 1)
  widgets.top = dlg:add_dropdown(2, 1, 4, 1)
  dlg:add_label("Bottom line", 1, 2, 1, 1)
  widgets.bottom = dlg:add_dropdown(2, 2, 4, 1)

  -- Sizes are percentages of a base size that scales with the picture height
  -- (ASS PlayResY 1080), so readability does not depend on the video resolution.
  local sizes = { 50, 75, 100, 125, 150, 175, 200 }
  dlg:add_label("Position", 1, 3, 1, 1)
  widgets.position = dlg:add_dropdown(2, 3, 1, 1)
  add_default_first(widgets.position, { 0, 8, 15, 25, 35 }, cfg.sub_position, "%")

  dlg:add_label("Top size", 1, 4, 1, 1)
  widgets.top_size = dlg:add_dropdown(2, 4, 1, 1)
  add_default_first(widgets.top_size, sizes, cfg.top_scale, "%")
  dlg:add_label("Bottom size", 3, 4, 1, 1)
  widgets.bottom_size = dlg:add_dropdown(4, 4, 2, 1)
  add_default_first(widgets.bottom_size, sizes, cfg.bottom_scale, "%")

  dlg:add_label("Top colour", 1, 5, 1, 1)
  widgets.top_colour = dlg:add_dropdown(2, 5, 1, 1)
  dlg:add_label("Bottom colour", 3, 5, 1, 1)
  widgets.bottom_colour = dlg:add_dropdown(4, 5, 2, 1)
  local function colour_index(c)
    for i, p in ipairs(core.palette) do if p[2] == c then return i end end
    return 1
  end
  for _, w in ipairs({ { widgets.top_colour, cfg.top_colour }, { widgets.bottom_colour, cfg.bottom_colour } }) do
    local first = colour_index(w[2])
    w[1]:add_value(core.palette[first][1], first)
    for i, p in ipairs(core.palette) do
      if i ~= first then w[1]:add_value(p[1], i) end
    end
  end

  widgets.stroke = dlg:add_check_box("Stroke", cfg.stroke, 1, 6, 1, 1)
  widgets.window = dlg:add_check_box("Window", cfg.window, 2, 6, 1, 1)
  widgets.shadow = dlg:add_check_box("Shadow", cfg.shadow, 3, 6, 1, 1)
  if vlc.autostart then
    widgets.autostart = dlg:add_check_box("Load on start", autostart_on(), 4, 6, 2, 1)
  end

  dlg:add_label("ffmpeg folder", 1, 7, 1, 1)
  path_ffmpeg = find_in_path("ffmpeg")
  widgets.ffmpeg = dlg:add_text_input(cfg.ffmpeg_dir ~= "" and cfg.ffmpeg_dir
    or path_ffmpeg or "", 2, 7, 4, 1)
  -- The grid is one table: a column is as wide as its widest widget. Column 5
  -- holds only the rescan icon, so the icon button stays narrow.
  dlg:add_button("Apply", apply, 1, 8, 3, 1)
  widgets.auto = dlg:add_check_box("Auto-apply", cfg.auto, 4, 8, 1, 1)
  dlg:add_button("Refresh", rescan, 5, 8, 1, 1) -- rescan
  widgets.status = dlg:add_html("", 1, 9, 5, 1)
  rescan()
  -- opened while a video is already playing: input_changed will not fire for it
  if cfg.auto and #tracks > 0 then apply() end
end

-- Errors inside activate are swallowed silently by VLC 4's extension loader,
-- so log them (Tools > Messages) and show them in a dialog.
function activate()
  local ok, err = xpcall(activate_body, debug and debug.traceback or tostring)
  if not ok then
    vlc.msg.err("dualsubs activate failed: " .. tostring(err))
    if not dlg then dlg = vlc.dialog("Dual subtitles") end
    dlg:add_html(as_html("Error: " .. tostring(err)), 1, 1, 1, 1)
  end
end

function deactivate()
  clear_merged()
  if dlg then dlg:delete() dlg = nil end
end

-- Closing only hides the window and saves its settings, including "Enabled on
-- start": deactivating would stop the extension from seeing the next video.
-- Turn it off from the View menu (Deactivate).
function close()
  if dlg then
    read_settings()
    save_settings()
    dlg:hide()
  end
end

-- With a "menu" capability VLC turns the View entry into a submenu once the
-- extension is active, so reopening the window never toggles the extension off.
function menu()
  return { "Settings" }
end

function trigger_menu(id)
  if id == 1 and dlg then dlg:show() end
end

function input_changed()
  clear_merged() -- the merged file belongs to the previous video
  if not dlg then return end
  rescan()
  if widgets.auto:get_checked() and #tracks > 0 then apply() end
end
