// The privacy notice and the terms of use, in Hebrew, at #privacy: the home screen links to it, and the
// link works under any path prefix with no server route (the fragment never leaves the browser).
//
// The notice says only what the code does. Change it in the same pull request as anything that changes
// what is kept or for how long:
//   apps/game/src/store.ts       the room keys and their TTLs, the rb:answers stream and its cap
//   apps/game/src/config.ts      LOBBY_TTL_SECONDS (600) and ROOM_TTL_SECONDS (7200)
//   apps/game/src/app.ts         what the client address is used for: the per-pod connection cap
//   apps/game/src/limits.ts      the per-address counts in Redis, one RATE_LIMIT_WINDOW_SECONDS (60) each
//   apps/game/src/log.ts         the game's logs (no address; nicknames and an answer only in a report)
//   apps/game/src/engine.ts      report(): the fields of a player report's log line (ADR 0134)
//   apps/web/nginx.conf          the web server's access log
//   apps/web/src/session.ts      what the browser keeps (the seat, the nickname, whom it muted or reported)
//   deploy/apps/redis            Redis keeps nothing on disk
//   deploy/apps/web              the load balancer's stickiness cookie
// Postgres holds the word lists only: answers aren't written there today.
import { useEffect, useState } from "react";

export const LEGAL_HASH = "#privacy";

/** Whether an address's fragment opens the page. */
export function isLegalHash(hash: string): boolean {
  return hash === LEGAL_HASH;
}

/** The page is open while the address ends in #privacy; the back button and the back link close it. */
export function useLegalPage(): boolean {
  const [open, setOpen] = useState(() => isLegalHash(location.hash));
  useEffect(() => {
    const onHash = () => {
      const next = isLegalHash(location.hash);
      setOpen(next);
      // The back link goes to "#": leave the address clean, as a reload or a share would want it.
      if (!next && location.href.endsWith("#")) history.replaceState(null, "", location.pathname + location.search);
    };
    addEventListener("hashchange", onHash);
    return () => removeEventListener("hashchange", onHash);
  }, []);
  return open;
}

export interface LegalSection {
  title: string;
  items: string[];
}

