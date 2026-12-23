# 0189. The server runs without backup storage by default: a backup outside it is an option

- **Status:** accepted; supersedes ADR 0188 in part (backup storage outside the server is what a server has)
- **Date:** 2026-12-23
- **Deciders:** platform owner

## Context

- **ADR 0188 backs Postgres up to S3-compatible storage outside the server.** Without it, `up` warned at every run, and `status` said `NO BACKUP STORAGE: run secrets, then up`.
- **The environment is to cost nothing besides the server and the domain.** Storage for a database this small costs cents a month, but it's a second paid service, with an account, a payment method and a key of its own.
- **Little would be lost.** The database holds the word lists, which `validator migrate` loads from the image, and the players' answers, with no nickname or address, which feed the rarity statistics. Rooms, scores and matchmaking are in Redis and were never backed up.

## Decision

**A server without backup storage is a normal one.** `up` says in one line that the database is on this server only, and goes on. `status` says the same, and no alert fires: both of ADR 0188's alerts need a backup, or a storage that refuses one.

Everything ADR 0188 built for the storage stays, tested, and off until `secrets` gets the storage's four answers. The next `up` then turns the backups on. From then on the storage isn't optional for that server: `up` refuses when its Secret is gone, instead of ending the backups without a word.

## Alternatives considered

| Option | Why not |
|---|---|
| Require the storage | A paid service nobody asked for, for data that can be done without |
| Keep the warning at each `up` | A warning about something decided teaches people to skip warnings |
| Take the backup code out | It's written and tested, and it's what a server with data worth keeping needs |
| A nightly dump to a person's machine | It works only while that machine is on, and puts the players' answers on it |

## Consequences

- **Good:** one bill for the server, no storage key on the machine that faces the internet, and nothing that piles up on the disk when a storage refuses.
- **Bad / risks:** a dead disk, a lost server or a wrong delete loses every stored answer, for good. A new server then starts empty, and the game plays as before.
- **Follow-ups:** none.

## How we'll know it was right

Revisit when the database holds something that can't be made again: accounts, saved scores, or rarity statistics the scoring depends on.
