// Every player-facing string, in Hebrew. Code and comments stay in English (CLAUDE.md → Conventions).
import type { ResultLine } from "./protocol";

/** What each error code the game sends means to a player, and what to do about it. */
export const ERRORS: Record<string, string> = {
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
};

export function errorText(code: string | undefined): string {
  return (code && ERRORS[code]) || ERRORS.unavailable!;
}

export const T = {
  /** The game's name as players see it: the home screen, the tab, the share text. */
  name: "טיק טאק אות",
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
  createRoom: "פתיחת חדר",
  createRoomHint: "לשחק עם חברים: מקבלים קוד ושולחים אותו",
  quickplay: "משחק מהיר",
  quickplayHint: "לשחק עם מי שמחכה עכשיו",
  joinTitle: "יש לכם קוד?",
  codeLabel: "קוד חדר",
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
  accept: "מקבלים",
  reject: "פוסלים",
  yourAnswerIsVoted: "על התשובה שלכם מצביעים האחרים",
  voted: (accept: boolean) => (accept ? "הצבעתם: מקבלים" : "הצבעתם: פוסלים"),
  noOneToVote: "אין על מה להצביע",
  resultsTitle: (round: number) => `תוצאות סיבוב ${round}`,
  /**
   * The player's own result line in words, for a screen reader: the answer, its verdict, then the points
   * or the strike. Read with the results' heading, before everyone else's lines. (The words of yourAnswer
   * and strike, written out: T can't name itself in its own initializer.)
   */
  myResult: (line: Pick<ResultLine, "answer" | "verdict" | "final" | "points" | "strike">) => {
    const { word } = verdictText(line);
    const answer = line.answer ? `התשובה שלכם: ${line.answer}. ${word}.` : `התשובה שלכם: ${word}.`;
    return `${answer} ${line.strike ? "פסילה" : line.points === 1 ? "נקודה אחת" : `${line.points} נקודות`}.`;
  },
  nextRoundIn: "הסיבוב הבא בעוד",
  lastRound: "זה היה הסיבוב האחרון",
  finalRankingIn: "הדירוג הסופי בעוד",
  strike: "פסילה",
  standings: "טבלה",
  gameOver: "המשחק נגמר",
  winner: "במקום הראשון",
  tie: "תיקו במקום הראשון",
  playAgain: "למשחק חדש",
  rematch: "משחק חוזר עם אותם שחקנים",
  rematchJoin: "להצטרף למשחק החוזר",
  rematchHint: "חדר חדש לשחקנים מהמשחק הזה, בלי להקליד קוד",
  rematchWaiting: (names: string[]) => `כבר מחכים שם: ${new Intl.ListFormat("he", { type: "conjunction" }).format(names)}`,
  rematchStarted: "המשחק החוזר כבר התחיל בלעדיכם. אפשר לפתוח משחק חדש.",
  reconnecting: "החיבור נפל. מתחברים מחדש…",
  serverSwitching: "השרת מתחלף. מתחברים מחדש…",
  lostTitle: "אי אפשר לחזור לחדר",
  lostBody: "אולי המשחק נגמר, או שהחדר נסגר.",
  backHome: "לדף הבית",
  tryAgain: "לנסות שוב",
  connecting: "מתחברים…",
} as const;

/** A result line's verdict as a mark and a word: never by color alone. */
export function verdictText(line: Pick<ResultLine, "verdict" | "final">): { mark: string; word: string } {
  switch (line.verdict) {
    case "valid":
      return { mark: "✓", word: "נכון" };
    case "invalid":
      return { mark: "✗", word: "לא נכון" };
    case "unknown":
      return line.final === "valid" ? { mark: "✓", word: "התקבל בהצבעה" } : { mark: "✗", word: "נדחה בהצבעה" };
    case "empty":
      return { mark: "–", word: "בלי תשובה" };
    case "blocked":
      return { mark: "⊘", word: "נחסם" };
  }
}
