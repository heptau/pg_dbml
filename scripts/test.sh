#!/usr/bin/env bash
# =============================================================================
# pg_dbml tests
# =============================================================================

if [[ -t 1 ]] && which tput &>/dev/null && tput colors &>/dev/null; then
	RED=$(tput setaf 1)
	GREEN=$(tput setaf 2)
	YELLOW=$(tput setaf 3)
	NC=$(tput sgr0)
else
	RED=''
	GREEN=''
	YELLOW=''
	NC=''
fi

PASS=0
FAIL=0
SKIP=0

test_ok()   { echo "${GREEN}✓${NC} $1"; ((PASS++)); }
test_fail() { echo "${RED}✗${NC} $1"; ((FAIL++)); }
test_skip() { echo "${YELLOW}⚠${NC} Skipped: $1"; ((SKIP++)); }

echo "Running pg_dbml tests..."
echo ""

# =============================================================================
# CLI — no database required
# =============================================================================
echo "  CLI"

# Help text contains Usage:
if ./pg_dbml --help 2>/dev/null | grep -q "Usage:"; then
	test_ok "  --help displays usage"
else
	test_fail "  --help displays usage"
fi

# --help exits with 0
./pg_dbml --help > /dev/null 2>&1
if [[ $? -eq 0 ]]; then
	test_ok "  --help exits 0"
else
	test_fail "  --help exits 0"
fi

# Failed export exits with non zero
FAIL_OUT=$(mktemp -u "${TMPDIR:-/tmp}/pg_dbml_fail_XXXXXX")
./pg_dbml -d template0 -o "$FAIL_OUT" > /dev/null 2>&1
if [[ $? -ne 0 ]]; then
	test_ok "  Failed export exits with non-zero"
else
	test_fail "  Failed export exits with non-zero"
fi

# ...and leaves no empty or partial output file behind
if [[ ! -e "$FAIL_OUT" ]]; then
	test_ok "  Failed export leaves no output file"
else
	test_fail "  Failed export leaves no output file"
	rm -f "$FAIL_OUT"
fi

# Unknown option is rejected instead of being taken for a database name
./pg_dbml --no-such-option > /dev/null 2>&1
if [[ $? -eq 2 ]]; then
	test_ok "  Unknown option exits 2"
else
	test_fail "  Unknown option exits 2"
fi

# Option without its argument reports an error instead of an unbound variable
if ./pg_dbml -o 2>&1 | grep -q "requires an argument"; then
	test_ok "  Missing option argument is reported"
else
	test_fail "  Missing option argument is reported"
fi

# --version works without psql installed (make and the release scripts rely on it)
if PATH="/nonexistent" "$BASH" ./pg_dbml --version 2>/dev/null | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
	test_ok "  --version works without psql"
else
	test_fail "  --version works without psql"
fi

# Positional DBNAME reaches psql as a separate -d argument, not a single "-d name" string.
# Uses a psql stub on PATH so no database is needed.
REPO_ROOT="$PWD"
STUB_DIR=$(mktemp -d)
cat > "$STUB_DIR/psql" << 'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$PSQL_ARGV_LOG"
# Like psql: the database name comes first when it is asked for, then the export
case "$*" in *current_database*) echo "${STUB_DBNAME-positional_db}" ;; esac
[[ -n "${STUB_EMPTY:-}" ]] || echo 'Table a.b {'
STUB
chmod +x "$STUB_DIR/psql"

PSQL_ARGV_LOG="$STUB_DIR/argv" PATH="$STUB_DIR:$PATH" \
	./pg_dbml positional_db --dry-run > /dev/null 2>&1
if grep -qxF -- '-d' "$STUB_DIR/argv" 2>/dev/null && grep -qxF 'positional_db' "$STUB_DIR/argv" 2>/dev/null; then
	test_ok "  Positional DBNAME passed to psql as separate -d argument"
else
	test_fail "  Positional DBNAME passed to psql as separate -d argument"
