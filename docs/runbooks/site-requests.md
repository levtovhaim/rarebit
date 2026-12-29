# Runbook: someone wrote to the site's contact address

- **Alert(s):** none; a person reads the mailbox, at least once a week
- **Service:** [`catalog/web.yaml`](../../catalog/web.yaml) (the address is on its two information pages)
- **Severity:** ticket, with a legal deadline
- **Last fired on purpose:** never

## What it means

The privacy page (`#privacy`) and the accessibility statement (`#accessibility`) give an email address ([ADR 0197](../adr/0197-what-israeli-law-asks-of-the-site.md)). What comes in is one of four things:

| They ask | Answer within | Section |
|---|---|---|
| to see, correct or delete what is kept about them | 30 days (the Privacy Protection Law, sections 13 and 14); it can be extended once by 15, telling them | [Their data](#their-data) |
| to take down a name or an offensive word | as soon as you can: it's public meanwhile | [A name or a word](#a-name-or-a-word) |
| for something they can't use | the statement promises an answer; the law gives 60 days to fix after a formal notice | [Accessibility](#accessibility) |
| anything else | no deadline | |

Never answer in a public issue, and never put a writer's name, address or words in the repository. Delete the mail once it's closed.

## Their data

1. **Is there anything to find?** After two hours a room is gone, with its nicknames. The answers in Postgres have no player, nickname, room or address. Their hash can be matched only with the room code, the round and the player's random id, which is gone with the room.
2. **What may still tie to a person:** a report on a player in the game's logs (up to 2 days in Loki, longer in the log file), and lines with their IP address in the web server's log file. Look only if they gave a time and a nickname, a room code or their address ([logs](logs.md)).
3. **Don't take their word for whose address it is.** Someone who knows another player's nickname could ask about them. Send nothing about anyone else, and when it isn't clear that it's theirs, say so and stop.
4. **Answer:** what was found, or that nothing was and why; what is kept in general (link `#privacy`); and that they may complain to the Privacy Protection Authority. To delete lines from a log file, wait for it to roll over or for the next release, and tell them when that is.

## A name or a word

Follow [A private name, or abuse](validator.md#a-private-name-or-abuse): clear it in the database (a person's step), wait until `/voted-words.json` no longer has it, take it off the proposal. If it's already in a list, remove it from `data/categories/` in a pull request that says "remove a word on request", not which word in its title or text, and not who asked.

**Never put a private name or an offensive word in `data/voted-words-refused.json`:** that file is public, and the name would stay on main for good. It's only for ordinary words that don't belong in a category. If players vote the name in again, clear it again.

Tell them what stays: the repository's history on GitHub.

## Accessibility

1. Ask for the screen, the browser and the screen reader, if they didn't say.
2. Reproduce it, and add the check that would have caught it to `tests/e2e/specs/accessibility.spec.ts` or `a11y.spec.ts`.
3. If it can't be fixed soon, say so in the statement (`apps/web/src/locales/he.ts` → `accessibility`, what isn't good yet) with its date, and tell them.

## Change who runs the site, or the address

The name is `operator` in `apps/web/src/locales/he.ts`, the address `CONTACT_EMAIL` in `apps/web/src/legal.ts`. Keep the old mailbox open for a month after the change is live.

## Verify

- Both pages show the address, and a message sent to it arrives.
- The writer got an answer inside the deadline.

## Prevention

The pages say what is kept before anyone asks, and [the database record](../data-record.md) is the same list for whoever answers.
