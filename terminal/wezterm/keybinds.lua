local wezterm = require("wezterm")
local act = wezterm.action

-- Show which key table is active in the status area
wezterm.on("update-right-status", function(window, pane)
  local name = window:active_key_table()
  if name then
    name = "TABLE: " .. name
  end
  window:set_right_status(name or "")
end)

-- Cmd+A で Ctrl+U を送る回数。1 回で 1 行消えるので、これを超える行数は残る
local CLEAR_INPUT_KILL_COUNT = 50

-- herdr は Cmd を受け取らないので、WezTerm 側で prefix(Ctrl+b) 列に展開して送る。
-- herdr の外（素の zsh・nvim・Claude Code）では Ctrl+b が別の操作になるため、
-- 前面のプロセスが herdr のときだけ送る
local function herdr_prefixed(key)
  return wezterm.action_callback(function(window, pane)
    local process = pane:get_foreground_process_name() or ""
    if process:match("/herdr$") then
      window:perform_action(act.SendString("\x02" .. key), pane)
    end
  end)
end

-- Claude Code の入力欄を画面の文字から取り出す。入力欄は罫線（─ で始まり ─ で終わる行。
-- 上の罫線にはセッション名が入る）2 本に挟まれ、1 行目は「❯」（bash モードは「!」）と空白、
-- 2 行目以降は 2 桁の字下げで始まる。空白は NBSP のことがある。見つからなければ nil
local NBSP = "\194\160"

local function is_rule(line)
  local trimmed = line:gsub("%s+$", "")
  return trimmed:sub(1, 6) == "──" and trimmed:sub(-3) == "─"
end

local function strip_blanks(l, max)
  for _ = 1, max do
    if l:sub(1, 1) == " " then
      l = l:sub(2)
    elseif l:sub(1, 2) == NBSP then
      l = l:sub(3)
    else
      break
    end
  end
  return l
end

local function extract_claude_input(text)
  local lines = {}
  for line in (text .. "\n"):gmatch("(.-)\r?\n") do
    table.insert(lines, line)
  end
  local bottom
  for i = #lines, 1, -1 do
    if is_rule(lines[i]) then
      if bottom then
        local body = {}
        for j = i + 1, bottom - 1 do
          local l = lines[j]
          if j == i + 1 then
            local rest = l:match("^❯(.*)$") or l:match("^!(.*)$")
            if not rest then
              return nil
            end
            l = strip_blanks(rest, 1)
          else
            l = strip_blanks(l, 2)
          end
          table.insert(body, (l:gsub("%s+$", "")))
        end
        return table.concat(body, "\n")
      end
      bottom = i
    end
  end
  return nil
end

-- 今見えている Claude Code の入力欄の文字を返す。herdr の中ならフォーカス中のペインを herdr から読む
local function current_claude_input(pane)
  local process = pane:get_foreground_process_name() or ""
  if process:match("/herdr$") then
    local ok, out = wezterm.run_child_process({ process, "pane", "current" })
    if not ok then
      return nil
    end
    local parsed_ok, parsed = pcall(wezterm.json_parse, out)
    local id = parsed_ok and parsed and parsed.result and parsed.result.pane and parsed.result.pane.pane_id
    if not id then
      return nil
    end
    local read_ok, screen = wezterm.run_child_process({
      process, "pane", "read", id, "--source", "recent-unwrapped", "--lines", "200",
    })
    return read_ok and extract_claude_input(screen) or nil
  end
  local rows = pane:get_dimensions().viewport_rows
  return extract_claude_input(pane:get_logical_lines_as_text(rows))
end

-- Cmd+A = 入力欄の全文を切り取る。クリップボードへ入れてから、行末へ移動して Ctrl+U を繰り返して消す
-- 入力欄が見つからない・空のときはクリップボードを触らず、消すだけにする
local cut_input = wezterm.action_callback(function(window, pane)
  local text = current_claude_input(pane)
  if text and text ~= "" then
    window:copy_to_clipboard(text, "Clipboard")
  end
  window:perform_action(act.SendString("\x05" .. string.rep("\x15", CLEAR_INPUT_KILL_COUNT)), pane)
end)

