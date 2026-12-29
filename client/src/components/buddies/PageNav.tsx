import { NavLink } from 'react-router-dom';
import { ConfigDropdown } from '../ConfigDropdown';
import './PageNav.css';

// The top-level page bar of the desktop pages that render outside the shell (`/`, `/expeditions`).
// One list, so the two pages stop drifting apart (they each had their own copy until 2026-12-30);
// NavLink marks the page you are on with aria-current.
const PAGES = [
  { to: '/', label: 'Workspaces' },
  { to: '/expeditions', label: 'Expeditions' },
  { to: '/chats', label: 'Chats' },
  { to: '/buddies', label: 'Buddies' },
] as const;

export function PageNav({ className = '' }: { className?: string }) {
  return (
    <nav className={`page-nav ui-row ${className}`} aria-label="Pages">
      {PAGES.map((page) => (
        <NavLink key={page.to} className="page-nav-link" to={page.to} end>
          {page.label}
        </NavLink>
      ))}
      <ConfigDropdown />
    </nav>
  );
}
