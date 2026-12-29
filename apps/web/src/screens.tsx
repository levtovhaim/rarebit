// The screens. Each renders from the room snapshot (and the few things the reducer adds); none
// keeps game state of its own beyond what's being typed.
import { useEffect, useLayoutEffect, useRef, useState, type FormEvent, type KeyboardEvent, type ReactNode } from "react";
import { flushSync } from "react-dom";
import { canAskForBots, isBot } from "./bots";
import { remainingMs } from "./clock";
import type { GameConnection } from "./connection";
import { T, errorText, verdictText } from "./copy";
import { Keyboard } from "./Keyboard";
import { deleteBack, typeAt, useTouchScreen, usesGameKeyboard, type Edit, type KeyboardChoice } from "./keys";
import { lastPerson, ranking } from "./leave";
import { ACCESSIBILITY, ACCESSIBILITY_HASH, CONTACT_EMAIL, LEGAL, LEGAL_HASH } from "./legal";
import { locale } from "./locale";
import { basePath, hasNonCodeCharacters, joinLink, normalizeCode } from "./location";
import { canModerate, isMuted, isReported, shownAnswer, shownName } from "./moderation";
import type { Notice } from "./notice";
import { isFinalResults } from "./phase";
import { MAX_PLAYERS, MIN_PRIVATE_PLAYERS, ROOM_CODE, type PublicPlayer, type RoomSnapshot } from "./protocol";
import { Qr } from "./Qr";
import { inRematch, waitingForRematch } from "./rematch";
import { loadKeyboardChoice, loadNickname, saveKeyboardChoice, saveNickname } from "./session";
import { browserWays, copyFromInput, shareLink, type Shared } from "./share";
import { me, type State } from "./store";
import { Timer, useNow } from "./Timer";
import { useKeyboardUp, useViewportVars } from "./viewport";

interface ScreenProps {
  state: State;
  conn: GameConnection;
  /** Leave the room: once the game has started, after a confirmation (ADR 0131). */
  askLeave: () => void;
}