fi

# The connected database determines the default output file name
(
	cd "$STUB_DIR" || exit 1
	PSQL_ARGV_LOG="$STUB_DIR/argv" PATH="$STUB_DIR:$PATH" PG_DBML_SQL_PATH="$REPO_ROOT/pg_dbml.sql" \
		"$REPO_ROOT/pg_dbml" positional_db -q > /dev/null 2>&1
)
if [[ -f "$STUB_DIR/positional_db.dbml" ]]; then
	test_ok "  Connected database sets default output file name"
else
	test_fail "  Connected database sets default output file name"
fi

# ...so a password in the connection string never gets into the file name, and a
# slash in the database name does not lead to another directory
stub_run() { # working directory, arguments...
	mkdir -p "$STUB_DIR/$1"
	(
		cd "$STUB_DIR/$1" || exit 1
		shift
		PSQL_ARGV_LOG="$STUB_DIR/argv" PATH="$STUB_DIR:$PATH" "$REPO_ROOT/pg_dbml" "$@" 2>&1
	)
}
stub_run conninfo -d 'host=h dbname=positional_db password=TESTPW' -q > /dev/null
stub_run conninfo -d 'postgresql://u:TESTPW@[::1]:5432/positional_db' -q > /dev/null
if [[ "$(ls "$STUB_DIR/conninfo")" == "positional_db.dbml" ]]; then
	test_ok "  Connection string does not leak into the file name"
else
	test_fail "  Connection string does not leak into the file name"
fi

STUB_DBNAME='../evil' stub_run slash -q > /dev/null
if [[ -f "$STUB_DIR/slash/.._evil.dbml" && ! -e "$STUB_DIR/evil.dbml" ]]; then
	test_ok "  Slash in the database name stays in the directory"
else
	test_fail "  Slash in the database name stays in the directory"
fi

# An export without tables is an error and keeps the existing file
echo old > "$STUB_DIR/keep.dbml"
STUB_EMPTY=1 stub_run empty -o "$STUB_DIR/keep.dbml" > /dev/null
if [[ $? -eq 1 && "$(cat "$STUB_DIR/keep.dbml")" == "old" ]]; then
	test_ok "  Empty export exits 1 and keeps the existing file"
else
	test_fail "  Empty export exits 1 and keeps the existing file"
fi

# Output through a symlink is written to its target
ln -s keep.dbml "$STUB_DIR/keep_link.dbml"
stub_run symlink -o "$STUB_DIR/keep_link.dbml" -q > /dev/null
if [[ -L "$STUB_DIR/keep_link.dbml" && "$(cat "$STUB_DIR/keep.dbml")" == "Table a.b {" ]]; then
	test_ok "  Output through a symlink keeps the symlink"
else
	test_fail "  Output through a symlink keeps the symlink"
fi

# pg_dbml.sql in the current directory is never used, psql would run its \! commands
mkdir -p "$STUB_DIR/lone" "$STUB_DIR/planted"
cp pg_dbml "$STUB_DIR/lone/"
cp pg_dbml.sql "$STUB_DIR/planted/"
(
	cd "$STUB_DIR/planted" || exit 1
	PSQL_ARGV_LOG="$STUB_DIR/argv" PATH="$STUB_DIR:$PATH" ../lone/pg_dbml --dry-run > /dev/null 2>&1
)
if [[ $? -eq 1 ]]; then
	test_ok "  SQL file in the current directory is ignored"
else
	test_fail "  SQL file in the current directory is ignored"
fi

# Run through a symlink from another directory, the SQL file is still found next
# to the real script (the manual installation in the README does exactly this)
ln -s "$REPO_ROOT/pg_dbml" "$STUB_DIR/pg_dbml_link"
(
	cd "$STUB_DIR" || exit 1
	PSQL_ARGV_LOG="$STUB_DIR/argv" PATH="$STUB_DIR:$PATH" ./pg_dbml_link positional_db --dry-run > /dev/null 2>&1
)
if [[ $? -eq 0 ]]; then
	test_ok "  SQL file found when run through a symlink"
