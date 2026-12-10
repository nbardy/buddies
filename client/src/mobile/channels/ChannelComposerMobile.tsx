import { type ComponentProps, type ReactNode, useRef, useState } from 'react';
import { ChannelComposer } from '../../components/buddies/ChannelComposer';
import { FullscreenComposer } from '../components/FullscreenComposer';

// The channel composer on a phone, inside FullscreenComposer: focusing the field turns it into a
// frame sized to the visual viewport, flush on the keyboard. Pinned under the transcript, iOS
// panned the page while typing and left the composer mid-screen (#bugfixes 2026-09-25).
export function ChannelComposerMobile({
  title,
  ...composer
}: { title: string } & ComponentProps<typeof ChannelComposer>) {
  return (
    <MobileChannelComposeFrame title={title}>
      <ChannelComposer {...composer} />
    </MobileChannelComposeFrame>
  );
}

// Editing mode = the textarea has focus. Safari does not focus tapped buttons, so a tap on Send /
// + / a mention chip blurs the field with no relatedTarget; collapsing then would move the button
// before its click lands. Pointer intent keeps the frame up until the click; any click that
// leaves the field unfocused ends editing. Also the frame for the DM's composer (493c1c7).
export function MobileChannelComposeFrame({
  title,
  children,
}: {
  title: string;
  children: ReactNode;
}) {
  const [editing, setEditing] = useState(false);
  const buttonPointer = useRef(false);
  const stopEditing = () => {
    if (document.activeElement instanceof HTMLElement) document.activeElement.blur();
    setEditing(false);
  };
  return (
    <FullscreenComposer expanded={editing} onClose={stopEditing}>
      <div
        className={`mobile-channel-compose${editing ? ' mobile-channel-compose--editing' : ''}`}
        onPointerDownCapture={(event) => {
          buttonPointer.current = Boolean((event.target as HTMLElement).closest('button'));
        }}
        onFocus={(event) => {
          if (event.target instanceof HTMLTextAreaElement) setEditing(true);
        }}
        onBlur={(event) => {
          if (!(event.target instanceof HTMLTextAreaElement)) return;
          const tappedButton = buttonPointer.current;
          buttonPointer.current = false;
          if (event.relatedTarget || tappedButton) return;
          requestAnimationFrame(() => {
            if (document.activeElement === document.body) setEditing(false);
          });
        }}
        onClick={() => {
          if (!(document.activeElement instanceof HTMLTextAreaElement)) setEditing(false);
        }}
      >
        <div className="mobile-channel-compose__head">
          <span>{title}</span>
          <button type="button" onClick={stopEditing}>
            Done
          </button>
        </div>
        {children}
      </div>
    </FullscreenComposer>
  );
}
