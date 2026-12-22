-- pg_dbml.sql — PostgreSQL → DBML exporter.
--
-- Run standalone to export the whole database:
--     psql --no-psqlrc -tA -f pg_dbml.sql mydb > mydb.dbml
--
-- Optional psql variables (defaults keep the export of everything):
--     pg_dbml_schemas     comma-separated schema names to export, '' = all
--                         e.g.  psql -v pg_dbml_schemas=public,app -f pg_dbml.sql
--     pg_dbml_partitions  'hide' (default): export a partitioned table once, without
--                         its partitions; 'show': export every partition as a table too
--                         e.g.  psql -v pg_dbml_partitions=show -f pg_dbml.sql
-- Relationships are only emitted when both tables are exported, so a schema filter
-- drops foreign keys that point outside the selected schemas.
\if :{?pg_dbml_schemas} \else \set pg_dbml_schemas '' \endif
\if :{?pg_dbml_partitions} \else \set pg_dbml_partitions 'hide' \endif

-- Security: resolve every function and operator below in pg_catalog only. Otherwise
-- anyone allowed to create objects in a schema on the search_path (public, up to
-- PostgreSQL 14) could plant a better matching overload - quote_ident(name) - and have
-- it run with the rights of whoever runs the export. It must stay the first statement,
-- and must itself be schema-qualified. As a result, types and sequences outside
-- pg_catalog are printed with their schema.
-- \gset swallows the result, so nothing but DBML is printed.
\set ON_ERROR_STOP on
SELECT
	pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', false) AS pg_dbml_search_path,
	pg_catalog.set_config('standard_conforming_strings', 'on', false) AS pg_dbml_strings
\gset

-- DBML escapes inside quotes with a backslash, where SQL doubles the quote. Identifiers
-- are therefore quoted by to_json(), and only when quote_ident() says they need it.

