//! Dialect-specific SQL for browsing the schema. Everything here is plain SQL
//! executed through `Connection.query`, so drivers stay small.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Kind = @import("../conninfo.zig").Kind;

pub const Object = enum {
    tables,
    views,
    types,
    functions,
    triggers,

    pub fn title(o: Object) []const u8 {
        return switch (o) {
            .tables => "Tables",
            .views => "Views",
            .types => "Types",
            .functions => "Functions",
            .triggers => "Triggers",
        };
    }
};

// Leading space: it is concatenated right after multi-line string literals.
// crdb_internal / pg_extension: CockroachDB's system schemas.
const pg_user_ns = " n.nspname not in ('pg_catalog', 'information_schema', 'crdb_internal', 'pg_extension') and n.nspname not like 'pg\\_toast%' and n.nspname not like 'pg\\_temp%'";

/// SQL listing objects of one kind, or null when the database has no such objects.
pub fn listSql(kind: Kind, obj: Object) ?[]const u8 {
    return switch (kind) {
        .postgres => switch (obj) {
            .tables =>
            \\select n.nspname as schema, c.relname as name,
            \\  case c.relkind when 'p' then 'partitioned' when 'f' then 'foreign' else 'table' end as kind,
            \\  greatest(c.reltuples, 0)::bigint as est_rows,
            \\  pg_size_pretty(pg_total_relation_size(c.oid)) as size,
            \\  obj_description(c.oid, 'pg_class') as comment
            \\from pg_class c join pg_namespace n on n.oid = c.relnamespace
            \\where c.relkind in ('r', 'p', 'f') and not coalesce(c.relispartition, false) and
            ++ pg_user_ns ++
                \\
                \\order by 1, 2
            ,
            .views =>
            \\select n.nspname as schema, c.relname as name,
            \\  case c.relkind when 'm' then 'materialized' else 'view' end as kind,
            \\  obj_description(c.oid, 'pg_class') as comment, c.oid::text as oid
            \\from pg_class c join pg_namespace n on n.oid = c.relnamespace
            \\where c.relkind in ('v', 'm') and
            ++ pg_user_ns ++
                \\
                \\order by 1, 2
            ,
            .types =>
            \\select n.nspname as schema, t.typname as name,
            \\  case t.typtype when 'e' then 'enum' when 'd' then 'domain' when 'c' then 'composite'
            \\    when 'r' then 'range' when 'm' then 'multirange' end as kind,
            \\  case t.typtype
            \\    when 'e' then (select string_agg(quote_literal(e.enumlabel), ', ' order by e.enumsortorder) from pg_enum e where e.enumtypid = t.oid)
            \\    when 'd' then format_type(t.typbasetype, t.typtypmod) ||
            \\      coalesce(' ' || (select string_agg(pg_get_constraintdef(k.oid), ' ') from pg_constraint k where k.contypid = t.oid), '')
            \\    when 'c' then (select string_agg(a.attname || ' ' || format_type(a.atttypid, a.atttypmod), ', ' order by a.attnum)
            \\      from pg_attribute a where a.attrelid = t.typrelid and a.attnum > 0 and not a.attisdropped)
            \\    when 'r' then (select format_type(r.rngsubtype, null) from pg_range r where r.rngtypid = t.oid)
            \\  end as values,
            \\  obj_description(t.oid, 'pg_type') as comment
            \\from pg_type t join pg_namespace n on n.oid = t.typnamespace
            \\where (t.typtype in ('e', 'd', 'r', 'm')
            \\    or (t.typtype = 'c' and (select c.relkind from pg_class c where c.oid = t.typrelid) = 'c'))
            \\  and not exists (select 1 from pg_depend d where d.objid = t.oid and d.deptype = 'e') and
            ++ pg_user_ns ++
                \\
                \\order by 1, 3, 2
            ,
            .functions =>
            \\select n.nspname as schema, p.proname as name,
            \\  case p.prokind when 'p' then 'procedure' when 'a' then 'aggregate' when 'w' then 'window' else 'function' end as kind,
            \\  pg_get_function_arguments(p.oid) as arguments,
            \\  pg_get_function_result(p.oid) as returns,
            \\  l.lanname as language, p.oid::text as oid
            \\from pg_proc p
            \\  join pg_namespace n on n.oid = p.pronamespace
            \\  join pg_language l on l.oid = p.prolang
            \\where not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e') and
            ++ pg_user_ns ++
                \\
                \\order by 1, 2
            ,
            .triggers =>
            \\select n.nspname as schema, c.relname as "table", t.tgname as name,
            \\  case t.tgenabled when 'D' then 'disabled' else 'enabled' end as status,
            \\  split_part(regexp_replace(pg_get_triggerdef(t.oid, true), '^CREATE (CONSTRAINT )?TRIGGER \S+ ', ''), ' ON ', 1) as event,
            \\  t.oid::text as oid
            \\from pg_trigger t
            \\  join pg_class c on c.oid = t.tgrelid
            \\  join pg_namespace n on n.oid = c.relnamespace
            \\where not t.tgisinternal
            \\order by 1, 2, 3
            ,
        },
        .mysql => switch (obj) {
            .tables =>
            \\select table_name as name, engine, table_rows as est_rows,
            \\  concat(round((data_length + index_length) / 1024 / 1024, 2), ' MB') as size,
            \\  table_comment as comment
            \\from information_schema.tables
            \\where table_schema = database() and table_type = 'BASE TABLE'
            \\order by 1
            ,
            .views =>
            \\select table_name as name, is_updatable as updatable, security_type as security
            \\from information_schema.views
            \\where table_schema = database()
            \\order by 1
            ,
            .types =>
            \\select table_name as `table`, column_name as `column`, data_type as kind,
            \\  substring(column_type, length(data_type) + 2, length(column_type) - length(data_type) - 2) as `values`
            \\from information_schema.columns
            \\where table_schema = database() and data_type in ('enum', 'set')
            \\order by 1, 2
            ,
            .functions =>
            \\select r.routine_name as name, lower(r.routine_type) as kind,
            \\  (select group_concat(concat_ws(' ', p.parameter_mode, p.parameter_name, p.dtd_identifier)
            \\     order by p.ordinal_position separator ', ')
            \\   from information_schema.parameters p
            \\   where p.specific_schema = r.routine_schema and p.specific_name = r.specific_name
            \\     and p.ordinal_position > 0) as arguments,
            \\  r.dtd_identifier as returns,
            \\  r.is_deterministic as `deterministic`
            \\from information_schema.routines r
            \\where r.routine_schema = database()
            \\order by 1
            ,
            .triggers =>
            \\select event_object_table as `table`, trigger_name as name,
            \\  concat(action_timing, ' ', event_manipulation) as event, action_orientation as `for each`
            \\from information_schema.triggers
            \\where trigger_schema = database()
            \\order by 1, 2
            ,
        },
        .sqlite => switch (obj) {
            .tables =>
            \\select name, case when sql like '%WITHOUT ROWID%' then 'without rowid' else 'table' end as kind
            \\from sqlite_schema
            \\where type = 'table' and name not like 'sqlite\_%' escape '\'
            \\order by 1
            ,
            .views => "select name from sqlite_schema where type = 'view' order by 1",
            .triggers => "select tbl_name as \"table\", name from sqlite_schema where type = 'trigger' order by 1, 2",
            .types, .functions => null,
        },
        .clickhouse => switch (obj) {
            .tables =>
            \\select name, engine, total_rows as rows, formatReadableSize(total_bytes) as size, comment
            \\from system.tables
            \\where database = currentDatabase() and not is_temporary
            \\  and engine not in ('View', 'MaterializedView', 'LiveView')
            \\order by name
            ,
            .views =>
            \\select name, engine as kind, as_select as query
            \\from system.tables
            \\where database = currentDatabase() and engine in ('View', 'MaterializedView', 'LiveView')
            \\order by name
            ,
            // ClickHouse has no named types; enum columns carry their values in the type.
            .types =>
            \\select table, name as column, type
            \\from system.columns
            \\where database = currentDatabase() and match(type, 'Enum(8|16)?\\(')
            \\order by table, name
            ,
            .functions =>
            \\select name, create_query as definition
            \\from system.functions
            \\where origin = 'SQLUserDefined'
            \\order by name
            ,
            .triggers => null,
        },
    };
}