else
	test_fail "  SQL file found when run through a symlink"
fi

rm -rf "$STUB_DIR"

# --version outputs exact MAJOR.MINOR.PATCH (no trailing text)
if ./pg_dbml --version 2>/dev/null | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
	test_ok "  --version outputs semver"
else
	test_fail "  --version outputs semver"
fi

# Short version flag -v
if ./pg_dbml -v 2>/dev/null | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
	test_ok "  -v outputs semver"
else
	test_fail "  -v outputs semver"
fi

# --version exits with 0
./pg_dbml --version > /dev/null 2>&1
if [[ $? -eq 0 ]]; then
	test_ok "  --version exits 0"
else
	test_fail "  --version exits 0"
fi

# Key flags present in help (use -- to prevent grep treating patterns as options)
HELP_TEXT=$(./pg_dbml --help 2>/dev/null)
for flag in "-q, --quiet" "--dry-run" "--host" "--port" "--user" "--output"; do
	if echo "$HELP_TEXT" | grep -qF -- "$flag"; then
		test_ok "  Help lists $flag"
	else
		test_fail "  Help lists $flag"
	fi
done

# =============================================================================
# DB-dependent tests
# =============================================================================
echo ""
echo "  Database"

TEST_DB_URL="${PG_TEST_URL:-postgresql://postgres@localhost:50032/clients_and_terminals}"

if ! psql "$TEST_DB_URL" -c "SELECT 1" &>/dev/null 2>&1; then
	test_skip "DB tests (no test DB at $TEST_DB_URL)"
