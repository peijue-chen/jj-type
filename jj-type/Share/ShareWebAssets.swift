//
//  ShareWebAssets.swift
//  jj-type
//
//  The guest-facing web page served at "/". Embedded as one string on purpose:
//  the project uses a file-system-synchronized Xcode group, and a Swift
//  literal cannot fall out of the app bundle.
//
//  Features: access-code lock screen, shared roots, folder browsing,
//  image lightbox, a custom video/audio player (play-pause, seek, time,
//  long-press 2× speed, playlist prev/next, fullscreen), download and
//  delete-for-COPY-only confirmations. All dynamic text goes through
//  textContent — the only innerHTML uses are static icon strings.
//

import Foundation

nonisolated enum ShareWebAssets {
    static let page: String = #"""
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no, viewport-fit=cover">
<meta name="theme-color" content="#f2f4fb">
<title>JJType 共享</title>
<style>
  :root {
    --bg: #f2f4fb;
    --panel: #ffffff;
    --panel-2: #f5f6fc;
    --line: rgba(28,34,64,.10);
    --text: #1b1f31;
    --muted: #6b7389;
    --accent: #6a49f2;
    --accent-2: #2f8fd8;
    --danger: #e5485c;
    --ok: #16956b;
    --radius: 16px;
    --shadow: 0 10px 30px rgba(35,42,84,.08);
  }
  * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
  html, body { margin: 0; padding: 0; }
  /* No manual zoom: pinch and double-tap zoom would break the full-bleed
     player layouts (and the 2x long-press gesture). Scrolling stays. */
  body { touch-action: pan-x pan-y; }
  body {
    min-height: 100vh;
    background:
      radial-gradient(1200px 800px at 10% -10%, rgba(124,92,255,.16), transparent 60%),
      radial-gradient(1000px 700px at 105% 0%, rgba(79,170,247,.14), transparent 55%),
      radial-gradient(900px 600px at 50% 110%, rgba(61,220,151,.08), transparent 60%),
      var(--bg);
    background-attachment: fixed;
    color: var(--text);
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC",
                 "Hiragino Sans GB", "Microsoft YaHei", sans-serif;
    -webkit-font-smoothing: antialiased;
  }
  body.locked { overflow: hidden; }
  /* The player owns every long-press (2x speed). iOS otherwise runs its own
     text-selection gesture underneath, which shows the magnifier/loupe over
     the video — also in element fullscreen. Scoping it to `locked` keeps the
     browser pages selectable. */
  body.locked, body.locked * {
    -webkit-touch-callout: none;
    -webkit-user-select: none;
    user-select: none;
    -webkit-user-drag: none;
  }
  button { font: inherit; color: inherit; }
  svg { display: block; }

  .topbar {
    position: sticky; top: 0; z-index: 20;
    backdrop-filter: saturate(160%) blur(18px);
    -webkit-backdrop-filter: saturate(160%) blur(18px);
    background: rgba(246,247,252,.82);
    border-bottom: 1px solid var(--line);
  }
  .topbar-inner {
    max-width: 1080px; margin: 0 auto; padding: 14px 20px;
    padding-top: max(14px, env(safe-area-inset-top));
    display: flex; align-items: center; gap: 14px;
  }
  .brand { display: flex; align-items: center; gap: 10px; min-width: 0; }
  .brand-mark {
    width: 34px; height: 34px; border-radius: 10px; flex: 0 0 auto;
    background: linear-gradient(145deg, #4b33d9, #8b6bff 60%, #b39bff);
    display: grid; place-items: center;
    font-weight: 800; font-size: 15px; letter-spacing: .5px;
    box-shadow: 0 6px 18px rgba(124,92,255,.35);
  }
  .brand-title { font-weight: 700; font-size: 16px; line-height: 1.15; }
  .brand-sub { font-size: 11px; color: var(--muted); margin-top: 2px; }
  .spacer { flex: 1; }
  .icon-btn {
    width: 36px; height: 36px; border-radius: 10px; border: 1px solid var(--line);
    background: rgba(28,34,64,.045); display: grid; place-items: center;
    cursor: pointer; transition: background .15s, transform .1s;
  }
  .icon-btn:hover { background: rgba(28,34,64,.09); }
  .icon-btn:active { transform: scale(.94); }
  .icon-btn svg { width: 18px; height: 18px; }
  .back-btn {
    display: flex; align-items: center; gap: 6px; padding: 8px 12px;
    border-radius: 10px; border: 1px solid var(--line);
    background: rgba(28,34,64,.045); cursor: pointer; font-size: 13px;
  }
  .back-btn:hover { background: rgba(28,34,64,.09); }

  main { max-width: 1080px; margin: 0 auto; padding: 22px 20px 60px; }
  .crumbs {
    display: flex; align-items: center; flex-wrap: wrap; gap: 4px;
    margin: 4px 0 18px; font-size: 13px; color: var(--muted);
  }
  .crumbs .crumb {
    border: 0; background: transparent; padding: 4px 6px; border-radius: 7px;
    cursor: pointer; color: var(--muted); max-width: 220px;
    overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
  }
  .crumbs .crumb:hover { color: var(--text); background: rgba(28,34,64,.06); }
  .crumbs .crumb.current { color: var(--text); cursor: default; }
  .crumbs .crumb.current:hover { background: transparent; }
  .crumbs .sep { opacity: .4; }

  .hero { margin: 8px 0 20px; }
  .hero h1 { margin: 0 0 6px; font-size: 24px; letter-spacing: -.3px; }
  .hero p { margin: 0; color: var(--muted); font-size: 12.5px; }

  .section { margin-bottom: 26px; }
  .section-head {
    display: flex; align-items: center; gap: 10px; margin: 0 0 12px;
  }
  .section-head h2 { margin: 0; font-size: 15px; letter-spacing: -.1px; }
  .section-head .muted { font-size: 12px; color: var(--muted); }
  .section-head .open-btn {
    margin-left: auto; border: 1px solid var(--line); background: rgba(28,34,64,.04);
    color: var(--muted); font-size: 12px; padding: 5px 10px; border-radius: 8px;
    cursor: pointer; transition: color .15s, border-color .15s, background .15s;
  }
  .section-head .open-btn:hover { color: var(--text); border-color: rgba(106,73,242,.5); background: rgba(106,73,242,.07); }
  .head-actions { margin-left: auto; display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
  .head-actions .open-btn { margin-left: 0; }
  .toolbar { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; margin: -8px 0 16px; }
  .tool-btn {
    border: 1px solid var(--line); background: rgba(28,34,64,.04);
    color: var(--muted); font-size: 12px; padding: 5px 10px; border-radius: 8px;
    cursor: pointer; transition: color .15s, border-color .15s, background .15s;
  }
  .tool-btn:hover { color: var(--text); border-color: rgba(106,73,242,.5); background: rgba(106,73,242,.08); }
  .section-empty {
    border: 1px dashed var(--line); border-radius: 12px; padding: 18px;
    color: var(--muted); font-size: 12.5px; text-align: center;
  }

  .grid {
    display: grid; gap: 14px;
    grid-template-columns: repeat(auto-fill, minmax(216px, 1fr));
  }
  .card {
    position: relative; text-align: left; border: 1px solid var(--line);
    background: var(--panel);
    border-radius: var(--radius); padding: 10px; cursor: pointer;
    transition: transform .16s ease, border-color .16s, background .16s, box-shadow .16s;
    min-width: 0; box-shadow: var(--shadow);
  }
  .card:hover { transform: translateY(-2px); border-color: rgba(106,73,242,.4);
    background: linear-gradient(180deg, rgba(106,73,242,.05), var(--panel));
    box-shadow: 0 16px 40px rgba(35,42,84,.13); }
  .card:focus-visible { outline: 2px solid rgba(106,73,242,.7); outline-offset: 2px; }
  .card.disabled { opacity: .55; cursor: not-allowed; }
  .card.disabled:hover { transform: none; border-color: var(--line); background: var(--panel);
    box-shadow: var(--shadow); }
  .thumb {
    position: relative; aspect-ratio: 16 / 10; border-radius: 10px;
    display: flex; align-items: center; justify-content: center;
    overflow: hidden; background: #eef0f7;
  }
  .thumb img { width: 100%; height: 100%; object-fit: cover; display: block; }
  .thumb svg { width: 42%; height: 42%; opacity: .92; }
  .t-folder { background: linear-gradient(140deg, #dfeaff, #eef5ff); color: #2f6fd6; }
  .t-image { background: linear-gradient(140deg, #ede6ff, #f2eeff); color: #6d4aff; }
  .t-video { background: linear-gradient(140deg, #ffe3ec, #ffeef4); color: #d14f7c; }
  .t-audio { background: linear-gradient(140deg, #d9f5ef, #eafaf6); color: #118a77; }
  .t-pdf { background: linear-gradient(140deg, #ffe4e8, #fff0f2); color: #d4465a; }
  .t-archive { background: linear-gradient(140deg, #fff0d4, #fff8e8); color: #b47a12; }
  .t-text { background: linear-gradient(140deg, #dcedff, #eef6ff); color: #2679c4; }
  .t-file { background: linear-gradient(140deg, #e8eaf1, #f3f4f8); color: #5c6580; }

  .card-body { padding: 10px 4px 2px; min-width: 0; }
  .card-name {
    font-size: 13.5px; font-weight: 600; line-height: 1.35;
    overflow: hidden; display: -webkit-box; -webkit-line-clamp: 2;
    -webkit-box-orient: vertical; word-break: break-all;
  }
  .card-meta { display: flex; align-items: center; gap: 8px; margin-top: 7px;
    font-size: 11px; color: var(--muted); flex-wrap: wrap; }
  .chip { padding: 2px 7px; border-radius: 999px; font-size: 10px; font-weight: 600;
    letter-spacing: .2px; }
  .chip-copy { background: rgba(22,149,107,.13); color: var(--ok); }
  .chip-link { background: rgba(47,143,216,.13); color: var(--accent-2); }
  .chip-ro { background: rgba(28,34,64,.06); color: var(--muted); }
  .chip-folder { background: rgba(106,73,242,.12); color: #5b3ee0; }
  .chip-lock { background: rgba(214,138,31,.15); color: #a8650c; }
  .chip-expired { background: rgba(229,72,92,.13); color: #c92f44; }
  .warn { margin-top: 7px; font-size: 11px; color: #b0640a; }
  .muted { color: var(--muted); }

  .card-actions {
    position: absolute; top: 16px; right: 16px; display: flex; gap: 6px;
    opacity: 0; transition: opacity .15s;
  }
  .card:hover .card-actions, .card:focus-within .card-actions { opacity: 1; }
  .mini-btn {
    width: 30px; height: 30px; border-radius: 8px; border: 1px solid rgba(28,34,64,.12);
    background: rgba(255,255,255,.88); backdrop-filter: blur(6px);
    color: var(--text); display: grid; place-items: center; cursor: pointer;
  }
  .mini-btn:hover { background: #fff; }
  .mini-btn svg { width: 15px; height: 15px; }
  .mini-btn.danger:hover { color: var(--danger); border-color: rgba(229,72,92,.5); }

  .empty {
    text-align: center; color: var(--muted); padding: 60px 20px;
    border: 1px dashed var(--line); border-radius: var(--radius);
  }
  .empty svg { width: 46px; height: 46px; margin: 0 auto 12px; opacity: .5; }
  .loading { text-align: center; color: var(--muted); padding: 50px 0; font-size: 13px; }
  .spinner {
    width: 22px; height: 22px; margin: 0 auto 12px; border-radius: 50%;
    border: 2px solid rgba(28,34,64,.12); border-top-color: var(--accent);
    animation: spin .8s linear infinite;
  }
  @keyframes spin { to { transform: rotate(360deg); } }
  .buffering {
    position: absolute; inset: 0; z-index: 2; display: grid; place-items: center;
    background: rgba(0,0,0,.28); pointer-events: none;
  }
  .buffering.hidden { display: none; }
  .buffering .spinner { width: 28px; height: 28px; margin: 0; border-width: 3px; }
  footer {
    max-width: 1080px; margin: 0 auto; padding: 0 20px 40px;
    font-size: 11px; color: rgba(28,34,64,.42); text-align: center;
  }

  /* Shared text note */
  .text-content {
    border: 1px solid var(--line); border-radius: var(--radius);
    background: var(--panel); box-shadow: var(--shadow);
    padding: 16px 18px; font-size: 14px; line-height: 1.75;
    white-space: pre-wrap; word-break: break-word;
    min-height: 64px; user-select: text; -webkit-user-select: text;
    color: var(--text);
  }
  .text-content.empty { color: var(--muted); font-style: italic; }
  .text-editor {
    width: 100%; min-height: 150px; resize: vertical;
    border: 1px solid var(--line); border-radius: var(--radius);
    background: var(--panel); color: var(--text);
    padding: 14px 16px; font: inherit; font-size: 14px; line-height: 1.7;
    box-shadow: var(--shadow); outline: none;
  }
  .text-editor:focus { border-color: rgba(106,73,242,.7);
    box-shadow: 0 0 0 3px rgba(106,73,242,.15); }
  .text-actions { display: flex; align-items: center; gap: 8px; margin-top: 10px; }
  .text-actions .primary {
    width: auto; margin-top: 0; padding: 9px 20px; border-radius: 10px;
    font-size: 13px;
  }

  /* Lock screen */
  .lock {
    min-height: 100vh; display: flex; align-items: center; justify-content: center;
    padding: 24px;
  }
  .lock-card {
    width: 100%; max-width: 360px; background: var(--panel);
    border: 1px solid var(--line); border-radius: 20px; padding: 28px;
    box-shadow: 0 24px 70px rgba(35,42,84,.16);
  }
  .lock-card .brand { margin-bottom: 22px; }
  .lock-title { font-size: 19px; font-weight: 700; margin: 0 0 6px; }
  .lock-sub { font-size: 12.5px; color: var(--muted); line-height: 1.55; margin: 0 0 18px; }
  .code-input {
    width: 100%; padding: 13px 14px; font-size: 20px; letter-spacing: 6px;
    text-align: center; font-weight: 700; text-transform: uppercase;
    color: var(--text); background: #f7f8fc; border: 1px solid var(--line);
    border-radius: 12px; outline: none; font-family: ui-monospace, Menlo, monospace;
  }
  .code-input:focus { border-color: rgba(106,73,242,.7); box-shadow: 0 0 0 3px rgba(106,73,242,.18); }
  .primary {
    width: 100%; margin-top: 12px; padding: 12px; border: 0; border-radius: 12px;
    background: linear-gradient(135deg, #6a48ff, #8f6bff); color: #fff;
    font-weight: 700; font-size: 14px; cursor: pointer;
  }
  .primary:disabled { opacity: .6; cursor: default; }
  .lock-error { color: var(--danger); font-size: 12px; margin-top: 10px; min-height: 16px; }

  /* Overlays stay dark for media viewing regardless of the page theme. */
  .overlay {
    position: fixed; inset: 0; z-index: 60; display: flex;
    flex-direction: column; background: rgba(9,11,18,.95);
    color: #fff; --line: rgba(255,255,255,.14);
    --muted: rgba(255,255,255,.66); --text: #fff;
    backdrop-filter: blur(10px);
  }
  .overlay.hidden { display: none; }
  .overlay .icon-btn { background: rgba(255,255,255,.08); }
  .overlay .icon-btn:hover { background: rgba(255,255,255,.16); }
  /* Long-press on the player backdrop is the 2x gesture; iOS must not answer
     it with a text selection, the selection box or the magnifier. */
  #player {
    -webkit-touch-callout: none;
    -webkit-user-select: none;
    user-select: none;
    -webkit-tap-highlight-color: transparent;
  }

  /* Lightbox */
  .lb-top {
    display: flex; align-items: center; gap: 12px; padding: 14px 18px;
    padding-top: max(14px, env(safe-area-inset-top));
  }
  .lb-title { font-size: 13px; font-weight: 600; overflow: hidden;
    text-overflow: ellipsis; white-space: nowrap; flex: 1; }
  .lb-actions { display: flex; gap: 8px; }
  .lb-img {
    flex: 1; min-height: 0; width: auto; max-width: calc(100% - 140px);
    margin: 0 auto; object-fit: contain; border-radius: 8px;
  }
  .nav {
    position: absolute; top: 50%; transform: translateY(-50%);
    width: 44px; height: 60px; border-radius: 12px; border: 1px solid var(--line);
    background: rgba(20,24,33,.8); cursor: pointer; display: grid; place-items: center;
  }
  .nav svg { width: 22px; height: 22px; }
  .nav.prev { left: 18px; }
  .nav.next { right: 18px; }
  .nav:disabled { opacity: .25; cursor: default; }
  .lb-count { text-align: center; font-size: 11px; color: var(--muted);
    padding: 12px 0 max(14px, env(safe-area-inset-bottom)); }

  /* Player */
  .player-shell {
    flex: 1; display: flex; flex-direction: column; align-items: center;
    justify-content: center; width: 100%; height: 100%;
  }
  .stage {
    position: relative; width: min(1100px, 100%); max-height: 100%;
    display: flex; align-items: center; justify-content: center;
    background: #000;
  }
  #player-video {
    width: 100%; max-height: 86vh; object-fit: contain; background: #000;
    -webkit-touch-callout: none; -webkit-user-select: none; user-select: none;
  }
  .stage { touch-action: manipulation; }
  .thumb video {
    position: absolute; inset: 0; width: 100%; height: 100%;
    object-fit: cover; display: block; opacity: 0; transition: opacity .2s;
  }
  .thumb video.ready { opacity: 1; }
  .audio-cover {
    width: 100%; height: 78vh; max-height: 640px;
    display: flex; flex-direction: column; align-items: center; justify-content: center;
    gap: 18px;
    background:
      radial-gradient(500px 300px at 50% 20%, rgba(79,170,247,.20), transparent 60%),
      linear-gradient(160deg, #1a2135, #10141f);
  }
  .audio-art {
    width: 132px; height: 132px; border-radius: 30px; display: grid; place-items: center;
    background: linear-gradient(145deg, #123640, #1b2233);
    color: #5fe3c0; font-size: 54px; box-shadow: 0 20px 60px rgba(0,0,0,.5);
    animation: pulse 3s ease-in-out infinite;
  }
  @keyframes pulse { 50% { transform: scale(1.04); } }
  .audio-name { font-size: 15px; font-weight: 600; max-width: 80%;
    text-align: center; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .player-head {
    position: absolute; top: 0; left: 0; right: 0; z-index: 3;
    display: flex; align-items: center; gap: 10px; padding: 14px 16px;
    padding-top: max(14px, env(safe-area-inset-top));
    background: linear-gradient(180deg, rgba(0,0,0,.72), transparent);
    transition: opacity .25s;
  }
  .player-title { flex: 1; font-size: 13px; font-weight: 600;
    overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .player-actions { display: flex; gap: 8px; }
  .big-play {
    position: absolute; z-index: 2; inset: 0; margin: auto;
    width: 74px; height: 74px; border-radius: 50%; border: 0;
    background: rgba(15,18,26,.66); backdrop-filter: blur(8px);
    color: #fff; display: grid; place-items: center; cursor: pointer;
    transition: opacity .2s, transform .15s;
  }
  .big-play svg { width: 30px; height: 30px; margin-left: 3px; }
  .big-play:active { transform: scale(.92); }
  .big-play.playing { opacity: 0; pointer-events: none; }
  /* Skip ±10 s: large side buttons over the stage, like a phone player.
     They fade with the rest of the chrome and never take the tap meant to
     show the controls. */
  .skip-btn {
    position: absolute; top: 50%; transform: translateY(-50%); z-index: 2;
    width: 58px; height: 58px; border-radius: 50%; border: 0;
    background: rgba(15,18,26,.58); backdrop-filter: blur(8px);
    color: #fff; display: grid; place-items: center; cursor: pointer;
    transition: opacity .25s, transform .15s, background .15s;
  }
  .skip-btn svg { width: 27px; height: 27px; }
  .skip-btn:active { transform: translateY(-50%) scale(.92); }
  .skip-btn.back { left: max(16px, env(safe-area-inset-left)); }
  .skip-btn.forward { right: max(16px, env(safe-area-inset-right)); }
  .skip-btn.hidden { display: none; }
  .player-shell.ui-hidden .skip-btn { opacity: 0; pointer-events: none; }
  /* Sits above the <video> so iOS gesture recognizers never see the touch
     target as a media element (that is what still raised the loupe in
     fullscreen). All playback taps bubble to #player. */
  .tap-shield { position: absolute; inset: 0; z-index: 1; background: transparent; }
  .speed-chip {
    position: absolute; z-index: 4; top: 64px; right: 18px;
    background: rgba(124,92,255,.92); color: #fff; font-size: 12px;
    font-weight: 700; padding: 6px 12px; border-radius: 999px;
    box-shadow: 0 8px 24px rgba(124,92,255,.5);
  }
  .speed-chip.hidden, .audio-cover.hidden, #player-video.hidden { display: none; }
  .player-controls {
    position: absolute; left: 0; right: 0; bottom: 0; z-index: 3;
    display: flex; align-items: center; gap: 10px;
    padding: 34px 16px max(14px, env(safe-area-inset-bottom));
    background: linear-gradient(0deg, rgba(0,0,0,.82), transparent);
    transition: opacity .25s, transform .25s;
  }
  .player-shell.ui-hidden .player-controls,
  .player-shell.ui-hidden .player-head { opacity: 0; pointer-events: none; }
  .player-shell.ui-hidden .player-head { transform: translateY(-6px); }
  .player-shell.ui-hidden .player-controls { transform: translateY(8px); }
  .pc-btn {
    width: 36px; height: 36px; border-radius: 50%; border: 0; flex: 0 0 auto;
    background: rgba(255,255,255,.10); display: grid; place-items: center;
    cursor: pointer;
  }
  .pc-btn:hover { background: rgba(255,255,255,.2); }
  .pc-btn:disabled { opacity: .28; cursor: default; }
  .pc-btn svg { width: 17px; height: 17px; }
  .time { font-size: 11px; color: rgba(255,255,255,.8); min-width: 42px;
    text-align: center; font-variant-numeric: tabular-nums; }
  .seek {
    flex: 1; height: 24px; margin: 0 8px;
    appearance: none; -webkit-appearance: none;
    background: transparent; cursor: pointer;
  }
  .seek::-webkit-slider-runnable-track {
    height: 4px; border-radius: 2px;
    background: linear-gradient(90deg, var(--accent) var(--progress,0%), rgba(255,255,255,.22) var(--progress,0%));
  }
  .seek::-webkit-slider-thumb {
    -webkit-appearance: none; width: 14px; height: 14px; border-radius: 50%;
    background: #fff; margin-top: -5px; box-shadow: 0 2px 8px rgba(0,0,0,.5);
  }
  .seek::-moz-range-track { height: 4px; border-radius: 2px; background: rgba(255,255,255,.22); }
  .seek::-moz-range-progress { height: 4px; border-radius: 2px; background: var(--accent); }
  .seek::-moz-range-thumb { width: 14px; height: 14px; border: 0; border-radius: 50%; background: #fff; }

  /* Confirm modal */
  .modal {
    position: fixed; inset: 0; z-index: 90; display: flex;
    align-items: center; justify-content: center; padding: 24px;
    background: rgba(15,18,30,.42); backdrop-filter: blur(6px);
  }
  .modal.hidden { display: none; }
  .modal-card {
    width: 100%; max-width: 340px; background: var(--panel);
    border: 1px solid var(--line); border-radius: 16px; padding: 20px;
    box-shadow: 0 24px 70px rgba(35,42,84,.22);
  }
  .modal-title { font-size: 16px; font-weight: 700; margin-bottom: 8px; }
  .modal-text { font-size: 12.5px; color: var(--muted); line-height: 1.6;
    word-break: break-all; }
  .modal-actions { display: flex; gap: 10px; margin-top: 18px; }
  .modal-actions button { flex: 1; padding: 10px; border-radius: 10px;
    border: 1px solid var(--line); background: rgba(28,34,64,.05);
    cursor: pointer; font-size: 13px; }
  .modal-actions .danger { background: var(--danger); border-color: transparent;
    color: #fff; font-weight: 700; }
  .modal-actions .confirm-primary { background: linear-gradient(135deg, #6a48ff, #8f6bff);
    border-color: transparent; color: #fff; font-weight: 700; }
  .code-input-sm { margin-top: 14px; font-size: 17px; letter-spacing: 4px; padding: 10px 12px;
    text-transform: uppercase; }

  /* Toast */
  #toast {
    position: fixed; left: 50%; bottom: max(28px, env(safe-area-inset-bottom));
    transform: translate(-50%, 20px); z-index: 120; max-width: calc(100% - 40px);
    background: rgba(28,31,45,.95); border: 1px solid rgba(255,255,255,.14);
    color: #fff; font-size: 12.5px; padding: 10px 16px; border-radius: 12px;
    opacity: 0; pointer-events: none; transition: opacity .2s, transform .2s;
    box-shadow: 0 12px 40px rgba(20,25,60,.30); text-align: center;
    line-height: 1.5; overflow-wrap: anywhere; word-break: break-word;
  }
  #toast.show { opacity: 1; transform: translate(-50%, 0); }

  @media (max-width: 620px) {
    main { padding: 16px 14px 48px; }
    .grid { grid-template-columns: repeat(auto-fill, minmax(150px, 1fr)); gap: 10px; }
    .card-actions { opacity: 1; }
    .thumb { aspect-ratio: 4 / 3; }
    .lb-img { max-width: calc(100% - 24px); }
    .nav { width: 36px; height: 52px; }
    .nav.prev { left: 8px; } .nav.next { right: 8px; }
    .player-controls { gap: 6px; padding-left: 10px; padding-right: 10px; }
    .seek { margin: 0 4px; }
    .skip-btn { width: 48px; height: 48px; }
    .skip-btn svg { width: 23px; height: 23px; }
    .skip-btn.back { left: max(10px, env(safe-area-inset-left)); }
    .skip-btn.forward { right: max(10px, env(safe-area-inset-right)); }
    .time { min-width: 36px; font-size: 10px; }
    .topbar-inner { padding: 12px 14px; }
  }
</style>
</head>
<body>
<main id="app"></main>
<footer id="page-footer" hidden>共享由 JJType 在本机提供 · 仅在当前局域网内可访问</footer>

<div class="overlay hidden" id="lightbox">
  <div class="lb-top">
    <div class="lb-title" id="lb-title"></div>
    <div class="lb-actions">
      <button class="icon-btn" id="lb-dl" title="下载"></button>
      <button class="icon-btn" id="lb-del" title="删除"></button>
      <button class="icon-btn" id="lb-close" title="关闭"></button>
    </div>
  </div>
  <img class="lb-img" id="lb-img" alt="">
  <button class="nav prev" id="lb-prev" title="上一张"></button>
  <button class="nav next" id="lb-next" title="下一张"></button>
  <div class="lb-count" id="lb-count"></div>
</div>

<div class="overlay hidden" id="player">
  <div class="player-shell" id="player-shell">
    <div class="stage" id="player-stage">
      <video id="player-video" playsinline preload="metadata"></video>
      <div class="buffering hidden" id="player-buffering"><div class="spinner"></div></div>
      <div class="audio-cover hidden" id="audio-cover">
        <div class="audio-art">♪</div>
        <div class="audio-name" id="audio-name"></div>
      </div>
      <div class="tap-shield" id="player-shield"></div>
      <div class="player-head">
        <div class="player-title" id="player-title"></div>
        <div class="player-actions">
          <button class="icon-btn" id="player-dl" title="下载"></button>
          <button class="icon-btn" id="player-del" title="删除"></button>
          <button class="icon-btn" id="player-close" title="关闭"></button>
        </div>
      </div>
      <button class="big-play" id="player-big" title="播放"></button>
      <button class="skip-btn back" id="player-back" title="后退 10 秒"></button>
      <button class="skip-btn forward" id="player-forward" title="前进 10 秒"></button>
      <div class="speed-chip hidden" id="speed-chip">2× 快进</div>
      <div class="player-controls">
        <button class="pc-btn" id="pc-prev" title="上一个"></button>
        <button class="pc-btn" id="pc-toggle" title="播放 / 暂停"></button>
        <span class="time" id="pc-cur">0:00</span>
        <input class="seek" id="pc-seek" type="range" min="0" max="1000" value="0" step="1">
        <span class="time" id="pc-dur">0:00</span>
        <button class="pc-btn" id="pc-next" title="下一个"></button>
        <button class="pc-btn" id="pc-fs" title="全屏"></button>
      </div>
    </div>
  </div>
</div>

<div class="modal hidden" id="modal">
  <div class="modal-card">
    <div class="modal-title" id="modal-title"></div>
    <div class="modal-text" id="modal-text"></div>
    <div class="modal-actions">
      <button id="modal-cancel">取消</button>
      <button id="modal-confirm" class="danger">删除</button>
    </div>
  </div>
</div>

<div class="modal hidden" id="code-modal">
  <div class="modal-card">
    <div class="modal-title" id="code-modal-title">输入访问密码</div>
    <div class="modal-text" id="code-modal-text"></div>
    <input class="code-input code-input-sm" id="code-modal-input" maxlength="8"
           autocapitalize="characters" autocomplete="off" placeholder="••••••">
    <div class="lock-error" id="code-modal-error"></div>
    <div class="modal-actions">
      <button id="code-modal-cancel">取消</button>
      <button id="code-modal-confirm" class="confirm-primary">解锁</button>
    </div>
  </div>
</div>

<div id="toast"></div>

<script>
'use strict';

const ICONS = {
  folder: '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M3 6.5A2.5 2.5 0 0 1 5.5 4h3.4c.6 0 1.2.26 1.66.72l1.1 1.1c.2.2.47.31.75.31h6.09A2.5 2.5 0 0 1 21 8.63v8.87A2.5 2.5 0 0 1 18.5 20h-13A2.5 2.5 0 0 1 3 17.5Z"/></svg>',
  file: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8Z"/><path d="M14 3v5h5"/></svg>',
  image: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><rect x="3" y="4" width="18" height="16" rx="2.5"/><circle cx="9" cy="10" r="1.6" fill="currentColor" stroke="none"/><path d="m4.5 18 4.8-5.2 3.3 3.4 2.6-2.6L20 18"/></svg>',
  video: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><rect x="3" y="5" width="18" height="14" rx="2.5"/><path d="m10 9.5 4 2.5-4 2.5Z" fill="currentColor" stroke="none"/></svg>',
  audio: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M9 18V6l10-2v11"/><circle cx="6.5" cy="18" r="2.5"/><circle cx="16.5" cy="15" r="2.5"/></svg>',
  pdf: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8Z"/><path d="M14 3v5h5"/><path d="M8.5 16v-3.5h1.2a1.4 1.4 0 0 1 0 2.8H8.5"/></svg>',
  archive: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><rect x="3.5" y="4" width="17" height="4.5" rx="1.5"/><path d="M5 8.5V18a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8.5"/><path d="M10 12h4"/></svg>',
  text: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><path d="M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8Z"/><path d="M14 3v5h5"/><path d="M8.5 12h7M8.5 15.5h7M8.5 19h4"/></svg>',
  play: '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M8 5.2c0-.9 1-1.5 1.8-1l9 6.8c.7.5.7 1.5 0 2l-9 6.8c-.8.5-1.8-.1-1.8-1Z"/></svg>',
  pause: '<svg viewBox="0 0 24 24" fill="currentColor"><rect x="7" y="5" width="3.6" height="14" rx="1.2"/><rect x="13.4" y="5" width="3.6" height="14" rx="1.2"/></svg>',
  prev: '<svg viewBox="0 0 24 24" fill="currentColor"><path d="M18 5.6v12.8c0 .8-.9 1.3-1.6.9l-9-6.4a1.1 1.1 0 0 1 0-1.8l9-6.4c.7-.4 1.6.1 1.6.9Z"/><rect x="5" y="5" width="2.4" height="14" rx="1.2"/></svg>',
  next: '<svg viewBox="0 0 24 24" fill="currentColor"><rect x="16.6" y="5" width="2.4" height="14" rx="1.2"/><path d="M6 5.6v12.8c0 .8.9 1.3 1.6.9l9-6.4a1.1 1.1 0 0 0 0-1.8l-9-6.4C6.9 4.3 6 4.8 6 5.6Z"/></svg>',
  back10: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="M3 12a9 9 0 1 0 9-9 9.75 9.75 0 0 0-6.74 2.74L3 8"/><path d="M3 3v5h5"/><text x="12" y="15" text-anchor="middle" font-size="7.6" font-weight="700" font-family="-apple-system,sans-serif" fill="currentColor" stroke="none">10</text></svg>',
  forward10: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="M21 12a9 9 0 1 1-9-9 9.75 9.75 0 0 1 6.74 2.74L21 8"/><path d="M21 3v5h-5"/><text x="12" y="15" text-anchor="middle" font-size="7.6" font-weight="700" font-family="-apple-system,sans-serif" fill="currentColor" stroke="none">10</text></svg>',
  fullscreen: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><path d="M9 4H4v5M15 4h5v5M9 20H4v-5M15 20h5v-5"/></svg>',
  download: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M12 4v11m0 0 4.5-4.5M12 15l-4.5-4.5"/><path d="M4.5 19.5h15"/></svg>',
  trash: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><path d="M4.5 7h15M9.5 7V4.8c0-.4.3-.8.8-.8h3.4c.5 0 .8.4.8.8V7"/><path d="M6.5 7l.8 12.2c0 .4.4.8.8.8h7.8c.4 0 .8-.4.8-.8L17.5 7"/><path d="M10 11v5M14 11v5"/></svg>',
  close: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><path d="m6 6 12 12M18 6 6 18"/></svg>',
  left: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><path d="m14.5 5-7 7 7 7"/></svg>',
  right: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round"><path d="m9.5 5 7 7-7 7"/></svg>',
  refresh: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round"><path d="M20 11.5A8 8 0 1 0 18.4 16"/><path d="M20 4.5v7h-7"/></svg>',
  lock: '<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8"><rect x="4.5" y="10" width="15" height="10.5" rx="2.5"/><path d="M8 10V7.5a4 4 0 0 1 8 0V10"/></svg>'
};

const KIND_ICON = {
  folder: 'folder', image: 'image', video: 'video', audio: 'audio',
  pdf: 'pdf', archive: 'archive', text: 'text', file: 'file'
};

const app = document.getElementById('app');
const footer = document.getElementById('page-footer');
const toastEl = document.getElementById('toast');
const lightbox = document.getElementById('lightbox');
const player = document.getElementById('player');
const modal = document.getElementById('modal');

const state = {
  code: '',
  view: 'home',
  items: [],
  shareFolder: null,
  shareEntries: [],
  item: null,
  path: '',
  entries: [],
  images: [],
  media: [],
  imageIndex: 0,
  mediaIndex: 0,
  lockVisible: false,
  toastTimer: null,
  itemCodes: {},
  canUpload: false,
  expiryTimer: null,
  sharedText: { content: '', updatedAt: null },
  textEditing: false,
  textDraft: ''
};

const playerState = {
  hideTimer: null,
  longPressTimer: null,
  longPressed: false,
  // The scrubber only previews while the finger is down; the actual seek is
  // committed once on release. Seeking on every `input` opened a new Range
  // request per pixel and made the thumb feel stuck.
  seeking: false,
  seekRatio: 0
};

// ---------- basics ----------

function h(tag, cls, text) {
  const node = document.createElement(tag);
  if (cls) node.className = cls;
  if (text !== undefined && text !== null) node.textContent = text;
  return node;
}

function setIcon(button, name) {
  button.innerHTML = ICONS[name] || ICONS.file;
}

function toast(message) {
  toastEl.textContent = message;
  toastEl.classList.add('show');
  clearTimeout(state.toastTimer);
  state.toastTimer = setTimeout(() => toastEl.classList.remove('show'), 2400);
}

function sizeText(bytes) {
  if (bytes === null || bytes === undefined || bytes <= 0) return '';
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  let value = bytes;
  let index = 0;
  while (value >= 1024 && index < units.length - 1) { value /= 1024; index++; }
  return (index === 0 ? value : value.toFixed(value >= 10 ? 0 : 1)) + ' ' + units[index];
}

function dateText(seconds) {
  if (!seconds) return '';
  const d = new Date(seconds * 1000);
  const pad = n => String(n).padStart(2, '0');
  return pad(d.getMonth() + 1) + '-' + pad(d.getDate()) + ' ' + pad(d.getHours()) + ':' + pad(d.getMinutes());
}

function fmtTime(seconds) {
  if (!isFinite(seconds) || seconds < 0) seconds = 0;
  const total = Math.floor(seconds);
  const hrs = Math.floor(total / 3600);
  const mins = Math.floor((total % 3600) / 60);
  const secs = total % 60;
  const pad = n => String(n).padStart(2, '0');
  return hrs > 0 ? hrs + ':' + pad(mins) + ':' + pad(secs) : mins + ':' + pad(secs);
}

function apiURL(path, itemId, overrideIC) {
  let url = path + (path.includes('?') ? '&' : '?') + 'c=' + encodeURIComponent(state.code);
  const ic = overrideIC || (itemId && state.itemCodes[itemId]);
  if (ic) url += '&ic=' + encodeURIComponent(ic);
  return url;
}

function fileURL(id, path, download, version) {
  let url = '/api/file?c=' + encodeURIComponent(state.code)
    + '&id=' + encodeURIComponent(id)
    + '&path=' + encodeURIComponent(path)
    + (version ? '&v=' + Math.round(version) : '')
    + (download ? '&dl=1' : '');
  if (state.itemCodes[id]) url += '&ic=' + encodeURIComponent(state.itemCodes[id]);
  return url;
}

async function api(path, options, itemId, overrideIC) {
  // Safari reuses a cached GET for the same URL; a refresh after files
  // changed then looked like a no-op. `cache: 'no-store'` alone is not
  // reliable on iOS Safari, so GETs also carry a unique query parameter.
  const method = (options && options.method) || 'GET';
  let url = apiURL(path, itemId, overrideIC);
  if (method === 'GET') url += (url.includes('?') ? '&' : '?') + '_=' + Date.now();
  const res = await fetch(url, Object.assign({ cache: 'no-store' }, options || {}));
  let data = null;
  try { data = await res.json(); } catch (e) { /* empty body */ }
  if (res.status === 401) {
    if (!state.lockVisible) showLock('访问码不正确');
    throw new Error('unauthorized');
  }
  if (res.status === 403 && data && data.codeRequired) {
    if (itemId) {
      delete state.itemCodes[itemId];
      saveItemCodes();
    }
    const error = new Error(data.error || '该共享需要访问密码');
    error.codeRequired = true;
    error.itemId = itemId || null;
    throw error;
  }
  if (res.status === 410 && itemId) markItemExpired(itemId, data && data.error);
  if (!res.ok) {
    const error = new Error((data && data.error) || ('请求失败（' + res.status + '）'));
    error.status = res.status;
    throw error;
  }
  return data;
}

/** Marks an item expired locally as soon as any request answers 410. */
function markItemExpired(itemId, reason) {
  const item = state.items.find(entry => entry.id === itemId);
  if (item && !item.expired) {
    item.expired = true;
    item.available = false;
    item.reason = reason || '已过期';
  }
  if (state.item && state.item.id === itemId) {
    state.item.expired = true;
    state.item.available = false;
    state.item.reason = reason || '已过期';
  }
}

/** Shared 410 handling for per-item access checks, before openItem's list
 *  request would otherwise be the first place to notice the expiry. */
function handleExpiredItem(item, error) {
  const reason = (error && error.message) || '该共享已过期';
  markItemExpired(item.id, reason);
  toast(reason);
  if (state.view === 'folder' && state.item && state.item.id === item.id) {
    openItemExpiredToHome();
  } else if (state.view === 'home') {
    renderHome();
  }
  return false;
}

function download(id, path, version) {
  const a = document.createElement('a');
  a.href = fileURL(id, path, true, version);
  a.download = path.split('/').pop() || 'file';
  document.body.appendChild(a);
  a.click();
  a.remove();
}

function zipURL(id, path) {
  let url = '/api/zip?c=' + encodeURIComponent(state.code)
    + '&id=' + encodeURIComponent(id)
    + '&path=' + encodeURIComponent(path || '');
  if (state.itemCodes[id]) url += '&ic=' + encodeURIComponent(state.itemCodes[id]);
  return url;
}

function downloadZip(id, path, name) {
  const a = document.createElement('a');
  a.href = zipURL(id, path);
  const segments = (path || '').split('/').filter(Boolean);
  const base = segments.length ? segments[segments.length - 1] : (name || 'archive');
  a.download = base + '.zip';
  document.body.appendChild(a);
  a.click();
  a.remove();
}

// ---------- per-item access code ----------

function saveItemCodes() {
  try { sessionStorage.setItem('jjshare.itemCodes', JSON.stringify(state.itemCodes)); }
  catch (e) { /* storage may be unavailable in private mode */ }
}

function loadItemCodes() {
  try {
    const raw = sessionStorage.getItem('jjshare.itemCodes');
    const parsed = raw ? JSON.parse(raw) : {};
    state.itemCodes = (parsed && typeof parsed === 'object') ? parsed : {};
  } catch (e) {
    state.itemCodes = {};
  }
}

function promptItemCode(item, message) {
  return new Promise(resolve => {
    const box = document.getElementById('code-modal');
    const input = document.getElementById('code-modal-input');
    const error = document.getElementById('code-modal-error');
    const cancel = document.getElementById('code-modal-cancel');
    const confirm = document.getElementById('code-modal-confirm');
    document.getElementById('code-modal-title').textContent = '输入访问密码';
    document.getElementById('code-modal-text').textContent =
      '「' + item.name + '」设置了单独的访问密码，请输入后继续。';
    input.value = '';
    error.textContent = message || '';
    box.classList.remove('hidden');
    document.body.classList.add('locked');
    setTimeout(() => input.focus(), 60);
    let settled = false;
    const cleanup = () => {
      box.classList.add('hidden');
      document.body.classList.remove('locked');
      input.removeEventListener('keydown', onKey);
      cancel.removeEventListener('click', onCancel);
      confirm.removeEventListener('click', onSubmit);
      box.removeEventListener('click', onBackdrop);
    };
    const finish = value => {
      if (settled) return;
      settled = true;
      cleanup();
      resolve(value);
    };
    const onCancel = () => finish(null);
    const onBackdrop = event => { if (event.target === box) finish(null); };
    const onSubmit = () => {
      const value = input.value.trim().toUpperCase();
      if (!value) { error.textContent = '请输入访问密码'; input.focus(); return; }
      finish(value);
    };
    const onKey = event => {
      if (event.key === 'Enter') { event.preventDefault(); onSubmit(); }
      if (event.key === 'Escape') { event.preventDefault(); onCancel(); }
    };
    input.addEventListener('keydown', onKey);
    cancel.addEventListener('click', onCancel);
    confirm.addEventListener('click', onSubmit);
    box.addEventListener('click', onBackdrop);
  });
}

async function ensureItemAccess(item) {
  if (!item.hasCode) return true;
  let message = '';
  if (state.itemCodes[item.id]) {
    // The cached password came from sessionStorage and may belong to an
    // earlier password (or another device): validate it before trusting it.
    try {
      await api('/api/unlock?id=' + encodeURIComponent(item.id),
                undefined, null, state.itemCodes[item.id]);
      return true;
    } catch (e) {
      if (e.message === 'unauthorized') return false;
      if (e.status === 410) return handleExpiredItem(item, e);
      if (!e.codeRequired) { toast(e.message); return false; }
      delete state.itemCodes[item.id];
      saveItemCodes();
      message = '访问密码已变更，请重新输入';
    }
  }
  while (true) {
    const code = await promptItemCode(item, message);
    if (code === null) return false;
    try {
      await api('/api/unlock?id=' + encodeURIComponent(item.id),
                undefined, null, code);
      state.itemCodes[item.id] = code;
      saveItemCodes();
      return true;
    } catch (e) {
      if (e.codeRequired) { message = '访问密码不正确，请重新输入'; continue; }
      if (e.message === 'unauthorized') return false;
      if (e.status === 410) return handleExpiredItem(item, e);
      toast(e.message);
      return false;
    }
  }
}

// ---------- guest upload ----------

async function uploadOne(file, path) {
  return new Promise((resolve, reject) => {
    const xhr = new XMLHttpRequest();
    const url = apiURL('/api/upload?name=' + encodeURIComponent(file.name)
      + '&path=' + encodeURIComponent(path || ''));
    xhr.open('POST', url, true);
    xhr.setRequestHeader('Content-Type', 'application/octet-stream');
    xhr.upload.onprogress = event => {
      if (!event.lengthComputable) return;
      const pct = Math.round(event.loaded / event.total * 100);
      toast('正在上传 ' + file.name + ' · ' + pct + '%');
    };
    xhr.onload = () => {
      let data = null;
      try { data = JSON.parse(xhr.responseText); } catch (e) { /* ignore */ }
      if (xhr.status >= 200 && xhr.status < 300) { resolve(data || { ok: true }); return; }
      if (xhr.status === 401) {
        showLock('访问码不正确');
        reject(new Error('unauthorized'));
        return;
      }
      reject(new Error((data && data.error) || ('上传失败（' + xhr.status + '）')));
    };
    xhr.onerror = () => reject(new Error('网络错误，上传中断'));
    xhr.onabort = () => reject(new Error('上传已取消'));
    xhr.send(file);
  });
}

async function uploadFiles(files, path, afterUpload) {
  for (const file of files) {
    try {
      const result = await uploadOne(file, path);
      toast('已上传 ' + ((result && result.name) || file.name));
    } catch (e) {
      if (e.message !== 'unauthorized') toast('上传失败：' + e.message);
      return;
    }
  }
  if (afterUpload) afterUpload();
}

function createUploadControl(path, afterUpload) {
  const button = h('button', 'open-btn', '上传文件');
  const input = document.createElement('input');
  input.type = 'file';
  input.multiple = true;
  input.hidden = true;
  input.addEventListener('change', () => {
    const files = Array.from(input.files || []);
    input.value = '';
    if (!files.length) return;
    uploadFiles(files, path, afterUpload);
  });
  button.addEventListener('click', () => input.click());
  return [button, input];
}

// ---------- access code ----------

function readCode() {
  const url = new URL(location.href);
  const fromURL = url.searchParams.get('c');
  if (fromURL) {
    sessionStorage.setItem('jjshare.code', fromURL);
    url.searchParams.delete('c');
    history.replaceState(null, '', url.pathname + (url.search || '') + url.hash);
    return fromURL;
  }
  return sessionStorage.getItem('jjshare.code') || '';
}

function showLock(message) {
  if (state.lockVisible && document.querySelector('.lock-card')) {
    const err = document.querySelector('.lock-error');
    if (err && message) err.textContent = message;
    return;
  }
  closeOverlays();
  state.lockVisible = true;
  resetPreviewObserver();
  app.replaceChildren();
  footer.hidden = true;

  const wrap = h('div', 'lock');
  const card = h('div', 'lock-card');
  const brand = h('div', 'brand');
  const mark = h('div', 'brand-mark', 'J');
  const brandText = h('div');
  brandText.appendChild(h('div', 'brand-title', 'JJType 共享'));
  brandText.appendChild(h('div', 'brand-sub', '同一局域网内安全访问'));
  brand.append(mark, brandText);

  const title = h('h1', 'lock-title', '输入访问码');
  const sub = h('p', 'lock-sub', '访问码显示在共享者的 JJType 设置里；扫描二维码打开时无需手动输入。');
  const input = h('input', 'code-input');
  input.maxLength = 8;
  input.autocapitalize = 'characters';
  input.autocomplete = 'off';
  input.placeholder = '••••••';
  const button = h('button', 'primary', '进入');
  const error = h('div', 'lock-error', message || '');
  card.append(brand, title, sub, input, button, error);
  wrap.appendChild(card);
  app.appendChild(wrap);

  async function submit() {
    const value = input.value.trim().toUpperCase();
    if (!value) { input.focus(); return; }
    state.code = value;
    button.disabled = true;
    error.textContent = '';
    try {
      await api('/api/items');
      sessionStorage.setItem('jjshare.code', value);
      state.lockVisible = false;
      await loadHome();
    } catch (e) {
      if (e.message !== 'unauthorized') error.textContent = e.message;
    } finally {
      button.disabled = false;
    }
  }
  button.addEventListener('click', submit);
  input.addEventListener('keydown', e => { if (e.key === 'Enter') submit(); });
  setTimeout(() => input.focus(), 60);
}

// ---------- shell ----------

function topbar(subtitle, showBack) {
  const bar = h('div', 'topbar');
  const inner = h('div', 'topbar-inner');
  if (showBack) {
    const back = h('button', 'back-btn');
    back.innerHTML = ICONS.left;
    back.appendChild(h('span', '', '返回'));
    back.addEventListener('click', () => {
      // Walk the browser history so the iPhone back gesture, Safari's back
      // button and this control all agree on where "back" is.
      if (history.state && history.state.view === 'folder') {
        history.back();
        return;
      }
      const segments = state.path.split('/').filter(Boolean);
      if (segments.length <= 1) openItem(state.item.id, '', true);
      else openItem(state.item.id, segments.slice(0, -1).join('/'), true);
    });
    inner.appendChild(back);
  } else {
    const brand = h('div', 'brand');
    const mark = h('div', 'brand-mark', 'J');
    const text = h('div');
    text.appendChild(h('div', 'brand-title', '局域网共享'));
    text.appendChild(h('div', 'brand-sub', subtitle || '来自 JJType'));
    brand.append(mark, text);
    inner.appendChild(brand);
  }
  inner.appendChild(h('div', 'spacer'));
  const refresh = h('button', 'icon-btn');
  setIcon(refresh, 'refresh');
  refresh.title = '刷新';
  refresh.addEventListener('click', () => {
    if (state.view === 'folder' && state.item) openItem(state.item.id, state.path, false);
    else loadHome(false);
  });
  inner.appendChild(refresh);
  bar.appendChild(inner);
  return bar;
}

function footerNote() {
  footer.hidden = false;
  return footer;
}

function showLoading(label) {
  resetPreviewObserver();
  app.replaceChildren(topbar('', false));
  const box = h('div', 'loading');
  box.appendChild(h('div', 'spinner'));
  box.appendChild(h('span', '', label || '加载中…'));
  app.appendChild(box);
}

// ---------- expiry watcher ----------

/** Schedules a silent reload at the nearest upcoming share expiry so an
 *  expired card turns into 已过期 on its own without a manual refresh. */
function scheduleExpiryWatch() {
  clearTimeout(state.expiryTimer);
  state.expiryTimer = null;
  const now = Date.now();
  let nearest = null;
  for (const item of state.items) {
    if (!item.expiresAt || item.expired) continue;
    const when = item.expiresAt * 1000;
    if (when > now && (nearest === null || when < nearest)) nearest = when;
  }
  if (nearest === null) return;
  // Cap below setTimeout's 32-bit limit; the next tick simply reschedules.
  const delay = Math.max(0, Math.min(nearest - now + 400, 2147483647));
  state.expiryTimer = setTimeout(handleExpiryTick, delay);
}

async function handleExpiryTick() {
  state.expiryTimer = null;
  if (!state.code) return;
  try {
    const data = await api('/api/items');
    state.items = (data.items || []).filter(item => !item.missing);
    state.canUpload = Boolean(data.canUpload);
    if (data.text) state.sharedText = data.text;
    state.shareFolder = state.items.find(item => item.isShareFolder) || null;
    if (state.item) {
      const updated = state.items.find(item => item.id === state.item.id);
      if (updated) state.item = updated;
    }
    if (state.view === 'folder') {
      if (state.item && state.item.expired) {
        toast('该共享已过期');
        openItemExpiredToHome();
        return;
      }
      scheduleExpiryWatch();
      return;
    }
    if (state.view === 'home') renderHome();
    else scheduleExpiryWatch();
  } catch (e) {
    if (e.message !== 'unauthorized') scheduleExpiryWatch();
  }
}

function openItemExpiredToHome() {
  state.textEditing = false;
  state.textDraft = '';
  loadHome(false);
}

// ---------- home ----------

async function loadHome(pushHistory = false) {
  showLoading();
  state.view = 'home';
  state.textEditing = false;
  state.textDraft = '';
  try {
    const data = await api('/api/items');
    // A shared file that no longer exists simply disappears: a dead card
    // with a reason is noise. Locked vaults are NOT missing and stay listed.
    state.items = (data.items || []).filter(item => !item.missing);
    state.canUpload = Boolean(data.canUpload);
    state.sharedText = data.text || { content: '', updatedAt: null };
    state.item = null;
    state.path = '';
    state.entries = [];
    state.shareFolder = state.items.find(item => item.isShareFolder) || null;
    state.shareEntries = [];
    if (state.shareFolder && state.shareFolder.available) {
      // The share location is live: list it on the home page so files the
      // owner drops into that folder show up without opening anything.
      try {
        const listing = await api('/api/list?id='
          + encodeURIComponent(state.shareFolder.id) + '&path=');
        state.shareEntries = listing.entries || [];
      } catch (e) {
        if (e.message === 'unauthorized') return;
      }
    }
    renderHome();
    if (pushHistory) history.pushState({ view: 'home' }, '');
    else if (!history.state) history.replaceState({ view: 'home' }, '');
  } catch (e) {
    if (e.message === 'unauthorized') return;
    showError(e.message);
  }
}

function textShareSection() {
  const section = h('div', 'section');
  const head = h('div', 'section-head');
  head.appendChild(h('h2', '', '文字共享'));
  const meta = state.sharedText.updatedAt
    ? '更新于 ' + dateText(state.sharedText.updatedAt)
    : '所有设备可读写';
  head.appendChild(h('span', 'muted', meta));
  const actions = h('div', 'head-actions');
  if (!state.textEditing) {
    const edit = h('button', 'open-btn', state.sharedText.content ? '编辑' : '写入');
    edit.addEventListener('click', () => {
      state.textEditing = true;
      state.textDraft = state.sharedText.content || '';
      renderHome();
    });
    actions.appendChild(edit);
    if (state.sharedText.content) {
      const clear = h('button', 'open-btn', '清空');
      clear.addEventListener('click', async () => {
        const ok = await confirmDialog('清空共享文字？',
          '文字内容会被清空，所有打开共享页面的设备都将看不到原来的内容。', '清空');
        if (!ok) return;
        try {
          const data = await api('/api/text', { method: 'DELETE' });
          state.sharedText = {
            content: (data && data.content) || '',
            updatedAt: (data && data.updatedAt) || null
          };
          state.textEditing = false;
          state.textDraft = '';
          toast('已清空共享文字');
          renderHome();
        } catch (e) {
          if (e.message !== 'unauthorized') toast('清空失败：' + e.message);
        }
      });
      actions.appendChild(clear);
    }
  }
  head.appendChild(actions);
  section.appendChild(head);
  if (state.textEditing) {
    const editor = document.createElement('textarea');
    editor.className = 'text-editor';
    editor.placeholder = '输入要共享的文字…';
    editor.value = state.textDraft || '';
    editor.addEventListener('input', () => { state.textDraft = editor.value; });
    const row = h('div', 'text-actions');
    const save = h('button', 'primary', '保存');
    save.addEventListener('click', async () => {
      save.disabled = true;
      try {
        const data = await api('/api/text', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ content: editor.value })
        });
        state.sharedText = {
          content: (data && data.content) || '',
          updatedAt: (data && data.updatedAt) || null
        };
        state.textEditing = false;
        state.textDraft = '';
        toast(state.sharedText.content ? '已保存共享文字' : '已清空共享文字');
        renderHome();
      } catch (e) {
        save.disabled = false;
        if (e.message !== 'unauthorized') toast('保存失败：' + e.message);
      }
    });
    const cancel = h('button', 'tool-btn', '取消');
    cancel.addEventListener('click', () => {
      state.textEditing = false;
      state.textDraft = '';
      renderHome();
    });
    row.append(save, cancel);
    section.append(editor, row);
  } else {
    const content = h('div', 'text-content' + (state.sharedText.content ? '' : ' empty'));
    content.textContent = state.sharedText.content || '暂无文字内容';
    section.appendChild(content);
  }
  return section;
}

function renderHome() {
  closeOverlays();
  state.lockVisible = false;
  resetPreviewObserver();
  app.replaceChildren();
  app.appendChild(topbar('当前局域网'));
  const share = state.shareFolder;
  const folderShown = Boolean(share && share.available);
  const listed = state.items.filter(item => !(folderShown && item.id === share.id));
  const total = (folderShown ? state.shareEntries.length : 0) + listed.length + 1;
  const hero = h('div', 'hero');
  hero.appendChild(h('h1', '', '共享内容'));
  hero.appendChild(h('p', '', total + ' 项 · 同一局域网内可访问'));
  app.appendChild(hero);
  app.appendChild(textShareSection());

  if (folderShown) {
    const section = h('div', 'section');
    const head = h('div', 'section-head');
    head.appendChild(h('h2', '', share.name || '共享文件夹'));
    head.appendChild(h('span', 'muted', state.shareEntries.length + ' 项 · 实时同步'));
    const actions = h('div', 'head-actions');
    if (state.canUpload) {
      const controls = createUploadControl('', () => loadHome(false));
      actions.append(controls[0], controls[1]);
    }
    const open = h('button', 'open-btn', '打开文件夹');
    open.addEventListener('click', async () => {
      if (!(await ensureItemAccess(share))) return;
      openItem(share.id, '');
    });
    actions.appendChild(open);
    head.appendChild(actions);
    section.appendChild(head);
    if (state.shareEntries.length) {
      const grid = h('div', 'grid');
      for (const entry of state.shareEntries) {
        grid.appendChild(fileCard(entry, share, state.shareEntries));
      }
      section.appendChild(grid);
    } else {
      section.appendChild(h('div', 'section-empty',
        '这个文件夹还是空的：往共享位置里放入文件后，点右上角刷新即可看到'));
    }
    app.appendChild(section);
  }

  if (listed.length) {
    if (folderShown) {
      const head = h('div', 'section-head');
      head.appendChild(h('h2', '', '其他共享'));
      head.appendChild(h('span', 'muted', listed.length + ' 项'));
      const section = h('div', 'section');
      section.appendChild(head);
      const grid = h('div', 'grid');
      for (const item of listed) grid.appendChild(itemCard(item));
      section.appendChild(grid);
      app.appendChild(section);
    } else {
      const section = h('div', 'section');
      const head = h('div', 'section-head');
      head.appendChild(h('h2', '', '共享文件'));
      head.appendChild(h('span', 'muted', listed.length + ' 项'));
      section.appendChild(head);
      const grid = h('div', 'grid');
      for (const item of listed) grid.appendChild(itemCard(item));
      section.appendChild(grid);
      app.appendChild(section);
    }
  }
  scheduleExpiryWatch();
  footerNote();
}

function itemCard(item) {
  const card = h('div', 'card' + (item.available ? '' : ' disabled'));
  card.setAttribute('role', 'button');
  card.tabIndex = 0;
  const thumb = h('div', 'thumb ' + (item.isFolder ? 't-folder' : 't-file'));
  thumb.innerHTML = item.isFolder ? ICONS.folder : ICONS.file;
  const body = h('div', 'card-body');
  body.appendChild(h('div', 'card-name', item.name));
  const meta = h('div', 'card-meta');
  if (item.isShareFolder) {
    meta.appendChild(h('span', 'chip chip-folder', '共享文件夹'));
  } else {
    meta.appendChild(h('span', 'chip ' + (item.mode === 'copy' ? 'chip-copy' : 'chip-link'),
                       item.mode === 'copy' ? '复制' : '链接'));
  }
  if (item.hasCode) meta.appendChild(h('span', 'chip chip-lock', '需密码'));
  if (item.expired) meta.appendChild(h('span', 'chip chip-expired', '已过期'));
  const size = sizeText(item.size);
  if (size) meta.appendChild(h('span', '', size));
  if (item.expiresAt && !item.expired) {
    meta.appendChild(h('span', '', '有效至 ' + dateText(item.expiresAt)));
  }
  body.appendChild(meta);
  if (!item.available) body.appendChild(h('div', 'warn', item.reason || '暂时不可用'));
  card.append(thumb, body);
  if (item.isFolder && item.available) {
    const actions = h('div', 'card-actions');
    const zip = h('button', 'mini-btn');
    setIcon(zip, 'archive');
    zip.title = '打包下载 ZIP';
    zip.addEventListener('click', async event => {
      event.stopPropagation();
      if (!(await ensureItemAccess(item))) return;
      downloadZip(item.id, '', item.name);
    });
    actions.appendChild(zip);
    card.appendChild(actions);
  }
  card.addEventListener('click', async () => {
    if (!item.available) { toast(item.reason || '暂时不可用'); return; }
    if (!(await ensureItemAccess(item))) return;
    if (item.isFolder) openItem(item.id, '');
    else openSingleFile(item);
  });
  card.addEventListener('keydown', event => {
    if (event.key === 'Enter' || event.key === ' ') {
      event.preventDefault();
      card.click();
    }
  });
  return card;
}

/** A shared root that is a single FILE is shown as a listing-less card; open
 *  it directly in the matching viewer (image/video/audio) or download. */
function openSingleFile(item) {
  const fake = {
    name: item.name,
    path: '',
    isFolder: false,
    kind: kindFromName(item.name),
    size: item.size,
    // Single-file roots have no listing timestamp; a per-open stamp still
    // keeps Safari from showing a stale cached copy.
    modified: Math.floor(Date.now() / 1000)
  };
  // A single-file share is a ROOT: its entry lives at path "" and the server
  // never allows deleting a root, so hide the delete affordances.
  state.item = Object.assign({}, item, { deletable: false });
  state.path = '';
  state.entries = [fake];
  state.images = fake.kind === 'image' ? [fake] : [];
  state.media = (fake.kind === 'video' || fake.kind === 'audio') ? [fake] : [];
  if (fake.kind === 'image') openLightbox(0);
  else if (fake.kind === 'video' || fake.kind === 'audio') openPlayer(0);
  else download(item.id, fake.path);
}

function kindFromName(name) {
  const ext = (name.split('.').pop() || '').toLowerCase();
  if (['jpg','jpeg','png','gif','webp','heic','heif','bmp','tif','tiff','avif'].includes(ext)) return 'image';
  if (['mp4','m4v','mov','webm','mkv','avi','mpeg','mpg','3gp'].includes(ext)) return 'video';
  if (['mp3','m4a','aac','wav','aif','aiff','flac','ogg','opus'].includes(ext)) return 'audio';
  if (ext === 'pdf') return 'pdf';
  if (['txt','md','log','json','xml','csv','html'].includes(ext)) return 'text';
  if (['zip','rar','7z','tar','gz'].includes(ext)) return 'archive';
  return 'file';
}

// ---------- browser ----------

async function openItem(id, path, pushHistory = true, retried = false) {
  closeOverlays();
  const item = state.items.find(entry => entry.id === id);
  if (!item) return;
  if (!(await ensureItemAccess(item))) {
    if (retried) showError('需要访问密码才能打开该共享');
    return;
  }
  state.item = item;
  state.path = path || '';
  showLoading();
  try {
    const data = await api('/api/list?id=' + encodeURIComponent(id)
      + '&path=' + encodeURIComponent(path || ''), undefined, id);
    state.entries = data.entries || [];
    state.path = data.path || '';
    state.images = state.entries.filter(entry => entry.kind === 'image' && !entry.isFolder);
    state.media = state.entries.filter(entry => (entry.kind === 'video' || entry.kind === 'audio') && !entry.isFolder);
    state.view = 'folder';
    renderBrowser();
    if (pushHistory) {
      history.pushState({ view: 'folder', id: id, path: state.path }, '');
    } else if (!history.state || history.state.view !== 'folder') {
      history.replaceState({ view: 'folder', id: id, path: state.path }, '');
    }
  } catch (e) {
    if (e.message === 'unauthorized') return;
    if (e.codeRequired) {
      if (!retried) { openItem(id, path, pushHistory, true); return; }
      showError(e.message);
      return;
    }
    if (e.status === 410) {
      toast(e.message || '该共享已过期');
      openItemExpiredToHome();
      return;
    }
    if (path) { openItem(id, '', false); return; }
    showError(e.message);
  }
}

function renderBrowser() {
  resetPreviewObserver();
  app.replaceChildren();
  app.appendChild(topbar('文件夹浏览', true));
  const crumbs = h('div', 'crumbs');
  const rootCrumb = h('button', 'crumb', state.item.name);
  rootCrumb.addEventListener('click', () => openItem(state.item.id, ''));
  crumbs.appendChild(rootCrumb);
  const segments = state.path.split('/').filter(Boolean);
  let accumulated = '';
  segments.forEach((segment, index) => {
    accumulated = accumulated ? accumulated + '/' + segment : segment;
    const acc = accumulated;
    crumbs.appendChild(h('span', 'sep', '/'));
    const isLast = index === segments.length - 1;
    const crumb = h('button', 'crumb' + (isLast ? ' current' : ''), segment);
    if (!isLast) crumb.addEventListener('click', () => openItem(state.item.id, acc));
    crumbs.appendChild(crumb);
  });
  app.appendChild(crumbs);

  const toolbar = h('div', 'toolbar');
  const isShareFolder = state.shareFolder && state.item.id === state.shareFolder.id;
  if (state.canUpload && isShareFolder) {
    const controls = createUploadControl(state.path,
      () => openItem(state.item.id, state.path, false));
    const uploadBtn = controls[0];
    uploadBtn.className = 'tool-btn';
    toolbar.append(uploadBtn, controls[1]);
  }
  if (state.item.isFolder) {
    const zipBtn = h('button', 'tool-btn', '打包下载 ZIP');
    zipBtn.addEventListener('click', async () => {
      if (!(await ensureItemAccess(state.item))) return;
      const segments = state.path.split('/').filter(Boolean);
      const name = segments.length ? segments[segments.length - 1] : state.item.name;
      downloadZip(state.item.id, state.path, name);
    });
    toolbar.appendChild(zipBtn);
  }
  if (toolbar.childElementCount) app.appendChild(toolbar);

  if (!state.entries.length) {
    const empty = h('div', 'empty');
    empty.innerHTML = ICONS.folder;
    empty.appendChild(h('div', '', '这个文件夹是空的'));
    app.appendChild(empty);
    footerNote();
    return;
  }
  const grid = h('div', 'grid');
  for (const entry of state.entries) grid.appendChild(fileCard(entry, state.item, state.entries));
  app.appendChild(grid);
  footerNote();
}

/** Opens a listing entry in the right viewer. `owner` is the shared root the
 *  entry belongs to (a folder card in the browser, or the share folder on the
 *  home page); `entries` is the surrounding list, used for media playlists. */
function activateEntry(owner, entries, entry) {
  if (entry.isFolder) { openItem(owner.id, entry.path); return; }
  if (entry.kind === 'image') {
    // Keep state.path: a delete or refresh after closing the viewer must
    // return to the folder the entry came from, not the shared root.
    state.item = owner;
    state.images = entries.filter(e => e.kind === 'image' && !e.isFolder);
    openLightbox(state.images.indexOf(entry));
    return;
  }
  if (entry.kind === 'video' || entry.kind === 'audio') {
    state.item = owner;
    state.media = entries.filter(e => (e.kind === 'video' || e.kind === 'audio') && !e.isFolder);
    openPlayer(state.media.indexOf(entry));
    return;
  }
  download(owner.id, entry.path, entry.modified);
}

// Video poster frames are requested only as a card nears the viewport, and
// are unloaded while the player overlay is open: eager previews for every
// large video in a folder burst Range requests at once and starved playback
// on Wi-Fi.
let previewObserver = null;
// True while the full-screen media player is up: card previews must not
// start loading over the video that is currently streaming.
let previewsSuspended = false;

function loadPreview(preview) {
  if (previewsSuspended) return;
  if (preview.getAttribute('src')) return;
  if (preview.dataset.src) preview.src = preview.dataset.src;
  if (previewObserver) previewObserver.unobserve(preview);
}

function observePreview(preview) {
  if (!('IntersectionObserver' in window)) { loadPreview(preview); return; }
  if (!previewObserver) {
    previewObserver = new IntersectionObserver(entries => {
      for (const entry of entries) {
        if (!entry.isIntersecting) continue;
        if (previewsSuspended) continue;
        previewObserver.unobserve(entry.target);
        loadPreview(entry.target);
      }
    }, { rootMargin: '240px' });
  }
  previewObserver.observe(preview);
}

function resetPreviewObserver() {
  if (previewObserver) {
    previewObserver.disconnect();
    previewObserver = null;
  }
}

function unloadPreviews() {
  document.querySelectorAll('.thumb video').forEach(preview => {
    preview.pause();
    preview.removeAttribute('src');
    preview.load();
    preview.classList.remove('ready');
    // Previews loaded before were unobserved; watch them again so they
    // reload when scrolled back into view after the player closes.
    observePreview(preview);
  });
}

function restoreVisiblePreviews() {
  if (previewsSuspended) return;
  const height = window.innerHeight || 0;
  const lazy = 'IntersectionObserver' in window;
  document.querySelectorAll('.thumb video').forEach(preview => {
    if (preview.getAttribute('src')) return;
    const rect = preview.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0) return;
    if (lazy && (rect.bottom < -240 || rect.top > height + 240)) return;
    loadPreview(preview);
  });
}

function fileCard(entry, owner, entries) {
  const item = owner || state.item;
  const card = h('div', 'card');
  const kind = entry.isFolder ? 'folder' : (entry.kind || 'file');
  const thumb = h('div', 'thumb t-' + kind);
  if (kind === 'image') {
    const img = document.createElement('img');
    img.loading = 'lazy';
    img.alt = '';
    img.src = fileURL(item.id, entry.path, false, entry.modified);
    img.addEventListener('error', () => { img.remove(); thumb.innerHTML = ICONS.image; });
    thumb.appendChild(img);
  } else if (kind === 'video') {
    // Seek a hair into the stream for a real poster frame (falls back to the
    // icon when the codec has no decodable frame on this device).
    thumb.innerHTML = ICONS.video;
    const preview = document.createElement('video');
    preview.muted = true;
    preview.playsInline = true;
    preview.preload = 'metadata';
    preview.dataset.src = fileURL(item.id, entry.path, false, entry.modified) + '#t=0.1';
    preview.addEventListener('loadeddata', () => preview.classList.add('ready'));
    thumb.appendChild(preview);
    observePreview(preview);
  } else {
    thumb.innerHTML = ICONS[KIND_ICON[kind] || 'file'];
  }
  const body = h('div', 'card-body');
  body.appendChild(h('div', 'card-name', entry.name));
  const meta = h('div', 'card-meta');
  if (!entry.isFolder) {
    const size = sizeText(entry.size);
    if (size) meta.appendChild(h('span', '', size));
    if (entry.kind === 'video' || entry.kind === 'audio') meta.appendChild(h('span', 'chip chip-link', '可播放'));
  }
  const date = dateText(entry.modified);
  if (date) meta.appendChild(h('span', '', date));
  body.appendChild(meta);
  card.append(thumb, body);

  const actions = h('div', 'card-actions');
  if (!entry.isFolder) {
    const dl = h('button', 'mini-btn');
    setIcon(dl, 'download');
    dl.title = '下载';
    dl.addEventListener('click', async e => {
      e.stopPropagation();
      if (!(await ensureItemAccess(item))) return;
      download(item.id, entry.path, entry.modified);
    });
    actions.appendChild(dl);
  } else {
    const zip = h('button', 'mini-btn');
    setIcon(zip, 'archive');
    zip.title = '打包下载 ZIP';
    zip.addEventListener('click', async e => {
      e.stopPropagation();
      if (!(await ensureItemAccess(item))) return;
      downloadZip(item.id, entry.path, entry.name);
    });
    actions.appendChild(zip);
  }
  if (item && item.deletable) {
    const del = h('button', 'mini-btn danger');
    setIcon(del, 'trash');
    del.title = '删除';
    del.addEventListener('click', e => { e.stopPropagation(); deleteEntry(entry, item); });
    actions.appendChild(del);
  }
  if (actions.childElementCount) card.appendChild(actions);

  card.addEventListener('click', async () => {
    if (!(await ensureItemAccess(item))) return;
    activateEntry(item, entries, entry);
  });
  return card;
}

// A target that vanished since the listing was drawn: no confirmation needed,
// pressing delete just makes it disappear. 400 is what the API answers for a
// path that no longer resolves to an existing file/folder.
async function entryExists(entry, owner) {
  const url = entry.isFolder
    ? apiURL('/api/list?id=' + encodeURIComponent(owner.id)
        + '&path=' + encodeURIComponent(entry.path), owner.id) + '&_=' + Date.now()
    : fileURL(owner.id, entry.path, false);
  try {
    const res = await fetch(url, { method: entry.isFolder ? 'GET' : 'HEAD',
                                   cache: 'no-store' });
    return res.status !== 400 && res.status !== 404 && res.status !== 410;
  } catch (e) {
    return true;
  }
}

async function deleteEntry(entry, owner) {
  const item = owner || state.item;
  const exists = await entryExists(entry, item);
  if (exists) {
    const ok = await confirmDialog('删除这个' + (entry.isFolder ? '文件夹' : '文件') + '？',
      '“' + entry.name + '”会从共享副本中删除并移入 JJType 的共享废纸篓，原文件不受影响。');
    if (!ok) return;
  }
  try {
    await api('/api/delete?id=' + encodeURIComponent(item.id)
      + '&path=' + encodeURIComponent(entry.path), { method: 'DELETE' }, item.id);
    toast(exists ? '已删除' : '文件已不存在');
    closeOverlays();
    if (state.view === 'folder' && state.item && state.item.id === item.id) {
      openItem(item.id, state.path, false);
    } else {
      loadHome(false);
    }
  } catch (e) {
    if (e.message !== 'unauthorized') toast(e.message);
  }
}

// ---------- image lightbox ----------

function openLightbox(index) {
  if (!state.images.length) return;
  state.imageIndex = Math.max(0, index);
  lightbox.classList.remove('hidden');
  document.body.classList.add('locked');
  renderLightbox();
}

function renderLightbox() {
  const entry = state.images[state.imageIndex];
  if (!entry) { closeOverlays(); return; }
  const img = document.getElementById('lb-img');
  img.src = fileURL(state.item.id, entry.path, false, entry.modified);
  document.getElementById('lb-title').textContent = entry.name;
  document.getElementById('lb-count').textContent =
    (state.imageIndex + 1) + ' / ' + state.images.length + ' · ' + sizeText(entry.size);
  document.getElementById('lb-prev').disabled = state.imageIndex <= 0;
  document.getElementById('lb-next').disabled = state.imageIndex >= state.images.length - 1;
  document.getElementById('lb-del').style.display = state.item.deletable ? '' : 'none';
}

function lightboxStep(delta) {
  const next = state.imageIndex + delta;
  if (next < 0 || next >= state.images.length) return;
  state.imageIndex = next;
  renderLightbox();
}

// ---------- media player ----------

function openPlayer(index) {
  if (!state.media.length) return;
  state.mediaIndex = Math.max(0, index);
  player.classList.remove('hidden');
  document.body.classList.add('locked');
  previewsSuspended = true;
  unloadPreviews();
  loadMedia();
}

function loadMedia() {
  const video = document.getElementById('player-video');
  const entry = state.media[state.mediaIndex];
  if (!entry) { closeOverlays(); return; }
  const isAudio = entry.kind === 'audio';
  video.pause();
  video.removeAttribute('src');
  video.load();
  video.playbackRate = 1;
  document.getElementById('speed-chip').classList.add('hidden');
  video.src = fileURL(state.item.id, entry.path, false, entry.modified);
  // Show the spinner immediately: on a phone the first Range round-trip is
  // visible, and a silent black frame read as "the player is broken".
  setBuffering(true);
  video.classList.toggle('hidden', isAudio);
  document.getElementById('audio-cover').classList.toggle('hidden', !isAudio);
  document.getElementById('player-back').classList.toggle('hidden', isAudio);
  document.getElementById('player-forward').classList.toggle('hidden', isAudio);
  playerState.seeking = false;
  document.getElementById('audio-name').textContent = entry.name;
  document.getElementById('player-title').textContent =
    entry.name + (state.media.length > 1 ? '   ·   ' + (state.mediaIndex + 1) + ' / ' + state.media.length : '');
  document.getElementById('player-del').style.display = state.item.deletable ? '' : 'none';
  document.getElementById('pc-prev').disabled = state.mediaIndex <= 0;
  document.getElementById('pc-next').disabled = state.mediaIndex >= state.media.length - 1;
  updateProgress();
  updatePlayIcon(false);
  showControls();
  video.play().catch(() => { /* autoplay may be blocked; user can tap */ });
}

function mediaStep(delta) {
  const next = state.mediaIndex + delta;
  if (next < 0 || next >= state.media.length) return;
  state.mediaIndex = next;
  loadMedia();
}

function updateProgress() {
  const video = document.getElementById('player-video');
  const seek = document.getElementById('pc-seek');
  const duration = isFinite(video.duration) ? video.duration : 0;
  const current = isFinite(video.currentTime) ? video.currentTime : 0;
  const ratio = duration > 0 ? Math.min(1, current / duration) : 0;
  if (!playerState.seeking) {
    seek.value = String(Math.round(ratio * 1000));
    seek.style.setProperty('--progress', (ratio * 100) + '%');
    document.getElementById('pc-cur').textContent = fmtTime(current);
  }
  document.getElementById('pc-dur').textContent = fmtTime(duration);
}

function skipBy(seconds) {
  const video = document.getElementById('player-video');
  const duration = isFinite(video.duration) ? video.duration : 0;
  if (duration <= 0) return;
  const target = Math.min(Math.max(0, video.currentTime + seconds), Math.max(0, duration - 0.05));
  video.currentTime = target;
  showControls();
}

function updatePlayIcon(isPlaying) {
  const big = document.getElementById('player-big');
  setIcon(big, isPlaying ? 'pause' : 'play');
  big.classList.toggle('playing', isPlaying);
  setIcon(document.getElementById('pc-toggle'), isPlaying ? 'pause' : 'play');
}

function setBuffering(show) {
  document.getElementById('player-buffering').classList.toggle('hidden', !show);
}

function togglePlay() {
  const video = document.getElementById('player-video');
  if (video.paused) {
    video.play().catch(() => {});
  } else {
    video.pause();
  }
}

function showControls() {
  const shell = document.getElementById('player-shell');
  shell.classList.remove('ui-hidden');
  clearTimeout(playerState.hideTimer);
  const video = document.getElementById('player-video');
  if (!video.paused) {
    playerState.hideTimer = setTimeout(() => {
      shell.classList.add('ui-hidden');
    }, 2600);
  }
}

function endLongPress() {
  if (playerState.longPressTimer) {
    clearTimeout(playerState.longPressTimer);
    playerState.longPressTimer = null;
  }
  const video = document.getElementById('player-video');
  if (video.playbackRate !== 1) {
    video.playbackRate = 1;
    document.getElementById('speed-chip').classList.add('hidden');
  }
}

function toggleFullscreen() {
  const video = document.getElementById('player-video');
  const shell = document.getElementById('player-shell');
  if (document.fullscreenElement) { document.exitFullscreen(); return; }
  if (document.webkitFullscreenElement) { document.webkitExitFullscreen(); return; }
  // Element fullscreen first: it keeps OUR overlay (and therefore the
  // long-press 2x gesture) alive. Modern iPhone Safari supports it too —
  // there the whole page is fullscreened, which also hides the status bar.
  const request = shell.requestFullscreen || shell.webkitRequestFullscreen;
  if (request) {
    const useNative = () => {
      if (!video.classList.contains('hidden') && video.webkitEnterFullscreen) {
        video.webkitEnterFullscreen();
      }
    };
    try {
      const result = request.call(shell);
      if (result && result.catch) result.catch(useNative);
      return;
    } catch (e) {
      useNative();
      return;
    }
  }
  // No element API at all: the native video fullscreen is the only way to
  // hide browser chrome (the system player owns the surface there).
  if (!video.classList.contains('hidden') && video.webkitEnterFullscreen) {
    video.webkitEnterFullscreen();
  }
}

// ---------- confirm modal ----------

let modalResolver = null;

function confirmDialog(title, text, confirmLabel) {
  document.getElementById('modal-title').textContent = title;
  document.getElementById('modal-text').textContent = text;
  document.getElementById('modal-confirm').textContent = confirmLabel || '删除';
  modal.classList.remove('hidden');
  return new Promise(resolve => { modalResolver = resolve; });
}

function closeModal(value) {
  modal.classList.add('hidden');
  if (modalResolver) {
    const resolve = modalResolver;
    modalResolver = null;
    resolve(value);
  }
}

// ---------- overlays ----------

function closeOverlays() {
  closeModal(false);
  if (!lightbox.classList.contains('hidden')) {
    lightbox.classList.add('hidden');
    document.getElementById('lb-img').removeAttribute('src');
  }
  if (!player.classList.contains('hidden')) {
    const video = document.getElementById('player-video');
    video.pause();
    video.removeAttribute('src');
    video.load();
    endLongPress();
    playerState.seeking = false;
    setBuffering(false);
    player.classList.add('hidden');
    previewsSuspended = false;
    // Deferred so a re-render that called closeOverlays() first has already
    // replaced the cards before visible previews are re-requested.
    setTimeout(restoreVisiblePreviews, 0);
  }
  document.body.classList.remove('locked');
}

function showError(message) {
  resetPreviewObserver();
  app.replaceChildren(topbar('', false));
  const empty = h('div', 'empty');
  empty.innerHTML = ICONS.file;
  empty.appendChild(h('div', '', '加载失败'));
  empty.appendChild(h('div', 'muted', message || '请稍后再试'));
  app.appendChild(empty);
}

// ---------- wiring ----------

function wireUI() {
  setIcon(document.getElementById('lb-dl'), 'download');
  setIcon(document.getElementById('lb-del'), 'trash');
  setIcon(document.getElementById('lb-close'), 'close');
  setIcon(document.getElementById('lb-prev'), 'left');
  setIcon(document.getElementById('lb-next'), 'right');
  setIcon(document.getElementById('player-dl'), 'download');
  setIcon(document.getElementById('player-del'), 'trash');
  setIcon(document.getElementById('player-close'), 'close');
  setIcon(document.getElementById('pc-prev'), 'prev');
  setIcon(document.getElementById('pc-next'), 'next');
  setIcon(document.getElementById('pc-fs'), 'fullscreen');
  setIcon(document.getElementById('pc-toggle'), 'play');
  setIcon(document.getElementById('player-big'), 'play');
  setIcon(document.getElementById('player-back'), 'back10');
  setIcon(document.getElementById('player-forward'), 'forward10');

  document.getElementById('lb-close').addEventListener('click', closeOverlays);
  document.getElementById('lb-prev').addEventListener('click', () => lightboxStep(-1));
  document.getElementById('lb-next').addEventListener('click', () => lightboxStep(1));
  document.getElementById('lb-dl').addEventListener('click', () => {
    const entry = state.images[state.imageIndex];
    if (entry) download(state.item.id, entry.path, entry.modified);
  });
  document.getElementById('lb-del').addEventListener('click', () => {
    const entry = state.images[state.imageIndex];
    if (entry) deleteEntry(entry);
  });
  document.getElementById('lb-img').addEventListener('click', closeOverlays);

  document.getElementById('player-close').addEventListener('click', closeOverlays);
  document.getElementById('player-dl').addEventListener('click', () => {
    const entry = state.media[state.mediaIndex];
    if (entry) download(state.item.id, entry.path, entry.modified);
  });
  document.getElementById('player-del').addEventListener('click', () => {
    const entry = state.media[state.mediaIndex];
    if (entry) deleteEntry(entry);
  });
  document.getElementById('pc-prev').addEventListener('click', () => mediaStep(-1));
  document.getElementById('pc-next').addEventListener('click', () => mediaStep(1));
  document.getElementById('player-back').addEventListener('click', () => skipBy(-10));
  document.getElementById('player-forward').addEventListener('click', () => skipBy(10));
  document.getElementById('pc-toggle').addEventListener('click', togglePlay);
  document.getElementById('player-big').addEventListener('click', togglePlay);
  document.getElementById('pc-fs').addEventListener('click', toggleFullscreen);

  const seek = document.getElementById('pc-seek');
  const commitSeek = () => {
    if (!playerState.seeking) return;
    const video = document.getElementById('player-video');
    const duration = isFinite(video.duration) ? video.duration : 0;
    playerState.seeking = false;
    if (duration > 0) video.currentTime = playerState.seekRatio * duration;
  };
  seek.addEventListener('input', () => {
    const video = document.getElementById('player-video');
    const duration = isFinite(video.duration) ? video.duration : 0;
    if (duration <= 0) return;
    playerState.seeking = true;
    playerState.seekRatio = Number(seek.value) / 1000;
    seek.style.setProperty('--progress', (playerState.seekRatio * 100) + '%');
    document.getElementById('pc-cur').textContent =
      fmtTime(playerState.seekRatio * duration);
    showControls();
  });
  seek.addEventListener('change', commitSeek);
  // Finger slid off the slider before release: the range itself may never see
  // the pointerup, which would leave `seeking` stuck and freeze the thumb.
  // Deferred so a final input/change (iOS applies the last value on release)
  // is applied before the seek is committed.
  ['pointerup', 'pointercancel', 'touchend'].forEach(name => {
    document.addEventListener(name, () => setTimeout(commitSeek, 0), true);
  });

  const video = document.getElementById('player-video');
  video.addEventListener('timeupdate', updateProgress);
  video.addEventListener('durationchange', updateProgress);
  video.addEventListener('play', () => { updatePlayIcon(true); showControls(); });
  video.addEventListener('pause', () => { updatePlayIcon(false); showControls(); });
  video.addEventListener('ended', () => {
    if (state.mediaIndex < state.media.length - 1) {
      state.mediaIndex += 1;
      loadMedia();
    } else {
      updatePlayIcon(false);
      showControls();
    }
  });
  ['loadeddata', 'canplay', 'playing'].forEach(name => {
    video.addEventListener(name, () => setBuffering(false));
  });
  video.addEventListener('waiting', () => { setBuffering(true); showControls(); });
  video.addEventListener('seeking', () => setBuffering(true));
  video.addEventListener('seeked', () => { setBuffering(false); updateProgress(); });
  video.addEventListener('error', () => setBuffering(false));

  // Long press = 2× speed, like a phone gallery. Listen on the WHOLE overlay
  // (not only the <video>): the letterboxed black bands belong to the player
  // background, and pressing there must speed up too.
  player.addEventListener('contextmenu', event => event.preventDefault());
  player.addEventListener('selectstart', event => event.preventDefault());
  player.addEventListener('dragstart', event => event.preventDefault());
  player.addEventListener('pointerdown', event => {
    if (event.target.closest('button, input, .player-controls, .player-head')) return;
    playerState.longPressed = false;
    clearTimeout(playerState.longPressTimer);
    playerState.longPressTimer = setTimeout(() => {
      playerState.longPressed = true;
      video.playbackRate = 2;
      document.getElementById('speed-chip').classList.remove('hidden');
      if (video.paused) video.play().catch(() => {});
      showControls();
    }, 550);
  });
  ['pointerup', 'pointercancel', 'pointerleave'].forEach(name => {
    player.addEventListener(name, endLongPress);
  });
  player.addEventListener('click', event => {
    if (event.target.closest('button, input, .player-controls, .player-head, .speed-chip')) return;
    if (playerState.longPressed) { playerState.longPressed = false; return; }
    togglePlay();
  });
  player.addEventListener('pointermove', showControls);
  player.addEventListener('touchstart', showControls, { passive: true });

  document.getElementById('modal-cancel').addEventListener('click', () => closeModal(false));
  document.getElementById('modal-confirm').addEventListener('click', () => closeModal(true));
  modal.addEventListener('click', event => { if (event.target === modal) closeModal(false); });

  document.addEventListener('keydown', event => {
    if (!modal.classList.contains('hidden')) {
      if (event.key === 'Escape') closeModal(false);
      return;
    }
    if (!player.classList.contains('hidden')) {
      if (event.key === 'Escape') { closeOverlays(); return; }
      if (event.key === ' ') { event.preventDefault(); togglePlay(); return; }
      if (event.key === 'ArrowRight') { video.currentTime += 5; showControls(); return; }
      if (event.key === 'ArrowLeft') { video.currentTime -= 5; showControls(); return; }
      if (event.key.toLowerCase() === 'f') { toggleFullscreen(); return; }
      return;
    }
    if (!lightbox.classList.contains('hidden')) {
      if (event.key === 'Escape') closeOverlays();
      if (event.key === 'ArrowRight') lightboxStep(1);
      if (event.key === 'ArrowLeft') lightboxStep(-1);
    }
  });

  // Browser / swipe back walks the folder history instead of leaving the page.
  window.addEventListener('popstate', event => {
    const nav = event.state;
    if (!nav || nav.view === 'home') { loadHome(false); return; }
    openItem(nav.id, nav.path, false);
  });

  // iOS Safari still fires its pinch-zoom gesture events even with
  // touch-action set; swallow them so the page is never manually scaled.
  ['gesturestart', 'gesturechange', 'gestureend'].forEach(name => {
    document.addEventListener(name, event => event.preventDefault(), { passive: false });
  });
}

// ---------- boot ----------

wireUI();
loadItemCodes();
state.code = readCode();
if (state.code) {
  loadHome();
} else {
  showLock('');
}
</script>
</body>
</html>
"""#
}