/// Explains why `listSql` returned null.
pub fn unsupportedReason(kind: Kind, obj: Object) []const u8 {
    if (kind == .clickhouse) return "ClickHouse has no triggers (use materialized views)";
    return switch (obj) {
        .types => "SQLite has no user-defined types",
        .functions => "SQLite has no stored functions",
        else => "not supported",
    };
}

/// Queries describing a table: columns first, then indexes (and foreign keys).
pub fn describeSql(a: Allocator, kind: Kind, table: []const u8) Allocator.Error![]const []const u8 {
    switch (kind) {
        .postgres => {
            const reg = try quoteLiteral(a, kind, try quoteName(a, kind, table));
            return a.dupe([]const u8, &.{
                try std.fmt.allocPrint(a,
                    \\select a.attname as column, format_type(a.atttypid, a.atttypmod) as type,
                    \\  case when a.attnotnull then 'NO' else 'YES' end as nullable,
                    \\  pg_get_expr(d.adbin, d.adrelid) as default,
                    \\  (select 'PK' from pg_index i where i.indrelid = a.attrelid and i.indisprimary and a.attnum = any(i.indkey)) as key,
                    \\  col_description(a.attrelid, a.attnum) as comment
                    \\from pg_attribute a
                    \\  left join pg_attrdef d on d.adrelid = a.attrelid and d.adnum = a.attnum
                    \\where a.attrelid = {s}::regclass and a.attnum > 0 and not a.attisdropped
                    \\order by a.attnum
                , .{reg}),
                try std.fmt.allocPrint(a,
                    \\select c.relname as index, pg_get_indexdef(i.indexrelid) as definition
                    \\from pg_index i join pg_class c on c.oid = i.indexrelid
                    \\where i.indrelid = {s}::regclass
                    \\order by i.indisprimary desc, 1
                , .{reg}),
                try std.fmt.allocPrint(a,
                    \\select conname as constraint, pg_get_constraintdef(oid, true) as definition
                    \\from pg_constraint
                    \\where conrelid = {s}::regclass and contype in ('f', 'c', 'u', 'x')
                    \\order by contype, 1
                , .{reg}),
            });
        },
        .mysql => {
            const parts = try unescapeName(a, table);
            const schema_expr = if (parts.schema) |s| try quoteLiteral(a, kind, s) else "database()";
            const lit = try quoteLiteral(a, kind, parts.name);
            return a.dupe([]const u8, &.{
                try std.fmt.allocPrint(a,
                    \\select column_name as `column`, column_type as type, is_nullable as nullable,
                    \\  column_default as `default`, column_key as `key`, extra, column_comment as comment
                    \\from information_schema.columns
                    \\where table_schema = {s} and table_name = {s}
                    \\order by ordinal_position
                , .{ schema_expr, lit }),
                try std.fmt.allocPrint(a,
                    \\select index_name as `index`, if(non_unique = 0, 'unique', '') as uniq,
                    \\  group_concat(column_name order by seq_in_index separator ', ') as columns
                    \\from information_schema.statistics
                    \\where table_schema = {s} and table_name = {s}
                    \\group by index_name, non_unique
                    \\order by index_name = 'PRIMARY' desc, 1
                , .{ schema_expr, lit }),
                try std.fmt.allocPrint(a,
                    \\select constraint_name as `constraint`,
                    \\  concat(group_concat(column_name order by ordinal_position separator ', '), ' -> ',
                    \\    referenced_table_name, '(', group_concat(referenced_column_name order by ordinal_position separator ', '), ')') as `references`
                    \\from information_schema.key_column_usage
                    \\where table_schema = {s} and table_name = {s} and referenced_table_name is not null
                    \\group by constraint_name, referenced_table_name
                    \\order by 1
                , .{ schema_expr, lit }),
            });
        },
        .sqlite => {
            const args = try sqlitePragmaArgs(a, table);
            return a.dupe([]const u8, &.{
                try std.fmt.allocPrint(a,
                    \\select name as "column", type, case when "notnull" then 'NO' else 'YES' end as nullable,
                    \\  dflt_value as "default", case when pk > 0 then 'PK' end as "key"
                    \\from pragma_table_info({s})
                    \\order by cid
                , .{args}),
                try std.fmt.allocPrint(a,
                    \\select il.name as "index", case when il."unique" then 'unique' else '' end as uniq,
                    \\  (select group_concat(ii.name, ', ') from pragma_index_info(il.name, il."schema") ii) as columns
                    \\from pragma_index_list({s}) il
                    \\order by 1
                , .{args}),
                try std.fmt.allocPrint(a,
                    \\select "from" as "column", "table" || '(' || coalesce("to", '?') || ')' as "references",
                    \\  on_update, on_delete
                    \\from pragma_foreign_key_list({s})
                , .{args}),
            });
        },
        .clickhouse => {
            const where = try chWhere(a, table, "table");
            return a.dupe([]const u8, &.{
                try std.fmt.allocPrint(a,
                    \\select name as column, type, default_kind, default_expression as default,
                    \\  multiIf(is_in_primary_key, 'PK', is_in_sorting_key, 'sort', '') as key, comment
                    \\from system.columns
                    \\where {s}
                    \\order by position
                , .{where}),
                try std.fmt.allocPrint(a,
                    \\select name as index, type, expr
                    \\from system.data_skipping_indices
                    \\where {s}
                    \\order by name
                , .{where}),
                try std.fmt.allocPrint(a,
                    \\select engine, sorting_key, primary_key, partition_key
                    \\from system.tables
                    \\where {s}
                , .{try chWhere(a, table, "name")}),
            });
        },
    }
}

