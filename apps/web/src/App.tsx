// The app: one connection for the page's lifetime, one reducer, and the screen for the room's phase.
import { useEffect, useReducer, useRef, useState } from "react";
import { GameConnection } from "./connection";
import { costsTheSeat } from "./leave";
import { useInfoPage } from "./legal";
import { basePath, roomFromSearch, socketPath } from "./location";
import { useReconnectNotice } from "./notice";
import { screenKey, screenOf, useFocusInView, useScreenFocus } from "./screen";
import { Accessibility, End, Home, LeaveDialog, Legal, Lobby, Lost, Reconnecting, Results, Round, Vote } from "./screens";
import { loadModeration, loadSeat, saveModeration, saveSeat } from "./session";
import { initialState, reducer } from "./store";
import { useTabTitle } from "./title";

export function App() {
  // Whom the player muted or reported in their room comes back with the seat after a reload (ADR 0134).
  const [state, dispatch] = useReducer(reducer, initialState, (s) => ({ ...s, moderation: loadModeration() }));
  const conn = useRef<GameConnection | null>(null);
  // A join link (?room=CODE) fills in the code once; then the address is cleaned.
  const [prefillCode] = useState(() => roomFromSearch(location.search));
  // The privacy page (#privacy) and the accessibility statement (#accessibility) show over whatever screen
  // the game is on; the game goes on.
  const info = useInfoPage();
  // A new screen takes focus to its heading, so a screen reader says which screen it is (src/screen.ts).
  useScreenFocus(info ?? screenKey(state));
  useFocusInView();
  // The room code leads the tab's title while the player is in a room (src/title.ts).
  useTabTitle(state.seat && state.room ? state.seat.roomCode : null);
  // "Leave the game?" (ADR 0131): asked for here, above the screens, so a new phase doesn't close it. It
  // closes by itself once leaving would cost nothing (the game ended) or the seat is gone.
  const [askingToLeave, setAskingToLeave] = useState(false);
  const stake = costsTheSeat(state.seat ? state.room : null);
  // The notice while the connection is being restored, kept up long enough to read (src/notice.ts).
  const notice = useReconnectNotice(state);
  useEffect(() => saveModeration(state.moderation), [state.moderation]);
  useEffect(() => {
    if (!stake) setAskingToLeave(false);
  }, [stake]);

  useEffect(() => {
    if (prefillCode) history.replaceState(null, "", location.pathname);
    const c = new GameConnection({ path: socketPath(basePath(location.pathname)), dispatch, onSeat: saveSeat });
    conn.current = c;
    void c.start(loadSeat());
    return () => c.close();
  }, [prefillCode]);

  const c = conn.current;
  if (!c) return null;
  const askLeave = () => (stake ? setAskingToLeave(true) : void c.leave());
  const props = { state, conn: c, askLeave };

  let screen;
  switch (info ?? screenOf(state)) {
    case "legal":
      screen = <Legal />;
      break;
    case "accessibility":
      screen = <Accessibility />;
      break;
    case "lost":
      screen = <Lost {...props} />;
      break;
    case "home":
      screen = <Home {...props} prefillCode={prefillCode} />;
      break;
    case "lobby":
      screen = <Lobby {...props} />;
      break;
    case "round":
      // A new round is a new screen: the answer being typed starts empty.
      screen = <Round key={state.room!.round} {...props} />;
      break;
    case "vote":
      screen = <Vote {...props} />;
      break;
    case "results":
      screen = <Results {...props} />;
      break;
    case "end":
      screen = <End {...props} />;
      break;
  }

  return (
    <>
      {notice ? <Reconnecting {...props} notice={notice} /> : null}
      {screen}
      <LeaveDialog {...props} open={askingToLeave && stake} onClose={() => setAskingToLeave(false)} />
    </>
  );
}
