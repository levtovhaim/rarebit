package server

import "context"

// AnswerCounter counts the stored answers (store.Store in production).
type AnswerCounter interface {
	// AnswerCounts is the database's own name, and how many times each list word was answered in the last
	// months: month ("2026-12") → category → the word's normalized key → count.
	AnswerCounts(ctx context.Context) (database string, months map[string]map[string]map[string]int64, err error)
}

// answerCountsPath is one of the validator's two paths the internet reaches, and only where an environment's
// Ingress names it (ADR 0192): a scheduled job saves what it serves in the repository, which is public.
const answerCountsPath = "/answer-counts.json"

// readCounts is what answerCountsPath serves: {"database": name, "months": {month: {category: {key: count}}}}.
func (s *Server) readCounts(ctx context.Context) (any, error) {
	database, months, err := s.opts.Counts.AnswerCounts(ctx)
	return struct {
		Database string                                 `json:"database"`
		Months   map[string]map[string]map[string]int64 `json:"months"`
	}{database, months}, err
}
