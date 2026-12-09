// The screens. Each renders from the room snapshot (and the few things the reducer adds); none
// keeps game state of its own beyond what's being typed.
import { useEffect, useRef, useState, type FormEvent } from "react";
import { canAskForBots, isBot } from "./bots";
import { remainingMs } from "./clock";
import type { GameConnection } from "./connection";
import { T, errorText, verdictText } from "./copy";
import { lastPerson, ranking } from "./leave";
import { LEGAL, LEGAL_HASH } from "./legal";
import { basePath, joinLink, normalizeCode } from "./location";
import { canModerate, isMuted, isReported, shownAnswer, shownName } from "./moderation";
import { isFinalResults } from "./phase";
import { MAX_PLAYERS, MIN_PRIVATE_PLAYERS, ROOM_CODE, type PublicPlayer, type RoomSnapshot } from "./protocol";
import { Qr } from "./Qr";
import { inRematch, waitingForRematch } from "./rematch";
import { loadNickname, saveNickname } from "./session";
import { browserWays, copyFromInput, shareLink, type Shared } from "./share";
import { me, type State } from "./store";
import { Timer, useNow } from "./Timer";

interface ScreenProps {
  state: State;
  conn: GameConnection;
  /** Leave the room: once the game has started, after a confirmation (ADR 0131). */
  askLeave: () => void;
}

/** The nickname rule the game applies: 2–16 Hebrew (U+05D0–U+05EA) or Latin letters, digits, spaces, - _ '. */
const NICKNAME = /^[A-Za-z0-9\u05D0-\u05EA _'-]{2,16}$/;
const cleanNickname = (s: string) => s.trim().replace(/\s+/g, " ");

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
  const nicknameInput = useRef<HTMLInputElement>(null);
  const nick = cleanNickname(nickname);
  const nickOk = NICKNAME.test(nick);
  const online = props.state.connection === "online";
  // Enabled unless offline or a request is running: a tap with a bad nickname explains it.
  const can = online && !busy;
  const showRule = (tried || nickname !== "") && !nickOk;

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
    if (can && ROOM_CODE.test(code)) void act(() => props.conn.join(code, nick));
  }

  return (
    <main className="sheet">
      <header className="sheet-head">
        <a className="quiet-link" href={LEGAL_HASH}>
          {LEGAL.link}
        </a>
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
            autoComplete="nickname"
            enterKeyHint="done"
            aria-invalid={showRule}
            aria-describedby="nickname-rule"
          />
          <small id="nickname-rule" className="verdict-bad" aria-live="polite">
            {showRule ? errorText("bad_nickname") : ""}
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
        <div className="rule">{T.joinTitle}</div>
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
            onChange={(e) => setCode(normalizeCode(e.target.value))}
            placeholder={T.codePlaceholder}
            autoCapitalize="characters"
            autoComplete="off"
            spellCheck={false}
            enterKeyHint="go"
          />
          <button className="button button-paper" type="submit" disabled={!can || !ROOM_CODE.test(code)}>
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

export function Round(props: ScreenProps) {
  const room = props.state.room!;
  const mine = me(props.state);
  const [text, setText] = useState("");
  const [sending, setSending] = useState(false);
  const now = useNow(500);
  const timeUp = room.deadline !== null && remainingMs(room.deadline, props.state.offset, now) === 0;
  const out = mine?.eliminated || mine?.left;
  const sent = props.state.sent?.round === room.round ? props.state.sent.text : null;
  // "Did you mean …?" for the answer just sent (ADR 0050), until a new answer replaces it.
  const offer = props.state.suggestion;
  const suggestion = offer && offer.round === room.round && offer.answer === sent && !timeUp ? offer.word : null;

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

  function onSend(e: FormEvent) {
    e.preventDefault();
    const answer = text.trim();
    if (answer && !timeUp && !sending) void send(answer);
  }

  function onUseSuggestion() {
    if (!suggestion || timeUp || sending) return;
    void send(suggestion);
  }

  return (
    <main className="sheet">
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
      <div className="thumb">
        {out ? (
          <p className="note">{T.eliminated}</p>
        ) : (
          <>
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
              <label htmlFor="answer">{T.answerLabel(room.category?.name ?? "", room.letter ?? "")}</label>
              <div className="row">
                {/* autoFocus on purpose: the round is a race and this is its only input. Phones
                    that need a tap to open the keyboard still get the field ready. Autocorrect
                    off: it would rewrite a Hebrew answer into another word. */}
                <input
                  id="answer"
                  name="answer"
                  className="input grow"
                  value={text}
                  onChange={(e) => setText(e.target.value)}
                  placeholder={T.answerPlaceholder}
                  maxLength={64}
                  autoComplete="off"
                  autoCorrect="off"
                  spellCheck={false}
                  autoFocus
                  enterKeyHint="send"
                  disabled={timeUp}
                />
                <button className="button button-ink" type="submit" disabled={timeUp || sending || text.trim() === ""}>
                  {sending ? T.sending : T.send}
                </button>
              </div>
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
          </>
        )}
        <ErrorNote code={props.state.error} />
      </div>
    </main>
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
                    {a.strike ? ` · ${T.strike}` : ""}
                  </span>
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

// ---- Privacy and terms ---------------------------------------------------------------------

/** The privacy notice and the terms (src/legal.ts), at #privacy. The game's connection stays open meanwhile. */
export function Legal() {
  return (
    <main className="sheet">
      <header className="sheet-head">
        <span>{LEGAL.updated}</span>
      </header>
      <div className="sheet-body legal">
        <h1 className="display title">{LEGAL.title}</h1>
        <p className="lead">{LEGAL.intro}</p>
        {LEGAL.sections.map((section, i) => (
          <section key={section.title} aria-labelledby={`legal-${i}`}>
            <h2 id={`legal-${i}`}>{section.title}</h2>
            <ul>
              {section.items.map((item) => (
                <li key={item}>{item}</li>
              ))}
            </ul>
          </section>
        ))}
        <section aria-labelledby="legal-questions">
          <h2 id="legal-questions">{LEGAL.questionsTitle}</h2>
          <p>
            {LEGAL.questions}{" "}
            <a href={LEGAL.repository} dir="ltr" rel="noreferrer">
              {LEGAL.repository.replace("https://", "")}
            </a>
          </p>
        </section>
      </div>
      <div className="thumb">
        <a className="button button-paper" href="#">
          {LEGAL.back}
        </a>
      </div>
    </main>
  );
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

export function Reconnecting(props: ScreenProps) {
  return (
    <div className="banner" role="status">
      <span>{props.state.reconnectReason === "draining" ? T.serverSwitching : T.reconnecting}</span>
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