else
	# Dry-run outputs DBML to stdout
	if ./pg_dbml "$TEST_DB_URL" --dry-run 2>/dev/null | head -1 | grep -qE '^Table '; then
		test_ok "  Dry-run outputs DBML to stdout"
	else
		test_fail "  Dry-run outputs DBML to stdout"
	fi

	# Dry-run does not create an output file
	TMP_DRYRUN=$(mktemp -u "${TMPDIR:-/tmp}/pg_dbml_dry_XXXXXX")
	./pg_dbml "$TEST_DB_URL" --dry-run -o "$TMP_DRYRUN" > /dev/null 2>&1
	if [[ ! -f "$TMP_DRYRUN" ]]; then
		test_ok "  Dry-run does not create output file"
	else
		test_fail "  Dry-run does not create output file"
		rm -f "$TMP_DRYRUN"
	fi

	# Output file is created with -o
	TMP_OUT=$(mktemp -u "${TMPDIR:-/tmp}/pg_dbml_out_XXXXXX")
	./pg_dbml "$TEST_DB_URL" -o "$TMP_OUT" -q > /dev/null 2>&1
	if [[ -f "$TMP_OUT" ]]; then
		test_ok "  Output file is created"
	else
		test_fail "  Output file is created"
	fi

	# Output file is non-empty
	if [[ -s "$TMP_OUT" ]]; then
		test_ok "  Output file is non-empty"
	else
		test_fail "  Output file is non-empty"
	fi

	# Output contains valid DBML Table blocks (schema.table format)
	if grep -qE '^Table [a-z_]+\.[a-z_]+ \{' "$TMP_OUT" 2>/dev/null; then
		test_ok "  Output contains Table schema.name { definitions"
	else
		test_fail "  Output contains Table schema.name { definitions"
	fi

	# Output does not start with blank lines or psql noise
	first_line=$(head -1 "$TMP_OUT")
	if [[ "$first_line" =~ ^Table ]]; then
		test_ok "  Output starts with Table (no leading noise)"
	else
		test_fail "  Output starts with Table (no leading noise) — got: $first_line"
	fi

	# Column types use DBML short names — no SQL spelling leaks through, not even with
	# a type modifier ("timestamp(0) without time zone" must come out as timestamp(0))
	leaked=$(grep -nE '^  [^ ]+ "[^"]*(with|without) time zone[^"]*"' "$TMP_OUT" | head -1)
	if [[ -z "$leaked" ]]; then
		test_ok "  Column types mapped to DBML short names"
	else
		test_fail "  Column types mapped to DBML short names — got: $leaked"
	fi

	# Only a number, true/false/null or a string literal may be a bare default —
	# every expression default has to be wrapped in backticks
	bare=$(grep -oE '\[default: [^],]+|, default: [^],]+' "$TMP_OUT" \
		| sed -E 's/^(\[|, )default: //' \
		| grep -vE "^(\`|'|-?[0-9]|true$|false$|null$)" | head -1)
	if [[ -z "$bare" ]]; then
		test_ok "  Expression defaults wrapped in backticks"
	else
		test_fail "  Expression defaults wrapped in backticks — got: $bare"
	fi

	# Notes escape apostrophes DBML-style (\') — the SQL-style doubled '' is a parse
	# error. Multi-line notes open with ''' and are matched out first.
	doubled=$(grep -vE "note: '''" "$TMP_OUT" | grep -nE "note: '([^'\\\\]|\\\\.)*''" | head -1)
	if [[ -z "$doubled" ]]; then
		test_ok "  Notes escape apostrophes with a backslash"
	else
		test_fail "  Notes escape apostrophes with a backslash — got: $doubled"
	fi

	# Full validation against the reference DBML parser, when it is installed.
	# dbml2sql reports parse errors on stdout and still exits 0, so grep for them.
	if command -v dbml2sql > /dev/null 2>&1; then
		parse_out=$(cd "$(dirname "$TMP_OUT")" && dbml2sql "$TMP_OUT" --postgres 2>&1)
		if ! grep -q 'ERROR' <<< "$parse_out"; then
			test_ok "  Output parses with dbml2sql"
		else
			test_fail "  Output parses with dbml2sql — $(grep -m1 -E '\([0-9]+,[0-9]+\)' <<< "$parse_out" | sed 's/^ *//')"
		fi
	else
		test_skip "DBML parser validation (dbml2sql not installed)"
	fi

	rm -f "$TMP_OUT"

	# Quiet flag suppresses stdout
	stdout=$(./pg_dbml "$TEST_DB_URL" -o /tmp/pg_dbml_quiet_$$.dbml -q 2>/dev/null)
	rm -f "/tmp/pg_dbml_quiet_$$.dbml"
	if [[ -z "$stdout" ]]; then
		test_ok "  Quiet mode: no stdout"
	else
		test_fail "  Quiet mode: no stdout"
	fi

	# Without -q, stdout contains success message
	stdout=$(./pg_dbml "$TEST_DB_URL" -o /tmp/pg_dbml_verbose_$$.dbml 2>/dev/null)
	rm -f "/tmp/pg_dbml_verbose_$$.dbml"
	if [[ -n "$stdout" ]]; then
		test_ok "  Without -q: success message on stdout"
	else
		test_fail "  Without -q: success message on stdout"
	fi
fi

# =============================================================================
# Partitions and schema filter — creates a throwaway database
# =============================================================================
echo ""
echo "  Partitions and schema filter"

# Created on the server the tests above use (PG_TEST_URL), so it also runs in CI;
# without one, on whatever psql connects to by default.
SCRATCH_DB="pg_dbml_test_$$"
if psql "$TEST_DB_URL" -c "SELECT 1" &>/dev/null; then
	ADMIN_TARGET="$TEST_DB_URL"
	SCRATCH_TARGET=$(sed -E "s|^([a-z]+://[^/?]*)(/[^?]*)?|\\1/${SCRATCH_DB}|" <<< "$TEST_DB_URL")
else
	ADMIN_TARGET="postgres"
	SCRATCH_TARGET="$SCRATCH_DB"
