import { useAtomValue } from 'jotai';
import { Link, Outlet, matchPath, useLocation } from 'react-router-dom';
import { rowFamily } from '../../atoms/conversations';
import { expeditionsResource, isSettled } from '../../components/buddies/expedition-data';
import { anyUnread, ownerUnreadTotal, useOwnerUnread } from '../../components/buddies/owner-unread';
import { usePolledFetch } from '../../hooks/usePolledFetch';
import {
  type MobilePrimarySection,
  mobilePrimarySectionForPath,
  resolveMobileConversationDestination,
} from '../../utils/conversation-route-state';
import { HomeScreenGuide } from '../../views/home-screen-guide/HomeScreenGuide';
import { isImmersiveChannelRoute } from '../channels/channel-route';
import '../styles/mobile.css';
import '../styles/mobile-ui.css';
import '../styles/mobile-channels.css';

/**
 * ShellMobile — mobile chrome around <Outlet/>.
 * Bottom tab bar = persistent chrome (like ShellDesktop's Sidebar+top-bar).
 * Safe-area bottom inset expands tap target into home-indicator area (§7 #9).
 */

type TabDef = {
  section: MobilePrimarySection;
  label: string;
  to: string;
  icon: string;
  ariaLabel: string;
};

// Tabs map to the RouteTable leaves (§3). Home is the workspace directory at "/";
// the conversation list is at /chats. Search lives at /search.
// No Buddies tab: Buddies are rows in a workspace's channel list, as on desktop's rail
// (owner, 2026-10-12). /buddies stays reachable from Home's page links.
const TABS: readonly TabDef[] = [
  { section: 'chats', label: 'Home', to: '/', icon: '◈', ariaLabel: 'Home' },
  { section: 'channels', label: 'Channels', to: '/channels', icon: '#', ariaLabel: 'Channels' },
  {
    section: 'expeditions',
    label: 'Expeditions',
    to: '/expeditions',
    icon: '◎',
    ariaLabel: 'Expeditions',
  },
  { section: 'search', label: 'Search', to: '/search', icon: '⌕', ariaLabel: 'Search' },
] as const;

export function ShellMobile() {
  const location = useLocation();
  const { pathname } = location;
  const chatId = matchPath('/chat/:id', pathname)?.params.id ?? '';
  const conversation = useAtomValue(rowFamily(chatId));
  // Two layout modes, and they are genuinely different documents:
  //   - list routes scroll as a page (content taller than the shell)
  //   - the conversation route is a fixed-height PANE that scrolls internally,
  //     so its composer can sit pinned at the bottom of the content area.
  // Without this distinction the pane grew to its own message-list height and
  // the composer ended up thousands of pixels below the tab bar. See the layout
  // contract in ConversationView.tsx.
  // A channel or thread (not the channels Home) is Slack's conversation
  // screen: a pane with its composer pinned and no tab bar underneath it.
  const isImmersiveChannel = isImmersiveChannelRoute(pathname, location.search);
  const isPaneRoute = pathname.startsWith('/chat/') || isImmersiveChannel;
  const activeSection = isPaneRoute
    ? resolveMobileConversationDestination(location.state, conversation).section
    : mobilePrimarySectionForPath(pathname);
  const fixedPane = isPaneRoute;
  const channelsUnread = anyUnread(ownerUnreadTotal(useOwnerUnread().data, null));
  const expeditionsLive = (usePolledFetch(expeditionsResource(), 10_000).data ?? []).some(
    (row) => !isSettled(row)
  );

  return (
    // data-device scopes the colocated device tweaks in view CSS
    // ([data-device="mobile"] .x), the only device switch views may style on (G9).
    <div
      data-device="mobile"
      data-scroll={fixedPane ? 'pane' : 'page'}
      className="mobile-shell ui-stack"
    >
      <div
        className={
          fixedPane ? 'mobile-content ui-stack mobile-content--pane' : 'mobile-content ui-stack'
        }
      >
        <div className="mobile-content__inner ui-stack">
          <Outlet />
        </div>
      </div>
      <nav className="mobile-tab-bar ui-row" aria-label="Primary" hidden={isImmersiveChannel}>
        {TABS.map((tab) => (
          // Fix-guard: NavLink overwrites aria-current with its own route match, which is wrong for
          // Home (`/` also serves /chats and /chat/:id). A plain Link keeps activeSection's answer.
          <Link
            key={tab.to}
            to={tab.to}
            aria-label={tab.ariaLabel}
            aria-current={activeSection === tab.section ? 'page' : undefined}
            className={
              activeSection === tab.section
                ? 'mobile-tab ui-stack ui-muted mobile-tab--active'
                : 'mobile-tab ui-stack ui-muted'
            }
          >
            <span
              className="mobile-tab__icon"
              aria-hidden="true"
              data-unread={
                (tab.section === 'channels' && channelsUnread) ||
                (tab.section === 'expeditions' && expeditionsLive) ||
                undefined
              }
            >
              {tab.icon}
            </span>
            <span className="mobile-tab__label">{tab.label}</span>
          </Link>
        ))}
      </nav>
      <HomeScreenGuide />
    </div>
  );
}