/// `database = … and <name_column> = …` for an optionally qualified ClickHouse table.
fn chWhere(a: Allocator, table: []const u8, name_column: []const u8) Allocator.Error![]const u8 {
    const parts = try unescapeName(a, table);
    return chWhereParts(a, parts, name_column);
}

fn chWhereParts(a: Allocator, parts: Name, name_column: []const u8) Allocator.Error![]const u8 {
    const db_expr = if (parts.schema) |s| try quoteLiteral(a, .clickhouse, s) else "currentDatabase()";
    return std.fmt.allocPrint(a, "database = {s} and {s} = {s}", .{ db_expr, name_column, try quoteLiteral(a, .clickhouse, parts.name) });
}

/// SQL returning (kind, name, definition) for views, functions and triggers named `name`.
pub fn definitionSql(a: Allocator, kind: Kind, name: []const u8) Allocator.Error![]const u8 {
    switch (kind) {
        .postgres => {
            const parts = try unescapeName(a, name);
            const obj = try quoteLiteral(a, kind, parts.name);
            const schema_filter = if (parts.schema) |s|
                try std.fmt.allocPrint(a, "n.nspname = {s}", .{try quoteLiteral(a, kind, s)})
            else
                pg_user_ns;
            return std.fmt.allocPrint(a,
                \\select 'view' as kind, n.nspname || '.' || c.relname as name,
                \\  'CREATE ' || case c.relkind when 'm' then 'MATERIALIZED ' else '' end || 'VIEW ' ||
                \\  quote_ident(n.nspname) || '.' || quote_ident(c.relname) || E' AS\n' || pg_get_viewdef(c.oid, true) as definition
                \\from pg_class c join pg_namespace n on n.oid = c.relnamespace
                \\where c.relkind in ('v', 'm') and c.relname = {[obj]s} and {[sf]s}
                \\union all
                \\select case p.prokind when 'p' then 'procedure' else 'function' end, n.nspname || '.' || p.proname,
                \\  pg_get_functiondef(p.oid)
                \\from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                \\where p.prokind in ('f', 'p', 'w') and p.proname = {[obj]s} and {[sf]s}
                \\union all
                \\select 'trigger', n.nspname || '.' || c.relname || '.' || t.tgname,
                \\  pg_get_triggerdef(t.oid, true) || E';\n\n' || pg_get_functiondef(t.tgfoid)
                \\from pg_trigger t join pg_class c on c.oid = t.tgrelid join pg_namespace n on n.oid = c.relnamespace
                \\where not t.tgisinternal and t.tgname = {[obj]s} and {[sf]s}
                \\union all
                \\select 'type', n.nspname || '.' || t.typname,
                \\  'CREATE TYPE ' || quote_ident(n.nspname) || '.' || quote_ident(t.typname) || ' AS ENUM (' ||
                \\  (select string_agg(quote_literal(e.enumlabel), ', ' order by e.enumsortorder) from pg_enum e where e.enumtypid = t.oid) || ')'
                \\from pg_type t join pg_namespace n on n.oid = t.typnamespace
                \\where t.typtype = 'e' and t.typname = {[obj]s} and {[sf]s}
            , .{ .obj = obj, .sf = schema_filter });
        },
        .mysql => {
            const parts = try unescapeName(a, name);
            const schema_expr = if (parts.schema) |s| try quoteLiteral(a, kind, s) else "database()";
            const lit = try quoteLiteral(a, kind, parts.name);
            return std.fmt.allocPrint(a,
                \\select 'view' as kind, table_name as name, concat('CREATE VIEW ', table_name, ' AS\n', view_definition) as definition
                \\from information_schema.views where table_schema = {[s]s} and table_name = {[n]s}
                \\union all
                \\select lower(r.routine_type), r.routine_name,
                \\  concat('CREATE ', r.routine_type, ' ', r.routine_name, '(',
                \\    coalesce((select group_concat(concat_ws(' ', p.parameter_mode, p.parameter_name, p.dtd_identifier)
                \\       order by p.ordinal_position separator ', ')
                \\     from information_schema.parameters p
                \\     where p.specific_schema = r.routine_schema and p.specific_name = r.specific_name
                \\       and p.ordinal_position > 0), ''), ')',
                \\    if(r.routine_type = 'FUNCTION', concat(' RETURNS ', r.dtd_identifier), ''), '\n', r.routine_definition)
                \\from information_schema.routines r where r.routine_schema = {[s]s} and r.routine_name = {[n]s}
                \\union all
                \\select 'trigger', trigger_name,
                \\  concat('CREATE TRIGGER ', trigger_name, ' ', action_timing, ' ', event_manipulation, ' ON ',
                \\    event_object_table, ' FOR EACH ROW\n', action_statement)
                \\from information_schema.triggers where trigger_schema = {[s]s} and trigger_name = {[n]s}
            , .{ .s = schema_expr, .n = lit });
        },
        .sqlite => {
            const parts = try unescapeName(a, name);
            const catalog = if (parts.schema) |s|
                try std.fmt.allocPrint(a, "{s}.sqlite_schema", .{try quoteIdent(a, kind, s)})
            else
                "sqlite_schema";
            return std.fmt.allocPrint(a,
                \\select type as kind, name, sql as definition from {s}
                \\where type in ('view', 'trigger') and name = {s} and sql is not null
            , .{ catalog, try quoteLiteral(a, kind, parts.name) });
        },
        .clickhouse => {
            const parts = try unescapeName(a, name);
            return std.fmt.allocPrint(a,
                \\select 'view' as kind, name,
                \\  create_table_query as definition
                \\from system.tables where {[w]s} and engine in ('View', 'MaterializedView', 'LiveView')
                \\union all
                \\select 'function', name, create_query from system.functions
                \\where origin = 'SQLUserDefined' and name = {[n]s}
            , .{ .w = try chWhereParts(a, parts, "name"), .n = try quoteLiteral(a, kind, parts.name) });
        },
    }
}

