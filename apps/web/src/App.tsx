// The app: one connection for the page's lifetime, one reducer, and the screen for the room's phase.
import { useEffect, useReducer, useRef, useState } from "react";
import { GameConnection } from "./connection";
import { useLegalPage } from "./legal";
import { basePath, roomFromSearch, socketPath } from "./location";
import { screenKey, screenOf, useScreenFocus } from "./screen";
import { End, Home, Legal, Lobby, Lost, Reconnecting, Results, Round, Vote } from "./screens";
import { loadSeat, saveSeat } from "./session";
import { initialState, reducer } from "./store";

export function App() {
  const [state, dispatch] = useReducer(reducer, initialState);
  const conn = useRef<GameConnection | null>(null);
  // A join link (?room=CODE) fills in the code once; then the address is cleaned.
  const [prefillCode] = useState(() => roomFromSearch(location.search));
  // The privacy and terms page (#privacy) shows over whatever screen the game is on; the game goes on.
  const legal = useLegalPage();
  // A new screen takes focus to its heading, so a screen reader says which screen it is (src/screen.ts).
  useScreenFocus(legal ? "legal" : screenKey(state));

  useEffect(() => {
    if (prefillCode) history.replaceState(null, "", location.pathname);
    const c = new GameConnection({ path: socketPath(basePath(location.pathname)), dispatch, onSeat: saveSeat });
    conn.current = c;
    void c.start(loadSeat());
    return () => c.close();
  }, [prefillCode]);

  const c = conn.current;
  if (!c) return null;
  const props = { state, conn: c };

  let screen;
  switch (legal ? "legal" : screenOf(state)) {
    case "legal":
      screen = <Legal />;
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
      {state.connection === "reconnecting" && state.seat ? <Reconnecting {...props} /> : null}
      {screen}
    </>
  );
}
