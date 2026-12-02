Output examples/demo.gif
Output examples/demo.mp4

Require sqlite3

Set Shell "bash"
Set FontSize 18
Set Width 1220
Set Height 700
Set Padding 16
Set Framerate 15
Set TypingSpeed 50ms
Set Theme "Catppuccin Mocha"

Hide
Type "rm -rf .zig-cache/demo && mkdir -p .zig-cache/demo"
Enter
Type "cp examples/demo.toml .zig-cache/demo/demo.toml"
Enter
Type "sqlite3 .zig-cache/demo/dev.db < examples/demo.sql"
Enter
Type "sqlite3 .zig-cache/demo/prod.db < examples/demo.sql"
Enter
Type "export XDG_STATE_HOME=$PWD/.zig-cache/demo/state"
Enter
Type "unset NO_COLOR"
Enter
Type "clear"
Enter

Type "./zig-out/bin/zpeek --config .zig-cache/demo/demo.toml"
Enter
Sleep 1s
Show

# 1. Browse orders from the dev connection.
Type "/tables"
Enter@100ms
Sleep 600ms
Type "orders"
Enter@100ms
Sleep 2200ms

# 2. Filter rows with WHERE right inside the table view.
Type "/"
Sleep 400ms
Type "status = 'paid' AND total_usd >= 100"
Sleep 500ms
Enter@100ms
Sleep 2200ms

# 3. Follow customer_id foreign key without writing a JOIN.
Right@100ms
Sleep 600ms
Type "f"
Sleep 1800ms
Down@100ms
Sleep 300ms
Down@100ms
Sleep 600ms
Enter@100ms
Sleep 1200ms
Escape@100ms
Sleep 500ms
Type "f"
Sleep 400ms

# 4. Inspect table schema (columns, constraints, foreign keys, indexes) with w.
Type "w"
Sleep 3500ms
Escape@100ms
Sleep 600ms
Type "q"
Sleep 300ms

# 5. Run SQL with autocomplete, then save and preview the saved query.
Type "SELECT * FROM paid"
Sleep 700ms
Tab@100ms
Sleep 300ms
Type " WHERE total_usd >= 150;"
Enter@100ms
Sleep 1800ms
Ctrl+S
Sleep 700ms
Type "high_value_orders"
Sleep 500ms
Enter@100ms
Sleep 900ms
Ctrl+R
Sleep 2400ms
Escape@100ms
Sleep 300ms

# 6. Switch between saved connections (dev -> prod).
Type "/connect"
Enter@100ms
Sleep 900ms
Down@100ms
Sleep 500ms
Enter@100ms
Sleep 2200ms

Hide
Ctrl+D