/// Resolve a selected PostgreSQL row by OID, so overloaded routines and
/// triggers with the same name on different tables remain distinct.
pub fn definitionSqlForOid(a: Allocator, obj: Object, oid_text: []const u8) (Allocator.Error || error{InvalidOid})![]const u8 {
    const oid = std.fmt.parseInt(u32, oid_text, 10) catch return error.InvalidOid;
    return switch (obj) {
        .views => std.fmt.allocPrint(a,
            \\select 'view', n.nspname || '.' || c.relname,
            \\  'CREATE ' || case c.relkind when 'm' then 'MATERIALIZED ' else '' end || 'VIEW ' ||
            \\  quote_ident(n.nspname) || '.' || quote_ident(c.relname) || E' AS\n' || pg_get_viewdef(c.oid, true)
            \\from pg_class c join pg_namespace n on n.oid = c.relnamespace
            \\where c.oid = {d} and c.relkind in ('v', 'm')
        , .{oid}),
        .functions => std.fmt.allocPrint(a,
            \\select case p.prokind when 'p' then 'procedure' when 'a' then 'aggregate' else 'function' end,
            \\  n.nspname || '.' || p.proname,
            \\  case when p.prokind = 'a' then '-- aggregate definition is not available' else pg_get_functiondef(p.oid) end
            \\from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            \\where p.oid = {d}
        , .{oid}),
        .triggers => std.fmt.allocPrint(a,
            \\select 'trigger', n.nspname || '.' || c.relname || '.' || t.tgname,
            \\  pg_get_triggerdef(t.oid, true) || E';\n\n' || pg_get_functiondef(t.tgfoid)
            \\from pg_trigger t join pg_class c on c.oid = t.tgrelid join pg_namespace n on n.oid = c.relnamespace
            \\where t.oid = {d} and not t.tgisinternal
        , .{oid}),
        else => error.InvalidOid,
    };
}

pub fn definitionSqlForObject(a: Allocator, kind: Kind, obj: Object, name: []const u8, selected_kind: []const u8) Allocator.Error![]const u8 {
    return switch (kind) {
        .postgres => definitionSql(a, kind, name),
        .sqlite => {
            const parts = try unescapeName(a, name);
            const lit = try quoteLiteral(a, kind, parts.name);
            return std.fmt.allocPrint(
                a,
                "select type as kind, name, sql as definition from sqlite_schema where type = '{s}' and name = {s} and sql is not null",
                .{ if (obj == .triggers) @as([]const u8, "trigger") else "view", lit },
            );
        },
        .mysql => switch (obj) {
            .views, .functions, .triggers => blk: {
                const parts = try unescapeName(a, name);
                const lit = try quoteLiteral(a, kind, parts.name);
                const mysql_schema = if (parts.schema) |s| try quoteLiteral(a, kind, s) else "database()";
                break :blk switch (obj) {
                    .views => std.fmt.allocPrint(a,
                        \\select 'view' as kind, table_name as name,
                        \\  concat('CREATE VIEW ', table_name, ' AS\n', view_definition) as definition
                        \\from information_schema.views where table_schema = {s} and table_name = {s}
                    , .{ mysql_schema, lit }),
                    .functions => std.fmt.allocPrint(a,
                        \\select lower(r.routine_type) as kind, r.routine_name as name,
                        \\  concat('CREATE ', r.routine_type, ' ', r.routine_name, '(',
                        \\    coalesce((select group_concat(concat_ws(' ', p.parameter_mode, p.parameter_name, p.dtd_identifier)
                        \\       order by p.ordinal_position separator ', ')
                        \\     from information_schema.parameters p
                        \\     where p.specific_schema = r.routine_schema and p.specific_name = r.specific_name
                        \\       and p.ordinal_position > 0), ''), ')',
                        \\    if(r.routine_type = 'FUNCTION', concat(' RETURNS ', r.dtd_identifier), ''), '\n', r.routine_definition) as definition
                        \\from information_schema.routines r where r.routine_schema = {s} and r.routine_name = {s}
                        \\  and lower(r.routine_type) = {s}
                    , .{ mysql_schema, lit, try quoteLiteral(a, kind, selected_kind) }),
                    .triggers => std.fmt.allocPrint(a,
                        \\select 'trigger' as kind, trigger_name as name,
                        \\  concat('CREATE TRIGGER ', trigger_name, ' ', action_timing, ' ', event_manipulation, ' ON ',
                        \\    event_object_table, ' FOR EACH ROW\n', action_statement) as definition
                        \\from information_schema.triggers where trigger_schema = {s} and trigger_name = {s}
                    , .{ mysql_schema, lit }),
                    else => unreachable,
                };
            },
            else => definitionSql(a, kind, name),
        },
        .clickhouse => switch (obj) {
            .views => std.fmt.allocPrint(a,
                \\select 'view' as kind, name, create_table_query as definition
                \\from system.tables where {s} and engine in ('View', 'MaterializedView', 'LiveView')
            , .{try chWhere(a, name, "name")}),
            .functions => blk: {
                const parts = try unescapeName(a, name);
                const lit = try quoteLiteral(a, kind, parts.name);
                break :blk std.fmt.allocPrint(a,
                    \\select 'function' as kind, name, create_query as definition
                    \\from system.functions where origin = 'SQLUserDefined' and name = {s}
                , .{lit});
            },
            else => definitionSql(a, kind, name),
        },
    };
}

