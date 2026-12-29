# The database record

What the game keeps about the people who play it, on one page: the document that regulation 2 of Israel's Privacy Protection (Data Security) Regulations 2017 asks of a database's owner ([ADR 0197](adr/0197-what-israeli-law-asks-of-the-site.md)). Update it in the pull request that changes what is kept, and read it through once a year, in December.

- **Last read through:** 2026-12-29
- **Who runs it:** the person named on the site's privacy page (`#privacy`), one private person. Nobody else has access to the server.
- **Its class in the regulations:** a database run by an individual: one person with access, fewer than 10,000 people whose identity could be known, not kept for sale or direct marketing.

| | |
|---|---|
| **What it's for** | running the game, working out how rare each word is, completing the word lists, protecting the server from floods and faults |
| **How it's collected** | the player types it in the game; the address comes with the connection |
| **What is kept, and how long** | the table below |
| **Who gets it** | the other players in the room see the nickname and the answers. Published: how often each list word was answered, and words voted in, with nothing about who answered (ADRs [0192](adr/0192-the-counts-of-the-answers-are-saved-in-the-repository.md), [0195](adr/0195-words-players-voted-in-are-proposed-for-the-lists.md)) |
| **Transfer abroad** | to Germany, over HTTPS, onto one rented server of OVHcloud, which hosts it and doesn't use it. Its written undertaking is the data processing agreement in [its contracts](https://www.ovhcloud.com/en-ie/terms-and-conditions/contracts/); keep a copy with the server's order |

| Data | Where | Until |
|---|---|---|
| Nickname, answers, points, a random player id | Redis, in memory | 10 minutes after the last change in a lobby or a finished game, 2 hours during one |
| Each answer with its room code and player id, no nickname | the stream `rb:answers`, in memory | the newest 100,000 or so |
| Each answer's category, letter, verdict and hour, and the word only where the privacy page says; no room, player or address | Postgres, on the server's disk | 13 months at most |
| IP address, time, browser type, the address opened | the web server's log file | about 30 MB of newer lines, or the next release |
| IP address, for the limit on connections | the game server's memory | while the connection is open |
| IP address, as a count of tries | Redis, in memory | 1 minute |
| How often each list word was answered in a month, and words voted in, with nothing about who answered | the site, and the public repository on GitHub | for good in the repository |
| A report on a player: room code, both nicknames and ids, the answer | the game's logs | 2 days in Loki; in the log file as above |
| Emails from people who write to the site | the site's mailbox, at its email provider, which may keep it outside Israel | until the request is closed, then deleted |

The page players read says the same in full, and lists the code each line comes from (`apps/web/src/locales/he.ts` → `legal`).

## The main risks, and what is done about them

| Risk | What is done |
|---|---|
| Someone gets into the server | only SSH, HTTP and HTTPS answer from outside; the game's services run as non-root on a read-only file system, and each reaches only what it needs ([ADR 0174](adr/0174-the-app-namespace-denies-all-but-its-paths.md)); security updates install by themselves ([runbook](runbooks/server.md)) |
| A private person's name gets published as a word | the filters of ADR 0195, a person reads each word before it enters the lists, and [the way to clear one](runbooks/validator.md#a-private-name-or-abuse) |
| More is kept than needed | Postgres has no nickname, room or address; a row carries a hash that only someone who already knows the room code, the round and the player's id can match. Retention deletes by itself |
| The disk dies | the stored answers are lost; nobody's account or score depends on them |

**A security incident** (someone got in, or data got out) is written down as a [postmortem](postmortems/): what happened, what it reached, what was done. For a database of this class the regulations ask for the record; a report to the Privacy Protection Authority is asked of the larger classes. If people could be harmed, report and tell them anyway.
