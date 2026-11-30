// Tests for Connect and Migrate. The Migrate tests need a real
// Postgres (the one from `make db`).
//
// The main test starts several copies of Migrate AT THE SAME TIME on
// the same database — what happens when Kubernetes starts several pods
// of one service. Without the advisory lock, most copies fail with
// "relation already exists" or a duplicate key in schema_migrations.
//
// libs/go owns no database (it is generic, ROADMAP rule 4), so the
// test borrows the todo service's TEST database and works in a schema
// of its own (a "folder" inside a database), created and dropped by the
// test. It never touches the todo service's own tables.
// Skipped when Postgres isn't reachable. Override the address with
// POSTGRES_TEST_URL.
package postgres

import (
	"context"
	"fmt"
	"io"
	"log/slog"
	"os"
	"sync"
	"testing"
	"testing/fstest"
	"time"
)

const defaultTestURL = "postgres://todo_svc:todo_svc@localhost:5433/todo_db_test?sslmode=disable"

// testDB connects to a fresh, empty schema and drops it at the end.
func testDB(t *testing.T) *DB {
	t.Helper()
	ctx := context.Background()
	quiet := slog.New(slog.NewTextHandler(io.Discard, nil))

	url := os.Getenv("POSTGRES_TEST_URL")
	if url == "" {
		url = defaultTestURL
	}

	admin, err := Connect(ctx, Config{URL: url, MaxConns: 2}, quiet)
	if err != nil {
		t.Skipf("Postgres not reachable (run `make db`): %v", err)
	}
	t.Cleanup(admin.Close)

	schema := fmt.Sprintf("libtest_%d", time.Now().UnixNano())
	if _, err := admin.Pool.Exec(ctx, "CREATE SCHEMA "+schema); err != nil {
		t.Fatalf("create schema: %v", err)
	}
	t.Cleanup(func() {
		admin.Pool.Exec(context.Background(), "DROP SCHEMA "+schema+" CASCADE")
	})

	// search_path = the schema that unqualified table names land in.
	db, err := Connect(ctx, Config{URL: url + "&search_path=" + schema, MaxConns: 20}, quiet)
	if err != nil {
		t.Fatalf("connect to schema: %v", err)
	}
	t.Cleanup(db.Close)
	return db
}

var testMigrations = fstest.MapFS{
	"001_create_things.sql": {Data: []byte(`CREATE TABLE things (id INT PRIMARY KEY)`)},
	"002_add_name.sql":      {Data: []byte(`ALTER TABLE things ADD COLUMN name TEXT`)},
}

func TestMigrateManyCopiesAtOnce(t *testing.T) {
	db := testDB(t)
	quiet := slog.New(slog.NewTextHandler(io.Discard, nil))

	// 8 "pods" start together: each calls Migrate at the same moment.
	const copies = 8
	start := make(chan struct{})
	errs := make(chan error, copies)
	var wg sync.WaitGroup
	for range copies {
		wg.Add(1)
		go func() {
			defer wg.Done()
			<-start // wait for the starting signal, then all go at once
			errs <- db.Migrate(context.Background(), testMigrations, quiet)
		}()
	}
	close(start)
	wg.Wait()
	close(errs)

	for err := range errs {
		if err != nil {
			t.Errorf("a copy failed: %v", err)
		}
	}

	// Each file ran exactly once, and the result is complete.
	var applied int
	if err := db.Pool.QueryRow(context.Background(),
		`SELECT count(*) FROM schema_migrations`).Scan(&applied); err != nil {
		t.Fatal(err)
	}
	if applied != 2 {
		t.Errorf("schema_migrations has %d rows, want 2", applied)
	}
	if _, err := db.Pool.Exec(context.Background(),
		`INSERT INTO things (id, name) VALUES (1, 'works')`); err != nil {
		t.Errorf("table not fully migrated: %v", err)
	}
}

func TestMigrateTwiceSkipsAppliedFiles(t *testing.T) {
	db := testDB(t)
	quiet := slog.New(slog.NewTextHandler(io.Discard, nil))
	ctx := context.Background()

	for i := range 2 { // the second run must not fail with "already exists"
		if err := db.Migrate(ctx, testMigrations, quiet); err != nil {
			t.Fatalf("run %d: %v", i+1, err)
		}
	}
}

// Connect with Wait keeps trying, then gives up; without Wait it fails
// at once. Port 1 has no database, so every attempt fails quickly.
func TestConnectWait(t *testing.T) {
	quiet := slog.New(slog.NewTextHandler(io.Discard, nil))
	nowhere := "postgres://x:x@127.0.0.1:1/x?sslmode=disable&connect_timeout=1"

	start := time.Now()
	if _, err := Connect(context.Background(), Config{URL: nowhere, MaxConns: 1}, quiet); err == nil {
		t.Fatal("connected to nothing?")
	}
	if took := time.Since(start); took > time.Second {
		t.Errorf("Wait 0 took %v, want an immediate failure", took)
	}

	start = time.Now()
	if _, err := Connect(context.Background(), Config{URL: nowhere, MaxConns: 1, Wait: 3 * time.Second}, quiet); err == nil {
		t.Fatal("connected to nothing?")
	}
	if took := time.Since(start); took < 2*time.Second || took > 6*time.Second {
		t.Errorf("Wait 3s took %v, want about 2-4s (retries every 2s)", took)
	}
}