/// (name, kind) pairs for /def; source bodies are fetched only on selection.
pub fn definitionCompletionSql(kind: Kind) []const u8 {
    return switch (kind) {
        .postgres =>
        \\select n.nspname || '.' || c.relname as name, 'view' as kind
        \\from pg_class c join pg_namespace n on n.oid = c.relnamespace
        \\where c.relkind in ('v', 'm') and
        ++ pg_user_ns ++
            \\
            \\union all
            \\select distinct n.nspname || '.' || p.proname,
            \\  case p.prokind when 'p' then 'procedure' else 'function' end
            \\from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            \\where p.prokind in ('f', 'p', 'w') and
        ++ pg_user_ns ++
            \\
            \\union all
            \\select distinct n.nspname || '.' || t.tgname, 'trigger'
            \\from pg_trigger t join pg_class c on c.oid = t.tgrelid
            \\  join pg_namespace n on n.oid = c.relnamespace
            \\where not t.tgisinternal and
        ++ pg_user_ns ++
            \\
            \\union all
            \\select n.nspname || '.' || t.typname, 'type'
            \\from pg_type t join pg_namespace n on n.oid = t.typnamespace
            \\where t.typtype = 'e' and
        ++ pg_user_ns ++
            \\
            \\order by 1, 2
        ,
        .mysql =>
        \\select table_name as name, 'view' as kind from information_schema.views where table_schema = database()
        \\union all
        \\select routine_name, lower(routine_type) from information_schema.routines where routine_schema = database()
        \\union all
        \\select trigger_name, 'trigger' from information_schema.triggers where trigger_schema = database()
        \\order by 1, 2
        ,
        .sqlite =>
        \\select name, type as kind from sqlite_schema
        \\where type in ('view', 'trigger') and sql is not null order by name
        ,
        .clickhouse =>
        \\select name, 'view' as kind from system.tables
        \\where database = currentDatabase() and engine in ('View', 'MaterializedView', 'LiveView')
        \\union all
        \\select name, 'function' from system.functions where origin = 'SQLUserDefined'
        \\order by 1, 2
        ,
    };
}

/// (table, column) pairs for autocompletion.
pub fn completionSql(kind: Kind) []const u8 {
    return switch (kind) {
        .postgres =>
        \\select case when n.nspname = any(current_schemas(false)) then c.relname else n.nspname || '.' || c.relname end,
        \\  a.attname
        \\from pg_class c
        \\  join pg_namespace n on n.oid = c.relnamespace
        \\  left join pg_attribute a on a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
        \\where c.relkind in ('r', 'p', 'v', 'm', 'f') and
        ++ pg_user_ns ++
            \\
            \\order by 1, a.attnum
        ,
        .mysql =>
        \\select table_name, column_name from information_schema.columns
        \\where table_schema = database() order by table_name, ordinal_position
        ,
        .sqlite =>
        \\select m.name, p.name from sqlite_schema m join pragma_table_info(m.name) p
        \\where m.type in ('table', 'view') and m.name not like 'sqlite\_%' escape '\'
        \\order by m.name, p.cid
        ,
        .clickhouse =>
        \\select table, name from system.columns
        \\where database = currentDatabase() order by table, position
        ,
    };
}

/// SQL listing databases (MySQL) or schemas (PostgreSQL) for `/databases`.
pub fn databasesSql(kind: Kind) ?[]const u8 {
    return switch (kind) {
        .postgres => "select datname as database, pg_size_pretty(pg_database_size(datname)) as size from pg_database where not datistemplate order by 1",
        .mysql => "show databases",
        .sqlite => "select name, file from pragma_database_list",
        .clickhouse => "select name as database, engine from system.databases order by name",
    };
}

pub const Order = struct {
    column: []const u8,
    descending: bool = false,
};

pub fn browseSql(
    a: Allocator,
    kind: Kind,
    table: []const u8,
    filter: ?[]const u8,
    order: ?Order,
    limit: usize,
    offset: usize,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "select * from {s}", .{try quoteName(a, kind, table)});
    if (filter) |f| {
        if (std.mem.trim(u8, f, " \t").len > 0) try out.print(a, " where {s}", .{f});
    }
    if (order) |o| {
        try out.print(a, " order by {s}{s}", .{ try quoteIdent(a, kind, o.column), if (o.descending) " desc" else "" });
    }
    try out.print(a, " limit {d} offset {d}", .{ limit, offset });
    return out.items;
}

/// Primary key column names of `table`, in key order.
pub fn primaryKeySql(a: Allocator, kind: Kind, table: []const u8) Allocator.Error![]const u8 {
    return switch (kind) {
        .postgres => std.fmt.allocPrint(a,
            \\select a.attname from pg_index i
            \\  join pg_attribute a on a.attrelid = i.indrelid and a.attnum = any(i.indkey)
            \\where i.indrelid = {s}::regclass and i.indisprimary
            \\order by array_position(i.indkey::int2[], a.attnum)
        , .{try quoteLiteral(a, kind, try quoteName(a, kind, table))}),
        .mysql => blk: {
            const parts = try unescapeName(a, table);
            break :blk std.fmt.allocPrint(a,
                \\select column_name from information_schema.key_column_usage
                \\where table_schema = {s} and table_name = {s} and constraint_name = 'PRIMARY'
                \\order by ordinal_position
            , .{ if (parts.schema) |s| try quoteLiteral(a, kind, s) else "database()", try quoteLiteral(a, kind, parts.name) });
        },
        .sqlite => std.fmt.allocPrint(a,
            \\select name from pragma_table_info({s}) where pk > 0 order by pk
        , .{try sqlitePragmaArgs(a, table)}),
        // Row deletion is disabled for ClickHouse (no point deletes); no key needed.
        .clickhouse => a.dupe(u8, "select 1 where 0"),
    };
}

/// Columns participating in unique indexes other than the primary key.
pub fn uniqueKeySql(a: Allocator, kind: Kind, table: []const u8) Allocator.Error![]const u8 {
    return switch (kind) {
        .postgres => std.fmt.allocPrint(a,
            \\select distinct a.attname from pg_index i
            \\  join lateral unnest(i.indkey) with ordinality as k(attnum, pos) on k.pos <= i.indnkeyatts
            \\  join pg_attribute a on a.attrelid = i.indrelid and a.attnum = k.attnum
            \\where i.indrelid = {s}::regclass and i.indisunique and not i.indisprimary
            \\order by 1
        , .{try quoteLiteral(a, kind, try quoteName(a, kind, table))}),
        .mysql => blk: {
            const parts = try unescapeName(a, table);
            break :blk std.fmt.allocPrint(a,
                \\select distinct column_name from information_schema.statistics
                \\where table_schema = {s} and table_name = {s}
                \\  and non_unique = 0 and index_name <> 'PRIMARY' and column_name is not null
                \\order by 1
            , .{ if (parts.schema) |s| try quoteLiteral(a, kind, s) else "database()", try quoteLiteral(a, kind, parts.name) });
        },
        .sqlite => std.fmt.allocPrint(a,
            \\select distinct ii.name from pragma_index_list({s}) il
            \\  join pragma_index_info(il.name, il."schema") ii
            \\where il."unique" = 1 and il.origin <> 'pk' and ii.name is not null
            \\order by 1
        , .{try sqlitePragmaArgs(a, table)}),
        .clickhouse => a.dupe(u8, "select 1 where 0"),
    };
}

