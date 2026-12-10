# sap.nvim README デモ動画の台本（scripts/demo/render.sh から実行）
Output .demo-frames/

Require nvim
Require git
Require fd

Set Shell zsh
Set FontFamily "Hack Nerd Font Mono"
Set FontSize 16
Set Width 1440
Set Height 820
Set Padding 14
Set Framerate 24
Set TypingSpeed 65ms
Set Theme "TokyoNight"

Hide
Type 'REPO=$(pwd) && scripts/demo/setup.sh /tmp/sap-demo && cd /tmp/sap-demo && clear && nvim --clean -u "$REPO/scripts/demo/init.lua" src/app.lua'
Enter
Sleep 2s
Show

# Scene 1: :Sap でツリーを開き、Git ステータス伝播・未保存バッファ ● を表示
Sleep 0.8s
Type ":Sap"
Enter
Sleep 1.8s

# src/ を展開 → components/ も展開
Enter
Sleep 1.2s
Type "j"
Sleep 0.4s
Enter
Sleep 1.8s

# Scene 2: Oil 式バッファ直接編集（リネーム + 新規作成 + リアルタイム Pending 色付け -> :w）
Type "5j^"
Sleep 0.7s
Type "cw"
Type "helpers"
Escape
Sleep 1.5s

Type "o"
Type "  config.lua"
Escape
Sleep 1.8s

Type ":w"
Enter
Sleep 2.0s

# Scene 3: snacks 級の高速ライブ検索 + フィルタ表示のまま直接リネーム -> :w -> 解除しても他ファイル保護
Type "/"
Sleep 0.6s
Type "comp"
Sleep 1.0s
Type " but"
Sleep 1.5s

Enter
Sleep 0.6s
Type "2j^"
Sleep 0.6s
Type "cw"
Type "btn"
Escape
Sleep 1.5s

Type ":w"
Enter
Sleep 1.6s

Escape
Sleep 2.0s

# Scene 4: 破壊的削除の確認フロート（dd -> :w -> Confirm Float -> y）
Type "gg"
Sleep 0.3s
Type "4j"
Sleep 0.7s
Type "dd"
Sleep 1.2s
Type ":w"
Enter
Sleep 2.2s
Type "y"
Sleep 2.2s
