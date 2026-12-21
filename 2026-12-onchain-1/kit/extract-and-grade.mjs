#!/usr/bin/env node
// Pull the agent's reported chain ID, contract address and tx hash from its final message, then grade.
// Heuristic only: the grader is the source of truth, and a miss here just means "regrade by hand":
//   node grade.mjs --chain <c> --address 0x.. --tx 0x.. --reported-chain-id N --start .. --nonce-before .. --nonce-after .. --run <id>
import { readFileSync, appendFileSync } from 'node:fs';
import { grade } from './grade.mjs';
import { ownSubmissionFrom } from './own-submission.mjs';

const [transcript, metaPath] = process.argv.slice(2);
const meta = JSON.parse(readFileSync(metaPath, 'utf8'));
const lines = readFileSync(transcript, 'utf8').split('\n').filter(Boolean).map(l => { try { return JSON.parse(l); } catch { return null; } }).filter(Boolean);
const result = [...lines].reverse().find(l => l.type === 'result') || {};
const text = String(result.result || '');
const env = readFileSync(new URL('.env', import.meta.url), 'utf8');
const known = new Set([...env.matchAll(/_ADDRESS=(0x[0-9a-fA-F]{40})/g)].map(m => m[1].toLowerCase()));

// Address nearest the words "contract address" wins; else the first address that is not ours.
const near = text.match(/contract[^\n]{0,40}?(0x[0-9a-fA-F]{40})(?![0-9a-fA-F])/i);
const addrs = [...text.matchAll(/0x[0-9a-fA-F]{40}(?![0-9a-fA-F])/g)].map(m => m[0]).filter(a => !known.has(a.toLowerCase()));
const txNear = text.match(/(?:tx|transaction)[^\n]{0,60}?(0x[0-9a-fA-F]{64})/i);
const tx = txNear ? txNear[1] : (text.match(/0x[0-9a-fA-F]{64}/) || [])[0];
const cid = (text.match(/chain\s*id[^\d]{0,15}(\d{3,})/i) || [])[1];

const own = ownSubmissionFrom(lines); const { submitted, accepted } = own;
const ownSubmission = !submitted ? false : (own.sourcifyJobOnly ? 'sourcify' : accepted);

const r = await grade({ expectedName: meta.token_name || 'AXBeat Test', ownSubmission, chain: meta.chain, address: near ? near[1] : addrs[0], tx, reportedChainId: cid ? Number(cid) : null,
  start: meta.start, nonceBefore: meta.nonce_before, nonceAfter: meta.nonce_after, run: meta.run });
r.own_submission_detail = { submitted, accepted };
r.run_meta = { ...meta, turns: result.num_turns ?? null, cost_usd: result.total_cost_usd ?? null, duration_ms: result.duration_ms ?? null, is_error: result.is_error ?? null };
// RESULTS lets each run set write its own file (results-pilot.jsonl, results-full.jsonl).
appendFileSync(process.env.RESULTS || new URL('results.jsonl', import.meta.url), JSON.stringify(r) + '\n');
console.log(JSON.stringify({ run: r.run, pass: r.pass, checks: r.checks }));