/// Constraint id, source column, target schema, target table, target column.
pub fn foreignKeySql(a: Allocator, kind: Kind, table: []const u8) Allocator.Error!?[]const u8 {
    return switch (kind) {
        .postgres => try std.fmt.allocPrint(a,
            \\select c.oid::text, src.attname, target_ns.nspname, target.relname, dst.attname
            \\from pg_constraint c
            \\join pg_class target on target.oid = c.confrelid
            \\join pg_namespace target_ns on target_ns.oid = target.relnamespace
            \\join lateral unnest(c.conkey, c.confkey) with ordinality as k(src_num, dst_num, pos) on true
            \\join pg_attribute src on src.attrelid = c.conrelid and src.attnum = k.src_num
            \\join pg_attribute dst on dst.attrelid = c.confrelid and dst.attnum = k.dst_num
            \\where c.contype = 'f' and c.conrelid = {s}::regclass
            \\order by c.oid, k.pos
        , .{try quoteLiteral(a, kind, try quoteName(a, kind, table))}),
        .mysql => blk: {
            const parts = try unescapeName(a, table);
            break :blk try std.fmt.allocPrint(a,
                \\select constraint_name, column_name, referenced_table_schema, referenced_table_name, referenced_column_name
                \\from information_schema.key_column_usage
                \\where table_schema = {s} and table_name = {s} and referenced_table_name is not null
                \\order by constraint_name, ordinal_position
            , .{ if (parts.schema) |s| try quoteLiteral(a, kind, s) else "database()", try quoteLiteral(a, kind, parts.name) });
        },
        .sqlite => try std.fmt.allocPrint(a,
            \\select cast(f.id as text), f."from", coalesce(f."schema", ''), f."table",
            \\  coalesce(nullif(f."to", ''), (select p.name from pragma_table_info(f."table", f."schema") p where p.pk = f.seq + 1))
            \\from pragma_foreign_key_list({s}) f
            \\order by f.id, f.seq
        , .{try sqlitePragmaArgs(a, table)}),
        .clickhouse => null,
    };
}

/// Fetch the one row identified by all columns of a foreign key.
pub fn foreignRowSql(a: Allocator, kind: Kind, target: []const u8, columns: []const []const u8, values: []const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "select * from {s} where ", .{try quoteName(a, kind, target)});
    for (columns, values, 0..) |col, value, i| {
        if (i > 0) try out.appendSlice(a, " and ");
        try out.print(a, "{s} = {s}", .{ try quoteIdent(a, kind, col), try quoteLiteral(a, kind, value) });
    }
    try out.appendSlice(a, " limit 1");
    return out.items;
}

/// `DELETE FROM table WHERE pk1 = v1 AND …` for one row. Values are passed as
/// literals (the server casts them to the column types); NULL becomes IS NULL.
pub fn deleteRowSql(
    a: Allocator,
    kind: Kind,
    table: []const u8,
    key_columns: []const []const u8,
    key_values: []const ?[]const u8,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "DELETE FROM {s} WHERE ", .{try quoteName(a, kind, table)});
    for (key_columns, key_values, 0..) |col, value, i| {
        if (i > 0) try out.appendSlice(a, " AND ");
        try out.appendSlice(a, try quoteIdent(a, kind, col));
        if (value) |v| {
            try out.print(a, " = {s}", .{try quoteLiteral(a, kind, v)});
        } else {
            try out.appendSlice(a, " IS NULL");
        }
    }
    return out.items;
}

pub const UpdateKey = struct {
    column: []const u8,
    value: []const u8,
    sqlite_integer: bool = false,
};

/// Update one cell using the original primary key, including every composite-key column.
pub fn updateCellSql(a: Allocator, kind: Kind, table: []const u8, column: []const u8, value: ?[]const u8, keys: []const UpdateKey) Allocator.Error![]const u8 {
    std.debug.assert(keys.len > 0);
    var out: std.ArrayList(u8) = .empty;
    const literal = if (value) |v| try updateLiteral(a, kind, v) else "NULL";
    try out.print(a, "UPDATE {s} SET {s} = {s} WHERE ", .{ try quoteName(a, kind, table), try quoteIdent(a, kind, column), literal });
    for (keys, 0..) |key, i| {
        if (i > 0) try out.appendSlice(a, " AND ");
        const col = try quoteIdent(a, kind, key.column);
        switch (kind) {
            // Comparing the protocol's text as bytes avoids numeric comparison through DOUBLE.
            .mysql => try out.print(a, "{s} = {s} AND CAST({s} AS BINARY) = {s}", .{ col, try updateLiteral(a, kind, key.value), col, try hexLiteral(a, key.value) }),
            .sqlite => {
                const v = try updateLiteral(a, kind, key.value);
                if (key.sqlite_integer) {
                    try out.print(a, "{s} = CAST({s} AS INTEGER) AND typeof({s}) = 'integer'", .{ col, v, col });
                } else {
                    try out.print(a, "{s} = {s} AND typeof({s}) = 'text'", .{ col, v, col });
                }
            },
            .postgres => try out.print(a, "{s} = {s}", .{ col, try updateLiteral(a, kind, key.value) }),
            .clickhouse => unreachable,
        }
    }
    return out.items;
}

fn hexLiteral(a: Allocator, value: []const u8) Allocator.Error![]const u8 {
    const digits = "0123456789abcdef";
    const hex_len = std.math.mul(usize, value.len, 2) catch return error.OutOfMemory;
    const out = try a.alloc(u8, std.math.add(usize, hex_len, 3) catch return error.OutOfMemory);
    out[0] = 'X';
    out[1] = '\'';
    var pos: usize = 2;
    for (value) |byte| {
        out[pos] = digits[byte >> 4];
        out[pos + 1] = digits[byte & 0x0f];
        pos += 2;
    }
    out[pos] = '\'';
    return out;
}

fn updateLiteral(a: Allocator, kind: Kind, value: []const u8) Allocator.Error![]const u8 {
    // Keep literal contents independent of the server's backslash escape settings.
    if (kind == .mysql and std.mem.indexOfAny(u8, value, "\\\x00") != null)
        return std.fmt.allocPrint(a, "CONVERT({s} USING utf8mb4)", .{try hexLiteral(a, value)});
    if (kind == .sqlite and std.mem.indexOfScalar(u8, value, 0) != null)
        return std.fmt.allocPrint(a, "CAST({s} AS TEXT)", .{try hexLiteral(a, value)});
    return quoteLiteral(a, kind, value);
}

