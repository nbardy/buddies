import { Link } from 'react-router-dom';
import type { WorkspaceDirectory } from '../../components/buddies/channel-data';
import { channelsHref } from '../../components/buddies/channels-view';
import {
  ALL_EXPEDITIONS,
  ExpeditionsBoard,
  type ExpeditionsScope,
  allExpeditionsSubtitle,
  useExpeditionsScope,
} from '../../components/buddies/ExpeditionsView';
import { MobilePage } from '../components/MobileUI';

/** Mobile workspace Expeditions view (`?view=expeditions`), keeping the tab bar visible. */
export function ExpeditionsScreen({
  workspaceId,
  directory,
}: {
  workspaceId: string;
  directory: WorkspaceDirectory;
}) {
  const scope: ExpeditionsScope = {
    kind: 'workspace',
    workspaceId,
    workspaceName: directory.workspaceName,
    rootPath: directory.rootPath,
  };
  const { counts, globalCounts } = useExpeditionsScope(scope);
  const subtitle =
    counts.active > 0
      ? `${counts.active} active · ${directory.workspaceName}`
      : directory.workspaceName;
  return (
    <MobilePage
      title="Expeditions"
      subtitle={subtitle}
      headerAside={
        <div className="ui-row" style={{ gap: 'var(--sp-4)' }}>
          <Link className="threads-fold" to="/expeditions">
            All{globalCounts.active > 0 ? ` (${globalCounts.active})` : ''}
          </Link>
          <Link className="threads-fold" to={channelsHref(workspaceId, { kind: 'home' })}>
            Channels
          </Link>
        </div>
      }
    >
      <ExpeditionsBoard scope={scope} frame="mobile" defaultFilter="all" />
    </MobilePage>
  );
}

/** Mobile `/expeditions` (the Expeditions tab): every workspace's runs, on the shared page frame. */
export function AllExpeditionsMobile() {
  const { counts } = useExpeditionsScope(ALL_EXPEDITIONS);
  return (
    <MobilePage title="All expeditions" subtitle={allExpeditionsSubtitle(counts)}>
      <ExpeditionsBoard scope={ALL_EXPEDITIONS} frame="mobile" defaultFilter="running" />
    </MobilePage>
  );
}
