// Hebrew, the game's one locale today: every player-facing string, keyed by id, with the language and
// direction it's written in (src/locale.ts, ADR 0136). Another language is a file beside this one with the
// same keys and the same signatures. Code and comments stay in English (CLAUDE.md → Conventions).
import { verdictKey, type VerdictKey } from "../verdict";
import type { ResultLine } from "../protocol";

const lang = "he";
/** The game's name as players see it: the home screen, the tab, the share text. */
const name = "טיק טאק אות";
/** Who runs the site, as the privacy page names them: the law wants a name beside the contact (src/legal.ts). */
const operator = "חיים לב טוב";

/** A verdict in words, for the results and for a screen reader (src/copy.ts adds the mark). */
const verdicts: Record<VerdictKey, string> = {
  valid: "נכון",
  invalid: "לא נכון",
  acceptedByVote: "התקבל בהצבעה",
  rejectedByVote: "נדחה בהצבעה",
  empty: "בלי תשובה",
  blocked: "נחסם",
};

/** How the room voted on an answer, beside its verdict (ADR 0193). */
const voteCount = ({ yes, no }: NonNullable<ResultLine["votes"]>) => (yes + no === 0 ? "אף אחד לא הצביע" : `${yes} בעד, ${no} נגד`);

export const he = {
  lang,
  dir: "rtl" as "rtl" | "ltr",
  /** The page shell's text (index.html), filled in when the page is built (vite.config.ts). */
  page: {
    title: `${name} · ארץ עיר`,
    description: "ארץ עיר לטלפון: אות, קטגוריה, 20 שניות. התשובה הנדירה מנצחת.",
    noscript: "כדי לשחק צריך JavaScript.",
    /**
     * The notice public/recover.js shows when the page's files come from two versions during a rollout
     * (ADR 0147): while it reloads the page by itself, when it gives up, and when the page is already in use.
     */
    recover: {
      wait: "המשחק מתעדכן לגרסה חדשה. הדף ייטען מחדש בעוד רגע.",
      failed: "הדף לא נטען כמו שצריך. נסו לטעון אותו מחדש בעוד רגע.",
      stale: "יש גרסה חדשה של המשחק. אפשר לטעון מחדש כשנוח, ותחזרו לאותו מקום במשחק.",
      reload: "טעינה מחדש",
    },
  },
  /** What each error code the game sends means to a player, and what to do about it. */
  errors: {
    bad_request: "משהו בבקשה לא תקין. רעננו את הדף ונסו שוב.",
    rate_limited: "יותר מדי פעולות ברצף. נסו שוב בעוד רגע.",
    bad_nickname: "כינוי צריך 2–16 אותיות בעברית או באנגלית, ספרות או רווחים.",
    nickname_blocked: "הכינוי הזה לא מתאים למשחק. בחרו כינוי אחר.",
    nickname_taken: "הכינוי כבר תפוס בחדר הזה. בחרו כינוי אחר.",
    not_found: "אין חדר עם הקוד הזה. בדקו את הקוד ונסו שוב.",
    room_full: "החדר מלא: אפשר עד 8 שחקנים.",
    already_started: "המשחק בחדר הזה כבר התחיל.",
    bad_token: "אי אפשר לחזור לחדר הזה מהמכשיר הזה.",
    not_in_room: "אתם כבר לא בחדר.",
    not_host: "רק מי שפתח את החדר יכול להתחיל את המשחק.",
    not_enough_players: "צריך לפחות שני שחקנים כדי להתחיל.",
    not_allowed: "אי אפשר לעשות את זה עכשיו.",
    not_accepting: "הזמן נגמר: התשובה לא נקלטה.",
    too_late: "הזמן נגמר: התשובה לא נקלטה.",
    not_playing: "נפסלתם בסיבוב קודם, אז אין צורך לענות. הנקודות שלכם נשמרות.",
    not_voting: "ההצבעה כבר נגמרה.",
    draining: "השרת מתחלף. מתחברים מחדש…",
    busy: "עומס רגעי. נסו שוב.",
    unavailable: "יש תקלה בשרת. נסו שוב בעוד רגע.",
    too_many_connections: "יותר מדי חיבורים מהרשת הזאת. סגרו לשוניות אחרות של המשחק.",
    // The per-address limits every game server shares (ADR 0130): by default a minute's window.
    too_many_attempts: "יותר מדי ניסיונות חיבור מהרשת הזאת. ננסה שוב בעוד רגע…",
    too_many_joins: "יותר מדי כניסות לחדרים מהרשת הזאת. נסו שוב בעוד דקה.",
    too_many_rooms: "נפתחו יותר מדי חדרים מהרשת הזאת. נסו שוב בעוד דקה.",
    // Reports, a per-address limit like the ones above (ADR 0134): by default 10 a minute.
    too_many_reports: "יותר מדי דיווחים מהרשת הזאת. אפשר לדווח שוב בעוד דקה.",
    connect_failed: "אין חיבור לשרת. בדקו את האינטרנט ונסו שוב.",
  },
  verdicts,
  strings: {
    /** The game's name as players see it: the home screen, the tab, the share text. */
    name,
    tagline: "ארץ עיר לטלפון. התשובה הנדירה מנצחת.",
    howToTitle: "איך משחקים",
    /**
     * How a game goes, in four short lines. The numbers are the game's defaults (apps/game/src/config.ts:
     * MAX_ROUNDS 10, ROUND_SECONDS 20), which prod runs; the local compose stack plays shorter games.
     */
    howTo: [
      "10 סיבובים של אות וקטגוריה.",
      "יש 20 שניות לכתוב מילה מתאימה.",
      "תשובה נכונה ונדירה שווה יותר.",
      "מילה שלא במאגר? מצביעים עליה.",
    ],
    nicknameLabel: "הכינוי שלכם",
    nicknamePlaceholder: "למשל: נועה…",
    /** Under the field, before anything is typed: what the privacy law wants said with the question (ADR 0197). */
    nicknameNote: "לא חייבים שם אמיתי: כל מי שבחדר רואה אותו.",
    /** The home's two links to the information pages, as a screen reader names the group. */
    aboutLinks: "על האתר",
    createRoom: "פתיחת חדר",
    createRoomHint: "לשחק עם חברים: מקבלים קוד ושולחים אותו",
    quickplay: "משחק מהיר",
    quickplayHint: "לשחק עם מי שמחכה עכשיו",
    joinTitle: "יש לכם קוד?",
    codeLabel: "קוד חדר",
    /** Shown in place of joinTitle after a key a code can't have, such as a Hebrew letter. */
    codeLatinOnly: "הקוד באנגלית ובספרות",
    join: "הצטרפות",
    roomCode: "קוד החדר",
    scanToJoin: "סורקים ומצטרפים",
    shareLink: "שליחת קישור",
    copyLink: "העתקת קישור",
    roomLink: "קישור לחדר",
    linkCopied: "✓ הקישור הועתק: אפשר להדביק אותו בהודעה",
    copyByHand: "הקישור מסומן למעלה: העתיקו אותו ושלחו",
    players: (n: number, max: number) => `שחקנים · ${n} מתוך ${max}`,
    host: "פתח/ה את החדר",
    you: "את/ה",
    offline: "מנותק/ת",
    inRematch: "במשחק החוזר",
    startGame: "התחלת המשחק",
    needTwo: "צריך לפחות שני שחקנים",
    waitingForHost: "מחכים שמי שפתח את החדר יתחיל",
    lookingForPlayers: "מחפשים עוד שחקנים…",
    quickplayNeeds: "המשחק מתחיל כשמצטרפים מספיק שחקנים. אפשר לחכות כאן.",
    playBots: "שחקו נגד בוטים",
    playBotsHint: "בוטים ממלאים את המקומות הפנויים, והמשחק מתחיל עכשיו",
    bot: "בוט",
    startsIn: "המשחק מתחיל בעוד",
    leave: "יציאה מהחדר",
    round: (n: number, of: number) => `סיבוב ${n} מתוך ${of}`,
    points: (n: number) => `${n} נק׳`,
    category: "קטגוריה",
    letter: "אות",
    answerLabel: (category: string, letter: string) => `${category} ב־${letter}׳`,
    answerPlaceholder: "התשובה שלכם…",
    working: "רגע…",
    // Leaving a game in progress (ADR 0131): a header control on every game screen, then a confirmation.
    leaveGame: "יציאה",
    leaveGameLabel: "יציאה מהמשחק",
    leaveTitle: "לצאת מהמשחק?",
    leaveBody: "הנקודות שצברתם יישארו בטבלה, אבל לא תוכלו לחזור למשחק הזה או לנצח בו.",
    leaveEndsGame: "אין במשחק אנשים נוספים, אז הוא ייגמר כשתצאו.",
    leaveYes: "כן, לצאת",
    leaving: "יוצאים…",
    leaveNo: "להמשיך לשחק",
    left: "יצא/ה",
    // Mute and report (ADR 0134): a control on each other player's line, then a dialog.
    playerActions: "⋯",
    playerActionsLabel: (name: string) => `השתקה או דיווח: ${name}`,
    mute: "השתקה",
    unmute: "ביטול השתקה",
    muteBody: "בהשתקה השם והתשובות שלו/ה לא יוצגו לכם עד סוף החדר. זה רק אצלכם: אף אחד לא מקבל הודעה.",
    report: "דיווח",
    reporting: "מדווחים…",
    reported: "דיווחתם",
    reportBody: "דיווח נרשם ביומן של השרת עם שני הכינויים והתשובה של השחקן/ית בסיבוב הזה, כדי שאפשר יהיה לבדוק. לא כותבים בו כלום.",
    close: "סגירה",
    mutedName: "שחקן/ית מושתק/ת",
    hiddenAnswer: "מוסתר",
    send: "שליחה",
    yourAnswer: "התשובה שלכם",
    locked: "נקלטה",
    lockedAria: (answer: string) => `התשובה שלכם נקלטה: ${answer}`,
    canChange: "אפשר להחליף עד שהזמן נגמר",
    lockedFinal: "הזמן נגמר: זו התשובה שנספרת",
    sending: "שולחים…",
    didYouMeanLead: "האם התכוונתם ל־",
    useSuggestion: "כן, לתקן",
    keepMine: "לא, להשאיר את שלי",
    timeUp: "הזמן נגמר",
    secondsLeft: (n: number) => `נותרו ${n} שניות`,
    eliminated: "נפסלתם אחרי שלוש פסילות. הנקודות שלכם נשמרות, ואפשר עדיין לנצח.",
    waitingForCategories: "מחכים לקטגוריות. ממשיכים בעוד רגע…",
    voteTitle: "הצבעה",
    voteQuestion: (category: string, letter: string) => `זו תשובה טובה ל${category} ב־${letter}׳?`,
    /** The rule the game counts by (apps/game/src/rules.ts, voteAccepted). */
    voteRule: "כדי להתקבל צריך יותר בעד מנגד. תיקו פוסל.",
    voteCount,
    accept: "מקבלים",
    reject: "פוסלים",
    yourAnswerIsVoted: "על התשובה שלכם מצביעים האחרים",
    voted: (accept: boolean) => (accept ? "הצבעתם: מקבלים" : "הצבעתם: פוסלים"),
    noOneToVote: "אין על מה להצביע",
    resultsTitle: (round: number) => `תוצאות סיבוב ${round}`,
    /**
     * The player's own result line in words, for a screen reader: the answer, its verdict (with the vote's
     * count), then the points or the strike. Read with the results' heading, before everyone else's lines.
     * (The words of yourAnswer and strike, written out: the strings can't name themselves in their own initializer.)
     */
    myResult: (line: Pick<ResultLine, "answer" | "verdict" | "final" | "points" | "strike" | "votes">) => {
      const verdict = verdicts[verdictKey(line)];
      const word = line.votes ? `${verdict}, ${voteCount(line.votes)}` : verdict;
      const answer = line.answer ? `התשובה שלכם: ${line.answer}. ${word}.` : `התשובה שלכם: ${word}.`;
      return `${answer} ${line.strike ? "פסילה" : line.points === 1 ? "נקודה אחת" : `${line.points} נקודות`}.`;
    },
    nextRoundIn: "הסיבוב הבא בעוד",
    lastRound: "זה היה הסיבוב האחרון",
    finalRankingIn: "הדירוג הסופי בעוד",
    strike: "פסילה",
    /** Under a refused word (ADR 0194): the food and dessert categories refuse the plant list's words. */
    refusedWord: "ירק או פרי לבד לא נחשב",
    standings: "טבלה",
    gameOver: "המשחק נגמר",
    winner: "במקום הראשון",
    tie: "תיקו במקום הראשון",
    playAgain: "למשחק חדש",
    rematch: "משחק חוזר עם אותם שחקנים",
    rematchJoin: "להצטרף למשחק החוזר",
    rematchHint: "חדר חדש לשחקנים מהמשחק הזה, בלי להקליד קוד",
    rematchWaiting: (names: string[]) => `כבר מחכים שם: ${new Intl.ListFormat(lang, { type: "conjunction" }).format(names)}`,
    rematchStarted: "המשחק החוזר כבר התחיל בלעדיכם. אפשר לפתוח משחק חדש.",
    reconnecting: "החיבור נפל. מתחברים מחדש…",
    serverSwitching: "השרת מתחלף. מתחברים מחדש…",
    // The same notice once the connection is back, for the rest of its time on screen (src/notice.ts). About
    // as long as the line it replaces, so the notice keeps its height.
    reconnected: "החיבור חזר. אפשר להמשיך.",
    serverSwitched: "השרת הוחלף. אפשר להמשיך.",
    lostTitle: "אי אפשר לחזור לחדר",
    lostBody: "אולי המשחק נגמר, או שהחדר נסגר.",
    backHome: "לדף הבית",
    tryAgain: "לנסות שוב",
    connecting: "מתחברים…",
    // Moved here from the screens, so that every player-facing string is in the locale.
    /** The Latin wordmark beside the name on the home screen. */
    wordmark: "tiktakot",
    /** An example room code in the code field: Latin capitals and digits, as codes are. */
    codePlaceholder: "ABC234",
    /** The text the share sheet sends with the room's link. */
    shareText: (code: string) => `בואו לשחק ${name}. קוד החדר: ${code}`,
    /** The tag on a player out of the game after three strikes. */
    eliminatedTag: "נפסל/ה",
  },
  /**
   * The game's own keyboard for a round's answer on a touchscreen (src/Keyboard.tsx, ADR 0145). The letter
   * rows are a Hebrew phone keyboard's, left to right as the keys sit (the Israeli standard layout, SI 1452,
   * final forms where it puts them), so fingers find them where they always are.
   */
  keyboard: {
    rows: ["קראטוןםפ", "שדגכעיחלךף", "זסבהנמצתץ"],
    /** The marks answers use besides letters and spaces (ג'ירפה, ראש-העין), with the name a screen reader says. */
    marks: [
      { char: "'", name: "גרש" },
      { char: "-", name: "מקף" },
    ],
    /** The keys' group, as a screen reader names it. */
    label: "מקלדת עברית",
    space: "רווח",
    backspace: "מחיקה",
    /** Read with the answer field, after its label: where the keys are, and the way to the phone's own. */
    hint: "מקלידים במקשים שבתחתית המסך, או עוברים למקלדת של הטלפון בכפתור שמעל השדה.",
    /** The switch above the answer field, on a touchscreen: what a tap on it does. */
    usePhone: "למקלדת הטלפון",
    useGame: "למקלדת המשחק",
  },
  /**
   * The privacy notice and the terms of use (src/legal.ts, at #privacy). The notice says only what the code
   * does, on the server players reach: the environment ovh (deploy/envs/ovh, ADRs 0187 and 0188), one rented
   * server of OVHcloud's in Germany. Change it in the same pull request as anything that changes what is kept or
   * for how long, or where:
   *   apps/game/src/store.ts       the room keys and their TTLs (the reported pairs too), the rb:answers stream and its cap
   *   apps/game/src/config.ts      LOBBY_TTL_SECONDS (600) and ROOM_TTL_SECONDS (7200)
   *   apps/game/src/app.ts         what the client address is used for: the per-pod connection cap
   *   apps/game/src/limits.ts      the per-address counts in Redis, one RATE_LIMIT_WINDOW_SECONDS (60) each
   *   apps/game/src/log.ts         the game's logs (no address; nicknames and an answer only in a report)
   *   apps/game/src/engine.ts      report(): the fields of a player report's log line (ADR 0134)
   *   apps/game/src/metrics.ts     the metrics: counts only, no label with a room, player, nickname, answer or address
   *   apps/web/nginx.conf          the web server's access log
   *   apps/validator/internal/server/server.go  the validator's logs (category and letter, never the answer)
   *   deploy/platform/alloy        whose logs are collected: the game's and the validator's, not the web server's
   *   deploy/platform/loki         how long the collected logs are kept: retention_period (24h)
   *   platform/server/kubelet.yaml  each container's own log file on the server's disk, the web server's too: at most
   *                                containerLogMaxFiles (3) of containerLogMaxSize (10Mi), deleted with its pod
   *   deploy/platform/traefik      the way in: no access log (the chart's default)
   *   apps/web/src/session.ts      what the browser keeps (the seat, the nickname, whom it muted or reported, the keyboard chosen)
   *   apps/web/public/recover.js   what the browser keeps while the page reloads itself in a rollout (ADR 0147)
   *   deploy/apps/redis            Redis keeps nothing on disk
   *   deploy/envs/ovh/web          no stickiness, so no cookie (ADR 0187)
   *   apps/ingest/event.go         what ingest keeps of an answer event in Postgres: no room, player, nickname,
   *                                points or address, the time to the hour, a key only as keptKey allows (ADR 0168),
   *                                the answer as typed only as keptTyped does: accepted by vote, never of a category
   *                                of real people (ADR 0195)
   *   apps/validator/internal/migrate/migrations/0003_ingest_answers.sql  the table, and maintain_partitions()'s
   *                                retention: a month's rows go once 12 whole months have passed after it
   *   apps/validator/internal/migrate/migrations/0006_voted_words.sql  which of the words players voted in are public;
   *                                .github/workflows/voted-words.yml proposes them for the lists, in the repository
   *                                (ADR 0195)
   *   deploy/platform/postgres     the database's backups: on the server, only once their storage is set (ADR 0189)
   *   apps/validator/internal/migrate/migrations/0004_answer_counts.sql  the public counts per month, category and
   *                                word, which .github/workflows/answer-counts.yml saves in the repository (ADR 0192)
   */
  legal: {
    /** The home screen's link. */
    link: "פרטיות ותנאי שימוש",
    title: "פרטיות ותנאי שימוש",
    updated: "עדכון אחרון: 29 בדצמבר 2026",
    intro: "טיק טאק אות הוא משחק מילים חינמי, בלי הרשמה ובלי חשבונות. כאן כתוב מי מפעיל אותו, מה נשמר כשמשחקים, לכמה זמן, מה הזכויות שלכם ומה הכללים.",
    sections: [
      {
        /** What section 11 of the Privacy Protection Law wants said when information is asked for (ADR 0197). */
        title: "מי מפעיל את האתר, ולמה נשמר מידע",
        items: [
          `את האתר מפעיל אדם פרטי: ${operator}. זה מי שאחראי על המידע שנשמר בו. כתובת הדוא״ל לפניות נמצאת בסוף הדף.`,
          "אין חובה חוקית למסור לנו מידע, וזה תלוי רק ברצון שלכם. בלי כינוי אי אפשר להצטרף לחדר, ובלי תשובה מפסידים את הסיבוב.",
          "הכינוי לא צריך להיות השם שלכם, ועדיף שלא יהיה. אל תכתבו בכינוי או בתשובה פרטים שמזהים אתכם או אדם אחר.",
          "המידע משמש רק כדי להפעיל את המשחק, לטפל בדיווחים על שחקנים, לחשב כמה כל מילה נדירה ולפרסם כמה פעמים היא נענתה, להשלים את רשימות המילים, ולהגן על השרת מהצפה ומתקלות.",
          "רואים אותו השחקנים שאיתכם בחדר ומי שמפעיל את האתר. הוא שמור על שרת שכור בגרמניה. לאף אחד אחר הוא לא נמסר, חוץ מהמילים שמתפרסמות בלי שום פרט על מי שענה (למטה).",
        ],
      },
      {
        title: "מה נשמר בשרת",
        items: [
          "הכינוי שבחרתם והתשובות שלכם בכל סיבוב נשמרים עם החדר, ומוצגים לכל השחקנים בו. במשחק מהיר אלה שחקנים שאתם לא מכירים.",
          "חדר נשמר עד 10 דקות אחרי השינוי האחרון בו לפני שהמשחק מתחיל ואחרי שהוא נגמר, ועד שעתיים אחרי השינוי האחרון בזמן משחק. אחר כך הוא נמחק מעצמו.",
          "כל תשובה ששחקן שולח נכנסת גם לרשימת תשובות, לחישוב נדירות המילים: קוד החדר, הסיבוב, הקטגוריה, האות, התשובה, התוצאה, הניקוד, השעה ומזהה אקראי של השחקן בחדר, בלי הכינוי. הרשימה שומרת רק כ־100,000 תשובות אחרונות. תשובה שהמסנן חסם נכנסת אליה ריקה.",
          "החדרים ורשימת התשובות נשמרים בזיכרון בלבד, לא בדיסק: הם נמחקים גם כשהשרת שמחזיק אותם מופעל מחדש.",
          "שירות נפרד מעתיק מרשימת התשובות למסד הנתונים של המשחק רק את מה שצריך לחישוב הנדירות ולהשלמת רשימות המילים: הקטגוריה, האות, התוצאה והשעה (בלי הדקות). את התשובה עצמה, בצורה המנורמלת שבה היא נבדקת מול רשימות המילים, הוא מעתיק רק כשהיא נמצאה ברשימות, או כשהתקבלה בהצבעה והיא כתובה באותיות עבריות בלבד. תשובה שהתקבלה בהצבעה הוא מעתיק גם כמו שהוקלדה, כדי שאפשר יהיה להוסיף אותה לרשימות המילים (אם יש בה 2 עד 30 תווים: אותיות עבריות, רווח, מקף וגרש). בקטגוריות ״מפורסם״ ו״שם של דמות היסטורית״ הוא לא מעתיק אותה כמו שהוקלדה. הוא לא מעתיק את קוד החדר, את מזהה השחקן, את הכינוי, את הניקוד או כתובת IP. כל שורה נושאת תמצית (hash) של מזהה התשובה במשחק, רק כדי שתשובה לא תיספר פעמיים; מי שיודע את קוד החדר, את מספר הסיבוב ואת מזהה השחקן יכול לחשב אותה.",
          "השורות האלה נמחקות אחרי 13 חודשים לכל היותר (אם השרת מושבת באותו זמן, כשהוא חוזר לפעול). מסד הנתונים שמור על הדיסק של השרת. אם הוא יגובה, הגיבוי עלול להחזיק עותק של שורות גם אחרי שנמחקו ממנו.",
          "סיכום אחד הוא ציבורי ונשמר לתמיד: כמה פעמים נענתה בכל חודש כל מילה מרשימות המילים שלנו. הוא מתפרסם באתר ונשמר במאגר הקוד ב־GitHub. יש בו רק החודש, הקטגוריה, המילה והמספר, בלי שום פרט על מי שענה או על החדר. הוא מתעדכן פעם ביום, רק על ימים שהסתיימו, ולכן אפשר לראות בו באיזה יום נענתה מילה, אבל לא באיזו שעה. מילה שלא נמצאת ברשימות לא נכנסת אליו.",
          "גם מילים שהתקבלו בהצבעה עשויות להתפרסם. מילה שלא נמצאת ברשימות, והתקבלה בהצבעה בשני משחקים נפרדים או יותר, מתפרסמת באתר כמו שהוקלדה, עם הקטגוריה ומספר המשחקים, ומוצעת לרשימות המילים במאגר הקוד הציבורי ב־GitHub. לא כתוב מי הקליד אותה, באיזה חדר או באיזו שעה, אבל לפי היום שבו היא מופיעה אפשר לדעת באיזה יום היא התקבלה. אדם קורא כל מילה כזאת לפני שהיא נכנסת לרשימות. מהאתר היא נמחקת לכל המאוחר יחד עם השורות שלה (למעלה); מה שהוצע במאגר, גם אם נדחה, נשאר שם לתמיד. מהקטגוריות ״מפורסם״ ו״שם של דמות היסטורית״ לא מתפרסמת שום מילה.",
          "כדי להקטין את הסיכוי ששם מלא של אדם יתפרסם, לא כל תשובה של כמה מילים מתפרסמת (גם מקף מפריד בין מילים). בקטגוריות של שמות פרטיים ושמות משפחה לא מתפרסמת אף תשובה כזאת. בקטגוריה ״דמות בדיונית״ לא מתפרסמת תשובה שאחת המילים בה היא שם פרטי או שם משפחה מהרשימות, ובשאר הקטגוריות לא מתפרסמת תשובה שיש בה גם שם פרטי וגם שם משפחה מהרשימות. שם שלא נמצא ברשימות שלנו, או שם פרטי לבד, עלול להתפרסם. מי שקורא את המילים ומוצא שם של אדם פרטי מוחק אותו מהאתר ולא מכניס אותו לרשימות, אבל בהיסטוריה של המאגר ב־GitHub הוא נשאר.",
        ],
      },
      {
        title: "כתובת IP ויומנים",
        items: [
          "כתובת ה־IP משמשת להגבלת מספר החיבורים, החדרים, הכניסות לחדרים והדיווחים מאותה רשת, נגד הצפה. שרת המשחק מחזיק אותה בזיכרון כל עוד החיבור פתוח, וסופר את הניסיונות ממנה בזיכרון השרתים עד דקה.",
          "שרת האתר רושם ביומן כל בקשה: השעה, כתובת ה־IP, סוג הדפדפן והכתובת שנפתחה, בלי קוד החדר. שרת הכניסה, שכל הבקשות עוברות דרכו, לא רושם אותן. יומני שרת המשחק לא כוללים כתובות IP. כינויים ותשובות נכנסים אליהם רק בדיווח על שחקן (למטה). יומני השרת שבודק את התשובות כוללים רק את הקטגוריה והאות, בלי התשובה עצמה.",
          "היומנים של שרת המשחק ושל השרת שבודק את התשובות נאספים למאגר יומנים אחד בתוך המערכת שלנו, כדי לאתר תקלות. כל שורה נשמרת שם יום אחד ונמחקת לכל המאוחר אחרי יומיים. יומן שרת האתר לא נאסף אליו.",
          "חוץ מזה, כל אחד מהשרתים האלה, וגם שרת האתר, כותב את היומן שלו לקובץ על הדיסק. הקובץ לא נמחק לפי זמן: השורות הישנות נמחקות כשהוא מגיע לכ־30 מגה־בייט, וכולו נמחק כשמותקנת גרסה חדשה של אותו שרת.",
          "מדדי התפעול (כמה משחקים, כמה תשובות, כמה דיווחים, זמני תגובה) הם מספרים בלבד, בלי כינויים, תשובות או כתובות.",
        ],
      },
      {
        title: "השתקה ודיווח",
        items: [
          "אפשר להשתיק שחקן אחר מרשימת השחקנים: השם והתשובות שלו לא יוצגו אצלכם עד שתעזבו את החדר. ההשתקה לא נשלחת לשרת, ואף אחד לא מקבל עליה הודעה.",
          "דיווח על שחקן נרשם ביומן של שרת המשחק: קוד החדר, הסיבוב, המזהים והכינויים שלכם ושל השחקן, והתשובה שלו בסיבוב הזה. אין בו טקסט חופשי ולא כתובת IP, והשחקן לא מקבל עליו הודעה. הוא נשמר כמו שאר השורות ביומן הזה, ונמחק איתן (למעלה).",
          "כדי לא לרשום אותו דיווח פעמיים, השרת זוכר עם החדר מי דיווח על מי בו (לפי המזהים בחדר, בלי כינויים), ושוכח את זה כשהחדר נמחק.",
        ],
      },
      {
        title: "מה נשמר בטלפון שלכם",
        items: [
          "הדפדפן שומר את הכינוי האחרון, את קוד החדר ומפתח שמחזירים אתכם לחדר אחרי רענון, את מי השתקתם ועל מי דיווחתם בחדר הזה, ואם בחרתם להקליד תשובות במקלדת של הטלפון. אפשר למחוק אותם בניקוי נתוני האתר בדפדפן.",
          "אם קובצי הדף מגיעים משתי גרסאות בזמן עדכון, הדף נטען מחדש מעצמו, והדפדפן סופר בלשונית הזו כמה פעמים, עד שהדף נטען.",
          "האתר לא שומר עוגיות (cookies) בדפדפן.",
        ],
      },
      {
        title: "מה לא קורה",
        items: [
          "אין פרסומות, אין כלי מעקב ואין אנליטיקה של צד שלישי. הדף טוען קבצים רק מהאתר עצמו.",
          "אנחנו לא מוכרים מידע, ולא מעבירים לאף אחד מידע על שחקנים. מה שמתפרסם הוא רק סיכום המילים והמילים שהתקבלו בהצבעה (למעלה), בלי שום פרט על מי שענה. כל השרתים שמוזכרים כאן רצים על מחשב אחד בגרמניה, של חברת OVHcloud, שמארחת אותו עבורנו.",
        ],
      },
      {
        /** Sections 13 and 14 of the law, and what the site can really find (docs/runbooks/site-requests.md). */
        title: "הזכויות שלכם",
        items: [
          "לפי חוק הגנת הפרטיות אתם יכולים לבקש לראות את המידע שנשמר עליכם, ולבקש לתקן או למחוק מידע לא נכון, לא שלם, לא ברור או לא מעודכן. כותבים לכתובת שבסוף הדף, ומקבלים תשובה בתוך 30 יום.",
          "אין חשבונות, והתשובות במסד הנתונים שמורות בלי כינוי, בלי קוד חדר ובלי כתובת IP, לכן ברוב המקרים אי אפשר לדעת איזה מידע שייך למי. כדי שיהיה אפשר לחפש, כתבו מתי שיחקתם, באיזה כינוי, ואם אתם זוכרים גם את קוד החדר.",
          "מצאתם במילים שמתפרסמות שם של אדם פרטי, או מילה פוגעת? כתבו לנו את המילה ואת הקטגוריה, ונמחק אותה מהאתר ומרשימות המילים. בהיסטוריה של המאגר ב־GitHub היא נשארת.",
          "כשאתם כותבים לנו, כתובת הדוא״ל שלכם ומה שכתבתם משמשים רק כדי לטפל בפנייה.",
          "אפשר גם להתלונן ברשות להגנת הפרטיות, במשרד המשפטים.",
        ],
      },
      {
        title: "ילדים",
        items: [
          "במשחק מהיר משחקים עם אנשים שלא מכירים, ורואים את הכינויים והתשובות שלהם. ילדים: בקשו רשות מההורים לפני שמשחקים, ואל תכתבו שם מלא, בית ספר, כתובת או מספר טלפון.",
          "הורים: בחדר פרטי משחקים רק עם מי שקיבל את הקוד. אין במשחק צ׳אט, והאתר לא בודק גיל. אפשר לפנות אלינו גם בשם הילדים.",
        ],
      },
      {
        title: "תנאי שימוש",
        items: [
          "המשחק חינמי ומוצע כמו שהוא, בלי התחייבות. הוא עלול להפסיק לפעול לזמן מה, ומשחק עלול להיקטע באמצע, למשל כשמעדכנים את השרת או מפעילים אותו מחדש.",
          "בחרו כינוי ותשובות שלא פוגעים באחרים. אסור להטריד, להתחזות או לכתוב תוכן פוגעני. מסנן מילים חוסם חלק מהביטויים הפוגעניים, לא את כולם.",
          "אסור לנסות לשבש את המשחק או להעמיס עליו, למשל בסקריפט שפותח חדרים או חיבורים בלי הפסקה. יש הגבלות קצב, ובקשות שחורגות מהן נדחות.",
          "הניקוד וכל הכרעה במשחק נקבעים בשרת. אין פרסים.",
          "הדף הזה עשוי להשתנות. תאריך העדכון האחרון כתוב בראשו.",
        ],
      },
    ],
    contactTitle: "יצירת קשר",
    contact: "לשאלות, לבקשות על המידע שלכם או כדי להסיר שם או מילה:",
    code: "קוד המשחק פתוח, ברישיון MIT. מה שכותבים במאגר גלוי לכולם, לכן אל תכתבו שם פרטים אישיים:",
    back: "חזרה למשחק",
  },
  /**
   * The accessibility statement (src/legal.ts, at #accessibility; ADR 0197). It claims only what is checked:
   *   tests/e2e/specs/a11y.spec.ts           axe on every screen of a game, and where focus goes on a new screen
   *   tests/e2e/specs/accessibility.spec.ts  axe on this page; a round, its vote and its results by keyboard
   *                                          alone; nothing cut off at 320 px wide, which is a 400% zoom
   *   apps/game/src/config.ts                ROUND_SECONDS (20) and VOTE_SECONDS (15)
   *   tests/e2e/specs/motion.spec.ts         reduced motion
   *   docs/runbooks/site-requests.md         what happens to a message about it
   * and names what isn't: change it, and its date, with the thing it describes.
   */
  accessibility: {
    /** The home screen's link. */
    link: "הצהרת נגישות",
    title: "הצהרת נגישות",
    updated: "עדכון אחרון: 29 בדצמבר 2026",
    intro: "אנחנו רוצים שכל אחד ואחת יוכלו לשחק. כאן כתוב מה נעשה בשביל זה, מה עוד לא מושלם, ואיך מדווחים על בעיה.",
    sections: [
      {
        title: "לפי מה עובדים",
        items: [
          "אנחנו מכוונים להנחיות הנגישות הבינלאומיות, WCAG 2.2, ברמה AA. התקן הישראלי לנגישות אתרים, ת״י 5568, מבוסס על גרסה מוקדמת יותר שלהן.",
          "בכל שינוי באתר, בדיקה אוטומטית עוברת על מסכי המשחק ועל הדף הזה. אם היא מוצאת בעיה, השינוי לא עולה לאתר. בדיקה כזאת מוצאת רק חלק מהבעיות.",
        ],
      },
      {
        title: "מה נעשה",
        items: [
          "אפשר לשחק במקלדת בלבד, ורואים תמיד על איזה כפתור או שדה עומדים.",
          "לכל כפתור, שדה וכותרת יש שם שקורא מסך יכול להקריא. כשהמסך מתחלף, קורא המסך עובר לכותרת החדשה, ובסיבוב לשדה התשובה.",
          "אפשר להגדיל את הדף בדפדפן עד 400%, והתוכן מסתדר מחדש ברוחב המסך.",
          "הטקסט כהה על רקע בהיר. תוצאה של תשובה מסומנת גם בסימן ובמילה, לא רק בצבע.",
          "מי שביקש במכשיר שלו להפחית תנועה מקבל משחק בלי אנימציות.",
        ],
      },
      {
        title: "מה עוד לא מושלם",
        items: [
          "לכל סיבוב יש 20 שניות, ולהצבעה על מילה עד 15 שניות. אי אפשר להאריך אותן: הזמן הוא חלק מהמשחק, והוא זהה לכל מי שבחדר.",
          "עוד לא בדקנו משחק שלם עם אנשים שמשתמשים בקורא מסך ביום־יום, ולכן יכול להיות שמשהו שם לא נוח או לא ברור.",
          "כינויים ותשובות נכתבים על ידי השחקנים, ולא תמיד קורא מסך יקריא אותם נכון.",
        ],
      },
    ],
    contactTitle: "נתקלתם בבעיה?",
    contact: "כתבו לנו מה ניסיתם לעשות, באיזה מסך, ובאיזה דפדפן או קורא מסך, ונעשה מה שאפשר כדי לתקן. לאתר אין רכז נגישות, והפנייה מגיעה ישר למי שמפעיל אותו. הכתובת:",
    back: "חזרה למשחק",
  },
};