WITH
tables AS (
	SELECT
		n.nspname AS schema_name,
		c.relname AS table_name,
		CASE WHEN quote_ident(n.nspname) = n.nspname THEN n.nspname::text ELSE to_json(n.nspname::text)::text END
			|| '.' ||
		CASE WHEN quote_ident(c.relname) = c.relname THEN c.relname::text ELSE to_json(c.relname::text)::text END AS table_ident,
		c.oid AS table_oid,
		NULLIF(btrim(obj_description(c.oid, 'pg_class')), '') AS table_comment
	FROM pg_class AS c
	JOIN pg_namespace AS n ON n.oid = c.relnamespace
	-- 'p' is a partitioned table: the parent holds no rows itself, but it is the table
	-- the schema is designed around and the one foreign keys point at.
	WHERE c.relkind IN ('r', 'p')
	  AND n.nspname <> 'information_schema'
	  AND n.nspname !~ '^pg_'
	  AND (:'pg_dbml_schemas' = '' OR n.nspname = ANY (string_to_array(:'pg_dbml_schemas', ',')))
	  -- A partition is a storage detail of its parent; unless asked for, leave it out.
	  AND (:'pg_dbml_partitions' = 'show' OR NOT c.relispartition)
),
pk_columns AS (
	SELECT conrelid AS table_oid, unnest(conkey) AS attnum
	FROM pg_constraint
	WHERE contype = 'p'
	  AND conrelid IN (SELECT table_oid FROM tables)
),
unique_columns AS (
	SELECT DISTINCT conrelid AS table_oid, conkey[1] AS attnum
	FROM pg_constraint
	WHERE contype = 'u' AND array_length(conkey, 1) = 1
	  AND conrelid IN (SELECT table_oid FROM tables)
),
columns AS (
	SELECT
		t.table_oid,
		CASE WHEN quote_ident(a.attname) = a.attname THEN a.attname::text ELSE to_json(a.attname::text)::text END AS column_ident,
		a.attnum AS ordinal_position,
		-- Anchored patterns so a type modifier — timestamp(0) without time zone — is kept
		-- while the SQL spelling is shortened, and so type names that merely contain a
		-- mapped word (information_schema.character_data) are left alone.
		regexp_replace(
		regexp_replace(
		regexp_replace(
		regexp_replace(
		regexp_replace(
		regexp_replace(
		regexp_replace(
		regexp_replace(
		regexp_replace(
		regexp_replace(
			format_type(a.atttypid, a.atttypmod),
			'^timestamp(\(\d+\))? without time zone', 'timestamp\1'),
			'^timestamp(\(\d+\))? with time zone',    'timestamptz\1'),
			'^time(\(\d+\))? without time zone',      'time\1'),
			'^time(\(\d+\))? with time zone',         'timetz\1'),
			'^character varying',                     'varchar'),
			'^character($|\(|\[)',                    'char\1'),
			'^bit varying',                           'varbit'),
			'^double precision',                      'float8'),
			'^boolean($|\[)',                         'bool\1'),
			'^integer($|\[)',                         'int\1')
		AS data_type,
		NOT a.attnotnull AS is_nullable,
		-- pg_get_expr() renders the stored expression with Postgres noise: quoted
		-- function names, ::type casts and wrapping parens. Strip it here so the
		-- rendering below only has to decide literal vs. expression. The cast may be
		-- schema-qualified ('happy'::app.mood), so the schema goes with the type.
		-- String literals are matched first and put back untouched, so that text which
		-- merely looks like a cast ('a::b') survives.
		-- A generated column keeps its expression in pg_attrdef too, but that is not
		-- a default, so it is skipped.
		CASE WHEN a.attgenerated = '' THEN
			regexp_replace(
				regexp_replace(
					regexp_replace(pg_get_expr(d.adbin, d.adrelid), '(''(?:[^'']|'''')*'')|"([a-z][a-z0-9_]*)"(\()', '\1\2\3', 'g'),
					'(''(?:[^'']|'''')*'')|::(?:(?:"[^"]+"|[a-z_][a-z0-9_]*)\.)?(?:"[^"]+"|[a-z_][a-z0-9_ ]*)(?:\([^)]*\))?(?:\s+[a-z]+)*(?:\[\])*', '\1', 'g'
				),
				'^\(([^()]+)\)$', '\1'
			)
		END AS column_default,
		NULLIF(btrim(col_description(t.table_oid, a.attnum)), '') AS column_comment,
		pk.attnum IS NOT NULL AS is_pk,
		uq.attnum IS NOT NULL AS is_unique
	FROM tables AS t
	JOIN pg_attribute AS a ON a.attrelid = t.table_oid
	LEFT JOIN pg_attrdef AS d ON d.adrelid = t.table_oid AND d.adnum = a.attnum
	LEFT JOIN pk_columns AS pk ON pk.table_oid = t.table_oid AND pk.attnum = a.attnum
	LEFT JOIN unique_columns AS uq ON uq.table_oid = t.table_oid AND uq.attnum = a.attnum
	WHERE a.attnum > 0 AND NOT a.attisdropped
),
columns_dbml AS (
	SELECT
		table_oid,
		string_agg(
			format('  %s %s%s',
				column_ident,
				CASE WHEN data_type LIKE '% %' AND data_type NOT LIKE '%"%' THEN format('"%s"', data_type) ELSE replace(data_type, '""', E'\\"') END,
				CASE WHEN is_pk OR NOT is_nullable OR is_unique OR column_default IS NOT NULL OR column_comment IS NOT NULL
					THEN
						' [' ||
						concat_ws(', ',
							CASE WHEN is_pk THEN 'pk' END,
							CASE WHEN is_unique THEN 'unique' END,
							CASE WHEN NOT is_nullable THEN 'not null' END,
							CASE WHEN column_default IS NOT NULL
								-- DBML accepts a bare default only for a number, true/false/null or a
								-- string literal. Everything else — a function call, an operator
								-- expression, CURRENT_TIMESTAMP — has to be written as a backtick
								-- expression. A backtick cannot be escaped inside one, so an
								-- expression containing it is written as a string instead.
								THEN format('default: %s',
									CASE
										WHEN column_default ~ '^-?\d+(\.\d+)?$' THEN column_default
										-- Postgres stores a negative number as a quoted literal with a
										-- cast ('-1'::integer); on a numeric column it is still a number.
										WHEN column_default ~ '^''-?\d+(\.\d+)?''$'
											AND data_type ~ '^(smallint|int|bigint|numeric|decimal|real|float8)($|\()'
											THEN btrim(column_default, '''')
										WHEN lower(column_default) IN ('true', 'false', 'null') THEN lower(column_default)
										WHEN column_default ~ '^''([^'']|'''')*''$' OR column_default LIKE '%`%'
											THEN format(CASE WHEN default_text ~ E'[\n\r]' THEN '''''''%s''''''' ELSE '''%s''' END,
												replace(replace(default_text, E'\\', E'\\\\'), '''', E'\\'''))
										ELSE format('`%s`', column_default)
									END)
							END,
							CASE WHEN column_comment IS NOT NULL
								-- A DBML string escapes with a backslash, not by doubling: an
								-- apostrophe must be written \' — the SQL-style doubled form is a
								-- parse error — and a literal backslash must be doubled or it
								-- swallows the character after it.
								THEN format('note: %s',
									CASE WHEN column_comment ~ E'[\n\r]'
										THEN format('''''''%s''''''', replace(replace(column_comment, E'\\', E'\\\\'), '''', E'\\'''))
										ELSE format('''%s''', replace(replace(column_comment, E'\\', E'\\\\'), '''', E'\\'''))
									  END)
							  END
						)
						|| ']'
					ELSE ''
				END
			),
			E'\n'
			ORDER BY is_pk DESC, ordinal_position
		) AS columns_block
	FROM columns
	-- The text of a string literal without its SQL quoting; other defaults as they are
	CROSS JOIN LATERAL (
		SELECT CASE WHEN column_default ~ '^''([^'']|'''')*''$'
			THEN replace(substr(column_default, 2, length(column_default) - 2), '''''', '''')
			ELSE column_default
		END AS default_text
	) AS dt
	GROUP BY table_oid
),
indexes AS (
	SELECT
		t.table_oid,
		i.relname AS index_name,
		ix.indisprimary,
		ix.indisunique,
		am.amname AS index_type,
		ix.indnkeyatts AS key_count,
		k.columns_list,
		k.index_note
	FROM tables AS t
	JOIN pg_index AS ix ON ix.indrelid = t.table_oid
	JOIN pg_class AS i ON i.oid = ix.indexrelid
	JOIN pg_am AS am ON am.oid = i.relam
	-- Walk the index positions rather than joining pg_attribute: an expression key has
	-- no attribute (indkey = 0) and must be written as a backtick expression, and the
	-- INCLUDE columns that follow the key columns are not part of the key.
	-- A backtick cannot be escaped inside a backtick expression: it is replaced there by
	-- an apostrophe and the exact expression goes to the note.
	CROSS JOIN LATERAL (
		SELECT
			string_agg(
				CASE WHEN key.is_expression THEN format('`%s`', replace(key.def, '`', '''')) ELSE key.def END,
				', ' ORDER BY key.n
			) FILTER (WHERE key.n <= ix.indnkeyatts) AS columns_list,
			concat_ws('; ',
				'INCLUDE (' || string_agg(key.def, ', ' ORDER BY key.n) FILTER (WHERE key.n > ix.indnkeyatts) || ')',
				'expression: ' || string_agg(key.def, ', ' ORDER BY key.n) FILTER (WHERE key.is_expression AND key.def LIKE '%`%')
			) AS index_note
		FROM (
			SELECT
				s.n,
				ix.indkey[s.n - 1] = 0 AS is_expression,
				CASE WHEN ix.indkey[s.n - 1] = 0
					THEN pg_get_indexdef(ix.indexrelid, s.n, true)
					ELSE CASE WHEN quote_ident(a.attname) = a.attname THEN a.attname::text ELSE to_json(a.attname::text)::text END
				END AS def
			FROM generate_series(1, ix.indnatts) AS s(n)
			LEFT JOIN pg_attribute AS a ON a.attrelid = ix.indrelid AND a.attnum = ix.indkey[s.n - 1]
		) AS key
	) AS k
	WHERE NOT ix.indisprimary OR ix.indnkeyatts > 1
),
indexes_dbml AS (
	SELECT
		table_oid,
		format(E'\n  Indexes {\n    %s\n  }',
			string_agg(
				format('%s [%s]',
					CASE WHEN key_count > 1 THEN format('(%s)', columns_list) ELSE columns_list END,
					concat_ws(', ',
						CASE WHEN indisprimary THEN 'pk' END,
						format('type: %s', index_type),
						CASE WHEN indisunique AND NOT indisprimary THEN 'unique' END,
						format('name: %s', to_json(index_name::text)),
						CASE WHEN index_note <> ''
							THEN format(CASE WHEN index_note ~ E'[\n\r]' THEN 'note: ''''''%s''''''' ELSE 'note: ''%s''' END,
								replace(replace(index_note, E'\\', E'\\\\'), '''', E'\\'''))
						END
					)
				),
				E'\n    '
				ORDER BY indisprimary DESC, indisunique DESC, index_name
			)
		) AS indexes_block
	FROM indexes
	GROUP BY table_oid
),
fk_cols AS (
	SELECT
		con.oid AS con_oid,
		string_agg(CASE WHEN quote_ident(src.attname) = src.attname THEN src.attname::text ELSE to_json(src.attname::text)::text END, ', ' ORDER BY ordinality) AS src_cols,
		string_agg(CASE WHEN quote_ident(tgt.attname) = tgt.attname THEN tgt.attname::text ELSE to_json(tgt.attname::text)::text END, ', ' ORDER BY ordinality) AS tgt_cols
	FROM pg_constraint AS con
	CROSS JOIN LATERAL unnest(con.conkey, con.confkey) WITH ORDINALITY AS u(src_attnum, tgt_attnum, ordinality)
	JOIN pg_attribute AS src ON src.attrelid = con.conrelid  AND src.attnum = u.src_attnum
	JOIN pg_attribute AS tgt ON tgt.attrelid = con.confrelid AND tgt.attnum = u.tgt_attnum
	WHERE con.contype = 'f'
	GROUP BY con.oid
),
foreign_keys AS (
	-- Two constraints over the same columns are one relationship in DBML, and the
	-- parser rejects the repeat, so only the first by name is kept.
	SELECT DISTINCT ON (con.conrelid, con.confrelid, con.conkey, con.confkey)
		format(
			'Ref %s: %s.%s > %s.%s%s',
			CASE WHEN quote_ident(con.conname) = con.conname THEN con.conname::text ELSE to_json(con.conname::text)::text END,
			t1.table_ident,
			CASE WHEN array_length(con.conkey, 1) = 1 THEN fc.src_cols ELSE '(' || fc.src_cols || ')' END,
			t2.table_ident,
			CASE WHEN array_length(con.confkey, 1) = 1 THEN fc.tgt_cols ELSE '(' || fc.tgt_cols || ')' END,
			-- NO ACTION is the default and is left out
			' [' || NULLIF(concat_ws(', ',
				CASE con.confdeltype WHEN 'r' THEN 'delete: restrict' WHEN 'c' THEN 'delete: cascade'
					WHEN 'n' THEN 'delete: set null' WHEN 'd' THEN 'delete: set default' END,
				CASE con.confupdtype WHEN 'r' THEN 'update: restrict' WHEN 'c' THEN 'update: cascade'
					WHEN 'n' THEN 'update: set null' WHEN 'd' THEN 'update: set default' END
			), '') || ']'
		) AS ref_line,
		t1.schema_name,
		t1.table_name,
		con.conname AS constraint_name
	FROM pg_constraint AS con
	JOIN fk_cols AS fc ON fc.con_oid = con.oid
	-- Both ends must be exported tables, or the Ref would name a table that is not
	-- in the output.
	JOIN tables AS t1 ON t1.table_oid = con.conrelid
	JOIN tables AS t2 ON t2.table_oid = con.confrelid
	WHERE con.contype = 'f'
	  -- conparentid marks the copy of a partitioned table's constraint
	  -- that Postgres creates on every partition; the parent's one is enough.
	  AND con.conparentid = 0
	ORDER BY con.conrelid, con.confrelid, con.conkey, con.confkey, con.conname
),
enums AS (
	SELECT
		n.nspname AS schema_name,
		ty.typname AS enum_name,
		format(E'Enum %s.%s {\n%s\n}',
			CASE WHEN quote_ident(n.nspname) = n.nspname THEN n.nspname::text ELSE to_json(n.nspname::text)::text END,
			CASE WHEN quote_ident(ty.typname) = ty.typname THEN ty.typname::text ELSE to_json(ty.typname::text)::text END,
			string_agg('  ' || to_json(e.enumlabel::text)::text, E'\n' ORDER BY e.enumsortorder)
		) AS enum_block
	FROM pg_type AS ty
	JOIN pg_namespace AS n ON n.oid = ty.typnamespace
	JOIN pg_enum AS e ON e.enumtypid = ty.oid
	WHERE n.nspname <> 'information_schema'
	  AND n.nspname !~ '^pg_'
	  AND (:'pg_dbml_schemas' = '' OR n.nspname = ANY (string_to_array(:'pg_dbml_schemas', ',')))
	GROUP BY n.nspname, ty.typname
),
tables_dbml AS (
	SELECT
		t.schema_name,
		t.table_name,
		-- DBML has no table without columns, so such a table is at least mentioned
		CASE WHEN c.columns_block IS NULL
			THEN format('// Table %s has no columns', t.table_ident)
			ELSE format(E'Table %s {\n%s%s%s\n}',
				t.table_ident,
				c.columns_block,
				COALESCE(i.indexes_block, ''),
				CASE WHEN t.table_comment IS NOT NULL
					THEN format(CASE WHEN t.table_comment ~ E'[\n\r]' THEN E'\n  Note: \'\'\'%s\'\'\'' ELSE E'\n  Note: \'%s\'' END,
						replace(replace(t.table_comment, E'\\', E'\\\\'), '''', E'\\'''))
					ELSE ''
				END
			)
		END AS table_block
	FROM tables AS t
	LEFT JOIN columns_dbml AS c ON c.table_oid = t.table_oid
	LEFT JOIN indexes_dbml AS i ON i.table_oid = t.table_oid
)
SELECT concat_ws(E'\n\n',
	(SELECT string_agg(table_block, E'\n\n' ORDER BY schema_name, table_name) FROM tables_dbml),
	(SELECT string_agg(enum_block, E'\n\n' ORDER BY schema_name, enum_name) FROM enums),
	(SELECT string_agg(ref_line, E'\n' ORDER BY schema_name, table_name, constraint_name) FROM foreign_keys)
) AS dbml_output;