fi

if psql --no-psqlrc -q "$ADMIN_TARGET" -c "CREATE DATABASE $SCRATCH_DB" &>/dev/null; then
	trap 'psql --no-psqlrc -q "$ADMIN_TARGET" -c "DROP DATABASE IF EXISTS $SCRATCH_DB" &>/dev/null' EXIT

	psql -q --no-psqlrc "$SCRATCH_TARGET" > /dev/null <<'SQL'
CREATE SCHEMA a; CREATE SCHEMA b;
CREATE TABLE a.parent (id int, d date, PRIMARY KEY (id, d)) PARTITION BY RANGE (d);
CREATE TABLE a.p1 PARTITION OF a.parent FOR VALUES FROM ('2024-01-01') TO ('2025-01-01');
CREATE TABLE b.t (id int PRIMARY KEY, pid int, pd date, FOREIGN KEY (pid, pd) REFERENCES a.parent (id, d));
SQL
	tables() { grep -E '^Table ' | sed -E 's/^Table ([^ ]+).*/\1/' | paste -sd, -; }
	refs()   { grep -cE '^Ref ' || true; }
	check() { # description expected actual
		if [[ "$2" == "$3" ]]; then test_ok "  $1"; else test_fail "  $1 (expected '$2', got '$3')"; fi
	}

	check "Partitions are hidden by default" "a.parent,b.t" \
		"$(./pg_dbml "$SCRATCH_TARGET" --dry-run | tables)"
	check "--partitions show exports partitions too" "a.p1,a.parent,b.t" \
		"$(./pg_dbml "$SCRATCH_TARGET" --partitions show --dry-run | tables)"
	check "Foreign key to a partitioned table is emitted once" 1 \
		"$(./pg_dbml "$SCRATCH_TARGET" --partitions show --dry-run | refs)"
	check "--schema limits the export" "b.t" \
		"$(./pg_dbml "$SCRATCH_TARGET" -n b --dry-run | tables)"
	check "--schema omits foreign keys leading outside" 0 \
		"$(./pg_dbml "$SCRATCH_TARGET" -n b --dry-run | refs)"
	check "--schema is repeatable" "a.parent,b.t" \
		"$(./pg_dbml "$SCRATCH_TARGET" -n a -n b --dry-run | tables)"
	check "--schema accepts a comma-separated list" "a.parent,b.t" \
		"$(./pg_dbml "$SCRATCH_TARGET" -n a,b --dry-run | tables)"
	check "pg_dbml.sql run directly via psql exports the whole database" "a.parent,b.t" \
		"$(psql --no-psqlrc -tAq -f pg_dbml.sql "$SCRATCH_TARGET" | tables)"
	check "pg_dbml.sql honours pg_dbml_schemas when run via psql" "b.t" \
		"$(psql --no-psqlrc -tAq -v pg_dbml_schemas=b -f pg_dbml.sql "$SCRATCH_TARGET" | tables)"

	./pg_dbml "$SCRATCH_TARGET" --partitions bogus > /dev/null 2>&1
	check "Invalid --partitions value exits 2" 2 "$?"

	./pg_dbml "$SCRATCH_TARGET" -n no_such_schema --dry-run > /dev/null 2>&1
	check "Unknown schema exits 1" 1 "$?"

	# Names, defaults and expressions that need care, and functions planted in public
	# that match the engine's calls better than the ones in pg_catalog
	psql -q --no-psqlrc "$SCRATCH_TARGET" > /dev/null <<'SQL'
