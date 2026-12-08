# 0134. Report a player to the log, mute a player in your own view

- **Status:** accepted; adds a client event to ADR 0020 (`player:report`) and an exception to the game's logs (a report carries nicknames and an answer)
- **Date:** 2026-12-09
- **Deciders:** platform owner

## Context

- **The game is public** on its own domain (ADR 0125), and quick play seats strangers together. A nickname and every answer are shown to everyone in the room.
- **The word filter** (ADR 0129) blocks known offensive words in nicknames and answers. It can't catch everything: a new spelling, a phrase made of harmless words, a nickname aimed at another player.
- **There are no accounts**, and nothing identifies a player beyond a seat in one room: a random player id, a nickname and a resume token. A player can't be banned, only seen.
- **The game's logs are JSON on stdout** (`apps/game/src/log.ts`), with no client address, nickname or answer in them. Nothing collects them yet: `kubectl logs` reads them while the pod lives.
- **The privacy page** (`apps/web/src/legal.ts`) tells players what is kept, and must change with anything that keeps more.

## Decision

**Two tools for the player, and no moderation service.**

- **Mute, in the browser only.** A player can hide another player in their own view for the rest of that room. Every screen that names that player shows "שחקן/ית מושתק/ת" instead of the nickname, and "מוסתר" instead of a written answer: the lobby list, the vote, the results, the standings, the winners and the rematch line.
  - **The game isn't told**, and no one is notified.
  - **The page keeps the muted ids for its room** in its state and in `localStorage`, next to the seat, so a reload in the middle of the room keeps them. A new room (a join, a rematch) or leaving clears them.
  - **The same control unmutes.**
- **Report, to the game's log.** The client sends `player:report { playerId }`, acknowledged like every event.
  - **The checks:**
    - The reporter holds a seat in the room, and hasn't left it or given it up; otherwise `not_in_room`.
    - The reported player is in the same room (they may have left it since), isn't the reporter, and isn't a bot; otherwise `not_allowed`.
    - Each connection gets **3 tries in 10 minutes**, refused ones included; a fourth is refused with `too_many_reports`. A reconnect starts a new window, and the per-address limits on seats and connections (ADR 0130) bound how many new connections a client gets.
    - **The same player again in the same room** is acknowledged without a second report, and costs no try.
  - **A report that passes writes one JSON log line**, `"msg":"player reported"`, with fixed fields only:
    - the room's code and type, its round and phase;
    - the reporter's and the reported player's ids and nicknames;
    - the reported player's answer this round as the game stored it. Blocked text is included, since the log is where it's read. Before the first round, or before they answered, the answer is empty.
  - **No free text:** nothing the reporter types reaches the log.
  - **Nothing is stored** and the room doesn't change.
  - **`game_player_reports_total` counts** the reports that passed.
- **Where to read reports:** `kubectl logs` on the game's pods, filtered on the message (runbook `game.md`). With no log store, a report lives as long as the pod that took it.
- **The control:** a "⋯" at the end of each other person's row in the lobby and the standings opens a dialog with mute (first, and focused: it can be undone) and report (a separate tap: it can't). There's none on bots or on your own row.

## Alternatives considered

| Option | Why not |
|---|---|
| Reports stored in Redis or Postgres, with a review screen | A store, a retention rule and an admin surface for a handful of reports. The log line carries the same fields, and a log store will keep them longer once there is one |
| A free-text reason | Text a stranger types would reach the operator's log, with nothing to filter it. The room, round and answer already say what happened |
| Mute on the server (hide a player from one connection's snapshots) | Per-viewer snapshots would break the one broadcast per room the game is built on (ADR 0019). Mute only needs to change the muting player's own view |
| Host kick | It takes a seat from a player on another player's word, and needs rules for quick play, where there's no host. A later decision |
| A moderation API | A dependency, a cost and weak Hebrew support, and it would send players' text to a third party, which the privacy page says doesn't happen |
| A per-address report limit in Redis, like ADR 0130's | Reports write nothing but a log line; a per-connection window, behind the per-address limit on new connections, bounds them without another Redis key per event |

## Consequences

- **Good:**
  - A player can stop seeing someone at once, without anyone's help.
  - A report leaves enough in the log to see what happened.
  - No new store, dependency or cost.
- **Bad / risks:**
  - Reports are lost with the pod until logs are collected.
  - Nothing acts on a report by itself.
  - Mute hides a player from the one browser that muted them, not from the room.
  - Nicknames and an answer now reach the game's log, which before held neither. The privacy page says so, and the log line's fields are fixed by a test.
- **The privacy page** says what a report writes, that mute stays in the browser, and that the browser keeps both lists for its room.

## How we'll know it was right

- `game_player_reports_total` stays near zero in normal play; a rise is read in the logs.
- No report has needed text that the log line didn't carry.
