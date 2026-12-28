Output examples/demo.gif
Output examples/demo.mp4

Require sqlite3

Set Shell "bash"
Set FontSize 18
Set Width 1220
Set Height 700
Set Padding 16
Set Framerate 15
Set TypingSpeed 1ms
Set Theme "Catppuccin Mocha"

Hide
Type "mkdir -p .zig-cache/demo"
Enter
Type "cp examples/demo.toml .zig-cache/demo/demo.toml"
Enter
Type "sqlite3 .zig-cache/demo/dev.db < examples/demo.sql"
Enter
Type "sqlite3 .zig-cache/demo/prod.db < examples/demo.sql"
Enter
Type "export XDG_STATE_HOME=$(mktemp -d .zig-cache/demo/state.XXXXXX)"
Enter
Type "unset NO_COLOR"
Enter
Type "clear"
Enter

Type "./zig-out/bin/zpeek --config .zig-cache/demo/demo.toml"
Enter
Sleep 1s
Show
Set TypingSpeed 45ms

# 1. Browse orders from the dev connection.
Type "/tables"
Enter@100ms
Sleep 600ms
Type "orders"
Enter@100ms
Sleep 2200ms

# Scroll to delivery details and hide the tracking code.
Right@280ms 10
Sleep 1400ms
Type "c"
Sleep 1100ms
Space
Sleep 1100ms
Escape@100ms
Sleep 1400ms
Left@160ms 10
Sleep 500ms

# Filter and count matches.
Type "/"
Sleep 400ms
Type "status = 'paid' AND total_usd >= 100"
Sleep 600ms
Enter@100ms
Sleep 900ms
Type "t"
Sleep 1600ms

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

# Browse the view, then complete a query against it.
Type "/browse paid_orders"
Sleep 900ms
Enter@100ms
Sleep 2100ms
Type "q"
Sleep 500ms
Type "SELECT * FROM paid"
Sleep 1100ms
Tab@100ms
Sleep 400ms
Type " WHERE tot"
Sleep 1100ms
Tab@100ms
Sleep 400ms
Type " >= 150 LIMIT 5;"
Enter@100ms
Sleep 2600ms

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
