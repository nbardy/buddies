import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type { BuddiesCore } from '@unleashd/buddies-core';
import {
  EXPEDITION_PROPOSAL,
  type ExpeditionDiscussion,
  type ExpeditionProposal,
  buddyMutations,
} from '@unleashd/shared';
import type { Express, Request, Response } from 'express';
import { z } from 'zod';
import { OWNER, buddyActor } from '../buddies/core';
import { type BuddyEvents, announcePost } from '../buddies/events';
import type { BuddyGrant } from '../buddies/grants';
import type { ToolDeps } from '../buddies/mcp';
import { loadWorkflow, normalizeContract } from './author';
import type { Expeditions } from './engine';
import { exec, git, hash, resolveBase } from './exec';

// --- HTTP routes behind the existing auth gate ---
export function registerExpeditionRoutes(app: Express, host: Expeditions) {
  const root = '/api/buddies/expeditions';
  const route = (method: 'get' | 'post', sub: string, load: (req: Request) => unknown) => {
    app[method](root + sub, async (req: Request, res: Response) => {
      try {
        if (method === 'post') host.allowed();
        res.json(await load(req));
      } catch (error) {
        res.status((error as { status?: number }).status ?? 409).json({ error: String(error) });
      }
    });
  };
  route('get', '', (req) =>
    host.rows().filter((r) => !req.query.workspaceId || r.workspaceId === req.query.workspaceId)
  );
  route('get', '/:id', (req) => host.view(String(req.params.id)));
  route('get', '/:id/graph', (req) => host.graph(String(req.params.id)));
  route('post', '/launch', (req) =>
    host.launch(buddyMutations['expedition.launch'].body.parse(req.body))
  );
  route('post', '/:id/discussion', (req) => host.discussion(String(req.params.id)));
  route('post', '/:id/answer', (req) => {
    const p = z
      .object({ key: z.string(), value: z.union([z.string(), z.boolean()]) })
      .strict()
      .parse(req.body);
    return host.answer(String(req.params.id), p.key, p.value);
  });
  route('post', '/:id/abort', (req) => {
    const p = z
      .object({ key: z.string().min(1), why: z.string().min(1) })
      .strict()
      .parse(req.body);
    return host.abort(String(req.params.id), p.key, 'owner', p.why);
  });
}

// --- Buddy manager DM & wakeups ---
export function managerDiscussion(core: BuddiesCore, events: BuddyEvents) {
  return async (
    id: string,
    workspaceId: string,
    buddyId: string,
    folder: string
  ): Promise<ExpeditionDiscussion> => {
    const buddy = await core.getBuddy(buddyId);
    if (buddy.workspaceId !== workspaceId || buddy.status !== 'active')
      throw new Error('The expedition manager is unavailable in this workspace');
    const { post, created } = await core.post(
      OWNER,
      { kind: 'direct', members: [OWNER, buddyActor(buddyId)] },
      {
        kind: 'inform',
        purpose: 'expedition_chat',
        body: `Discussion for expedition ${id}. Use expedition {action:{do:"status",id:"${id}"}}. Read ${folder}/state.json and ${folder}/plan.expedition.ts.`,
        mentions: [],
        evidence: [],
        broadcast: false,
        key: `expedition:${id}:discussion`,
      }
    );
    if (created) await announcePost({ core, events }, OWNER, post);
    return { channelId: post.channelId, rootId: post.id };
  };
}

export function manager(core: BuddiesCore, events: BuddyEvents) {
  return async (id: string, buddyId: string, question: string, folder: string, key: string) => {
    const self = buddyActor(buddyId);
    const result = await core.post(
      self,
      { kind: 'direct', members: [self] },
      {
        kind: 'request',
        purpose: 'expedition_manager',
        mentions: [],
        evidence: [],
        broadcast: false,
        key: `expedition:${id}:${key}`,
        body: `Expedition ${id} needs your decision: ${question}\nRead ${folder}/state.json and ${folder}/plan.expedition.ts. Act via expedition {action:{do:"continue"|"stop"|"rewrite"|"abort",id:"${id}",why}}.`,
      }
    );
    if (result.created) await announcePost({ core, events }, OWNER, result.post);
  };
}

// --- Buddy MCP tool ---
const act = <T extends 'continue' | 'stop' | 'rewrite'>(doWhat: T) =>
  z.object({ do: z.literal(doWhat), id: z.string(), why: z.string().min(1) }).strict();
const Action = z.union([
  z
    .object({ do: z.literal('propose'), file: z.string(), at: z.literal('base').optional() })
    .strict(),
  z.object({ do: z.literal('list') }).strict(),
  z.object({ do: z.literal('status'), id: z.string() }).strict(),
  z
    .object({
      do: z.literal('abort'),
      id: z.string(),
      key: z.string().min(1),
      why: z.string().min(1),
    })
    .strict(),
  act('continue'),
  act('stop'),
  act('rewrite'),
]);
type Action = z.infer<typeof Action>;