export const LEGAL = {
  /** The home screen's link. */
  link: "פרטיות ותנאי שימוש",
  title: "פרטיות ותנאי שימוש",
  updated: "עדכון אחרון: 9 בדצמבר 2026",
  intro: "טיק טאק אות הוא משחק מילים חינמי, בלי הרשמה ובלי חשבונות. כאן כתוב מה נשמר כשמשחקים, לכמה זמן, ומה הכללים.",
  sections: [
    {
      title: "מה נשמר בשרת",
      items: [
        "הכינוי שבחרתם והתשובות שלכם בכל סיבוב נשמרים עם החדר, ומוצגים לכל השחקנים בו. במשחק מהיר אלה שחקנים שאתם לא מכירים.",
        "חדר נשמר עד 10 דקות אחרי השינוי האחרון בו לפני שהמשחק מתחיל ואחרי שהוא נגמר, ועד שעתיים אחרי השינוי האחרון בזמן משחק. אחר כך הוא נמחק מעצמו.",
        "כל תשובה ששחקן שולח נכנסת גם לרשימת תשובות, לחישוב נדירות המילים: קוד החדר, הסיבוב, הקטגוריה, האות, התשובה, התוצאה, הניקוד, השעה ומזהה אקראי של השחקן בחדר, בלי הכינוי. הרשימה שומרת רק כ־100,000 תשובות אחרונות. תשובה שהמסנן חסם נכנסת אליה ריקה.",
        "החדרים ורשימת התשובות נשמרים בזיכרון בלבד, לא בדיסק: הם נמחקים גם כשהשרת שמחזיק אותם מופעל מחדש.",
        "מסד הנתונים של המשחק מחזיק רק את רשימות המילים. תשובות לא נשמרות בו.",
      ],
    },
    {
      title: "כתובת IP ויומנים",
      items: [
        "כתובת ה־IP משמשת להגבלת מספר החיבורים, החדרים והכניסות לחדרים מאותה רשת, נגד הצפה. שרת המשחק מחזיק אותה בזיכרון כל עוד החיבור פתוח, וסופר את הניסיונות ממנה בזיכרון השרתים עד דקה.",
        "שרת האתר רושם ביומן כל בקשה: השעה, כתובת ה־IP, סוג הדפדפן והכתובת שנפתחה, בלי קוד החדר. יומני שרת המשחק לא כוללים כתובות IP. כינויים ותשובות נכנסים אליהם רק בדיווח על שחקן (למטה).",
        "היומנים נשארים על השרת שכתב אותם ולא נאספים לשום מאגר. הם נמחקים כשהשרת מוחלף או מכובה.",
        "מדדי התפעול (כמה משחקים, כמה תשובות, כמה דיווחים, זמני תגובה) הם מספרים בלבד, בלי כינויים, תשובות או כתובות.",
      ],
    },
    {
      title: "השתקה ודיווח",
      items: [
        "אפשר להשתיק שחקן אחר מרשימת השחקנים: השם והתשובות שלו לא יוצגו אצלכם עד שתעזבו את החדר. ההשתקה לא נשלחת לשרת, ואף אחד לא מקבל עליה הודעה.",
        "דיווח על שחקן נרשם ביומן של שרת המשחק: קוד החדר, הסיבוב, המזהים והכינויים שלכם ושל השחקן, והתשובה שלו בסיבוב הזה. אין בו טקסט חופשי ולא כתובת IP, והשחקן לא מקבל עליו הודעה. הוא נמחק עם היומן.",
      ],
    },
    {
      title: "מה נשמר בטלפון שלכם",
      items: [
        "הדפדפן שומר את הכינוי האחרון, את קוד החדר ומפתח שמחזירים אתכם לחדר אחרי רענון, ואת מי השתקתם ועל מי דיווחתם בחדר הזה. אפשר למחוק אותם בניקוי נתוני האתר בדפדפן.",
        "שרת הכניסה (load balancer) שם עוגייה טכנית אחת (AWSALB) לשעה, כדי שכל קובצי הדף יגיעו מאותו שרת בזמן עדכון גרסה. אין בה מידע עליכם.",
      ],
    },
    {
      title: "מה לא קורה",
      items: [
        "אין פרסומות, אין כלי מעקב ואין אנליטיקה של צד שלישי. הדף טוען קבצים רק מהאתר עצמו.",
        "אנחנו לא מוכרים מידע ולא מעבירים אותו לאף אחד. השרתים רצים ב־Amazon Web Services, באזור פרנקפורט, שמארחת אותם עבורנו.",
      ],
    },
    {
      title: "תנאי שימוש",
      items: [
        "המשחק חינמי ומוצע כמו שהוא, בלי התחייבות. השרתים לא פועלים כל הזמן, ומשחק עלול להיקטע באמצע.",
        "בחרו כינוי ותשובות שלא פוגעים באחרים. אסור להטריד, להתחזות או לכתוב תוכן פוגעני. מסנן מילים חוסם חלק מהביטויים הפוגעניים, לא את כולם.",
        "אסור לנסות לשבש את המשחק או להעמיס עליו, למשל בסקריפט שפותח חדרים או חיבורים בלי הפסקה. יש הגבלות קצב, ובקשות שחורגות מהן נדחות.",
        "הניקוד וכל הכרעה במשחק נקבעים בשרת. אין פרסים.",
        "הדף הזה עשוי להשתנות. תאריך העדכון האחרון כתוב בראשו.",
      ],
    },
  ] satisfies LegalSection[],
  questionsTitle: "שאלות",
  questions: "קוד המשחק פתוח, ברישיון MIT. לשאלות על הדף הזה אפשר לפתוח issue במאגר הקוד:",
  repository: "https://github.com/levtovhaim/rarebit",
  back: "חזרה למשחק",
};
