package migrate

import (
	"context"
	"time"

	"github.com/jackc/pgx/v5"
)

// The ingest schema (migration 0003, ADRs 0168, 0177) holds the answers the ingest service stores from the game's stream.
// migrate owns it as it owns the word lists; the SQL that grants the ingest service's role and keeps the monthly
// partitions lives in the migration itself (ingest.grant_writer, ingest.maintain_partitions), so the ingest
// service's Postgres tests run the very same statements against a throwaway database.

// GrantWriter leaves role with exactly what the ingest service uses: inserting into ingest.answers and calling
// ingest.maintain_partitions. It takes back every other privilege first, so a grant made by hand doesn't outlive
// the next run, and fails when Postgres says the role could still do more (ingest.grant_writer). Call it as the
// schema's owner, while holding Lock, after Up.
func GrantWriter(ctx context.Context, conn *pgx.Conn, role string) error {
	_, err := conn.Exec(ctx, "SELECT ingest.grant_writer($1)", role)
	return err
}

// Partitions is what ingest.maintain_partitions did: the range every answer row may fall in (each of its months
// has a partition), and how many monthly partitions it created and dropped.
type Partitions struct {
	From, To         time.Time
	Created, Dropped int
}

// MaintainPartitions creates the monthly partitions of ingest.answers around now and drops the ones past
// retention. migrate runs it so a new database takes rows at once; the ingest service runs it at start and
// every hour, so months roll over without a deploy.
func MaintainPartitions(ctx context.Context, conn *pgx.Conn) (Partitions, error) {
	var p Partitions
	err := conn.QueryRow(ctx, "SELECT window_from, window_to, created, dropped FROM ingest.maintain_partitions()").
		Scan(&p.From, &p.To, &p.Created, &p.Dropped)
	return p, err
}
