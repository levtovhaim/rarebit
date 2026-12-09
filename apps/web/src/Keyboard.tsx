// The game's Hebrew keys for a round's answer on a touchscreen (ADR 0145; what they type and when they show:
// src/keys.ts). Fixed to the bottom of the screen like a phone's keyboard, the round's sheet above it.
// The keys are buttons that never take the focus from the answer field (mousedown does nothing), so its
// caret stays where the player put it; a screen reader's tap on a key types the same way.
import { useEffect, useRef, useState, type MouseEvent, type PointerEvent, type ReactNode } from "react";
import { T } from "./copy";
import { letterRows, repeatWhileHeld } from "./keys";
import { locale } from "./locale";

const K = locale.keyboard;

export interface KeysProps {
  /** The round's letter: its key is marked, every answer starts with it. */
  letter: string | null;
  /** All keys off: the round's time is up. */
  disabled: boolean;
  /** Send off: nothing typed, or an answer on its way. */
  sendDisabled: boolean;
  sending: boolean;
  onType: (s: string) => void;
  onDelete: () => void;
  onSend: () => void;
}

/** The answer field keeps the focus: a key's mousedown would move it to the key. */
const keepFocus = (e: MouseEvent) => e.preventDefault();

/** The pressed look, set on the element itself: a tap re-renders nothing. */
const press = (e: PointerEvent<HTMLButtonElement>) => e.currentTarget.classList.add("is-down");
const release = (e: PointerEvent<HTMLButtonElement>) => e.currentTarget.classList.remove("is-down");

function Key(props: {
  className?: string;
  /** The key's first grid column, when its row starts later than the grid's first. */
  start?: number | null;
  /** Shown enlarged above the key while it's pressed (letters and marks). */
  preview?: string;
  name?: string;
  disabled: boolean;
  onPress: () => void;
  children: ReactNode;
}) {
  return (
    <button
      type="button"
      className={props.className ? `key ${props.className}` : "key"}
      data-char={props.preview}
      // A letter or a mark is what it types: a page translator leaves it alone.
      translate={props.preview ? "no" : undefined}
      // Start and span together: a start alone would leave the end at auto, one column wide.
      style={props.start ? { gridColumn: `${props.start} / span 2` } : undefined}
      aria-label={props.name}
      disabled={props.disabled}
      onMouseDown={keepFocus}
      onPointerDown={press}
      onPointerUp={release}
      onPointerCancel={release}
      onPointerLeave={release}
      onClick={props.onPress}
    >
      <span className="cap">{props.children}</span>
    </button>
  );
}

/** Backspace: one character a tap; held, again and again until it's let go (src/keys.ts). */
function Backspace(props: { disabled: boolean; onDelete: () => void }) {
  const latest = useRef(props.onDelete);
  latest.current = props.onDelete;
  const [repeat] = useState(() => repeatWhileHeld(() => latest.current()));
  useEffect(() => repeat.release, [repeat]);
  useEffect(() => {
    if (props.disabled) repeat.release();
  }, [props.disabled, repeat]);

  return (
    <button
      type="button"
      className="key key-back"
      aria-label={K.backspace}
      disabled={props.disabled}
      onMouseDown={keepFocus}
      onPointerDown={(e) => {
        press(e);
        repeat.press();
      }}
      onPointerUp={(e) => {
        release(e);
        repeat.release();
      }}
      onPointerCancel={(e) => {
        release(e);
        repeat.release();
      }}
      onPointerLeave={(e) => {
        release(e);
        repeat.release();
      }}
      onClick={repeat.click}
    >
      <span className="cap" aria-hidden="true">
        {/* Erases toward the start of the line, which in Hebrew is the right. */}
        <svg viewBox="0 0 24 24" width="24" height="24" focusable="false">
          <path d="M8 5h11a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H8l-6-7z" transform="translate(24 0) scale(-1 1)" />
          <path d="M10 9l5 6m0-6l-5 6" transform="translate(24 0) scale(-1 1)" />
        </svg>
      </span>
    </button>
  );
}

export function Keyboard(props: KeysProps) {
  const rows = letterRows();
  return (
    // Laid out left to right, as the keys sit on a phone, whatever the page's direction.
    // A long press is a held key (backspace), never the browser's menu.
    <div className="keys" role="group" aria-label={K.label} onContextMenu={(e) => e.preventDefault()}>
      <div className="keys-grid" dir="ltr">
        {rows.map((row, i) => (
          <div className="keys-row" key={i}>
            {row.letters.map((c, j) => (
              <Key
                key={c}
                className={c === props.letter ? "key-lead" : undefined}
                start={j === 0 ? row.start : null}
                preview={c}
                disabled={props.disabled}
                onPress={() => props.onType(c)}
              >
                {c}
              </Key>
            ))}
            {i === 0 ? <Backspace disabled={props.disabled} onDelete={props.onDelete} /> : null}
          </div>
        ))}
        <div className="keys-row">
          {K.marks.map((m) => (
            <Key key={m.char} className="key-mark" preview={m.char} name={m.name} disabled={props.disabled} onPress={() => props.onType(m.char)}>
              {m.char}
            </Key>
          ))}
          <Key className="key-space" disabled={props.disabled} onPress={() => props.onType(" ")}>
            {K.space}
          </Key>
          <Key className="key-send" disabled={props.disabled || props.sendDisabled} onPress={props.onSend}>
            {props.sending ? T.sending : T.send}
          </Key>
        </div>
      </div>
    </div>
  );
}
