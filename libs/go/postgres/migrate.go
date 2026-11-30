// migrate.go runs SQL migration files in order.
//
// WHY WRITE OUR OWN INSTEAD OF USING A LIBRARY?
// Libraries like golang-migrate are great for large projects.
// For learning, writing our own teaches you exactly what migrations do:
//  1. Track which migrations have already run (in a DB table)
//  2. Run any new ones in order
//  3. Never run the same migration twice
//
// HOW IT WORKS
// We create a "schema_migrations" table in the database.
// Each migration file is recorded there after it runs.
// On next startup, we skip files already in that table.
//
// EVERY SERVICE HAS ITS OWN MIGRATIONS
// The .sql files live in the service (services/<name>/migrations) and
// are passed in as migrationsFS. Each service's database gets its own
// schema_migrations table, so services never see each other's files.
//
// SEVERAL COPIES STARTING AT ONCE (step 4b)
// On Kubernetes a service runs as several pods, and they all start at
// the same moment — so they would all run the same new migration at
// once, and all but one would crash. Migrate therefore first takes a
// Postgres ADVISORY LOCK: a named lock that only one connection can
// hold. The first pod gets it and migrates; the others wait, then see
// that every file is already in schema_migrations and skip them.
package postgres

import (
	"context"
	"fmt"
	"io/fs"
	"log/slog"
	"sort"
	"strings"

	"github.com/MirajHoque/todo-microservice/libs/go/logger"
)

// migrationLockID names the advisory lock. Any fixed number works; it
// only has to be the same in every copy of a service. Each service has
// its own database, so services never wait for each other.
const migrationLockID int64 = 727_001

// Migrate runs all SQL files in migrationsFS that have not been run yet.
// Files are run in alphabetical order — which matches the 001_, 002_
// numbering convention.
func (db *DB) Migrate(ctx context.Context, migrationsFS fs.FS, log *slog.Logger) error {
	// Only one copy of the service migrates at a time (see the header).
	// An advisory lock belongs to the CONNECTION that took it, so we
	// borrow one connection from the pool and keep it until the end.
	// pg_advisory_lock waits until the lock is free; the lock is
	// released by pg_advisory_unlock — or by Postgres itself if the
	// connection dies, so a crashed pod can never leave it locked.
	conn, err := db.Pool.Acquire(ctx)
	if err != nil {
		return fmt.Errorf("migrate: acquire connection: %w", err)
	}
	defer conn.Release()

	if _, err := conn.Exec(ctx, `SELECT pg_advisory_lock($1)`, migrationLockID); err != nil {
		return fmt.Errorf("migrate: take lock: %w", err)
	}
	// context.Background(): unlock even if ctx was cancelled meanwhile.
	defer conn.Exec(context.Background(), `SELECT pg_advisory_unlock($1)`, migrationLockID)

	// Create the tracking table if it doesn't exist yet.
	// This is idempotent — safe to run every startup.
	_, err = db.Pool.Exec(ctx, `
		CREATE TABLE IF NOT EXISTS schema_migrations (
			filename   TEXT        PRIMARY KEY,
			applied_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
		)
	`)
	if err != nil {
		return fmt.Errorf("migrate: create schema_migrations table: %w", err)
	}

	// Read all .sql files from the migrations filesystem.
	entries, err := fs.ReadDir(migrationsFS, ".")
	if err != nil {
		return fmt.Errorf("migrate: read migrations: %w", err)
	}

	// Collect only .sql files and sort them alphabetically.
	var files []string
	for _, e := range entries {
		if !e.IsDir() && strings.HasSuffix(e.Name(), ".sql") {
			files = append(files, e.Name())
		}
	}
	sort.Strings(files)

	// Run each file that has not been applied yet.
	applied := 0
	for _, filename := range files {
		// Check if this migration has already been run.
		var exists bool
		err := db.Pool.QueryRow(ctx,
			`SELECT EXISTS(SELECT 1 FROM schema_migrations WHERE filename = $1)`,
			filename,
		).Scan(&exists)
		if err != nil {
			return fmt.Errorf("migrate: check %q: %w", filename, err)
		}
		if exists {
			log.Debug("migration already applied, skipping",
				slog.String("file", filename),
			)
			continue
		}

		// Read the SQL file content.
		sql, err := fs.ReadFile(migrationsFS, filename)
		if err != nil {
			return fmt.Errorf("migrate: read %q: %w", filename, err)
		}

		// Run the migration inside a transaction.
		// If it fails, the transaction rolls back — no half-applied migrations.
		tx, err := db.Pool.Begin(ctx)
		if err != nil {
			return fmt.Errorf("migrate: begin transaction for %q: %w", filename, err)
		}

		if _, err := tx.Exec(ctx, string(sql)); err != nil {
			tx.Rollback(ctx)
			return fmt.Errorf("migrate: execute %q: %w", filename, err)
		}

		// Record that this migration was applied.
		if _, err := tx.Exec(ctx,
			`INSERT INTO schema_migrations (filename) VALUES ($1)`,
			filename,
		); err != nil {
			tx.Rollback(ctx)
			return fmt.Errorf("migrate: record %q: %w", filename, err)
		}

		if err := tx.Commit(ctx); err != nil {
			return fmt.Errorf("migrate: commit %q: %w", filename, err)
		}

		log.Info("migration applied",
			slog.String(logger.FieldAction, "migration_applied"),
			slog.String("file", filename),
		)
		applied++
	}

	if applied == 0 {
		log.Info("database schema is up to date")
	} else {
		log.Info("migrations complete",
			slog.String(logger.FieldAction, "migrations_complete"),
			slog.Int("applied", applied),
		)
	}

	return nil
}
