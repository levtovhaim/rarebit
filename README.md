# How often each word was answered

Written by a scheduled job (.github/workflows/answer-counts.yml on main, ADR 0192). Not code: never merge it.

<month>/<database>.json holds, per category, how many valid answers of that month (UTC) matched each word of the
lists. A word is written as the game compares it: no niqqud, spaces or final letters. Nothing here says who answered,
in which room, or at what hour; the history shows the day, since only days that are over are counted. A month's total
is the sum of its files: a new database starts a file of its own.
