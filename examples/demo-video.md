# zpeek terminal walkthrough

[Watch the MP4](demo.mp4) · [Open the GIF](demo.gif)

The [sample shop](demo.sql) has 120 customers, 360 orders and a view of 240 paid orders.
Both connection profiles use local SQLite copies of the same synthetic data in read-only mode.

| Step | Keys and expected result |
| --- | --- |
| Browse | Run `/tables`, search for `orders` and press Enter. Look for the green `dev` badge and the key markers on `id` and `customer_id`. |
| Scroll and hide | Move right to `tracking_code`. Press `c`, toggle it with Space and close the picker with Esc. Scroll left to the first column. |
| Filter | Press `/`, enter `status = 'paid' AND total_usd >= 100` and press Enter. Press `t` to count the 136 matches. |
| Follow a foreign key | Move right to `customer_id` and press `f`. Move down twice and press Enter to inspect the customer's email. Press Esc and then `f` to close the preview. |
| Inspect the schema | Press `w` to see columns, constraints and indexes. Press Esc and then `q` to return to the console. |
| Browse a view | Run `/browse paid_orders` to see customer names alongside purchases. Press `q` to return. |
| Complete and run SQL | Type `SELECT * FROM paid`, press Tab, type ` WHERE tot`, press Tab and finish with ` >= 150 LIMIT 5;`. Press Enter to run it. |
| Switch connections | Run `/connect`, move down and press Enter to switch to the orange `prod` profile. |

With Zig, SQLite, VHS and FFmpeg installed, run from the repository root:

```sh
zig build -Doptimize=ReleaseSafe
vhs examples/demo.tape
```

The [tape](demo.tape) rebuilds the sample databases under `.zig-cache/demo` and writes both recordings to `examples/`.