return {
  keys = {
    {
      -- workspaceの切り替え
      key = "w",
      mods = "LEADER",
      action = act.ShowLauncherArgs({ flags = "WORKSPACES", title = "Select workspace" }),
    },
    {
      --workspaceの名前変更
      key = "$",
      mods = "LEADER",
      action = act.PromptInputLine({
        description = "(wezterm) Set workspace title:",
        action = wezterm.action_callback(function(win, pane, line)
          if line then
            wezterm.mux.rename_workspace(wezterm.mux.get_active_workspace(), line)
          end
        end),
      }),
    },
    {
      key = "W",
      mods = "LEADER|SHIFT",
      action = act.PromptInputLine({
        description = "(wezterm) Create new workspace:",
        action = wezterm.action_callback(function(window, pane, line)
          if line then
            window:perform_action(
              act.SwitchToWorkspace({
                name = line,
              }),
              pane
            )
          end
        end),
      }),
    },
    -- コマンドパレット表示
    { key = "p", mods = "SUPER", action = act.ActivateCommandPalette },
    -- Tab移動
    { key = "Tab", mods = "CTRL", action = act.ActivateTabRelative(1) },
    { key = "Tab", mods = "SHIFT|CTRL", action = act.ActivateTabRelative(-1) },
    -- Tab入れ替え
    { key = "{", mods = "LEADER", action = act({ MoveTabRelative = -1 }) },
    -- Tab新規作成
    { key = "t", mods = "SUPER", action = act({ SpawnTab = "CurrentPaneDomain" }) },
    -- Tabを閉じる
    { key = "w", mods = "SUPER", action = act({ CloseCurrentTab = { confirm = true } }) },
    { key = "}", mods = "LEADER", action = act({ MoveTabRelative = 1 }) },

    -- 画面フルスクリーン切り替え
    { key = "Enter", mods = "ALT", action = act.ToggleFullScreen },

    -- コピーモード
    -- { key = 'X', mods = 'LEADER', action = act.ActivateKeyTable{ name = 'copy_mode', one_shot =false }, },
    { key = "[", mods = "LEADER", action = act.ActivateCopyMode },
    -- コピー
    { key = "c", mods = "SUPER", action = act.CopyTo("Clipboard") },
    -- 貼り付け
    { key = "v", mods = "SUPER", action = act.PasteFrom("Clipboard") },

    -- Pane作成 leader + r or d
    { key = "d", mods = "LEADER", action = act.SplitVertical({ domain = "CurrentPaneDomain" }) },
    { key = "r", mods = "LEADER", action = act.SplitHorizontal({ domain = "CurrentPaneDomain" }) },
    -- Paneを閉じる leader + x
    { key = "x", mods = "LEADER", action = act({ CloseCurrentPane = { confirm = true } }) },
    -- Pane移動 leader + hlkj
    { key = "h", mods = "LEADER", action = act.ActivatePaneDirection("Left") },
    { key = "l", mods = "LEADER", action = act.ActivatePaneDirection("Right") },
    { key = "k", mods = "LEADER", action = act.ActivatePaneDirection("Up") },
    { key = "j", mods = "LEADER", action = act.ActivatePaneDirection("Down") },
    -- Pane選択
    { key = "[", mods = "CTRL|SHIFT", action = act.PaneSelect },
    -- Pane入れ替え（選んだPaneをアクティブPaneと入れ替え） leader + o
    { key = "o", mods = "LEADER", action = act.PaneSelect({ mode = "SwapWithActive" }) },
    -- Paneローテーション leader + n / N
    { key = "n", mods = "LEADER", action = act.RotatePanes("Clockwise") },
    { key = "N", mods = "LEADER|SHIFT", action = act.RotatePanes("CounterClockwise") },
    -- 選択中のPaneのみ表示
    { key = "z", mods = "LEADER", action = act.TogglePaneZoomState },

    -- フォントサイズ切替
    { key = "+", mods = "CTRL", action = act.IncreaseFontSize },
    { key = "-", mods = "CTRL", action = act.DecreaseFontSize },
    -- フォントサイズのリセット
    { key = "0", mods = "CTRL", action = act.ResetFontSize },

    -- タブ切替 Cmd + 数字
    { key = "1", mods = "SUPER", action = act.ActivateTab(0) },
    { key = "2", mods = "SUPER", action = act.ActivateTab(1) },
    { key = "3", mods = "SUPER", action = act.ActivateTab(2) },
    { key = "4", mods = "SUPER", action = act.ActivateTab(3) },
    { key = "5", mods = "SUPER", action = act.ActivateTab(4) },
    { key = "6", mods = "SUPER", action = act.ActivateTab(5) },
    { key = "7", mods = "SUPER", action = act.ActivateTab(6) },
    { key = "8", mods = "SUPER", action = act.ActivateTab(7) },
    { key = "9", mods = "SUPER", action = act.ActivateTab(-1) },

    -- コマンドパレット
    { key = "p", mods = "SHIFT|CTRL", action = act.ActivateCommandPalette },
    -- 設定再読み込み
    { key = "r", mods = "SHIFT|CTRL", action = act.ReloadConfiguration },
    -- 新しいウィンドウ
    { key = "n", mods = "SUPER", action = act.SpawnWindow },
    -- Shift+Enterを透過（Claude Code等で改行に使用）
    { key = "Enter", mods = "SHIFT", action = act.SendString("\n") },
    -- macOS 風の行編集。Claude Code の入力欄と zsh の emacs キーへ読み替える
    -- Cmd+← / → = 行頭 / 行末（Ctrl+A / Ctrl+E）
    { key = "LeftArrow", mods = "SUPER", action = act.SendString("\x01") },
    { key = "RightArrow", mods = "SUPER", action = act.SendString("\x05") },
    -- Cmd+Backspace = Ctrl+U。Claude Code では行頭まで、zsh（emacs キー）では行全体を消す
    { key = "Backspace", mods = "SUPER", action = act.SendString("\x15") },
    -- Cmd+A = 入力を切り取る（Claude Code には全選択も、入力をクリップボードへ写す操作も無い）
    -- 複数行の入力では、カーソル行より下の行は消えずに残る（クリップボードには全文が入る）
    -- 作業中に押しても止まらないよう Ctrl+C / Esc は使わない。消した分は Ctrl+_ で戻せる
    { key = "a", mods = "SUPER", action = cut_input },
    -- herdr のペイン移動を 1 打にする。Cmd+h/j/k/l = prefix(Ctrl+b) → h/j/k/l
    { key = "h", mods = "SUPER", action = herdr_prefixed("h") },
    { key = "j", mods = "SUPER", action = herdr_prefixed("j") },
    { key = "k", mods = "SUPER", action = herdr_prefixed("k") },
    { key = "l", mods = "SUPER", action = herdr_prefixed("l") },
    -- herdr のペインを均等な大きさに揃える（herdr の prefix+= を送る。herdr の中だけ）
    { key = "e", mods = "SUPER", action = herdr_prefixed("=") },
    -- キーテーブル用
    { key = "s", mods = "LEADER", action = act.ActivateKeyTable({ name = "resize_pane", one_shot = false }) },
    {
      key = "a",
      mods = "LEADER",
      action = act.ActivateKeyTable({ name = "activate_pane", timeout_milliseconds = 1000 }),
    },
  },
  -- キーテーブル
  -- https://wezfurlong.org/wezterm/config/key-tables.html
  key_tables = {
    -- Paneサイズ調整 leader + s
    resize_pane = {
      { key = "h", action = act.AdjustPaneSize({ "Left", 1 }) },
      { key = "l", action = act.AdjustPaneSize({ "Right", 1 }) },
      { key = "k", action = act.AdjustPaneSize({ "Up", 1 }) },
      { key = "j", action = act.AdjustPaneSize({ "Down", 1 }) },

      -- Cancel the mode by pressing escape
      { key = "Enter", action = "PopKeyTable" },
    },
    activate_pane = {
      { key = "h", action = act.ActivatePaneDirection("Left") },
      { key = "l", action = act.ActivatePaneDirection("Right") },
      { key = "k", action = act.ActivatePaneDirection("Up") },
      { key = "j", action = act.ActivatePaneDirection("Down") },
    },
    -- copyモード leader + [
    copy_mode = {
      -- 移動
      { key = "h", mods = "NONE", action = act.CopyMode("MoveLeft") },
      { key = "j", mods = "NONE", action = act.CopyMode("MoveDown") },
      { key = "k", mods = "NONE", action = act.CopyMode("MoveUp") },
      { key = "l", mods = "NONE", action = act.CopyMode("MoveRight") },
      -- 最初と最後に移動
      { key = "^", mods = "NONE", action = act.CopyMode("MoveToStartOfLineContent") },
      { key = "$", mods = "NONE", action = act.CopyMode("MoveToEndOfLineContent") },
      -- 左端に移動
      { key = "0", mods = "NONE", action = act.CopyMode("MoveToStartOfLine") },
      { key = "o", mods = "NONE", action = act.CopyMode("MoveToSelectionOtherEnd") },
      { key = "O", mods = "NONE", action = act.CopyMode("MoveToSelectionOtherEndHoriz") },
      --
      { key = ";", mods = "NONE", action = act.CopyMode("JumpAgain") },
      -- 単語ごと移動
      { key = "w", mods = "NONE", action = act.CopyMode("MoveForwardWord") },
      { key = "b", mods = "NONE", action = act.CopyMode("MoveBackwardWord") },
      { key = "e", mods = "NONE", action = act.CopyMode("MoveForwardWordEnd") },
      -- ジャンプ機能 t f
      { key = "t", mods = "NONE", action = act.CopyMode({ JumpForward = { prev_char = true } }) },
      { key = "f", mods = "NONE", action = act.CopyMode({ JumpForward = { prev_char = false } }) },
      { key = "T", mods = "NONE", action = act.CopyMode({ JumpBackward = { prev_char = true } }) },
      { key = "F", mods = "NONE", action = act.CopyMode({ JumpBackward = { prev_char = false } }) },
      -- 一番下へ
      { key = "G", mods = "NONE", action = act.CopyMode("MoveToScrollbackBottom") },
      -- 一番上へ
      { key = "g", mods = "NONE", action = act.CopyMode("MoveToScrollbackTop") },
      -- viweport
      { key = "H", mods = "NONE", action = act.CopyMode("MoveToViewportTop") },
      { key = "L", mods = "NONE", action = act.CopyMode("MoveToViewportBottom") },
      { key = "M", mods = "NONE", action = act.CopyMode("MoveToViewportMiddle") },
      -- スクロール
      { key = "b", mods = "CTRL", action = act.CopyMode("PageUp") },
      { key = "f", mods = "CTRL", action = act.CopyMode("PageDown") },
      { key = "d", mods = "CTRL", action = act.CopyMode({ MoveByPage = 0.5 }) },
      { key = "u", mods = "CTRL", action = act.CopyMode({ MoveByPage = -0.5 }) },
      -- 範囲選択モード
      { key = "v", mods = "NONE", action = act.CopyMode({ SetSelectionMode = "Cell" }) },
      { key = "v", mods = "CTRL", action = act.CopyMode({ SetSelectionMode = "Block" }) },
      { key = "V", mods = "NONE", action = act.CopyMode({ SetSelectionMode = "Line" }) },
      -- コピー
      { key = "y", mods = "NONE", action = act.CopyTo("Clipboard") },

      -- コピーモードを終了
      {
        key = "Enter",
        mods = "NONE",
        action = act.Multiple({ { CopyTo = "ClipboardAndPrimarySelection" }, { CopyMode = "Close" } }),
      },
      { key = "Escape", mods = "NONE", action = act.CopyMode("Close") },
      { key = "c", mods = "CTRL", action = act.CopyMode("Close") },
      { key = "q", mods = "NONE", action = act.CopyMode("Close") },
    },
  },
}