pub fn countSql(a: Allocator, kind: Kind, table: []const u8, filter: ?[]const u8) Allocator.Error![]const u8 {
    const where: []const u8 = if (filter) |f|
        (if (std.mem.trim(u8, f, " \t").len > 0) try std.fmt.allocPrint(a, " where {s}", .{f}) else "")
    else
        "";
    return std.fmt.allocPrint(a, "select count(*) from {s}{s}", .{ try quoteName(a, kind, table), where });
}

pub const Name = struct {
    schema: ?[]const u8,
    name: []const u8,
};

fn splitNameRaw(s: []const u8) Name {
    var in_quote: u8 = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (in_quote != 0) {
            if (c == in_quote) {
                if (i + 1 < s.len and s[i + 1] == in_quote) {
                    i += 1;
                } else {
                    in_quote = 0;
                }
            }
        } else if (c == '"' or c == '`') {
            in_quote = c;
        } else if (c == '.') {
            return .{ .schema = s[0..i], .name = s[i + 1 ..] };
        }
    }
    return .{ .schema = null, .name = s };
}

/// Splits `schema.table`; names already quoted by the user are unwrapped.
pub fn splitName(s: []const u8) Name {
    const raw = splitNameRaw(s);
    return .{
        .schema = if (raw.schema) |sc| unquote(sc) else null,
        .name = unquote(raw.name),
    };
}

fn unquote(s: []const u8) []const u8 {
    if (s.len >= 2 and (s[0] == '"' or s[0] == '`') and s[s.len - 1] == s[0]) return s[1 .. s.len - 1];
    return s;
}

fn unescapePart(a: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (raw.len >= 2 and (raw[0] == '"' or raw[0] == '`') and raw[raw.len - 1] == raw[0]) {
        const q = raw[0];
        const inner = raw[1 .. raw.len - 1];
        if (std.mem.indexOfScalar(u8, inner, q) == null) return inner;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < inner.len) : (i += 1) {
            if (inner[i] == q and i + 1 < inner.len and inner[i + 1] == q) i += 1;
            try out.append(a, inner[i]);
        }
        return out.items;
    }
    return raw;
}

fn unescapeName(a: Allocator, s: []const u8) Allocator.Error!Name {
    const raw = splitNameRaw(s);
    return .{
        .schema = if (raw.schema) |sc| try unescapePart(a, sc) else null,
        .name = try unescapePart(a, raw.name),
    };
}

fn sqlitePragmaArgs(a: Allocator, table: []const u8) Allocator.Error![]const u8 {
    const parts = try unescapeName(a, table);
    const name = try quoteLiteral(a, .sqlite, parts.name);
    const schema = parts.schema orelse return name;
    return std.fmt.allocPrint(a, "{s}, {s}", .{ name, try quoteLiteral(a, .sqlite, schema) });
}

/// Quotes a possibly schema-qualified name.
pub fn quoteName(a: Allocator, kind: Kind, name: []const u8) Allocator.Error![]const u8 {
    const parts = try unescapeName(a, name);
    const n = try quoteIdent(a, kind, parts.name);
    if (parts.schema) |s| return std.fmt.allocPrint(a, "{s}.{s}", .{ try quoteIdent(a, kind, s), n });
    return n;
}

pub fn quoteIdent(a: Allocator, kind: Kind, ident: []const u8) Allocator.Error![]const u8 {
    const q: u8 = if (kind == .mysql or kind == .clickhouse) '`' else '"';
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, q);
    for (ident) |c| {
        if (c == q) try out.append(a, q);
        try out.append(a, c);
    }
    try out.append(a, q);
    return out.items;
}

pub fn quoteLiteral(a: Allocator, kind: Kind, s: []const u8) Allocator.Error![]const u8 {
    // Escape backslashes for dialects where they extend string literals, and
    // use PostgreSQL's E'' form so the result is independent of
    // standard_conforming_strings.
    const escape_backslash = kind == .mysql or kind == .clickhouse or
        (kind == .postgres and std.mem.indexOfScalar(u8, s, '\\') != null);
    var out: std.ArrayList(u8) = .empty;
    if (kind == .postgres and escape_backslash) try out.append(a, 'E');
    try out.append(a, '\'');
    for (s) |c| {
        if (c == '\'') try out.append(a, '\'');
        if (c == '\\' and escape_backslash) try out.append(a, '\\');
        try out.append(a, c);
    }
    try out.append(a, '\'');
    return out.items;
}

const testing = std.testing;

test "delete row sql" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        "DELETE FROM \"sales\".\"orders\" WHERE \"id\" = '42' AND \"part\" IS NULL",
        try deleteRowSql(a, .postgres, "sales.orders", &.{ "id", "part" }, &.{ "42", null }),
    );
    try testing.expectEqualStrings(
        "DELETE FROM `t` WHERE `name` = 'O''Brien\\\\'",
        try deleteRowSql(a, .mysql, "t", &.{"name"}, &.{"O'Brien\\"}),
    );
}

test "update cell quotes table, column, values and original primary key" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        "UPDATE \"sales\".\"orders\" SET \"note\" = E'O''Brien\\\\' WHERE \"tenant\" = 'a' AND \"id\" = '42'",
        try updateCellSql(a, .postgres, "sales.orders", "note", "O'Brien\\", &.{ .{ .column = "tenant", .value = "a" }, .{ .column = "id", .value = "42" } }),
    );
    try testing.expectEqualStrings(
        "UPDATE `orders` SET `note` = CONVERT(X'615c27' USING utf8mb4) WHERE `id` = '42' AND CAST(`id` AS BINARY) = X'3432'",
        try updateCellSql(a, .mysql, "orders", "note", "a\\'", &.{.{ .column = "id", .value = "42" }}),
    );
    try testing.expectEqualStrings(
        "UPDATE \"orders\" SET \"note\" = NULL WHERE \"id\" = CAST('42' AS INTEGER) AND typeof(\"id\") = 'integer'",
        try updateCellSql(a, .sqlite, "orders", "note", null, &.{.{ .column = "id", .value = "42", .sqlite_integer = true }}),
    );
}

