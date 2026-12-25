package server

import "context"

// VotedWordLister lists the words players voted in (store.Store in production).
type VotedWordLister interface {
	// VotedWords is the words that aren't on their category's list and that rooms accepted by vote in two games or
	// more, as players typed them: category → word → how many games.
	VotedWords(ctx context.Context) (map[string]map[string]int64, error)
}

// votedWordsPath is the other path the internet reaches (ADR 0195): a scheduled job proposes what it serves for the
// word lists, in a pull request a person reads.
const votedWordsPath = "/voted-words.json"

// readVotedWords is what votedWordsPath serves: {"words": {category: {word: games}}}, {} when there's none.
func (s *Server) readVotedWords(ctx context.Context) (any, error) {
	words, err := s.opts.VotedWords.VotedWords(ctx)
	return struct {
		Words map[string]map[string]int64 `json:"words"`
	}{words}, err
}