CREATE SCHEMA c;
CREATE TYPE c.mood AS ENUM ('happy', 'so "so"');
CREATE TABLE c."we""ird" (
	id int PRIMARY KEY,
	"a""b" text,
	d_cast text DEFAULT 'a::b c',
	d_apos text DEFAULT 'it''s',
	d_back text DEFAULT 'a\b\',
	d_line text DEFAULT E'x\ny',
	d_func text DEFAULT '"foo"(',
	d_expr text DEFAULT lower('A::b'::text),
	d_tick text DEFAULT lower('`'),
	m c.mood DEFAULT 'happy'
);
COMMENT ON COLUMN c."we""ird".id IS 'ends with quote''';
CREATE INDEX "ix""q" ON c."we""ird" ("a""b");
CREATE INDEX tick ON c."we""ird" ((d_cast || '`'));
CREATE TABLE c.nocols ();
CREATE TABLE c.child (id int REFERENCES c."we""ird" ON DELETE CASCADE ON UPDATE SET NULL);
CREATE FUNCTION public.quote_ident(name) RETURNS text LANGUAGE sql AS $$ SELECT 'HIJACKED'::text $$;
CREATE FUNCTION public.array_length(smallint[], int) RETURNS int LANGUAGE sql AS $$ SELECT 1/0 $$;
SQL
	TRICKY=$(./pg_dbml "$SCRATCH_TARGET" -n c --dry-run 2>&1)
	has() { # description expected-line
		if grep -qxF -- "$2" <<< "$TRICKY"; then test_ok "  $1"; else test_fail "  $1 (missing: $2)"; fi
	}

	if grep -qE 'HIJACKED|division by zero' <<< "$TRICKY"; then
		test_fail "  Functions planted in public are not called"
	else
		test_ok "  Functions planted in public are not called"
	fi
	has "Quote in a table name"               'Table c."we\"ird" {'
	has "Quote in a column name"              '  "a\"b" text'
	has "Quote in an index name"              '    "a\"b" [type: btree, name: "ix\"q"]'
	has "Cast-like text in a default is kept" "  d_cast text [default: 'a::b c']"
	has "Apostrophe in a default"             "  d_apos text [default: 'it\\'s']"
	has "Backslash in a default"              "  d_back text [default: 'a\\\\b\\\\']"
	has "Newline in a default"                "  d_line text [default: '''x"
	has "Function-like text in a default"     "  d_func text [default: '\"foo\"(']"
	has "Literal inside an expression"        "  d_expr text [default: \`lower('A::b')\`]"
	has "Backtick in an expression default"   "  d_tick text [default: 'lower(\\'\`\\')']"
	has "Enum default"                        "  m c.mood [default: 'happy']"
	has "Enum is exported"                    'Enum c.mood {'
	has "Quote in an enum value"              '  "so \"so\""'
	has "Table without columns is mentioned"  '// Table c.nocols has no columns'
	has "Foreign key actions"                 'Ref child_id_fkey: c.child.id > c."we\"ird".id [delete: cascade, update: set null]'
	check "Backtick in an index expression is moved to the note" 1 \
		"$(grep -cF "name: \"tick\", note: 'expression: " <<< "$TRICKY")"

	if command -v dbml2sql > /dev/null 2>&1; then
		TRICKY_FILE=$(mktemp "${TMPDIR:-/tmp}/pg_dbml_tricky_XXXXXX")
		printf '%s\n' "$TRICKY" > "$TRICKY_FILE"
		check "Tricky names and defaults parse with dbml2sql" 0 \
			"$(cd "${TMPDIR:-/tmp}" && dbml2sql "$TRICKY_FILE" --postgres 2>&1 | grep -c 'ERROR')"
		rm -f "$TRICKY_FILE"
	fi
else
	test_skip "Partition tests (cannot create a scratch database)"
fi

# =============================================================================
# Summary
# =============================================================================
echo ""
if [[ $SKIP -gt 0 ]]; then
	echo "Results: ${GREEN}$PASS passed${NC}, ${RED}$FAIL failed${NC}, ${YELLOW}$SKIP skipped${NC}"
else
	echo "Results: ${GREEN}$PASS passed${NC}, ${RED}$FAIL failed${NC}"
fi

if [[ $FAIL -gt 0 ]]; then
	exit 1
fi
