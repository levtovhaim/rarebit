# 0197. What Israeli law asks of the site: a named operator, a private address, and an accessibility statement

- **Status:** accepted
- **Date:** 2026-12-29
- **Deciders:** platform owner

## Context

The game is public at `https://tiktakot.app`: free, in Hebrew, with no accounts, ads or payments, run by one private person. The privacy page said in detail what is kept and for how long. On 2026-12-29 the page and the site were read against the law's text. This is an engineer's reading, not legal advice.

| Law | What it asks | The site before this change |
|---|---|---|
| Privacy Protection Law 5741-1981, section 11, since amendment 13 (August 2025) | whoever asks a person for information says whether giving it is a duty and what follows from refusing, what it's for, who runs the database and how to reach them, who else gets it, and the rights to see and correct it | the purpose and the recipients only |
| The same law, sections 13 and 14 | a person may see what is kept about them, and ask to correct or delete what's wrong | nothing said, and no private way to ask: the only contact was a public GitHub issue, which needs an account |
| Privacy Protection (Data Security) Regulations 2017, for a database one person runs | a written record of the database, protection against intrusion, supported software, security incidents written down | all but the record |
| Privacy Protection (Transfer Abroad) Regulations 2001 | the country may receive data from EU states on their terms, and the host undertakes in writing to protect it | the server is in Germany; the host's data processing agreement wasn't noted anywhere |
| Equal Rights for Persons with Disabilities Law, and its service regulations 2013, regulation 35 | a site that gives a public service meets Israeli Standard 5568 at level AA, and publishes an accessibility statement with contact details. An operator with a yearly turnover up to NIS 100,000 is exempt from the adjustments | the level is checked in CI (ADR 0126); no statement |

Registering the database, a privacy officer, a security officer, an accessibility coordinator (from 25 employees) and an age check aren't asked of a site this size. Bills on minors and social networks were before the Knesset in 2026; no source found shows one passed.

Reading the page as a keyboard user or at a high zoom found bugs too: the lobby's focused link and the player buttons could sit under the actions stuck to the bottom of the screen; at a 400% zoom those actions covered most of the page and a round's answer field was cut off; and on a phone 659 px high the home's nickname field opened hidden under the first button.

## Decision

**The site says who runs it and how to write to them in private, tells the player their rights, and publishes an accessibility statement that claims only what a test proves. It does so though the exemption probably covers it.**

- **The privacy page** (`#privacy`) opens with who runs the site, that giving information is voluntary and what happens without it, what it's for and who sees it; it adds the rights to see, correct and delete, how to have a name or word taken down, and a few lines for children and parents. The contact is an email address (`CONTACT_EMAIL` in `apps/web/src/legal.ts`). A unit test refuses a placeholder there, and checks that each thing section 11 lists is said.
- **Beside the nickname field,** one line says that a real name isn't needed and that everyone in the room sees it.
- **The accessibility statement** (`#accessibility`) is linked next to the privacy page at the top of the home. It names the standard, what was done, what isn't good yet (the 20-second round and the 15-second vote, no session yet with people who use a screen reader daily) and where to write. `tests/e2e/specs/accessibility.spec.ts` plays a round from the keyboard alone and a game at a 400% zoom, on every browser, so the statement can't outlive the truth.
- **The layout bugs are fixed:** a focused control scrolls clear of the stuck actions, the home's actions follow the nickname field instead of covering it, on a very short screen no actions are stuck, and a round has a smaller layout there.
- **[docs/data-record.md](../data-record.md)** is the written record of the database. [The runbook](../runbooks/site-requests.md) says how to answer a request, and by when.

## Alternatives considered

| Option | Why not |
|---|---|
| Rely on the turnover exemption and publish no statement | The exemption is from the adjustments; guides disagree on whether the statement goes with it. A page costs nothing, and gives someone who is stuck a way to say so |
| An accessibility widget or overlay | A third party's script on every page, which the page's CSP and its "no third parties" promise both refuse, and it doesn't fix what the page itself gets wrong |
| A contact form | It would store messages on the server: more personal data to keep, protect and delete than an email |
| Keep the GitHub issue as the contact | It's public and needs an account: the wrong place to ask about your own data, or to have a name removed |
| Ask the player's age, or a parent's consent | No law asks it of this site today, and an age is one more thing to keep. The page tells children and parents what to watch for |
| Longer rounds on request | A room shares one clock. A setting for a private room's round length would help, and is a change to the game |

## Consequences

- **Good:** a player can find out who holds their data and reach them in private; the claims are tested; the nickname field is visible on every phone.
- **Bad / risks:**
  - a name and an address are public, on the site and in this repository's history; the address gets spam;
  - requests must be answered within 30 days, by a person;
  - the answers kept have no name, room or address, by design (ADR 0168), so most requests end with explaining that;
  - the law was read in an unofficial consolidated text (Wikisource), and whether a free hobby site counts as a "public service" isn't settled there. A lawyer hasn't looked at it.
- **Follow-ups:** a game with people who use a screen reader; read the laws again when the site earns money, gets accounts or ads, or a law on minors online passes.

## How we'll know it was right

A message to the address gets an answer in time, and nobody has to ask in public. The statement's tests stay green; if one of its claims has to be softened to keep them so, the page went backwards.