test "foreign key catalog queries cover server dialects" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pg = (try foreignKeySql(a, .postgres, "sales.orders")).?;
    try testing.expect(std.mem.indexOf(u8, pg, "c.conrelid = '\"sales\".\"orders\"'::regclass") != null);
    try testing.expect(std.mem.indexOf(u8, pg, "unnest(c.conkey, c.confkey)") != null);
    const mysql = (try foreignKeySql(a, .mysql, "shop.orders")).?;
    try testing.expect(std.mem.indexOf(u8, mysql, "table_schema = 'shop'") != null);
    try testing.expect(std.mem.indexOf(u8, mysql, "referenced_table_name is not null") != null);
    try testing.expect((try foreignKeySql(a, .clickhouse, "orders")) == null);
}

test "quoting" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("\"public\".\"Us\"\"ers\"", try quoteName(a, .postgres, "public.Us\"ers"));
    try testing.expectEqualStrings("`my.table`", try quoteName(a, .mysql, "`my.table`"));
    try testing.expectEqualStrings("'it''s'", try quoteLiteral(a, .postgres, "it's"));
    try testing.expectEqualStrings("E'\\\\''; DROP TABLE x; --'", try quoteLiteral(a, .postgres, "\\'; DROP TABLE x; --"));
    try testing.expectEqualStrings("'\\''; DROP TABLE x; --'", try quoteLiteral(a, .sqlite, "\\'; DROP TABLE x; --"));
    const injected_delete = try deleteRowSql(a, .postgres, "t", &.{"name"}, &.{"\\'; DROP TABLE x; --"});
    try testing.expect(std.mem.indexOf(u8, injected_delete, "= E'\\\\''; DROP TABLE x; --'") != null);
    try testing.expectEqualStrings("X'00abff'", try hexLiteral(a, &.{ 0x00, 0xab, 0xff }));
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    const hex = try hexLiteral(failing.allocator(), &.{ 0x00, 0xab, 0xff });
    defer failing.allocator().free(hex);
    try testing.expectEqualStrings("X'00abff'", hex);
    try testing.expectEqual(@as(usize, 1), failing.allocations);
    try testing.expectEqualStrings(
        "select * from \"t\" where id > 3 order by \"name\" desc limit 100 offset 200",
        try browseSql(a, .sqlite, "t", "id > 3", .{ .column = "name", .descending = true }, 100, 200),
    );
    try testing.expectEqualStrings(
        "select count(*) from \"t\" where id > 3",
        try countSql(a, .sqlite, "t", "id > 3"),
    );
}

test "selected definition resolves by PostgreSQL OID" {
    const a = testing.allocator;
    const sql = try definitionSqlForOid(a, .functions, "42");
    defer a.free(sql);
    try testing.expect(std.mem.indexOf(u8, sql, "where p.oid = 42") != null);
    try testing.expectError(error.InvalidOid, definitionSqlForOid(a, .triggers, "42; drop table x"));
}

test "selected definition filters object kind" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sql = try definitionSqlForObject(a, .sqlite, .triggers, "audit", "");
    try testing.expect(std.mem.indexOf(u8, sql, "type = 'trigger'") != null);
    const mysql = try definitionSqlForObject(a, .mysql, .functions, "calculate", "procedure");
    try testing.expect(std.mem.indexOf(u8, mysql, "lower(r.routine_type) = 'procedure'") != null);
    const clickhouse = try definitionSqlForObject(a, .clickhouse, .views, "report", "View");
    try testing.expect(std.mem.indexOf(u8, clickhouse, "engine in ('View', 'MaterializedView', 'LiveView')") != null);
    const general_clickhouse = try definitionSql(a, .clickhouse, "report");
    try testing.expect(std.mem.indexOf(u8, general_clickhouse, "engine in ('View', 'MaterializedView', 'LiveView')") != null);
    const quoted_clickhouse = try definitionSql(a, .clickhouse, "`a.b`");
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, quoted_clickhouse, "name = 'a.b'"));
    try testing.expect(std.mem.indexOf(u8, quoted_clickhouse, "database = currentDatabase() and name = 'a.b'") != null);
    const schema_clickhouse = try definitionSql(a, .clickhouse, "`my-db`.`a.b`");
    try testing.expect(std.mem.indexOf(u8, schema_clickhouse, "database = 'my-db' and name = 'a.b'") != null);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, schema_clickhouse, "name = 'a.b'"));
    const trigger = try definitionSql(a, .postgres, "public.audit_orders");
    try testing.expect(std.mem.indexOf(u8, trigger, "pg_get_functiondef(t.tgfoid)") != null);
}

test "quoted identifiers and schema-qualified MySQL/SQLite metadata queries unescape properly" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Escaped quotes inside quoted identifiers must not be double-escaped.
    try testing.expectEqualStrings("\"a\"\"b\"", try quoteName(a, .postgres, "\"a\"\"b\""));
    try testing.expectEqualStrings("`a``b`", try quoteName(a, .mysql, "`a``b`"));
    try testing.expectEqualStrings("\"my.schema\".\"a\"\"b\"", try quoteName(a, .postgres, "\"my.schema\".\"a\"\"b\""));

    // MySQL metadata queries must honor explicit schema prefixes.
    const my_desc = try describeSql(a, .mysql, "shop.orders");
    for (my_desc) |q| {
        try testing.expect(std.mem.indexOf(u8, q, "table_schema = 'shop'") != null);
        try testing.expect(std.mem.indexOf(u8, q, "table_name = 'orders'") != null);
    }
    const my_pk = try primaryKeySql(a, .mysql, "shop.orders");
    try testing.expect(std.mem.indexOf(u8, my_pk, "table_schema = 'shop'") != null);
    const my_uq = try uniqueKeySql(a, .mysql, "shop.orders");
    try testing.expect(std.mem.indexOf(u8, my_uq, "table_schema = 'shop'") != null);
    const my_def = try definitionSql(a, .mysql, "shop.active_orders");
    try testing.expect(std.mem.indexOf(u8, my_def, "table_schema = 'shop' and table_name = 'active_orders'") != null);

    // SQLite metadata queries must unwrap quoted table names before quoting as string literals.
    const sq_desc = try describeSql(a, .sqlite, "\"My Table\"");
    try testing.expect(std.mem.indexOf(u8, sq_desc[0], "pragma_table_info('My Table')") != null);
    try testing.expect(std.mem.indexOf(u8, try primaryKeySql(a, .sqlite, "\"My Table\""), "pragma_table_info('My Table')") != null);
    try testing.expect(std.mem.indexOf(u8, try uniqueKeySql(a, .sqlite, "\"My Table\""), "pragma_index_list('My Table')") != null);
    try testing.expect(std.mem.indexOf(u8, (try foreignKeySql(a, .sqlite, "\"a\"\"b\"")).?, "pragma_foreign_key_list('a\"b')") != null);
}