/** The nickname rule the game applies: 2–16 Hebrew (U+05D0–U+05EA) or Latin letters, digits, spaces, - _ '. */
const NICKNAME = /^[A-Za-z0-9\u05D0-\u05EA _'-]{2,16}$/;
const cleanNickname = (s: string) => s.trim().replace(/\s+/g, " ");

/** The longest answer the field takes: the game's MAX_ANSWER_CHARS (apps/game/src/rules.ts). */
const MAX_ANSWER = 64;
/** The game's keyboard's strings (src/locales/he.ts). */
const K = locale.keyboard;

function ErrorNote(props: { code: string | null }) {
  return props.code ? (
    <p className="note note-error" role="alert">
      {errorText(props.code)}
    </p>
  ) : null;
}

/** The sheet's top line; on a game's screens, with the way out at its end, far from the answer field and the clock. */
function Head(props: { room: RoomSnapshot; state: State; onLeave?: () => void }) {
  const mine = me(props.state);
  return (
    <header className="sheet-head">
      <span>{props.room.round > 0 ? T.round(props.room.round, props.room.maxRounds) : props.room.type === "private" ? T.roomCode : T.quickplay}</span>
      <span className="head-end">
        {mine && props.room.round > 0 ? <bdi className="mono">{T.points(mine.score)}</bdi> : null}
        {props.onLeave ? (
          <button type="button" className="button button-quiet head-leave" aria-label={T.leaveGameLabel} onClick={props.onLeave}>
            {T.leaveGame}
          </button>
        ) : null}
      </span>
    </header>
  );
}

// ---- Home ---------------------------------------------------------------------------------

export function Home(props: ScreenProps & { prefillCode: string | null }) {
  const [nickname, setNickname] = useState(loadNickname);
  const [code, setCode] = useState(props.prefillCode ?? "");
  const [busy, setBusy] = useState(false);
  const [tried, setTried] = useState(false);
  // The last key in the code field was one a code can't have (a Hebrew letter, say): the line above the field says so.
  const [codeNote, setCodeNote] = useState(false);
  const nicknameInput = useRef<HTMLInputElement>(null);
  const nick = cleanNickname(nickname);
  const nickOk = NICKNAME.test(nick);
  const online = props.state.connection === "online";
  // Enabled unless offline or a request is running: a tap with a bad nickname explains it.
  const can = online && !busy;
  const showRule = (tried || nickname !== "") && !nickOk;
  const codeReady = ROOM_CODE.test(code);
  // The phone's own keyboard is up: the home keeps the field and the buttons after it in view (styles.css).
  const touch = useTouchScreen();
  const typing = useKeyboardUp() && touch;

  async function act(fn: () => Promise<void>) {
    if (!nickOk) {
      setTried(true);
      nicknameInput.current?.focus();
      return;
    }
    saveNickname(nick);
    setBusy(true);
    try {
      await fn();
    } finally {
      setBusy(false);
    }
  }
  function onJoin(e: FormEvent) {
    e.preventDefault();
    if (can && codeReady) void act(() => props.conn.join(code, nick));
  }
  // Enter in the nickname field takes the next step: with a room code ready (a join link, or typed first) it
  // joins; without one the choice comes next, so on a touchscreen it closes the keyboard to show all three.
  function onNicknameKey(e: KeyboardEvent<HTMLInputElement>) {
    if (e.key !== "Enter" || e.nativeEvent.isComposing) return;
    e.preventDefault();
    if (codeReady) {
      if (can) void act(() => props.conn.join(code, nick));
    } else if (!nickOk) {
      setTried(true);
    } else if (touch) {
      e.currentTarget.blur();
    }
  }

  return (
    <main className={typing ? "sheet sheet-home sheet-typing" : "sheet sheet-home"}>
      <header className="sheet-head">
        <nav className="head-links" aria-label={T.aboutLinks}>
          <a className="quiet-link" href={LEGAL_HASH}>
            {LEGAL.link}
          </a>
          <a className="quiet-link" href={ACCESSIBILITY_HASH}>
            {ACCESSIBILITY.link}
          </a>
        </nav>
        <span aria-live="polite">{online ? "" : T.connecting}</span>
      </header>
      <div className="sheet-body">
        <h1 className="display wordmark" translate="no">
          {T.name}{" "}
          <small dir="ltr">{T.wordmark}</small>
        </h1>
        <p className="lead">{T.tagline}</p>
        <h2 className="howto-title">{T.howToTitle}</h2>
        <ul className="howto">
          {T.howTo.map((line) => (
            <li key={line}>{line}</li>
          ))}
        </ul>
        <div className="field">
          <label htmlFor="nickname">{T.nicknameLabel}</label>
          <input
            id="nickname"
            ref={nicknameInput}
            name="nickname"
            className="input"
            value={nickname}
            onChange={(e) => setNickname(e.target.value)}
            placeholder={T.nicknamePlaceholder}
            maxLength={16}
            // A nickname may be Latin: once there's text, it takes the direction of its first letter.
            dir={nickname === "" ? undefined : "auto"}
            autoComplete="nickname"
            autoCorrect="off"
            autoCapitalize="off"
            spellCheck={false}
            enterKeyHint={codeReady ? "go" : "done"}
            onKeyDown={onNicknameKey}
            aria-invalid={showRule}
            aria-describedby="nickname-rule nickname-note"
          />
          <small id="nickname-rule" className="verdict-bad" aria-live="polite">
            {showRule ? errorText("bad_nickname") : ""}
          </small>
          <small id="nickname-note" className="field-note">
            {T.nicknameNote}
          </small>
        </div>
        <ErrorNote code={props.state.error} />
      </div>
      <div className="thumb">
        <button className="button button-ink choice" disabled={!can} onClick={() => void act(() => props.conn.create(nick))}>
          <span>{busy ? T.working : T.createRoom}</span>
          <small>{T.createRoomHint}</small>
        </button>
        <button className="button button-paper choice" disabled={!can} onClick={() => void act(() => props.conn.quickplay(nick))}>
          <span>{busy ? T.working : T.quickplay}</span>
          <small>{T.quickplayHint}</small>
        </button>
        {/* The note takes the heading's line, so the home's height doesn't change while the keyboard is up. */}
        <div id="code-note" className={codeNote ? "rule verdict-bad" : "rule"} aria-live="polite">
          {codeNote ? T.codeLatinOnly : T.joinTitle}
        </div>
        <form className="row" onSubmit={onJoin}>
          <label className="sr-only" htmlFor="code">
            {T.codeLabel}
          </label>
          <input
            id="code"
            name="room-code"
            translate="no"
            className="input input-code grow"
            dir="ltr"
            value={code}
            onChange={(e) => {
              setCode(normalizeCode(e.target.value));
              setCodeNote(hasNonCodeCharacters(e.target.value));
            }}
            placeholder={T.codePlaceholder}
            autoCapitalize="characters"
            autoComplete="off"
            autoCorrect="off"
            spellCheck={false}
            enterKeyHint="go"
            aria-invalid={codeNote}
            aria-describedby={codeNote ? "code-note" : undefined}
          />
          <button className="button button-paper" type="submit" disabled={!can || !codeReady}>
            {busy ? T.working : T.join}
          </button>
        </form>
      </div>
    </main>
  );
}

// ---- The lobby ----------------------------------------------------------------------------

function PlayerList(props: { players: PublicPlayer[]; state: State; conn: GameConnection }) {
  const room = props.state.room!;
  const [acting, setActing] = useState<string | null>(null);
  return (
    <>
      <ul className="players">
        {props.players.map((p) => (
          <li key={p.id}>
            <span className="name">
              <bdi className={p.id === props.state.seat?.playerId ? "mine" : undefined}>{shownName(props.state, p.id, p.nickname)}</bdi>
            </span>
            {p.bot ? <span className="tag">{T.bot}</span> : null}
            {p.id === props.state.seat?.playerId ? <span className="tag tag-ink">{T.you}</span> : null}
            {p.id === room.hostId ? <span className="tag">{T.host}</span> : null}
            {!p.connected && !p.left ? <span className="tag">{T.offline}</span> : null}
            <PlayerMore state={props.state} player={p} onOpen={setActing} />
          </li>
        ))}
      </ul>
      <PlayerActions state={props.state} conn={props.conn} playerId={acting} onClose={() => setActing(null)} />
    </>
  );
}

export function Lobby(props: ScreenProps) {
  const room = props.state.room!;
  const [shared, setShared] = useState<Shared | null>(null);
  const [askingBots, setAskingBots] = useState(false);
  const linkField = useRef<HTMLInputElement>(null);
  const present = room.players.filter((p) => !p.left);
  const isHost = room.hostId === props.state.seat?.playerId;
  // The page's own address, prefix included, with the room code: the same build works under any prefix.
  const link = joinLink(location.origin, basePath(location.pathname), room.code);
  // No share sheet outside a secure context (plain HTTP): the button copies instead, and says so.
  const sheet = typeof navigator.share === "function";

  async function share() {
    const text = T.shareText(room.code);
    setShared(await shareLink({ title: T.name, text, url: link }, browserWays(navigator, () => copyFromInput(linkField.current))));
  }

  async function playBots() {
    setAskingBots(true);
    try {
      await props.conn.playBots();
    } finally {
      setAskingBots(false);
    }
  }

  return (
    <main className="sheet">
      <Head room={room} state={props.state} />
      <div className="sheet-body">
        {room.type === "private" ? (
          <>
            <h1 className="sr-only">{`${T.roomCode}: ${room.code.split("").join(" ")}`}</h1>
            <div className="code" translate="no" aria-hidden="true">
              {room.code.split("").map((c, i) => (
                <span key={i}>{c}</span>
              ))}
            </div>
            <Qr text={link} label={T.scanToJoin} />
            <p className="center lead">{T.scanToJoin}</p>
            <label className="share-field">
              <span>{T.roomLink}</span>
              <input
                ref={linkField}
                className="share-url"
                type="url"
                name="room-link"
                value={link}
                readOnly
                autoComplete="off"
                dir="ltr"
                translate="no"
                spellCheck={false}
                onFocus={(e) => e.currentTarget.select()}
              />
            </label>
          </>
        ) : (
          <>
            <h1 className="display title">{room.phase === "countdown" ? T.startsIn : T.lookingForPlayers}</h1>
            {room.phase === "countdown" && room.deadline !== null && props.state.phase ? (
              <Timer deadline={room.deadline} phaseMs={props.state.phase.ms} offset={props.state.offset} small />
            ) : (
              <p className="note note-wait">{T.quickplayNeeds}</p>
            )}
          </>
        )}
        <h2 className="lead">{T.players(present.length, MAX_PLAYERS)}</h2>
        <PlayerList players={present} state={props.state} conn={props.conn} />
        <ErrorNote code={props.state.error} />
      </div>
      <div className="thumb">
        {room.type === "private" ? (
          <>
            <div className="share">
              <button className="button button-paper" onClick={() => void share()}>
                {sheet ? T.shareLink : T.copyLink}
              </button>
              <p className="share-status" role="status">
                {shared === "copied" ? T.linkCopied : shared === "manual" ? T.copyByHand : null}
              </p>
            </div>
            {isHost ? (
              <button className="button button-ink" disabled={present.length < MIN_PRIVATE_PLAYERS || room.phase !== "lobby"} onClick={() => void props.conn.startGame()}>
                {present.length < MIN_PRIVATE_PLAYERS ? T.needTwo : T.startGame}
              </button>
            ) : (
              <p className="note note-wait center">{T.waitingForHost}</p>
            )}
          </>
        ) : canAskForBots(room) ? (
          // Quick play now, without waiting for people (ADR 0127): gone once the bots are in.
          <button className="button button-ink choice" disabled={askingBots} onClick={() => void playBots()}>
            <span>{askingBots ? T.working : T.playBots}</span>
            <small>{T.playBotsHint}</small>
          </button>
        ) : null}
        <button className="button button-quiet" onClick={() => void props.conn.leave()}>
          {T.leave}
        </button>
      </div>
    </main>
  );
}

// ---- A round ------------------------------------------------------------------------------

/**
 * A round. The sheet fits the visible part of the screen (src/viewport.ts): the top line, the letter, the
 * category and the clock stay in view the whole round, above whichever keyboard is up; the answer part below
 * them scrolls inside itself if a small screen can't hold all of it. On a touchscreen the answer is typed on
 * the game's own keys (ADR 0145), unless the player chose the phone's keyboard.
 */
export function Round(props: ScreenProps) {
  const room = props.state.room!;
  const mine = me(props.state);
  const now = useNow(500);
  const timeUp = room.deadline !== null && remainingMs(room.deadline, props.state.offset, now) === 0;
  const out = Boolean(mine?.eliminated || mine?.left);
  const touch = useTouchScreen();
  const [choice, setChoice] = useState(loadKeyboardChoice);
  const keys = usesGameKeyboard(touch, choice) && !out;
  useViewportVars();

  function choose(next: KeyboardChoice) {
    saveKeyboardChoice(next);
    setChoice(next);
  }

  return (
    <main className={keys ? "sheet sheet-round sheet-keys" : "sheet sheet-round"}>
      <Head room={room} state={props.state} onLeave={props.askLeave} />
      <div className="sheet-body">
        <h1 className="sr-only">{T.answerLabel(room.category?.name ?? "", room.letter ?? "")}</h1>
        <div className="prompt" aria-hidden="true">
          <div className="letter">
            <span>{room.letter}</span>
          </div>
          <div className="category">
            <small>{T.category}</small>
            <strong>{room.category?.name}</strong>
          </div>
        </div>
        {room.deadline !== null && props.state.phase ? <Timer deadline={room.deadline} phaseMs={props.state.phase.ms} offset={props.state.offset} /> : null}
        {room.notice === "waiting_for_categories" ? <p className="note note-wait">{T.waitingForCategories}</p> : null}
      </div>
      {out ? (
        <div className="thumb">
          <p className="note">{T.eliminated}</p>
          <ErrorNote code={props.state.error} />
        </div>
      ) : (
        <Answer state={props.state} conn={props.conn} timeUp={timeUp} touch={touch} keys={keys} onChoose={choose} />
      )}
    </main>
  );
}

/**
 * The answer part of a round: the answer locked in, the field, "did you mean …?", and on the game's keyboard
 * its keys. `keys`: the game's keyboard is up (the field opens no keyboard of the phone's: inputmode none).
 * `touch`: a touchscreen, where the player can switch between the two keyboards.
 */
export function Answer(props: {
  state: State;
  conn: GameConnection;
  timeUp: boolean;
  touch: boolean;
  keys: boolean;
  onChoose: (choice: KeyboardChoice) => void;
}) {
  const room = props.state.room!;
  const { timeUp, keys } = props;
  const [text, setText] = useState("");
  const [sending, setSending] = useState(false);
  const field = useRef<HTMLInputElement>(null);
  const area = useRef<HTMLDivElement>(null);
  // Where the caret goes after a key typed, once React has put the new text in the field.
  const caret = useRef<number | null>(null);
  const sent = props.state.sent?.round === room.round ? props.state.sent.text : null;
  // "Did you mean …?" for the answer just sent (ADR 0050), until a new answer replaces it.
  const offer = props.state.suggestion;
  const suggestion = offer && offer.round === room.round && offer.answer === sent && !timeUp ? offer.word : null;

  useLayoutEffect(() => {
    const el = field.current;
    const at = caret.current;
    caret.current = null;
    // Only in a focused field: elsewhere, setting a selection can take the focus (a screen reader's is on a key).
    if (el && at !== null && document.activeElement === el) el.setSelectionRange(at, at);
  }, [text]);

  // On a screen too small for the whole answer part, what just changed shows: the field and what's under it
  // (the answer taken, "did you mean …?"), at the bottom of the part, nearest the keys.
  useLayoutEffect(() => {
    const el = area.current;
    if (el && el.scrollHeight > el.clientHeight) el.scrollTop = el.scrollHeight;
  }, [sent, suggestion, timeUp]);

  /** A key: what it does to the field's text, at the field's caret or over its selection. */
  function edit(change: (text: string, start: number, end: number) => Edit) {
    const el = field.current;
    if (!el || el.disabled) return;
    const end = el.value.length;
    const next = change(el.value, el.selectionStart ?? end, el.selectionEnd ?? end);
    caret.current = next.caret;
    setText(next.text);
  }

  async function send(answer: string) {
    setSending(true);
    try {
      // Taken: the answer shows as locked in above the field, and the field empties for a new one
      // (unless more was typed while it was on its way).
      if (await props.conn.answer(room.round, answer)) setText((current) => (current.trim() === answer ? "" : current));
    } finally {
      setSending(false);
    }
  }

  /** Sends what's typed (Enter, the send button, the send key). */
  function sendTyped() {
    const answer = text.trim();
    if (answer && !timeUp && !sending) void send(answer);
  }

  function onSend(e: FormEvent) {
    e.preventDefault();
    sendTyped();
  }

  function onUseSuggestion() {
    if (!suggestion || timeUp || sending) return;
    void send(suggestion);
  }

  function switchKeyboard() {
    // At once, so the field has its new inputmode when it takes the focus again, inside this tap: a phone
    // opens its own keyboard only for a focus a tap gave (iOS), and applies a new inputmode on a new focus.
    flushSync(() => props.onChoose(keys ? "phone" : "game"));
    const el = field.current;
    if (el && !el.disabled) {
      el.blur();
      el.focus({ preventScroll: true });
    }
  }

  return (
    <>
      <div className="thumb" ref={area}>
        {/* The answer locked in, exactly as the game stored it, until the round ends (ADR 0122). */}
        {sent ? (
          <div className="locked" role="group" aria-label={T.yourAnswer}>
            <span className="locked-label">{T.yourAnswer}</span>
            <span className="locked-stamp">
              <span aria-hidden="true">✓</span> {T.locked}
            </span>
            <p className="locked-answer">
              <bdi>{sent}</bdi>
            </p>
            <p className="locked-hint">{timeUp ? T.lockedFinal : T.canChange}</p>
          </div>
        ) : null}
        <form className="field" onSubmit={onSend}>
          <div className="answer-head">
            <label htmlFor="answer">{T.answerLabel(room.category?.name ?? "", room.letter ?? "")}</label>
            {/* Before the field, so a screen reader meets it right before the field, too. */}
            {props.touch ? (
              <button type="button" className="button button-quiet keyboard-switch" onClick={switchKeyboard}>
                {keys ? K.usePhone : K.useGame}
              </button>
            ) : null}
          </div>
          <div className="row">
            {/* autoFocus on purpose: the round is a race and this is its only input. On the game's keyboard the
                caret is there at once; phones that need a tap to open their own still get the field ready.
                The phone's keyboard told what the answer is: Hebrew, right to left, sent with Enter, and not
                corrected, completed or capitalized (a correction rewrites a Hebrew answer into another word). */}
            <input
              id="answer"
              ref={field}
              name="answer"
              className="input grow"
              value={text}
              onChange={(e) => setText(e.target.value)}
              placeholder={T.answerPlaceholder}
              maxLength={MAX_ANSWER}
              lang={locale.lang}
              dir={locale.dir}
              inputMode={keys ? "none" : "text"}
              autoComplete="off"
              autoCorrect="off"
              autoCapitalize="off"
              spellCheck={false}
              autoFocus
              enterKeyHint="send"
              aria-describedby={keys ? "answer-keys" : undefined}
              disabled={timeUp}
            />
            {/* On the game's keyboard, its send key sends instead. */}
            {keys ? null : (
              <button className="button button-ink" type="submit" disabled={timeUp || sending || text.trim() === ""}>
                {sending ? T.sending : T.send}
              </button>
            )}
          </div>
          {keys ? (
            <p id="answer-keys" className="sr-only">
              {K.hint}
            </p>
          ) : null}
          {/* Announces the answer taken (the card above shows it), or that time ran out without one. */}
          <p className={sent ? "sr-only" : "lead"} aria-live="polite">
            {sent ? (timeUp ? T.lockedFinal : T.lockedAria(sent)) : timeUp ? T.timeUp : ""}
          </p>
          {/* Announced when it appears; buttons, not a submit, so Enter still sends the field. */}
          <div className="suggest" aria-live="polite">
            {suggestion ? (
              <>
                <p className="suggest-question">
                  {T.didYouMeanLead}
                  <bdi className="suggest-word">{suggestion}</bdi>?
                </p>
                <div className="row">
                  <button type="button" className="button button-ink" onClick={onUseSuggestion} aria-label={`${T.useSuggestion}: ${suggestion}`}>
                    {T.useSuggestion}
                  </button>
                  <button type="button" className="button button-quiet" onClick={() => props.conn.dismissSuggestion()}>
                    {T.keepMine}
                  </button>
                </div>
              </>
            ) : null}
          </div>
        </form>
        <ErrorNote code={props.state.error} />
      </div>
      {keys ? (
        <Keyboard
          letter={room.letter}
          disabled={timeUp}
          sendDisabled={sending || text.trim() === ""}
          sending={sending}
          onType={(s) => edit((t, start, end) => typeAt(t, start, end, s, MAX_ANSWER))}
          onDelete={() => edit(deleteBack)}
          onSend={sendTyped}
        />
      ) : null}
    </>
  );
}

// ---- The room vote ------------------------------------------------------------------------

export function Vote(props: ScreenProps) {
  const room = props.state.room!;
  const myId = props.state.seat?.playerId;
  const items = room.voting ?? [];
  const mineVoted = items.some((i) => i.playerId === myId);
  const others = items.filter((i) => i.playerId !== myId);
  const cast = props.state.votes.round === room.round ? props.state.votes.byOwner : {};
  return (
    <main className="sheet">
      <Head room={room} state={props.state} onLeave={props.askLeave} />
      <div className="sheet-body">
        <h1 className="display title">{T.voteTitle}</h1>
        <p className="lead">{T.voteQuestion(room.category?.name ?? "", room.letter ?? "")}</p>
        <p className="lead">{T.voteRule}</p>
        {room.deadline !== null && props.state.phase ? <Timer deadline={room.deadline} phaseMs={props.state.phase.ms} offset={props.state.offset} small /> : null}
        {mineVoted ? <p className="note note-wait">{T.yourAnswerIsVoted}</p> : null}
        {others.length === 0 && !mineVoted ? <p className="note">{T.noOneToVote}</p> : null}
        {others.map((item) => (
          <div className="vote-item" key={item.playerId}>
            <span className="answer">
              <bdi>{shownAnswer(props.state, item.playerId, item.answer)}</bdi>
            </span>
            <span className="lead">
              <bdi>{shownName(props.state, item.playerId, item.nickname)}</bdi>
              {isBot(room, item.playerId) ? <span className="tag">{T.bot}</span> : null}
            </span>
            <div className="row">
              <button className="button button-ink grow" aria-pressed={cast[item.playerId] === true} onClick={() => void props.conn.vote(room.round, item.playerId, true)}>
                ✓ {T.accept}
              </button>
              <button className="button button-paper grow" aria-pressed={cast[item.playerId] === false} onClick={() => void props.conn.vote(room.round, item.playerId, false)}>
                ✗ {T.reject}
              </button>
            </div>
            {item.playerId in cast ? <span className="lead">{T.voted(cast[item.playerId]!)}</span> : null}
          </div>
        ))}
        <ErrorNote code={props.state.error} />
      </div>
      <div className="thumb" />
    </main>
  );
}

// ---- Results and the end ------------------------------------------------------------------

/** Everyone who stayed, by the game's ranking; those who left after them, with their points (ADR 0131). */
function Standings(props: { state: State; conn: GameConnection }) {
  const room = props.state.room!;
  const [acting, setActing] = useState<string | null>(null);
  return (
    <>
      <ul className="players">
        {ranking(room.players).map((p) => (
          <li key={p.id} className={p.left ? "gone" : undefined}>
            <span className="name">
              <bdi className={p.id === props.state.seat?.playerId ? "mine" : undefined}>{shownName(props.state, p.id, p.nickname)}</bdi>
            </span>
            {p.bot ? <span className="tag">{T.bot}</span> : null}
            {/* role="img": a label on a plain span isn't read (screen readers read the ✗ marks instead). */}
            {p.strikes > 0 ? (
              <span className="strikes" role="img" aria-label={`${p.strikes} ${T.strike}`}>
                {"✗".repeat(p.strikes)}
              </span>
            ) : null}
            {p.left ? <span className="tag">{T.left}</span> : p.eliminated ? <span className="tag tag-red">{T.eliminatedTag}</span> : null}
            {inRematch(room, p.id) ? <span className="tag tag-ink">{T.inRematch}</span> : null}
            <span className="score">{p.score}</span>
            <PlayerMore state={props.state} player={p} onOpen={setActing} />
          </li>
        ))}
      </ul>
      <PlayerActions state={props.state} conn={props.conn} playerId={acting} onClose={() => setActing(null)} />
    </>
  );
}

export function Results(props: ScreenProps) {
  const room = props.state.room!;
  const r = room.lastResults;
  // The last round's results show like every round's; then the final ranking instead of a round.
  const final = isFinalResults(room);
  // This player's own line, read with the heading when the screen focuses it (src/screen.ts), so a screen
  // reader user hears their answer, verdict and points without going through everyone's.
  const mine = r?.answers.find((a) => a.playerId === props.state.seat?.playerId);
  return (
    <main className="sheet">
      <Head room={room} state={props.state} onLeave={props.askLeave} />
      <div className="sheet-body">
        <h1 className="display title" aria-describedby={mine ? "my-result" : undefined}>
          {T.resultsTitle(r?.round ?? room.round)}
        </h1>
        {mine ? (
          <p id="my-result" className="sr-only">
            {T.myResult(mine)}
            {mine.reason === "refused" ? ` ${T.refusedWord}.` : ""}
          </p>
        ) : null}
        {final ? <p className="lead">{T.lastRound}</p> : null}
        {r ? (
          <ul className="results">
            {r.answers.map((a) => {
              const v = verdictText(a);
              return (
                <li key={a.playerId}>
                  <span className="who">
                    <bdi className={a.playerId === props.state.seat?.playerId ? "mine" : undefined}>{shownName(props.state, a.playerId, a.nickname)}</bdi>
                    {isBot(room, a.playerId) ? <span className="tag">{T.bot}</span> : null}
                  </span>
                  <span className={a.answer ? "answer" : "answer answer-empty"}>
                    <bdi>{shownAnswer(props.state, a.playerId, a.answer) || "—"}</bdi>
                  </span>
                  <span className={a.final === "valid" ? "verdict" : "verdict verdict-bad"}>
                    {v.mark} {v.word}
                    {a.votes ? ` · ${T.voteCount(a.votes)}` : ""}
                    {a.strike ? ` · ${T.strike}` : ""}
                  </span>
                  {a.reason === "refused" ? <span className="reason">{T.refusedWord}</span> : null}
                  <span className={a.strike ? "points points-strike" : "points"}>{a.strike ? "✗" : `+${a.points}`}</span>
                </li>
              );
            })}
          </ul>
        ) : null}
        <h2 className="lead">{T.standings}</h2>
        <Standings state={props.state} conn={props.conn} />
      </div>
      <div className="thumb">
        {room.deadline !== null && props.state.phase ? (
          <>
            <span className="lead">{final ? T.finalRankingIn : T.nextRoundIn}</span>
            <Timer deadline={room.deadline} phaseMs={props.state.phase.ms} offset={props.state.offset} small />
          </>
        ) : null}
      </div>
    </main>
  );
}

export function End(props: ScreenProps) {
  const room = props.state.room!;
  const winners = (room.winners ?? []).map((id) => ({ id, nickname: shownName(props.state, id, room.players.find((p) => p.id === id)?.nickname ?? "") }));
  const waiting = waitingForRematch(room, (p) => shownName(props.state, p.id, p.nickname));
  const [asking, setAsking] = useState(false);
  const error = props.state.error;

  async function onRematch() {
    setAsking(true);
    try {
      await props.conn.rematch();
    } finally {
      setAsking(false);
    }
  }

  return (
    <main className="sheet">
      <Head room={room} state={props.state} onLeave={props.askLeave} />
      <div className="sheet-body">
        <h1 className="display title">{T.gameOver}</h1>
        <p className="lead">{winners.length > 1 ? T.tie : T.winner}</p>
        {winners.map((w) => (
          <span className="winner" key={w.id}>
            <bdi>{w.nickname}</bdi>
            {isBot(room, w.id) ? <span className="tag">{T.bot}</span> : null}
          </span>
        ))}
        <h2 className="lead">{T.standings}</h2>
        <Standings state={props.state} conn={props.conn} />
      </div>
      <div className="thumb">
        <div className="rematch">
          <button className="button button-ink" onClick={() => void onRematch()} disabled={asking}>
            {asking ? T.working : waiting.length > 0 ? T.rematchJoin : T.rematch}
          </button>
          <p className="rematch-hint" aria-live="polite">
            {waiting.length > 0 ? <bdi>{T.rematchWaiting(waiting)}</bdi> : T.rematchHint}
          </p>
        </div>
        <button className="button button-paper" onClick={() => void props.conn.leave()}>
          {T.playAgain}
        </button>
        {error === "already_started" ? (
          <p className="note note-error" role="alert">
            {T.rematchStarted}
          </p>
        ) : (
          <ErrorNote code={error} />
        )}
      </div>
    </main>
  );
}

// ---- Privacy and terms, and the accessibility statement ----------------------------------------

/** An information page (src/legal.ts): its sections, then who to write to. The game's connection stays open meanwhile. */
function InfoSheet(props: { text: typeof LEGAL | typeof ACCESSIBILITY; children?: ReactNode }) {
  const { text } = props;
  return (
    <main className="sheet">
      <header className="sheet-head">
        <span>{text.updated}</span>
      </header>
      <div className="sheet-body legal">
        <h1 className="display title">{text.title}</h1>
        <p className="lead">{text.intro}</p>
        {text.sections.map((section, i) => (
          <section key={section.title} aria-labelledby={`legal-${i}`}>
            <h2 id={`legal-${i}`}>{section.title}</h2>
            <ul>
              {section.items.map((item) => (
                <li key={item}>{item}</li>
              ))}
            </ul>
          </section>
        ))}
        <section aria-labelledby="legal-contact">
          <h2 id="legal-contact">{text.contactTitle}</h2>
          <p>
            {text.contact}{" "}
            <a href={`mailto:${CONTACT_EMAIL}`} dir="ltr">
              {CONTACT_EMAIL}
            </a>
          </p>
          {props.children}
        </section>
      </div>
      <div className="thumb">
        <a className="button button-paper" href="#">
          {text.back}
        </a>
      </div>
    </main>
  );
}

/** The privacy notice and the terms, at #privacy. */
export function Legal() {
  return (
    <InfoSheet text={LEGAL}>
      <p>
        {LEGAL.code}{" "}
        <a href={LEGAL.repository} dir="ltr" rel="noreferrer">
          {LEGAL.repository.replace("https://", "")}
        </a>
      </p>
    </InfoSheet>
  );
}

/** The accessibility statement, at #accessibility. */
export function Accessibility() {
  return <InfoSheet text={ACCESSIBILITY} />;
}

export function Lost(props: ScreenProps) {
  return (
    <main className="sheet">
      <span />
      <div className="sheet-body">
        <h1 className="display title">{T.lostTitle}</h1>
        <p className="lead">{T.lostBody}</p>
      </div>
      <div className="thumb">
        <button className="button button-ink" onClick={() => void props.conn.leave()}>
          {T.backHome}
        </button>
      </div>
    </main>
  );
}

/** The line the reconnect notice shows (src/notice.ts): why the connection went, then that it's back. */
export function noticeText(notice: Notice): string {
  if (notice.reason === "draining") return notice.back ? T.serverSwitched : T.serverSwitching;
  return notice.back ? T.reconnected : T.reconnecting;
}

/**
 * The notice at the top while the connection is being restored, and for the rest of its minimum after
 * (src/notice.ts). Its way out stays for all that time: it covers the screen's own.
 */
export function Reconnecting(props: ScreenProps & { notice: Notice }) {
  return (
    <div className="banner" role="status">
      <span>{noticeText(props.notice)}</span>
      {/* Mid-game, leaving gives up the seat for good: askLeave asks first. */}
      <button className="button button-quiet" onClick={props.askLeave}>
        {T.backHome}
      </button>
    </div>
  );
}

/**
 * "Leave the game?" (ADR 0131), above every screen: the game goes on behind it, and a new phase doesn't
 * close it. Staying is the first button, so it has the focus and a stray Enter keeps the seat.
 */
export function LeaveDialog(props: ScreenProps & { open: boolean; onClose: () => void }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const stay = useRef<HTMLButtonElement>(null);
  const [busy, setBusy] = useState(false);
  const room = props.state.room;
  const ends = room !== null && lastPerson(room, props.state.seat?.playerId);

  useEffect(() => {
    const d = dialog.current;
    if (!d) return;
    if (props.open && !d.open) {
      d.showModal();
      stay.current?.focus();
    } else if (!props.open && d.open) {
      d.close();
    }
  }, [props.open]);

  async function leave() {
    setBusy(true);
    try {
      await props.conn.leave();
    } finally {
      setBusy(false);
      props.onClose();
    }
  }

  return (
    <dialog
      ref={dialog}
      className="dialog"
      aria-labelledby="leave-title"
      aria-describedby="leave-body"
      onCancel={(e) => {
        e.preventDefault(); // Escape: closed through onClose, unless the leave is already on its way
        if (!busy) props.onClose();
      }}
    >
      <h2 id="leave-title" className="dialog-title">
        {T.leaveTitle}
      </h2>
      <div id="leave-body" className="dialog-body">
        <p>{T.leaveBody}</p>
        {ends ? <p>{T.leaveEndsGame}</p> : null}
      </div>
      <div className="dialog-actions">
        <button ref={stay} type="button" className="button button-ink" disabled={busy} onClick={props.onClose}>
          {T.leaveNo}
        </button>
        <button type="button" className="button button-paper" disabled={busy} onClick={() => void leave()}>
          {busy ? T.leaving : T.leaveYes}
        </button>
      </div>
    </dialog>
  );
}

/** The ⋯ at the end of another person's row: their actions, mute and report (ADR 0134). Not on bots or on you. */
function PlayerMore(props: { state: State; player: PublicPlayer; onOpen: (playerId: string) => void }) {
  if (!canModerate(props.state, props.player)) return null;
  return (
    <button
      type="button"
      className="button player-more"
      aria-haspopup="dialog"
      aria-label={T.playerActionsLabel(shownName(props.state, props.player.id, props.player.nickname))}
      onClick={() => props.onOpen(props.player.id)}
    >
      <span aria-hidden="true">{T.playerActions}</span>
    </button>
  );
}

/**
 * A player's actions (ADR 0134): mute them on this phone until the room ends, or report them to the game.
 * Mute is first and has the focus, so a stray Enter does only what the same button undoes; a report can't
 * be taken back, so it's a second, separate tap. Closes by itself if the player leaves the list.
 */
function PlayerActions(props: { state: State; conn: GameConnection; playerId: string | null; onClose: () => void }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const first = useRef<HTMLButtonElement>(null);
  const close = useRef<HTMLButtonElement>(null);
  const [reporting, setReporting] = useState(false);
  const [failed, setFailed] = useState(false);
  const player = props.playerId === null ? undefined : props.state.room?.players.find((p) => p.id === props.playerId);
  const open = player !== undefined;

  useEffect(() => {
    const d = dialog.current;
    if (!d) return;
    if (open && !d.open) {
      d.showModal();
      first.current?.focus();
    } else if (!open && d.open) {
      d.close();
    }
  }, [open]);

  function onClose() {
    setFailed(false);
    props.onClose();
  }

  async function report(playerId: string) {
    setFailed(false);
    setReporting(true);
    try {
      const sent = await props.conn.report(playerId);
      setFailed(!sent);
      // The button is disabled from now on: the focus moves on instead of falling to the page.
      if (sent) close.current?.focus();
    } finally {
      setReporting(false);
    }
  }

  const muted = player ? isMuted(props.state, player.id) : false;
  const reported = player ? isReported(props.state, player.id) : false;
  return (
    <dialog
      ref={dialog}
      className="dialog"
      // Only while open: closed, the dialog is empty and these ids name nothing.
      aria-labelledby={player ? "player-title" : undefined}
      aria-describedby={player ? "player-body" : undefined}
      onCancel={(e) => {
        e.preventDefault(); // Escape: closed through onClose, like the button
        onClose();
      }}
      // Closed some other way (a browser may close it on a second Escape): the list forgets it too, so the
      // same ⋯ opens it again.
      onClose={() => {
        if (open) onClose();
      }}
    >
      {player ? (
        <>
          <h2 id="player-title" className="dialog-title">
            <bdi>{shownName(props.state, player.id, player.nickname)}</bdi>
          </h2>
          <div id="player-body" className="dialog-body">
            <p>{T.muteBody}</p>
            <p>{T.reportBody}</p>
          </div>
          <div className="dialog-actions">
            <button ref={first} type="button" className="button button-ink" onClick={() => props.conn.mute(player.id, !muted)}>
              {muted ? T.unmute : T.mute}
            </button>
            <button type="button" className="button button-paper" disabled={reported || reporting} onClick={() => void report(player.id)}>
              {reported ? T.reported : reporting ? T.reporting : T.report}
            </button>
            <p className="sr-only" role="status">
              {reported ? T.reported : ""}
            </p>
            {failed ? <ErrorNote code={props.state.error} /> : null}
            <button ref={close} type="button" className="button button-quiet" onClick={onClose}>
              {T.close}
            </button>
          </div>
        </>
      ) : null}
    </dialog>
  );
}
