# zpeek demo · ~40 seconds

The [VHS tape](demo.tape) renders the full terminal walkthrough as `examples/demo.gif` and `examples/demo.mp4`. Both `dev` and `prod` are local, read-only SQLite databases built from [demo.sql](demo.sql); no production database is used.

| Segment | What it shows |
| --- | --- |
| 1. Browse `orders` | Run `/tables`, open `orders`, and show the grid with `PK` and `↗` foreign-key markers plus the green `dev` badge. |
| 2. Live `WHERE` filter | Press `/`, enter `status = 'paid' AND total_usd >= 100`, and filter rows in place. |
| 3. Foreign-key navigation | Move to `customer_id`, press `f` to preview the related `customers` record without a `JOIN`, inspect the `email` cell with `enter`, and close the preview. |
| 4. Schema inspection | Press `w` inside `/browse` to view columns, primary/foreign keys, `CHECK` constraints, and indexes, then press `esc` to return to the same filtered grid. |
| 5. Autocomplete & saved queries | Return to the prompt with `q`, complete `paid_orders` with `tab`, run the query, save it as `high_value_orders` (`ctrl+s`), and open the saved-query picker with live SQL preview (`ctrl+r`). |
| 6. Environment switch | Run `/connect`, show both saved profiles, and switch from `dev` to `prod` with its orange badge. |

Regenerate `examples/demo.gif` and `examples/demo.mp4` from the repository root:

```sh
zig build -Doptimize=ReleaseSafe
vhs examples/demo.tape
```

The tape creates disposable SQLite databases and config state under `.zig-cache/demo`, so re-running it leaves the repository clean.