async function handle(deps: ToolDeps, grant: BuddyGrant, action: Action): Promise<unknown> {
  const host = deps.expeditions;
  if (!host) throw new Error('Expeditions unavailable');
  const here = () => host.rows().filter((r) => r.workspaceId === grant.workspaceId);
  if ('id' in action && !here().some((r) => r.id === action.id))
    throw new Error('No expedition in this workspace');
  switch (action.do) {
    case 'list':
      return here();
    case 'status':
      return host.view(action.id);
    case 'abort': {
      if (host.view(action.id).managerId !== grant.buddyId)
        return { issues: ['Only the manager may act'] };
      try {
        return host.abort(action.id, action.key, 'reflect', action.why);
      } catch (e) {
        return { issues: [String(e)] };
      }
    }
    case 'continue':
    case 'stop':
    case 'rewrite':
      try {
        return await host.act(action.id, { t: 'buddy', id: grant.buddyId }, action.do, action.why);
      } catch (e) {
        return { issues: [String(e)] };
      }
    case 'propose': {
      host.allowed();
      const ws = (await deps.core.listWorkspaces()).find((w) => w.id === grant.workspaceId);
      if (!ws || path.isAbsolute(action.file) === Boolean(action.at))
        throw new Error('Use an absolute workspace file, or a repo-relative file with at:base');
      const repo = action.at
        ? await git(ws.rootPath, ['rev-parse', '--show-toplevel'])
        : ws.rootPath;
      const file = action.at ? path.resolve(repo, action.file) : fs.realpathSync(action.file);
      const start = action.at ? await resolveBase(repo) : undefined;
      const committed = action.at
        ? await exec('git', repo, ['show', `${start!.commit}:${action.file}`])
        : undefined;
      if (committed?.code) throw new Error(committed.stderr);
      const source = committed?.stdout ?? fs.readFileSync(file, 'utf8');
      const tmp = path.join(os.tmpdir(), `expedition-propose-${hash(source).slice(0, 12)}.ts`);
      fs.writeFileSync(tmp, source);
      let contract: ReturnType<typeof normalizeContract>;
      try {
        contract = normalizeContract(await loadWorkflow(tmp), repo);
      } catch (e) {
        return { issues: [String(e)] };
      } finally {
        fs.rmSync(tmp, { force: true });
      }
      const targetRepo = contract.repo.replace(/^~(?=\/)/, os.homedir());
      const resolvedStart =
        start && !contract.base && targetRepo === repo
          ? start
          : await resolveBase(targetRepo, contract.base);
      const proposal: ExpeditionProposal = {
        file,
        source: committed?.stdout,
        hash: hash(source),
        workspaceId: grant.workspaceId,
        preview: {
          goal: contract.goal,
          leader: contract.leader,
          repo: contract.repo,
          start: resolvedStart,
          budget: contract.budget,
          costUsd: contract.call.usd,
          firstWave: [],
          defaults: [
            `pools = ${JSON.stringify(contract.pools)}`,
            `call = ${JSON.stringify(contract.call)}`,
          ],
        },
      };
      let replyToId: string | undefined;
      let channel: Parameters<typeof deps.core.post>[1] = {
        kind: 'direct',
        members: [grant.author, { kind: 'owner' }],
      };
      if (grant.runId) {
        const run = await deps.core.getRun(grant.runId);
        if (run.input.kind === 'post' || run.input.kind === 'deliver') {
          const post = await deps.core.getPost(grant.author, run.input.postId);
          channel = { kind: 'id', id: post.channelId };
          replyToId = post.rootId ?? post.id;
        }
      }
      const posted = await deps.core.post(buddyActor(grant.buddyId), channel, {
        kind: 'inform',
        replyToId,
        mentions: [],
        broadcast: false,
        body: `Proposed expedition: ${contract.goal}\nBudget $${contract.budget.usd}. Launch from this card.`,
        purpose: 'expedition',
        key: `expedition:${hash([proposal.hash, resolvedStart])}`,
        evidence: [EXPEDITION_PROPOSAL + JSON.stringify(proposal)],
      });
      if (posted.created) await announcePost(deps, { kind: 'owner' }, posted.post);
      return { ...proposal.preview, card: posted.post.id, next: 'Owner launches from the card.' };
    }
  }
}

export const EXPEDITION_TOOL = {
  writes: true,
  description: `Expeditions: propose {file} checks a workspace workflow file and posts an owner Launch card; list, status {id} read. Manager Buddy may continue|stop|rewrite|abort {id,key?,why}; edit plan.expedition.ts before rewrite.
Import {workflow,agent,cmd,parallel,pipeline,file,ask,confirm} from 'expedition', zod for schemas. export default workflow({goal,leader?,repo?,base?,budget?,pools?,rules?,done?,contextFiles?,unkeyedContext?,run:async()=>{...}}).
agent(key,{by,brief,mode?:'read'|'code-only'|'verify',on?,reads?,locks?,contextFiles?,unkeyedContext?,returns?,web?,usd?,minutes?,retries?,judge?}); cmd(key,run,{on?,locks?,minutes?,retries?,returns?}); .try returns result union. Examples: docs/expeditions/examples/standalone/.`,
  schema: z.object({ action: Action }).strict(),
  handler(deps: ToolDeps, grant: BuddyGrant, { action }: { action: Action }) {
    return handle(deps, grant, action);
  },
};
